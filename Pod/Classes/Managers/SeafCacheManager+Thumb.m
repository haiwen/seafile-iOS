//
//  SeafCacheManager+Thumb.m
//  Seafile
//
//  Created by henry on 2025/1/24.
//

#import "SeafCacheManager+Thumb.h"
#import "SeafFile.h"
#import "SeafConnection.h"
#import "Utils.h"
#import "SeafThumb.h"
#import "SeafDataTaskManager.h"
#import "Debug.h"
#import "SeafStorage.h"
#import "SeafRealmManager.h"
#import <CommonCrypto/CommonDigest.h>
#import <ImageIO/ImageIO.h>

// Tunables for the thumbnail failure policy.
static const NSInteger kSeafThumbMaxServerFailures = 5;   // give up after this many counted failures
static const NSTimeInterval kSeafThumbRetryBackoff = 5.0; // min seconds between retries after any failure
static const NSTimeInterval kSeafThumbMaxRetryAfter = 60.0;
static const NSTimeInterval kSeafThumbAuthBackoff = 30.0;
static const NSTimeInterval kSeafThumbForbiddenBackoff = 30.0;
static const NSUInteger kSeafThumbFailRecordCountLimit = 200;
static const CGFloat kSeafLocalThumbJPEGQuality = 0.82;

@interface SeafThumbFailRecord : NSObject
@property (nonatomic, assign) NSInteger serverFailures;      // counted failures: 400, 500 and other 5xx, non-image body
@property (nonatomic, assign) NSInteger busyFailures;        // 408/429/502/503/504/timeout count
@property (nonatomic, assign) NSTimeInterval lastFailure;    // time of last failure of any kind (referenceDate)
@property (nonatomic, assign) NSTimeInterval retryNotBefore; // earliest referenceDate allowed to retry
@property (nonatomic, assign) BOOL permanent;                // 404/415...: definitively not thumbnailable
@end
@implementation SeafThumbFailRecord
@end

static int SeafNormalizeThumbSize(int pixelSize) {
    if (pixelSize == 256 || pixelSize == 512 || pixelSize == 1024) {
        return pixelSize;
    }
    return SEAF_THUMB_PIXEL_SIZE;
}

static NSString *SeafSha256Hex16(NSString *input) {
    NSData *data = [(input ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:16];
    for (int i = 0; i < 8; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

// Negative cache for failed thumbnail downloads (keyed by account+repo+path+oid+mtime+size).
// Prevents infinite re-enqueue when the server keeps failing and the UI refreshes.
static NSCache<NSString *, SeafThumbFailRecord *> *SeafThumbFailRecords(void) {
    static NSCache<NSString *, SeafThumbFailRecord *> *records;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        records = [[NSCache alloc] init];
        records.countLimit = kSeafThumbFailRecordCountLimit;
    });
    return records;
}

// Account-scoped short backoff for HTTP 401 on the thumbnail endpoint (never permanent).
static NSMutableDictionary<NSString *, NSNumber *> *SeafThumbAuthBackoffs(void) {
    static NSMutableDictionary<NSString *, NSNumber *> *map;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = [NSMutableDictionary dictionary];
    });
    return map;
}

static NSString *SeafThumbAuthBackoffKey(NSString *accountId, NSUInteger authGen) {
    return [NSString stringWithFormat:@"%@|%lu", accountId ?: @"", (unsigned long)authGen];
}

static NSString *SeafThumbFailKeyForFile(SeafFile *file, int pixelSize) {
    NSString *oid = file.oid.length ? file.oid : @"noid";
    return [NSString stringWithFormat:@"%@|%@|%@|%@|%lld|%d",
            file.connection.accountIdentifier ?: @"",
            file.repoId ?: @"",
            file.path ?: @"",
            oid,
            file.mtime,
            SeafNormalizeThumbSize(pixelSize)];
}

