#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

// Refreshes shared settings cheaply and loads changed media asynchronously.
void loadReplacementMedia(void);
void drawReplacementOntoBuffer(CVPixelBufferRef targetBuffer);
void drawReplacementOntoBufferWithContext(CVPixelBufferRef targetBuffer,
                                          NSString *nodeTag,
                                          NSString *clientAppID);

// Camera thread reports how far apart real preview frames are, so the video
// pump can slow down or stop before it drags the whole camera pipeline down.
void VCamReportCameraFrameInterval(double milliseconds);
double VCamCameraFrameInterval(void);
