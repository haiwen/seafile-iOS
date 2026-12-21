//
//  SeafResumableUploadSession.m
//  Seafile
//
//  All state lives on `_queue`; network completions hop onto it. Every write
//  to the record goes through -save, which fails once another execution has
//  taken the attempt over, and the session then stops without touching it.
//

#import "SeafResumableUploadSession.h"
#import "SeafResumableUploadPolicy.h"
#import "SeafResumableUploadStore.h"
#import "SeafChunkRequestBuilder.h"
#import "SeafResumableUploadVerifier.h"
#import "SeafConnection+ResumableUpload.h"
#import "SeafStorage.h"
#import "Debug.h"

static const NSInteger kMaxConsecutiveFailures = 3;
static const NSTimeInterval kHeartbeatInterval = 30;
static const NSTimeInterval kBusyWaitInterval = 30;
static const NSTimeInterval kBusyWaitLimit = 10 * 60;
static const NSTimeInterval kFinalFirstWait = 30;
/// Past the 600 s after which a final segment may be resent, so that with the
/// polls backing off to 60 s a resend can still happen in the same execution.
static const NSTimeInterval kFinalConfirmLimit = 11 * 60;
static const NSUInteger kProbeWindowLength = 64;
static const NSInteger kMaxNewAttemptsPerRun = 2;
static const NSTimeInterval kTombstoneTTL = 24 * 3600;

/// How much faster waits on the order of minutes run: the Debug fault `time-scale=N`, else 1.
static double SeafTimeScale(void)
{
#if DEBUG
    return [SeafResumableFaults timeScale];
#else
    return 1;
#endif
}

static NSTimeInterval SeafScaled(NSTimeInterval seconds)
{
    return seconds / SeafTimeScale();
}

#if DEBUG
/// Faults `mutate-after` and `tail-swap` (hardening plan §5): overwrite `length`
/// bytes of the source at `offset`, keeping its size. In place keeps the inode
/// (the modification time moves); otherwise the file is replaced by a changed
/// copy with a new inode and the old modification time.
static void SeafFaultRewriteSource(NSString *path, long long offset, NSUInteger length, BOOL inPlace)
{
    NSMutableData *noise = [NSMutableData dataWithLength:length];
    arc4random_buf(noise.mutableBytes, length);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *target = path;
    NSDate *mtime = [[fm attributesOfItemAtPath:path error:nil] fileModificationDate];
    if (!inPlace) {
        target = [path stringByAppendingString:@".fault"];
        [fm removeItemAtPath:target error:nil];
        if (![fm copyItemAtPath:path toPath:target error:nil]) return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:target];
    [fh seekToFileOffset:(unsigned long long)offset];
    [fh writeData:noise];
    [fh closeFile];
    if (!inPlace) {
        if (mtime) [fm setAttributes:@{NSFileModificationDate: mtime} ofItemAtPath:target error:nil];
        rename(target.fileSystemRepresentation, path.fileSystemRepresentation);
    }
    NSLog(@"[ResumableUpload] fault rewrote %lu bytes at %lld of %@", (unsigned long)length, offset, path.lastPathComponent);
}
#endif

@interface SeafResumableUploadSession ()
@property (nonatomic, copy) SeafResumableCompletion completion;
@end

@implementation SeafResumableUploadSession {
    __weak SeafConnection *_connection;
    NSString *_repoId;
    NSString *_parentDir;
    NSString *_targetName;
    NSString *_localPath;
    long long _fileSize;
    NSString *_lastModify;
    BOOL _overwrite;
    NSString *_taskId;
    NSString *_entry;
    /// Started by the sweeper for one attempt; there is no source file (plan §9).
    BOOL _finishOnly;
    NSString *_finishAttemptId;

    dispatch_queue_t _queue;
    SeafResumableUploadStore *_store;
    NSString *_runToken;
    SeafResumableUploadRecord *_record;
    NSURLSessionTask *_currentTask;
    dispatch_source_t _heartbeat;
    NSString *_uploadURL;
    NSString *_serverDate;
    BOOL _finished;
    BOOL _cancelled;
    /// The start block has run; a cancel before it only marks the session (-cancel).
    BOOL _started;
    NSInteger _failures;
    NSInteger _newAttempts;
    NSInteger _renameRetries;
    NSDate *_busySince;
    NSDate *_finalConfirmSince;
    /// Polls of the current final-segment confirmation; sets the next interval (hardening plan §3.2).
    NSInteger _finalPolls;
    /// Final-segment resends in this execution (hardening plan §3.2).
    NSInteger _finalResends;
    /// An overwriting task found its target absent once; waiting does not ask again (hardening plan §3.3).
    BOOL _targetChecked;
    /// Seconds a retryable end asks the caller to wait (cooldown, rebuild budget); 0 when none.
    NSTimeInterval _retryAfter;
    /// The attempt given up last, for the log line when the session ends without a record.
    NSString *_abandonedAttemptId;
    long long _abandonedOffset;

    SeafResumableUploadVerifier *_verifier;

    // §6.8 log fields
    NSString *_probe;
    long long _startOffset;
    NSString *_reason;
    /// Why the session is waiting or retrying; logged only when it ends without getting further.
    NSString *_waitReason;
}

- (instancetype)initWithConnection:(SeafConnection *)connection
                            repoId:(NSString *)repoId
                         parentDir:(NSString *)parentDir
                        targetName:(NSString *)targetName
                         localPath:(NSString *)localPath
                          fileSize:(long long)fileSize
                        lastModify:(NSString *)lastModify
                         overwrite:(BOOL)overwrite
                            taskId:(NSString *)taskId
                             entry:(NSString *)entry
{
    if (self = [super init]) {
        _connection = connection;
        _repoId = [repoId copy];
        NSString *dir = [SeafResumableUploadPolicy normalizedName:parentDir.length > 0 ? parentDir : @"/"];
        _parentDir = [dir hasPrefix:@"/"] ? dir : [@"/" stringByAppendingString:dir];
        _targetName = [SeafResumableUploadPolicy normalizedName:targetName];
        _localPath = [localPath copy];
        _fileSize = fileSize;
        _lastModify = [lastModify copy];
        _overwrite = overwrite;
        _taskId = [taskId copy];
        _entry = [entry copy];
        _queue = dispatch_queue_create("com.seafile.resumable-upload-session", DISPATCH_QUEUE_SERIAL);
        _runToken = [NSUUID UUID].UUIDString;
        _probe = @"none";
        _startOffset = -1;
    }
    return self;
}

- (instancetype)initToFinishRecord:(SeafResumableUploadRecord *)record connection:(SeafConnection *)connection
{
    NSString *entry = [NSString stringWithFormat:@"sweep:%@", record.entry ?: @"-"];
    if (self = [self initWithConnection:connection repoId:record.repoId parentDir:record.parentDir
                             targetName:record.targetName localPath:@"" fileSize:record.fileSize
                             lastModify:record.lastModify overwrite:record.overwrite
                                 taskId:record.taskId entry:entry]) {
        _finishOnly = YES;
        _finishAttemptId = [record.attemptId copy];
    }
    return self;
}

+ (long long)confirmedBytesForTaskId:(NSString *)taskId
{
    if (taskId.length == 0) return 0;
    SeafResumableUploadRecord *r = [[SeafResumableUploadStore sharedStore] recordForTaskId:taskId];
    return (r && r.isActive) ? r.confirmedOffset : 0;
}

#pragma mark - Entry points

- (void)startWithCompletion:(SeafResumableCompletion)completion
{
    self.completion = completion;
    dispatch_async(_queue, ^{
        if (self->_finished) return;
        self->_started = YES;
        // Cancelled between being handed to its operation and getting here:
        // nothing is claimed or sent (PR #564 review).
        if (self->_cancelled) {
            [self finishCancelled];
            return;
        }
        self->_store = [SeafResumableUploadStore sharedStore];
        if (!self->_store || !self->_connection || self->_taskId.length == 0) {
            [self finishFallback:@"no-store"];
            return;
        }
        self->_runToken = [self->_store makeRunToken];
        // During the account's cooldown not even the query goes out (hardening plan §3.4).
        if ([self cooldownLeft] > 0) {
            [self finishThrottled:@"cooldown"];
            return;
        }
        if ([self sourceSizeChanged]) return;
        [self recover];
    });
}

- (void)cancel
{
    dispatch_async(_queue, ^{
        if (self->_finished) return;
        self->_cancelled = YES;
        // Not started yet: the start block ends it, once the completion is in place.
        if (!self->_started) return;
        [self->_currentTask cancel];
        [self finishCancelled];
    });
}

#pragma mark - Helpers

- (BOOL)stopped
{
    if (_finished) return YES;
    if (!_cancelled && self.userCancelled && self.userCancelled()) _cancelled = YES;
    if (_cancelled) {
        [self finishCancelled];
        return YES;
    }
    return NO;
}

- (void)after:(NSTimeInterval)seconds do:(void (^)(void))block
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), _queue, ^{
        if ([self stopped]) return;
        block();
    });
}

