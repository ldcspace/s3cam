#import "h264_tcp_decoder.h"
#import "vcam_shared.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#import <errno.h>
#import <netdb.h>
#import <sys/socket.h>
#import <sys/types.h>
#import <unistd.h>

// Raw Annex-B H.264 over TCP, decoded with VideoToolbox in SpringBoard.
// Previous in-process VT attempts inside mediaserverd failed with -12911;
// this path stays in SpringBoard like the HLS publisher.

static const NSUInteger kVCamH264BufferCap = 2 * 1024 * 1024;
static const CFTimeInterval kVCamH264ReconnectSeconds = 2.0;

static dispatch_queue_t sNetQueue = nil;
static dispatch_queue_t sDecodeQueue = nil;
static NSObject *sLock = nil;
static BOOL sRunning = NO;
static BOOL sWantRun = NO;
static int sSocketFD = -1;
static NSString *sHost = nil;
static uint16_t sPort = 9000;
static NSString *sEndpoint = nil;
static VCamH264FrameHandler sHandler = nil;
static VCamH264PixelBufferHandler sPixelBufferHandler = nil;

static NSMutableData *sRecvBuffer = nil;
static NSData *sSPS = nil;
static NSData *sPPS = nil;
static CMVideoFormatDescriptionRef sFormatDesc = nil;
static VTDecompressionSessionRef sSession = nil;
static BOOL sSeenIDR = NO;
// Access-unit assembly: VT wants every slice of one coded picture in a single
// sample. Feeding each VCL NAL alone makes the decoder conceal a soft/incomplete
// picture (looks like blur↔sharp pulses) and often returns -12911 (BadData).
static NSMutableArray<NSData *> *sAccessUnit = nil;
static BOOL sAccessUnitHasIDR = NO;
static NSUInteger sBadDataStreak = 0;

// Do NOT clear sSeenIDR here. 0.1.60 called this from EnsureSession after the
// first IDR set the flag, which forced every subsequent P-frame to be dropped
// until the next keyframe — matching the user's「发布统计：1.0 fps」log while
// encode was only ~22ms. Reset sSeenIDR only on real parameter-set changes,
// stream teardown, or decoder failure.
static void VCamH264DestroySession(void) {
    if (sSession) {
        VTDecompressionSessionInvalidate(sSession);
        CFRelease(sSession);
        sSession = nil;
    }
    if (sFormatDesc) {
        CFRelease(sFormatDesc);
        sFormatDesc = nil;
    }
}

static void VCamH264CloseSocket(void) {
    if (sSocketFD >= 0) {
        close(sSocketFD);
        sSocketFD = -1;
    }
}

static NSData *VCamH264NALWithoutStartCode(const uint8_t *bytes, NSUInteger length, NSUInteger *payloadOffset) {
    NSUInteger offset = 0;
    if (length >= 4 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 1) offset = 4;
    else if (length >= 3 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 1) offset = 3;
    if (payloadOffset) *payloadOffset = offset;
    if (offset >= length) return nil;
    return [NSData dataWithBytes:bytes + offset length:length - offset];
}

static void VCamH264DecompressionOutputCallback(void *decompressionOutputRefCon,
                                                 void *sourceFrameRefCon,
                                                 OSStatus cbStatus,
                                                 VTDecodeInfoFlags infoFlags,
                                                 CVImageBufferRef imageBuffer,
                                                 CMTime presentationTimeStamp,
                                                 CMTime presentationDuration) {
    (void)decompressionOutputRefCon;
    (void)sourceFrameRefCon;
    (void)infoFlags;
    (void)presentationTimeStamp;
    (void)presentationDuration;
    if (cbStatus != noErr || !imageBuffer) return;
    @autoreleasepool {
        VCamH264PixelBufferHandler pbHandler = nil;
        VCamH264FrameHandler handler = nil;
        @synchronized (sLock) {
            pbHandler = [sPixelBufferHandler copy];
            handler = [sHandler copy];
        }
        if (pbHandler) {
            pbHandler(imageBuffer);
            return;
        }
        if (!handler) return;
        CIImage *image = [CIImage imageWithCVPixelBuffer:imageBuffer];
        CGRect extent = image.extent;
        if (CGRectIsEmpty(extent) || CGRectIsInfinite(extent)) return;
        image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
        handler(image);
    }
}

