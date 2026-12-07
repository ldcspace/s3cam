#import "webrtc_whep_decoder.h"
#import "vcam_shared.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>
#import <VideoToolbox/VideoToolbox.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>

#ifndef VCAM_ENABLE_WEBRTC
#define VCAM_ENABLE_WEBRTC 0
#endif

#if VCAM_ENABLE_WEBRTC
#include <rtc/rtc.h>
#endif

BOOL VCamWHEPURLIsWebRTC(NSURL *url) {
    if (!url || url.host.length == 0) return NO;
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:@"whep"] || [scheme isEqualToString:@"wheps"]) {
        return YES;
    }
    if ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) {
        NSString *lowerPath = url.path.lowercaseString ?: @"";
        while (lowerPath.length > 1 && [lowerPath hasSuffix:@"/"]) {
            lowerPath = [lowerPath substringToIndex:lowerPath.length - 1];
        }
        if ([lowerPath hasSuffix:@"/whep"] || [lowerPath isEqualToString:@"/whep"]) {
            return YES;
        }
        // MediaMTX default WebRTC port 8889 convenience form (non-HLS path).
        if (url.port.unsignedIntegerValue == 8889 && ![lowerPath hasSuffix:@".m3u8"]) {
            return YES;
        }
    }
    return NO;
}

#if !VCAM_ENABLE_WEBRTC

void VCamWHEPStart(NSURL *url, VCamWHEPFrameHandler handler) {
    (void)url;
    (void)handler;
    VCamPublishDecoderDetail(@"当前构建未启用 WebRTC WHEP 支持");
}

void VCamWHEPStop(void) {}

BOOL VCamWHEPIsActive(void) { return NO; }

#else

static NSURL *VCamWHEPNormalizedHTTPURL(NSURL *input) {
    NSURLComponents *c = [NSURLComponents componentsWithURL:input resolvingAgainstBaseURL:NO];
    if (!c || c.host.length == 0) return nil;

    NSString *scheme = c.scheme.lowercaseString;
    if ([scheme isEqualToString:@"whep"]) {
        c.scheme = @"http";
        if (!c.port) c.port = @8889;
    } else if ([scheme isEqualToString:@"wheps"]) {
        c.scheme = @"https";
    }

    NSString *path = c.path ?: @"";
    while (path.length > 1 && [path hasSuffix:@"/"]) {
        path = [path substringToIndex:path.length - 1];
    }
    if (path.length == 0 || [path isEqualToString:@"/"]) {
        path = @"/vcam/whep";
    } else if (![path.lowercaseString hasSuffix:@"/whep"]) {
        path = [path stringByAppendingString:@"/whep"];
    }
    c.path = path;
    return c.URL;
}

static dispatch_queue_t sControlQueue = nil;
static dispatch_queue_t sDecodeQueue = nil;
static NSObject *sLock = nil;
static NSURLSession *sHTTPSession = nil;

static BOOL sWantRun = NO;
static NSString *sActiveURLKey = nil;
static NSURL *sActiveHTTPURL = nil;
static NSURL *sResourceLocationURL = nil;
static VCamWHEPFrameHandler sFrameHandler = nil;

static uint64_t sSessionGen = 0;
static int sPeerConnection = -1;
static int sVideoTrack = -1;
static BOOL sOfferPosted = NO;
static NSUInteger sReconnectAttempts = 0;
static CFTimeInterval sLastPLIAt = 0.0;
static _Atomic int sPendingDecodeCount = 0;

// VideoToolbox + RFC 6184 RTP depacketizer state (accessed exclusively on sDecodeQueue)
static NSData *sSPS = nil;
static NSData *sPPS = nil;
static CMVideoFormatDescriptionRef sFormatDesc = NULL;
static VTDecompressionSessionRef sVTSession = NULL;
static BOOL sSeenIDR = NO;
static NSUInteger sBadDataStreak = 0;

static NSMutableData *sRtpAUBuffer = nil;
static BOOL sHasRtpTimestamp = NO;
static uint32_t sCurrentRtpTimestamp = 0;
static NSMutableData *sFuBuffer = nil;
static BOOL sFuActive = NO;
static uint16_t sFuLastSeq = 0;
static BOOL sHasLastRtpSeq = NO;
static uint16_t sLastRtpSeq = 0;

static void VCamWHEPEnsureInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sLock = [[NSObject alloc] init];
        sControlQueue = dispatch_queue_create("com.tinysweet.vcam.whep-control", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_attr_t decAttr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        sDecodeQueue = dispatch_queue_create("com.tinysweet.vcam.whep-decode", decAttr);

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 6.0;
        cfg.timeoutIntervalForResource = 10.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        sHTTPSession = [NSURLSession sessionWithConfiguration:cfg];

        rtcInitLogger(RTC_LOG_WARNING, NULL);
        rtcPreload();
    });
}

