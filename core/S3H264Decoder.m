//
//  S3H264Decoder.m
//

#import "S3H264Decoder.h"
#import <VideoToolbox/VideoToolbox.h>

@interface S3H264Decoder () {
    VTDecompressionSessionRef _session;
    CMVideoFormatDescriptionRef _fmt;
    NSData *_sps;
    NSData *_pps;
    NSUInteger _decoded;
}
// C 回调拿不到 @implementation 里的私有 ivar，所以走 property
@property (nonatomic, weak) id<S3H264DecoderDelegate> vcDelegate;
@end

// 解码完成回调：把 CVImageBuffer 交回给上层
static void S3VTDecodeCallback(void *decompressionOutputRefCon,
                               void *sourceFrameRefCon,
                               OSStatus status,
                               VTDecodeInfoFlags infoFlags,
                               CVImageBufferRef imageBuffer,
                               CMTime presentationTimeStamp,
                               CMTime presentationDuration) {
    if (status != noErr || !imageBuffer) return;
    S3H264Decoder *dec = (__bridge S3H264Decoder *)decompressionOutputRefCon;
    id<S3H264DecoderDelegate> d = [dec vcDelegate];
    if (d) [d decoder:dec didProduce:imageBuffer pts:presentationTimeStamp];
}

@implementation S3H264Decoder

- (instancetype)initWithDelegate:(id<S3H264DecoderDelegate>)delegate {
    if ((self = [super init])) {
        self.vcDelegate = delegate;
    }
    return self;
}

- (BOOL)ready { return _session != NULL; }
- (NSUInteger)decodedFrames { return _decoded; }

- (BOOL)setSPS:(NSData *)sps pps:(NSData *)pps {
    if (sps.length < 4 || pps.length < 2) return NO;

    BOOL changed = ![_sps isEqualToData:sps] || ![_pps isEqualToData:pps];
    if (!changed && _session) return YES;

    _sps = [sps copy];
    _pps = [pps copy];
    [self close];

    const uint8_t *ps[2] = { _sps.bytes, _pps.bytes };
    size_t sizes[2]      = { _sps.length, _pps.length };

    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
        kCFAllocatorDefault, 2, ps, sizes, 4, &_fmt);   // 4 = 4 字节长度前缀
    if (st != noErr || !_fmt) {
        NSLog(@"[S3Cam] H264 fmt desc failed %d", (int)st);
        return NO;
    }

    NSDictionary *attrs = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferOpenGLESCompatibilityKey: @YES
    };

    VTDecompressionOutputCallbackRecord cb = {
        .decompressionOutputCallback = S3VTDecodeCallback,
        .decompressionOutputRefCon   = (__bridge void *)self
    };

    st = VTDecompressionSessionCreate(kCFAllocatorDefault, _fmt, NULL,
                                      (__bridge CFDictionaryRef)attrs, &cb, &_session);
    if (st != noErr || !_session) {
        NSLog(@"[S3Cam] VTDecompressionSessionCreate failed %d", (int)st);
        _session = NULL;
        return NO;
    }
    NSLog(@"[S3Cam] VT session ready (sps=%lu pps=%lu)",
          (unsigned long)_sps.length, (unsigned long)_pps.length);
    return YES;
}

- (BOOL)decodeAVCC:(NSData *)avcc pts:(CMTime)pts {
    if (!_session || !_fmt || avcc.length < 5) return NO;

    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, NULL, avcc.length, kCFAllocatorDefault,
        NULL, 0, avcc.length, 0, &block);
    if (st != noErr || !block) return NO;

    st = CMBlockBufferReplaceDataBytes(avcc.bytes, block, 0, avcc.length);
    if (st != noErr) { CFRelease(block); return NO; }

    CMSampleBufferRef sbuf = NULL;
    size_t sampleSize = avcc.length;
    st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, _fmt,
                                   1, 0, NULL, 1, &sampleSize, &sbuf);
    CFRelease(block);
    if (st != noErr || !sbuf) return NO;

    VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression;
    VTDecodeInfoFlags infoOut = 0;
    st = VTDecompressionSessionDecodeFrame(_session, sbuf, flags, NULL, &infoOut);
    CFRelease(sbuf);

    if (st != noErr) {
        // -12909 是队列已满，属于正常背压，不算错误
        if (st != -12909) NSLog(@"[S3Cam] VT decode failed %d", (int)st);
        return NO;
    }
    _decoded++;
    return YES;
}

- (void)flush {
    if (_session) VTDecompressionSessionWaitForAsynchronousFrames(_session);
}

- (void)close {
    if (_session) {
        VTDecompressionSessionWaitForAsynchronousFrames(_session);
        VTDecompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
    if (_fmt) { CFRelease(_fmt); _fmt = NULL; }
}

- (void)dealloc {
    [self close];
}

@end
