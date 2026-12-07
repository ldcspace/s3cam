#import "vcam_shm.h"
#import "vcam_shared.h"
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <math.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <unistd.h>

typedef struct {
    _Atomic uint32_t seqStart;
    uint32_t width;
    uint32_t height;
    uint32_t bytesPerRow;
    uint32_t pixelFormat;
    uint32_t byteLength;
    uint32_t reserved;
    uint64_t timestampNs;
    _Atomic uint32_t seqEnd;
} VCamShmSlotMeta;

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t slotCount;
    uint32_t slotCapacity;
    _Atomic uint32_t activeSlot;
    _Atomic uint32_t sequence;
    VCamShmSlotMeta slots[VCAM_SHM_SLOT_COUNT];
} VCamShmHeader;

_Static_assert(sizeof(VCamShmHeader) <= VCAM_SHM_HEADER_BYTES, "VCamShmHeader exceeds reserved header page");

static NSObject *VCamShmWriterLock(void) {
    static NSObject *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSObject alloc] init]; });
    return lock;
}

static NSObject *VCamShmReaderLock(void) {
    static NSObject *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSObject alloc] init]; });
    return lock;
}

static CGColorSpaceRef VCamShmColorSpace(void) {
    static CGColorSpaceRef cs = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cs = CGColorSpaceCreateDeviceRGB(); });
    return cs;
}

static int sWriterFD = -1;
static uint8_t *sWriterBase = NULL;
static NSString *sWriterPath = nil;
static NSString *sAdvertisedShmPaths = nil;

static int sReaderFD = -1;
static uint8_t *sReaderBase = NULL;
static NSString *sReaderPath = nil;
static dev_t sReaderDev = 0;
static ino_t sReaderIno = 0;

static uint8_t *VCamShmSlotPtr(uint8_t *base, uint32_t slotIndex) {
    return base + VCAM_SHM_HEADER_BYTES + ((size_t)(slotIndex % VCAM_SHM_SLOT_COUNT) * VCAM_SHM_SLOT_CAPACITY);
}

static uint64_t VCamShmNowNs(void) {
    return (uint64_t)(CACurrentMediaTime() * 1000000000.0);
}

static BOOL VCamShmOpenWriterAtDirectory(NSString *directory, int *fdOut, uint8_t **baseOut, NSString **pathOut) {
    if (directory.length == 0) return NO;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:@{ NSFilePosixPermissions: @0755 }
                                                    error:nil];
    chmod(directory.fileSystemRepresentation, 0755);

    NSString *filePath = [directory stringByAppendingPathComponent:@"live-frame.shm"];
    int fd = open(filePath.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) return NO;
    fchmod(fd, 0644);

    struct stat st;
    if (fstat(fd, &st) != 0 || (uint64_t)st.st_size != (uint64_t)VCAM_SHM_TOTAL_BYTES) {
        if (ftruncate(fd, (off_t)VCAM_SHM_TOTAL_BYTES) != 0) {
            close(fd);
            return NO;
        }
    }

    void *mapped = mmap(NULL, VCAM_SHM_TOTAL_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (mapped == MAP_FAILED) {
        close(fd);
        return NO;
    }

    VCamShmHeader *hdr = (VCamShmHeader *)mapped;
    if (hdr->magic != VCAM_SHM_MAGIC || hdr->version != VCAM_SHM_VERSION ||
        hdr->slotCount != VCAM_SHM_SLOT_COUNT || hdr->slotCapacity != VCAM_SHM_SLOT_CAPACITY) {
        memset(hdr, 0, sizeof(*hdr));
        hdr->magic = VCAM_SHM_MAGIC;
        hdr->version = VCAM_SHM_VERSION;
        hdr->slotCount = VCAM_SHM_SLOT_COUNT;
        hdr->slotCapacity = VCAM_SHM_SLOT_CAPACITY;
        atomic_store_explicit(&hdr->activeSlot, 0u, memory_order_release);
        atomic_store_explicit(&hdr->sequence, 0u, memory_order_release);
    }

    char resolved[PATH_MAX];
    NSString *finalPath = realpath(filePath.fileSystemRepresentation, resolved)
        ? [NSString stringWithUTF8String:resolved]
        : filePath;

    *fdOut = fd;
    *baseOut = (uint8_t *)mapped;
    *pathOut = finalPath;
    return YES;
}

