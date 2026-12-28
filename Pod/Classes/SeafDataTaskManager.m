//  SeafBackgroundTaskManager.m
//  Pods
//
//  Created by Wei W on 4/9/17.
//
//
// SeafDataTaskManager.m

#import "SeafDataTaskManager.h"
#import "SeafUploadOperation.h"
#import "SeafDownloadOperation.h"
#import "SeafThumbOperation.h"
#import "SeafDir.h"
#import "Debug.h"
#import "SeafResumableUploadStore.h"
#import "SeafResumableUploadSweeper.h"
#import "Utils.h"
#import "SeafStorage.h"
#import <AFNetworking/AFNetworking.h>
#import "SeafUploadFileModel.h"
#import "SeafFile.h"
#import "SeafThumb.h"
#import "Version.h"
#import "SeafCacheManager.h"
#import "SeafCacheManager+Thumb.h"

typedef void (^SeafThumbSubscriberBlock)(BOOL success, UIImage * _Nullable image, int pixelSize, BOOL fallbackEligible);

@interface SeafThumbSubscriptionToken : NSObject
@property (nonatomic, copy) NSString *tokenId;
@property (nonatomic, copy) NSString *coalescingKey;
@property (nonatomic, weak, nullable) SeafThumbOperation *fallbackOp;
@end
@implementation SeafThumbSubscriptionToken
@end

@interface SeafThumbSchedulerEntry : NSObject
@property (nonatomic, copy) NSString *coalescingKey;
@property (nonatomic, copy) NSString *originKey;
@property (nonatomic, copy) NSString *accountIdentifier;
@property (nonatomic, strong) SeafFile *file;
@property (nonatomic, assign) int pixelSize;
@property (nonatomic, assign) NSUInteger authGeneration;
@property (nonatomic, assign) NSUInteger cacheClearGeneration;
@property (nonatomic, assign) BOOL isLongTask;
@property (nonatomic, assign) NSInteger priority;
@property (nonatomic, assign) NSUInteger sequence;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SeafThumbSubscriberBlock> *subscribers;
@property (nonatomic, strong, nullable) SeafThumbOperation *runningOp;
@end
@implementation SeafThumbSchedulerEntry
@end

static NSString *SeafThumbOriginKey(SeafConnection *conn) {
    NSURL *url = [NSURL URLWithString:conn.address ?: @""];
    NSString *scheme = url.scheme.lowercaseString ?: @"https";
    NSString *host = url.host.lowercaseString ?: conn.address.lowercaseString ?: @"";
    NSInteger port = url.port ? url.port.integerValue : ([scheme isEqualToString:@"http"] ? 80 : 443);
    return [NSString stringWithFormat:@"%@://%@:%ld", scheme, host, (long)port];
}

static NSString *SeafThumbCoalescingKey(SeafFile *file, int pixelSize, NSUInteger authGen, NSUInteger cacheClearGen) {
    NSString *versionKey = file.oid.length > 0 ? file.oid : [NSString stringWithFormat:@"m%lld", file.mtime];
    return [NSString stringWithFormat:@"%@|%lu|%lu|%@|%@|%@|%d",
            file.connection.accountIdentifier ?: @"",
            (unsigned long)authGen,
            (unsigned long)cacheClearGen,
            file.repoId ?: @"",
            file.path ?: @"",
            versionKey,
            pixelSize];
}

@interface SeafDataTaskManager()

@property (nonatomic, strong) NSMutableDictionary<NSString *, SeafAccountTaskQueue *> *accountQueueDict;
@property (nonatomic, strong) AFNetworkReachabilityManager *reachabilityManager;
@property (nonatomic, assign, readwrite) BOOL usesOriginThumbnailScheduler;
@property (nonatomic, assign, readwrite) NSUInteger maxConcurrentThumbsPerOrigin;
@property (nonatomic, assign, readwrite) NSUInteger maxConcurrentLongThumbsPerOrigin;
@property (nonatomic, strong) NSOperationQueue *originThumbQueue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SeafThumbSchedulerEntry *> *waitingThumbEntries;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SeafThumbSchedulerEntry *> *activeThumbEntries;
@property (nonatomic, strong) NSMutableDictionary<NSString *, SeafThumbSchedulerEntry *> *thumbEntriesByToken;
@property (nonatomic, strong) NSMapTable<SeafThumb *, id> *legacyThumbTokenMap;
@property (nonatomic, assign) NSUInteger nextThumbSequence;

@end

@implementation SeafDataTaskManager

+ (SeafDataTaskManager *)sharedObject
{
    static SeafDataTaskManager *object = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        object = [SeafDataTaskManager new];
    });
    return object;
}

- (id)init
{
    if (self = [super init]) {
        _accountQueueDict = [NSMutableDictionary new];
        _finishBlock = nil;
        _originThumbQueue = [[NSOperationQueue alloc] init];
        _originThumbQueue.name = @"com.seafile.originThumbQueue";
        _originThumbQueue.maxConcurrentOperationCount = NSOperationQueueDefaultMaxConcurrentOperationCount;
        _originThumbQueue.qualityOfService = NSQualityOfServiceUserInitiated;
        _waitingThumbEntries = [NSMutableDictionary dictionary];
        _activeThumbEntries = [NSMutableDictionary dictionary];
        _thumbEntriesByToken = [NSMutableDictionary dictionary];
        _legacyThumbTokenMap = [NSMapTable weakToStrongObjectsMapTable];
        _nextThumbSequence = 1;
        
        // initial network monitor
        [self setupNetworkMonitoring];
    }
    return self;
}