static BOOL VCamH264EnsureSession(void) {
    if (sSession && sFormatDesc) return YES;
    if (sSPS.length < 4 || sPPS.length < 1) return NO;

    const uint8_t *parameterSetPointers[2] = { sSPS.bytes, sPPS.bytes };
    const size_t parameterSetSizes[2] = { sSPS.length, sPPS.length };
    CMVideoFormatDescriptionRef format = NULL;
    OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault,
                                                                          2,
                                                                          parameterSetPointers,
                                                                          parameterSetSizes,
                                                                          4,
                                                                          &format);
    if (status != noErr || !format) {
        VCamPublishDecoderDetail([NSString stringWithFormat:@"H.264 参数集无效：%d", (int)status]);
        return NO;
    }

    VTDecompressionOutputCallbackRecord callback = {
        .decompressionOutputCallback = VCamH264DecompressionOutputCallback,
        .decompressionOutputRefCon = NULL
    };

    // BGRA matches the HLS VideoOutput path and avoids an extra NV12→RGB hop
    // before JPEG publish.
    NSDictionary *destAttrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES
    };
    VTDecompressionSessionRef session = NULL;
    status = VTDecompressionSessionCreate(kCFAllocatorDefault,
                                          format,
                                          NULL,
                                          (__bridge CFDictionaryRef)destAttrs,
                                          &callback,
                                          &session);
    if (status != noErr || !session) {
        CFRelease(format);
        VCamPublishDecoderDetail([NSString stringWithFormat:@"VideoToolbox 创建失败：%d", (int)status]);
        return NO;
    }

    VCamH264DestroySession();
    sFormatDesc = format;
    sSession = session;
    VCamPublishDecoderDetail(@"裸 H.264 VideoToolbox 已就绪");
    return YES;
}

static uint32_t VCamH264ReadBits(const uint8_t *data, size_t length, size_t *bitPos, uint32_t count) {
    uint32_t value = 0;
    for (uint32_t i = 0; i < count; i++) {
        size_t pos = *bitPos;
        size_t byteIndex = pos / 8;
        if (byteIndex >= length) break;
        uint8_t bit = (data[byteIndex] >> (7 - (pos % 8))) & 1;
        value = (value << 1) | bit;
        (*bitPos)++;
    }
    return value;
}

static uint32_t VCamH264ReadUE(const uint8_t *data, size_t length, size_t *bitPos) {
    uint32_t zeros = 0;
    while (*bitPos / 8 < length && VCamH264ReadBits(data, length, bitPos, 1) == 0) {
        zeros++;
        if (zeros > 31) return 0;
    }
    if (zeros == 0) return 0;
    return ((1u << zeros) - 1u) + VCamH264ReadBits(data, length, bitPos, zeros);
}

// first_mb_in_slice == 0 marks the first VCL NAL of a coded picture.
static BOOL VCamH264NALStartsNewPicture(NSData *nal) {
    if (nal.length < 2) return YES;
    const uint8_t *bytes = nal.bytes;
    uint8_t nalType = bytes[0] & 0x1F;
    if (nalType != 1 && nalType != 5) return NO;
    size_t bitPos = 8; // past NAL header
    uint32_t firstMB = VCamH264ReadUE(bytes, nal.length, &bitPos);
    return firstMB == 0;
}

static void VCamH264ResetAccessUnit(void) {
    [sAccessUnit removeAllObjects];
    sAccessUnitHasIDR = NO;
}

