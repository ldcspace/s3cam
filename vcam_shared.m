#import "vcam_shared.h"
#import <sys/stat.h>
#import <notify.h>
#import <time.h>
#import <dispatch/dispatch.h>

NSString * const VCamPreferenceDomain = @"com.tinysweet.vcamios";
NSString * const VCamMediaPathKey = @"MediaPath";
NSString * const VCamMediaTypeKey = @"MediaType";
NSString * const VCamStreamURLKey = @"StreamURL";
NSString * const VCamEnabledKey = @"Enabled";
NSString * const VCamOffsetXKey = @"OffsetX";
NSString * const VCamOffsetYKey = @"OffsetY";
NSString * const VCamRotationKey = @"Rotation";
NSString * const VCamZoomKey = @"Zoom";
NSString * const VCamVideoPausedKey = @"VideoPaused";
NSString * const VCamFaceLightEnabledKey = @"FaceLightEnabled";
NSString * const VCamFaceLightIntensityKey = @"FaceLightIntensity";
NSString * const VCamFaceLightColorKey = @"FaceLightColor";
NSString * const VCamFaceLightPickerXKey = @"FaceLightPickerX";
NSString * const VCamFaceLightPickerYKey = @"FaceLightPickerY";
NSString * const VCamExposureEVKey = @"ExposureEV";
NSString * const VCamBrightnessKey = @"Brightness";
NSString * const VCamContrastKey = @"Contrast";
NSString * const VCamSaturationKey = @"Saturation";
NSString * const VCamWarmthKey = @"Warmth";
NSString * const VCamFlashReleaseEnabledKey = @"FlashReleaseEnabled";
NSString * const VCamRuntimeVersion = @"2.0.1";

static NSString *VCamPreferencesDirectory(void) {
    // Keep persistent preferences outside /tmp; only the selected media is temporary.
    return @"/var/mobile/Media/VCam";
}

static NSString *VCamPreferencesFilePath(void) {
    return [VCamPreferencesDirectory() stringByAppendingPathComponent:@"settings.plist"];
}

// iOS 17 delivers preview frames from mediaserverd. iOS 18+ moved that graph
// into cameracaptured. Inject both and let the menu prefer whichever one
// actually sees video frames.
static NSArray<NSString *> *VCamCameraDaemonNames(void) {
    return @[@"mediaserverd", @"cameracaptured"];
}

static NSString *VCamCurrentDaemonName(void) {
    NSString *name = NSProcessInfo.processInfo.processName.lowercaseString;
    for (NSString *candidate in VCamCameraDaemonNames()) {
        if ([name isEqualToString:candidate]) return candidate;
    }
    return name.length ? name : @"unknown";
}

static NSString *VCamCachedDaemonName(void) {
    static NSString *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cached = [VCamCurrentDaemonName() copy];
    });
    return cached;
}

// A fresh NSString is returned on every VCamCurrentDaemonName call, so
// @synchronized(processName) never excluded anything: every caller locked a
// different object and the status plist was rewritten from several threads at
// once. Use one process-wide lock instead.
static NSObject *VCamStatusLock(void) {
    static NSObject *statusLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        statusLock = [[NSObject alloc] init];
    });
    return statusLock;
}

// Status updates arrive on the camera callback thread, which must never touch
// the filesystem. Keep the live copy in memory and flush it from a low
// priority serial queue, coalescing bursts into one write.
static dispatch_queue_t VCamStatusWriteQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_attr_t attributes = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        queue = dispatch_queue_create("com.tinysweet.vcam.status-writer", attributes);
    });
    return queue;
}

static NSMutableDictionary *sStatusCache = nil;
static NSString *sStatusCacheProcess = nil;
static BOOL sStatusWritePending = NO;

static NSString *VCamRuntimeStatusFilePathForProcess(NSString *processName);
static BOOL VCamEnsureRuntimeStatusDirectory(void);

static void VCamFlushRuntimeStatus(NSString *processName, NSDictionary *snapshot) {
    if (snapshot.count == 0) return;
    NSString *path = VCamRuntimeStatusFilePathForProcess(processName);
    if (!VCamEnsureRuntimeStatusDirectory()) return;
    BOOL didWrite = [snapshot writeToFile:path atomically:YES];
    if (didWrite) chmod(path.fileSystemRepresentation, 0644);
    else NSLog(@"[VCam] failed to write runtime status %@", path);
}