static void VCamWHEPRequestKeyframeThrottled(uint64_t expectedGen) {
    CFTimeInterval now = CACurrentMediaTime();
    BOOL shouldRequest = NO;
    @synchronized (sLock) {
        if (!sWantRun || expectedGen != sSessionGen || sVideoTrack < 0) return;
        if (now - sLastPLIAt < 0.5) return;
        sLastPLIAt = now;
        shouldRequest = YES;
    }
    if (!shouldRequest || !sControlQueue) return;
    dispatch_async(sControlQueue, ^{
        int tr = -1;
        @synchronized (sLock) {
            if (!sWantRun || expectedGen != sSessionGen || sVideoTrack < 0) return;
            tr = sVideoTrack;
        }
        if (tr >= 0) {
            rtcRequestKeyframe(tr);
        }
    });
}

static void VCamWHEPDestroyVTOnDecodeQueue(BOOL resetParams) {
    if (sVTSession) {
        VTDecompressionSessionInvalidate(sVTSession);
        CFRelease(sVTSession);
        sVTSession = NULL;
    }
    if (sFormatDesc) {
        CFRelease(sFormatDesc);
        sFormatDesc = NULL;
    }
    sBadDataStreak = 0;
    if (resetParams) {
        sSPS = nil;
        sPPS = nil;
        sSeenIDR = NO;
        [sRtpAUBuffer setLength:0];
        sHasRtpTimestamp = NO;
        sCurrentRtpTimestamp = 0;
        [sFuBuffer setLength:0];
        sFuActive = NO;
        sFuLastSeq = 0;
        sHasLastRtpSeq = NO;
        sLastRtpSeq = 0;
    }
}

static void VCamWHEPVTOutputCallback(void *decompressionOutputRefCon,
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

    VCamWHEPFrameHandler handler = nil;
    @synchronized (sLock) {
        if (sWantRun) handler = sFrameHandler;
    }
    if (handler) {
        handler(imageBuffer);
    }
}

static BOOL VCamWHEPEnsureVTOnDecodeQueue(void) {
    if (sVTSession && sFormatDesc) return YES;
    if (sSPS.length < 4 || sPPS.length < 1) return NO;

    const uint8_t *ptrs[2] = { sSPS.bytes, sPPS.bytes };
    const size_t sizes[2] = { sSPS.length, sPPS.length };
    CMVideoFormatDescriptionRef format = NULL;
    OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault,
                                                                          2,
                                                                          ptrs,
                                                                          sizes,
                                                                          4,
                                                                          &format);
    if (status != noErr || !format) {
        VCamPublishDecoderDetail([NSString stringWithFormat:@"WebRTC H.264 参数集无效：%d", (int)status]);
        return NO;
    }

    VTDecompressionOutputCallbackRecord callback = {
        .decompressionOutputCallback = VCamWHEPVTOutputCallback,
        .decompressionOutputRefCon = NULL
    };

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
        VCamPublishDecoderDetail([NSString stringWithFormat:@"WebRTC VideoToolbox 创建失败：%d", (int)status]);
        return NO;
    }

    VCamWHEPDestroyVTOnDecodeQueue(NO);
    sFormatDesc = format;
    sVTSession = session;
    VCamPublishDecoderDetail(@"WebRTC WHEP VideoToolbox 已就绪");
    return YES;
}

