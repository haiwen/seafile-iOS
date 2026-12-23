//
//  SeafAccountTaskQueue.m
//  Seafile
//
//  Created by henry on 2024/11/11.
//

#import "SeafDataTaskManager.h"
#import "SeafUploadOperation.h"
#import "SeafDownloadOperation.h"
#import "SeafThumbOperation.h"
#import "SeafAccountTaskQueue.h"
#import "SeafBase.h"
#import "SeafDir.h"
#import "Debug.h"
#import "AFNetworkReachabilityManager.h"
#import "SeafRetryBackoff.h"
#import "SeafPhotoBackupTool.h"
#import "SeafUploadFile.h"
#import "SeafUploadFileModel.h"
#import "SeafResumableUploadDefines.h"
#import "SeafResumableUploadStore.h"

#define THUMB_MAX_COUNT 20
#define UPLOAD_MAX_COUNT 5
#define DOWNLOAD_MAX_COUNT 5
#define QUEUE_MAX_COUNT 50


@interface SeafAccountTaskQueue ()

@property (nonatomic, strong) dispatch_source_t cleanupTimerSource;  // GCD timer object
@property (nonatomic, assign) BOOL isCleanupTimerRunning;           // Timer status flag

// Failure counts by HTTP status for each kind of upload.
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *manualUploadErrorCounts;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSNumber *> *backupUploadErrorCounts;

// Used to record the last error code that caused the queue to pause (e.g., 443, 401, etc.)
@property (nonatomic, strong, nullable) NSNumber *lastPausedErrorCode;

// The upload queue is suspended because uploads kept failing (quota, the same
// status five times). The periodic check resumes it, but not before
// errorPauseUntil; every pause in a row doubles the wait (SeafRetryBackoff),
// an upload that succeeds starts over. Guarded by @synchronized(self).
@property (nonatomic, assign) BOOL suspendedForErrors;
@property (nonatomic, assign) BOOL errorPauseForPhotoBackup;
// The current pause is for a full quota: nothing new can be stored either.
@property (nonatomic, assign) BOOL errorPauseForQuota;
@property (nonatomic, assign) NSUInteger errorPauseCount;
@property (nonatomic, strong, nullable) NSDate *errorPauseUntil;

@end

@implementation SeafAccountTaskQueue

- (instancetype)init {
    self = [super init];
    if (self) {
        self.downloadQueue = [[NSOperationQueue alloc] init];
        self.downloadQueue.name = @"com.seafile.fileDownloadQueue";
        self.downloadQueue.maxConcurrentOperationCount = DOWNLOAD_MAX_COUNT;
        
        self.thumbQueue = [[NSOperationQueue alloc] init];
        self.thumbQueue.name = @"com.seafile.thumbDownloadQueue";
        self.thumbQueue.maxConcurrentOperationCount = THUMB_MAX_COUNT;
        self.thumbQueue.qualityOfService = NSQualityOfServiceUserInteractive;

        self.commentImageQueue = [[NSOperationQueue alloc] init];
        self.commentImageQueue.name = @"com.seafile.commentImageQueue";
        self.commentImageQueue.maxConcurrentOperationCount = 8; // 专用评论图并发数
        self.commentImageQueue.qualityOfService = NSQualityOfServiceUserInitiated;
        
        self.uploadQueue = [[NSOperationQueue alloc] init];
        self.uploadQueue.name = @"com.seafile.fileUploadQueue";
        self.uploadQueue.maxConcurrentOperationCount = UPLOAD_MAX_COUNT;
        
        self.ongoingTasks = [NSMutableArray array];
        self.waitingTasks = [NSMutableArray array];
        self.cancelledTasks = [NSMutableArray array];
        self.completedSuccessfulTasks = [NSMutableArray array];
        self.completedFailedTasks = [NSMutableArray array];
        
        // Initialize arrays for download task statuses
        self.ongoingDownloadTasks = [NSMutableArray array];
        self.waitingDownloadTasks = [NSMutableArray array];
        self.cancelledDownloadTasks = [NSMutableArray array];
        self.completedSuccessfulDownloadTasks = [NSMutableArray array];
        self.completedFailedDownloadTasks = [NSMutableArray array];
        
        // Initialize arrays for paused task states
        self.pausedUploadTasks = [NSMutableArray array];
        self.pausedDownloadTasks = [NSMutableArray array];
        self.pausedThumbTasks = [NSMutableArray array];
        
        self.pendingUploadTasks = [NSMutableArray array];
        self.maxBatchSize = QUEUE_MAX_COUNT; // Maximum of 50 tasks per batch
        
        self.isPaused = NO;
        self.manualUploadErrorCounts = [NSMutableDictionary dictionary];
        self.backupUploadErrorCounts = [NSMutableDictionary dictionary];
        
        [self startCleanupTimer];
    }
    return self;
}


#pragma mark - Add Download Task
- (void)addFileDownloadTask:(SeafFile * _Nonnull)dfile {
    [self addFileDownloadTask:dfile priority:NSOperationQueuePriorityNormal];
}

- (void)addFileDownloadTask:(SeafFile * _Nonnull)dfile priority:(NSOperationQueuePriority)priority {
    dfile.state = SEAF_DENTRY_INIT;
    // Check if the task already exists
    for (SeafDownloadOperation *op in self.downloadQueue.operations) {
        if ([op.file isEqual:dfile]) {
            return;
        }
    }
    SeafDownloadOperation *operation = [[SeafDownloadOperation alloc] initWithFile:dfile];
    [operation addObserver:self forKeyPath:@"isExecuting" options:NSKeyValueObservingOptionNew context:NULL];
    [operation addObserver:self forKeyPath:@"isFinished" options:NSKeyValueObservingOptionNew context:NULL];
    [operation addObserver:self forKeyPath:@"isCancelled" options:NSKeyValueObservingOptionNew context:NULL];
    operation.observersAdded = YES; // Set to YES after adding observers
    operation.queuePriority = priority;

    // Initial state is waiting to execute, add to waitingDownloadTasks
    @synchronized (self.waitingDownloadTasks) {
        [self.waitingDownloadTasks addObject:dfile];
    }
    
    [self.downloadQueue addOperation:operation];
}

- (BOOL)addUploadTask:(SeafUploadFile * _Nonnull)ufile {
    return [self addUploadTask:ufile priority:NSOperationQueuePriorityNormal];
}

- (BOOL)addUploadTask:(SeafUploadFile * _Nonnull)ufile priority:(NSOperationQueuePriority)priority {
    BOOL added = [self enqueueUploadTask:ufile priority:priority];
    // A new manual upload gets an attempt even when previous uploads failed.
    if (added && !ufile.uploadFileAutoSync) {
        [self endErrorPauseIfDue:NO forFreshBackupUploads:NO];
    }
    return added;
}