#pragma mark - Upload Tasks

#if DEBUG
/// Resumable upload hardening plan §6.2: the launch argument
/// `-SeafDebugUpload "<repo id>|<folder>|<file path>[|overwrite]"` queues one
/// upload of a copy of that file, so fault scenarios run without the UI.
/// Several uploads are separated by ";".
- (void)debugQueueUploadForConnection:(SeafConnection *)conn
{
    NSString *specs = [[NSUserDefaults standardUserDefaults] stringForKey:@"SeafDebugUpload"];
    for (NSString *spec in [specs componentsSeparatedByString:@";"]) {
        NSArray<NSString *> *parts = [spec componentsSeparatedByString:@"|"];
        if (parts.count < 3) continue;
        NSString *source = parts[2];
        NSString *dir = [conn uniqueUploadDir];
        NSString *path = [dir stringByAppendingPathComponent:source.lastPathComponent];
        NSError *error = nil;
        if (![Utils checkMakeDir:dir] || ![[NSFileManager defaultManager] copyItemAtPath:source toPath:path error:&error]) {
            Warning("[ResumableUpload] debug upload: cannot copy %@: %@", source, error);
            continue;
        }
        SeafUploadFile *ufile = [[SeafUploadFile alloc] initWithPath:path];
        ufile.model.overwrite = parts.count > 3 && [parts[3] isEqualToString:@"overwrite"];
        NSString *folder = parts[1].length > 0 ? parts[1] : @"/";
        ufile.udir = [[SeafDir alloc] initWithConnection:conn oid:nil repoId:parts[0] perm:@"rw"
                                                    name:folder.lastPathComponent path:folder mime:nil mtime:0];
        Info("[ResumableUpload] debug upload %@ to %@:%@ task=%@ overwrite=%d", path.lastPathComponent, parts[0], folder,
             ufile.model.taskId, ufile.model.overwrite);
        [self addUploadTask:ufile];
    }
}
#endif

- (BOOL)addUploadTask:(SeafUploadFile *)file {
    return [self addUploadTask:file priority:NSOperationQueuePriorityNormal];
}

- (BOOL)addUploadTask:(SeafUploadFile *)file priority:(NSOperationQueuePriority)priority {
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:file.udir.connection];
    BOOL res = [accountQueue addUploadTask:file priority:priority];
    if (res && file.retryable) {
        [self saveUploadFileToTaskStorage:file];
    }
    return res;
}

- (void)removeUploadTask:(SeafUploadFile *)ufile forAccount:(SeafConnection * _Nonnull)conn
{
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:conn];
    [accountQueue removeUploadTask:ufile];
}

#pragma mark - Download Tasks
- (void)addFileDownloadTask:(SeafFile * _Nonnull)dfile priority:(NSOperationQueuePriority)priority {
    if (!self.reachabilityManager.isReachable) {
        Debug(@"[SeafDataTaskManager] Network is not available. Failing download task for: %@", dfile.name);
        NSError *networkUnreachableError = [NSError errorWithDomain:NSURLErrorDomain
                                                               code:NSURLErrorNotConnectedToInternet
                                                           userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"Network unavailable", @"Seafile")}];

        if ([dfile respondsToSelector:@selector(failedDownload:)]) {
            [dfile failedDownload:networkUnreachableError];
        } else if (dfile.delegate && [dfile.delegate respondsToSelector:@selector(download:failed:)]) {
            dfile.state = SEAF_DENTRY_FAILURE; 
            [dfile.delegate download:dfile failed:networkUnreachableError];
        } else {
            dfile.state = SEAF_DENTRY_FAILURE;
            Debug(@"[SeafDataTaskManager] Could not notify delegate about download failure for: %@ due to network unavailability.", dfile.name);
        }
        return;
    }

    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:dfile.connection];
    [accountQueue addFileDownloadTask:dfile priority:priority];
    if (dfile.retryable) {
        [self saveFileToTaskStorage:dfile];
    }
}

- (void)addFileDownloadTask:(SeafFile * _Nonnull)dfile {
    [self addFileDownloadTask:dfile priority:NSOperationQueuePriorityNormal];
}

#pragma mark - Thumb Tasks

- (void)configureMainAppThumbnailSchedulerWithMaxConcurrentPerOrigin:(NSUInteger)maxConcurrent
                                                        maxLongTasks:(NSUInteger)maxLongTasks
{
    @synchronized (self.thumbEntriesByToken) {
        self.maxConcurrentThumbsPerOrigin = MAX(1, maxConcurrent);
        self.maxConcurrentLongThumbsPerOrigin = MIN(self.maxConcurrentThumbsPerOrigin, MAX(1, maxLongTasks));
        self.usesOriginThumbnailScheduler = YES;
    }
    [self drainOriginThumbScheduler];
}