// Parse optional sprop-parameter-sets=<b64-sps>,<b64-pps> from SDP Answer so
// VideoToolbox can initialize immediately even before an in-band SPS/PPS arrives.
static void VCamWHEPSeedSpropFromSDP(NSString *sdp, uint64_t expectedGen) {
    if (sdp.length == 0) return;
    NSRange keyRange = [sdp rangeOfString:@"sprop-parameter-sets=" options:NSCaseInsensitiveSearch];
    if (keyRange.location == NSNotFound) return;
    NSString *tail = [sdp substringFromIndex:NSMaxRange(keyRange)];
    NSCharacterSet *delim = [NSCharacterSet characterSetWithCharactersInString:@";\r\n "];
    NSRange endRange = [tail rangeOfCharacterFromSet:delim];
    NSString *value = (endRange.location != NSNotFound) ? [tail substringToIndex:endRange.location] : tail;
    NSArray<NSString *> *parts = [value componentsSeparatedByString:@","];
    if (parts.count < 2) return;

    NSData *sps = nil;
    NSData *pps = nil;
    for (NSString *part in parts) {
        NSData *nal = [[NSData alloc] initWithBase64EncodedString:part options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (nal.length < 1) continue;
        uint8_t nalType = ((const uint8_t *)nal.bytes)[0] & 0x1F;
        if (nalType == 7 && nal.length >= 4 && !sps) sps = nal;
        else if (nalType == 8 && nal.length >= 1 && !pps) pps = nal;
    }
    if (!sps || !pps) return;

    dispatch_async(sDecodeQueue, ^{
        @synchronized (sLock) {
            if (!sWantRun || expectedGen != sSessionGen) return;
        }
        if (!sSPS) sSPS = sps;
        if (!sPPS) sPPS = pps;
    });
}

// Decode a complete Annex-B Access Unit emitted by libdatachannel's H264RtpDepacketizer.
static void VCamWHEPDecodeAccessUnitOnDecodeQueue(NSData *annexBFrame, uint64_t expectedGen) {
    @synchronized (sLock) {
        if (!sWantRun || expectedGen != sSessionGen) return;
    }

    const uint8_t *bytes = (const uint8_t *)annexBFrame.bytes;
    NSUInteger length = annexBFrame.length;
    if (!bytes || length < 5) return;

    // Collect start-code positions (00 00 00 01 or 00 00 01).
    NSMutableArray<NSValue *> *nalRanges = [NSMutableArray array];
    NSUInteger i = 0;
    NSUInteger currentPayloadStart = NSNotFound;
    while (i + 3 <= length) {
        NSUInteger scLen = 0;
        if (bytes[i] == 0 && bytes[i + 1] == 0) {
            if (bytes[i + 2] == 1) {
                scLen = 3;
            } else if (i + 4 <= length && bytes[i + 2] == 0 && bytes[i + 3] == 1) {
                scLen = 4;
            }
        }
        if (scLen > 0) {
            if (currentPayloadStart != NSNotFound && i > currentPayloadStart) {
                [nalRanges addObject:[NSValue valueWithRange:NSMakeRange(currentPayloadStart, i - currentPayloadStart)]];
            }
            i += scLen;
            currentPayloadStart = i;
            continue;
        }
        i++;
    }
    if (currentPayloadStart != NSNotFound && length > currentPayloadStart) {
        [nalRanges addObject:[NSValue valueWithRange:NSMakeRange(currentPayloadStart, length - currentPayloadStart)]];
    }
    if (nalRanges.count == 0) return;

    NSMutableData *avcc = [NSMutableData dataWithCapacity:length + 16];
    BOOL hasIDR = NO;
    NSUInteger vclCount = 0;

    for (NSValue *rangeVal in nalRanges) {
        NSRange r = rangeVal.rangeValue;
        if (r.length == 0 || NSMaxRange(r) > length) continue;
        const uint8_t *nalPtr = bytes + r.location;
        uint8_t nalType = nalPtr[0] & 0x1F;

        if (nalType == 7) { // SPS
            NSData *sps = [NSData dataWithBytes:nalPtr length:r.length];
            if (!sSPS || ![sSPS isEqualToData:sps]) {
                sSPS = sps;
                VCamWHEPDestroyVTOnDecodeQueue(NO);
                sSeenIDR = NO;
            }
            continue;
        }
        if (nalType == 8) { // PPS
            NSData *pps = [NSData dataWithBytes:nalPtr length:r.length];
            if (!sPPS || ![sPPS isEqualToData:pps]) {
                sPPS = pps;
                VCamWHEPDestroyVTOnDecodeQueue(NO);
                sSeenIDR = NO;
            }
            continue;
        }
        if (nalType != 1 && nalType != 5) continue; // skip SEI/AUD/etc.

        if (nalType == 5) hasIDR = YES;
        uint32_t beLen = CFSwapInt32HostToBig((uint32_t)r.length);
        [avcc appendBytes:&beLen length:4];
        [avcc appendBytes:nalPtr length:r.length];
        vclCount++;
    }

    if (vclCount == 0) return;
    if (hasIDR) sSeenIDR = YES;
    if (!sSeenIDR) {
        VCamWHEPRequestKeyframeThrottled(expectedGen);
        return;
    }
    if (!VCamWHEPEnsureVTOnDecodeQueue()) {
        VCamWHEPRequestKeyframeThrottled(expectedGen);
        return;
    }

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
    if (status != noErr || !block) return;

    status = CMBlockBufferReplaceDataBytes(avcc.bytes, block, 0, avcc.length);
    if (status != noErr) {
        CFRelease(block);
        return;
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
    if (status != noErr || !sample) return;

    VTDecodeFrameFlags flags = 0; // synchronous decode for zero reorder latency (bf=0)
    VTDecodeInfoFlags infoFlags = 0;
    status = VTDecompressionSessionDecodeFrame(sVTSession, sample, flags, NULL, &infoFlags);
    CFRelease(sample);

    if (status != noErr) {
        if (status == kVTInvalidSessionErr) {
            VCamWHEPDestroyVTOnDecodeQueue(NO);
            sSeenIDR = NO;
            VCamWHEPRequestKeyframeThrottled(expectedGen);
        } else if (status == kVTVideoDecoderBadDataErr) {
            sBadDataStreak++;
            if (sBadDataStreak >= 6) {
                VCamWHEPDestroyVTOnDecodeQueue(NO);
                sSeenIDR = NO;
                VCamWHEPRequestKeyframeThrottled(expectedGen);
            }
        }
        VCamPublishDecoderDetail([NSString stringWithFormat:@"WebRTC H.264 解码错误：%d（已请求关键帧）", (int)status]);
        return;
    }
    sBadDataStreak = 0;
}

static void VCamWHEPDeleteRemoteResource(NSURL *locationURL) {
    if (!locationURL) return;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:locationURL];
    req.HTTPMethod = @"DELETE";
    req.timeoutInterval = 3.0;
    [[sHTTPSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        (void)d; (void)r; (void)e;
    }] resume];
}