- (BOOL)enqueueUploadTask:(SeafUploadFile *)ufile priority:(NSOperationQueuePriority)priority {
    // Check if the task already exists
    for (SeafUploadOperation *op in self.uploadQueue.operations) {
        if (!op.isCancelled && !op.isFinished && [op.uploadFile.lpath isEqual:ufile.lpath]) {
            return NO;
        }
    }
    SeafUploadOperation *operation = [[SeafUploadOperation alloc] initWithUploadFile:ufile];
    [operation addObserver:self forKeyPath:@"isExecuting" options:NSKeyValueObservingOptionNew context:NULL];
    [operation addObserver:self forKeyPath:@"isFinished" options:NSKeyValueObservingOptionNew context:NULL];
    [operation addObserver:self forKeyPath:@"isCancelled" options:NSKeyValueObservingOptionNew context:NULL];
    operation.observersAdded = YES; // Set to YES after adding observers
    operation.queuePriority = priority;
    // Initial state is waiting to execute, add to waitingTasks
    @synchronized (self.waitingTasks) {
        [self.waitingTasks addObject:ufile];
    }
    
    [self.uploadQueue addOperation:operation];
    return YES;
}

- (void)addUploadTasksInBatch:(NSArray<SeafUploadFile *> *)tasks {
    BOOL startedByUser = NO;
    for (SeafUploadFile *ufile in tasks) {
        if (!ufile.uploadFileAutoSync) {
            startedByUser = YES;
            break;
        }
    }
    @synchronized (self.pendingUploadTasks) {
        [self.pendingUploadTasks addObjectsFromArray:tasks];
    }
    // The photo picker queues its files here, not through -addUploadTask:.
    // While the queue is suspended for errors and still holds tasks, nothing
    // loads the next batch, so the pause is ended here as well.
    if (startedByUser) {
        [self endErrorPauseIfDue:NO forFreshBackupUploads:NO];
    }
    // If there are no ongoing or waiting tasks in uploadQueue, start the next batch
    if ([self getOngoingTasks].count == 0 && [self getWaitingTasks].count == 0) {
        [self startNextBatchOfUploadTasks];
    }
}

- (void)startNextBatchOfUploadTasks {
    @synchronized (self.pendingUploadTasks) {
        if (self.pendingUploadTasks.count == 0) {
            Debug(@"No more pending upload tasks.");
            return;
        }

        NSRange range = NSMakeRange(0, MIN(self.maxBatchSize, self.pendingUploadTasks.count));
        NSArray<SeafUploadFile *> *batch = [self.pendingUploadTasks subarrayWithRange:range];

        // Add this batch of tasks to the uploadQueue
        for (SeafUploadFile *ufile in batch) {
            [self enqueueUploadTask:ufile priority:NSOperationQueuePriorityNormal];
        }

        // Remove the batch of tasks that have been added to the queue from pendingUploadTasks
        [self.pendingUploadTasks removeObjectsInRange:range];
    }
}

- (void)tryLoadNextBatchIfNeeded {
    NSInteger ongoingCount = [self getOngoingTasks].count;
    NSInteger waitingCount = [self getWaitingTasks].count;
    
    // If the number of ongoing + waiting tasks is less than 5, load the next batch
    if ((ongoingCount + waitingCount) < 5) {
        if (!self.uploadQueue.isSuspended) {
            [self startNextBatchOfUploadTasks];
        }
    }
}

- (void)addThumbTask:(SeafThumb * _Nonnull)thumb {
    SeafThumbOperation *operation = [[SeafThumbOperation alloc] initWithSeafFile:thumb.file];
    operation.thumb = thumb;
    operation.pixelSize = thumb.pixelSize > 0 ? thumb.pixelSize : SEAF_THUMB_PIXEL_SIZE;
    operation.authGeneration = thumb.file.connection.authGeneration;
    operation.cacheClearGeneration = [SeafCacheManager sharedManager].thumbCacheClearGeneration;
    [self.thumbQueue addOperation:operation];
}
- (void)cancelAllCommentImageTasks
{
    [self.commentImageQueue cancelAllOperations];
    Debug(@"[AccountQueue] cancelAllCommentImageTasks account=%@ ops=%lu", self.conn.accountIdentifier, (unsigned long)self.commentImageQueue.operationCount);
}

- (void)addCommentImageUploadOperation:(NSOperation * _Nonnull)op
{
    if (!op) return;
    [self.commentImageQueue addOperation:op];
}

- (NSArray *)getUploadTasksInDir:(SeafDir *)dir {
    NSMutableArray *filesInDir = [NSMutableArray array];
    for (SeafUploadOperation *op in self.uploadQueue.operations) {
        SeafUploadFile *ufile = op.uploadFile;
        if (!ufile.isEditedFile && [ufile.udir.repoId isEqualToString:dir.repoId] && [ufile.udir.path isEqualToString:dir.path]) {
            [filesInDir addObject:ufile];
        }
    }
    return filesInDir;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if ([object isKindOfClass:[SeafUploadOperation class]]) {
        SeafUploadOperation *operation = (SeafUploadOperation *)object;
        SeafUploadFile *ufile = operation.uploadFile;
        
        if ([keyPath isEqualToString:@"isExecuting"]) {
            BOOL isExecuting = [[change objectForKey:NSKeyValueChangeNewKey] boolValue];
            if (isExecuting) {
                @synchronized (operation) {
                    if (!operation.isCancelled) {
                        [self moveTask:ufile fromArray:self.waitingTasks toArray:self.ongoingTasks];
                    }
                }
            }
        } else if ([keyPath isEqualToString:@"isFinished"]) {
            BOOL isFinished = [[change objectForKey:NSKeyValueChangeNewKey] boolValue];
            if (isFinished) {
                // Task finished, remove it from ongoingTasks
                [self removeTask:ufile fromArray:self.ongoingTasks];
                
                // Add to success or failure array based on the upload result
                if (ufile.uploaded) {
                    [self addTask:ufile toArray:self.completedSuccessfulTasks];
                    
                    @synchronized (self) {
                        NSMutableDictionary<NSNumber *, NSNumber *> *counts = ufile.uploadFileAutoSync
                            ? self.backupUploadErrorCounts : self.manualUploadErrorCounts;
                        [counts removeAllObjects];
                        if (!self.suspendedForErrors) {
                            self.errorPauseCount = 0;
                            self.errorPauseUntil = nil;
                        }
                    }
                    [[SeafDataTaskManager sharedObject] removeUploadFileTaskInStorage:ufile];

                } else {
                    [self addTask:ufile toArray:self.completedFailedTasks];
                    
                    [self handleUploadErrorIfNeededForFile:ufile];
                }

                // Remove observers
                [self safelyRemoveObserversFromOperation:operation];
                
            }
        } else if ([keyPath isEqualToString:@"isCancelled"]) {
            BOOL isCancelled = [[change objectForKey:NSKeyValueChangeNewKey] boolValue];
            if (isCancelled) {
                // Task was canceled, remove it from waitingTasks or ongoingTasks and add to cancelledTasks
                [self removeTask:ufile fromArray:self.waitingTasks];
                [self removeTask:ufile fromArray:self.ongoingTasks];
                [self addTask:ufile toArray:self.cancelledTasks];

                // Remove observers
                [self safelyRemoveObserversFromOperation:operation];
            }
        }
        [self postUploadTaskStatusChangedNotification];
    }
    else if ([object isKindOfClass:[SeafDownloadOperation class]]) {
            SeafDownloadOperation *operation = (SeafDownloadOperation *)object;
            SeafFile *dfile = operation.file;
            
            if ([keyPath isEqualToString:@"isExecuting"]) {
                BOOL isExecuting = [[change objectForKey:NSKeyValueChangeNewKey] boolValue];
                if (isExecuting) {
                    // Task started executing, move it from waitingDownloadTasks to ongoingDownloadTasks
                    [self moveDownloadTask:dfile fromArray:self.waitingDownloadTasks toArray:self.ongoingDownloadTasks];
                }
            } else if ([keyPath isEqualToString:@"isFinished"]) {
                BOOL isFinished = [[change objectForKey:NSKeyValueChangeNewKey] boolValue];
                if (isFinished) {
                    // Task finished, remove it from ongoingDownloadTasks
                    [self removeDownloadTask:dfile fromArray:self.ongoingDownloadTasks];
                    
                    // Add to success or failure array based on the download result
                    if (dfile.downloaded) {
                        dfile.retryCount = 0; // Reset retry count on success
                        [self addDownloadTask:dfile toArray:self.completedSuccessfulDownloadTasks];
                    } else {
                        [self handleDownloadErrorIfNeeded:operation.error];
                        NSInteger fileMaxRetryCount = dfile.retryable ? DEFAULT_RETRYCOUNT : 0;
                        if (self.isPaused) { // If paused due to auth error, add to failed list directly
                            [self addDownloadTask:dfile toArray:self.completedFailedDownloadTasks];
                        } else if (dfile.retryCount < fileMaxRetryCount) {
                            dfile.retryCount++;
                            Debug(@"Download for %@ failed, will retry %ld/%ld", dfile.name, (long)dfile.retryCount, (long)fileMaxRetryCount);
                            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(DEFAULT_RETRY_INTERVAL * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                                [self addFileDownloadTask:dfile];
                            });
                        } else {
                            Debug(@"Download for %@ failed after all retries.", dfile.name);
                            [self addDownloadTask:dfile toArray:self.completedFailedDownloadTasks];
                        }
                    }

                    // Remove observers
                    [self safelyRemoveObserversFromOperation:operation];
                }
            } else if ([keyPath isEqualToString:@"isCancelled"]) {
                BOOL isCancelled = [[change objectForKey:NSKeyValueChangeNewKey] boolValue];
                if (isCancelled) {
                    // Task was canceled, remove it from waitingDownloadTasks or ongoingDownloadTasks and add to cancelledDownloadTasks
                    [self removeDownloadTask:dfile fromArray:self.waitingDownloadTasks];
                    [self removeDownloadTask:dfile fromArray:self.ongoingDownloadTasks];
                    [self addDownloadTask:dfile toArray:self.cancelledDownloadTasks];
                
                    // Remove observers
                    [self safelyRemoveObserversFromOperation:operation];
                }
            }
            [self postDownloadTaskStatusChangedNotification];
        }
    else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

