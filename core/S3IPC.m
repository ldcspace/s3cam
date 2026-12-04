//
//  S3IPC.m
//

#import "S3IPC.h"
#import "S3Capability.h"
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>

static S3SharedLight *gMap = NULL;
static int gFD = -1;
static BOOL gIsWriter = NO;

static BOOL S3ShmAttach(BOOL write) {
    if (gMap) { gIsWriter = write; return YES; }
    int flags = write ? (O_CREAT | O_RDWR) : O_RDWR;
    gFD = shm_open(S3_SHM_NAME, flags, 0666);
    if (gFD < 0 && write) {
        // 有些容器里 /dev/shm 不可写，退到跨进程可写的真实文件。
        // roothide 下 /var/mobile/Library/Preferences 可能只读，S3SharedWritableDir
        // 会自动落到 /var/tmp —— 那里两个进程都能访问。
        NSString *alt = [S3SharedWritableDir() stringByAppendingPathComponent:@".s3cam_light.bin"];
        NSLog(@"[S3Cam] shm_open failed (%d), fallback → %@", errno, alt);
        gFD = open(alt.fileSystemRepresentation, O_CREAT | O_RDWR, 0666);
    }
    if (gFD < 0) return NO;

    if (write) {
        struct stat st;
        if (fstat(gFD, &st) == 0 && st.st_size < (off_t)sizeof(S3SharedLight)) {
            if (ftruncate(gFD, sizeof(S3SharedLight)) != 0) { /* 忽略 */ }
        }
    }

    void *p = mmap(NULL, sizeof(S3SharedLight), PROT_READ | PROT_WRITE, MAP_SHARED, gFD, 0);
    if (p == MAP_FAILED) { close(gFD); gFD = -1; return NO; }

    gMap = (S3SharedLight *)p;
    gIsWriter = write;

    if (write) {
        memset(gMap, 0, sizeof(S3SharedLight));
        gMap->magic = S3_SHM_MAGIC;
    }
    return YES;
}

BOOL S3ShmOpenWriter(void) {
    return S3ShmAttach(YES) && gMap && gMap->magic == S3_SHM_MAGIC;
}

void S3ShmPublish(S3SharedLight s) {
    if (!gMap) return;
    // 写前 seq 置奇数（写入中），写完整 sizeof 后再恢复偶数
    gMap->seq = gMap->seq + 1;
    __sync_synchronize();
    gMap->hostTime   = s.hostTime;
    gMap->r          = s.r;
    gMap->g          = s.g;
    gMap->b          = s.b;
    gMap->brightness = s.brightness;
    gMap->confidence = s.confidence;
    gMap->frames     = s.frames;
    __sync_synchronize();
    gMap->seq = gMap->seq + 1;
}

void S3ShmCloseWriter(void) {
    if (gMap) { munmap(gMap, sizeof(S3SharedLight)); gMap = NULL; }
    if (gFD >= 0) { close(gFD); gFD = -1; }
}

BOOL S3ShmRead(S3SharedLight *out) {
    if (!out) return NO;
    if (!gMap) {
        if (!S3ShmAttach(NO)) return NO;
    }
    if (!gMap || gMap->magic != S3_SHM_MAGIC) return NO;

    uint32_t s1 = gMap->seq;
    if (s1 == 0 || (s1 & 1u)) return NO;   // 从没写过，或正在写
    __sync_synchronize();

    S3SharedLight tmp;
    tmp.magic      = gMap->magic;
    tmp.seq        = s1;
    tmp.hostTime   = gMap->hostTime;
    tmp.r          = gMap->r;
    tmp.g          = gMap->g;
    tmp.b          = gMap->b;
    tmp.brightness = gMap->brightness;
    tmp.confidence = gMap->confidence;
    tmp.frames     = gMap->frames;
    tmp.pad        = 0;

    __sync_synchronize();
    uint32_t s2 = gMap->seq;
    if (s1 != s2) return NO;               // 读期间被写，丢弃

    *out = tmp;
    return YES;
}