static void VCamWHEPTeardownSessionOnControlQueue(BOOL clearTarget) {
    int pc = -1;
    int tr = -1;
    NSURL *loc = nil;
    @synchronized (sLock) {
        sSessionGen++;
        pc = sPeerConnection;
        tr = sVideoTrack;
        sPeerConnection = -1;
        sVideoTrack = -1;
        sOfferPosted = NO;
        loc = sResourceLocationURL;
        sResourceLocationURL = nil;
        if (clearTarget) {
            sWantRun = NO;
            sActiveURLKey = nil;
            sActiveHTTPURL = nil;
            sFrameHandler = nil;
            sReconnectAttempts = 0;
        }
    }

    if (tr >= 0) {
        rtcSetMessageCallback(tr, NULL);
        rtcSetOpenCallback(tr, NULL);
        rtcDeleteTrack(tr);
    }
    if (pc >= 0) {
        rtcSetStateChangeCallback(pc, NULL);
        rtcSetIceStateChangeCallback(pc, NULL);
        rtcSetGatheringStateChangeCallback(pc, NULL);
        rtcClosePeerConnection(pc);
        rtcDeletePeerConnection(pc);
    }
    VCamWHEPDeleteRemoteResource(loc);

    dispatch_async(sDecodeQueue, ^{
        VCamWHEPDestroyVTOnDecodeQueue(YES);
    });
}

static void VCamWHEPConnectOnControlQueue(void);

static void VCamWHEPScheduleReconnectOnControlQueue(uint64_t failedGen, NSString *reason) {
    BOOL shouldRetry = NO;
    CFTimeInterval delay = 1.5;
    @synchronized (sLock) {
        if (!sWantRun || failedGen != sSessionGen) return;
        sReconnectAttempts++;
        delay = MIN(8.0, 1.5 * (double)sReconnectAttempts);
        shouldRetry = YES;
    }
    if (!shouldRetry) return;

    VCamPublishDecoderDetail([NSString stringWithFormat:@"%@，%.1f 秒后重连 WebRTC", reason ?: @"WebRTC 连接中断", delay]);
    VCamWHEPTeardownSessionOnControlQueue(NO);

    uint64_t nextGen = 0;
    @synchronized (sLock) {
        nextGen = sSessionGen;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * (double)NSEC_PER_SEC)),
                   sControlQueue, ^{
        @synchronized (sLock) {
            if (!sWantRun || nextGen != sSessionGen) return;
        }
        VCamWHEPConnectOnControlQueue();
    });
}