static BOOL VCamH264DecodeAccessUnit(void) {
    if (sAccessUnit.count == 0) return YES;
    BOOL isIDR = sAccessUnitHasIDR;
    if (!sSeenIDR && !isIDR) {
        VCamH264ResetAccessUnit();
        return YES;
    }
    if (!VCamH264EnsureSession()) {
        VCamH264ResetAccessUnit();
        return NO;
    }

    NSUInteger total = 0;
    for (NSData *nal in sAccessUnit) total += 4 + nal.length;
    NSMutableData *avcc = [NSMutableData dataWithCapacity:total];
    for (NSData *nal in sAccessUnit) {
        uint32_t nalLength = (uint32_t)nal.length;
        uint32_t beLength = CFSwapInt32HostToBig(nalLength);
        [avcc appendBytes:&beLength length:4];
        [avcc appendData:nal];
    }
    VCamH264ResetAccessUnit();

    CMBlockBufferRef block = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,
                                                         NULL,
                                                         avcc.length,
                                                         kCFAllocatorDefault,
                                                         NULL,
                                                         0,
                                                         avcc.length,
                                                         kCMBlockBufferAssureMemoryNowFlag,
                                                         &block);
    if (status != noErr || !block) return NO;
    status = CMBlockBufferReplaceDataBytes(avcc.bytes, block, 0, avcc.length);
    if (status != noErr) {
        CFRelease(block);
        return NO;
    }

    CMSampleBufferRef sample = NULL;
    size_t sampleSize = avcc.length;
    status = CMSampleBufferCreateReady(kCFAllocatorDefault,
                                       block,
                                       sFormatDesc,
                                       1,
                                       0,
                                       NULL,
                                       1,
                                       &sampleSize,
                                       &sample);
    CFRelease(block);
    if (status != noErr || !sample) return NO;

    // Sync decode keeps presentation order and avoids burst callbacks that
    // only get drop-newest'd into stuttery JPEG publishes.
    VTDecodeFrameFlags flags = 0;
    VTDecodeInfoFlags infoFlags = 0;
    status = VTDecompressionSessionDecodeFrame(sSession, sample, flags, NULL, &infoFlags);
    CFRelease(sample);
    if (status != noErr) {
        if (status == kVTInvalidSessionErr) {
            VCamH264DestroySession();
            sSeenIDR = NO;
            sBadDataStreak = 0;
        } else if (status == kVTVideoDecoderBadDataErr) {
            // One bad AU should not tear down the whole session — that used to
            // clear sSeenIDR and produce a soft conceal frame at the next GOP.
            sBadDataStreak++;
            if (sBadDataStreak >= 8) {
                VCamH264DestroySession();
                sSeenIDR = NO;
                sBadDataStreak = 0;
            }
        } else {
            sBadDataStreak = 0;
        }
        VCamPublishDecoderDetail([NSString stringWithFormat:@"H.264 解码错误：%d", (int)status]);
        return NO;
    }
    if (isIDR) sSeenIDR = YES;
    sBadDataStreak = 0;
    return YES;
}

static BOOL VCamH264HandleNAL(NSData *nalWithStartCode) {
    NSUInteger payloadOffset = 0;
    NSData *nal = VCamH264NALWithoutStartCode(nalWithStartCode.bytes, nalWithStartCode.length, &payloadOffset);
    if (nal.length < 1) return NO;
    const uint8_t *payload = nal.bytes;
    uint8_t nalType = payload[0] & 0x1F;

    if (nalType == 7) { // SPS
        if (sSPS.length && [sSPS isEqualToData:nal]) return YES; // in-band repeat
        VCamH264DecodeAccessUnit(); // flush prior picture before format change
        sSPS = [nal copy];
        VCamH264DestroySession();
        sSeenIDR = NO;
        sBadDataStreak = 0;
        return YES;
    }
    if (nalType == 8) { // PPS
        if (sPPS.length && [sPPS isEqualToData:nal]) return YES;
        VCamH264DecodeAccessUnit();
        sPPS = [nal copy];
        VCamH264DestroySession();
        sSeenIDR = NO;
        sBadDataStreak = 0;
        return YES;
    }
    if (nalType == 9) { // AUD — end of previous access unit
        return VCamH264DecodeAccessUnit();
    }
    if (nalType != 1 && nalType != 5) return YES; // SEI / filler / etc.

    if (!sAccessUnit) sAccessUnit = [NSMutableArray array];
    if (sAccessUnit.count > 0 && VCamH264NALStartsNewPicture(nal)) {
        if (!VCamH264DecodeAccessUnit()) {
            // Still start the new picture; drop the failed AU only.
        }
    }
    [sAccessUnit addObject:nal];
    if (nalType == 5) sAccessUnitHasIDR = YES;
    // Cap runaway slice counts from a corrupt stream.
    if (sAccessUnit.count >= 32) return VCamH264DecodeAccessUnit();
    return YES;
}