// On-disk names carry the pixel size so 256px and 512px coexist safely.
static NSString *SeafThumbCacheFileName(NSString *stem, int pixelSize)
{
    return [NSString stringWithFormat:@"%@-%dpx", stem, SeafNormalizeThumbSize(pixelSize)];
}

static NSString *SeafThumbOidPath(NSString *oid, int pixelSize)
{
    return [SeafStorage.sharedObject.thumbsDir stringByAppendingPathComponent:SeafThumbCacheFileName(oid, pixelSize)];
}

static NSString *SeafThumbMtimePathForSize(SeafFile *file, int pixelSize)
{
    NSString *identity = [NSString stringWithFormat:@"%@|%@|%@|%lld",
                          file.connection.accountIdentifier ?: @"",
                          file.repoId ?: @"",
                          file.path ?: @"",
                          file.mtime];
    NSString *stem = SeafSha256Hex16(identity);
    return [SeafStorage.sharedObject.thumbsDir stringByAppendingPathComponent:SeafThumbCacheFileName(stem, pixelSize)];
}

static NSString *SeafLegacyThumbMtimePath(SeafFile *file)
{
    NSString *stem = [NSString stringWithFormat:@"%@-%lld", file.name ?: @"", file.mtime];
    return [SeafStorage.sharedObject.thumbsDir stringByAppendingPathComponent:SeafThumbCacheFileName(stem, SEAF_THUMB_PIXEL_SIZE)];
}

static NSData *SeafDownsampledJPEGDataFromImageSource(CGImageSourceRef source,
                                                      int maxPixelSize,
                                                      CGFloat quality,
                                                      UIImage **outImage)
{
    if (!source) return nil;
    NSDictionary *options = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(MAX(1, maxPixelSize)),
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
    };
    CGImageRef cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    if (!cgThumb) return nil;

    UIImage *thumbImage = [UIImage imageWithCGImage:cgThumb scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(cgThumb);
    if (!thumbImage) return nil;

    NSData *jpegData = UIImageJPEGRepresentation(thumbImage, quality);
    if (outImage) {
        *outImage = [Utils decodedImageWithImage:thumbImage] ?: thumbImage;
    }
    return jpegData;
}

// Types only thumbnail-server can render need a gate, or every request on a
// server without it ends in 400 plus a backoff cycle. For video and sdoc the
// directory listing is the signal: Seahub lists their thumbnail source exactly
// when thumbnail-server is enabled, so "" (listed none) skips the request and nil
// (search results, old caches) keeps it. xmind is never listed at all, so it goes
// by the ping probe. Images, pdf, epub are never gated: Seahub renders those
// itself, and without thumbnail-server their source is listed only once the thumb
// exists, which says nothing about support.
static BOOL SeafServerCannotThumbFile(SeafFile *file)
{
    NSString *name = file.name;
    if ([Utils isXmindFile:name]) {
        return !file.connection.isThumbnailServerAvailable;
    }
    if ([Utils isServerThumbVideoFile:name] || [Utils isSdocFile:name]) {
        NSString *src = file.thumbnailURLStr;
        return src != nil && src.length == 0;
    }
    return NO;
}

@implementation SeafCacheManager (Thumb)

// Check if it is an image type
- (BOOL)isImageFile:(SeafFile *)file
{
    return [Utils isImageFile:file.name];
}

// Check if it is a video type
- (BOOL)isVideoFile:(SeafFile *)file
{
    return [Utils isVideoFile:file.name];
}

- (BOOL)isGridHighResPhotoFileName:(NSString *)fileName
{
    static NSSet<NSString *> *exts = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // Explicitly excludes heif (thumbnail-server returns 400), gif, webp, pdf, sdoc, video.
        exts = [NSSet setWithArray:@[@"jpg", @"jpeg", @"png", @"heic"]];
    });
    NSString *ext = fileName.pathExtension.lowercaseString;
    return ext.length > 0 && [exts containsObject:ext];
}