static BOOL VCamShmEnsureWriterLocked(void) {
    if (sWriterBase && sWriterFD >= 0) return YES;

    // /tmp/VCamMedia MUST come first: mediaserverd's sandbox returns EPERM (errno 1)
    // on /var/mobile/Media/VCam/*, whereas /tmp/VCamMedia is readable by mediaserverd.
    NSArray<NSString *> *candidates = @[@"/tmp/VCamMedia", @"/var/mobile/Media/VCam"];
    for (NSString *dir in candidates) {
        int fd = -1;
        uint8_t *base = NULL;
        NSString *path = nil;
        if (VCamShmOpenWriterAtDirectory(dir, &fd, &base, &path)) {
            sWriterFD = fd;
            sWriterBase = base;
            sWriterPath = [path copy];
            if (![sWriterPath isEqualToString:sAdvertisedShmPaths]) {
                sAdvertisedShmPaths = [sWriterPath copy];
                VCamSetSetting(@"ShmPaths", sAdvertisedShmPaths);
            }
            return YES;
        }
    }
    return NO;
}

void VCamShmCloseWriter(void) {
    @synchronized (VCamShmWriterLock()) {
        if (sWriterBase) {
            munmap(sWriterBase, VCAM_SHM_TOTAL_BYTES);
            sWriterBase = NULL;
        }
        if (sWriterFD >= 0) {
            close(sWriterFD);
            sWriterFD = -1;
        }
        sWriterPath = nil;
    }
}

BOOL VCamShmPublishPixelBuffer(CVPixelBufferRef pixelBuffer,
                               uint32_t sequence,
                               uint32_t *outSlotIndex,
                               uint32_t *outWidth,
                               uint32_t *outHeight,
                               NSString **outPath) {
    if (!pixelBuffer || sequence == 0) return NO;
    if (CVPixelBufferGetPixelFormatType(pixelBuffer) != kCVPixelFormatType_32BGRA) return NO;

    size_t width = CVPixelBufferGetWidth(pixelBuffer);
    size_t height = CVPixelBufferGetHeight(pixelBuffer);
    if (width < 2 || height < 2) return NO;

    size_t dstStride = (width * 4u + 63u) & ~(size_t)63u;
    size_t byteLength = dstStride * height;
    if (byteLength > VCAM_SHM_SLOT_CAPACITY) return NO;

    if (CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        return NO;
    }

    const uint8_t *srcBase = (const uint8_t *)CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t srcStride = CVPixelBufferGetBytesPerRow(pixelBuffer);
    if (!srcBase || srcStride < width * 4u) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        return NO;
    }

    BOOL published = NO;
    uint32_t writtenSlot = 0;
    NSString *usedPath = nil;

    @synchronized (VCamShmWriterLock()) {
        if (VCamShmEnsureWriterLocked()) {
            VCamShmHeader *hdr = (VCamShmHeader *)sWriterBase;
            uint32_t prevSlot = atomic_load_explicit(&hdr->activeSlot, memory_order_relaxed) % VCAM_SHM_SLOT_COUNT;
            uint32_t nextSlot = (prevSlot + 1u) % VCAM_SHM_SLOT_COUNT;
            VCamShmSlotMeta *meta = &hdr->slots[nextSlot];
            uint8_t *dstBase = VCamShmSlotPtr(sWriterBase, nextSlot);

            // Seqlock begin: seqStart != seqEnd while copying.
            atomic_store_explicit(&meta->seqStart, sequence, memory_order_release);
            atomic_thread_fence(memory_order_seq_cst);

            size_t rowBytes = width * 4u;
            if (srcStride == dstStride) {
                memcpy(dstBase, srcBase, byteLength);
            } else {
                for (size_t row = 0; row < height; row++) {
                    memcpy(dstBase + row * dstStride, srcBase + row * srcStride, rowBytes);
                }
            }

            meta->width = (uint32_t)width;
            meta->height = (uint32_t)height;
            meta->bytesPerRow = (uint32_t)dstStride;
            meta->pixelFormat = kCVPixelFormatType_32BGRA;
            meta->byteLength = (uint32_t)byteLength;
            meta->timestampNs = VCamShmNowNs();

            // Seqlock commit: publish slot metadata, then flip activeSlot + sequence.
            atomic_store_explicit(&meta->seqEnd, sequence, memory_order_release);
            atomic_store_explicit(&hdr->activeSlot, nextSlot, memory_order_release);
            atomic_store_explicit(&hdr->sequence, sequence, memory_order_release);

            writtenSlot = nextSlot;
            usedPath = sWriterPath;
            published = YES;
        }
    }

    CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

    if (published) {
        if (outSlotIndex) *outSlotIndex = writtenSlot;
        if (outWidth) *outWidth = (uint32_t)width;
        if (outHeight) *outHeight = (uint32_t)height;
        if (outPath) *outPath = usedPath;
    }
    return published;
}