static void VCamH264ConsumeBuffer(void) {
    NSMutableArray<NSData *> *nals = nil;
    BOOL overflowed = NO;

    // Scan and slice sRecvBuffer entirely under sLock so VCamH264TCPStop()
    // cannot mutate the backing storage mid-scan.
    @synchronized (sLock) {
        if (!sRecvBuffer || sRecvBuffer.length < 4) return;
        const uint8_t *bytes = (const uint8_t *)sRecvBuffer.bytes;
        NSUInteger length = sRecvBuffer.length;
        NSUInteger searchFrom = 0;

        NSMutableArray<NSNumber *> *starts = [NSMutableArray array];
        while (searchFrom + 3 < length) {
            if (bytes[searchFrom] == 0 && bytes[searchFrom + 1] == 0) {
                if (bytes[searchFrom + 2] == 1) {
                    [starts addObject:@(searchFrom)];
                    searchFrom += 3;
                    continue;
                }
                if (searchFrom + 3 < length && bytes[searchFrom + 2] == 0 && bytes[searchFrom + 3] == 1) {
                    [starts addObject:@(searchFrom)];
                    searchFrom += 4;
                    continue;
                }
            }
            searchFrom++;
        }

        if (starts.count < 2) {
            if (starts.count == 1) {
                NSUInteger start = starts.firstObject.unsignedIntegerValue;
                if (start > 0 && start < sRecvBuffer.length) {
                    [sRecvBuffer replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
                }
            } else if (sRecvBuffer.length > 4) {
                NSUInteger keep = 3;
                [sRecvBuffer replaceBytesInRange:NSMakeRange(0, sRecvBuffer.length - keep) withBytes:NULL length:0];
            }
            if (sRecvBuffer.length > kVCamH264BufferCap) {
                [sRecvBuffer setLength:0];
                overflowed = YES;
            }
        } else {
            NSUInteger consumed = 0;
            nals = [NSMutableArray arrayWithCapacity:starts.count - 1];
            for (NSUInteger i = 0; i + 1 < starts.count; i++) {
                NSUInteger start = starts[i].unsignedIntegerValue;
                NSUInteger end = starts[i + 1].unsignedIntegerValue;
                if (end <= start) continue;
                [nals addObject:[sRecvBuffer subdataWithRange:NSMakeRange(start, end - start)]];
                consumed = end;
            }
            if (consumed > 0 && consumed <= sRecvBuffer.length) {
                [sRecvBuffer replaceBytesInRange:NSMakeRange(0, consumed) withBytes:NULL length:0];
            }
            if (sRecvBuffer.length > kVCamH264BufferCap) {
                [sRecvBuffer setLength:0];
                overflowed = YES;
            }
        }
    }

    if (overflowed) {
        sSeenIDR = NO;
        sBadDataStreak = 0;
        VCamH264ResetAccessUnit();
        VCamPublishDecoderDetail(@"H.264 缓冲溢出，等待下一关键帧");
        return;
    }
    if (nals.count == 0) return;
    for (NSData *nal in nals) {
        VCamH264HandleNAL(nal);
    }
}

static int VCamH264Connect(NSString *host, uint16_t port) {
    struct addrinfo hints = {0};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char portText[16];
    snprintf(portText, sizeof(portText), "%u", port);
    struct addrinfo *result = NULL;
    int gai = getaddrinfo(host.UTF8String, portText, &hints, &result);
    if (gai != 0 || !result) return -1;

    int fd = -1;
    for (struct addrinfo *ai = result; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        if (connect(fd, ai->ai_addr, ai->ai_addrlen) == 0) break;
        close(fd);
        fd = -1;
    }
    freeaddrinfo(result);
    return fd;
}

static void VCamH264ReadLoop(void) {
    while (YES) {
        NSString *host = nil;
        uint16_t port = 9000;
        @synchronized (sLock) {
            if (!sWantRun) {
                sRunning = NO;
                return;
            }
            sRunning = YES;
            host = [sHost copy];
            port = sPort;
        }
        if (host.length == 0) {
            [NSThread sleepForTimeInterval:kVCamH264ReconnectSeconds];
            continue;
        }

        VCamPublishDecoderDetail([NSString stringWithFormat:@"正在连接裸 H.264 %@:%u", host, port]);
        int fd = VCamH264Connect(host, port);
        if (fd < 0) {
            VCamPublishDecoderDetail(@"裸 H.264 TCP 连接失败，重试中");
            [NSThread sleepForTimeInterval:kVCamH264ReconnectSeconds];
            continue;
        }

        @synchronized (sLock) {
            sSocketFD = fd;
        }
        VCamPublishDecoderDetail([NSString stringWithFormat:@"已连接裸 H.264 %@:%u，等待 SPS/IDR", host, port]);

        uint8_t chunk[64 * 1024];
        while (YES) {
            @synchronized (sLock) {
                if (!sWantRun) break;
                // Endpoint changed — drop and reconnect to the new host/port.
                if (![host isEqualToString:sHost] || port != sPort) break;
            }
            ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
            if (n == 0) {
                VCamPublishDecoderDetail(@"裸 H.264 对端关闭，重连中");
                break;
            }
            if (n < 0) {
                if (errno == EINTR) continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK) continue;
                VCamPublishDecoderDetail([NSString stringWithFormat:@"裸 H.264 读取失败：%d", errno]);
                break;
            }
            @synchronized (sLock) {
                if (!sRecvBuffer) sRecvBuffer = [NSMutableData data];
                [sRecvBuffer appendBytes:chunk length:(NSUInteger)n];
            }
            dispatch_sync(sDecodeQueue, ^{
                @autoreleasepool {
                    VCamH264ConsumeBuffer();
                }
            });
        }

        BOOL shouldSleep = NO;
        @synchronized (sLock) {
            VCamH264CloseSocket();
            [sRecvBuffer setLength:0];
            shouldSleep = sWantRun && [host isEqualToString:sHost] && port == sPort;
        }
        dispatch_async(sDecodeQueue, ^{
            @autoreleasepool {
                VCamH264DestroySession();
                sSPS = nil;
                sPPS = nil;
                sSeenIDR = NO;
                sBadDataStreak = 0;
                VCamH264ResetAccessUnit();
            }
        });
        if (shouldSleep) {
            [NSThread sleepForTimeInterval:kVCamH264ReconnectSeconds];
        }
    }
}