static NSString *VCamRuntimeStatusDirectory(void) {
    return @"/tmp/VCamStatus";
}

static NSString *VCamRuntimeStatusFilePathForProcess(NSString *processName) {
    NSString *filename = [NSString stringWithFormat:@"runtime-status-%@.plist", processName];
    return [VCamRuntimeStatusDirectory() stringByAppendingPathComponent:filename];
}

static BOOL VCamEnsureRuntimeStatusDirectory(void) {
    NSString *directory = VCamRuntimeStatusDirectory();
    NSError *error = nil;
    BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                         withIntermediateDirectories:YES
                                                          attributes:@{ NSFilePosixPermissions: @0777 }
                                                               error:&error];
    if (ok) chmod(directory.fileSystemRepresentation, 0777);
    if (!ok) NSLog(@"[VCam] cannot create runtime status directory %@: %@", directory, error);
    return ok;
}

static NSDictionary *VCamReadRuntimeStatusForProcess(NSString *processName) {
    NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:VCamRuntimeStatusFilePathForProcess(processName)];
    return [status isKindOfClass:[NSDictionary class]] ? status : @{};
}

static NSString *VCamHeartbeatName(NSString *processName) {
    return [NSString stringWithFormat:@"com.tinysweet.vcamios.heartbeat.%@", processName];
}

// Darwin notify state is shared by SpringBoard and mediaserverd even when
// RootHide gives the processes different filesystem views. Tokens themselves
// are process-local, so each process registers its own token for the same name.
static int VCamNotifyTokenForName(NSString *name) {
    static NSMutableDictionary<NSString *, NSNumber *> *tokens;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        tokens = [NSMutableDictionary dictionary];
    });

    @synchronized (tokens) {
        NSNumber *cached = tokens[name];
        if (cached) return cached.intValue;

        int token = NOTIFY_TOKEN_INVALID;
        uint32_t status = notify_register_check(name.UTF8String, &token);
        if (status != NOTIFY_STATUS_OK || token == NOTIFY_TOKEN_INVALID) {
            NSLog(@"[VCam] notify_register_check failed for %@: %u", name, status);
            return NOTIFY_TOKEN_INVALID;
        }
        tokens[name] = @(token);
        return token;
    }
}

static int VCamNotifyToken(NSString *processName) {
    return VCamNotifyTokenForName(VCamHeartbeatName(processName));
}

static NSString *VCamSettingStateName(NSString *key) {
    return [NSString stringWithFormat:@"%@.setting.%@", VCamPreferenceDomain, key];
}

static NSString *VCamSettingChunkStateName(NSString *key, NSUInteger chunkIndex) {
    return [NSString stringWithFormat:@"%@.chunk.%lu", VCamSettingStateName(key), (unsigned long)chunkIndex];
}

// Darwin notify state is a uint64 value. Store UTF-8 setting values as ordered
// 8-byte chunks, then publish the byte length last as the commit marker. This
// transports MediaPath across RootHide process filesystem views without relying
// on SpringBoard and mediaserverd seeing the same plist file.
static BOOL VCamReadPublishedStringSetting(NSString *key, NSString **valueOut) {
    int lengthToken = VCamNotifyTokenForName([VCamSettingStateName(key) stringByAppendingString:@".length"]);
    if (lengthToken == NOTIFY_TOKEN_INVALID) return NO;

    for (int attempt = 0; attempt < 3; attempt++) {
        uint64_t encodedLength = 0;
        if (notify_get_state(lengthToken, &encodedLength) != NOTIFY_STATUS_OK || encodedLength == 0) return NO;
        if (encodedLength == UINT64_MAX) {
            // Writer is mid-update; retry briefly instead of returning an empty string.
            continue;
        }
        if (encodedLength > 4097) return NO;

        NSUInteger byteLength = (NSUInteger)(encodedLength - 1);
        NSMutableData *data = [NSMutableData dataWithLength:byteLength];
        uint8_t *bytes = (uint8_t *)data.mutableBytes;
        NSUInteger chunkCount = (byteLength + 7) / 8;

        BOOL chunksOK = YES;
        for (NSUInteger chunkIndex = 0; chunkIndex < chunkCount; chunkIndex++) {
            int token = VCamNotifyTokenForName(VCamSettingChunkStateName(key, chunkIndex));
            if (token == NOTIFY_TOKEN_INVALID) { chunksOK = NO; break; }
            uint64_t chunkValue = 0;
            if (notify_get_state(token, &chunkValue) != NOTIFY_STATUS_OK) { chunksOK = NO; break; }
            for (NSUInteger byteIndex = 0; byteIndex < 8; byteIndex++) {
                NSUInteger destinationIndex = chunkIndex * 8 + byteIndex;
                if (destinationIndex >= byteLength) break;
                bytes[destinationIndex] = (uint8_t)((chunkValue >> (byteIndex * 8)) & 0xff);
            }
        }
        if (!chunksOK) return NO;

        uint64_t verifyLength = 0;
        if (notify_get_state(lengthToken, &verifyLength) != NOTIFY_STATUS_OK || verifyLength != encodedLength) {
            continue;
        }

        NSString *decoded = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!decoded) return NO;
        if (valueOut) *valueOut = decoded;
        return YES;
    }
    return NO;
}