BOOL VCamShmPublishCIImage(CIImage *image,
                           CIContext *context,
                           CGFloat maxLongEdge,
                           uint32_t sequence,
                           uint32_t *outSlotIndex,
                           uint32_t *outWidth,
                           uint32_t *outHeight,
                           NSString **outPath) {
    if (!image || !context || sequence == 0) return NO;

    CGRect extent = image.extent;
    if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return NO;
    if (fabs(extent.origin.x) > 0.001 || fabs(extent.origin.y) > 0.001) {
        image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
        extent = image.extent;
    }

    CGFloat longEdge = MAX(extent.size.width, extent.size.height);
    CGFloat scale = 1.0;
    if (maxLongEdge > 0.0 && longEdge > maxLongEdge) {
        scale = maxLongEdge / longEdge;
    }

    size_t width = (size_t)llround(extent.size.width * scale) & ~1u;
    size_t height = (size_t)llround(extent.size.height * scale) & ~1u;
    if (width < 2 || height < 2) return NO;

    // Ensure pixel payload fits comfortably within the 16 MiB slot capacity.
    size_t dstStride = (width * 4u + 63u) & ~(size_t)63u;
    if (dstStride * height > VCAM_SHM_SLOT_CAPACITY) {
        double shrink = sqrt((double)VCAM_SHM_SLOT_CAPACITY / (double)(dstStride * height)) * 0.98;
        scale *= (CGFloat)shrink;
        width = (size_t)llround(extent.size.width * scale) & ~1u;
        height = (size_t)llround(extent.size.height * scale) & ~1u;
        dstStride = (width * 4u + 63u) & ~(size_t)63u;
        if (width < 2 || height < 2 || dstStride * height > VCAM_SHM_SLOT_CAPACITY) return NO;
    }

    if (fabs(scale - 1.0) > 0.0005) {
        image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    }

    size_t byteLength = dstStride * height;
    BOOL published = NO;
    uint32_t writtenSlot = 0;
    NSString *usedPath = nil;

    @synchronized (VCamShmWriterLock()) {
        if (VCamShmEnsureWriterLocked()) {
            VCamShmHeader *hdr = (VCamShmHeader *)sWriterBase;
            uint32_t prevSlot = atomic_load_explicit(&hdr->activeSlot, memory_order_relaxed) % VCAM_SHM_SLOT_COUNT;
            uint32_t nextSlot = (prevSlot + 1u) % VCAM_SHM_SLOT_COUNT;
            VCamShmSlotMeta *meta = &hdr->slots[nextSlot];
            uint8_t *dstBase = VCamShmSlotPtr(sWriterBase, nextSlot);

            atomic_store_explicit(&meta->seqStart, sequence, memory_order_release);
            atomic_thread_fence(memory_order_seq_cst);

            [context render:image
                   toBitmap:dstBase
                   rowBytes:(ptrdiff_t)dstStride
                     bounds:CGRectMake(0, 0, (CGFloat)width, (CGFloat)height)
                     format:kCIFormatBGRA8
                 colorSpace:VCamShmColorSpace()];

            meta->width = (uint32_t)width;
            meta->height = (uint32_t)height;
            meta->bytesPerRow = (uint32_t)dstStride;
            meta->pixelFormat = kCVPixelFormatType_32BGRA;
            meta->byteLength = (uint32_t)byteLength;
            meta->timestampNs = VCamShmNowNs();

            atomic_store_explicit(&meta->seqEnd, sequence, memory_order_release);
            atomic_store_explicit(&hdr->activeSlot, nextSlot, memory_order_release);
            atomic_store_explicit(&hdr->sequence, sequence, memory_order_release);

            writtenSlot = nextSlot;
            usedPath = sWriterPath;
            published = YES;
        }
    }

    if (published) {
        if (outSlotIndex) *outSlotIndex = writtenSlot;
        if (outWidth) *outWidth = (uint32_t)width;
        if (outHeight) *outHeight = (uint32_t)height;
        if (outPath) *outPath = usedPath;
    }
    return published;
}