BOOL VCamH264URLIsRawStream(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"h264"] || [scheme isEqualToString:@"tcp"]) return url.host.length > 0;
    // Bare host:9000 without path → treat as raw H.264 convenience form.
    if (([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
        url.port.unsignedIntegerValue == 9000 &&
        (url.path.length == 0 || [url.path isEqualToString:@"/"])) {
        return YES;
    }
    return NO;
}

static void VCamH264TCPStartInternal(NSURL *url,
                                     VCamH264FrameHandler imageHandler,
                                     VCamH264PixelBufferHandler pbHandler) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sLock = [[NSObject alloc] init];
        sNetQueue = dispatch_queue_create("com.tinysweet.vcam.h264-tcp", DISPATCH_QUEUE_SERIAL);
        sDecodeQueue = dispatch_queue_create("com.tinysweet.vcam.h264-decode", DISPATCH_QUEUE_SERIAL);
    });

    if (!url.host.length || (!imageHandler && !pbHandler)) return;
    uint16_t port = url.port ? url.port.unsignedShortValue : 9000;
    NSString *host = [url.host copy];
    NSString *endpoint = [NSString stringWithFormat:@"%@:%u", host, port];
    BOOL launchLoop = NO;

    @synchronized (sLock) {
        if (sWantRun && [endpoint isEqualToString:sEndpoint] && (sHandler || sPixelBufferHandler)) {
            sHandler = [imageHandler copy];
            sPixelBufferHandler = [pbHandler copy];
            return;
        }
        sWantRun = YES;
        sHost = host;
        sPort = port;
        sEndpoint = endpoint;
        sHandler = [imageHandler copy];
        sPixelBufferHandler = [pbHandler copy];
        sRecvBuffer = [NSMutableData data];
        VCamH264CloseSocket();
        if (!sRunning) {
            sRunning = YES;
            launchLoop = YES;
        }
    }
    dispatch_async(sDecodeQueue, ^{
        @autoreleasepool {
            VCamH264DestroySession();
            sSPS = nil;
            sPPS = nil;
            sSeenIDR = NO;
            sBadDataStreak = 0;
            VCamH264ResetAccessUnit();
        }
    });

    if (launchLoop) {
        dispatch_async(sNetQueue, ^{
            for (;;) {
                VCamH264ReadLoop();
                BOOL again = NO;
                @synchronized (sLock) {
                    // Start may have flipped sWantRun back on while we were exiting.
                    if (sWantRun && !sRunning) {
                        sRunning = YES;
                        again = YES;
                    }
                }
                if (!again) break;
            }
        });
    }
}

void VCamH264TCPStart(NSURL *url, VCamH264FrameHandler handler) {
    VCamH264TCPStartInternal(url, handler, nil);
}

void VCamH264TCPStartPixelBuffer(NSURL *url, VCamH264PixelBufferHandler handler) {
    VCamH264TCPStartInternal(url, nil, handler);
}

void VCamH264TCPStop(void) {
    if (!sLock) return;
    @synchronized (sLock) {
        sWantRun = NO;
        sHandler = nil;
        sPixelBufferHandler = nil;
        sEndpoint = nil;
        sHost = nil;
        VCamH264CloseSocket();
        [sRecvBuffer setLength:0];
        // sRunning cleared by the read loop when it exits.
    }
    if (sDecodeQueue) {
        dispatch_async(sDecodeQueue, ^{
            @autoreleasepool {
                VCamH264DestroySession();
                sSPS = nil;
                sPPS = nil;
                sSeenIDR = NO;
                sBadDataStreak = 0;
                VCamH264ResetAccessUnit();
            }
        });
    }
}

BOOL VCamH264TCPIsActive(void) {
    @synchronized (sLock) {
        return sWantRun;
    }
}