- (id _Nullable)subscribeThumbForFile:(SeafFile * _Nonnull)file
                            pixelSize:(int)pixelSize
                             priority:(NSInteger)priority
                           completion:(void (^ _Nullable)(BOOL success, UIImage * _Nullable image, int pixelSize, BOOL fallbackEligible))completion
{
    int normalizedSize = (pixelSize == 256 || pixelSize == 512 || pixelSize == 1024) ? pixelSize : SEAF_THUMB_PIXEL_SIZE;
    if (!file || !file.connection) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, nil, normalizedSize, NO);
            });
        }
        return nil;
    }
    if (!self.reachabilityManager.isReachable) {
        Debug(@"[SeafDataTaskManager] Network is not available. Failing thumb subscription for: %@", file.name);
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, nil, normalizedSize, NO);
            });
        }
        return nil;
    }

    SeafCacheManager *cache = [SeafCacheManager sharedManager];
    if ([cache isThumbAuthBackedOffForFile:file]) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, nil, normalizedSize, NO);
            });
        }
        return nil;
    }

    NSUInteger authGen = file.connection.authGeneration;
    NSUInteger clearGen = cache.thumbCacheClearGeneration;
    if (!self.usesOriginThumbnailScheduler) {
        SeafThumbSubscriptionToken *token = [SeafThumbSubscriptionToken new];
        token.tokenId = NSUUID.UUID.UUIDString;
        SeafThumbOperation *op = [[SeafThumbOperation alloc] initWithSeafFile:file];
        op.pixelSize = normalizedSize;
        op.authGeneration = authGen;
        op.cacheClearGeneration = clearGen;
        op.skipsLegacyFileCallback = YES;
        SeafThumbSubscriberBlock subscriberBlock = completion ? (SeafThumbSubscriberBlock)[completion copy] : nil;
        op.operationCompletionBlock = ^(BOOL success, UIImage * _Nullable image, int resolvedPixelSize, BOOL fallbackEligible) {
            if (subscriberBlock) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    subscriberBlock(success, image, resolvedPixelSize, fallbackEligible);
                });
            }
        };
        token.fallbackOp = op;
        SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:file.connection];
        [accountQueue.thumbQueue addOperation:op];
        return token;
    }

    NSString *key = SeafThumbCoalescingKey(file, normalizedSize, authGen, clearGen);
    SeafThumbSubscriptionToken *token = [SeafThumbSubscriptionToken new];
    token.tokenId = NSUUID.UUID.UUIDString;
    token.coalescingKey = key;
    SeafThumbSubscriberBlock subscriberBlock = completion ? (SeafThumbSubscriberBlock)[completion copy] : ^(BOOL s, UIImage *i, int p, BOOL f) {};

    @synchronized (self.thumbEntriesByToken) {
        SeafThumbSchedulerEntry *entry = self.activeThumbEntries[key] ?: self.waitingThumbEntries[key];
        if (!entry) {
            entry = [SeafThumbSchedulerEntry new];
            entry.coalescingKey = key;
            entry.originKey = SeafThumbOriginKey(file.connection);
            entry.accountIdentifier = file.connection.accountIdentifier ?: @"";
            entry.file = file;
            entry.pixelSize = normalizedSize;
            entry.authGeneration = authGen;
            entry.cacheClearGeneration = clearGen;
            entry.isLongTask = [Utils isServerThumbDocumentFile:file.name] || [Utils isServerThumbVideoFile:file.name];
            entry.priority = priority;
            entry.sequence = self.nextThumbSequence++;
            entry.subscribers = [NSMutableDictionary dictionary];
            self.waitingThumbEntries[key] = entry;
        } else if (self.waitingThumbEntries[key] == entry) {
            entry.priority = MAX(entry.priority, priority);
        }
        entry.subscribers[token.tokenId] = subscriberBlock;
        self.thumbEntriesByToken[token.tokenId] = entry;
    }

    [self drainOriginThumbScheduler];
    return token;
}

- (void)cancelThumbSubscription:(id _Nullable)tokenObj
{
    if (![tokenObj isKindOfClass:[SeafThumbSubscriptionToken class]]) {
        return;
    }
    SeafThumbSubscriptionToken *token = (SeafThumbSubscriptionToken *)tokenObj;
    if (token.fallbackOp) {
        [token.fallbackOp cancel];
        token.fallbackOp = nil;
        return;
    }
    @synchronized (self.thumbEntriesByToken) {
        SeafThumbSchedulerEntry *entry = self.thumbEntriesByToken[token.tokenId];
        if (!entry) return;
        [self.thumbEntriesByToken removeObjectForKey:token.tokenId];
        [entry.subscribers removeObjectForKey:token.tokenId];
        // Drop waiting entries immediately when no subscriber remains. In-flight
        // entries finish warming cache without invoking removed UI callbacks.
        if (entry.subscribers.count == 0 && self.waitingThumbEntries[entry.coalescingKey] == entry) {
            [self.waitingThumbEntries removeObjectForKey:entry.coalescingKey];
        }
    }
}