static void VCamShmCloseReaderLocked(void) {
    if (sReaderBase) {
        munmap(sReaderBase, VCAM_SHM_TOTAL_BYTES);
        sReaderBase = NULL;
    }
    if (sReaderFD >= 0) {
        close(sReaderFD);
        sReaderFD = -1;
    }
    sReaderPath = nil;
    sReaderDev = 0;
    sReaderIno = 0;
}

void VCamShmCloseReader(void) {
    @synchronized (VCamShmReaderLock()) {
        VCamShmCloseReaderLocked();
    }
}

static BOOL VCamShmEnsureReaderLocked(NSString **errorOut) {
    if (sReaderBase && sReaderFD >= 0 && sReaderPath.length > 0) {
        struct stat st;
        if (stat(sReaderPath.fileSystemRepresentation, &st) == 0 &&
            st.st_dev == sReaderDev && st.st_ino == sReaderIno &&
            (uint64_t)st.st_size == (uint64_t)VCAM_SHM_TOTAL_BYTES) {
            return YES;
        }
        // File replaced or resized — remap cleanly.
        VCamShmCloseReaderLocked();
    }

    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    id advertised = VCamCopySetting(@"ShmPaths");
    if ([advertised isKindOfClass:NSString.class]) {
        for (NSString *line in [(NSString *)advertised componentsSeparatedByString:@"\n"]) {
            if (line.length) [paths addObject:line];
        }
    }
    [paths addObjectsFromArray:@[
        @"/tmp/VCamMedia/live-frame.shm",
        @"/private/tmp/VCamMedia/live-frame.shm",
        @"/var/mobile/Media/VCam/live-frame.shm",
        @"/private/var/mobile/Media/VCam/live-frame.shm"
    ]];

    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableString *attempts = [NSMutableString string];
    for (NSString *path in paths) {
        if ([seen containsObject:path]) continue;
        [seen addObject:path];
        errno = 0;
        int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            if (attempts.length < 220) [attempts appendFormat:@"open(%d) %@; ", errno, path];
            continue;
        }
        struct stat st = {0};
        if (fstat(fd, &st) != 0 || (uint64_t)st.st_size != (uint64_t)VCAM_SHM_TOTAL_BYTES) {
            close(fd);
            if (attempts.length < 220) [attempts appendFormat:@"size(%lld) %@; ", (long long)st.st_size, path];
            continue;
        }
        void *mapped = mmap(NULL, VCAM_SHM_TOTAL_BYTES, PROT_READ, MAP_SHARED, fd, 0);
        if (mapped == MAP_FAILED) {
            int err = errno;
            close(fd);
            if (attempts.length < 220) [attempts appendFormat:@"mmap(%d) %@; ", err, path];
            continue;
        }
        const VCamShmHeader *hdr = (const VCamShmHeader *)mapped;
        if (hdr->magic != VCAM_SHM_MAGIC || hdr->version != VCAM_SHM_VERSION ||
            hdr->slotCount != VCAM_SHM_SLOT_COUNT || hdr->slotCapacity != VCAM_SHM_SLOT_CAPACITY) {
            munmap(mapped, VCAM_SHM_TOTAL_BYTES);
            close(fd);
            if (attempts.length < 220) [attempts appendFormat:@"hdr %@; ", path];
            continue;
        }
        sReaderFD = fd;
        sReaderBase = (uint8_t *)mapped;
        sReaderPath = [path copy];
        sReaderDev = st.st_dev;
        sReaderIno = st.st_ino;
        return YES;
    }

    if (errorOut) *errorOut = attempts.length ? attempts : @"共享内存帧尚未就绪";
    return NO;
}

static void VCamShmReleaseBuffer(void *info, const void *data, size_t size) {
    (void)info;
    (void)size;
    free((void *)data);
}