- (void)onQueue:(void (^)(void))block
{
    dispatch_async(_queue, ^{
        if (self->_finished) return;
        block();
    });
}

- (NSString *)account
{
    return _connection.accountIdentifier ?: @"";
}

/// Remembers the request in flight so -cancel can stop it; cancels it at once if the session already ended.
- (void)track:(NSURLSessionTask *)task
{
    dispatch_async(_queue, ^{
        if (self->_finished) {
            [task cancel];
        } else {
            self->_currentTask = task;
        }
    });
}

- (NSString *)chunksDirectory
{
    return [[SeafStorage.sharedObject.rootPath stringByAppendingPathComponent:@"upload-chunks"] stringByAppendingPathComponent:_runToken];
}

/// Why the session cannot go on with its record: the store failed, or another
/// execution owns the attempt now. Either way it stops; nothing is sent
/// without the record behind it (PR #564 review).
- (void)finishLostRecord:(BOOL)storeFailed
{
    Warning("Resumable upload %@: %@ attempt %@", _targetName,
            storeFailed ? @"the store could not write" : @"another execution owns", _record.attemptId);
    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:storeFailed ? @"store-failed" : @"lost-ownership" error:nil];
}

/// Persists the record; NO when it is not committed, the session has then ended.
- (BOOL)save
{
    _record.runToken = _runToken;
    BOOL storeFailed = NO;
    if ([_store saveRecord:_record storeFailed:&storeFailed]) return YES;
    [self finishLostRecord:storeFailed];
    return NO;
}

- (void)reportProgress:(long long)bytes
{
    if (_fileSize <= 0 || !self.progressHandler) return;
    float value = MIN(1.0f, MAX(0.0f, (float)((double)bytes / (double)_fileSize)));
    void (^handler)(float) = self.progressHandler;
    dispatch_async(dispatch_get_main_queue(), ^{ handler(value); });
}

- (void)startHeartbeat
{
    if (_heartbeat) return;
    _heartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
    dispatch_source_set_timer(_heartbeat, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kHeartbeatInterval * NSEC_PER_SEC)),
                              (uint64_t)(kHeartbeatInterval * NSEC_PER_SEC), NSEC_PER_SEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_heartbeat, ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_finished || !strongSelf->_record) return;
        BOOL storeFailed = NO;
        if (![strongSelf->_store heartbeatAttempt:strongSelf->_record.attemptId runToken:strongSelf->_runToken storeFailed:&storeFailed]) {
            [strongSelf->_currentTask cancel];
            [strongSelf finishLostRecord:storeFailed];
        }
    });
    dispatch_resume(_heartbeat);
}

- (void)stopHeartbeat
{
    if (_heartbeat) {
        dispatch_source_cancel(_heartbeat);
        _heartbeat = nil;
    }
}

- (NSError *)errorWithCode:(SeafResumableErrorCode)code status:(NSInteger)status message:(NSString *)message
{
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[NSLocalizedDescriptionKey] = message ?: @"Upload failed";
    if (status > 0) info[@"HTTPStatus"] = @(status);
    return [NSError errorWithDomain:SeafResumableErrorDomain code:code userInfo:info];
}

/// Deletes `name` in the record's own folder, and only when it is the record's
/// staging name or the server's auto-renamed form of it; anything else is
/// someone's file and is left alone (hardening plan §3.9).
- (void)deleteStagingOfRecord:(SeafResumableUploadRecord *)record name:(NSString *)name
{
    if (name.length == 0 || !record) return;
    if (![SeafResumableUploadPolicy isCommittedName:name forStagingName:record.stagingName]) {
        Warning("[ResumableUpload] not deleting %@: not the staging file of attempt %@", name, record.attemptId);
        return;
    }
    SeafConnection *conn = _connection;
    NSString *path = [record.parentDir stringByAppendingPathComponent:name];
    NSString *repoId = record.repoId;
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_deleteFileInRepo:repoId path:path completion:^(NSInteger status, NSError *error) {
            if (error && status != 404) Warning("Cannot delete staging file %@: %ld %@", path, (long)status, error);
        }];
    });
}

/// Abandons the current attempt, only while this execution still owns it. A
/// staging file that may exist is deleted now if possible; the sweeper retries
/// otherwise (plan §9). NO when the attempt is not this execution's any more
/// (or the store failed): the session has then ended, and the attempt and its
/// staging file are left to whoever owns it (PR #564 review).
- (BOOL)abandonRecord:(NSString *)reason
{
    BOOL storeFailed = NO;
    if ([self tryAbandonRecord:reason storeFailed:&storeFailed]) return YES;
    [self finishLostRecord:storeFailed];
    return NO;
}

/// The same without ending the session on a refusal; nothing changes then.
- (BOOL)tryAbandonRecord:(NSString *)reason storeFailed:(BOOL *)storeFailed
{
    if (!_record) return YES;
    if (![_store abandonAttempt:_record.attemptId reason:reason runToken:_runToken storeFailed:storeFailed]) return NO;
    if (_record.stagingCommitted) [self deleteStagingOfRecord:_record name:_record.committedName ?: _record.stagingName];
    if (_record.state == SeafResumableStateFinalPending) {
        // The final segment may still commit the staging name later (old servers): watch for it,
        // where the record put it (hardening plan §3.5).
        [_store addTombstoneForAccount:_record.account repoId:_record.repoId parentDir:_record.parentDir
                           stagingName:_record.stagingName checkUntil:[NSDate date].timeIntervalSince1970 + kTombstoneTTL];
    }
    _record.state = SeafResumableStateAbandoned;
    _abandonedAttemptId = _record.attemptId;
    _abandonedOffset = _record.confirmedOffset;
    return YES;
}

#pragma mark - Finishing

- (void)finishWithOutcome:(SeafResumableOutcome)outcome reason:(NSString *)reason error:(NSError *)error
{
    [self finishWithOutcome:outcome oid:nil reason:reason error:error];
}

- (void)finishWithOutcome:(SeafResumableOutcome)outcome oid:(NSString *)oid reason:(NSString *)reason error:(NSError *)error
{
    if (_finished) return;
    _finished = YES;
    [self stopHeartbeat];
    [_currentTask cancel];
    _currentTask = nil;
    [_verifier cancel];
    _verifier = nil;
    [[NSFileManager defaultManager] removeItemAtPath:[self chunksDirectory] error:nil];
    if (reason) _reason = reason;

    // Retryable and cancelled-by-the-system attempts stay, released, so the
    // next execution of this task picks them up at once.
    if (_record && _record.isActive && (outcome == SeafResumableOutcomeRetryable || outcome == SeafResumableOutcomeCancelled)) {
        [_store releaseAttempt:_record.attemptId runToken:_runToken];
    }

    static NSArray *names;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ names = @[@"success", @"fallback", @"retryable", @"terminal", @"cancelled"]; });
    Info("[ResumableUpload] task=%@ attempt=%@ entry=%@ size=%lld probe=%@ start=%lld resumed=%d end=%lld result=%@ reason=%@ published=%@",
         _taskId, _record.attemptId ?: _abandonedAttemptId ?: @"-", _entry, _fileSize, _probe, _startOffset, _startOffset > 0,
         _record ? _record.confirmedOffset : _abandonedOffset, names[outcome], _reason ?: @"-",
         outcome == SeafResumableOutcomeSuccess ? (_record.finalName ?: @"-") : @"-");

    SeafResumableCompletion completion = self.completion;
    self.completion = nil;
    NSString *serverDate = _serverDate;
    if (outcome == SeafResumableOutcomeRetryable && (!error || _retryAfter > 0)) {
        NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:@"The upload was interrupted" forKey:NSLocalizedDescriptionKey];
        if (_retryAfter > 0) info[SeafResumableRetryAfterKey] = @(_retryAfter);
        if (error) info[NSUnderlyingErrorKey] = error;
        error = [NSError errorWithDomain:SeafResumableErrorDomain code:SeafResumableErrorRetryable userInfo:info];
    }
    if (!error && outcome == SeafResumableOutcomeCancelled) {
        error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled
                                userInfo:@{NSLocalizedDescriptionKey: @"The upload task was cancelled."}];
    }
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(outcome, oid, serverDate, error); });
    }
}

- (void)finishFallback:(NSString *)reason
{
    // Not ours any more: no single-request upload next to the owner's.
    if (_record.isActive && ![self abandonRecord:reason]) return;
    [self finishWithOutcome:SeafResumableOutcomeFallback reason:reason error:nil];
}

- (void)finishTerminal:(NSInteger)status reason:(NSString *)reason
{
    if (_record.isActive && ![self abandonRecord:reason]) return;
    NSString *message = status == 443 ? @"Out of quota" : status == 442 ? @"File too large" : @"Upload failed";
    [self finishWithOutcome:SeafResumableOutcomeTerminal reason:reason
                      error:[self errorWithCode:SeafResumableErrorTerminal status:status message:message]];
}

