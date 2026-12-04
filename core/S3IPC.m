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

static S3SharedRing *gRing = NULL;
static int gFD = -1;

static BOOL S3ShmAttach(BOOL write) {
    if (gRing) return YES;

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
        if (fstat(gFD, &st) == 0 && st.st_size < (off_t)sizeof(S3SharedRing)) {
            (void)ftruncate(gFD, sizeof(S3SharedRing));
        }
    }

    void *p = mmap(NULL, sizeof(S3SharedRing), PROT_READ | PROT_WRITE, MAP_SHARED, gFD, 0);
    if (p == MAP_FAILED) {
        close(gFD);
        gFD = -1;
        return NO;
    }
    gRing = (S3SharedRing *)p;

    if (write) {
        memset(gRing, 0, sizeof(S3SharedRing));
        gRing->magic = S3_SHM_MAGIC;
        gRing->capacity = S3_RING_CAP;
        gRing->writeCount = 0;
    }
    return YES;
}

#pragma mark - 写端

BOOL S3ShmOpenWriter(void) {
    if (!S3ShmAttach(YES)) return NO;
    if (gRing->magic != S3_SHM_MAGIC) {
        gRing->magic = S3_SHM_MAGIC;
        gRing->capacity = S3_RING_CAP;
    }
    return YES;
}

void S3ShmPublishEntry(S3SharedEntry e) {
    if (!gRing || gRing->magic != S3_SHM_MAGIC) return;
    uint64_t n = gRing->writeCount;
    gRing->entries[n % S3_RING_CAP] = e;
    __sync_synchronize();          // 条目先落地，再推进计数
    gRing->writeCount = n + 1;
}

void S3ShmCloseWriter(void) {
    if (gRing) { munmap(gRing, sizeof(S3SharedRing)); gRing = NULL; }
    if (gFD >= 0) { close(gFD); gFD = -1; }
}

#pragma mark - 读端

BOOL S3ShmOpenReader(void) {
    return S3ShmAttach(NO);
}

uint32_t S3ShmDrain(S3SharedEntry *out, uint32_t maxOut, uint64_t *lastCount) {
    if (!gRing || !out || !lastCount) return 0;
    if (gRing->magic != S3_SHM_MAGIC) return 0;

    uint64_t w = gRing->writeCount;     // 一次读，后面都用这个快照
    if (w == 0) return 0;

    uint64_t from = *lastCount;
    if (from > w) { from = w; }                                  // 写端重启过
    uint64_t oldest = (w > S3_RING_CAP) ? (w - S3_RING_CAP) : 0;
    if (from < oldest) from = oldest;                            // 追不上就跳，别读脏

    uint32_t n = 0;
    for (uint64_t i = from; i < w && n < maxOut; i++) {
        S3SharedEntry e = gRing->entries[i % S3_RING_CAP];
        // 时间戳必须是合理值，写端半途写入的尾巴会被这里滤掉
        if (e.hostTime == 0 || e.confidence < 0.0f || e.confidence > 1.01f) continue;
        out[n++] = e;
    }
    *lastCount = w;
    return n;
}