static void VCamWHEPPostOfferOnControlQueue(uint64_t expectedGen) {
    int pc = -1;
    NSURL *whepURL = nil;
    @synchronized (sLock) {
        if (!sWantRun || expectedGen != sSessionGen || sOfferPosted || sPeerConnection < 0) return;
        sOfferPosted = YES;
        pc = sPeerConnection;
        whepURL = sActiveHTTPURL;
    }
    if (pc < 0 || !whepURL) return;

    char sdpBuf[32768];
    int len = rtcGetLocalDescription(pc, sdpBuf, (int)sizeof(sdpBuf));
    if (len <= 0) {
        VCamWHEPScheduleReconnectOnControlQueue(expectedGen, @"WebRTC 无法生成本地 SDP Offer");
        return;
    }

    NSData *offerData = [NSData dataWithBytes:sdpBuf length:(NSUInteger)strlen(sdpBuf)];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:whepURL];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/sdp" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/sdp" forHTTPHeaderField:@"Accept"];
    req.HTTPBody = offerData;

    VCamPublishDecoderDetail([NSString stringWithFormat:@"正在向 MediaMTX WHEP 握手：%@", whepURL.absoluteString]);

    NSURLSessionDataTask *task = [sHTTPSession dataTaskWithRequest:req
                                                 completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        dispatch_async(sControlQueue, ^{
            NSHTTPURLResponse *httpResp = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
            NSInteger code = httpResp.statusCode;
            NSString *location = [httpResp valueForHTTPHeaderField:@"Location"];
            NSURL *resolvedLoc = (location.length > 0) ? [NSURL URLWithString:location relativeToURL:whepURL].absoluteURL : nil;

            BOOL stillValid = NO;
            @synchronized (sLock) {
                stillValid = (sWantRun && expectedGen == sSessionGen && sPeerConnection == pc);
            }
            if (!stillValid) {
                if (code >= 200 && code < 300 && resolvedLoc) {
                    VCamWHEPDeleteRemoteResource(resolvedLoc);
                }
                return;
            }
            if (error) {
                VCamWHEPScheduleReconnectOnControlQueue(expectedGen,
                    [NSString stringWithFormat:@"WHEP 请求失败：%@", error.localizedDescription ?: @"网络错误"]);
                return;
            }
            if (code < 200 || code >= 300 || data.length == 0) {
                if (code >= 200 && code < 300 && resolvedLoc) {
                    VCamWHEPDeleteRemoteResource(resolvedLoc);
                }
                NSString *errBody = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
                if (errBody.length > 80) errBody = [errBody substringToIndex:80];
                VCamWHEPScheduleReconnectOnControlQueue(expectedGen,
                    [NSString stringWithFormat:@"MediaMTX WHEP 返回 HTTP %ld %@", (long)code, errBody ?: @""]);
                return;
            }

            if (resolvedLoc) {
                @synchronized (sLock) {
                    if (expectedGen == sSessionGen) sResourceLocationURL = resolvedLoc;
                }
            }

            NSString *answerSDP = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (answerSDP.length == 0) {
                VCamWHEPScheduleReconnectOnControlQueue(expectedGen, @"WHEP Answer SDP 为空");
                return;
            }

            VCamWHEPSeedSpropFromSDP(answerSDP, expectedGen);
            int rc = rtcSetRemoteDescription(pc, answerSDP.UTF8String, "answer");
            if (rc != RTC_ERR_SUCCESS) {
                VCamWHEPScheduleReconnectOnControlQueue(expectedGen,
                    [NSString stringWithFormat:@"WebRTC 应用 Answer SDP 失败（%d）", rc]);
                return;
            }
            VCamPublishDecoderDetail(@"WHEP 握手完成，等待 ICE/DTLS 连通");
        });
    }];
    [task resume];
}

static void RTC_API VCamWHEPGatheringCallback(int pc, rtcGatheringState state, void *ptr) {
    (void)pc;
    uint64_t gen = (uint64_t)(uintptr_t)ptr;
    if (state == RTC_GATHERING_COMPLETE) {
        dispatch_async(sControlQueue, ^{
            VCamWHEPPostOfferOnControlQueue(gen);
        });
    }
}

static void RTC_API VCamWHEPStateCallback(int pc, rtcState state, void *ptr) {
    (void)pc;
    uint64_t gen = (uint64_t)(uintptr_t)ptr;
    dispatch_async(sControlQueue, ^{
        @synchronized (sLock) {
            if (!sWantRun || gen != sSessionGen) return;
        }
        switch (state) {
            case RTC_CONNECTING:
                VCamPublishDecoderDetail(@"WebRTC DTLS/SRTP 连接中…");
                break;
            case RTC_CONNECTED:
                @synchronized (sLock) { sReconnectAttempts = 0; }
                VCamPublishDecoderDetail(@"WebRTC 已连通，请求关键帧（PLI）…");
                VCamWHEPRequestKeyframeThrottled(gen);
                break;
            case RTC_DISCONNECTED:
            case RTC_FAILED:
            case RTC_CLOSED:
                VCamWHEPScheduleReconnectOnControlQueue(gen, @"WebRTC 连接已断开");
                break;
            default:
                break;
        }
    });
}

static void RTC_API VCamWHEPTrackOpenCallback(int tr, void *ptr) {
    (void)tr;
    uint64_t gen = (uint64_t)(uintptr_t)ptr;
    dispatch_async(sControlQueue, ^{
        VCamWHEPRequestKeyframeThrottled(gen);
    });
}

