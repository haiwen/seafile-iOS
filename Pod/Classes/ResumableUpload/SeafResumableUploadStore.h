//
//  SeafResumableUploadStore.h
//  Seafile
//
//  SQLite store for resumable upload attempts, shared by the app and its
//  extensions through the App Group container (plan §5.1). Every write runs
//  in a BEGIN IMMEDIATE transaction, so claims are exclusive across processes.
//

#import <Foundation/Foundation.h>
#import "SeafResumableUploadRecord.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SeafResumableClaim) {
    SeafResumableClaimGranted = 0,
    /// Another live execution owns the task or the target.
    SeafResumableClaimBusy,
    /// The record no longer exists or is no longer active.
    SeafResumableClaimGone,
    SeafResumableClaimFailed,
    /// The task's content may not start a new attempt yet, or any more (rebuild budget).
    SeafResumableClaimBudgetBlocked,
};

@interface SeafResumableUploadStore : NSObject

/// Heartbeats older than this make a record claimable by another execution.
@property (nonatomic) NSTimeInterval staleAfter;

/// Set in the main app only (nil in extensions): an id of this launch. Only one
/// main app process exists at a time, so an execution whose token names another
/// launch of the main app died with that process and is taken over at once,
/// without waiting for its heartbeat to go stale. Executions of extensions keep
/// the heartbeat rule: the app and an extension can run the same task at once.
@property (nonatomic, copy, nullable) NSString *mainAppLaunchId;

- (nullable instancetype)initWithPath:(NSString *)path;

/// Token for a new execution in this process; it carries `mainAppLaunchId` when set.
- (NSString *)makeRunToken;
/// YES when `runToken` belongs to an earlier launch of the main app, seen from the main app.
- (BOOL)isRunTokenOfEndedLaunch:(nullable NSString *)runToken;
/// YES while some execution still owns the record.
- (BOOL)isRecordLive:(SeafResumableUploadRecord *)record now:(NSTimeInterval)now;
/// Tokens of every execution that still owns an active attempt.
- (NSSet<NSString *> *)liveRunTokens;

#pragma mark Attempts

/// The active attempt of a task, else its newest done receipt, else nil.
- (nullable SeafResumableUploadRecord *)recordForTaskId:(NSString *)taskId;
- (nullable SeafResumableUploadRecord *)recordWithAttemptId:(NSString *)attemptId;

/// Inserts a new attempt owned by `record.runToken`. An active attempt of the
/// same task or target that nobody runs any more is abandoned first (it is
/// returned through `replaced` so the caller can clean its staging file).
- (SeafResumableClaim)insertAttempt:(SeafResumableUploadRecord *)record
                           replaced:(NSArray<SeafResumableUploadRecord *> * _Nullable * _Nullable)replaced;
/// Same, and in the same transaction the task's rebuild budget for `budgetKey`
/// must allow a new attempt; otherwise nothing is written and the result is
/// SeafResumableClaimBudgetBlocked (another process may have counted a failure
/// since the caller looked).
- (SeafResumableClaim)insertAttempt:(SeafResumableUploadRecord *)record
                          budgetKey:(nullable NSString *)budgetKey
                           replaced:(NSArray<SeafResumableUploadRecord *> * _Nullable * _Nullable)replaced;

/// Takes over an existing active attempt for `runToken` (same token, released, or stale).
- (SeafResumableClaim)claimAttempt:(NSString *)attemptId runToken:(NSString *)runToken;

/// The same, also giving the attempt as the claim found it, in the claim's own
/// transaction: the state to continue from on `granted` (carrying `runToken`),
/// and on `gone` what it became, e.g. done (nil once deleted). A record read
/// before the claim may already be behind (PR #564 review).
- (SeafResumableClaim)claimAttempt:(NSString *)attemptId
                          runToken:(NSString *)runToken
                           current:(SeafResumableUploadRecord * _Nullable * _Nullable)current;

/// Writes every mutable field, only while `record.runToken` still owns the attempt.
/// YES only once the write is committed. On NO, `storeFailed` tells a store that
/// could not write (YES) from an attempt owned by another execution now (NO);
/// either way the caller must not go on as if the record were saved (PR #564 review).
- (BOOL)saveRecord:(SeafResumableUploadRecord *)record;
- (BOOL)saveRecord:(SeafResumableUploadRecord *)record storeFailed:(nullable BOOL *)storeFailed;
- (BOOL)heartbeatAttempt:(NSString *)attemptId runToken:(NSString *)runToken;
- (BOOL)heartbeatAttempt:(NSString *)attemptId runToken:(NSString *)runToken storeFailed:(nullable BOOL *)storeFailed;
/// Gives up ownership without changing state, so the same task can resume at once.
- (void)releaseAttempt:(NSString *)attemptId runToken:(NSString *)runToken;
/// Abandons the attempt, only while `runToken` still owns it; `storeFailed` as for -saveRecord:.
/// An execution that lost the attempt leaves it to the one that has it now.
- (BOOL)abandonAttempt:(NSString *)attemptId
                reason:(nullable NSString *)reason
              runToken:(NSString *)runToken
           storeFailed:(nullable BOOL *)storeFailed;
/// The sweeper's abandon: the attempt is read and judged again in the same
/// transaction, and abandoned only if it still should be at `now` (nobody took
/// it, moved it on or touched it since the sweeper looked).
- (BOOL)abandonAttemptIfStillAbandonable:(NSString *)attemptId reason:(nullable NSString *)reason now:(NSTimeInterval)now;
/// Abandons an active, unclaimed attempt whose state still matches `expectedState`
/// (e.g. when a photo backup target changed before the sweeper finished it).
/// Adds a tombstone if the attempt was in FinalPending.
- (BOOL)abandonUnclaimedAttempt:(NSString *)attemptId
                  expectedState:(SeafResumableState)expectedState
                         reason:(nullable NSString *)reason
                            now:(NSTimeInterval)now;