- (void)cancelOriginThumbTasksForAccount:(NSString *)accountIdentifier
{
    if (accountIdentifier.length == 0) return;
    NSMutableArray<SeafThumbOperation *> *opsToCancel = [NSMutableArray array];
    @synchronized (self.thumbEntriesByToken) {
        for (NSString *key in [self.waitingThumbEntries.allKeys copy]) {
            SeafThumbSchedulerEntry *entry = self.waitingThumbEntries[key];
            if ([entry.accountIdentifier isEqualToString:accountIdentifier]) {
                for (NSString *tid in entry.subscribers.allKeys) {
                    [self.thumbEntriesByToken removeObjectForKey:tid];
                }
                [entry.subscribers removeAllObjects];
                [self.waitingThumbEntries removeObjectForKey:key];
            }
        }
        for (NSString *key in [self.activeThumbEntries.allKeys copy]) {
            SeafThumbSchedulerEntry *entry = self.activeThumbEntries[key];
            if ([entry.accountIdentifier isEqualToString:accountIdentifier]) {
                for (NSString *tid in entry.subscribers.allKeys) {
                    [self.thumbEntriesByToken removeObjectForKey:tid];
                }
                [entry.subscribers removeAllObjects];
                if (entry.runningOp) {
                    [opsToCancel addObject:entry.runningOp];
                    entry.runningOp = nil;
                }
                [self.activeThumbEntries removeObjectForKey:key];
            }
        }
    }
    for (SeafThumbOperation *op in opsToCancel) {
        [op cancel];
    }
}

- (void)drainOriginThumbScheduler
{
    NSMutableArray<SeafThumbOperation *> *opsToStart = [NSMutableArray array];
    NSMutableArray<dispatch_block_t> *staleNotifications = [NSMutableArray array];

    @synchronized (self.thumbEntriesByToken) {
        if (!self.usesOriginThumbnailScheduler || self.waitingThumbEntries.count == 0) {
            return;
        }
        SeafCacheManager *cache = [SeafCacheManager sharedManager];
        NSUInteger currentClearGen = cache.thumbCacheClearGeneration;
        for (NSString *key in [self.waitingThumbEntries.allKeys copy]) {
            SeafThumbSchedulerEntry *entry = self.waitingThumbEntries[key];
            if (!entry.file.connection
                || entry.file.connection.authGeneration != entry.authGeneration
                || entry.cacheClearGeneration != currentClearGen
                || [cache isThumbAuthBackedOffForFile:entry.file]) {
                NSArray<SeafThumbSubscriberBlock> *callbacks = [entry.subscribers.allValues copy];
                int pixelSize = entry.pixelSize;
                for (NSString *tid in entry.subscribers.allKeys) {
                    [self.thumbEntriesByToken removeObjectForKey:tid];
                }
                [entry.subscribers removeAllObjects];
                [self.waitingThumbEntries removeObjectForKey:key];
                if (callbacks.count > 0) {
                    [staleNotifications addObject:^{
                        for (SeafThumbSubscriberBlock cb in callbacks) {
                            cb(NO, nil, pixelSize, NO);
                        }
                    }];
                }
            }
        }
        if (self.waitingThumbEntries.count > 0) {
        NSUInteger maxTotal = MAX(1, self.maxConcurrentThumbsPerOrigin);
        NSUInteger maxLong = MAX(1, self.maxConcurrentLongThumbsPerOrigin);

        while (YES) {
            NSMutableDictionary<NSString *, NSNumber *> *totalByOrigin = [NSMutableDictionary dictionary];
            NSMutableDictionary<NSString *, NSNumber *> *longByOrigin = [NSMutableDictionary dictionary];
            for (SeafThumbSchedulerEntry *active in self.activeThumbEntries.allValues) {
                totalByOrigin[active.originKey] = @(totalByOrigin[active.originKey].unsignedIntegerValue + 1);
                if (active.isLongTask) {
                    longByOrigin[active.originKey] = @(longByOrigin[active.originKey].unsignedIntegerValue + 1);
                }
            }

            SeafThumbSchedulerEntry *best = nil;
            for (SeafThumbSchedulerEntry *candidate in self.waitingThumbEntries.allValues) {
                NSUInteger originTotal = totalByOrigin[candidate.originKey].unsignedIntegerValue;
                NSUInteger originLong = longByOrigin[candidate.originKey].unsignedIntegerValue;
                if (originTotal >= maxTotal) continue;
                // Skip waiting long tasks when the long slot is full so photos never block behind PDFs/videos.
                if (candidate.isLongTask && originLong >= maxLong) continue;
                if (!best
                    || candidate.priority > best.priority
                    || (candidate.priority == best.priority && candidate.sequence < best.sequence)) {
                    best = candidate;
                }
            }
            if (!best) break;

            [self.waitingThumbEntries removeObjectForKey:best.coalescingKey];
            self.activeThumbEntries[best.coalescingKey] = best;

            SeafThumbOperation *op = [[SeafThumbOperation alloc] initWithSeafFile:best.file];
            op.pixelSize = best.pixelSize;
            op.authGeneration = best.authGeneration;
            op.cacheClearGeneration = best.cacheClearGeneration;
            op.skipsLegacyFileCallback = YES;
            best.runningOp = op;

            __weak typeof(self) weakSelf = self;
            NSString *entryKey = best.coalescingKey;
            op.operationCompletionBlock = ^(BOOL success, UIImage * _Nullable image, int resolvedPixelSize, BOOL fallbackEligible) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                NSArray<SeafThumbSubscriberBlock> *callbacks = nil;
                @synchronized (strongSelf.thumbEntriesByToken) {
                    SeafThumbSchedulerEntry *finished = strongSelf.activeThumbEntries[entryKey];
                    if (finished) {
                        callbacks = [finished.subscribers.allValues copy];
                        for (NSString *tid in finished.subscribers.allKeys) {
                            [strongSelf.thumbEntriesByToken removeObjectForKey:tid];
                        }
                        [finished.subscribers removeAllObjects];
                        finished.runningOp = nil;
                        [strongSelf.activeThumbEntries removeObjectForKey:entryKey];
                    }
                }
                [strongSelf drainOriginThumbScheduler];
                if (callbacks.count > 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        for (SeafThumbSubscriberBlock cb in callbacks) {
                            cb(success, image, resolvedPixelSize, fallbackEligible);
                        }
                    });
                }
            };
            [opsToStart addObject:op];
        }
        }
    }

    if (staleNotifications.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            for (dispatch_block_t notify in staleNotifications) {
                notify();
            }
        });
    }
    for (SeafThumbOperation *op in opsToStart) {
        [self.originThumbQueue addOperation:op];
    }
}