// RFC 6184 H.264 RTP depacketizer (Single NAL, STAP-A, FU-A) running serially on sDecodeQueue.
static void VCamWHEPProcessRtpPacketOnDecodeQueue(NSData *packet, uint64_t expectedGen) {
    @synchronized (sLock) {
        if (!sWantRun || expectedGen != sSessionGen) return;
    }

    const uint8_t *b = (const uint8_t *)packet.bytes;
    NSUInteger len = packet.length;
    if (!b || len < 12) return;

    uint8_t version = (b[0] >> 6) & 0x03;
    if (version != 2) return;

    // Ignore muxed RTCP packets (payload types 72..79).
    uint8_t pt = b[1] & 0x7F;
    if (pt >= 72 && pt <= 79) return;

    BOOL padding = (b[0] & 0x20) != 0;
    BOOL extension = (b[0] & 0x10) != 0;
    NSUInteger csrcCount = b[0] & 0x0F;
    BOOL marker = (b[1] & 0x80) != 0;
    uint16_t seq = (uint16_t)(((uint16_t)b[2] << 8) | (uint16_t)b[3]);
    uint32_t ts = ((uint32_t)b[4] << 24) | ((uint32_t)b[5] << 16) | ((uint32_t)b[6] << 8) | (uint32_t)b[7];

    NSUInteger offset = 12 + csrcCount * 4;
    if (offset > len) return;

    if (extension) {
        if (offset + 4 > len) return;
        uint16_t extWords = (uint16_t)(((uint16_t)b[offset + 2] << 8) | (uint16_t)b[offset + 3]);
        offset += 4 + (NSUInteger)extWords * 4;
        if (offset > len) return;
    }

    NSUInteger end = len;
    if (padding) {
        uint8_t padLen = b[len - 1];
        if (padLen == 0 || offset + padLen > end) return;
        end -= padLen;
    }

    if (!sRtpAUBuffer) sRtpAUBuffer = [NSMutableData dataWithCapacity:256 * 1024];
    if (!sFuBuffer) sFuBuffer = [NSMutableData dataWithCapacity:128 * 1024];

    // Track RTP sequence numbers even for padding-only probe packets (offset == end)
    // so bandwidth probes do not look like packet loss.
    BOOL seqGap = NO;
    if (sHasLastRtpSeq) {
        int16_t delta = (int16_t)(seq - sLastRtpSeq);
        if (delta <= 0) {
            return;
        }
        if (delta > 1) {
            seqGap = YES;
        }
    }
    sHasLastRtpSeq = YES;
    sLastRtpSeq = seq;

    if (seqGap) {
        sSeenIDR = NO;
        [sRtpAUBuffer setLength:0];
        sFuActive = NO;
        [sFuBuffer setLength:0];
        VCamWHEPRequestKeyframeThrottled(expectedGen);
    }
    if (offset >= end) return;

    if (sHasRtpTimestamp && ts != sCurrentRtpTimestamp) {
        if (sFuActive) {
            // Previous frame lost its trailing FU-A fragment; drop and wait for clean IDR.
            sSeenIDR = NO;
            [sRtpAUBuffer setLength:0];
            VCamWHEPRequestKeyframeThrottled(expectedGen);
        } else if (sRtpAUBuffer.length > 0) {
            VCamWHEPDecodeAccessUnitOnDecodeQueue(sRtpAUBuffer, expectedGen);
            [sRtpAUBuffer setLength:0];
        }
        sFuActive = NO;
        [sFuBuffer setLength:0];
    }
    sHasRtpTimestamp = YES;
    sCurrentRtpTimestamp = ts;

    const uint8_t *payload = b + offset;
    NSUInteger payloadLen = end - offset;
    uint8_t headerByte = payload[0];
    uint8_t nalType = headerByte & 0x1F;
    static const uint8_t kStartCode[4] = { 0x00, 0x00, 0x00, 0x01 };

    if (nalType >= 1 && nalType <= 23) {
        // Single NAL unit packet.
        sFuActive = NO;
        [sFuBuffer setLength:0];
        [sRtpAUBuffer appendBytes:kStartCode length:4];
        [sRtpAUBuffer appendBytes:payload length:payloadLen];
    } else if (nalType == 24) {
        // STAP-A aggregation packet (common for SPS + PPS).
        sFuActive = NO;
        [sFuBuffer setLength:0];
        NSUInteger pos = 1;
        while (pos + 2 <= payloadLen) {
            uint16_t naluSize = (uint16_t)(((uint16_t)payload[pos] << 8) | (uint16_t)payload[pos + 1]);
            pos += 2;
            if (naluSize == 0 || pos + naluSize > payloadLen) break;
            [sRtpAUBuffer appendBytes:kStartCode length:4];
            [sRtpAUBuffer appendBytes:(payload + pos) length:naluSize];
            pos += naluSize;
        }
    } else if (nalType == 28 && payloadLen >= 2) {
        // FU-A fragmented NAL unit.
        uint8_t fuHeader = payload[1];
        BOOL startBit = (fuHeader & 0x80) != 0;
        BOOL endBit = (fuHeader & 0x40) != 0;
        uint8_t origType = fuHeader & 0x1F;
        uint8_t reconstructedHeader = (uint8_t)((headerByte & 0xE0) | origType);

        if (startBit) {
            [sFuBuffer setLength:0];
            [sFuBuffer appendBytes:kStartCode length:4];
            [sFuBuffer appendBytes:&reconstructedHeader length:1];
            if (payloadLen > 2) {
                [sFuBuffer appendBytes:(payload + 2) length:(payloadLen - 2)];
            }
            sFuActive = YES;
            sFuLastSeq = seq;
            if (endBit) {
                [sRtpAUBuffer appendData:sFuBuffer];
                [sFuBuffer setLength:0];
                sFuActive = NO;
            }
        } else if (sFuActive) {
            uint16_t expectedSeq = (uint16_t)(sFuLastSeq + 1u);
            if (seq != expectedSeq) {
                // Missing RTP fragment: drop partial NAL, wait for clean IDR (prevent artifacts), and send PLI.
                sSeenIDR = NO;
                sFuActive = NO;
                [sFuBuffer setLength:0];
                [sRtpAUBuffer setLength:0];
                VCamWHEPRequestKeyframeThrottled(expectedGen);
            } else {
                sFuLastSeq = seq;
                if (payloadLen > 2) {
                    [sFuBuffer appendBytes:(payload + 2) length:(payloadLen - 2)];
                }
                if (endBit) {
                    [sRtpAUBuffer appendData:sFuBuffer];
                    [sFuBuffer setLength:0];
                    sFuActive = NO;
                }
            }
        }
    }

    const NSUInteger kMaxRtpBufferBytes = 4u * 1024u * 1024u;
    if (sRtpAUBuffer.length > kMaxRtpBufferBytes || sFuBuffer.length > kMaxRtpBufferBytes) {
        sSeenIDR = NO;
        sFuActive = NO;
        [sRtpAUBuffer setLength:0];
        [sFuBuffer setLength:0];
        VCamWHEPRequestKeyframeThrottled(expectedGen);
        return;
    }

    if (marker) {
        if (sFuActive) {
            sSeenIDR = NO;
            sFuActive = NO;
            [sFuBuffer setLength:0];
            [sRtpAUBuffer setLength:0];
            VCamWHEPRequestKeyframeThrottled(expectedGen);
        } else if (sRtpAUBuffer.length > 0) {
            VCamWHEPDecodeAccessUnitOnDecodeQueue(sRtpAUBuffer, expectedGen);
            [sRtpAUBuffer setLength:0];
            sFuActive = NO;
            [sFuBuffer setLength:0];
        }
    }
}

