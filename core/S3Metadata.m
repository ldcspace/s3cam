//
//  S3Metadata.m
//

#import "S3Metadata.h"
#import <CoreMedia/CoreMedia.h>

static NSDictionary *S3SampleAttachments(CMSampleBufferRef sb) {
    CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (!arr || CFArrayGetCount(arr) == 0) return nil;
    return (__bridge NSDictionary *)CFArrayGetValueAtIndex(arr, 0);
}

/// NSNumber / CFNumber / NSValue(CMTime) / 单元素数组，都试着抠出一个 float
static BOOL S3FloatFrom(id v, float *out) {
    if (!v) return NO;

    if ([v isKindOfClass:[NSNumber class]]) {
        double d = [(NSNumber *)v doubleValue];
        if (isfinite(d)) { *out = (float)d; return YES; }
        return NO;
    }

    if (CFGetTypeID((__bridge CFTypeRef)v) == CFNumberGetTypeID()) {
        double d = [(__bridge NSNumber *)v doubleValue];
        if (isfinite(d)) { *out = (float)d; return YES; }
        return NO;
    }

    // 有的字段是 NSValue 包着 CMTime（曝光时长常见）
    if ([v isKindOfClass:[NSValue class]]) {
        CMTime t = kCMTimeInvalid;
        @try { [(NSValue *)v getValue:&t]; } @catch (__unused NSException *e) { return NO; }
        if (CMTIME_IS_VALID(t)) {
            double s = CMTimeGetSeconds(t);
            if (isfinite(s)) { *out = (float)s; return YES; }
        }
        return NO;
    }

    // AWB 增益一般是个数组
    if ([v isKindOfClass:[NSArray class]]) {
        NSArray *a = (NSArray *)v;
        if (a.count) return S3FloatFrom(a.firstObject, out);
        return NO;
    }

    return NO;
}

@implementation S3Metadata

+ (BOOL)extractFrom:(CMSampleBufferRef)sb
                iso:(float *)iso
           duration:(float *)durationMs
               awbR:(float *)awbR
               awbB:(float *)awbB {

    NSDictionary *d = S3SampleAttachments(sb);
    if (!d) return NO;

    BOOL hitAny = NO;

    for (id key in d) {
        NSString *k = [[key description] lowercaseString];
        if (k.length == 0) continue;
        id v = d[key];

        // 曝光时长：优先拿"曝光"相关的，跳过 bias/offset 这类同样带 exposure 的字段
        if ([k containsString:@"exposuretime"] || [k containsString:@"exposureduration"]) {
            float f = 0;
            if (S3FloatFrom(v, &f) && f > 0.00001f && f < 1.0f) {
                // 有的字段以秒给，有的以毫秒给
                float ms = (f < 1.0f) ? f * 1000.0f : f;
                if (durationMs) *durationMs = ms;
                hitAny = YES;
            }
            continue;
        }

        if ([k containsString:@"iso"] || [k containsString:@"analoggain"]) {
            float f = 0;
            if (S3FloatFrom(v, &f) && f > 0.1f && f < 100000.0f) {
                if (iso) *iso = f;
                hitAny = YES;
            }
            continue;
        }

        if ([k containsString:@"awb"] || [k containsString:@"whitebalance"]) {
            if ([v isKindOfClass:[NSArray class]]) {
                NSArray *a = (NSArray *)v;
                if (a.count >= 3) {
                    float r = 0, g = 0, b = 0;
                    if (S3FloatFrom(a[0], &r) && S3FloatFrom(a[1], &g) && S3FloatFrom(a[2], &b) && g > 0.001f) {
                        if (awbR) *awbR = r / g;
                        if (awbB) *awbB = b / g;
                        hitAny = YES;
                    }
                }
            } else {
                float f = 0;
                if (S3FloatFrom(v, &f) && f > 0.01f) {
                    // 单值时说不清是哪个通道，只能当"整体增益"，不参与色度
                    hitAny = YES;
                }
            }
            continue;
        }
    }

    return hitAny;
}

+ (void)dump:(CMSampleBufferRef)sb {
    NSDictionary *d = S3SampleAttachments(sb);
    NSLog(@"[S3Cam] --- sample attachments (%lu) ---", (unsigned long)d.count);
    for (id key in d) {
        id v = d[key];
        NSString *desc = [v description] ?: @"?";
        if (desc.length > 120) desc = [desc substringToIndex:120];
        NSLog(@"[S3Cam]   %@ = %@  (%@)", key, desc, NSStringFromClass([v class]));
    }
    // 顶层 attachments 也过一遍，有的系统把曝光放在那里
    CFDictionaryRef top = CMCopyDictionaryOfAttachments(kCFAllocatorDefault, sb, kCMAttachmentMode_ShouldPropagate);
    if (top) {
        NSDictionary *td = (__bridge_transfer NSDictionary *)top;
        if (td.count) {
            NSLog(@"[S3Cam] --- propagated attachments (%lu) ---", (unsigned long)td.count);
            for (id key in td) {
                NSLog(@"[S3Cam]   %@ = %@", key, td[key]);
            }
        }
    }
}

@end