CGImageRef VCamShmCopyLatestCGImage(uint32_t lastConsumedSequence,
                                    uint32_t *outSequence,
                                    uint32_t *outWidth,
                                    uint32_t *outHeight,
                                    NSString **outPath,
                                    NSString **outError) {
    if (outSequence) *outSequence = 0;
    if (outWidth) *outWidth = 0;
    if (outHeight) *outHeight = 0;
    if (outPath) *outPath = nil;
    if (outError) *outError = nil;

    uint8_t *ownedPixels = NULL;
    uint32_t frameSeq = 0;
    uint32_t frameW = 0;
    uint32_t frameH = 0;
    uint32_t frameStride = 0;
    uint32_t frameBytes = 0;
    NSString *usedPath = nil;

    @synchronized (VCamShmReaderLock()) {
        if (!VCamShmEnsureReaderLocked(outError)) return NULL;

        // Non-const pointer for C11 atomic_load_explicit compatibility (mapping is PROT_READ).
        VCamShmHeader *hdr = (VCamShmHeader *)sReaderBase;
        uint32_t headSeq = atomic_load_explicit(&hdr->sequence, memory_order_acquire);
        if (headSeq == 0 || headSeq == lastConsumedSequence) return NULL;

        for (int attempt = 0; attempt < 3; attempt++) {
            uint32_t slotIdx = atomic_load_explicit(&hdr->activeSlot, memory_order_acquire) % VCAM_SHM_SLOT_COUNT;
            VCamShmSlotMeta *meta = &hdr->slots[slotIdx];

            uint32_t s1 = atomic_load_explicit(&meta->seqEnd, memory_order_acquire);
            if (s1 == 0 || s1 == lastConsumedSequence) break;
            if (s1 != atomic_load_explicit(&meta->seqStart, memory_order_acquire)) continue;

            uint32_t w = meta->width;
            uint32_t h = meta->height;
            uint32_t stride = meta->bytesPerRow;
            uint32_t bytes = meta->byteLength;
            uint32_t fmt = meta->pixelFormat;
            if (fmt != kCVPixelFormatType_32BGRA || w < 2 || h < 2 ||
                (uint64_t)stride < (uint64_t)w * 4ULL || bytes == 0 || bytes > VCAM_SHM_SLOT_CAPACITY ||
                (uint64_t)stride * (uint64_t)h > (uint64_t)bytes) {
                continue;
            }

            uint8_t *copy = (uint8_t *)malloc(bytes);
            if (!copy) {
                if (outError) *outError = @"共享帧内存分配失败";
                return NULL;
            }

            memcpy(copy, VCamShmSlotPtr(sReaderBase, slotIdx), bytes);
            atomic_thread_fence(memory_order_acq_rel);
            uint32_t s2 = atomic_load_explicit(&meta->seqStart, memory_order_acquire);
            if (s1 == s2) {
                ownedPixels = copy;
                frameSeq = s1;
                frameW = w;
                frameH = h;
                frameStride = stride;
                frameBytes = bytes;
                usedPath = sReaderPath;
                break;
            }
            // Writer wrapped into this slot while copying; retry cleanly.
            free(copy);
        }
    }

    if (!ownedPixels) return NULL;

    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, ownedPixels, frameBytes, VCamShmReleaseBuffer);
    if (!provider) {
        free(ownedPixels);
        if (outError) *outError = @"无法包装共享帧数据";
        return NULL;
    }

    CGImageRef image = CGImageCreate(frameW,
                                     frameH,
                                     8,
                                     32,
                                     frameStride,
                                     VCamShmColorSpace(),
                                     kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst,
                                     provider,
                                     NULL,
                                     false,
                                     kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    if (!image) {
        if (outError) *outError = @"无法创建共享帧 CGImage";
        return NULL;
    }

    if (outSequence) *outSequence = frameSeq;
    if (outWidth) *outWidth = frameW;
    if (outHeight) *outHeight = frameH;
    if (outPath) *outPath = usedPath;
    return image;
}

