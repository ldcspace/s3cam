#import <CoreMedia/CoreMedia.h>

// Starts media observation and records capture activity without synchronous I/O.
void VCamStartReplacementMedia(void);
void VCamNoteCameraFrame(void);
void drawReplacementOntoBuffer(CVPixelBufferRef targetBuffer);