#pragma mark - Post Notifications

- (void)postUploadTaskStatusChangedNotification {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"SeafUploadTaskStatusChanged" object:self];
    });
    [self tryLoadNextBatchIfNeeded];
}

- (void)postDownloadTaskStatusChangedNotification {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"SeafDownloadTaskStatusChanged" object:self];
    });
}

#pragma mark - Upload Task Helper Methods

// Remove a task from an array
- (void)removeTask:(SeafUploadFile *)task fromArray:(NSMutableArray<SeafUploadFile *> *)array {
    @synchronized (array) {
        [array removeObject:task];
    }
}

// Move a task from one array to another
- (void)moveTask:(SeafUploadFile *)task fromArray:(NSMutableArray<SeafUploadFile *> *)fromArray toArray:(NSMutableArray<SeafUploadFile *> *)toArray {
    [self removeTask:task fromArray:fromArray];
    [self addTask:task toArray:toArray];
}

// Add a task to an array
- (void)addTask:(SeafUploadFile *)task toArray:(NSMutableArray<SeafUploadFile *> *)array {
    @synchronized (array) {
        if (![array containsObject:task]) {
            [array addObject:task];
        }
    }
}

#pragma mark - Download Task Helper Methods

// Remove a download task from an array
- (void)removeDownloadTask:(SeafFile *)task fromArray:(NSMutableArray<SeafFile *> *)array {
    @synchronized (array) {
        [array removeObject:task];
    }
}

// Move a download task from one array to another
- (void)moveDownloadTask:(SeafFile *)task fromArray:(NSMutableArray<SeafFile *> *)fromArray toArray:(NSMutableArray<SeafFile *> *)toArray {
    [self removeDownloadTask:task fromArray:fromArray];
    [self addDownloadTask:task toArray:toArray];
}

// Add a download task to an array
- (void)addDownloadTask:(SeafFile *)task toArray:(NSMutableArray<SeafFile *> *)array {
    @synchronized (array) {
        if (![array containsObject:task]) {
            [array addObject:task];
        }
    }
}

#pragma mark - Retrieve Upload Task Status Arrays
- (NSArray<SeafUploadFile *> *)getNeedUploadTasks {
    NSArray *ongoingTasks = [self getOngoingTasks];
    NSArray *waitingTasks = [self getWaitingTasks];
    
    // Replace nil with an empty array
    ongoingTasks = ongoingTasks ?: @[];
    waitingTasks = waitingTasks ?: @[];
    
    NSArray *allNeedUpLoadTasks = [ongoingTasks arrayByAddingObjectsFromArray:waitingTasks];
    return allNeedUpLoadTasks;
}

- (NSArray<SeafUploadFile *> *)getOngoingTasks {
    @synchronized (self.ongoingTasks) {
        return [self.ongoingTasks copy];
    }
}

- (NSArray<SeafUploadFile *> *)getWaitingTasks {
    @synchronized (self.waitingTasks) {
        return [self.waitingTasks copy];
    }
}

- (NSArray<SeafUploadFile *> *)getCancelledTasks {
    @synchronized (self.cancelledTasks) {
        return [self.cancelledTasks copy];
    }
}

- (NSArray<SeafUploadFile *> *)getCompletedSuccessfulTasks {
    @synchronized (self.completedSuccessfulTasks) {
        return [self.completedSuccessfulTasks copy];
    }
}

- (NSArray<SeafUploadFile *> *)getCompletedFailedTasks {
    @synchronized (self.completedFailedTasks) {
        return [self.completedFailedTasks copy];
    }
}

#pragma mark - Retrieve Download Task Status Arrays
- (NSArray<SeafFile *> *_Nullable)getNeedDownloadTasks {
    NSArray *ongoingTasks = [self getOngoingDownloadTasks];
    NSArray *waitingTasks = [self getWaitingDownloadTasks];
    
    // Replace nil with an empty array
    ongoingTasks = ongoingTasks ?: @[];
    waitingTasks = waitingTasks ?: @[];
    
    NSArray *allNeedDownloadTasks = [ongoingTasks arrayByAddingObjectsFromArray:waitingTasks];
    return allNeedDownloadTasks;
}

- (NSArray<SeafFile *> *)getOngoingDownloadTasks {
    @synchronized (self.ongoingDownloadTasks) {
        return [self.ongoingDownloadTasks copy];
    }
}

- (NSArray<SeafFile *> *)getWaitingDownloadTasks {
    @synchronized (self.waitingDownloadTasks) {
        return [self.waitingDownloadTasks copy];
    }
}

- (NSArray<SeafFile *> *)getCancelledDownloadTasks {
    @synchronized (self.cancelledDownloadTasks) {
        return [self.cancelledDownloadTasks copy];
    }
}

- (NSArray<SeafFile *> *)getCompletedSuccessfulDownloadTasks {
    @synchronized (self.completedSuccessfulDownloadTasks) {
        return [self.completedSuccessfulDownloadTasks copy];
    }
}