- (int)preferredGridThumbPixelSizeForFile:(SeafFile *)file
{
    if (!file) return SEAF_THUMB_PIXEL_SIZE;
    // Local thumbnails are generated at 512px regardless of the server's photo whitelist.
    if ([file.connection isEncrypted:file.repoId]) {
        return SEAF_THUMB_GRID_PIXEL_SIZE;
    }
    if (!self.gridHighResThumbEnabled) {
        return SEAF_THUMB_PIXEL_SIZE;
    }
    if (![self isGridHighResPhotoFileName:file.name]) {
        return SEAF_THUMB_PIXEL_SIZE;
    }
    BOOL apiAllows = file.connection.isNewThumbnailApiSupported || self.gridHighResThumbForLegacyApiEnabled;
    return apiAllows ? SEAF_THUMB_GRID_PIXEL_SIZE : SEAF_THUMB_PIXEL_SIZE;
}

- (NSTimeInterval)thumbFailureTime
{
    return [NSDate timeIntervalSinceReferenceDate];
}

- (void)markThumbDownloadPermanentlyFailedForFile:(SeafFile *)file
{
    [self markThumbDownloadPermanentlyFailedForFile:file pixelSize:SEAF_THUMB_PIXEL_SIZE];
}

- (void)markThumbDownloadPermanentlyFailedForFile:(SeafFile *)file pixelSize:(int)pixelSize
{
    if (!file) return;
    NSString *key = SeafThumbFailKeyForFile(file, pixelSize);
    NSCache<NSString *, SeafThumbFailRecord *> *records = SeafThumbFailRecords();
    @synchronized (records) {
        SeafThumbFailRecord *record = [records objectForKey:key] ?: [SeafThumbFailRecord new];
        record.permanent = YES;
        [records setObject:record forKey:key];
    }
}

- (void)markThumbDownloadTransientlyFailedForFile:(SeafFile *)file
{
    [self markThumbDownloadTransientlyFailedForFile:file pixelSize:SEAF_THUMB_PIXEL_SIZE];
}

- (void)markThumbDownloadTransientlyFailedForFile:(SeafFile *)file pixelSize:(int)pixelSize
{
    if (!file) return;
    NSString *key = SeafThumbFailKeyForFile(file, pixelSize);
    NSCache<NSString *, SeafThumbFailRecord *> *records = SeafThumbFailRecords();
    @synchronized (records) {
        SeafThumbFailRecord *record = [records objectForKey:key] ?: [SeafThumbFailRecord new];
        record.serverFailures += 1;
        NSTimeInterval now = [self thumbFailureTime];
        record.lastFailure = now;
        record.retryNotBefore = now + kSeafThumbRetryBackoff;
        [records setObject:record forKey:key];
    }
}

- (void)markThumbDownloadBusyForFile:(SeafFile *)file
{
    [self markThumbDownloadBusyForFile:file pixelSize:SEAF_THUMB_PIXEL_SIZE retryAfter:0];
}

- (NSInteger)markThumbDownloadBusyForFile:(SeafFile *)file pixelSize:(int)pixelSize retryAfter:(NSTimeInterval)retryAfter
{
    if (!file) return 0;
    NSString *key = SeafThumbFailKeyForFile(file, pixelSize);
    NSCache<NSString *, SeafThumbFailRecord *> *records = SeafThumbFailRecords();
    @synchronized (records) {
        SeafThumbFailRecord *record = [records objectForKey:key] ?: [SeafThumbFailRecord new];
        record.busyFailures += 1;
        NSTimeInterval wait = retryAfter > kSeafThumbRetryBackoff ? MIN(retryAfter, kSeafThumbMaxRetryAfter) : kSeafThumbRetryBackoff;
        NSTimeInterval now = [self thumbFailureTime];
        record.lastFailure = now;
        record.retryNotBefore = now + wait;
        [records setObject:record forKey:key];
        return record.busyFailures;
    }
}

