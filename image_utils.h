#import <CoreMedia/CoreMedia.h>

// Starts media observation and records capture activity without synchronous I/O.
void VCamStartReplacementMedia(void);
void VCamNoteCameraFrame(void);
void drawReplacementOntoBuffer(CVPixelBufferRef targetBuffer);

// 把外部解码出来的一帧交给 vcam 自己的合成器。
//
// VCam 1.1.0 就是这么做的：实时源和本地素材共用 VCamComposeFrame，
// 所以预览、拍照、录像三处的旋转/缩放/偏移是同一套几何。
// 之前我们另写了一层直接把帧画进采集 buffer，绕开了这套几何 ——
// 于是同一个旋转值在三条路上表现不一致，怎么调都对不齐。
void VCamSubmitVideoFrame(CVPixelBufferRef frame);