- (NSArray<SeafFile *> *)getCompletedFailedDownloadTasks {
    @synchronized (self.completedFailedDownloadTasks) {
        return [self.completedFailedDownloadTasks copy];
    }
}

#pragma mark - Cancel Tasks

// Cancel all tasks
- (void)cancelAllTasks {
    [self cancelAllUploadTasks];
    [self cancelAllDownloadTasks];
    [self.thumbQueue cancelAllOperations];
}

// Cancel all upload tasks
- (void)cancelAllUploadTasks {
    [self.uploadQueue setSuspended:YES];

    // "Cancel all" is a user decision: drop the resumable attempts of exactly
    // these tasks (plan §4.3), not every record of the account.
    NSMutableArray<NSString *> *cancelledTaskIds = [NSMutableArray array];
    void (^markCancelled)(SeafUploadFile *) = ^(SeafUploadFile *ufile) {
        ufile.model.userCancelled = YES;
        if (ufile.model.taskId.length > 0) [cancelledTaskIds addObject:ufile.model.taskId];
    };
    for (SeafUploadOperation *op in self.uploadQueue.operations) {
        markCancelled(op.uploadFile);
    }
    @synchronized (self.ongoingTasks) {
        for (SeafUploadFile *ufile in self.ongoingTasks) markCancelled(ufile);
    }
    @synchronized (self.waitingTasks) {
        for (SeafUploadFile *ufile in self.waitingTasks) markCancelled(ufile);
    }
    [[SeafResumableUploadStore sharedStore] abandonTaskIds:cancelledTaskIds reason:@"user-cancelled-all"];

    // Cancel all operations in the upload queue
    for (SeafUploadOperation *op in self.uploadQueue.operations) {
        [self safelyRemoveObserversFromOperation:op];
        [op cancel];
    }
    // Clear ongoing and waiting upload task arrays, and move them to cancelledTasks
    NSMutableArray<SeafUploadFile *> *movedToCancelled = [NSMutableArray array];
    @synchronized (self.ongoingTasks) {
        [movedToCancelled addObjectsFromArray:self.ongoingTasks];
        [self.ongoingTasks removeAllObjects];
    }
    @synchronized (self.waitingTasks) {
        [movedToCancelled addObjectsFromArray:self.waitingTasks];
        [self.waitingTasks removeAllObjects];
    }
    if (movedToCancelled.count > 0) {
        @synchronized (self.cancelledTasks) {
            [self.cancelledTasks addObjectsFromArray:movedToCancelled];
        }
    }

    @synchronized (self.pendingUploadTasks) {
        [self.pendingUploadTasks removeAllObjects];
    }

    BOOL shouldResumeUpload = NO;
    @synchronized (self) {
        shouldResumeUpload = !self.isPaused && !self.suspendedForErrors;
    }
    if (shouldResumeUpload) {
        [self.uploadQueue setSuspended:NO];
    }

    [self postUploadTaskStatusChangedNotification];
}

// Cancel all download tasks
- (void)cancelAllDownloadTasks {
    [self.downloadQueue setSuspended:YES];

    // Cancel all operations in the download queue
    for (SeafDownloadOperation *op in self.downloadQueue.operations) {
        [self safelyRemoveObserversFromOperation:op];
        [op cancel];
    }
    // Clear ongoing and waiting download task arrays, and move them to cancelledDownloadTasks
    NSMutableArray<SeafFile *> *movedToCancelled = [NSMutableArray array];
    @synchronized (self.ongoingDownloadTasks) {
        [movedToCancelled addObjectsFromArray:self.ongoingDownloadTasks];
        [self.ongoingDownloadTasks removeAllObjects];
    }
    @synchronized (self.waitingDownloadTasks) {
        [movedToCancelled addObjectsFromArray:self.waitingDownloadTasks];
        [self.waitingDownloadTasks removeAllObjects];
    }
    if (movedToCancelled.count > 0) {
        @synchronized (self.cancelledDownloadTasks) {
            [self.cancelledDownloadTasks addObjectsFromArray:movedToCancelled];
        }
    }

    BOOL shouldResumeDownload = NO;
    @synchronized (self) {
        shouldResumeDownload = !self.isPaused;
    }
    if (shouldResumeDownload) {
        [self.downloadQueue setSuspended:NO];
    }

    [self postDownloadTaskStatusChangedNotification];
}

// Photo backup : Cancel tasks based on the local photo identifier array
- (void)cancelUploadTasksForLocalIdentifier:(NSArray<NSString *> *)localAssetIdentifiers {
    // Pause the upload queue to ensure no tasks execute during the operation
    [self.uploadQueue setSuspended:YES];

    // Convert the localAssetIdentifiers array to a set for fast lookup
    NSSet *identifierSet = [NSSet setWithArray:localAssetIdentifiers];

    // Prepare an array to collect tasks to be canceled
    NSMutableArray<SeafUploadFile *> *tasksToCancel = [NSMutableArray array];
    
    // Iterate through all operations in the upload queue
    for (SeafUploadOperation *op in self.uploadQueue.operations) {
        SeafUploadFile *ufile = op.uploadFile;
        // Check if the task's assetIdentifier exists in the specified set
        if ([identifierSet containsObject:ufile.assetIdentifier]) {
            // Remove observers and cancel the task
            [self safelyRemoveObserversFromOperation:op];
            [op cancel];
            
            [tasksToCancel addObject:ufile];
        }
    }

    // Remove matching tasks from ongoingTasks and move to cancelledTasks
    NSMutableArray<SeafUploadFile *> *movedToCancelled = [NSMutableArray array];
    @synchronized (self.ongoingTasks) {
        for (SeafUploadFile *ufile in tasksToCancel) {
            if ([self.ongoingTasks containsObject:ufile]) {
                [self.ongoingTasks removeObject:ufile];
                [movedToCancelled addObject:ufile];
            }
        }
    }

    // Remove matching tasks from waitingTasks and move to cancelledTasks
    @synchronized (self.waitingTasks) {
        for (SeafUploadFile *ufile in tasksToCancel) {
            if ([self.waitingTasks containsObject:ufile]) {
                [self.waitingTasks removeObject:ufile];
                [movedToCancelled addObject:ufile];
            }
        }
    }

    if (movedToCancelled.count > 0) {
        @synchronized (self.cancelledTasks) {
            [self.cancelledTasks addObjectsFromArray:movedToCancelled];
        }
    }
    
    // Remove tasks not yet loaded from pendingUploadTasks
    @synchronized (self.pendingUploadTasks) {
        for (NSInteger i = self.pendingUploadTasks.count - 1; i >= 0; i--) {
            SeafUploadFile *ufile = self.pendingUploadTasks[i];
            if ([identifierSet containsObject:ufile.assetIdentifier]) {
                [self.pendingUploadTasks removeObjectAtIndex:i]; // Remove the corresponding element
            }
        }
    }
    // Resume the upload queue only if the account is not paused
    BOOL shouldResumeUpload = NO;
    @synchronized (self) {
        shouldResumeUpload = !self.isPaused && !self.suspendedForErrors;
    }
    if (shouldResumeUpload) {
        [self.uploadQueue setSuspended:NO];
    }

    // Notify that upload task status has been updated
    [self postUploadTaskStatusChangedNotification];
}