static void VCamPublishStringSetting(NSString *key, NSString *value) {
    NSData *data = [(value ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length > 4096) {
        NSLog(@"[VCam] setting %@ is too large for shared state", key);
        return;
    }

    int lengthToken = VCamNotifyTokenForName([VCamSettingStateName(key) stringByAppendingString:@".length"]);
    if (lengthToken == NOTIFY_TOKEN_INVALID || notify_set_state(lengthToken, UINT64_MAX) != NOTIFY_STATUS_OK) {
        NSLog(@"[VCam] failed to begin publishing shared setting %@", key);
        return;
    }

    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSUInteger chunkCount = (data.length + 7) / 8;
    for (NSUInteger chunkIndex = 0; chunkIndex < chunkCount; chunkIndex++) {
        uint64_t chunkValue = 0;
        for (NSUInteger byteIndex = 0; byteIndex < 8; byteIndex++) {
            NSUInteger sourceIndex = chunkIndex * 8 + byteIndex;
            if (sourceIndex >= data.length) break;
            chunkValue |= ((uint64_t)bytes[sourceIndex]) << (byteIndex * 8);
        }
        int token = VCamNotifyTokenForName(VCamSettingChunkStateName(key, chunkIndex));
        if (token == NOTIFY_TOKEN_INVALID || notify_set_state(token, chunkValue) != NOTIFY_STATUS_OK) {
            NSLog(@"[VCam] failed to publish shared setting %@ chunk %lu", key, (unsigned long)chunkIndex);
            return;
        }
    }

    // Publish the length only after every chunk is written so readers never
    // interpret a partially updated path as a complete selection.
    if (notify_set_state(lengthToken, (uint64_t)data.length + 1) != NOTIFY_STATUS_OK) {
        NSLog(@"[VCam] failed to commit shared setting %@", key);
        return;
    }
    notify_post(VCamSettingStateName(key).UTF8String);
}

void VCamPublishDecoderDetail(NSString *detail) {
    VCamPublishStringSetting(@"DecoderDetail", detail ?: @"");
}

NSString *VCamCopyDecoderDetail(void) {
    NSString *value = nil;
    if (!VCamReadPublishedStringSetting(@"DecoderDetail", &value)) return nil;
    return value.length ? value : nil;
}

void VCamPublishVideoFrame(uint32_t surfaceID, uint32_t width, uint32_t height, uint32_t sequence) {
    int surfaceToken = VCamNotifyTokenForName(@"com.tinysweet.vcamios.frame.surface");
    int geometryToken = VCamNotifyTokenForName(@"com.tinysweet.vcamios.frame.geometry");
    int sequenceToken = VCamNotifyTokenForName(@"com.tinysweet.vcamios.frame.sequence");
    if (surfaceToken == NOTIFY_TOKEN_INVALID || geometryToken == NOTIFY_TOKEN_INVALID || sequenceToken == NOTIFY_TOKEN_INVALID) return;
    notify_set_state(geometryToken, ((uint64_t)width << 32) | (uint64_t)height);
    notify_set_state(surfaceToken, surfaceID);
    if (notify_set_state(sequenceToken, sequence) == NOTIFY_STATUS_OK) {
        notify_post("com.tinysweet.vcamios.frame.sequence");
    }
}

BOOL VCamCopyVideoFrame(uint32_t *surfaceID, uint32_t *width, uint32_t *height, uint32_t *sequence) {
    int surfaceToken = VCamNotifyTokenForName(@"com.tinysweet.vcamios.frame.surface");
    int geometryToken = VCamNotifyTokenForName(@"com.tinysweet.vcamios.frame.geometry");
    int sequenceToken = VCamNotifyTokenForName(@"com.tinysweet.vcamios.frame.sequence");
    if (surfaceToken == NOTIFY_TOKEN_INVALID || geometryToken == NOTIFY_TOKEN_INVALID || sequenceToken == NOTIFY_TOKEN_INVALID) return NO;

    uint64_t sequenceValue = 0;
    uint64_t surfaceValue = 0;
    uint64_t geometryValue = 0;
    if (notify_get_state(sequenceToken, &sequenceValue) != NOTIFY_STATUS_OK || sequenceValue == 0) return NO;
    if (notify_get_state(surfaceToken, &surfaceValue) != NOTIFY_STATUS_OK || surfaceValue == 0) return NO;
    if (notify_get_state(geometryToken, &geometryValue) != NOTIFY_STATUS_OK) return NO;

    if (surfaceID) *surfaceID = (uint32_t)surfaceValue;
    if (width) *width = (uint32_t)(geometryValue >> 32);
    if (height) *height = (uint32_t)geometryValue;
    if (sequence) *sequence = (uint32_t)sequenceValue;
    return YES;
}

int VCamRegisterFrameSequenceHandler(dispatch_queue_t queue, dispatch_block_t handler) {
    if (!queue || !handler) return NOTIFY_TOKEN_INVALID;
    int token = NOTIFY_TOKEN_INVALID;
    uint32_t status = notify_register_dispatch("com.tinysweet.vcamios.frame.sequence",
                                               &token,
                                               queue,
                                               ^(int t) {
        (void)t;
        handler();
    });
    if (status != NOTIFY_STATUS_OK) return NOTIFY_TOKEN_INVALID;
    return token;
}

void VCamCancelNotifyToken(int token) {
    if (token != NOTIFY_TOKEN_INVALID) {
        notify_cancel(token);
    }
}

static NSString * const VCamFastFaceLightNotifyName = @"com.tinysweet.vcamios.facelight.faststate";

void VCamPublishFastFaceLightState(BOOL enabled, uint32_t colorRGB, CGFloat intensity, CGFloat pickerX, CGFloat pickerY) {
    int token = VCamNotifyTokenForName(VCamFastFaceLightNotifyName);
    if (token == NOTIFY_TOKEN_INVALID) return;

    CGFloat clampedIntensity = MAX(0.0, MIN(2.0, intensity));
    CGFloat clampedX = MAX(0.0, MIN(1.0, pickerX));
    CGFloat clampedY = MAX(0.0, MIN(1.0, pickerY));

    uint64_t intensityBits = (uint64_t)llround((clampedIntensity / 2.0) * 1023.0) & 0x3FFULL;
    uint64_t xBits = (uint64_t)llround(clampedX * 2047.0) & 0x7FFULL;
    uint64_t yBits = (uint64_t)llround(clampedY * 2047.0) & 0x7FFULL;
    uint64_t rgbBits = (uint64_t)(colorRGB & 0xFFFFFFu);
    uint64_t enBit = enabled ? 1ULL : 0ULL;

    uint64_t packed = (1ULL << 63) |
                      (enBit << 62) |
                      (intensityBits << 52) |
                      (xBits << 35) |
                      (yBits << 24) |
                      rgbBits;
    static uint64_t sLastPublishedPacked = 0;
    if (packed == sLastPublishedPacked) return;
    if (notify_set_state(token, packed) == NOTIFY_STATUS_OK) {
        sLastPublishedPacked = packed;
        notify_post("com.tinysweet.vcamios.facelight.faststate");
    }
}

BOOL VCamReadFastFaceLightState(BOOL *enabledOut, uint32_t *colorRGBOut, CGFloat *intensityOut, CGFloat *pickerXOut, CGFloat *pickerYOut) {
    int token = VCamNotifyTokenForName(VCamFastFaceLightNotifyName);
    if (token == NOTIFY_TOKEN_INVALID) return NO;

    uint64_t packed = 0;
    if (notify_get_state(token, &packed) != NOTIFY_STATUS_OK) return NO;
    if ((packed & (1ULL << 63)) == 0) return NO;

    if (enabledOut) *enabledOut = ((packed >> 62) & 1ULL) != 0;
    if (intensityOut) {
        uint64_t intensityBits = (packed >> 52) & 0x3FFULL;
        *intensityOut = MAX(0.0, MIN(2.0, ((CGFloat)intensityBits / 1023.0) * 2.0));
    }
    if (pickerXOut) {
        uint64_t xBits = (packed >> 35) & 0x7FFULL;
        *pickerXOut = (CGFloat)xBits / 2047.0;
    }
    if (pickerYOut) {
        uint64_t yBits = (packed >> 24) & 0x7FFULL;
        *pickerYOut = (CGFloat)yBits / 2047.0;
    }
    if (colorRGBOut) {
        *colorRGBOut = (uint32_t)(packed & 0xFFFFFFULL);
    }
    return YES;
}

int VCamRegisterFastFaceLightHandler(dispatch_queue_t queue, dispatch_block_t handler) {
    if (!queue || !handler) return NOTIFY_TOKEN_INVALID;
    int token = NOTIFY_TOKEN_INVALID;
    uint32_t status = notify_register_dispatch("com.tinysweet.vcamios.facelight.faststate",
                                               &token,
                                               queue,
                                               ^(int t) {
        (void)t;
        handler();
    });
    if (status != NOTIFY_STATUS_OK) return NOTIFY_TOKEN_INVALID;
    return token;
}

static NSString * const VCamTelemetryResetNotifyName = @"com.tinysweet.vcamios.telemetry.reset";

void VCamRequestTelemetryReset(void) {
    int token = VCamNotifyTokenForName(VCamTelemetryResetNotifyName);
    if (token == NOTIFY_TOKEN_INVALID) return;
    uint64_t seq = 0;
    notify_get_state(token, &seq);
    if (notify_set_state(token, seq + 1ULL) == NOTIFY_STATUS_OK) {
        notify_post("com.tinysweet.vcamios.telemetry.reset");
    }
}

int VCamRegisterTelemetryResetHandler(dispatch_queue_t queue, dispatch_block_t handler) {
    if (!queue || !handler) return NOTIFY_TOKEN_INVALID;
    int token = NOTIFY_TOKEN_INVALID;
    uint32_t status = notify_register_dispatch("com.tinysweet.vcamios.telemetry.reset",
                                               &token,
                                               queue,
                                               ^(int t) {
        (void)t;
        handler();
    });
    if (status != NOTIFY_STATUS_OK) return NOTIFY_TOKEN_INVALID;
    return token;
}

static NSString *VCamSerializeSettingValue(NSString *key, id value) {
    if (!value) return @"";
    if ([value isKindOfClass:NSString.class]) return value;
    if ([key isEqualToString:VCamEnabledKey] || [key isEqualToString:VCamVideoPausedKey] ||
        [key isEqualToString:VCamFaceLightEnabledKey] ||
        [key isEqualToString:VCamFlashReleaseEnabledKey]) {
        return [value respondsToSelector:@selector(boolValue)] && [value boolValue] ? @"1" : @"0";
    }
    if ([value respondsToSelector:@selector(stringValue)]) return [value stringValue];
    return [value description] ?: @"";
}

static id VCamDeserializeSettingValue(NSString *key, NSString *value) {
    if (value.length == 0) return nil;
    if ([key isEqualToString:VCamEnabledKey] || [key isEqualToString:VCamVideoPausedKey] ||
        [key isEqualToString:VCamFaceLightEnabledKey] ||
        [key isEqualToString:VCamFlashReleaseEnabledKey]) return @([value boolValue]);
    if ([key isEqualToString:VCamOffsetXKey] || [key isEqualToString:VCamOffsetYKey] || [key isEqualToString:VCamZoomKey] ||
        [key isEqualToString:VCamFaceLightIntensityKey] || [key isEqualToString:VCamFaceLightPickerXKey] ||
        [key isEqualToString:VCamFaceLightPickerYKey] || [key isEqualToString:VCamExposureEVKey] ||
        [key isEqualToString:VCamBrightnessKey] || [key isEqualToString:VCamContrastKey] ||
        [key isEqualToString:VCamSaturationKey] || [key isEqualToString:VCamWarmthKey]) return @([value doubleValue]);
    if ([key isEqualToString:VCamRotationKey] || [key isEqualToString:VCamFaceLightColorKey]) return @([value integerValue]);
    return value;
}

static uint64_t VCamReadHeartbeatForProcess(NSString *processName) {
    int token = VCamNotifyToken(processName);
    if (token == NOTIFY_TOKEN_INVALID) return 0;
    uint64_t timestamp = 0;
    if (notify_get_state(token, &timestamp) != NOTIFY_STATUS_OK) return 0;
    return timestamp;
}

static void VCamPublishHeartbeatForProcess(NSString *processName) {
    int token = VCamNotifyToken(processName);
    if (token == NOTIFY_TOKEN_INVALID) return;
    uint64_t timestamp = (uint64_t)time(NULL);
    if (notify_set_state(token, timestamp) == NOTIFY_STATUS_OK) {
        notify_post(VCamHeartbeatName(processName).UTF8String);
    }
}

static BOOL VCamEnsurePreferencesDirectory(void) {
    NSString *directory = VCamPreferencesDirectory();
    NSError *error = nil;
    BOOL ok = [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                         withIntermediateDirectories:YES
                                                          attributes:@{ NSFilePosixPermissions: @0755 }
                                                               error:&error];
    if (ok) chmod(directory.fileSystemRepresentation, 0755);
    if (!ok) NSLog(@"[VCam] cannot create preferences directory %@: %@", directory, error);
    return ok;
}

id VCamCopySetting(NSString *key) {
    if (key.length == 0) return nil;

    NSString *publishedValue = nil;
    if (VCamReadPublishedStringSetting(key, &publishedValue)) {
        return VCamDeserializeSettingValue(key, publishedValue);
    }

    // Migration path for values written by earlier releases. The first process
    // that can still see the legacy plist republishes each value to Darwin notify.
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:VCamPreferencesFilePath()];
    id value = settings[key];
    if (value) VCamPublishStringSetting(key, VCamSerializeSettingValue(key, value));
    return value;
}