- (void)finishCancelled
{
    BOOL byUser = self.userCancelled && self.userCancelled();
    if (byUser && _record.isActive) {
        // Removing tasks usually closes their attempts first (abandonTaskIds);
        // a refusal here then means it is done already, and the cancel stands.
        [self tryAbandonRecord:@"user-cancelled" storeFailed:NULL];
    }
    // Logged apart from a cancel by the system (network loss, suspension), which keeps the attempt.
    NSString *reason = byUser ? @"user-cancelled" : (_reason ?: _waitReason ?: @"cancelled");
    [self finishWithOutcome:SeafResumableOutcomeCancelled reason:reason error:nil];
}

#pragma mark - Cooldown, budgets (hardening plan §3.1, §3.4)

- (NSTimeInterval)cooldownLeft
{
    NSString *account = [self account];
    if (account.length == 0) return 0;
    return [_store throttledUntilForAccount:account streak:NULL] - [NSDate date].timeIntervalSince1970;
}

/// A 429, or the account's cooldown: the record stays as it is and the caller
/// waits out the cooldown.
- (void)finishThrottled:(NSString *)reason
{
    _retryAfter = MAX(ceil([self cooldownLeft]), 5);
    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:reason error:nil];
}

/// 429 and 401 end the execution and keep the record; YES when `status` was one of them.
- (BOOL)finishIfThrottledOrUnauthorized:(NSInteger)status reason:(NSString *)reason
{
    switch ([SeafResumableUploadPolicy statusClassForStatus:status]) {
        case SeafResumableStatusThrottled:
            [self finishThrottled:[reason stringByAppendingString:@"-429"]];
            return YES;
        case SeafResumableStatusUnauthorized:
            // The connection's login handling runs on the 401; the next execution resumes.
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:[reason stringByAppendingString:@"-401"] error:nil];
            return YES;
        default:
            return NO;
    }
}

- (NSString *)contentKey
{
    return [SeafResumableUploadPolicy contentKeyForFileSize:_fileSize lastModify:_lastModify chunkSize:SeafResumableChunkSize];
}

/// The server confirmedly did not keep a whole upload of this attempt: abandon it
/// and count it against the task's rebuild budget. The next whole-file attempt
/// waits (10 min, then 1 h); the third failure ends the task (hardening plan §3.1).
- (void)commitFailed:(NSString *)reason
{
    // A staging file this attempt may still have goes first; it is ours and unpublished.
    if (_record.stagingCommitted) [self deleteStagingOfRecord:_record name:_record.committedName ?: _record.stagingName];
    // Abandon, tombstone and count in one transaction, so a process that dies in
    // between cannot lose the count, and only while this execution owns the attempt.
    NSTimeInterval tombstone = _record.state == SeafResumableStateFinalPending
        ? [NSDate date].timeIntervalSince1970 + kTombstoneTTL : 0;
    _record.runToken = _runToken;
    NSInteger failures = [_store abandonFailedCommit:_record reason:reason tombstoneUntil:tombstone contentKey:[self contentKey]
                                               delay:^NSTimeInterval(NSInteger count) {
        return SeafScaled([SeafResumableUploadPolicy rebuildDelayAfterFailures:count]);
    }];
    _abandonedAttemptId = _record.attemptId;
    _abandonedOffset = _record.confirmedOffset;
    _record.state = SeafResumableStateAbandoned;
    _record = nil;
    _reason = reason;
    if (failures == 0) {
        // Another execution took the attempt over; it decides.
        [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"lost-ownership" error:nil];
        return;
    }
    if (failures < 0) {
        [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"store-failed" error:nil];
        return;
    }
    Warning("[ResumableUpload] %@: commit failed (%@), %ld of %ld", _targetName, reason, (long)failures,
            (long)[SeafResumableUploadPolicy maxRebuildFailures]);
    if (failures >= [SeafResumableUploadPolicy maxRebuildFailures]) {
        [self finishTerminal:0 reason:@"commit-budget-exhausted"];
        return;
    }
    _retryAfter = SeafScaled([SeafResumableUploadPolicy rebuildDelayAfterFailures:failures]);
    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:reason error:nil];
}

/// Ends the execution when the task's rebuild budget does not allow a new attempt
/// now (waiting: retryable with `retryAfter`; exhausted: terminal). NO when it does.
- (BOOL)finishForBudget
{
    NSTimeInterval nextAllowed = 0, wait = 0;
    NSInteger failures = [_store rebuildFailuresForTaskId:_taskId contentKey:[self contentKey] nextAllowedAt:&nextAllowed];
    switch ([SeafResumableUploadPolicy rebuildDecisionWithFailures:failures nextAllowedAt:nextAllowed
                                                               now:[NSDate date].timeIntervalSince1970 retryAfter:&wait]) {
        case SeafResumableRebuildExhausted:
            [self finishTerminal:0 reason:@"commit-budget-exhausted"];
            return YES;
        case SeafResumableRebuildWait:
            _retryAfter = MAX(ceil(wait), 1);
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"rebuild-wait" error:nil];
            return YES;
        case SeafResumableRebuildAllowed:
            return NO;
    }
    return NO;
}

/// The source file's size on disk is no longer the size this execution was
/// given: the file changed under it. Sending on with the old size would publish
/// a cut file, and a new attempt would take the old size too, so the execution
/// ends (retryable, record kept); the caller reads the file's size again and the
/// next execution checks the record against it (hardening review, P1). YES when
/// it ended the execution.
- (BOOL)sourceSizeChanged
{
    if (_finishOnly) return NO;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:_localPath error:nil];
    if (!attrs || (long long)attrs.fileSize == _fileSize) return NO;
    Warning("[ResumableUpload] %@: source is %lld bytes now, this execution was given %lld",
            _targetName, (long long)attrs.fileSize, _fileSize);
    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"source-changed" error:nil];
    return YES;
}

/// Wait before the next poll of a final-segment confirmation: 10, 20, 40, then 60 s.
- (NSTimeInterval)nextFinalPoll
{
    return [SeafResumableUploadPolicy finalPollIntervalAfter:_finalPolls++];
}

- (void)failTransient:(NSString *)reason then:(void (^)(void))retry
{
    _failures += 1;
    _waitReason = reason;
    if (_failures > kMaxConsecutiveFailures) {
        [self finishWithOutcome:SeafResumableOutcomeRetryable reason:reason error:nil];
        return;
    }
    static const NSTimeInterval delays[] = {2, 5, 10};
    [self after:delays[MIN(_failures, 3) - 1] do:retry];
}

#pragma mark - Recovery (plan §6.1)

- (void)recover
{
    if ([self stopped]) return;
    if (_finishOnly) {
        [self recoverToFinish];
        return;
    }
    SeafResumableUploadRecord *existing = [_store recordForTaskId:_taskId];
    if (!existing) {
        [self startNewAttempt];
        return;
    }
    if (existing.state == SeafResumableStateDone) {
        [self checkReceipt:existing];
        return;
    }
    // Another execution may move the attempt on and let it go between the read
    // above and the claim: only what the claim itself found is gone on from
    // (PR #564 review).
    SeafResumableUploadRecord *current = nil;
    SeafResumableClaim claim = [_store claimAttempt:existing.attemptId runToken:_runToken current:&current];
    if (claim == SeafResumableClaimBusy) {
        [self waitForOtherExecution];
        return;
    }
    if (claim != SeafResumableClaimGranted) {
        // Published in that gap: its receipt, not a second upload.
        if (current.state == SeafResumableStateDone) {
            [self checkReceipt:current];
            return;
        }
        [self startNewAttempt];
        return;
    }
    [self continueRecord:current];
}

/// The sweeper's attempt: finish it if it got far enough, otherwise leave it.
- (void)recoverToFinish
{
    SeafResumableUploadRecord *existing = [_store recordWithAttemptId:_finishAttemptId];
    if (!existing.isActive || existing.state == SeafResumableStateUploading) {
        [self finishWithOutcome:SeafResumableOutcomeFallback reason:@"sweep-nothing" error:nil];
        return;
    }
    SeafResumableUploadRecord *current = nil;
    SeafResumableClaim claim = [_store claimAttempt:existing.attemptId runToken:_runToken current:&current];
    if (claim != SeafResumableClaimGranted) {
        [self finishWithOutcome:SeafResumableOutcomeFallback reason:claim == SeafResumableClaimBusy ? @"busy" : @"sweep-nothing" error:nil];
        return;
    }
    // Judged again on what the claim found: the task itself may have come back
    // and taken it back to uploading in the meantime.
    if (current.state == SeafResumableStateUploading) {
        [_store releaseAttempt:current.attemptId runToken:_runToken];
        [self finishWithOutcome:SeafResumableOutcomeFallback reason:@"sweep-nothing" error:nil];
        return;
    }
    [self continueRecord:current];
}

