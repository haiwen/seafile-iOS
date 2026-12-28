//
//  SeafCacheManager+Thumb.h
//  Seafile
//
//  Created by henry on 2025/1/24.
//

#import "SeafCacheManager.h"

NS_ASSUME_NONNULL_BEGIN

@class SeafConnection;

/// At this many busy responses, allow fallback and end the round until cooldown expires.
enum { SeafThumbBusyFailureLimit = 2 };

@interface SeafCacheManager (Thumb)

/// Returns the icon for a SeafFile (if it's an image/video, it first tries to get it from the thumbnail cache, if not available, it initiates generation/download logic)
- (UIImage *_Nullable)iconForFile:(SeafFile *)file;

/// Generate or download a thumbnail (if it already exists, read it directly), and callback upon success
- (void)generateThumbForFile:(SeafFile *)file completion:(void (^)(BOOL success, UIImage *_Nullable thumb))completion;

/// Cancel thumbnail download or generation
- (void)cancelThumbForFile:(SeafFile *)file;

// Determine if the file is an image/video file based on the file
- (BOOL)isImageFile:(SeafFile *)file;
- (BOOL)isVideoFile:(SeafFile *)file;

/// Strict photo whitelist eligible for 512px grid thumbnails (jpg/jpeg/png/heic).
- (BOOL)isGridHighResPhotoFileName:(NSString *)fileName;
/// Prefer 512px for local encrypted thumbnails and eligible remote grid photos.
- (int)preferredGridThumbPixelSizeForFile:(SeafFile *)file;

- (UIImage *)thumbForFile:(SeafFile *)file;

/// Lookup in-memory thumbnail only, preferring `preferredSize` and falling back to the alternate size.
- (UIImage *_Nullable)memoryThumbForFile:(SeafFile *)file
                           preferredSize:(int)preferredSize
                            resolvedSize:(int *_Nullable)outResolvedSize;

/// Check memory first, then read and decode disk cache off the main thread on `thumbWarmQueue`.
/// Completion is always invoked on the main queue.
- (void)loadCachedThumbForFile:(SeafFile *)file
                 preferredSize:(int)preferredSize
                    completion:(void (^)(UIImage *_Nullable image, int resolvedSize))completion;

/// Returns YES if a remote thumbnail fetch is permitted for `file` at `pixelSize`.
- (BOOL)canFetchRemoteThumbForFile:(SeafFile *)file pixelSize:(int)pixelSize;

- (NSString *)thumbPath:(NSString *)objId sFile:(SeafFile *)sFile;

/// On-disk cache path for a file's thumbnail at SEAF_THUMB_PIXEL_SIZE (256px).
- (NSString *)thumbCachePathForFile:(SeafFile *)file;

/// On-disk cache path for a file's thumbnail at a specific pixel size:
/// `{oid}-{size}px`, or `{sha256_16(account|repo|path|mtime)}-{size}px` when oid is unknown.
- (NSString *)thumbCachePathForFile:(SeafFile *)file pixelSize:(int)pixelSize;

- (void)saveThumbFromEncrypetedFile:(SeafFile *)seafFile;

/// Asynchronously downsample local image data/path to 512px JPEG and store under `{oid}-512px`.
- (void)seedGridThumbFromLocalImageData:(NSData *)imageData forOid:(NSString *)oid;
- (void)seedGridThumbFromLocalImagePath:(NSString *)localPath forOid:(NSString *)oid;

/// Remember a failed thumbnail fetch so we do not spin-retry on every cell refresh.
/// Record a permanent failure (404/415 etc.: this file version can't be thumbnailed).
- (void)markThumbDownloadPermanentlyFailedForFile:(SeafFile *)file;
- (void)markThumbDownloadPermanentlyFailedForFile:(SeafFile *)file pixelSize:(int)pixelSize;
/// Record a counted transient failure (400, 500 and other 5xx, non-image body):
/// short backoff, and the file is given up for the session after a few of them.
- (void)markThumbDownloadTransientlyFailedForFile:(SeafFile *)file;
- (void)markThumbDownloadTransientlyFailedForFile:(SeafFile *)file pixelSize:(int)pixelSize;
/// Record a busy signal (408/429/502/503/504, timeout) with a per-round count.
- (void)markThumbDownloadBusyForFile:(SeafFile *)file;
- (NSInteger)markThumbDownloadBusyForFile:(SeafFile *)file pixelSize:(int)pixelSize retryAfter:(NSTimeInterval)retryAfter;
/// Record a 403 forbidden response as a non-permanent short backoff.
- (void)markThumbDownloadForbiddenForFile:(SeafFile *)file pixelSize:(int)pixelSize;
/// Record a 401 unauthorized response as an account-scoped short backoff (never permanent).
- (void)markThumbDownloadUnauthorizedForConnection:(SeafConnection *)connection authGeneration:(NSUInteger)authGeneration;
/// Clear any failure record (e.g. after a successful download).
- (void)clearThumbDownloadFailedForFile:(SeafFile *)file;
- (void)clearThumbDownloadFailedForFile:(SeafFile *)file pixelSize:(int)pixelSize;
- (void)clearThumbAuthBackoffForAccount:(nullable NSString *)accountIdentifier;
- (void)clearAllThumbFailureRecords;
/// Whether this account is currently in a short HTTP 401 backoff window for thumbnails.
- (BOOL)isThumbAuthBackedOffForFile:(SeafFile *)file;
/// Whether a thumbnail download should be skipped now (permanent / retry cap reached / within backoff).
- (BOOL)shouldSkipThumbDownloadForFile:(SeafFile *)file;
- (BOOL)shouldSkipThumbDownloadForFile:(SeafFile *)file pixelSize:(int)pixelSize;
- (NSInteger)busyFailureCountForFile:(SeafFile *)file pixelSize:(int)pixelSize;

@end

NS_ASSUME_NONNULL_END