- (void)markThumbDownloadForbiddenForFile:(SeafFile *)file pixelSize:(int)pixelSize
{
    if (!file) return;
    NSString *key = SeafThumbFailKeyForFile(file, pixelSize);
    NSCache<NSString *, SeafThumbFailRecord *> *records = SeafThumbFailRecords();
    @synchronized (records) {
        SeafThumbFailRecord *record = [records objectForKey:key] ?: [SeafThumbFailRecord new];
        // Non-permanent short backoff so recovered permissions allow retry.
        NSTimeInterval now = [self thumbFailureTime];
        record.lastFailure = now;
        record.retryNotBefore = now + kSeafThumbForbiddenBackoff;
        [records setObject:record forKey:key];
    }
}

- (void)markThumbDownloadUnauthorizedForConnection:(SeafConnection *)connection authGeneration:(NSUInteger)authGeneration
{
    if (!connection) return;
    NSString *key = SeafThumbAuthBackoffKey(connection.accountIdentifier, authGeneration);
    NSMutableDictionary<NSString *, NSNumber *> *map = SeafThumbAuthBackoffs();
    @synchronized (map) {
        map[key] = @([self thumbFailureTime] + kSeafThumbAuthBackoff);
    }
}

- (void)clearThumbDownloadFailedForFile:(SeafFile *)file
{
    [self clearThumbDownloadFailedForFile:file pixelSize:SEAF_THUMB_PIXEL_SIZE];
}

- (void)clearThumbDownloadFailedForFile:(SeafFile *)file pixelSize:(int)pixelSize
{
    if (!file) return;
    NSString *key = SeafThumbFailKeyForFile(file, pixelSize);
    NSCache<NSString *, SeafThumbFailRecord *> *records = SeafThumbFailRecords();
    @synchronized (records) {
        [records removeObjectForKey:key];
    }
}

- (void)clearThumbAuthBackoffForAccount:(NSString *)accountIdentifier
{
    NSMutableDictionary<NSString *, NSNumber *> *map = SeafThumbAuthBackoffs();
    @synchronized (map) {
        if (accountIdentifier.length == 0) {
            [map removeAllObjects];
            return;
        }
        NSString *prefix = [accountIdentifier stringByAppendingString:@"|"];
        NSArray<NSString *> *keys = [map.allKeys copy];
        for (NSString *key in keys) {
            if ([key hasPrefix:prefix]) {
                [map removeObjectForKey:key];
            }
        }
    }
}

- (void)clearAllThumbFailureRecords
{
    NSCache<NSString *, SeafThumbFailRecord *> *records = SeafThumbFailRecords();
    @synchronized (records) {
        [records removeAllObjects];
    }
    NSMutableDictionary<NSString *, NSNumber *> *map = SeafThumbAuthBackoffs();
    @synchronized (map) {
        [map removeAllObjects];
    }
}

- (BOOL)isThumbAuthBackedOffForFile:(SeafFile *)file
{
    SeafConnection *conn = file.connection;
    if (!conn) return NO;
    NSString *key = SeafThumbAuthBackoffKey(conn.accountIdentifier, conn.authGeneration);
    NSMutableDictionary<NSString *, NSNumber *> *map = SeafThumbAuthBackoffs();
    @synchronized (map) {
        NSNumber *notBefore = map[key];
        if (!notBefore) return NO;
        if ([self thumbFailureTime] >= notBefore.doubleValue) {
            [map removeObjectForKey:key];
            return NO;
        }
        return YES;
    }
}

- (BOOL)shouldSkipThumbDownloadForFile:(SeafFile *)file
{
    return [self shouldSkipThumbDownloadForFile:file pixelSize:SEAF_THUMB_PIXEL_SIZE];
}