- (void)continueRecord:(SeafResumableUploadRecord *)existing
{
    _record = [existing copy];
    _record.runToken = _runToken;
    _waitReason = nil;
    [self startHeartbeat];
    // The sweeper's session has no source; it goes by the record alone.
    if (!_finishOnly) {
        NSString *why = nil;
        SeafResumableContentMatch match = [self matchRecord:_record reason:&why];
        if (match == SeafResumableContentUnknown) {
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:why error:nil];
            return;
        }
        if (match == SeafResumableContentDifferent) {
            [self supersedeRecord:why];
            return;
        }
        if (![self save]) return;   // stores a new file identity
    }
    // Past the segments nothing is queried, so the start offset is what the record confirmed.
    if (_record.state != SeafResumableStateUploading && _startOffset < 0) _startOffset = _record.confirmedOffset;
    switch (_record.state) {
        case SeafResumableStateFinalPending:
            [self confirmFinal];
            break;
        case SeafResumableStateCommitted:
            [self verifyCommitted];
            break;
        case SeafResumableStateRenamePending:
            [self confirmRename];
            break;
        default:
            [self resumeUploading];
            break;
    }
}

- (void)waitForOtherExecution
{
    if (!_busySince) _busySince = [NSDate date];
    if (-[_busySince timeIntervalSinceNow] > SeafScaled(kBusyWaitLimit)) {
        [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"busy" error:nil];
        return;
    }
    _waitReason = @"busy";
    [self after:kBusyWaitInterval do:^{ [self recover]; }];
}

/// The record against this execution's source and target (hardening plan §3.5).
/// On `same` the record carries the file's identity now.
- (SeafResumableContentMatch)matchRecord:(SeafResumableUploadRecord *)r reason:(NSString **)reason
{
    BOOL sameTarget = [r.repoId isEqualToString:_repoId] && [r.parentDir isEqualToString:_parentDir]
        && [[SeafResumableUploadPolicy normalizedName:r.targetName] isEqualToString:_targetName] && r.overwrite == _overwrite;
    if (!sameTarget) {
        if (reason) *reason = @"target-changed";
        return SeafResumableContentDifferent;
    }
    NSString *identity = nil;
    SeafResumableContentMatch match = [SeafChunkRequestBuilder compareFileAtPath:_localPath fileSize:_fileSize lastModify:_lastModify
                                                                       toRecord:r reason:reason identity:&identity];
    if (match == SeafResumableContentSame && identity) r.fileIdentity = identity;
    return match;
}

/// The local file or the target is no longer what the record was uploading: close
/// the record by its own state, then start over. Only this attempt's staging file
/// is ever deleted; a file it already published stays (hardening plan §3.5).
- (void)supersedeRecord:(NSString *)reason
{
    Info("[ResumableUpload] %@: attempt %@ (state %ld) superseded: %@", _targetName, _record.attemptId, (long)_record.state, reason);
    if (_record.state == SeafResumableStateRenamePending) {
        [self resolveSupersededRename:reason];
        return;
    }
    // uploading: nothing committed; final_pending: tombstone; committed: staging deleted.
    if (![self abandonRecord:reason]) return;
    _record = nil;
    _reason = reason;
    [self startNewAttempt];
}

/// A rename of the old content was sent and not confirmed. Find out without
/// renaming again: a staging file still there is deleted; a published one stays.
- (void)resolveSupersededRename:(NSString *)reason
{
    SeafConnection *conn = _connection;
    SeafResumableUploadRecord *r = _record;
    NSString *stagingPath = [r.parentDir stringByAppendingPathComponent:r.committedName ?: r.stagingName];
    void (^close)(NSString *) = ^(NSString *why) {
        if (![self abandonRecord:why]) return;
        self->_record = nil;
        self->_reason = reason;
        [self startNewAttempt];
    };
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_fileInfoInRepo:r.repoId path:stagingPath completion:^(NSInteger status, NSDictionary *info, NSError *error) {
            [self onQueue:^{
                if (status == 200) {
                    close(reason);   // not renamed: stagingCommitted makes abandonRecord delete it
                    return;
                }
                if (status != 404) {
                    if ([SeafResumableUploadPolicy isCancellationError:error]) { [self finishCancelled]; return; }
                    if ([self finishIfThrottledOrUnauthorized:status reason:@"rename-resolve"]) return;
                    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"rename-resolve-failed" error:error];
                    return;
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    [conn resumable_listDirInRepo:r.repoId path:r.parentDir completion:^(NSInteger listStatus, NSArray<NSDictionary *> *entries, NSError *listError) {
                        [self onQueue:^{
                            if (!entries) {
                                if ([self finishIfThrottledOrUnauthorized:listStatus reason:@"rename-resolve"]) return;
                                [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"rename-resolve-failed" error:listError];
                                return;
                            }
                            NSString *published = nil;
                            SeafResumableRenameResolution res = [SeafResumableUploadPolicy resolveRenameWithStagingExists:NO listing:entries
                                                                                                               snapshot:r.renameSnapshot
                                                                                                             targetName:r.targetName
                                                                                                                    oid:r.oid ?: @""
                                                                                                          publishedName:&published];
                            // The staging name is gone either way; a published copy is left as it is.
                            self->_record.stagingCommitted = NO;
                            if (res == SeafResumableRenamePublished) {
                                Info("[ResumableUpload] %@: the old content was published as %@ and stays (superseded-published)",
                                     self->_targetName, published);
                                close(@"superseded-published");
                            } else {
                                close(reason);
                            }
                        }];
                    }];
                });
            }];
        }];
    });
}

/// A done record of this task: answer success when the published file is still ours (plan §6.6).
- (void)checkReceipt:(SeafResumableUploadRecord *)receipt
{
    // The whole content and the target must match, not just the first segment (hardening plan §3.5).
    NSString *why = nil;
    SeafResumableContentMatch match = [self matchRecord:receipt reason:&why];
    if (match == SeafResumableContentUnknown) {
        [self finishWithOutcome:SeafResumableOutcomeRetryable reason:why error:nil];
        return;
    }
    if (match == SeafResumableContentDifferent || receipt.finalName.length == 0 || receipt.oid.length == 0) {
        // Only the receipt goes; the file it published stays.
        [_store deleteAttempt:receipt.attemptId];
        _reason = why;
        [self startNewAttempt];
        return;
    }
    NSString *path = [receipt.parentDir stringByAppendingPathComponent:receipt.finalName];
    SeafConnection *conn = _connection;
    NSString *repoId = _repoId;
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_fileInfoInRepo:repoId path:path completion:^(NSInteger status, NSDictionary *info, NSError *error) {
            [self onQueue:^{
                if (status == 200 && [info[@"obj_id"] isEqual:receipt.oid]) {
                    self->_record = [receipt copy];
                    self->_reason = @"receipt";
                    if (self->_startOffset < 0) self->_startOffset = receipt.confirmedOffset;
                    [self->_store clearRebuildBudgetForTaskId:self->_taskId];
                    [self reportProgress:self->_fileSize];
                    [self finishWithOutcome:SeafResumableOutcomeSuccess oid:receipt.oid reason:@"receipt" error:nil];
                } else if ([self finishIfThrottledOrUnauthorized:status reason:@"receipt-check"]) {
                    return;
                } else if ([SeafResumableUploadPolicy statusClassForStatus:status] == SeafResumableStatusTransient) {
                    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"receipt-check-failed" error:error];
                } else {
                    // Published file gone or changed since: upload again.
                    [self->_store deleteAttempt:receipt.attemptId];
                    [self startNewAttempt];
                }
            }];
        }];
    });
}

- (void)startNewAttempt
{
    if ([self stopped]) return;
    if (_finishOnly) {
        // Nothing to upload from: the attempt it had is over.
        [self finishFallback:_reason ?: @"no-source"];
        return;
    }
    // A content the server failed to commit waits, then gives up (hardening plan §3.1).
    if ([self finishForBudget]) return;
    // Counted when an attempt is actually inserted; waiting for another execution is free (hardening plan §3.3).
    if (_newAttempts > kMaxNewAttemptsPerRun) {
        [self finishFallback:_reason ?: @"too-many-attempts"];
        return;
    }
    if (!_overwrite || _targetChecked) {
        [self insertNewAttempt];
        return;
    }
    // Overwriting an existing file is not segmented in phase 1 (plan §3.4).
    SeafConnection *conn = _connection;
    NSString *path = [_parentDir stringByAppendingPathComponent:_targetName];
    NSString *repoId = _repoId;
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_fileInfoInRepo:repoId path:path completion:^(NSInteger status, NSDictionary *info, NSError *error) {
            [self onQueue:^{
                if (status == 404) {
                    // Checked again before the rename (prepareRename), so not while waiting.
                    self->_targetChecked = YES;
                    [self insertNewAttempt];
                } else if (status == 200) {
                    [self finishFallback:@"overwrite-existing"];
                } else if ([SeafResumableUploadPolicy isCancellationError:error]) {
                    [self finishCancelled];
                } else if ([self finishIfThrottledOrUnauthorized:status reason:@"target-check"]) {
                    return;
                } else if ([SeafResumableUploadPolicy statusClassForStatus:status] == SeafResumableStatusTransient) {
                    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"target-check-failed" error:error];
                } else {
                    [self finishFallback:@"target-check-failed"];
                }
            }];
        }];
    });
}

