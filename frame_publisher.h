#import <Foundation/Foundation.h>

// Decodes the selected local video or OBS/HLS stream inside SpringBoard and
// publishes JPEG frames for the camera daemon. mediaserverd must not host
// AVPlayer/AVAssetReader for these paths. Safe to call once from the
// SpringBoard constructor.
void VCamStartFramePublisher(void);
