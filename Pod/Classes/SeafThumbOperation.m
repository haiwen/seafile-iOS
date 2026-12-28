//
//  SeafThumbOperation.m
//  Seafile
//
//  Created by henry on 2024/11/11.
//
// SeafThumbOperation.m

#import "SeafThumbOperation.h"
#import "SeafFile.h"
#import "SeafConnection.h"
#import "SeafStorage.h"
#import "SeafBase.h"
#import "SeafRepos.h"
#import "SeafCacheManager.h"
#import "Utils.h"
#import "Debug.h"
#import "SeafCacheManager+Thumb.h"
#import <AFNetworking/AFHTTPSessionManager.h> // For AFHTTPSessionManager
#import <AFNetworking/AFNetworkReachabilityManager.h> // For AFNetworkReachabilityManager

@interface SeafThumbOperation ()

@property (nonatomic, assign) BOOL executing;
@property (nonatomic, assign) BOOL finished;

@property (strong, nonatomic) NSURLSessionDownloadTask *thumbTask;
@property (strong, nonatomic) NSProgress *progress;

@property (nonatomic, strong) NSMutableArray<NSURLSessionTask *> *taskList;
@property (nonatomic, assign) BOOL operationCompleted;

// Set once, under @synchronized(self), by whichever thread first reports a thumb
// result. Decode/warm now finishes on a global queue while cancel comes from the
// main queue, so without this gate both can pass the completion check and report
// twice.
@property (nonatomic, assign) BOOL thumbResultReported;

/// Generation claimed for the shared on-disk thumb path. Only the current owner
/// may delete that path on cancel/error, so a cancelled op cannot wipe a newer
/// download that reused the same target.
@property (nonatomic, assign) NSInteger thumbPathGeneration;

@end

@implementation SeafThumbOperation

@synthesize executing = _executing;
@synthesize finished = _finished;

// path -> current generation. Protected by @synchronized(SeafThumbPathGenerations()).
static NSMutableDictionary<NSString *, NSNumber *> *SeafThumbPathGenerations(void)
{
    static NSMutableDictionary<NSString *, NSNumber *> *map;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        map = [NSMutableDictionary dictionary];
    });
    return map;
}

static NSInteger SeafThumbClaimPathGeneration(NSString *path)
{
    if (path.length == 0) return 0;
    NSMutableDictionary<NSString *, NSNumber *> *map = SeafThumbPathGenerations();
    @synchronized (map) {
        NSInteger next = map[path].integerValue + 1;
        map[path] = @(next);
        return next;
    }
}

static BOOL SeafThumbOwnsPathGeneration(NSString *path, NSInteger generation)
{
    if (path.length == 0 || generation <= 0) return NO;
    NSMutableDictionary<NSString *, NSNumber *> *map = SeafThumbPathGenerations();
    @synchronized (map) {
        return map[path].integerValue == generation;
    }
}

static void SeafThumbReleasePathGenerationIfOwned(NSString *path, NSInteger generation)
{
    if (path.length == 0 || generation <= 0) return;
    NSMutableDictionary<NSString *, NSNumber *> *map = SeafThumbPathGenerations();
    @synchronized (map) {
        if (map[path].integerValue == generation) {
            [map removeObjectForKey:path];
        }
    }
}

static const NSInteger kSeafThumbMaxBusyRetriesForFallback = 2;

typedef NS_ENUM(NSInteger, SeafThumbFailureKind) {
    SeafThumbFailureNone,         ///< Not recorded: offline, cancelled, DNS and the like.
    SeafThumbFailureAuth401,      ///< 401: account-scoped short backoff; never permanent, never logs out.
    SeafThumbFailureForbidden403, ///< 403: file-scoped short backoff; never permanent.
    SeafThumbFailurePermanent,    ///< 404/415 and other non-auth 4xx: this version cannot be thumbnailed.
    SeafThumbFailureCounted,      ///< 400, 500 and other 5xx: short backoff, given up after a few.
    SeafThumbFailureBusy,         ///< 408/429/502/503/504, request timeout: backoff with capped retry count.
};