- (void)insertNewAttempt
{
    SeafResumableUploadRecord *r = [SeafResumableUploadRecord new];
    r.taskId = _taskId;
    r.account = [self account];
    r.repoId = _repoId;
    r.parentDir = _parentDir;
    r.targetName = _targetName;
    r.stagingName = [SeafResumableUploadPolicy stagingNameForTargetName:_targetName];
    r.overwrite = _overwrite;
    r.fileSize = _fileSize;
    r.lastModify = _lastModify;
    r.fileIdentity = [SeafChunkRequestBuilder fileIdentityAtPath:_localPath];
    r.chunkSize = SeafResumableChunkSize;
    r.entry = _entry;
    r.runToken = _runToken;

    // The source must still be what this execution was given (hardening review, P1).
    if ([self sourceSizeChanged]) return;
    NSArray<SeafResumableUploadRecord *> *replaced = nil;
    // The budget is checked again inside the insert's transaction: another
    // process may have counted a failure since startNewAttempt looked.
    SeafResumableClaim claim = [_store insertAttempt:r budgetKey:[self contentKey] replaced:&replaced];
    if (claim == SeafResumableClaimBusy) {
        [self waitForOtherExecution];
        return;
    }
    if (claim == SeafResumableClaimBudgetBlocked) {
        [self finishForBudget];
        return;
    }
    if (claim != SeafResumableClaimGranted) {
        [self finishFallback:@"store-failed"];
        return;
    }
    _newAttempts += 1;
    for (SeafResumableUploadRecord *old in replaced) {
        // Where the replaced attempt put it, not where this one goes.
        if (old.stagingCommitted) [self deleteStagingOfRecord:old name:old.committedName ?: old.stagingName];
    }
    _record = r;
    _failures = 0;
    _waitReason = nil;
    [self startHeartbeat];
    [self reportProgress:0];
    [self uploadLoop];
}

/// The confirmed segments were checked against the local file in -continueRecord: (plan D8).
- (void)resumeUploading
{
    // Show the confirmed part straight away instead of starting from 0 (plan §6.2).
    [self reportProgress:_record.confirmedOffset];
    [self uploadLoop];
}

#pragma mark - Segments (plan §6.2)

- (void)uploadLoop
{
    if ([self stopped]) return;
    if (_finishOnly) {
        [self finishFallback:@"no-source"];
        return;
    }
    if (!_uploadURL) {
        [self fetchUploadLinkThen:^{ [self uploadLoop]; }];
        return;
    }
    [self queryOffsetThen:^(SeafResumableProbeResult *probe) {
        [self handleProbe:probe];
    }];
}

- (void)fetchUploadLinkThen:(void (^)(void))next
{
    SeafConnection *conn = _connection;
    NSString *repoId = _repoId;
    NSString *dir = _parentDir;
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_uploadLinkInRepo:repoId parentDir:dir completion:^(NSString *url, NSInteger status, NSError *error) {
            [self onQueue:^{
                if (url) {
                    self->_uploadURL = url;
                    next();
                } else if ([SeafResumableUploadPolicy isCancellationError:error]) {
                    [self finishCancelled];
                } else if ([self finishIfThrottledOrUnauthorized:status reason:@"upload-link"]) {
                    return;
                } else if ([SeafResumableUploadPolicy statusClassForStatus:status] == SeafResumableStatusTransient) {
                    [self failTransient:@"upload-link" then:next];
                } else if (status == 403 || status == 404) {
                    [self finishTerminal:status reason:@"upload-link"];
                } else {
                    [self finishFallback:@"upload-link"];
                }
            }];
        }];
    });
}

- (void)queryOffsetThen:(void (^)(SeafResumableProbeResult *probe))next
{
    SeafConnection *conn = _connection;
    NSString *repoId = _repoId;
    NSString *dir = _parentDir;
    NSString *name = _record.stagingName;
    NSString *lastModify = _lastModify;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURLSessionDataTask *task = [conn resumable_uploadedBytesInRepo:repoId parentDir:dir fileName:name lastModify:lastModify
                                                              completion:^(NSInteger status, NSString *acceptRanges, id body, NSError *error) {
            SeafResumableProbeResult *probe = [SeafResumableUploadPolicy interpretProbeWithStatus:status acceptRanges:acceptRanges
                                                                                             body:body error:error];
            [self onQueue:^{ next(probe); }];
        }];
        [self track:task];
    });
}

- (void)handleProbe:(SeafResumableProbeResult *)probe
{
    if ([self stopped]) return;
    switch (probe.kind) {
        case SeafResumableProbeCancelled:
            [self finishCancelled];
            return;
        case SeafResumableProbeTransient: {
            _probe = @"transient";
            [self failTransient:@"query" then:^{ [self uploadLoop]; }];
            return;
        }
        case SeafResumableProbeTerminal:
            _probe = @"terminal";
            [self finishTerminal:404 reason:@"query-404"];
            return;
        case SeafResumableProbeUnsupported:
            // Not marked for the account: a proxy's own page on a real 404
            // must not turn segmenting off for a day (PR #564 review).
            _probe = @"no-route";
            [self finishFallback:@"query-404-no-route"];
            return;
        case SeafResumableProbeInvalid:
            _probe = @"invalid";
            [self finishFallback:@"invalid-response"];
            return;
        case SeafResumableProbeNotEnabled:
            _probe = @"not-enabled";
            [_store markNotEnabledForAccount:[self account]];
            [self finishFallback:@"not-enabled"];
            return;
        case SeafResumableProbeThrottled:
            [self finishThrottled:@"query-429"];
            return;
        case SeafResumableProbeUnauthorized:
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"query-401" error:nil];
            return;
        case SeafResumableProbeSupported:
            _probe = @"supported";
            break;
    }

    long long q = probe.uploadedBytes;
    NSString *localInflight = nil;
    if (_record.inflightEnd > _record.confirmedOffset && q == _record.inflightEnd) {
        localInflight = [SeafChunkRequestBuilder sha1OfFileAtPath:_localPath start:_record.confirmedOffset
                                                           length:_record.inflightEnd - _record.confirmedOffset];
    }
    SeafResumableAlignment alignment = [SeafResumableUploadPolicy alignServerOffset:q
                                                                    confirmedOffset:_record.confirmedOffset
                                                                        inflightEnd:_record.inflightEnd
                                                                       inflightHash:_record.inflightHash
                                                                  localInflightHash:localInflight
                                                                           fileSize:_fileSize
                                                                       finalPending:_record.state == SeafResumableStateFinalPending];
    switch (alignment) {
        case SeafResumableAlignContinue:
            break;
        case SeafResumableAlignAdvanceInflight:
            _record.chunkHashes = [_record.chunkHashes arrayByAddingObject:_record.inflightHash];
            _record.confirmedOffset = _record.inflightEnd;
            _record.inflightEnd = 0;
            _record.inflightHash = nil;
            if (![self save]) return;
            break;
        case SeafResumableAlignContentChanged:
            if (![self abandonRecord:@"in-flight-changed"]) return;
            _record = nil;
            _reason = @"in-flight-changed";
            [self startNewAttempt];
            return;
        case SeafResumableAlignCommitting:
            [self confirmFinal];
            return;
        case SeafResumableAlignUntrusted: {
            // An execution that lost the attempt counts nothing against the account.
            if (![self abandonRecord:@"offset-regression"]) return;
            NSInteger count = [_store noteOffsetRegressionForAccount:[self account]];
            if (count >= 2) [_store disableForAccount:[self account] forSeconds:24 * 3600 reason:@"offset-regression"];
            _record = nil;
            _reason = @"offset-regression";
            if (count >= 2) {
                [self finishFallback:@"offset-regression"];
            } else {
                [self startNewAttempt];
            }
            return;
        }
    }
    if (_startOffset < 0) _startOffset = _record.confirmedOffset;
    [self reportProgress:_record.confirmedOffset];
    [self sendNextSegment];
}