- (void)addThumbTask:(SeafThumb * _Nonnull)thumb {
    // Check network availability before adding the task
    if (!self.reachabilityManager.isReachable) {
        Debug(@"[SeafDataTaskManager] Network is not available. Failing thumb task for: %@", thumb.file.name);
        if (thumb.file) {
            [thumb.file finishDownloadThumb:NO forTask:thumb];
        } else {
            Debug(@"[SeafDataTaskManager] Thumb task has no associated file. Cannot mark as failed.");
        }
        return;
    }

    if (self.usesOriginThumbnailScheduler) {
        int pixelSize = thumb.pixelSize > 0 ? thumb.pixelSize : SEAF_THUMB_PIXEL_SIZE;
        id token = [self subscribeThumbForFile:thumb.file pixelSize:pixelSize priority:50 completion:^(BOOL success, UIImage * _Nullable image, int resolvedPixelSize, BOOL fallbackEligible) {
            [thumb.file finishDownloadThumb:success forTask:thumb];
        }];
        if (token) {
            @synchronized (self.legacyThumbTokenMap) {
                [self.legacyThumbTokenMap setObject:token forKey:thumb];
            }
        }
        return;
    }

    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:thumb.file.connection];
    [accountQueue addThumbTask:thumb];
}

#pragma mark - Comment Image Tasks

- (NSOperation *)addCommentImageDownload:(NSString *)url
                               connection:(SeafConnection *)conn
                               completion:(void(^)(UIImage * _Nullable image, NSString * _Nonnull url))completion
{
    if (url.length == 0 || !conn) return nil;
    if (!self.reachabilityManager.isReachable) {
        Debug(@"[SeafDataTaskManager] Network unavailable for comment image %@", url);
        if (completion) completion(nil, url);
        return nil;
    }
    NSURL *u = [NSURL URLWithString:url];
    if (!u) { if (completion) completion(nil, url); return nil; }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15.0];
    if (conn.authorized && conn.token.length > 0) {
        [req setValue:[NSString stringWithFormat:@"Token %@", conn.token] forHTTPHeaderField:@"Authorization"];
        [req setValue:SEAFILE_VERSION forHTTPHeaderField:@"X-Seafile-Client-Version"];
    }

    NSBlockOperation *op = [NSBlockOperation new];
    __weak NSBlockOperation *wop = op;
    [op addExecutionBlock:^{
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
        cfg.timeoutIntervalForRequest = 15.0;
        cfg.timeoutIntervalForResource = 30.0;
        // Inject a Seafile-specific User-Agent so comment image requests are identifiable on the server side.
        NSString *_commentAppVer = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"] ?: @"unknown";
        cfg.HTTPAdditionalHeaders = @{ @"User-Agent": [NSString stringWithFormat:@"Seafile iOS/%@", _commentAppVer] };
        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
        dispatch_semaphore_t sema = dispatch_semaphore_create(0);
        __block UIImage *img = nil;
        NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
            if (!error && data.length > 0) {
                img = [UIImage imageWithData:data];
            }
            dispatch_semaphore_signal(sema);
            [session finishTasksAndInvalidate];
        }];
        [task resume];
        // Wait until finished or cancelled
        while (dispatch_semaphore_wait(sema, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC))) != 0) {
            NSBlockOperation *sop = wop;
            if (!sop || sop.isCancelled) { [task cancel]; break; }
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(img, url); });
        }
    }];

    // Enqueue into dedicated comment image queue
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:conn];
    [accountQueue.commentImageQueue addOperation:op];
    return op;
}

- (void)cancelAllCommentImageDownloads:(SeafConnection *)conn
{
    SeafAccountTaskQueue *q = [self accountQueueForConnection:conn];
    [q cancelAllCommentImageTasks];
    Debug(@"[SeafDataTaskManager] cancelAllCommentImageDownloads for %@, remaining ops=%lu", conn.accountIdentifier, (unsigned long)q.commentImageQueue.operationCount);
}

- (void)removeThumbTaskFromAccountQueue:(SeafThumb * _Nonnull)thumb {
    id token = nil;
    @synchronized (self.legacyThumbTokenMap) {
        token = [self.legacyThumbTokenMap objectForKey:thumb];
        if (token) {
            [self.legacyThumbTokenMap removeObjectForKey:thumb];
        }
    }
    if (token) {
        [self cancelThumbSubscription:token];
        return;
    }
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:thumb.file.connection];
    [accountQueue removeThumbTask:thumb];
}

#pragma mark - Account Queue Management