/// Parse numeric Retry-After seconds from an HTTP response header (0 if absent/non-numeric).
static NSTimeInterval SeafThumbRetryAfterFromResponse(NSHTTPURLResponse *httpResp)
{
    if (!httpResp) return 0;
    id value = [httpResp valueForHTTPHeaderField:@"Retry-After"];
    if (![value isKindOfClass:[NSString class]]) return 0;
    NSString *trimmed = [(NSString *)value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return 0;
    double seconds = [trimmed doubleValue];
    return seconds > 0 ? seconds : 0;
}

/// How SeafCacheManager+Thumb should remember this failure.
/// 401/403 are kept non-permanent so transient auth or permission glitches recover
/// without banning the file version forever or forcing a global logout.
static SeafThumbFailureKind SeafThumbClassifyFailure(NSHTTPURLResponse *httpResp, NSError *error)
{
    if (httpResp == nil) {
        BOOL timedOut = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorTimedOut;
        return timedOut ? SeafThumbFailureBusy : SeafThumbFailureNone;
    }
    NSInteger status = httpResp.statusCode;
    switch (status) {
        case 401:
            return SeafThumbFailureAuth401;
        case 403:
            return SeafThumbFailureForbidden403;
        case 408: case 429: case 502: case 503: case 504:
            return SeafThumbFailureBusy;
        case 400:
            return SeafThumbFailureCounted;
        default:
            if (status >= 500) return SeafThumbFailureCounted;
            if (status >= 400) return SeafThumbFailurePermanent;
            return SeafThumbFailureNone;
    }
}

- (instancetype)initWithSeafFile:(SeafFile *)file
{
    if (self = [super init]) {
        _file = file;
        _pixelSize = SEAF_THUMB_PIXEL_SIZE;
        _authGeneration = 0;
        _cacheClearGeneration = 0;
        _skipsLegacyFileCallback = NO;
        _executing = NO;
        _finished = NO;
        _taskList = [NSMutableArray array];
        _operationCompleted = NO;
        _thumbResultReported = NO;
        _thumbPathGeneration = 0;
    }
    return self;
}

#pragma mark - NSOperation Overrides

- (BOOL)isAsynchronous
{
    return YES;
}

- (BOOL)isExecuting
{
    @synchronized (self) {
        return _executing;
    }
}

- (BOOL)isFinished
{
    @synchronized (self) {
        return _finished;
    }
}

- (void)start
{
    [self clearTaskList];
    
    if (self.isCancelled) {
        [self finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
        return;
    }

    // Check network availability via sessionMgr (shared reachability monitor) and
    // verify the dedicated thumbSessionMgr exists before issuing the download.
    if (!self.file || !self.file.connection || !self.file.connection.thumbSessionMgr || !self.file.connection.sessionMgr.reachabilityManager.isReachable) {
        Debug(@"[SeafThumbOperation] Network is not available or connection/thumbSessionMgr is invalid at start for: %@", self.file ? self.file.name : @"unknown file");
        [self finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
        return;
    }

    [self willChangeValueForKey:@"isExecuting"];
    @synchronized (self) {
        _executing = YES;
    }
    [self didChangeValueForKey:@"isExecuting"];

    [self downloadThumb];
}

- (void)cancel
{
    [super cancel];
    [self cancelAllRequests];
    // An operation that never started is finished by `start`, which checks
    // isCancelled; only tear down one that is already running.
    BOOL running = NO;
    @synchronized (self) {
        running = _executing && !_operationCompleted;
    }
    if (running) {
        [self finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
    }
}

- (void)cancelAllRequests
{
    for (NSURLSessionTask *task in [self currentTasks]) {
        [task cancel];
    }
    [self clearTaskList];
}

- (NSArray<NSURLSessionTask *> *)currentTasks
{
    @synchronized (self.taskList) {
        return [self.taskList copy];
    }
}

- (void)addTaskToList:(NSURLSessionTask *)task
{
    if (!task) return;
    @synchronized (self.taskList) {
        [self.taskList addObject:task];
    }
}

- (void)clearTaskList
{
    @synchronized (self.taskList) {
        [self.taskList removeAllObjects];
    }
}

#pragma mark - Thumb Download Logic

- (void)downloadThumb
{
    SeafConnection *connection = self.file.connection;
    SeafRepo *repo = [connection getRepo:self.file.repoId];
    int targetSize = (self.pixelSize == 256 || self.pixelSize == 512 || self.pixelSize == 1024) ? self.pixelSize : SEAF_THUMB_PIXEL_SIZE;
    NSUInteger authGen = self.authGeneration > 0 ? self.authGeneration : connection.authGeneration;
    NSUInteger clearGen = self.cacheClearGeneration > 0 ? self.cacheClearGeneration : [SeafCacheManager sharedManager].thumbCacheClearGeneration;
    self.pixelSize = targetSize;
    self.authGeneration = authGen;
    self.cacheClearGeneration = clearGen;

    BOOL needsLongerTimeout = [Utils isServerThumbDocumentFile:self.file.name] || [Utils isServerThumbVideoFile:self.file.name];
    if (repo.encrypted) {
        [self finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
        return;
    }
    // Both the request URL size and the on-disk cache suffix are parameterized by `targetSize`
    // (256 for list/default, 512 for eligible grid photos).
    NSString *thumburl = [connection buildThumbnailRequestPathForFile:self.file pixelSize:targetSize];
    NSURLRequest *downloadRequest = [connection buildRequest:thumburl method:@"GET" form:nil];
    NSMutableURLRequest *mutableDownloadRequest = [downloadRequest mutableCopy];
    // PDF/sdoc/video thumbnail generation on the server can take longer than image thumbs.
    mutableDownloadRequest.timeoutInterval = needsLongerTimeout ? 60.0 : 10.0;
    downloadRequest = [mutableDownloadRequest copy];
    Debug("Request: %@, Timeout: %f", downloadRequest.URL, downloadRequest.timeoutInterval);

    NSString *target = [[SeafCacheManager sharedManager] thumbCachePathForFile:self.file pixelSize:targetSize];

    UIImage *cachedMem = [[SeafCacheManager sharedManager] getThumbFromCache:target];
    if (cachedMem) {
        [self finishDownloadThumbOperation:YES image:cachedMem fallbackEligible:NO];
        return;
    }

    BOOL hasDiskThumb = [Utils fileExistsAtPath:target];
    if (hasDiskThumb) {
        __weak typeof(self) weakSelf = self;
        [[SeafCacheManager sharedManager] warmThumbCacheAtPath:target completion:^(UIImage *warmed) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (strongSelf.isCancelled
                || connection.authGeneration != authGen
                || [SeafCacheManager sharedManager].thumbCacheClearGeneration != clearGen) {
                [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
                return;
            }
            [strongSelf finishDownloadThumbOperation:(warmed != nil) image:warmed fallbackEligible:NO];
        }];
        return;
    }

    if (connection.authGeneration != authGen
        || [SeafCacheManager sharedManager].thumbCacheClearGeneration != clearGen
        || [[SeafCacheManager sharedManager] isThumbAuthBackedOffForFile:self.file]) {
        [self finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
        return;
    }

    // Download to a unique temp file so error bodies (4xx/5xx HTML/JSON) never overwrite `target`.
    NSString *tempDir = SeafStorage.sharedObject.tempDir;
    [[NSFileManager defaultManager] createDirectoryAtPath:tempDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *tempTarget = [tempDir stringByAppendingPathComponent:[NSString stringWithFormat:@"thumb-%@.tmp", NSUUID.UUID.UUIDString]];

    // Claim ownership of the shared target path before starting the download so a
    // later cancelled completion cannot delete a newer op's successful write.
    self.thumbPathGeneration = SeafThumbClaimPathGeneration(target);

    __weak typeof(self) weakSelf = self;
    self.thumbTask = [connection.thumbSessionMgr downloadTaskWithRequest:downloadRequest progress:nil destination:^NSURL *(NSURL *targetPath, NSURLResponse *response) {
        return [NSURL fileURLWithPath:tempTarget];
    } completionHandler:^(NSURLResponse *response, NSURL *filePath, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        NSString *downloadedPath = filePath.path.length ? filePath.path : tempTarget;
        void (^cleanupTempFile)(void) = ^{
            if (downloadedPath.length && ![downloadedPath isEqualToString:target]) {
                [Utils removeFile:downloadedPath];
            }
            if (tempTarget.length && ![tempTarget isEqualToString:downloadedPath] && ![tempTarget isEqualToString:target]) {
                [Utils removeFile:tempTarget];
            }
        };

        if (!strongSelf) {
            cleanupTempFile();
            return;
        }
        NSHTTPURLResponse *httpResp = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        NSInteger generation = strongSelf.thumbPathGeneration;
        BOOL ownsTarget = SeafThumbOwnsPathGeneration(target, generation);
        BOOL staleSessionOrCache = (connection.authGeneration != authGen)
            || ([SeafCacheManager sharedManager].thumbCacheClearGeneration != clearGen);

        if (strongSelf.isCancelled || staleSessionOrCache) {
            cleanupTempFile();
            SeafThumbReleasePathGenerationIfOwned(target, generation);
            [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
            return;
        }
        if (error) {
            cleanupTempFile();
            if (error.code == NSURLErrorCancelled) {
                Debug(@"Task was cancelled %@", strongSelf.file.name);
                SeafThumbReleasePathGenerationIfOwned(target, generation);
                [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
            } else {
                BOOL fallbackEligible = NO;
                switch (SeafThumbClassifyFailure(httpResp, error)) {
                    case SeafThumbFailureAuth401:
                        [[SeafCacheManager sharedManager] markThumbDownloadUnauthorizedForConnection:connection authGeneration:authGen];
                        break;
                    case SeafThumbFailureForbidden403:
                        [[SeafCacheManager sharedManager] markThumbDownloadForbiddenForFile:strongSelf.file pixelSize:targetSize];
                        break;
                    case SeafThumbFailurePermanent:
                        [[SeafCacheManager sharedManager] markThumbDownloadPermanentlyFailedForFile:strongSelf.file pixelSize:targetSize];
                        break;
                    case SeafThumbFailureCounted:
                        [[SeafCacheManager sharedManager] markThumbDownloadTransientlyFailedForFile:strongSelf.file pixelSize:targetSize];
                        fallbackEligible = (targetSize > SEAF_THUMB_PIXEL_SIZE);
                        break;
                    case SeafThumbFailureBusy: {
                        NSTimeInterval retryAfter = SeafThumbRetryAfterFromResponse(httpResp);
                        NSInteger busyCount = [[SeafCacheManager sharedManager] markThumbDownloadBusyForFile:strongSelf.file pixelSize:targetSize retryAfter:retryAfter];
                        fallbackEligible = (targetSize > SEAF_THUMB_PIXEL_SIZE && busyCount >= kSeafThumbMaxBusyRetriesForFallback);
                        break;
                    }
                    case SeafThumbFailureNone:
                        break;
                }
                Debug(@"Thumbnail download failed for %@ (%dpx): %@", strongSelf.file.name, targetSize, error);
                SeafThumbReleasePathGenerationIfOwned(target, generation);
                [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:fallbackEligible];
            }
        }
        else {
            if (!ownsTarget) {
                cleanupTempFile();
                [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
                return;
            }
            if (![UIImage imageWithContentsOfFile:downloadedPath]) {
                // 2xx but body isn't a decodable image (HTML error page, empty body, etc.).
                [[SeafCacheManager sharedManager] markThumbDownloadTransientlyFailedForFile:strongSelf.file pixelSize:targetSize];
                cleanupTempFile();
                SeafThumbReleasePathGenerationIfOwned(target, generation);
                [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:(targetSize > SEAF_THUMB_PIXEL_SIZE)];
                return;
            }

            if (connection.authGeneration != authGen
                || [SeafCacheManager sharedManager].thumbCacheClearGeneration != clearGen) {
                cleanupTempFile();
                SeafThumbReleasePathGenerationIfOwned(target, generation);
                [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
                return;
            }

            NSError *moveError = nil;
            NSFileManager *fm = [NSFileManager defaultManager];
            if ([fm fileExistsAtPath:target]) {
                NSURL *resultingURL = nil;
                BOOL replaced = [fm replaceItemAtURL:[NSURL fileURLWithPath:target]
                                       withItemAtURL:[NSURL fileURLWithPath:downloadedPath]
                                      backupItemName:nil
                                             options:0
                                    resultingItemURL:&resultingURL
                                               error:&moveError];
                if (!replaced) {
                    [Utils removeFile:target];
                    moveError = nil;
                    [fm moveItemAtPath:downloadedPath toPath:target error:&moveError];
                }
            } else {
                [fm moveItemAtPath:downloadedPath toPath:target error:&moveError];
            }
            if (moveError) {
                cleanupTempFile();
                SeafThumbReleasePathGenerationIfOwned(target, generation);
                [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
                return;
            }
            [[SeafCacheManager sharedManager] clearThumbDownloadFailedForFile:strongSelf.file pixelSize:targetSize];

            // Decode + warm memory cache off the main thread so UI refresh receives a ready bitmap.
            [[SeafCacheManager sharedManager] warmThumbCacheAtPath:target completion:^(UIImage *warmed) {
                if (strongSelf.isCancelled
                    || connection.authGeneration != authGen
                    || [SeafCacheManager sharedManager].thumbCacheClearGeneration != clearGen) {
                    SeafThumbReleasePathGenerationIfOwned(target, generation);
                    [strongSelf finishDownloadThumbOperation:NO image:nil fallbackEligible:NO];
                    return;
                }
                SeafThumbReleasePathGenerationIfOwned(target, generation);
                [strongSelf finishDownloadThumbOperation:(warmed != nil) image:warmed fallbackEligible:NO];
            }];
        }
    }];

    [self.thumbTask resume];
    [self addTaskToList:self.thumbTask];
}

- (void)finishDownloadThumbOperation:(BOOL)success
{
    [self finishDownloadThumbOperation:success image:nil fallbackEligible:NO];
}

- (void)finishDownloadThumbOperation:(BOOL)success
                               image:(nullable UIImage *)image
                    fallbackEligible:(BOOL)fallbackEligible
{
    void (^completion)(BOOL, UIImage * _Nullable, int, BOOL) = nil;
    BOOL skipLegacy = NO;
    int pixelSize = self.pixelSize;
    @synchronized (self) {
        if (_thumbResultReported || _operationCompleted) {
            return;
        }
        _thumbResultReported = YES;
        completion = [self.operationCompletionBlock copy];
        skipLegacy = self.skipsLegacyFileCallback;
    }
    if (completion) {
        completion(success, image, pixelSize, fallbackEligible);
    }
    if (!skipLegacy) {
        [self.file finishDownloadThumb:success forTask:self.thumb];
    }
    [self completeOperation];
}

#pragma mark - Operation State Management
- (void)completeOperation
{
    @synchronized (self) {
        if (_operationCompleted) {
            return; // If the operation is already completed, do not repeat
        }

        _operationCompleted = YES;  // Set the flag indicating operation is complete
    }

    // The gate above guarantees a single winner, so the KVO pair is sent exactly
    // once. Send it outside the lock: observers read isExecuting/isFinished, which
    // take the same lock, and they may do so from another thread.
    [self willChangeValueForKey:@"isExecuting"];
    [self willChangeValueForKey:@"isFinished"];
    @synchronized (self) {
        _executing = NO;
        _finished = YES;
    }
    [self didChangeValueForKey:@"isFinished"];
    [self didChangeValueForKey:@"isExecuting"];
}

@end