static void RTC_API VCamWHEPRtpCallback(int tr, const char *data, int size, void *ptr) {
    (void)tr;
    if (!data || size < 12) return;

    @autoreleasepool {
        uint64_t gen = (uint64_t)(uintptr_t)ptr;
        int pending = atomic_fetch_add_explicit(&sPendingDecodeCount, 1, memory_order_acq_rel);
        if (pending > 240) {
            // Extreme queue backlog safeguard.
            atomic_fetch_sub_explicit(&sPendingDecodeCount, 1, memory_order_acq_rel);
            return;
        }

        NSData *copy = [[NSData alloc] initWithBytes:data length:(NSUInteger)size];
        dispatch_async(sDecodeQueue, ^{
            @autoreleasepool {
                VCamWHEPProcessRtpPacketOnDecodeQueue(copy, gen);
            }
            atomic_fetch_sub_explicit(&sPendingDecodeCount, 1, memory_order_acq_rel);
        });
    }
}

static void VCamWHEPConnectOnControlQueue(void) {
    NSURL *whepURL = nil;
    uint64_t gen = 0;
    @synchronized (sLock) {
        if (!sWantRun || !sActiveHTTPURL) return;
        whepURL = sActiveHTTPURL;
        sSessionGen++;
        gen = sSessionGen;
        sOfferPosted = NO;
        sLastPLIAt = 0.0;
    }

    rtcConfiguration config;
    memset(&config, 0, sizeof(config));
    config.enableIceTcp = true; // allow fallback to MediaMTX TCP :8189 if UDP is blocked
    config.disableAutoNegotiation = true;

    int pc = rtcCreatePeerConnection(&config);
    if (pc < 0) {
        VCamWHEPScheduleReconnectOnControlQueue(gen, @"无法创建 WebRTC PeerConnection");
        return;
    }

    void *genPtr = (void *)(uintptr_t)gen;
    rtcSetUserPointer(pc, genPtr);
    rtcSetStateChangeCallback(pc, VCamWHEPStateCallback);
    rtcSetGatheringStateChangeCallback(pc, VCamWHEPGatheringCallback);

    rtcTrackInit trackInit;
    memset(&trackInit, 0, sizeof(trackInit));
    trackInit.direction = RTC_DIRECTION_RECVONLY;
    trackInit.codec = RTC_CODEC_H264;
    trackInit.payloadType = 96;
    trackInit.ssrc = 1;
    trackInit.mid = "0";
    trackInit.name = "vcam-video";
    trackInit.msid = "vcam";
    trackInit.trackId = "video0";
    trackInit.profile = "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f";

    int tr = rtcAddTrackEx(pc, &trackInit);
    if (tr < 0) {
        rtcDeletePeerConnection(pc);
        VCamWHEPScheduleReconnectOnControlQueue(gen, @"无法添加 WebRTC H.264 视频轨");
        return;
    }

    rtcSetUserPointer(tr, genPtr);
    rtcChainRtcpReceivingSession(tr);
    rtcSetOpenCallback(tr, VCamWHEPTrackOpenCallback);
    rtcSetMessageCallback(tr, VCamWHEPRtpCallback);

    BOOL accepted = NO;
    @synchronized (sLock) {
        if (sWantRun && gen == sSessionGen) {
            sPeerConnection = pc;
            sVideoTrack = tr;
            accepted = YES;
        }
    }
    if (!accepted) {
        rtcSetMessageCallback(tr, NULL);
        rtcSetOpenCallback(tr, NULL);
        rtcDeleteTrack(tr);
        rtcSetStateChangeCallback(pc, NULL);
        rtcSetGatheringStateChangeCallback(pc, NULL);
        rtcClosePeerConnection(pc);
        rtcDeletePeerConnection(pc);
        return;
    }

    VCamPublishDecoderDetail([NSString stringWithFormat:@"正在初始化 WebRTC ICE（%@）", whepURL.host ?: @""]);
    int rc = rtcSetLocalDescription(pc, "offer");
    if (rc != RTC_ERR_SUCCESS) {
        VCamWHEPScheduleReconnectOnControlQueue(gen, @"无法生成 WebRTC Offer");
        return;
    }

    // Fallback in case one unused network interface slows ICE gathering completion.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1200 * NSEC_PER_MSEC)),
                   sControlQueue, ^{
        VCamWHEPPostOfferOnControlQueue(gen);
    });
}