- (BOOL)shouldSkipThumbDownloadForFile:(SeafFile *)file pixelSize:(int)pixelSize
{
    if (!file) return NO;
    if ([self isThumbAuthBackedOffForFile:file]) return YES;
    NSString *key = SeafThumbFailKeyForFile(file, pixelSize);
    NSCache<NSString *, SeafThumbFailRecord *> *records = SeafThumbFailRecords();
    @synchronized (records) {
        SeafThumbFailRecord *record = [records objectForKey:key];
        if (!record) return NO;
        if (record.permanent) return YES;                                    // never retry this version/size
        if (record.serverFailures >= kSeafThumbMaxServerFailures) return YES; // gave up after repeated counted failures
        NSTimeInterval notBefore = record.retryNotBefore > 0 ? record.retryNotBefore : (record.lastFailure + kSeafThumbRetryBackoff);
        if ([self thumbFailureTime] < notBefore) return YES;
        // Keep the first busy response across its backoff so the next one can trigger fallback.
        if (record.busyFailures >= SeafThumbBusyFailureLimit) {
            record.busyFailures = 0;
        }
        return NO;
    }
}

- (NSInteger)busyFailureCountForFile:(SeafFile *)file pixelSize:(int)pixelSize
{
    if (!file) return 0;
    NSString *key = SeafThumbFailKeyForFile(file, pixelSize);
    NSCache<NSString *, SeafThumbFailRecord *> *records = SeafThumbFailRecords();
    @synchronized (records) {
        SeafThumbFailRecord *record = [records objectForKey:key];
        return record ? record.busyFailures : 0;
    }
}

- (BOOL)canFetchRemoteThumbForFile:(SeafFile *)file pixelSize:(int)pixelSize
{
    if (!file || file.isDeleted) return NO;
    if (![Utils isServerThumbFile:file.name]) return NO;
    if ([file.connection isEncrypted:file.repoId]) return NO;
    if ([self shouldSkipThumbDownloadForFile:file pixelSize:pixelSize]) return NO;
    if (SeafServerCannotThumbFile(file)) return NO;
    return YES;
}

/// Return icon: if it's an image/video/PDF, try to get the thumbnail, otherwise return the default icon
- (UIImage *_Nullable)iconForFile:(SeafFile *)file
{
    if (!file.oid) {
        NSString *cacheOid = [[SeafRealmManager shared] getOidForUniKey:file.uniqueKey serverMtime:file.mtime];
        if (cacheOid && cacheOid.length > 0) {
            file.oid = cacheOid;
        }
    }
    if ([Utils isServerThumbFile:file.name]) {
        if (![file.connection isEncrypted:file.repoId]) {
            if (!file.isDeleted) {
                UIImage *img = [self thumbForFile:file];
                if (img) {
                    return img;
                }
                else if ([self shouldSkipThumbDownloadForFile:file]) {
                    return nil;
                }
                else if (SeafServerCannotThumbFile(file)) {
                    return nil;
                }
                else if (!file.thumbTaskForQueue) {
                    SeafThumb *thb = [[SeafThumb alloc] initWithSeafFile:file];
                    file.thumbTaskForQueue = thb;
                    [SeafDataTaskManager.sharedObject addThumbTask:thb];
                }
            } else {
                return nil;
            }
        } else if ([file.connection isDecrypted:file.repoId]) {
            Debug("file has decrypted");
            UIImage *img = [self thumbForFile:file];
            if (img) {
                return img;
            }
        } else {
            return nil;
        }
    }
    return nil;
}

/// Cancel thumbnail download or generation
- (void)cancelThumbForFile:(SeafFile *)file
{
    if (file.thumbTaskForQueue) {
        [file.thumbTaskForQueue cancel];
        file.thumbTaskForQueue = nil;
    }
}

- (NSString *)existingDiskThumbPathForFile:(SeafFile *)file pixelSize:(int)pixelSize {
    NSString *primary = [self thumbCachePathForFile:file pixelSize:pixelSize];
    if (primary.length && [Utils fileExistsAtPath:primary]) {
        return primary;
    }
    if (SeafNormalizeThumbSize(pixelSize) == SEAF_THUMB_PIXEL_SIZE && file.oid.length == 0) {
        NSString *legacy = SeafLegacyThumbMtimePath(file);
        if (legacy.length && [Utils fileExistsAtPath:legacy]) {
            return legacy;
        }
    }
    return nil;
}