void VCamSetSetting(NSString *key, id value) {
    if (key.length == 0) return;
    NSString *path = VCamPreferencesFilePath();
    @synchronized (VCamPreferenceDomain) {
        NSMutableDictionary *settings = [[NSDictionary dictionaryWithContentsOfFile:path] mutableCopy];
        if (!settings) settings = [NSMutableDictionary dictionary];
        if (value) settings[key] = value;
        else [settings removeObjectForKey:key];
        if (VCamEnsurePreferencesDirectory()) {
            BOOL didWrite = [settings writeToFile:path atomically:YES];
            if (didWrite) chmod(path.fileSystemRepresentation, 0644);
            else NSLog(@"[VCam] failed to write shared settings %@", path);
        }

        // Publish settings independently of the media file path on disk.
        // Kept inside @synchronized so concurrent writers cannot interleave chunks.
        VCamPublishStringSetting(key, VCamSerializeSettingValue(key, value));
    }
}

NSDictionary *VCamCopyRuntimeStatus(void) {
    NSMutableDictionary *daemonStatuses = [NSMutableDictionary dictionary];
    NSDictionary *newestStatus = nil;
    NSDate *newestDate = nil;
    uint64_t now = (uint64_t)time(NULL);

    for (NSString *processName in VCamCameraDaemonNames()) {
        NSMutableDictionary *status = [VCamReadRuntimeStatusForProcess(processName) mutableCopy];
        if (!status) status = [NSMutableDictionary dictionary];

        uint64_t heartbeat = VCamReadHeartbeatForProcess(processName);
        BOOL heartbeatCurrent = heartbeat > 0 && now >= heartbeat && (now - heartbeat) <= 8;
        status[@"daemonProcess"] = processName;
        status[@"daemonLoaded"] = @(heartbeatCurrent);
        status[@"heartbeatTimestamp"] = @(heartbeat);
        status[@"heartbeatAgeSeconds"] = heartbeat > 0 && now >= heartbeat ? @(now - heartbeat) : @(-1);
        daemonStatuses[processName] = [status copy];

        NSDate *loadedAt = [status[@"daemonLoadedAt"] isKindOfClass:[NSDate class]] ? status[@"daemonLoadedAt"] : nil;
        if (!newestStatus || (loadedAt && (!newestDate || [loadedAt compare:newestDate] == NSOrderedDescending))) {
            newestStatus = status;
            newestDate = loadedAt;
        }
    }

    NSMutableDictionary *combined = [newestStatus mutableCopy] ?: [NSMutableDictionary dictionary];
    combined[@"daemonStatuses"] = [daemonStatuses copy];
    return [combined copy];
}

