//
//  S3StreamReceiver.m
//

#import "S3StreamReceiver.h"
#import "S3H264Decoder.h"
#import "vcam_shared.h"
#import <pthread.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <unistd.h>
#import <string.h>

#define S3_TS_PORT   5000
#define S3_TS_PACKET 188

@interface S3StreamReceiver () <S3H264DecoderDelegate> {
    int _listenFD;
    pthread_t _thread;
    BOOL _running;

    S3H264Decoder *_decoder;
    NSData *_sps;
    NSData *_pps;
    NSMutableData *_pes;

    int _videoPID;
    int _pmtPID;

    CVPixelBufferRef _latest;
    pthread_mutex_t _frameLock;

    NSUInteger _conns;
    NSUInteger _frames;
    NSUInteger _patSeen;
    NSUInteger _pmtSeen;
    NSUInteger _tsPackets;
    NSUInteger _pesCount;
    NSString *_diag;
}
@end

@implementation S3StreamReceiver

+ (NSString *)localAddress {
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) != 0) return @"?";
    NSString *found = nil;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        NSString *name = @(p->ifa_name);
        if (![name isEqualToString:@"en0"]) continue;      // Wi-Fi
        char buf[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
        inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf));
        found = @(buf);
        break;
    }
    freeifaddrs(ifa);
    return found ?: @"?";
}

+ (instancetype)shared {
    static S3StreamReceiver *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3StreamReceiver new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _decoder = [[S3H264Decoder alloc] initWithDelegate:self];
        _pes = [NSMutableData data];
        _videoPID = -1;
        _pmtPID = -1;
        _diag = @"idle";
        pthread_mutex_init(&_frameLock, NULL);
    }
    return self;
}

- (BOOL)listening { return _running; }
- (NSUInteger)connections { return _conns; }
- (NSUInteger)frames { return _frames; }
- (NSString *)diagnostic { return _diag ?: @"idle"; }

#pragma mark - 服务器

static void *S3StreamThread(void *ctx) {
    S3StreamReceiver *self = (__bridge S3StreamReceiver *)ctx;
    [self _serveLoop];
    return NULL;
}