- (void)sendNextSegment
{
    if ([self stopped]) return;
    // Before anything is written as in flight: a segment that will not go out is not recorded (hardening plan §3.4).
    if ([self cooldownLeft] > 0) {
        [self finishThrottled:@"cooldown"];
        return;
    }
    // The source may change while it is being sent: one stat per segment (hardening plan §3.8).
    if ([self sourceSizeChanged]) return;
    if (![[SeafChunkRequestBuilder fileIdentityAtPath:_localPath] isEqualToString:_record.fileIdentity]) {
        NSString *why = nil;
        SeafResumableContentMatch match = [self matchRecord:_record reason:&why];
        if (match == SeafResumableContentUnknown) {
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:why error:nil];
            return;
        }
        if (match == SeafResumableContentDifferent) {
            if (![self abandonRecord:why]) return;
            _record = nil;
            _reason = why;
            [self startNewAttempt];
            return;
        }
        if (![self save]) return;
    }
    long long start = _record.confirmedOffset;
    long long end = [SeafResumableUploadPolicy segmentEndForStart:start fileSize:_fileSize chunkSize:_record.chunkSize];
    BOOL isLast = end == _fileSize - 1;
    NSURL *url = [NSURL URLWithString:_uploadURL];
    NSError *buildError = nil;
    SeafChunkRequest *req = url ? [SeafChunkRequestBuilder buildRequestForURL:url filePath:_localPath start:start end:end
                                                                    fileSize:_fileSize stagingName:_record.stagingName
                                                                   parentDir:_parentDir lastModify:_lastModify
                                                                 isLastChunk:isLast outputDirectory:[self chunksDirectory]
                                                                       error:&buildError] : nil;
    if (!req) {
        Warning("Cannot build segment for %@: %@", _localPath, buildError);
        [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"source-unreadable" error:buildError];
        return;
    }
    if (isLast && !_record.probeWindows) {
        // Saved with the final segment so whoever finishes the attempt can spot-check
        // it without the source file (plan §6.4, §9).
        NSError *probeError = nil;
        NSArray<SeafProbeWindow *> *windows = [SeafChunkRequestBuilder probeWindowsForFileAtPath:_localPath fileSize:_fileSize
                                                                                       chunkSize:_record.chunkSize
                                                                                    windowLength:kProbeWindowLength error:&probeError];
        if (!windows) {
            [SeafChunkRequestBuilder removeBodyFile:req];
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"source-unreadable" error:probeError];
            return;
        }
        _record.probeWindows = windows;
    }
    _record.inflightEnd = end + 1;
    _record.inflightHash = req.segmentHash;
    if (isLast) {
        _record.state = SeafResumableStateFinalPending;
        _record.finalSentAt = [NSDate date].timeIntervalSince1970;
        _record.finalSends += 1;   // counted across executions (hardening plan §3.2)
    }
    if (![self save]) {
        [SeafChunkRequestBuilder removeBodyFile:req];
        return;
    }

    long long base = start;
    long long segLen = end - start + 1;
    SeafConnection *conn = _connection;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSURLSessionUploadTask *task = [conn resumable_uploadSegment:req.request fromFile:req.bodyFileURL progress:^(int64_t sent, int64_t total) {
            typeof(self) strongSelf = weakSelf;
            if (!strongSelf || total <= 0) return;
            [strongSelf reportProgress:base + (long long)((double)segLen * (double)sent / (double)total)];
        } completion:^(NSHTTPURLResponse *response, id body, NSError *error) {
            [SeafChunkRequestBuilder removeBodyFile:req];
            NSString *text = [SeafResumableUploadPolicy bodyStringFromResponseObject:body error:error];
            NSString *date = [response valueForHTTPHeaderField:@"Date"];
            [self onQueue:^{
                if (date) self->_serverDate = date;
                SeafResumableChunkResult *result = [SeafResumableUploadPolicy classifyChunkResponseWithStatus:response.statusCode
                                                                                                          body:error ? nil : body
                                                                                                    bodyString:text error:error
                                                                                                        isLast:isLast fileSize:self->_fileSize
                                                                                                   stagingName:self->_record.stagingName];
#if DEBUG
                if (isLast && [self faultAfterFinalSegment:result]) return;
                if (isLast && result.outcome == SeafResumableChunkCommitted && [SeafResumableFaults isOn:@"commit-fails"]) {
                    // The server's commit failed and its temporary file is gone.
                    [self deleteStagingOfRecord:self->_record name:result.committedName];
                    result = [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkUncertain status:500];
                }
#endif
                [self handleSegment:req result:result];
            }];
        }];
        [self track:task];
    });
}

#if DEBUG
/// Fault `tail-swap`: the final segment went out and the execution ends before
/// its answer counts, while the source changes in its last 4 KiB only. YES when
/// it fired.
- (BOOL)faultAfterFinalSegment:(SeafResumableChunkResult *)result
{
    if (![SeafResumableFaults consume:@"tail-swap"]) return NO;
    NSUInteger len = (NSUInteger)MIN(4096LL, _fileSize);
    SeafFaultRewriteSource(_localPath, _fileSize - (long long)len, len, NO);
    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"fault-tail-swap" error:nil];
    return YES;
}

/// Fault `drop-last-hash`: a record written by the old confirm path, without the final segment's hash.
- (void)faultDropLastHash
{
    long long segments = [SeafResumableUploadPolicy segmentCountForFileSize:_fileSize chunkSize:_record.chunkSize];
    if ([SeafResumableFaults isOn:@"drop-last-hash"] && (long long)_record.chunkHashes.count == segments && segments > 0) {
        _record.chunkHashes = [_record.chunkHashes subarrayWithRange:NSMakeRange(0, _record.chunkHashes.count - 1)];
        NSLog(@"[ResumableUpload] fault drop-last-hash fired");
    }
}
#endif

- (void)handleSegment:(SeafChunkRequest *)req result:(SeafResumableChunkResult *)result
{
    if (_finished) return;
    switch (result.outcome) {
        case SeafResumableChunkCancelled:
            [self finishCancelled];
            return;
        case SeafResumableChunkAccepted:
            _record.chunkHashes = [_record.chunkHashes arrayByAddingObject:req.segmentHash];
            _record.confirmedOffset = req.end + 1;
            _record.inflightEnd = 0;
            _record.inflightHash = nil;
            if (![self save]) return;
            _failures = 0;
#if DEBUG
            if ((NSInteger)_record.chunkHashes.count == [SeafResumableFaults intValue:@"mutate-after" fallback:-1]
                && [SeafResumableFaults consume:@"mutate-after"]) {
                // Inside the first segment, which the server already has.
                SeafFaultRewriteSource(_localPath, _record.chunkSize / 2, 4096, YES);
            }
            if ((NSInteger)_record.chunkHashes.count == [SeafResumableFaults intValue:@"grow-after" fallback:-1]
                && [SeafResumableFaults consume:@"grow-after"]) {
                // The source grows at its end while it is being sent.
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:_localPath];
                [fh seekToEndOfFile];
                [fh writeData:[@"GROWN-8B" dataUsingEncoding:NSUTF8StringEncoding]];
                [fh closeFile];
                NSLog(@"[ResumableUpload] fault grow-after appended 8 bytes to %@", _localPath.lastPathComponent);
            }
            if (_record.chunkHashes.count == 1 && [SeafResumableFaults intValue:@"hold" fallback:0] > 0) {
                NSInteger seconds = [SeafResumableFaults intValue:@"hold" fallback:0];
                if ([SeafResumableFaults consume:@"hold"]) {
                    [self after:seconds do:^{ [self uploadLoop]; }];
                    return;
                }
            }
#endif
            [self uploadLoop];
            return;
        case SeafResumableChunkCommitted:
            _record.chunkHashes = [_record.chunkHashes arrayByAddingObject:req.segmentHash];
            _record.confirmedOffset = _fileSize;
            _record.inflightEnd = 0;
            _record.inflightHash = nil;
            _record.committedName = result.committedName;
            _record.oid = result.committedId;
            _record.stagingCommitted = YES;
            _record.state = SeafResumableStateCommitted;
#if DEBUG
            [self faultDropLastHash];
#endif
            if (![self save]) return;
            _failures = 0;
            [self verifyCommitted];
            return;
        case SeafResumableChunkHeaderIgnored:
            [self headerIgnored:result.committedName ?: _record.stagingName];
            return;
        case SeafResumableChunkUncertainMiddle:
            [self checkUncertainMiddle];
            return;
        case SeafResumableChunkOffsetMismatch: {
            [self revertFinalPendingIfNeeded];
            [self failTransient:@"offset-mismatch" then:^{ [self uploadLoop]; }];
            return;
        }
        case SeafResumableChunkTokenExpired: {
            [self revertFinalPendingIfNeeded];
            _uploadURL = nil;
            [self failTransient:@"token-expired" then:^{ [self uploadLoop]; }];
            return;
        }
        case SeafResumableChunkTerminal:
            [self finishTerminal:result.status reason:[NSString stringWithFormat:@"http-%ld", (long)result.status]];
            return;
        case SeafResumableChunkFallback:
            [self finishFallback:[NSString stringWithFormat:@"http-%ld", (long)result.status]];
            return;
        case SeafResumableChunkTransient: {
            [self failTransient:@"segment" then:^{ [self uploadLoop]; }];
            return;
        }
        case SeafResumableChunkUncertain:
            _finalConfirmSince = nil;
            [self confirmFinal];
            return;
        case SeafResumableChunkThrottled:
            // A rate limiter answers before the request reaches the server: a
            // final segment stays pending, to be confirmed after the cooldown,
            // and the send is not counted (hardening plan §3.2, §3.4).
            if (req.isLastChunk && _record.finalSends > 0) {
                _record.finalSends -= 1;
                if (![self save]) return;
            }
            [self finishThrottled:@"segment-429"];
            return;
        case SeafResumableChunkUnauthorized:
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"segment-401" error:nil];
            return;
    }
}

/// The server took a segment for a whole file: only a staging-named file is affected.
- (void)headerIgnored:(NSString *)committedName
{
    [self deleteStagingOfRecord:_record name:committedName];
    [_store disableForAccount:[self account] serverVersion:_connection.serverVersion reason:@"header-ignored"];
    [self finishFallback:@"header-ignored"];
}