void VCamSetRuntimeStatus(NSString *key, id value) {
    if (key.length == 0) return;
    NSString *processName = VCamCachedDaemonName();
    BOOL shouldScheduleFlush = NO;

    @synchronized (VCamStatusLock()) {
        if (!sStatusCache || ![processName isEqualToString:sStatusCacheProcess]) {
            NSDictionary *onDisk = VCamReadRuntimeStatusForProcess(processName);
            sStatusCache = onDisk ? [onDisk mutableCopy] : [NSMutableDictionary dictionary];
            sStatusCacheProcess = [processName copy];
        }
        // Compare against the in-memory copy. The previous implementation read
        // the plist from disk before every comparison, which put a plist parse
        // on the camera callback thread several times per second.
        id oldValue = sStatusCache[key];
        if (value && [oldValue isEqual:value]) return;
        if (!value && !oldValue) return;
        if (value) sStatusCache[key] = value;
        else [sStatusCache removeObjectForKey:key];
        sStatusCache[@"daemonProcess"] = processName;

        if (!sStatusWritePending) {
            sStatusWritePending = YES;
            shouldScheduleFlush = YES;
        }
    }

    if (!shouldScheduleFlush) return;
    dispatch_async(VCamStatusWriteQueue(), ^{
        NSDictionary *snapshot = nil;
        @synchronized (VCamStatusLock()) {
            sStatusWritePending = NO;
            snapshot = [sStatusCache copy];
        }
        @autoreleasepool {
            VCamFlushRuntimeStatus(processName, snapshot);
        }
    });
}