- (void)_serveLoop {
    [self _touchDiag];                     // 一进来就写一次，面板立刻能看到 listening
    while (_running) {
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        int c = accept(_listenFD, (struct sockaddr *)&peer, &plen);
        if (c < 0) {
            if (!_running) break;
            usleep(100 * 1000);
            continue;
        }
        _conns++;
        char ip[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &peer.sin_addr, ip, sizeof(ip));
        NSLog(@"[S3Cam] stream connected from %s", ip);
        _diag = [NSString stringWithFormat:@"connected %s", ip];

        int rcvbuf = 4 << 20;                  // 4 MB 收缓冲，照商业版实测参数
        setsockopt(c, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
        // 5 秒收超时：对端静默时 recv 会一直阻塞，整个 accept 循环跟着停，
        // 面板上就是「监听在但连不上」。
        struct timeval tv = { .tv_sec = 5, .tv_usec = 0 };
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        [self _receiveFrom:c];
        close(c);
        NSLog(@"[S3Cam] stream disconnected");
        _diag = @"disconnected";
    }
}

- (void)_receiveFrom:(int)fd {
    // 新连接从零开始：PID、SPS/PPS、PES 残留全部清掉。
    // 之前 conns 会变成 2（ffmpeg 重连），旧 PID 留着会一直匹配不上。
    _pmtPID = -1;
    _videoPID = -1;
    _sps = nil;
    _pps = nil;
    [_pes setLength:0];
    [_decoder close];

    uint8_t *buf = malloc(65536);
    if (!buf) return;
    NSUInteger carry = 0;

    while (_running) {
        ssize_t n = recv(fd, buf + carry, 65536 - carry, 0);
        if (n <= 0) break;
        NSUInteger total = carry + (NSUInteger)n;
        NSUInteger off = 0;

        while (off + S3_TS_PACKET <= total) {
            // 失步时前进一字节重新找同步
            if (buf[off] != 0x47) { off++; continue; }
            [self _handlePacket:buf + off];
            off += S3_TS_PACKET;
        }
        carry = total - off;
        if (carry) memmove(buf, buf + off, carry);
        if (carry > 4096) carry = 0;   // 异常保护
        [self _touchDiag];             // 边收边报，相机不开也能看到进度
    }
    free(buf);
}

#pragma mark - TS demux

- (void)_handlePacket:(const uint8_t *)p {
    int pid = ((p[1] & 0x1F) << 8) | p[2];
    if (pid != 0 && pid != _pmtPID && pid != _videoPID) return;

    int afc = (p[3] >> 4) & 3;
    if (afc == 0 || afc == 2) return;            // 无负载

    int pusi = (p[1] & 0x40);
    int off = 4;
    if (afc == 3) off += 1 + p[4];               // 跳过 adaptation field
    if (off >= S3_TS_PACKET) return;

    const uint8_t *payload = p + off;
    int plen = S3_TS_PACKET - off;
    if (plen <= 0) return;

    // pointer_field 只在 PUSI=1 时存在。不检查就会把普通负载当成 section 头，
    // 把 pmt_pid 算成垃圾值，之后真正的 PMT 全部错过 —— 这就是 frames=0 的原因。
    if (pid == 0) {
        _tsPackets++;
        if (pusi) { _patSeen++; [self _parsePAT:payload len:plen]; }
        [self _touchDiag];
        return;
    }
    if (pid == _pmtPID) {
        if (pusi) { _pmtSeen++; [self _parsePMT:payload len:plen]; }
        [self _touchDiag];
        return;
    }

    // 视频 PES
    if (pusi) {
        [self _drainPES];
        if (plen > 9 && payload[0] == 0 && payload[1] == 0 && payload[2] == 1) {
            int hdrLen = payload[8];
            int bodyOff = 9 + hdrLen;
            if (bodyOff < plen) {
                int bodyLen = plen - bodyOff;
                [_pes appendBytes:payload + bodyOff length:bodyLen];
            }
            return;
        }
    }
    [_pes appendBytes:payload length:plen];
}

- (void)_parsePAT:(const uint8_t *)p len:(int)n {
    if (n < 8) return;
    int off = 1 + p[0];                          // pointer_field
    if (off + 8 > n) return;
    int secLen = ((p[off + 1] & 0x0F) << 8) | p[off + 2];
    int end = off + 3 + secLen - 4;              // 去掉 CRC
    int i = off + 8;
    while (i + 4 <= end && i + 4 <= n) {
        int program = (p[i] << 8) | p[i + 1];
        int pid = ((p[i + 2] & 0x1F) << 8) | p[i + 3];
        if (program != 0) { _pmtPID = pid; break; }
        i += 4;
    }
}

- (void)_parsePMT:(const uint8_t *)p len:(int)n {
    if (n < 12) return;
    int off = 1 + p[0];
    if (off + 12 > n) return;
    int secLen = ((p[off + 1] & 0x0F) << 8) | p[off + 2];
    int end = off + 3 + secLen - 4;
    int infolen = ((p[off + 10] & 0x0F) << 8) | p[off + 11];
    int i = off + 12 + infolen;

    while (i + 5 <= end && i + 5 <= n) {
        int type = p[i];
        int pid = ((p[i + 1] & 0x1F) << 8) | p[i + 2];
        int eslen = ((p[i + 3] & 0x0F) << 8) | p[i + 4];
        if (type == 0x1B) { _videoPID = pid; break; }   // H.264
        i += 5 + eslen;
    }
}

#pragma mark - PES → NAL

- (void)_drainPES {
    NSUInteger n = _pes.length;
    if (n < 5) { [_pes setLength:0]; return; }

    const uint8_t *b = _pes.bytes;
    NSUInteger i = 0;
    NSMutableData *avcc = [NSMutableData data];

    while (i + 4 < n) {
        // Annex-B 起始码 00 00 01 或 00 00 00 01
        if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1) {
            NSUInteger nalStart = i + 3;
            // NAL 默认延伸到 PES 末尾。之前用 while (j+2<n) 收口，
            // 正常结束（后面没有下一个起始码）时 j 停在 n-2，
            // 于是最后一个 NAL 恒少 2 字节 —— 单帧 PES 里 slice 就是唯一 NAL，
            // 每一帧都被截断，解码器照着坏数据当然出不了图像。
            NSUInteger nalEnd = n;
            for (NSUInteger j = nalStart; j + 2 < n; j++) {
                if (b[j] == 0 && b[j + 1] == 0 && (b[j + 2] == 1 ||
                    (j + 3 < n && b[j + 2] == 0 && b[j + 3] == 1))) {
                    nalEnd = j;
                    break;
                }
            }
            NSUInteger nalLen = nalEnd - nalStart;
            if (nalLen > 0) {
                int type = b[nalStart] & 0x1F;
                NSData *nal = [NSData dataWithBytes:b + nalStart length:nalLen];
                if (type == 7) {                       // SPS
                    _sps = nal;
                    [_decoder setSPS:_sps pps:_pps];
                } else if (type == 8) {                // PPS
                    _pps = nal;
                    [_decoder setSPS:_sps pps:_pps];
                } else if (type >= 1 && type <= 5) {
                    // AVCC 样本里只放 VCL NAL。AUD(9)/SEI(6) 混进去，
                    // 某些解码器会直接拒帧；SPS/PPS 已经进 format description。
                    uint32_t be = htonl((uint32_t)nalLen);
                    [avcc appendBytes:&be length:4];
                    [avcc appendData:nal];
                }
            }
            i = nalEnd;
        } else {
            i++;
        }
    }
    [_pes setLength:0];

    _pesCount++;
    if (avcc.length > 4 && _decoder.ready) {
        static int64_t sFrameIndex = 0;
        CMTime pts = CMTimeMake(sFrameIndex++, 30);
        [_decoder decodeAVCC:avcc pts:pts];
    }
    [self _touchDiag];
}