/// An intermediate segment got a 2xx that proves nothing. If the server took it
/// for a whole file, the staging name exists now; otherwise the next query lines
/// the offsets up again (hardening plan §3.9).
- (void)checkUncertainMiddle
{
    SeafConnection *conn = _connection;
    NSString *repoId = _record.repoId;
    NSString *path = [_record.parentDir stringByAppendingPathComponent:_record.stagingName];
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_fileInfoInRepo:repoId path:path completion:^(NSInteger status, NSDictionary *info, NSError *error) {
            [self onQueue:^{
                if (status == 200) {
                    NSString *name = [info[@"obj_name"] isKindOfClass:[NSString class]] ? info[@"obj_name"] : self->_record.stagingName;
                    [self headerIgnored:name];
                    return;
                }
                if ([SeafResumableUploadPolicy isCancellationError:error]) { [self finishCancelled]; return; }
                if ([self finishIfThrottledOrUnauthorized:status reason:@"segment-check"]) return;
                [self failTransient:@"segment-uncertain" then:^{ [self uploadLoop]; }];
            }];
        }];
    });
}

/// A 4xx on the final segment means it was not committed (plan §6.3).
- (void)revertFinalPendingIfNeeded
{
    if (_record.state == SeafResumableStateFinalPending) {
        _record.state = SeafResumableStateUploading;
        [self save];
    }
}

#pragma mark - Final segment confirmation (plan §6.3)

- (void)confirmFinal
{
    if ([self stopped]) return;
    if (!_finalConfirmSince) {
        _finalConfirmSince = [NSDate date];
        _finalPolls = 0;
        NSTimeInterval sinceSent = [NSDate date].timeIntervalSince1970 - _record.finalSentAt;
        NSTimeInterval wait = MAX(0, SeafScaled(kFinalFirstWait) - sinceSent);
        if (wait > 0) {
            [self after:wait do:^{ [self confirmFinalStep:NO]; }];
            return;
        }
    }
    [self confirmFinalStep:NO];
}

- (void)confirmFinalStep:(BOOL)recheck
{
    if ([self stopped]) return;
    if (-[_finalConfirmSince timeIntervalSinceNow] > SeafScaled(kFinalConfirmLimit)) {
        [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"final-unconfirmed" error:nil];
        return;
    }
    NSString *path = [_parentDir stringByAppendingPathComponent:_record.stagingName];
    SeafConnection *conn = _connection;
    NSString *repoId = _repoId;
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_fileInfoInRepo:repoId path:path completion:^(NSInteger status, NSDictionary *info, NSError *error) {
            [self onQueue:^{ [self confirmFinalWithInfoStatus:status info:info error:error recheck:recheck]; }];
        }];
    });
}

- (void)confirmFinalWithInfoStatus:(NSInteger)status info:(NSDictionary *)info error:(NSError *)error recheck:(BOOL)recheck
{
    if ([self stopped]) return;
    if (status != 200 && status != 404) {
        if ([self finishIfThrottledOrUnauthorized:status reason:@"final-confirm"]) return;
        [self after:[self nextFinalPoll] do:^{ [self confirmFinalStep:recheck]; }];
        return;
    }
    BOOL exists = status == 200;
    long long size = [info[@"size"] respondsToSelector:@selector(longLongValue)] ? [info[@"size"] longLongValue] : -1;
    if (exists) {
        SeafResumableFinalResolution r = [SeafResumableUploadPolicy resolveFinalWithStagingExists:YES stagingSize:size serverOffset:0
                                                                                  confirmedOffset:_record.confirmedOffset
                                                                                         fileSize:_fileSize secondsSinceFinalSent:0];
        if (r == SeafResumableFinalCommitted) {
            [self markCommittedWithName:info[@"obj_name"] fileId:info[@"obj_id"]];
        } else {
            [self deleteStagingOfRecord:_record name:_record.stagingName];
            [self after:[self nextFinalPoll] do:^{ [self confirmFinalStep:recheck]; }];
        }
        return;
    }
    if (recheck) {
        // The request ended and nothing was committed (plan §6.3, q == 0).
        [self commitFailed:@"final-not-committed"];
        return;
    }
    [self queryOffsetThen:^(SeafResumableProbeResult *probe) {
        if (probe.kind == SeafResumableProbeCancelled) { [self finishCancelled]; return; }
        if (probe.kind == SeafResumableProbeTerminal) { [self finishTerminal:404 reason:@"query-404"]; return; }
        if (probe.kind == SeafResumableProbeThrottled) { [self finishThrottled:@"final-confirm-429"]; return; }
        if (probe.kind == SeafResumableProbeUnauthorized) {
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"final-confirm-401" error:nil];
            return;
        }
        // The route answered before the final segment: a 404 without seahub's
        // message now is no proof either way, so it is polled again.
        if (probe.kind == SeafResumableProbeTransient || probe.kind == SeafResumableProbeInvalid
            || probe.kind == SeafResumableProbeUnsupported) {
            [self after:[self nextFinalPoll] do:^{ [self confirmFinalStep:NO]; }];
            return;
        }
        // Supported or not enabled: only the offset matters here.
        NSTimeInterval elapsed = ([NSDate date].timeIntervalSince1970 - self->_record.finalSentAt) * SeafTimeScale();
        SeafResumableFinalResolution r = [SeafResumableUploadPolicy resolveFinalWithStagingExists:NO stagingSize:-1
                                                                                     serverOffset:probe.uploadedBytes
                                                                                  confirmedOffset:self->_record.confirmedOffset
                                                                                         fileSize:self->_fileSize
                                                                            secondsSinceFinalSent:elapsed];
        switch (r) {
            case SeafResumableFinalWait: {
                [self after:[self nextFinalPoll] do:^{ [self confirmFinalStep:NO]; }];
                break;
            }
            case SeafResumableFinalResend:
                if (self->_finishOnly) {
                    [self finishFallback:@"final-resend-no-source"];
                    break;
                }
                if (self->_record.finalSends >= SeafResumableMaxFinalSends) {
                    // Sent three times and confirmed again: the final segment does not get through.
                    [self commitFailed:@"final-resend-exhausted"];
                    break;
                }
                if (self->_finalResends >= 1) {
                    // One resend per execution; the record waits for the next one (hardening plan §3.2).
                    [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"final-resend-limit" error:nil];
                    break;
                }
                self->_finalResends += 1;
                self->_record.state = SeafResumableStateUploading;
                if (![self save]) return;
                self->_finalConfirmSince = nil;
                [self uploadLoop];
                break;
            case SeafResumableFinalRecheck:
                [self confirmFinalStep:YES];
                break;
            default:
                [self commitFailed:@"final-untrusted"];
                break;
        }
    }];
}

- (void)markCommittedWithName:(NSString *)name fileId:(NSString *)fileId
{
    // The final segment's hash was in flight; keep it so the digest covers the whole file (hardening plan §3.6).
    long long segments = [SeafResumableUploadPolicy segmentCountForFileSize:_fileSize chunkSize:_record.chunkSize];
    if (_record.inflightEnd == _fileSize && _record.inflightHash.length > 0 && (long long)_record.chunkHashes.count == segments - 1) {
        _record.chunkHashes = [_record.chunkHashes arrayByAddingObject:_record.inflightHash];
    }
    _record.committedName = [name isKindOfClass:[NSString class]] ? name : _record.stagingName;
    _record.oid = [fileId isKindOfClass:[NSString class]] ? fileId : nil;
    _record.confirmedOffset = _fileSize;
    _record.inflightEnd = 0;
    _record.inflightHash = nil;
    _record.stagingCommitted = YES;
    _record.state = SeafResumableStateCommitted;
#if DEBUG
    [self faultDropLastHash];
#endif
    if (![self save]) return;
    [self verifyCommitted];
}

#pragma mark - Spot-check (plan §6.4)

- (void)verifyCommitted
{
    if ([self stopped]) return;
    if (_record.verified) {
        [self prepareRename];
        return;
    }
    NSArray<SeafProbeWindow *> *windows = _record.probeWindows;
    if (!windows) {
        // Committed before the windows were saved: take them from the source now.
        NSError *error = nil;
        windows = [SeafChunkRequestBuilder probeWindowsForFileAtPath:_localPath fileSize:_fileSize
                                                           chunkSize:_record.chunkSize
                                                        windowLength:kProbeWindowLength error:&error];
        if (!windows) {
            // Unchecked, the staging file must not be published.
            if (![self abandonRecord:@"verify-no-source"]) return;
            [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"verify-no-source" error:error];
            return;
        }
        _record.probeWindows = windows;
        if (![self save]) return;
    }
    NSString *path = [_parentDir stringByAppendingPathComponent:_record.committedName ?: _record.stagingName];
    SeafResumableUploadVerifier *verifier = [[SeafResumableUploadVerifier alloc] initWithConnection:_connection repoId:_repoId
                                                                                              path:path windows:windows];
    _verifier = verifier;
    [verifier startOnQueue:_queue completion:^(SeafResumableVerifyResult result, NSError *error) {
        if (self->_verifier != verifier) return;
        self->_verifier = nil;
        if (self->_finished) return;
        switch (result) {
            case SeafResumableVerifyPassed:
                [self verificationPassed];
                break;
            case SeafResumableVerifyMismatch:
                [self rejectStaging:@"holes"];
                break;
            case SeafResumableVerifyRangeUnsupported:
                [self rejectStaging:@"range-unsupported"];
                break;
            case SeafResumableVerifyGone:
                // The staging file vanished: nothing to publish.
                self->_record.stagingCommitted = NO;
                [self commitFailed:@"staging-gone"];
                break;
            case SeafResumableVerifyThrottled:
                [self finishThrottled:@"verify-429"];
                break;
            case SeafResumableVerifyCancelled:
                [self finishCancelled];
                break;
            case SeafResumableVerifyTransient:
                [self failTransient:@"verify-read" then:^{ [self verifyCommitted]; }];
                break;
        }
    }];
}