- (UIImage *)memoryThumbForFile:(SeafFile *)file
                  preferredSize:(int)preferredSize
                   resolvedSize:(int *)outResolvedSize {
    if (!file) {
        if (outResolvedSize) *outResolvedSize = 0;
        return nil;
    }
    int primarySize = SeafNormalizeThumbSize(preferredSize);
    int alternateSize = (primarySize == SEAF_THUMB_GRID_PIXEL_SIZE) ? SEAF_THUMB_PIXEL_SIZE : SEAF_THUMB_GRID_PIXEL_SIZE;
    int sizes[2] = { primarySize, alternateSize };
    for (int i = 0; i < 2; i++) {
        int size = sizes[i];
        NSString *path = [self thumbCachePathForFile:file pixelSize:size];
        UIImage *img = [self getThumbFromCache:path];
        if (!img && size == SEAF_THUMB_PIXEL_SIZE && file.oid.length == 0) {
            img = [self getThumbFromCache:SeafLegacyThumbMtimePath(file)];
        }
        if (img) {
            if (outResolvedSize) *outResolvedSize = size;
            return img;
        }
    }
    if (outResolvedSize) *outResolvedSize = 0;
    return nil;
}

- (void)loadCachedThumbForFile:(SeafFile *)file
                 preferredSize:(int)preferredSize
                    completion:(void (^)(UIImage * _Nullable, int))completion {
    if (!completion) return;
    if (!file) {
        completion(nil, 0);
        return;
    }
    int primarySize = SeafNormalizeThumbSize(preferredSize);
    int alternateSize = (primarySize == SEAF_THUMB_GRID_PIXEL_SIZE) ? SEAF_THUMB_PIXEL_SIZE : SEAF_THUMB_GRID_PIXEL_SIZE;
    int memSize = 0;
    UIImage *memImg = [self memoryThumbForFile:file preferredSize:primarySize resolvedSize:&memSize];
    if (memImg && memSize == primarySize) {
        if ([NSThread isMainThread]) {
            completion(memImg, memSize);
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(memImg, memSize);
            });
        }
        return;
    }

    NSUInteger clearGen = self.thumbCacheClearGeneration;
    __weak typeof(self) weakSelf = self;
    [self enqueueThumbDiskBlock:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.thumbCacheClearGeneration != clearGen) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(nil, 0);
            });
            return;
        }
        UIImage *resolvedImg = nil;
        int resolvedSize = 0;
        int sizes[2] = { primarySize, alternateSize };
        for (int i = 0; i < 2; i++) {
            int size = sizes[i];
            NSString *diskPath = [strongSelf existingDiskThumbPathForFile:file pixelSize:size];
            if (!diskPath) continue;
            UIImage *warmed = [strongSelf getThumbFromCache:diskPath] ?: [strongSelf warmThumbCacheAtPath:diskPath];
            if (warmed) {
                resolvedImg = warmed;
                resolvedSize = size;
                break;
            }
            NSError *error = nil;
            if (![[NSFileManager defaultManager] removeItemAtPath:diskPath error:&error]) {
                Debug(@"Failed to delete corrupted thumbnail at path %@: %@", diskPath, error);
            }
        }
        if (strongSelf.thumbCacheClearGeneration != clearGen) {
            resolvedImg = nil;
            resolvedSize = 0;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(resolvedImg, resolvedSize);
        });
    }];
}