- (SeafAccountTaskQueue *)accountQueueForConnection:(SeafConnection *)connection
{
    if (!connection || connection.accountIdentifier.length == 0) {
        return nil;
    }
    @synchronized(self.accountQueueDict) {
        SeafAccountTaskQueue *accountQueue = [self.accountQueueDict objectForKey:connection.accountIdentifier];
        if (!accountQueue) {
            accountQueue = [[SeafAccountTaskQueue alloc] init];
            [self.accountQueueDict setObject:accountQueue forKey:connection.accountIdentifier];
        }
        accountQueue.conn = connection;
        return accountQueue;
    }
}

- (void)removeAccountQueue:(SeafConnection *_Nullable)conn {
    [self cancelOriginThumbTasksForAccount:conn.accountIdentifier];
    @synchronized(self.accountQueueDict) {
        SeafAccountTaskQueue *accountQueue = [self.accountQueueDict objectForKey:conn.accountIdentifier];
        if (accountQueue) {
            [accountQueue cancelAllTasks];
            [self.accountQueueDict removeObjectForKey:conn.accountIdentifier];
        }
        [self removeAccountDownloadTaskFromStorage:conn.accountIdentifier];
        [self removeAccountUploadTaskFromStorage:conn.accountIdentifier];
        // Account removed: its resumable upload records go too (plan §4.3).
        if (conn.accountIdentifier.length > 0) {
            [[SeafResumableUploadStore sharedStore] deleteAllForAccount:conn.accountIdentifier];
        }
    }
}

#pragma mark - Task Persistence

- (void)saveUploadFileToTaskStorage:(SeafUploadFile *)ufile {
    NSString *key = [self uploadStorageKey:ufile.accountIdentifier];
    NSDictionary *dict = [self convertTaskToDict:ufile];
    @synchronized(self) {
        NSMutableDictionary *taskStorage = [NSMutableDictionary dictionaryWithDictionary:[SeafStorage.sharedObject objectForKey:key]];
        [taskStorage setObject:dict forKey:ufile.lpath];
        [SeafStorage.sharedObject setObject:taskStorage forKey:key];
    }
}

- (void)saveFileToTaskStorage:(SeafFile *)file {
    NSString *key = [self downloadStorageKey:file.accountIdentifier];
    NSDictionary *dict = [self convertTaskToDict:file];
    @synchronized(self) {
        NSMutableDictionary *taskStorage = [NSMutableDictionary dictionaryWithDictionary:[SeafStorage.sharedObject objectForKey:key]];
        [taskStorage setObject:dict forKey:file.uniqueKey];
        [SeafStorage.sharedObject setObject:taskStorage forKey:key];
    }
}

- (void)removeUploadFileTaskInStorage:(SeafUploadFile *)ufile {
    if (!ufile || ufile.accountIdentifier.length == 0 || ufile.lpath.length == 0) return;
    NSString *key = [self uploadStorageKey:ufile.accountIdentifier];
    @synchronized(self) {
        NSMutableDictionary *taskStorage = [NSMutableDictionary dictionaryWithDictionary:[SeafStorage.sharedObject objectForKey:key]];
        [taskStorage removeObjectForKey:ufile.lpath];
        [SeafStorage.sharedObject setObject:taskStorage forKey:key];
    }
}


- (NSString *)downloadStorageKey:(NSString *)accountIdentifier {
    return [NSString stringWithFormat:@"%@/%@", KEY_DOWNLOAD, accountIdentifier];
}

- (NSString *)uploadStorageKey:(NSString *)accountIdentifier {
    return [NSString stringWithFormat:@"%@/%@", KEY_UPLOAD, accountIdentifier];
}

- (NSMutableDictionary *)convertTaskToDict:(id)task {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    if ([task isKindOfClass:[SeafFile class]]) {
        SeafFile *file = (SeafFile *)task;
        [Utils dict:dict setObject:file.oid forKey:@"oid"];
        [Utils dict:dict setObject:file.repoId forKey:@"repoId"];
        [Utils dict:dict setObject:file.name forKey:@"name"];
        [Utils dict:dict setObject:file.path forKey:@"path"];
        [Utils dict:dict setObject:[NSNumber numberWithLongLong:file.mtime] forKey:@"mtime"];
        [Utils dict:dict setObject:[NSNumber numberWithLongLong:file.filesize] forKey:@"size"];
    } else if ([task isKindOfClass:[SeafUploadFile class]]) {
        SeafUploadFile *ufile = (SeafUploadFile *)task;
        [Utils dict:dict setObject:ufile.lpath forKey:@"lpath"];
        [Utils dict:dict setObject:ufile.model.taskId forKey:@"taskId"];
        if (ufile.model.creatorAcknowledgesReceipt) {
            [Utils dict:dict setObject:@YES forKey:@"creatorAcknowledgesReceipt"];
        }
        [Utils dict:dict setObject:[NSNumber numberWithBool:ufile.overwrite] forKey:@"overwrite"];
        [Utils dict:dict setObject:ufile.udir.oid forKey:@"oid"];
        [Utils dict:dict setObject:ufile.udir.repoId forKey:@"repoId"];
        [Utils dict:dict setObject:ufile.udir.name forKey:@"name"];
        [Utils dict:dict setObject:ufile.udir.path forKey:@"path"];
        [Utils dict:dict setObject:ufile.udir.perm forKey:@"perm"];
        [Utils dict:dict setObject:ufile.udir.mime forKey:@"mime"];
        if (ufile.lastModified) {
            [Utils dict:dict setObject:ufile.lastModified forKey:@"lastModified"];
        }
        if (ufile.isEditedFile) {
            [Utils dict:dict setObject:[NSNumber numberWithBool:ufile.isEditedFile] forKey:@"isEditedFile"];
            [Utils dict:dict setObject:ufile.editedFilePath forKey:@"editedFilePath"];
            [Utils dict:dict setObject:ufile.editedFileRepoId forKey:@"editedFileRepoId"];
            [Utils dict:dict setObject:ufile.editedFileOid forKey:@"editedFileOid"];
        }
        [Utils dict:dict setObject:[NSNumber numberWithBool:ufile.model.uploaded] forKey:@"uploaded"];
    }
    return dict;
}