void VCamResetRuntimeStatus(void) {
    NSString *processName = VCamCachedDaemonName();
    NSDictionary *initial = @{
        @"runtimeVersion": VCamRuntimeVersion,
        @"daemonLoaded": @YES,
        @"daemonLoadedAt": [NSDate date],
        @"daemonProcess": processName,
        @"daemonPID": @([[NSProcessInfo processInfo] processIdentifier]),
        @"hookState": @"searching",
        @"cameraFramesSeen": @NO,
        @"mediaState": @"not-checked",
        @"replacementRendered": @NO
    };
    @synchronized (VCamStatusLock()) {
        sStatusCache = [initial mutableCopy];
        sStatusCacheProcess = [processName copy];
        sStatusWritePending = YES;
    }
    // The reset must be visible immediately: the menu reads this file as soon
    // as the daemon comes back up.
    VCamFlushRuntimeStatus(processName, initial);
    @synchronized (VCamStatusLock()) {
        sStatusWritePending = NO;
    }

    // Publish immediately, then refresh every 2 seconds. A stale state expires
    // after 8 seconds in SpringBoard, so a crashed/restarted daemon is detected.
    VCamPublishHeartbeatForProcess(processName);
    static dispatch_source_t heartbeatTimer;
    static dispatch_once_t timerOnce;
    dispatch_once(&timerOnce, ^{
        heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(heartbeatTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                                  2 * NSEC_PER_SEC,
                                  250 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(heartbeatTimer, ^{
            VCamPublishHeartbeatForProcess(processName);
        });
        dispatch_resume(heartbeatTimer);
    });
}

NSString *VCamMediaDirectory(void) {
    // Keep replacement files in the same shared temporary area that worked
    // with the original mediaserverd implementation (/tmp/test.png).
    return @"/tmp/VCamMedia";
}