void VCamWHEPStart(NSURL *url, VCamWHEPFrameHandler handler) {
    VCamWHEPEnsureInit();
    NSURL *httpURL = VCamWHEPNormalizedHTTPURL(url);
    if (!httpURL || !handler) {
        VCamPublishDecoderDetail(@"WebRTC WHEP 地址无效：请填 whep://电脑IP:8889/vcam");
        return;
    }
    NSString *key = httpURL.absoluteString;

    uint64_t expectedGen = 0;
    @synchronized (sLock) {
        if (sWantRun && [key isEqualToString:sActiveURLKey] && sFrameHandler) {
            sFrameHandler = [handler copy];
            return;
        }
        sWantRun = YES;
        sActiveURLKey = [key copy];
        sActiveHTTPURL = httpURL;
        sFrameHandler = [handler copy];
        sReconnectAttempts = 0;
        sSessionGen++;
        expectedGen = sSessionGen;
    }

    dispatch_async(sControlQueue, ^{
        @synchronized (sLock) {
            if (!sWantRun || expectedGen != sSessionGen) return;
        }
        VCamWHEPTeardownSessionOnControlQueue(NO);
        @synchronized (sLock) {
            if (!sWantRun) return;
        }
        VCamWHEPConnectOnControlQueue();
    });
}

void VCamWHEPStop(void) {
    if (!sControlQueue) return;
    @synchronized (sLock) {
        sWantRun = NO;
        sFrameHandler = nil;
        sSessionGen++;
    }
    dispatch_async(sControlQueue, ^{
        VCamWHEPTeardownSessionOnControlQueue(YES);
    });
}

BOOL VCamWHEPIsActive(void) {
    if (!sLock) return NO;
    @synchronized (sLock) {
        return sWantRun;
    }
}

#endif // VCAM_ENABLE_WEBRTC