- (UIImage *)thumbForFile:(SeafFile *)file {
    int memSize = 0;
    UIImage *mem = [self memoryThumbForFile:file preferredSize:SEAF_THUMB_PIXEL_SIZE resolvedSize:&memSize];
    if (mem) {
        return mem;
    }
    int sizes[2] = { SEAF_THUMB_PIXEL_SIZE, SEAF_THUMB_GRID_PIXEL_SIZE };
    for (int i = 0; i < 2; i++) {
        NSString *thumbpath = [self existingDiskThumbPathForFile:file pixelSize:sizes[i]];
        if (!thumbpath) continue;
        // Memory cache miss: load for display without storing an undecoded JPEG.
        // Warm the cache off the main thread so the next access is hitch-free.
        UIImage *thumb = [UIImage imageWithContentsOfFile:thumbpath];
        if (thumb) {
            [[SeafCacheManager sharedManager] warmThumbCacheInBackgroundAtPath:thumbpath];
            return thumb;
        }
        Debug(@"Thumbnail at path %@ is corrupted or invalid, deleting it.", thumbpath);
        NSError *error = nil;
        if (![[NSFileManager defaultManager] removeItemAtPath:thumbpath error:&error]) {
            Debug(@"Failed to delete corrupted thumbnail at path %@: %@", thumbpath, error);
        }
    }
    return nil;
}

- (NSString *)thumbPath:(NSString *)objId sFile:(SeafFile *)sFile {
    if (!sFile.oid || !objId) return nil;
    return SeafThumbOidPath(objId, SEAF_THUMB_PIXEL_SIZE);
}

- (NSString *)thumbCachePathForFile:(SeafFile *)file {
    return [self thumbCachePathForFile:file pixelSize:SEAF_THUMB_PIXEL_SIZE];
}

- (NSString *)thumbCachePathForFile:(SeafFile *)file pixelSize:(int)pixelSize {
    int size = SeafNormalizeThumbSize(pixelSize);
    return file.oid.length ? SeafThumbOidPath(file.oid, size) : SeafThumbMtimePathForSize(file, size);
}

- (NSString *)decryptedImagePathForFile:(SeafFile *)file {
    if (!file.oid) return nil;
    NSString *cachedPath = [SeafStorage.sharedObject documentPath:file.oid];
    if ([Utils fileExistsAtPath:cachedPath]) {
        return cachedPath;
    }
    NSString *mtimePath = SeafLegacyThumbMtimePath(file);
    if ([Utils fileExistsAtPath:mtimePath]) {
        return mtimePath;
    }
    return nil;
}

- (UIImage *)loadDecryptedImageForFile:(SeafFile *)file {
    NSString *path = [self decryptedImagePathForFile:file];
    return path ? [UIImage imageWithContentsOfFile:path] : nil;
}

- (void)seedGridThumbFromLocalImageData:(NSData *)imageData forOid:(NSString *)oid {
    if (imageData.length == 0 || oid.length == 0) return;
    NSString *targetPath = SeafThumbOidPath(oid, SEAF_THUMB_GRID_PIXEL_SIZE);
    NSUInteger clearGen = self.thumbCacheClearGeneration;
    __weak typeof(self) weakSelf = self;
    [self enqueueThumbDiskBlock:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.thumbCacheClearGeneration != clearGen) return;
        if ([Utils fileExistsAtPath:targetPath]) return;
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)imageData, NULL);
        if (!source) return;
        UIImage *decoded = nil;
        NSData *jpegData = SeafDownsampledJPEGDataFromImageSource(source, SEAF_THUMB_GRID_PIXEL_SIZE, kSeafLocalThumbJPEGQuality, &decoded);
        CFRelease(source);
        if (!jpegData || strongSelf.thumbCacheClearGeneration != clearGen) return;
        [[NSFileManager defaultManager] createDirectoryAtPath:SeafStorage.sharedObject.thumbsDir withIntermediateDirectories:YES attributes:nil error:nil];
        if ([jpegData writeToFile:targetPath atomically:YES] && decoded && strongSelf.thumbCacheClearGeneration == clearGen) {
            [strongSelf saveThumbToCache:decoded key:targetPath];
        }
    }];
}

