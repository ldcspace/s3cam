//
//  S3VideoIPC.m
//

#import "S3VideoIPC.h"
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>

// 不依赖 S3Capability：三色关掉时那个模块不参与编译。
// 这里只需要一个两个进程都能写的目录。
static NSString *S3VideoFallbackPath(void) {
    NSArray *cands = @[@"/var/mobile/Library/Preferences", @"/var/tmp", @"/tmp"];
    for (NSString *dir in cands) {
        if (access(dir.fileSystemRepresentation, W_OK) == 0) {
            return [dir stringByAppendingPathComponent:@".s3cam_video.bin"];
        }
    }
    return @"/tmp/.s3cam_video.bin";
}

NSString *const S3FrameStoreDir   = @"/var/mobile/Library/Caches/com.lead.s3cam/frames";
NSString *const S3ExternalFrameDir = @"/var/mobile/Media/VCamFrames";

static NSUInteger S3CountJPEGs(NSString *dir) {
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    NSUInteger n = 0;
    for (NSString *f in files) if ([f hasSuffix:@".jpg"]) n++;
    return n;
}

NSString *S3ActiveFrameDir(void) {
    // 外部预置优先：用户既然手动放了序列，就说明设备那边解不出来，
    // 这时候再去等内部展开没有意义。
    if (S3CountJPEGs(S3ExternalFrameDir) > 0) return S3ExternalFrameDir;
    return S3FrameStoreDir;
}

static S3VideoShm *gVideo = NULL;
static int gVideoFD = -1;

static BOOL S3VideoAttach(BOOL write) {
    if (gVideo) return YES;

    int flags = write ? (O_CREAT | O_RDWR) : O_RDWR;
    gVideoFD = shm_open(S3_VIDEO_SHM_NAME, flags, 0666);
    if (gVideoFD < 0 && write) {
        NSString *alt = S3VideoFallbackPath();
        NSLog(@"[S3Cam] video shm_open failed (%d), fallback → %@", errno, alt);
        gVideoFD = open(alt.fileSystemRepresentation, O_CREAT | O_RDWR, 0666);
    }
    if (gVideoFD < 0) return NO;

    if (write) {
        struct stat st;
        if (fstat(gVideoFD, &st) == 0 && st.st_size < (off_t)sizeof(S3VideoShm)) {
            (void)ftruncate(gVideoFD, sizeof(S3VideoShm));
        }
    }

    void *p = mmap(NULL, sizeof(S3VideoShm), PROT_READ | PROT_WRITE, MAP_SHARED, gVideoFD, 0);
    if (p == MAP_FAILED) { close(gVideoFD); gVideoFD = -1; return NO; }
    gVideo = (S3VideoShm *)p;

    if (write) {
        memset(gVideo, 0, offsetof(S3VideoShm, pixels));
        gVideo->magic = S3_VIDEO_SHM_MAGIC;
        gVideo->pixelFormat = 'BGRA';
    }
    return YES;
}

#pragma mark - 写端

BOOL S3VideoShmOpenWriter(void) {
    if (!S3VideoAttach(YES)) return NO;
    if (gVideo->magic != S3_VIDEO_SHM_MAGIC) {
        gVideo->magic = S3_VIDEO_SHM_MAGIC;
        gVideo->pixelFormat = 'BGRA';
    }
    return YES;
}

void S3VideoShmPublishFrame(const void *bgra, uint32_t w, uint32_t h,
                            uint32_t bytesPerRow, uint64_t hostTime) {
    if (!gVideo || !bgra) return;
    if (w == 0 || h == 0 || w > S3_VIDEO_MAX_W || h > S3_VIDEO_MAX_H) return;
    uint32_t payload = bytesPerRow * h;
    if (payload > S3_VIDEO_MAX_BYTES) return;

    uint32_t seq = gVideo->writeSeq;
    gVideo->width = w;
    gVideo->height = h;
    gVideo->bytesPerRow = bytesPerRow;
    gVideo->hostTime = hostTime;
    gVideo->payloadSize = payload;
    memcpy(gVideo->pixels, bgra, payload);
    __sync_synchronize();
    gVideo->writeSeq = seq + 1;
}

void S3VideoShmSetDecoderState(uint32_t state, NSString *note) {
    if (!gVideo) return;
    gVideo->decoderState = state;
    const char *s = note.length ? note.UTF8String : "";
    strncpy(gVideo->decoderNote, s, sizeof(gVideo->decoderNote) - 1);
    gVideo->decoderNote[sizeof(gVideo->decoderNote) - 1] = 0;
}

void S3VideoShmCloseWriter(void) {
    if (gVideo) { munmap(gVideo, sizeof(S3VideoShm)); gVideo = NULL; }
    if (gVideoFD >= 0) { close(gVideoFD); gVideoFD = -1; }
}

#pragma mark - 读端

BOOL S3VideoShmOpenReader(void) {
    return S3VideoAttach(NO);
}

BOOL S3VideoShmCopyLatest(void *dst, uint32_t dstCapacity,
                          uint32_t *w, uint32_t *h, uint32_t *bytesPerRow,
                          uint64_t *hostTime, uint32_t *lastSeq) {
    if (!gVideo || !dst || gVideo->magic != S3_VIDEO_SHM_MAGIC) return NO;

    uint32_t seq = gVideo->writeSeq;
    if (seq == 0) return NO;
    if (lastSeq && *lastSeq == seq) return NO;      // 没有新帧

    uint32_t pw = gVideo->width, ph = gVideo->height;
    uint32_t row = gVideo->bytesPerRow, payload = gVideo->payloadSize;
    if (pw == 0 || ph == 0 || payload == 0 || payload > dstCapacity) return NO;

    memcpy(dst, gVideo->pixels, payload);
    __sync_synchronize();
    // 拷贝期间若写端已推进，说明读到的可能是半帧，丢弃这次
    if (gVideo->writeSeq != seq) return NO;

    if (w) *w = pw;
    if (h) *h = ph;
    if (bytesPerRow) *bytesPerRow = row;
    if (hostTime) *hostTime = gVideo->hostTime;
    if (lastSeq) *lastSeq = seq;
    return YES;
}

uint32_t S3VideoShmDecoderState(char *noteOut, size_t noteCap) {
    if (!gVideo || gVideo->magic != S3_VIDEO_SHM_MAGIC) return 0;
    if (noteOut && noteCap) {
        strncpy(noteOut, gVideo->decoderNote, noteCap - 1);
        noteOut[noteCap - 1] = 0;
    }
    return gVideo->decoderState;
}