- (void)removeFileDownloadTask:(SeafFile * _Nonnull)dfile {
    for (SeafDownloadOperation *op in self.downloadQueue.operations) {
        if ([op.file isEqual:dfile]) {
            [op cancel];
            break;
        }
    }
}

- (void)removeUploadTask:(SeafUploadFile * _Nonnull)ufile {
    if (!ufile) return;
    for (SeafUploadOperation *op in self.uploadQueue.operations) {
        if ([op.uploadFile isEqual:ufile]) {
            [self safelyRemoveObserversFromOperation:op];
            [op cancel];
            break;
        }
    }
    [self removeTask:ufile fromArray:self.pendingUploadTasks];
    [self removeTask:ufile fromArray:self.pausedUploadTasks];
    [self removeTask:ufile fromArray:self.waitingTasks];
    [self removeTask:ufile fromArray:self.ongoingTasks];
    [self postUploadTaskStatusChangedNotification];
}

- (void)removeThumbTask:(SeafThumb * _Nonnull)thumb {
    SeafFile *file = thumb.file;
    if (!file) return;
    // Match the exact task identity first so cancelling one subscriber/size never
    // kills a different thumbnail operation for the same SeafFile.
    for (SeafThumbOperation *op in self.thumbQueue.operations) {
        if (op.thumb == thumb) {
            [op cancel];
            return;
        }
    }
    for (SeafThumbOperation *op in self.thumbQueue.operations) {
        if (op.thumb == nil && op.file == file) {
            [op cancel];
            break;
        }
    }
}

- (void)cancelAutoSyncTasks {
    // Remove the pending batch first so it cannot move into the queue during cancellation.
    for (NSMutableArray<SeafUploadFile *> *tasks in @[self.pendingUploadTasks, self.pausedUploadTasks]) {
        @synchronized (tasks) {
            NSIndexSet *backups = [tasks indexesOfObjectsPassingTest:^BOOL(SeafUploadFile *file, NSUInteger idx, BOOL *stop) {
                return file.uploadFileAutoSync && file.udir.connection == self.conn;
            }];
            [tasks removeObjectsAtIndexes:backups];
        }
    }

    for (SeafUploadOperation *op in self.uploadQueue.operations) {
        SeafUploadFile *file = op.uploadFile;
        if (!file.uploadFileAutoSync || file.udir.connection != self.conn) {
            continue;
        }

        [self safelyRemoveObserversFromOperation:op];
        [op cancel];
        [self removeTask:file fromArray:self.waitingTasks];
        [self removeTask:file fromArray:self.ongoingTasks];
    }

    [self postUploadTaskStatusChangedNotification];
}

#pragma mark - Pause Tasks
/// Pauses all queues and cancels any ongoing tasks, storing them for resumption.
- (void)pauseAllTasks {
    BOOL shouldPerformFullPauseLogic = NO;

    @synchronized(self) {
        if (!self.isPaused) { // Only when the state changes from not paused to paused, mark to perform the full pause logic
            self.isPaused = YES;
            shouldPerformFullPauseLogic = YES;
        }
        // In any case, if pauseAllTasks is called, ensure the queues are suspended
        [self.uploadQueue setSuspended:YES];
        [self.downloadQueue setSuspended:YES];
        [self.thumbQueue setSuspended:YES];
    }

    if (shouldPerformFullPauseLogic) {
        [self cancelAutoSyncTasks];
        [self pauseAllUploadingTasks];
        [self pauseAllDownloadingTasks];
        [self pauseAllThumbOngoingTasks];
        // The periodic check keeps running: every handler already bails out while the
        // queue is suspended or the network is down, and checkBackupNeedToUpload is
        // what lifts a global pause whose resume was missed (resumeAllTasks skipped
        // because the network check still failed). Stopping the timer here left that
        // pause stuck until the next reachability callback.
    }
}

/// Resumes all queues and restarts any tasks that were canceled during the pause.
- (void)resumeAllTasks {
    // First check if the network is available (now a more generic check)
    if (![self canResumeTasks]) {
        Debug(@"[AccountQueue] Network is not available. Skip resume...");
        return;
    }
    
    BOOL stateChangedToResumed = NO;
    @synchronized(self) {
        if (self.isPaused) { // Only resume globally if it was previously in a global paused state
            self.isPaused = NO;
            self.pausedForBackground = NO;
            self.pausedForAuth = NO;
            stateChangedToResumed = YES;
            
            // Unsuspend the queues
            [self.uploadQueue setSuspended:NO];
            // Uploads run again, so a pause for errors is over as well. Left
            // set, the next failure would neither count nor get a new wait
            // (-pauseUploadTasksWithCode:quota:); the count itself stays.
            self.suspendedForErrors = NO;
            [self.downloadQueue setSuspended:NO];
            [self.thumbQueue setSuspended:NO];
        }
    }

    if (stateChangedToResumed) {
        // Re-add tasks to the queue
        [self resumePausedUploadTasks];
        [self resumePausedDownloadTasks];
        [self resumePausedThumbTasks];
        
        NSNotification *note = [NSNotification notificationWithName:@"photosDidChange" object:nil userInfo:@{@"force" : @(YES)}];
        // Ensure self.conn is not nil before sending the notification
        if (self.conn) {
            [self.conn photosDidChange:note];
        }
        
        [self startCleanupTimer];
    }
}

#pragma mark - Pause Helpers
/// Pauses all upload tasks.
- (void)pauseAllUploadingTasks {
    // Create a snapshot of operations to iterate over, as the original array might change
    NSArray *currentUploadOperations = [self.uploadQueue.operations copy];
    for (SeafUploadOperation *op in currentUploadOperations) {
        // Check if the operation is actually executing and not already cancelled or finished
        if (op.isExecuting && !op.isCancelled && !op.isFinished) {
            [self safelyRemoveObserversFromOperation:op]; // Remove KVO before cancellation
            [op cancel];
            SeafUploadFile *ufile = op.uploadFile;
            if (ufile) { // Ensure ufile is not nil
                @synchronized (self.pausedUploadTasks) {
                    if (![self.pausedUploadTasks containsObject:ufile]) { // Avoid duplicates
                        [self.pausedUploadTasks addObject:ufile];
                    }
                }
            }
        }
    }
    
    // Clear ongoing tasks as they are now either cancelled (and moved to paused) or were not executing.
    @synchronized (self.ongoingTasks) {
        [self.ongoingTasks removeAllObjects];
    }
    [self postUploadTaskStatusChangedNotification];
}

/// Pauses all download tasks.
- (void)pauseAllDownloadingTasks {
    NSArray *currentDownloadOperations = [self.downloadQueue.operations copy];
    for (SeafDownloadOperation *op in currentDownloadOperations) {
        if (op.isExecuting && !op.isCancelled && !op.isFinished) {
            [self safelyRemoveObserversFromOperation:op];
            [op cancel];
            SeafFile *dfile = op.file;
            if (dfile) {
                @synchronized (self.pausedDownloadTasks) {
                    if (![self.pausedDownloadTasks containsObject:dfile]) {
                        [self.pausedDownloadTasks addObject:dfile];
                    }
                }
            }
        }
    }
    
    @synchronized (self.ongoingDownloadTasks) {
        [self.ongoingDownloadTasks removeAllObjects];
    }
    
    [self postDownloadTaskStatusChangedNotification];
}

