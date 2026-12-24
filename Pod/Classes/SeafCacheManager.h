//
//  SeafMemoryCacheManager.h
//  Seafile
//
//  Created by threezhao on 2024/9/17.
//

#import <Foundation/Foundation.h>
@class SeafFile;
@class SeafConnection;
@class SeafBase;
@interface SeafCacheManager : NSObject

// Singleton method
+ (SeafCacheManager *)sharedManager;

// Thumbnail cache (maintain existing functionality)
@property (nonatomic, assign, readonly) NSUInteger thumbCacheClearGeneration;
/// Build/runtime switch for requesting 512px grid thumbnails on common photos (defaults to main app only).
@property (nonatomic, assign) BOOL gridHighResThumbEnabled;
/// Allows 512px requests on legacy <=13.0 thumbnail endpoint when gridHighResThumbEnabled is YES.
@property (nonatomic, assign) BOOL gridHighResThumbForLegacyApiEnabled;

- (void)clearThumbMemoryAndFailureCaches;
- (void)saveThumbToCache:(UIImage *)image key:(NSString *)key;
- (UIImage *)getThumbFromCache:(NSString *)key;
/// Read thumb from disk if needed, force-decode, and store in memory cache.
/// Prefer calling off the main thread (e.g. after a thumb download finishes).
- (UIImage *)warmThumbCacheAtPath:(NSString *)path;

/// Fire-and-forget variant for cache misses on the display path. Decodes run on a
/// bounded queue and are deduplicated by path, so fast scrolling over a grid
/// cannot pile up one full-size decode per cell per pass.
- (void)warmThumbCacheInBackgroundAtPath:(NSString *)path;

/// Same bounded queue as above, for callers that need the decoded result.
/// `completion` runs on that queue, not the main queue.
- (void)warmThumbCacheAtPath:(NSString *)path
                  completion:(void (^)(UIImage *_Nullable image))completion;

/// Run bounded disk read/decode work on `thumbWarmQueue`.
- (void)enqueueThumbDiskBlock:(dispatch_block_t)block;

// File cache
- (NSString *)getCachedPath:(NSString *)fileId;
- (void)saveFileToCache:(NSString *)path fileId:(NSString *)fileId;
- (BOOL)isCached:(NSString *)fileId;
//- (void)clearFileCache:(NSString *)fileId;

// Cache configuration
- (void)setMemoryCacheLimit:(NSUInteger)totalCostLimit countLimit:(NSUInteger)countLimit;
- (void)setDiskCacheLimit:(unsigned long long)maxSize;

// Cache management
- (unsigned long long)totalCacheSize;
- (void)clearAllCache;
- (void)trimCacheToSize:(unsigned long long)maxSize;

// New interfaces to replace cache logic in SeafFile
- (BOOL)fileHasCache:(SeafFile *)file;
- (BOOL)loadFileCache:(SeafFile *)file;
- (BOOL)saveFileCache:(SeafFile *)file;
- (void)clearFileCache:(SeafFile *)file;
- (void)deleteCacheForFile:(SeafFile *)file;
- (BOOL)realLoadCache:(SeafFile *)file;
- (void)saveOidToLocalDB:(NSString *)oid seafFile:(SeafFile *)sFile connection:(SeafConnection *)conn;
- (NSString *)cachePathForFile:(SeafFile *)file;
- (void)updateWithEntry:(SeafBase *)entry sFile:(SeafFile *)sFile;

- (NSString *)getCachePathForFile:(SeafFile *)file;

// URL 图片缓存（与评论/预览页复用）
- (UIImage *)getImageForURL:(NSString *)url;
- (void)storeImage:(UIImage *)image forURL:(NSString *)url;
@end