// ---------------------------------------------------------------------------
// Color probe (SpringBoard side). Reads the latest committed SHM slot directly
// using lock-free seqlock atomics (NEVER takes VCamShmWriterLock(), which is
// held by the 60fps background frame publisher during 15MB memcpy/CIContext
// renders and would stall SpringBoard's main thread).
BOOL VCamShmSampleLatestColor(CGFloat nx,
                              CGFloat ny,
                              float regionSizePixels,
                              float *rgbaOut,
                              uint32_t *outWidth,
                              uint32_t *outHeight,
                              uint32_t *outSequence) {
    (void)outWidth;
    (void)outHeight;
    uint8_t *mappedBase = sWriterBase;
    if (!mappedBase) {
        @synchronized (VCamShmReaderLock()) {
            if (VCamShmEnsureReaderLocked(NULL)) {
                mappedBase = sReaderBase;
            }
        }
    }
    if (!mappedBase) return NO;

    VCamShmHeader *hdr = (VCamShmHeader *)mappedBase;
    if (hdr->magic != VCAM_SHM_MAGIC || hdr->version != VCAM_SHM_VERSION) return NO;

    CGSize screen = UIScreen.mainScreen.bounds.size;
    if (screen.width < 2.0 || screen.height < 2.0) return NO;

    for (NSUInteger attempt = 0; attempt < 4; attempt++) {
        uint32_t slotIdx = atomic_load_explicit(&hdr->activeSlot, memory_order_acquire) % VCAM_SHM_SLOT_COUNT;
        VCamShmSlotMeta *meta = &hdr->slots[slotIdx];
        uint32_t s1 = atomic_load_explicit(&meta->seqEnd, memory_order_acquire);
        if (s1 == 0 || s1 != atomic_load_explicit(&meta->seqStart, memory_order_acquire)) continue;

        uint32_t w = meta->width;
        uint32_t h = meta->height;
        uint32_t stride = meta->bytesPerRow;
        if (w < 8 || h < 8 || (uint64_t)stride < (uint64_t)w * 4ULL || (uint64_t)stride * (uint64_t)h > VCAM_SHM_SLOT_CAPACITY) continue;

        // Map the screen point into frame pixels (aspect-filled preview).
        CGFloat scale = MAX(screen.width / (CGFloat)w, screen.height / (CGFloat)h);
        CGFloat visibleW = screen.width / scale;
        CGFloat visibleH = screen.height / scale;
        CGFloat originX = ((CGFloat)w - visibleW) * 0.5;
        CGFloat originY = ((CGFloat)h - visibleH) * 0.5;
        CGFloat px = originX + (MAX(0.0, MIN(1.0, nx)) * visibleW);
        CGFloat py = originY + (MAX(0.0, MIN(1.0, ny)) * visibleH);

        int64_t radius = llrint(regionSizePixels * 0.5);
        if (radius < 1) radius = 1;
        if (radius > 6) radius = 6;
        int64_t cx = llround(px);
        int64_t cy = llround(py);
        int64_t minX = MAX(0, cx - radius);
        int64_t maxX = MIN((int64_t)w - 1, cx + radius);
        int64_t minY = MAX(0, cy - radius);
        int64_t maxY = MIN((int64_t)h - 1, cy + radius);

        const uint8_t *base = VCamShmSlotPtr(mappedBase, slotIdx);
        double sumR = 0.0, sumG = 0.0, sumB = 0.0, sumW = 0.0;
        uint64_t samples = 0;
        for (int64_t y = minY; y <= maxY; y++) {
            const uint8_t *row = base + (size_t)y * stride;
            for (int64_t x = minX; x <= maxX; x++) {
                const uint8_t *p = row + (size_t)x * 4;
                double b = p[0] / 255.0;
                double g = p[1] / 255.0;
                double r = p[2] / 255.0;
                double maxC = fmax(r, fmax(g, b));
                double minC = fmin(r, fmin(g, b));
                double chroma = maxC - minC;
                double luma = 0.2126 * r + 0.7152 * g + 0.0722 * b;
                double weight = 0.15 + luma * 0.85 + chroma * 2.20;
                sumR += r * weight;
                sumG += g * weight;
                sumB += b * weight;
                sumW += weight;
                samples++;
            }
        }

        atomic_thread_fence(memory_order_acq_rel);
        uint32_t s2 = atomic_load_explicit(&meta->seqStart, memory_order_acquire);
        if (s1 != s2 || samples == 0 || sumW <= 1e-6) continue;

        if (rgbaOut) {
            rgbaOut[0] = (float)fmin(1.0, fmax(0.0, sumR / sumW));
            rgbaOut[1] = (float)fmin(1.0, fmax(0.0, sumG / sumW));
            rgbaOut[2] = (float)fmin(1.0, fmax(0.0, sumB / sumW));
            rgbaOut[3] = 1.0f;
        }
        if (outWidth) *outWidth = w;
        if (outHeight) *outHeight = h;
        if (outSequence) *outSequence = s1;
        return YES;
    }
    return NO;
}