- (void)deleteAttempt:(NSString *)attemptId;

/// The task layer has persisted the task's completion: drop its receipts.
- (void)acknowledgeTaskId:(NSString *)taskId;
/// Abandon the active attempt of these tasks (user cancelled them).
- (void)abandonTaskIds:(NSArray<NSString *> *)taskIds reason:(NSString *)reason;

- (NSArray<SeafResumableUploadRecord *> *)recordsForAccount:(NSString *)account;
- (void)deleteAllForAccount:(NSString *)account;

#pragma mark Tombstones (plan §9)

- (void)addTombstoneForAccount:(NSString *)account repoId:(NSString *)repoId
                     parentDir:(NSString *)parentDir stagingName:(NSString *)stagingName
                    checkUntil:(NSTimeInterval)checkUntil;
/// dicts with account, repo_id, parent_dir, staging_name, check_until
- (NSArray<NSDictionary *> *)tombstonesForAccount:(NSString *)account;
- (void)removeTombstoneForAccount:(NSString *)account repoId:(NSString *)repoId
                        parentDir:(NSString *)parentDir stagingName:(NSString *)stagingName;

#pragma mark Account flags (plan D6, §8)

- (BOOL)isSegmentingDisabledForAccount:(NSString *)account serverVersion:(nullable NSString *)serverVersion;
/// No `Accept-Ranges`: skip segmenting (and the query) for 24 hours.
- (void)markNotEnabledForAccount:(NSString *)account;
/// Stop segmenting for this account while the server version stays the same.
- (void)disableForAccount:(NSString *)account serverVersion:(nullable NSString *)serverVersion reason:(NSString *)reason;
/// Stop segmenting for this account for 24 hours.
- (void)disableForAccount:(NSString *)account forSeconds:(NSTimeInterval)seconds reason:(NSString *)reason;
/// Records an offset regression and returns how many happened in the last 24 hours.
- (NSInteger)noteOffsetRegressionForAccount:(NSString *)account;

#pragma mark Rebuild budget (hardening plan §3.1)

/// Confirmed failed commits of this task's content so far, and when the next new attempt may start.
- (NSInteger)rebuildFailuresForTaskId:(NSString *)taskId contentKey:(NSString *)contentKey
                        nextAllowedAt:(nullable NSTimeInterval *)nextAllowedAt;
/// Counts one more failed commit; `delay` maps the new count to the wait before the next attempt.
/// Returns the new count.
- (NSInteger)noteRebuildFailureForTaskId:(NSString *)taskId contentKey:(NSString *)contentKey account:(NSString *)account
                                   delay:(NSTimeInterval (^)(NSInteger failures))delay;
/// The server confirmedly did not keep this attempt's upload. In one transaction,
/// and only while `record.runToken` still owns the attempt: abandons it, leaves a
/// tombstone for its staging name when `tombstoneUntil` > 0, and counts one
/// failed commit of (task, `contentKey`). Returns the new count; 0 when the
/// attempt was no longer this execution's (nothing changed, nothing counted, so
/// a repeated call counts once); -1 when the store failed.
- (NSInteger)abandonFailedCommit:(SeafResumableUploadRecord *)record
                          reason:(NSString *)reason
                  tombstoneUntil:(NSTimeInterval)tombstoneUntil
                      contentKey:(NSString *)contentKey
                           delay:(NSTimeInterval (^)(NSInteger failures))delay;
/// The task's content was published: forget its failures.
- (void)clearRebuildBudgetForTaskId:(NSString *)taskId;
/// Rows not updated for `age` seconds (sweeper).
- (void)pruneRebuildBudgetOlderThan:(NSTimeInterval)age;

#pragma mark Account cooldown (hardening plan §3.4)

/// End of the account's cooldown after a 429 (0 when none), and how many 429s came in a row.
- (NSTimeInterval)throttledUntilForAccount:(NSString *)account streak:(nullable NSInteger *)streak;
/// Records a 429. `delay` maps the new streak to the cooldown length; the stored end
/// only ever moves later. Returns the end of the cooldown.
- (NSTimeInterval)noteThrottledForAccount:(NSString *)account
                                    delay:(NSTimeInterval (^)(NSInteger streak))delay;
/// A request of the account succeeded.
- (void)clearThrottleStreakForAccount:(NSString *)account;

#pragma mark Upload gate

/// Whether an upload of this task's content may go out now, whichever way it is
/// sent (segmented or single request): the account's cooldown and the task's
/// rebuild budget. `retryAfter` is set for SeafResumableRebuildWait.
- (SeafResumableRebuildDecision)uploadDecisionForAccount:(NSString *)account
                                                  taskId:(nullable NSString *)taskId
                                              contentKey:(nullable NSString *)contentKey
                                              retryAfter:(nullable NSTimeInterval *)retryAfter;

#pragma mark Testing

/// Logic tests only: while YES, every COMMIT of this connection is turned into a
/// rollback by SQLite (a commit hook), as a full disk or an I/O error would.
- (void)setCommitsFailForTesting:(BOOL)fail;

@end

@interface SeafResumableUploadStore (Shared)
/// Store in the App Group root (SeafStorage). Nil if the database cannot be opened.
+ (nullable instancetype)sharedStore;
@end

NS_ASSUME_NONNULL_END