/// Pauses all thumb tasks.
- (void)pauseAllThumbOngoingTasks {
    NSArray *currentThumbOperations = [self.thumbQueue.operations copy];
    for (SeafThumbOperation *op in currentThumbOperations) {
        if (op.isExecuting && !op.isCancelled && !op.isFinished) {
            // Thumb operations might not need KVO in the same way, but if they do, remove observers.
            // [self safelyRemoveObserversFromOperation:op]; // Assuming SeafThumbOperation inherits from SeafBaseOperation and has observersAdded/Removed
            [op cancel];
            // Reuse the original task so the file's thumbTaskForQueue still matches
            // the operation recreated on resume.
            SeafThumb *thumb = op.thumb ?: [[SeafThumb alloc] initWithSeafFile:op.file];
            if (thumb) {
                @synchronized (self.pausedThumbTasks) {
                     if (![self.pausedThumbTasks containsObject:thumb]) { // Check for existence if necessary, depends on SeafThumb's isEqual
                        [self.pausedThumbTasks addObject:thumb];
                     }
                }
            }
        }
    }
}

- (void)pauseUploadTasks {
    // Pause the upload queue
    [self.uploadQueue setSuspended:YES];

    // Cancel the ongoing upload tasks and move them to the pausedUploadTasks list
    for (SeafUploadOperation *op in self.uploadQueue.operations) {
        if (op.isExecuting) {
            [self safelyRemoveObserversFromOperation:op];
            [op cancel];
            SeafUploadFile *ufile = op.uploadFile;
            @synchronized (self.pausedUploadTasks) {
                [self.pausedUploadTasks addObject:ufile];
            }
        }
    }

    // Clear the ongoing tasks array (to avoid duplication with pausedUploadTasks)
    @synchronized (self.ongoingTasks) {
        [self.ongoingTasks removeAllObjects];
    }
    
    Debug(@"[pauseUploadTasks] All upload tasks has been paused。");
    
    // Send task status update notification (can trigger UI refresh, etc.)
    [self postUploadTaskStatusChangedNotification];
}

- (void)resumeUploadTasks {
    // First check if the network is available (generic reachability)
    if (![self canResumeTasks]) { // This now uses the modified canResumeTasks
        Debug(@"[AccountQueue] Network is not available. Skip upload task resumption.");
        return;
    }

    // Specific check for Wi-Fi only uploads
    NSDictionary *networkStatus = [Utils checkNetworkReachability];
    BOOL isWiFiReachable = [networkStatus[@"isWiFiReachable"] boolValue];
    if (self.conn && self.conn.wifiOnly && !isWiFiReachable) { // Ensure self.conn exists
        Debug(@"[AccountQueue] Uploads are Wi-Fi only, and Wi-Fi is not available. resumeUploadTasks (periodic) will not proceed.");
        return;
    }
    
    if (![self endErrorPauseIfDue:YES forFreshBackupUploads:NO]) {
        return;
    }
    
    Debug(@"[resumeUploadTasks] All upload tasks have been resumed.");

    // Send task status update notification (can trigger UI refresh, etc.)
    [self postUploadTaskStatusChangedNotification];
}

/// Ends a pause caused by failing uploads: puts back the tasks that were
/// running when it began and lets the queue run again. onlyIfDue: called by
/// the periodic check, which leaves the pause alone until its wait is over
/// (it used to end every pause 30 s later whatever its reason, so a full
/// quota was tried again twice a minute). NO when the pause stays.
/// The queue is released whether or not tasks were set aside: with none (the
/// failing upload was the only one running) it used to stay suspended for good.
- (BOOL)endErrorPauseIfDue:(BOOL)onlyIfDue forFreshBackupUploads:(BOOL)forFreshBackupUploads {
    BOOL wasSuspendedForErrors = NO;
    @synchronized (self) {
        if (self.isPaused) {
            return NO;
        }
        if (self.suspendedForErrors) {
            if (forFreshBackupUploads) {
                if (self.conn.photoBackupPaused || !self.errorPauseForPhotoBackup || self.errorPauseForQuota) {
                    return NO;
                }
                [self.backupUploadErrorCounts removeAllObjects];
                Debug(@"[AccountQueue] New photos queued: ending the pause after backup errors (code %@).", self.lastPausedErrorCode);
            }
            NSDate *until = self.errorPauseUntil;
            if (onlyIfDue && until && [until timeIntervalSinceNow] > 0) {
                Debug(@"[AccountQueue] Uploads paused after errors (code %@) until %@.", self.lastPausedErrorCode, until);
                return NO;
            }
            self.suspendedForErrors = NO;
            wasSuspendedForErrors = YES;
        } else if (!onlyIfDue) {
            return YES;   // nothing to end
        }
    }

    BOOL shouldResumeQueue = wasSuspendedForErrors;
    NSArray<SeafUploadFile *> *paused = nil;
    @synchronized (self.pausedUploadTasks) {
        paused = [self.pausedUploadTasks copy];
        [self.pausedUploadTasks removeAllObjects];
    }
    for (SeafUploadFile *ufile in paused) {
        [self requeuePausedUploadTask:ufile];
        shouldResumeQueue = YES;
    }

    if (shouldResumeQueue) {
        @synchronized (self) {
            if (!self.isPaused && !self.suspendedForErrors && self.uploadQueue.isSuspended) {
                [self.uploadQueue setSuspended:NO];
            }
        }
    }
    return YES;
}

#pragma mark - Resume Helpers
/// Backups of an account whose photo backup is paused are dropped instead of
/// re-queued: start would cancel them again anyway, and resuming the backup
/// rescans the library.
- (void)requeuePausedUploadTask:(SeafUploadFile *)ufile {
    if (ufile.uploadFileAutoSync && ufile.udir.connection.photoBackupPaused) {
        Debug(@"Photo backup paused, drop paused backup task %@", ufile.name);
        return;
    }
    [self enqueueUploadTask:ufile priority:NSOperationQueuePriorityNormal];
}

/// Resumes all paused upload tasks.
- (void)resumePausedUploadTasks {
    // Specific check for Wi-Fi only uploads before resuming paused upload tasks
    NSDictionary *networkStatus = [Utils checkNetworkReachability];
    BOOL isWiFiReachable = [networkStatus[@"isWiFiReachable"] boolValue];
    if (self.conn && self.conn.wifiOnly && !isWiFiReachable) { // Ensure self.conn exists
        Debug(@"[AccountQueue] Uploads are Wi-Fi only, and Wi-Fi is not available. resumePausedUploadTasks will not proceed.");
        // Do not clear self.pausedUploadTasks here; let them be retried when conditions are met.
        return;
    }

    NSArray<SeafUploadFile *> *paused = nil;
    @synchronized (self.pausedUploadTasks) {
        paused = [self.pausedUploadTasks copy];
        [self.pausedUploadTasks removeAllObjects];
    }
    for (SeafUploadFile *ufile in paused) {
        [self requeuePausedUploadTask:ufile];
    }
}

/// Resumes all paused download tasks.
- (void)resumePausedDownloadTasks {
    // No wifiOnly check here, downloads should resume if network is generally available.
    @synchronized (self.pausedDownloadTasks) {
        for (SeafFile *dfile in self.pausedDownloadTasks) {
            [self addFileDownloadTask:dfile];
        }
        [self.pausedDownloadTasks removeAllObjects];
    }
}

