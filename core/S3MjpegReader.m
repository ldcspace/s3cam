//
//  S3MjpegReader.m
//

#import "S3MjpegReader.h"
#import <ImageIO/ImageIO.h>

typedef struct {
    uint64_t offset;
    uint32_t length;
} S3JpegSpan;

@interface S3MjpegReader () {
    NSString *_path;
    NSString *_diagnostic;
    NSData *_data;              // 整个文件映射进内存，免得每帧读盘
    S3JpegSpan *_spans;
    NSUInteger _count;
    NSUInteger _capacity;
}
@end

@implementation S3MjpegReader

+ (instancetype)shared {
    static S3MjpegReader *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [S3MjpegReader new]; });
    return s;
}

- (NSUInteger)frameCount { return _count; }
- (NSString *)path { return _path; }
- (NSString *)diagnostic { return _diagnostic ?: @"idle"; }

- (void)close {
    free(_spans);
    _spans = NULL;
    _count = 0;
    _capacity = 0;
    _data = nil;
    _path = nil;
}

- (BOOL)_pushSpanOffset:(uint64_t)off length:(uint32_t)len {
    if (len < 64) return NO;                 // 太短，不是真帧
    if (_count == _capacity) {
        NSUInteger cap = _capacity ? _capacity * 2 : 512;
        S3JpegSpan *p = realloc(_spans, cap * sizeof(S3JpegSpan));
        if (!p) return NO;
        _spans = p;
        _capacity = cap;
    }
    _spans[_count].offset = off;
    _spans[_count].length = len;
    _count++;
    return YES;
}

- (BOOL)openPath:(NSString *)path {
    [self close];
    if (path.length == 0) { _diagnostic = @"no path"; return NO; }

    NSError *err = nil;
    NSData *data = [NSData dataWithContentsOfFile:path
                                          options:NSDataReadingMappedIfSafe
                                            error:&err];
    if (!data) {
        _diagnostic = [NSString stringWithFormat:@"open failed %@/%ld",
                       err.domain ?: @"?", (long)err.code];
        NSLog(@"[S3Cam] mjpeg: %@", _diagnostic);
        return NO;
    }
    _data = data;
    _path = [path copy];

    const uint8_t *b = (const uint8_t *)data.bytes;
    NSUInteger n = data.length;
    if (n < 128) { _diagnostic = @"file too small"; return NO; }

    // 扫 SOI(FFD8FF) … EOI(FFD9)。MJPG 每帧都是独立 JPEG，
    // 帧与帧之间通常直接相邻，所以顺序扫就够。
    NSUInteger i = 0;
    uint64_t startOff = 0;
    BOOL inFrame = NO;

    while (i + 2 < n) {
        if (!inFrame) {
            if (b[i] == 0xFF && b[i + 1] == 0xD8 && b[i + 2] == 0xFF) {
                startOff = i;
                inFrame = YES;
                i += 3;
                continue;
            }
            i++;
        } else {
            if (b[i] == 0xFF && b[i + 1] == 0xD9) {
                uint32_t len = (uint32_t)(i + 2 - startOff);
                [self _pushSpanOffset:startOff length:len];
                inFrame = NO;
                i += 2;
                continue;
            }
            i++;
        }
    }

    if (_count == 0) {
        _diagnostic = @"no jpeg frames found";
        NSLog(@"[S3Cam] mjpeg: %@ (%@)", _diagnostic, path.lastPathComponent);
        return NO;
    }

    _diagnostic = [NSString stringWithFormat:@"%lu frames",
                   (unsigned long)_count];
    NSLog(@"[S3Cam] mjpeg: %@ ← %@ (%.1f MB)",
          _diagnostic, path.lastPathComponent, data.length / 1024.0 / 1024.0);
    return YES;
}

- (CGImageRef)copyImageAtIndex:(NSUInteger)index CF_RETURNS_RETAINED {
    if (_count == 0 || !_data || !_spans) return NULL;
    NSUInteger i = index % _count;
    S3JpegSpan span = _spans[i];

    NSData *frame = [_data subdataWithRange:NSMakeRange((NSUInteger)span.offset, span.length)];
    if (!frame) return NULL;

    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)frame, NULL);
    if (!src) return NULL;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    return img;
}

- (void)dealloc {
    [self close];
}

@end