#pragma mark - Starting Unfinished Tasks

- (void)startLastTimeUnfinshTaskWithConnection:(SeafConnection *)conn {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0),^{
        [self p_startLastTimeUnfinshTaskWithConnection:conn];
    });
}

- (void)p_startLastTimeUnfinshTaskWithConnection:(SeafConnection *)conn {
    NSString *downloadKey = [self downloadStorageKey:conn.accountIdentifier];
    NSDictionary *downloadTasks = [SeafStorage.sharedObject objectForKey:downloadKey];
    if (downloadTasks.allValues.count > 0) {
        for (NSDictionary *dict in downloadTasks.allValues) {
            SeafFile *file = [[SeafFile alloc] initWithConnection:conn oid:[dict objectForKey:@"oid"] repoId:[dict objectForKey:@"repoId"] name:[dict objectForKey:@"name"] path:[dict objectForKey:@"path"] mtime:[[dict objectForKey:@"mtime"] longLongValue] size:[[dict objectForKey:@"size"] longLongValue]];
            [self addFileDownloadTask:file];
        }
    }
    
    NSString *uploadKey = [self uploadStorageKey:conn.accountIdentifier];
    NSMutableDictionary *uploadTasks = [NSMutableDictionary dictionaryWithDictionary:[SeafStorage.sharedObject objectForKey:uploadKey]];
    NSMutableArray *toDelete = [NSMutableArray new];
    NSTimeInterval t1 = [NSDate date].timeIntervalSince1970;
    for (NSString *key in uploadTasks) {
        NSDictionary *dict = [uploadTasks objectForKey:key];
        NSString *lpath = [dict objectForKey:@"lpath"];
        if (![Utils fileExistsAtPath:lpath]) {
            [toDelete addObject:key];
            continue;
        }
        SeafUploadFile *ufile = [[SeafUploadFile alloc] initWithPath:lpath];
        id modDate = [dict objectForKey:@"lastModified"];
        if (modDate && [modDate isKindOfClass:[NSDate class]]) {
            ufile.lastModified = (NSDate *)modDate;
        }
        if ([[dict objectForKey:@"uploaded"] boolValue]) {
            [ufile cleanup];
            [toDelete addObject:key];
            continue;
        }
        ufile.model.overwrite = [[dict objectForKey:@"overwrite"] boolValue];
        // Keep the task id across launches so a resumable upload continues (plan §4.2).
        NSString *taskId = [dict objectForKey:@"taskId"];
        if ([taskId isKindOfClass:[NSString class]] && taskId.length > 0) {
            ufile.model.taskId = taskId;
        }
        // A Files app task finished here must leave its receipt to the extension's next delivery.
        id creatorAcks = [dict objectForKey:@"creatorAcknowledgesReceipt"];
        ufile.model.creatorAcknowledgesReceipt = [creatorAcks isKindOfClass:[NSNumber class]] && [creatorAcks boolValue];
        SeafDir *udir = [[SeafDir alloc] initWithConnection:conn oid:[dict objectForKey:@"oid"] repoId:[dict objectForKey:@"repoId"] perm:[dict objectForKey:@"perm"] name:[dict objectForKey:@"name"] path:[dict objectForKey:@"path"] mime:[dict objectForKey:@"mime"] mtime:[[dict objectForKey:@"mtime"] integerValue:0]];
        ufile.udir = udir;
        
        NSNumber *isEditedFileNumber = [dict objectForKey:@"isEditedFile"];
        BOOL isEditedUploadFile = NO;
        if (isEditedFileNumber != nil && [isEditedFileNumber isKindOfClass:[NSNumber class]]) {
            isEditedUploadFile = [isEditedFileNumber boolValue];
        }
        
        if (isEditedUploadFile) {
            ufile.model.isEditedFile = YES;
            ufile.model.editedFilePath = [dict objectForKey:@"editedFilePath"];
            ufile.model.editedFileRepoId = [dict objectForKey:@"editedFileRepoId"];
            ufile.model.editedFileOid = [dict objectForKey:@"editedFileOid"];
        }
        [self addUploadTask:ufile];
    }
    NSTimeInterval t2 = [NSDate date].timeIntervalSince1970;
    Debug("restart uplaod task time cost: %f", (t2 - t1));
    if ([Utils isMainApp]) {
        // Resumable upload housekeeping (plan §9), after the restored tasks were queued.
        [SeafResumableUploadSweeper sweepForConnection:conn];
#if DEBUG
        [self debugQueueUploadForConnection:conn];
#endif
    }
    if (toDelete.count > 0) {
        for (NSString *key in toDelete) {
            [uploadTasks removeObjectForKey:key];
        }
        [SeafStorage.sharedObject setObject:uploadTasks forKey:uploadKey];
    }
}