/// Resumes all paused thumb tasks.
- (void)resumePausedThumbTasks {
    // No wifiOnly check here, thumbs should resume if network is generally available.
    @synchronized (self.pausedThumbTasks) {
        for (SeafThumb *thumb in self.pausedThumbTasks) {
            [self addThumbTask:thumb];
        }
        [self.pausedThumbTasks removeAllObjects];
    }
}

#pragma mark - remove KVO Observer

- (void)safelyRemoveObserversFromOperation:(SeafBaseOperation *)operation {
    if (operation.observersAdded && !operation.observersRemoved) {
        @try {
            [operation removeObserver:self forKeyPath:@"isExecuting"];
            [operation removeObserver:self forKeyPath:@"isFinished"];
            [operation removeObserver:self forKeyPath:@"isCancelled"];
            operation.observersRemoved = YES;
        } @catch (NSException *exception) {
            Debug(@"Exception when removing observer: %@", exception);
        }
    }
}

#pragma mark - Remove Completed Tasks After 3 Minutes
// Call removeOldCompletedTasks on a background thread
- (void)backgroundPeriodicTaskCheck {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        [self removeOldCompletedTasks];
        [self checkBackupNeedToUpload];
        [self resumeUploadTasks];
    });
}

- (void)checkBackupNeedToUpload {
    BOOL globallyPaused = NO;
    @synchronized(self) {
        if (self.uploadQueue.isSuspended) {
            // A pause for background expiry must wait for the foreground and one
            // for an auth error for the next login; only a network pause is
            // retried here.
            globallyPaused = self.isPaused && !self.pausedForBackground && !self.pausedForAuth;
            if (!globallyPaused) {
                Debug(@"Upload queue is suspended. Skip checkBackupNeedToUpload.");
                return;
            }
        }
    }
    if (globallyPaused) {
        // A network pause is normally lifted by the reachability callback. When that
        // ran while the network check still failed, the flag sticks and nothing
        // retries; resumeAllTasks checks the network itself and rescans the library
        // once the queue runs again.
        Debug(@"Upload queue is globally paused. Try to resume.");
        [self resumeAllTasks];
        return;
    }
    @synchronized(self) {
        
        // Only when a queued photo may be tried now. Photos whose upload
        // failed wait (SeafPhotoBackupTool); with nothing else queued a check
        // would rescan the photo library and list the folder for nothing,
        // every 30 seconds.
        if (self.conn && self.conn.photoBackup && [self.conn.photoBackup hasPhotosDueForUpload] && self.ongoingTasks.count == 0 && self.waitingTasks.count == 0) {
            NSNotification *note = [NSNotification notificationWithName:@"photosDidChange" object:nil userInfo:@{@"force" : @(YES)}];
            [self.conn photosDidChange:note];
        } else if ([self.conn photoBackupNeedsUploadDir]) {
            // The backup was started (launch, or the pause switch turned off)
            // but its folder could not be resolved, so no photo is queued and
            // the branch above never runs. The connection spaces the attempts.
            [self.conn photosDidChange:nil];
        }
    }
}

- (void)removeOldCompletedTasks {
    NSMutableArray *tempSuccessfulDownloadTasks = [NSMutableArray array];
    NSMutableArray *tempSuccessfulTasks = [NSMutableArray array];

    NSTimeInterval currentTimestamp = [[NSDate date] timeIntervalSince1970];

    @synchronized (self.completedSuccessfulDownloadTasks) {
        NSArray *copyArray = [NSArray arrayWithArray:self.completedSuccessfulDownloadTasks];
        for (id<SeafTask> task in copyArray) {
            if (currentTimestamp - task.lastFinishTimestamp > DEFAULT_COMPLELE_INTERVAL) {
                [tempSuccessfulDownloadTasks addObject:task];
                if ([task respondsToSelector:@selector(cleanup)]) {
                    [task cleanup];
                }
            }
        }
        
        if (tempSuccessfulDownloadTasks.count > 0) {
            [self.completedSuccessfulDownloadTasks removeObjectsInArray:tempSuccessfulDownloadTasks];
            [self postDownloadTaskStatusChangedNotification];
        }
    }

    @synchronized (self.completedSuccessfulTasks) {
        NSArray *copyArray = [NSArray arrayWithArray:self.completedSuccessfulTasks];
        for (id<SeafTask> task in copyArray) {
            if (currentTimestamp - task.lastFinishTimestamp > DEFAULT_COMPLELE_INTERVAL) {
                [tempSuccessfulTasks addObject:task];
                if ([task respondsToSelector:@selector(cleanup)]) {
                    [task cleanup];
                }
            }
        }
        if (tempSuccessfulTasks.count > 0) {
            [self.completedSuccessfulTasks removeObjectsInArray:tempSuccessfulTasks];
            [self postUploadTaskStatusChangedNotification];
        }
    }
}

#pragma mark - GCD Timer Control

// Start the cleanup timer (GCD-based)
- (void)startCleanupTimer {
    if (self.isCleanupTimerRunning) {
        Debug(@"GCD Cleanup timer is already running.");
        return;
    }

    // Create a GCD timer
    dispatch_queue_t queue = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0);
    self.cleanupTimerSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    
    // Set the timer interval: triggers every 30 seconds
    dispatch_source_set_timer(self.cleanupTimerSource,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              30 * NSEC_PER_SEC,  // Trigger every 30 seconds
                              1 * NSEC_PER_SEC);  // Allowable error margin of 1 second

    // Event handler for the timer
    dispatch_source_set_event_handler(self.cleanupTimerSource, ^{
        [self backgroundPeriodicTaskCheck];
    });

    // Start the timer
    dispatch_resume(self.cleanupTimerSource);
    self.isCleanupTimerRunning = YES;
    Debug(@"GCD Cleanup timer started.");
}

// Pause the cleanup timer (GCD-based)
- (void)pauseCleanupTimer {
    if (!self.isCleanupTimerRunning || !self.cleanupTimerSource) {
        Debug(@"GCD Cleanup timer is not running.");
        return;
    }
    
    dispatch_source_cancel(self.cleanupTimerSource);
    self.cleanupTimerSource = nil;
    self.isCleanupTimerRunning = NO;
    Debug(@"GCD Cleanup timer paused.");
}

#pragma mark - Error Handling
- (void)handleDownloadErrorIfNeeded:(NSError *)error {
    if (!error) return;
    
    // Retrieve NSHTTPURLResponse from error.userInfo
    NSHTTPURLResponse *response = error.userInfo[AFNetworkingOperationFailingURLResponseErrorKey];
    if (response && (response.statusCode == HTTP_ERR_UNAUTHORIZED || response.statusCode == HTTP_ERR_FORBIDDEN)) {
        Debug(@"[Download Error] Authentication error detected (status code: %ld). Pausing all tasks.", (long)response.statusCode);
        // Keeps the periodic check from lifting this pause before the next login.
        self.pausedForAuth = YES;
        [self pauseAllTasks];
    }
}

