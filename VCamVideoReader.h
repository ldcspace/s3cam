#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Call copyNextFrame:error: serially.
@interface VCamVideoReader : NSObject

- (nullable instancetype)initWithPath:(NSString *)path error:(NSError * _Nullable * _Nullable)error;

@property (nonatomic, readonly) CGAffineTransform preferredTransform;
@property (nonatomic, readonly) NSTimeInterval fallbackFrameInterval;

// On success, sets looped if this is the first frame of a new pass.
// The returned sample is decoder-owned data and must be treated as read-only.
- (nullable CMSampleBufferRef)copyNextFrame:(BOOL *)looped error:(NSError * _Nullable * _Nullable)error CF_RETURNS_RETAINED;

@end

NS_ASSUME_NONNULL_END