#pragma mark - Canceling Tasks
- (void)cancelAllDownloadTasks:(SeafConnection * _Nonnull)conn {
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:conn];
    [accountQueue cancelAllDownloadTasks];
    [self removeAccountDownloadTaskFromStorage:conn.accountIdentifier];
}

// Cancel the task and clear the cache
- (void)cancelAllUploadTasks:(SeafConnection * _Nonnull)conn {
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:conn];
    [accountQueue cancelAllUploadTasks];
    if ([Utils isMainApp]) {
        [self removeAccountUploadTaskFromStorage:conn.accountIdentifier];
    }
}

#pragma mark - Helper Methods

- (void)removeAccountDownloadTaskFromStorage:(NSString *)accountIdentifier {
    NSString *key = [self downloadStorageKey:accountIdentifier];
    [SeafStorage.sharedObject removeObjectForKey:key];
}

- (void)removeAccountUploadTaskFromStorage:(NSString *)accountIdentifier {
    NSString *key = [self uploadStorageKey:accountIdentifier];
    [SeafStorage.sharedObject removeObjectForKey:key];
}

- (NSArray * _Nullable)getUploadTasksInDir:(SeafDir *)dir connection:(SeafConnection * _Nonnull)connection {
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:connection];
    return [accountQueue getUploadTasksInDir:dir];
}

// Get the queue status from the connection
- (NSArray *)getOngoingUploadTasksFromConnection: (SeafConnection *)connection {
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:connection];
    NSMutableArray *ongoingTasks = [NSMutableArray array];
    for (SeafUploadOperation *operation in accountQueue.uploadQueue.operations) {
        if (operation.isExecuting && !operation.isFinished) {
            [ongoingTasks addObject:operation.uploadFile];
        }
    }
    return ongoingTasks;
}

// get the on going download tasks
- (NSArray *)getOngoingDownloadTasks: (SeafConnection *)connection {
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:connection];
    NSMutableArray *ongoingTasks = [NSMutableArray array];
    for (SeafDownloadOperation *operation in accountQueue.downloadQueue.operations) {
        if (operation.isExecuting && !operation.isFinished) {
            [ongoingTasks addObject:operation.file];
        }
    }
    return ongoingTasks;
}

// Get completed upload tasks
- (NSArray *)getCompletedUploadTasks: (SeafConnection *)connection {
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:connection];
    NSMutableArray *completedTasks = [NSMutableArray array];
    for (SeafUploadOperation *operation in accountQueue.uploadQueue.operations) {
        if (operation.isFinished && !operation.isCancelled) {
            [completedTasks addObject:operation.uploadFile];
        }
    }
    return completedTasks;
}

// Get completed download tasks
- (NSArray *)getCompletedDownloadTasks: (SeafConnection *)connection {
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:connection];
    NSMutableArray *completedTasks = [NSMutableArray array];
    for (SeafDownloadOperation *operation in accountQueue.downloadQueue.operations) {
        if (operation.isFinished && !operation.isCancelled) {
            [completedTasks addObject:operation.file];
        }
    }
    return completedTasks;
}

#pragma mark - Network status monitoring

- (void)setupNetworkMonitoring {
    self.reachabilityManager = [AFNetworkReachabilityManager sharedManager];
    
    __weak typeof(self) weakSelf = self;
    [self.reachabilityManager setReachabilityStatusChangeBlock:^(AFNetworkReachabilityStatus status) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        switch (status) {
            case AFNetworkReachabilityStatusNotReachable:
                Debug(@"Network is unavailable.");
                [strongSelf handleNetworkUnavailable];
                break;
            case AFNetworkReachabilityStatusReachableViaWiFi:
            case AFNetworkReachabilityStatusReachableViaWWAN:
                Debug(@"Network is available.");
                [strongSelf handleNetworkAvailable];
                break;
            case AFNetworkReachabilityStatusUnknown:
            default:
                Debug(@"Unknown network status.");
                break;
        }
    }];

    // start network monitor
    [self.reachabilityManager startMonitoring];
}

#pragma mark - Network status handling

- (void)handleNetworkUnavailable {
    [self.originThumbQueue setSuspended:YES];
    @synchronized (self.accountQueueDict) {
        for (SeafAccountTaskQueue *queue in self.accountQueueDict.allValues) {
            [queue pauseAllTasks];
        }
    }
}

- (void)handleNetworkAvailable {
    [self.originThumbQueue setSuspended:NO];
    @synchronized (self.accountQueueDict) {
        for (SeafAccountTaskQueue *queue in self.accountQueueDict.allValues) {
            [queue resumeAllTasks];
        }
    }
    [self drainOriginThumbScheduler];
}

- (void)addUploadTasksInBatch:(NSArray<SeafUploadFile *> *)tasks forConnection:(SeafConnection *)conn {
    if (tasks.count == 0) {
        return;
    }
    
    SeafAccountTaskQueue *accountQueue = [self accountQueueForConnection:conn];
    [accountQueue addUploadTasksInBatch:tasks];

    // Store tasks that can be retried
    for (SeafUploadFile *file in tasks) {
        if (file.retryable) {
            [self saveUploadFileToTaskStorage:file];
        }
    }
}

@end