- (void)seedGridThumbFromLocalImagePath:(NSString *)localPath forOid:(NSString *)oid {
    if (localPath.length == 0 || oid.length == 0) return;
    NSString *targetPath = SeafThumbOidPath(oid, SEAF_THUMB_GRID_PIXEL_SIZE);
    NSUInteger clearGen = self.thumbCacheClearGeneration;
    __weak typeof(self) weakSelf = self;
    [self enqueueThumbDiskBlock:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.thumbCacheClearGeneration != clearGen) return;
        if ([Utils fileExistsAtPath:targetPath]) return;
        NSURL *url = [NSURL fileURLWithPath:localPath];
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
        if (!source) return;
        UIImage *decoded = nil;
        NSData *jpegData = SeafDownsampledJPEGDataFromImageSource(source, SEAF_THUMB_GRID_PIXEL_SIZE, kSeafLocalThumbJPEGQuality, &decoded);
        CFRelease(source);
        if (!jpegData || strongSelf.thumbCacheClearGeneration != clearGen) return;
        [[NSFileManager defaultManager] createDirectoryAtPath:SeafStorage.sharedObject.thumbsDir withIntermediateDirectories:YES attributes:nil error:nil];
        if ([jpegData writeToFile:targetPath atomically:YES] && decoded && strongSelf.thumbCacheClearGeneration == clearGen) {
            [strongSelf saveThumbToCache:decoded key:targetPath];
        }
    }];
}

- (void)saveThumbFromEncrypetedFile:(SeafFile *)seafFile {
    if ([seafFile isKindOfClass:[SeafFile class]] && [seafFile isImageFile]) {
        SeafFile *sFile = (SeafFile *)seafFile;
        if ([sFile.connection isEncrypted:sFile.repoId] && [sFile.connection isDecrypted:sFile.repoId]) {
            NSUInteger clearGen = self.thumbCacheClearGeneration;
            [self enqueueThumbDiskBlock:^{
                if (self.thumbCacheClearGeneration != clearGen) return;

                // Generate 512px grid-ready thumbnail locally via ImageIO to avoid
                // full-resolution UIImage decoding spikes and fix the 256px regression.
                int pixelSize = SEAF_THUMB_GRID_PIXEL_SIZE;
                NSString *oidPath = sFile.oid.length ? SeafThumbOidPath(sFile.oid, pixelSize) : nil;
                NSString *mtimePath = SeafThumbMtimePathForSize(sFile, pixelSize);

                if ((!oidPath || ![Utils fileExistsAtPath:oidPath]) &&
                    ![Utils fileExistsAtPath:mtimePath]) {

                    NSString *sourcePath = [self decryptedImagePathForFile:sFile];
                    if (!sourcePath) {
                        Debug("Failed to locate decrypted source image");
                        return;
                    }
                    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:sourcePath], NULL);
                    if (!source) {
                        Debug("Failed to create image source for encrypted file");
                        return;
                    }
                    UIImage *decoded = nil;
                    NSData *imageData = SeafDownsampledJPEGDataFromImageSource(source, pixelSize, kSeafLocalThumbJPEGQuality, &decoded);
                    CFRelease(source);

                    if (imageData && self.thumbCacheClearGeneration == clearGen) {
                        [[NSFileManager defaultManager] createDirectoryAtPath:SeafStorage.sharedObject.thumbsDir withIntermediateDirectories:YES attributes:nil error:nil];
                        if (oidPath) {
                            [imageData writeToFile:oidPath atomically:YES];
                        }
                        [imageData writeToFile:mtimePath atomically:YES];

                        if (decoded) {
                            [self saveThumbToCache:decoded key:oidPath ?: mtimePath];
                        }
                        Debug("Encrypted thumbnail saved successfully at %dpx", pixelSize);
                        [sFile finishDownloadThumb:YES];
                    }
                }
            }];
        }
    }
}

@end