- (void)handleUploadErrorIfNeededForFile:(SeafUploadFile *)file {
    NSError *error = file.uploadError;
    if (!error) return;
    // A cancelled request is not a server error: pausing the backup or removing a
    // task cancels uploads on purpose, and counting them would suspend the queue
    // after five of them.
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
        return;
    }
    
    // Retrieve NSHTTPURLResponse from error.userInfo
    NSHTTPURLResponse *response = error.userInfo[AFNetworkingOperationFailingURLResponseErrorKey];
    NSInteger statusCode = response ? response.statusCode : 999; // Default to 999 if response is nil
    if (!response && [error.domain isEqualToString:SeafResumableErrorDomain]) {
        NSNumber *httpStatus = error.userInfo[@"HTTPStatus"];
        if ([httpStatus isKindOfClass:[NSNumber class]] && httpStatus.integerValue > 0) {
            statusCode = httpStatus.integerValue;
        }
    }
    // NSInteger statusCode = response.statusCode;
    Debug(@"[Upload Error] statusCode=%ld, error=%@", (long)statusCode, error);
    BOOL photoBackup = file.uploadFileAutoSync;
    [self recordErrorCode:statusCode photoBackup:photoBackup];
    if (!response && (statusCode == 443 || statusCode == 507)) {
        Debug(@"Detected quota error (status %ld) from resumable upload. Pausing upload queue...", (long)statusCode);
        [self pauseUploadTasksWithCode:statusCode quota:YES photoBackup:photoBackup];
        return;
    }
    
    if (!response || ![response isKindOfClass:[NSHTTPURLResponse class]]) {
        Debug(@"Response is nil or invalid. Error Info: %@", error.userInfo);
        NSError *underlyingError = error.userInfo[NSUnderlyingErrorKey];
        if (underlyingError) {
            Debug(@"Underlying Error: %@", underlyingError);
        }
        // Parse whether it contains 'Out of quota'
        NSData *errorData = underlyingError.userInfo[@"com.alamofire.serialization.response.error.data"];
        if (errorData) {
            NSString *rawResponse = [[NSString alloc] initWithData:errorData encoding:NSUTF8StringEncoding];
            Debug(@"Raw Response Data: %@", rawResponse);
            if ([rawResponse containsString:@"Out of quota"]) {
                Debug(@"Detected 'Out of quota.' error. Pausing upload queue...");
                [self pauseUploadTasksWithCode:statusCode quota:YES photoBackup:photoBackup];
                return;
            }
        } else {
            Debug(@"No error data found in underlying error.");
        }
    } else {
        Debug(@"HTTP Status Code: %ld", (long)statusCode);
    }
    
    // handle further based on the specific error code
    switch (statusCode) {
        case 443: {
            // Example: If the server returns 443, parse its JSON or plain text
            NSData *errorData = error.userInfo[@"com.alamofire.serialization.response.error.data"];
            if (!errorData) break;
            
            NSDictionary *errorDict = [NSJSONSerialization JSONObjectWithData:errorData
                                                                     options:0
                                                                       error:nil];
            NSString *errorMsg = [errorDict isKindOfClass:[NSDictionary class]] ? errorDict[@"error_msg"] : nil;
            NSString *rawResponse = errorMsg ? nil : [[NSString alloc] initWithData:errorData encoding:NSUTF8StringEncoding];
            
            // If it's "Out of quota.", immediately pause the queue
            if ([errorMsg isEqualToString:@"Out of quota."] || [rawResponse containsString:@"Out of quota"]) {
                Debug(@"Detected 'Out of quota.' error. Pausing upload queue...");
                [self pauseUploadTasksWithCode:statusCode quota:YES photoBackup:photoBackup];
            }
            break;
        }
        case HTTP_ERR_UNAUTHORIZED:
            Debug(@"Unauthorized error (401).");
            // Additional handling can be done here
            break;
        case HTTP_ERR_LOGIN_INCORRECT_PASSWORD:
            Debug(@"Bad request error (400).");
            break;
        case HTTP_ERR_REPO_PASSWORD_REQUIRED:
            Debug(@"Repository password required or invalid (440).");
            break;
        case HTTP_ERR_OPERATION_FAILED:
            Debug(@"Operation failed on server side (520).");
            break;
        default:
            // Handle other error codes here
            Debug(@"Other server error, code=%ld", (long)statusCode);
            break;
    }
}

- (void)recordErrorCode:(NSInteger)statusCode photoBackup:(BOOL)photoBackup
{
    NSNumber *codeKey = @(statusCode);
    NSNumber *count = nil;
    // Uploads finish on the main thread (network callbacks) and on PhotoKit's
    // threads (an export that failed). Only the dictionary is guarded: the
    // pause below takes other locks.
    @synchronized (self) {
        NSMutableDictionary<NSNumber *, NSNumber *> *counts = photoBackup
            ? self.backupUploadErrorCounts : self.manualUploadErrorCounts;
        count = @(counts[codeKey].integerValue + 1);
        counts[codeKey] = count;
    }

    // If the same error code occurs 5 times consecutively, pause the queue
    if (count.integerValue >= 5) {
        Debug(@"Error code %ld appeared 5 times consecutively, pausing the upload queue...", (long)statusCode);
        [self pauseUploadTasksWithCode:statusCode quota:NO photoBackup:photoBackup];
    }
}

- (void)pauseUploadTasksWithCode:(NSInteger)statusCode quota:(BOOL)quota photoBackup:(BOOL)photoBackup
{
    @synchronized (self) {
        self.lastPausedErrorCode = @(statusCode);
        // Uploads running side by side fail side by side: they are one pause,
        // counted once, until the periodic check has ended it.
        if (!self.suspendedForErrors) {
            // 999 stands for "no HTTP response":
            // the network, or a file that failed on the device. Neither is
            // the server refusing uploads, so those pauses stay as short as
            // they were and uploads go on as soon as the network is back;
            // quota is refused by the server whatever the code.
            if (statusCode != 999 || quota) self.errorPauseCount += 1;
            self.errorPauseUntil = [NSDate dateWithTimeIntervalSinceNow:SeafRetryBackoffDelay(MAX(self.errorPauseCount, (NSUInteger)1))];
            self.suspendedForErrors = YES;
            self.errorPauseForQuota = quota;
            self.errorPauseForPhotoBackup = photoBackup;
            Debug(@"[AccountQueue] Uploads paused after errors (code %ld), pause %lu, until %@.", (long)statusCode, (unsigned long)self.errorPauseCount, self.errorPauseUntil);
        } else {
            self.errorPauseForQuota = self.errorPauseForQuota || quota;
            self.errorPauseForPhotoBackup = self.errorPauseForPhotoBackup && photoBackup;
        }
    }
    [self pauseUploadTasks];
}

- (void)endErrorPauseForFreshBackupUploads
{
    [self endErrorPauseIfDue:NO forFreshBackupUploads:YES];
}

- (BOOL)canResumeTasks
{
    // The shared manager tracks the default route and is what paused the queue in
    // the first place; trust it when it says reachable. The by-name lookup below
    // resolves DNS synchronously and can still fail right after the network returns,
    // which left the global pause stuck.
    if ([AFNetworkReachabilityManager sharedManager].isReachable) {
        return YES;
    }

    // Retrieve the current network status
    NSDictionary *networkStatus = [Utils checkNetworkReachability];
    BOOL isReachable = [networkStatus[@"isReachable"] boolValue];

    // If there is no network at all, do not resume
    if (!isReachable) {
        Debug(@"[AccountQueue] canResumeTasks: Network is not reachable.");
        return NO;
    }
    
    Debug(@"[AccountQueue] canResumeTasks: Network is reachable.");
    return YES;
}
@end