#pragma mark - 解码回调

- (void)decoder:(S3H264Decoder *)d didProduce:(CVPixelBufferRef)px pts:(CMTime)pts {
    if (!px) return;
    pthread_mutex_lock(&_frameLock);
    if (_latest) CVPixelBufferRelease(_latest);
    _latest = CVPixelBufferRetain(px);
    _frames++;
    pthread_mutex_unlock(&_frameLock);
}

- (void)_touchDiag {
    _diag = [NSString stringWithFormat:
             @"pat=%lu pmt=%lu vid=%d sps=%lu pps=%lu pes=%lu vt=%d dec=%lu err=%lu f=%lu",
             (unsigned long)_patSeen, (unsigned long)_pmtSeen, _videoPID,
             (unsigned long)_sps.length, (unsigned long)_pps.length,
             (unsigned long)_pesCount, _decoder.ready,
             (unsigned long)_decoder.decodeAttempts,
             (unsigned long)_decoder.decodeErrors,
             (unsigned long)_frames];

    // 写到独立 key。之前写 remoteVideo，把 S3RemoteVideo 发布的
    // applied/copy/gpu 全盖掉了，面板上永远看不到渲染走的是哪条路。
    VCamSetRuntimeStatus(@"streamStat", [NSString stringWithFormat:@"conns=%lu %@",
        (unsigned long)_conns, _diag]);
}

- (CVPixelBufferRef)copyLatestFrame {
    pthread_mutex_lock(&_frameLock);
    CVPixelBufferRef out = _latest ? CVPixelBufferRetain(_latest) : NULL;
    pthread_mutex_unlock(&_frameLock);
    return out;
}

#pragma mark - 生命周期

- (void)start {
    if (_running) return;

    _listenFD = socket(AF_INET, SOCK_STREAM, 0);
    if (_listenFD < 0) { _diag = @"socket failed"; return; }

    int one = 1;
    setsockopt(_listenFD, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in sin = {0};
    sin.sin_family = AF_INET;
    sin.sin_port = htons(S3_TS_PORT);
    sin.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(_listenFD, (struct sockaddr *)&sin, sizeof(sin)) != 0) {
        int e = errno;
        _diag = [NSString stringWithFormat:@"bind %d failed errno=%d (%s)",
                 S3_TS_PORT, e, strerror(e)];
        NSLog(@"[S3Cam] stream: %@", _diag);
        VCamSetRuntimeStatus(@"streamStat", _diag);
        close(_listenFD);
        _listenFD = -1;
        return;
    }
    listen(_listenFD, 4);

    _running = YES;

    // 在起线程之前就把状态写出去，顺序是确定的：
    // 之前线程先在 _serveLoop 开头写一次，ctor 紧接着又用
    // "listening ip:5000" 覆盖掉，之后 accept 阻塞就再没更新过，
    // 面板上永远停在那一行，bind 是否成功完全看不出来。
    [self _touchDiag];
    NSLog(@"[S3Cam] stream: %@", _diag);

    pthread_create(&_thread, NULL, S3StreamThread, (__bridge void *)self);
}

- (void)stop {
    _running = NO;
    if (_listenFD >= 0) { close(_listenFD); _listenFD = -1; }
    [_decoder close];
}

- (void)dealloc {
    [self stop];
    pthread_mutex_destroy(&_frameLock);
}

@end