- (void)rejectStaging:(NSString *)reason
{
    Warning("Resumable upload %@: staging file rejected (%@)", _targetName, reason);
    [_store disableForAccount:[self account] serverVersion:_connection.serverVersion reason:reason];
    [self finishFallback:reason];
}

- (void)verificationPassed
{
    _record.verified = YES;
    if (![self save]) return;
    _failures = 0;
    [self prepareRename];
}

#pragma mark - Rename (plan §6.5)

- (void)prepareRename
{
    if ([self stopped]) return;
    SeafConnection *conn = _connection;
    NSString *repoId = _repoId;
    NSString *dir = _parentDir;
    void (^listAndRename)(void) = ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [conn resumable_listDirInRepo:repoId path:dir completion:^(NSInteger status, NSArray<NSDictionary *> *entries, NSError *error) {
                [self onQueue:^{
                    if (!entries) {
                        if ([SeafResumableUploadPolicy isCancellationError:error]) { [self finishCancelled]; return; }
                        if ([self finishIfThrottledOrUnauthorized:status reason:@"list-dir"]) return;
                        [self failTransient:@"list-dir" then:^{ [self prepareRename]; }];
                        return;
                    }
                    self->_record.renameSnapshot = [SeafResumableUploadPolicy renameSnapshotFromListing:entries targetName:self->_targetName];
                    self->_record.state = SeafResumableStateRenamePending;
                    if (![self save]) return;
                    [self sendRename];
                }];
            }];
        });
    };
    if (!_overwrite) {
        listAndRename();
        return;
    }
    NSString *targetPath = [_parentDir stringByAppendingPathComponent:_targetName];
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_fileInfoInRepo:repoId path:targetPath completion:^(NSInteger status, NSDictionary *info, NSError *error) {
            [self onQueue:^{
                if (status == 404) {
                    listAndRename();
                } else if (status == 200) {
                    // Someone created the target meanwhile; it cannot be replaced atomically (plan §6.5).
                    [self finishFallback:@"target-appeared"];
                } else if ([SeafResumableUploadPolicy isCancellationError:error]) {
                    [self finishCancelled];
                } else if ([self finishIfThrottledOrUnauthorized:status reason:@"target-check"]) {
                    return;
                } else {
                    [self failTransient:@"target-check" then:^{ [self prepareRename]; }];
                }
            }];
        }];
    });
}

- (void)sendRename
{
    if ([self stopped]) return;
#if DEBUG
    if ([SeafResumableFaults consume:@"pre-rename-collide"]) {
        // Someone creates the target between the check and the rename.
        SeafConnection *conn = _connection;
        NSString *repoId = _repoId;
        NSString *targetPath = [_parentDir stringByAppendingPathComponent:_targetName];
        dispatch_async(dispatch_get_main_queue(), ^{
            [conn resumable_debugCreateEmptyFileInRepo:repoId path:targetPath completion:^(NSInteger status) {
                NSLog(@"[ResumableUpload] fault pre-rename-collide created %@ (%ld)", targetPath, (long)status);
                [self onQueue:^{ [self sendRename]; }];
            }];
        });
        return;
    }
#endif
    NSString *stagingPath = [_parentDir stringByAppendingPathComponent:_record.committedName ?: _record.stagingName];
    SeafConnection *conn = _connection;
    NSString *repoId = _repoId;
    NSString *target = _targetName;
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_renameFileInRepo:repoId path:stagingPath newName:target completion:^(NSInteger status, NSDictionary *info, NSError *error) {
            [self onQueue:^{
                if ([SeafResumableUploadPolicy isCancellationError:error]) { [self finishCancelled]; return; }
                if (status >= 200 && status < 300 && [info[@"obj_name"] isKindOfClass:[NSString class]]) {
                    NSString *fileId = [info[@"obj_id"] isKindOfClass:[NSString class]] ? info[@"obj_id"] : nil;
                    if (fileId.length > 0 && self->_record.oid.length > 0 && ![fileId isEqualToString:self->_record.oid]) {
                        [self confirmRename];
                        return;
                    }
                    [self publishedAs:info[@"obj_name"]];
                } else if ([self finishIfThrottledOrUnauthorized:status reason:@"rename"]) {
                    // Still rename_pending: the next execution confirms before renaming again.
                    return;
                } else if (status >= 400 && status < 500 && status != 408) {
                    [self finishFallback:[NSString stringWithFormat:@"rename-%ld", (long)status]];
                } else {
                    // No answer, 5xx or 408 (a proxy may answer it after forwarding): it may have happened.
                    [self confirmRename];
                }
            }];
        }];
    });
}

- (void)confirmRename
{
    if ([self stopped]) return;
    NSString *stagingPath = [_parentDir stringByAppendingPathComponent:_record.committedName ?: _record.stagingName];
    SeafConnection *conn = _connection;
    NSString *repoId = _repoId;
    NSString *dir = _parentDir;
    dispatch_async(dispatch_get_main_queue(), ^{
        [conn resumable_fileInfoInRepo:repoId path:stagingPath completion:^(NSInteger status, NSDictionary *info, NSError *error) {
            [self onQueue:^{
                if (status == 200) {
                    if (++self->_renameRetries > kMaxConsecutiveFailures) {
                        [self finishWithOutcome:SeafResumableOutcomeRetryable reason:@"rename-failed" error:nil];
                        return;
                    }
                    [self after:2 do:^{ [self prepareRename]; }];
                    return;
                }
                if (status != 404) {
                    if ([SeafResumableUploadPolicy isCancellationError:error]) { [self finishCancelled]; return; }
                    if ([self finishIfThrottledOrUnauthorized:status reason:@"rename-confirm"]) return;
                    [self failTransient:@"rename-confirm" then:^{ [self confirmRename]; }];
                    return;
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    [conn resumable_listDirInRepo:repoId path:dir completion:^(NSInteger listStatus, NSArray<NSDictionary *> *entries, NSError *listError) {
                        [self onQueue:^{
                            if (!entries) {
                                if ([self finishIfThrottledOrUnauthorized:listStatus reason:@"rename-confirm"]) return;
                                [self failTransient:@"rename-confirm" then:^{ [self confirmRename]; }];
                                return;
                            }
                            NSString *published = nil;
                            SeafResumableRenameResolution r = [SeafResumableUploadPolicy resolveRenameWithStagingExists:NO listing:entries
                                                                                                               snapshot:self->_record.renameSnapshot
                                                                                                             targetName:self->_targetName
                                                                                                                    oid:self->_record.oid ?: @""
                                                                                                          publishedName:&published];
                            if (r == SeafResumableRenamePublished) {
                                [self publishedAs:published];
                            } else {
                                // Staging file gone and no published copy: someone removed it.
                                self->_record.stagingCommitted = NO;
                                [self commitFailed:@"staging-gone"];
                            }
                        }];
                    }];
                });
            }];
        }];
    });
}

- (void)publishedAs:(NSString *)name
{
    if (_overwrite && ![name isEqualToString:_targetName]) {
        // Auto-renamed while the task wanted to overwrite: someone created the
        // target meanwhile. The copy is published now; deleting it by path after
        // checking its oid could still remove someone's newer edit, so it stays.
        // The single-request upload then overwrites the target as asked
        // (hardening plan §3.9).
        Warning("[ResumableUpload] %@: published as %@ (oid %@) because the target appeared; the copy stays (rename-collided-kept)",
                _targetName, name, _record.oid ?: @"-");
        _record.committedName = nil;
        _record.stagingCommitted = NO;
        [self finishFallback:@"rename-collided"];
        return;
    }
    _record.finalName = name;
    _record.state = SeafResumableStateDone;
    _record.stagingCommitted = NO;
    if (![self save]) return;
    [_store addTombstoneForAccount:[self account] repoId:_repoId parentDir:_parentDir
                       stagingName:_record.stagingName checkUntil:[NSDate date].timeIntervalSince1970 + kTombstoneTTL];
    [_store clearRebuildBudgetForTaskId:_taskId];
    [self reportProgress:_fileSize];
    [self finishWithOutcome:SeafResumableOutcomeSuccess oid:_record.oid reason:_reason error:nil];
}

@end
