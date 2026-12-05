#import "VCamVideoReader.h"
#import <AVFoundation/AVFoundation.h>
#import <math.h>

typedef NS_ENUM(NSInteger, VCamVideoReaderErrorCode) {
    VCamVideoReaderErrorInvalidPath = 1,
    VCamVideoReaderErrorMissingTrack,
    VCamVideoReaderErrorStartFailed,
    VCamVideoReaderErrorUnsupportedOutput,
    VCamVideoReaderErrorNoFrames,
    VCamVideoReaderErrorInvalidFrame,
    VCamVideoReaderErrorReadFailed
};

static NSError *VCamVideoReaderError(VCamVideoReaderErrorCode code, NSString *message) {
    return [NSError errorWithDomain:@"com.tinysweet.vcamios.video-reader"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

static NSError *VCamDescribeError(NSError *e, VCamVideoReaderErrorCode code, NSString *fallback) {
    if (!e) return VCamVideoReaderError(code, fallback);
    // AVFoundation 的通用失败只给 "The operation could not be completed."，
    // 把 domain 和 code 一起带出来才能定位是解码器、XPC 还是文件问题。
    NSString *msg = [NSString stringWithFormat:@"%@ [%@ %ld] %@",
                     fallback, e.domain, (long)e.code, e.localizedDescription];
    return VCamVideoReaderError(code, msg);
}

@implementation VCamVideoReader {
    AVURLAsset *_asset;
    AVAssetTrack *_videoTrack;
    AVAssetReader *_reader;
    AVAssetReaderTrackOutput *_trackOutput;
    BOOL _readFrameInCurrentPass;
    NSError *_terminalError;
}

- (instancetype)initWithPath:(NSString *)path error:(NSError **)error {
    self = [super init];
    if (!self) return nil;

    if (path.length == 0) {
        if (error) *error = VCamVideoReaderError(VCamVideoReaderErrorInvalidPath, @"The video path is empty.");
        return nil;
    }

    NSURL *url = [NSURL fileURLWithPath:path];
    _asset = [AVURLAsset URLAssetWithURL:url options:nil];
    _videoTrack = [_asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!_videoTrack) {
        if (error) *error = VCamVideoReaderError(VCamVideoReaderErrorMissingTrack, @"The file has no video track.");
        return nil;
    }

    _preferredTransform = _videoTrack.preferredTransform;
    double rate = _videoTrack.nominalFrameRate;
    _fallbackFrameInterval = isfinite(rate) && rate > 0.0 ? 1.0 / rate : 1.0 / 30.0;
    if (![self startReadingWithError:error]) return nil;
    return self;
}

- (BOOL)startReadingWithError:(NSError **)error {
    NSError *readerError = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:_asset error:&readerError];
    if (!reader) {
        if (error) *error = VCamDescribeError(readerError, VCamVideoReaderErrorStartFailed, @"Could not create the video reader.");
        return NO;
    }

    NSDictionary *pixelFormat = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    };
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:_videoTrack
                                                                      outputSettings:pixelFormat];
    if (!output || ![reader canAddOutput:output]) {
        if (error) *error = VCamVideoReaderError(VCamVideoReaderErrorUnsupportedOutput, @"Could not configure the decoded video output.");
        return NO;
    }

    output.alwaysCopiesSampleData = NO;
    [reader addOutput:output];
    if (![reader startReading]) {
        if (error) *error = VCamDescribeError(reader.error, VCamVideoReaderErrorStartFailed, @"Could not start decoding the video.");
        return NO;
    }

    _reader = reader;
    _trackOutput = output;
    _readFrameInCurrentPass = NO;
    return YES;
}

- (CMSampleBufferRef)copyNextFrame:(BOOL *)looped error:(NSError **)error {
    *looped = NO;
    if (_terminalError) {
        if (error) *error = _terminalError;
        return NULL;
    }

    NSError *readError = nil;
    BOOL startsNewPass = NO;
    CMSampleBufferRef sample = [_trackOutput copyNextSampleBuffer];
    if (!sample && _reader.status == AVAssetReaderStatusCompleted && _readFrameInCurrentPass) {
        // An asset reader is single-use. Restart once at the end of each pass.
        if ([self startReadingWithError:&readError]) {
            startsNewPass = YES;
            sample = [_trackOutput copyNextSampleBuffer];
        }
    }

    if (sample && CMSampleBufferDataIsReady(sample) && CMSampleBufferGetImageBuffer(sample)) {
        _readFrameInCurrentPass = YES;
        *looped = startsNewPass;
        return sample;
    }

    if (sample) {
        CFRelease(sample);
        readError = VCamVideoReaderError(VCamVideoReaderErrorInvalidFrame, @"The decoded sample has no usable video frame.");
    }
    if (!readError) {
        if (_reader.status == AVAssetReaderStatusCompleted) {
            readError = VCamVideoReaderError(VCamVideoReaderErrorNoFrames, @"No video frames could be decoded.");
        } else {
            NSString *message = [NSString stringWithFormat:@"Video decoding stopped unexpectedly (status %ld).",
                                 (long)_reader.status];
            readError = VCamDescribeError(_reader.error, VCamVideoReaderErrorReadFailed, message);
        }
    }

    _terminalError = readError;
    if (_reader.status == AVAssetReaderStatusReading) [_reader cancelReading];
    if (error) *error = readError;
    return NULL;
}

- (void)dealloc {
    if (_reader.status == AVAssetReaderStatusReading) [_reader cancelReading];
}

@end
