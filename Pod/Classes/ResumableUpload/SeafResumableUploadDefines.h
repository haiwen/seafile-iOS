//
//  SeafResumableUploadDefines.h
//  Seafile
//
//  Constants and enums shared by the resumable (segmented) upload code.
//  Design: docs/versions/_unreleased/features/upload-resume-plan.md
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Master switch. NO makes every upload take the existing single-request path.
extern BOOL const SeafResumableUploadEnabled;

/// Bytes per segment (plan D3).
extern long long const SeafResumableChunkSize;
/// Files must be strictly larger than this to be segmented (plan D3).
extern long long const SeafResumableMinFileSize;

/// Name prefix of the per-attempt staging file (plan §3.2).
extern NSString * const SeafResumableStagingPrefix;

extern NSString * const SeafResumableErrorDomain;
/// userInfo key of a retryable error: seconds before the next try is worth it (NSNumber).
extern NSString * const SeafResumableRetryAfterKey;

/// Most times one attempt sends its final segment, the first time included (hardening plan §3.2).
extern NSInteger const SeafResumableMaxFinalSends;

/// Entry name of uploads started in the share extension. Nothing runs such a
/// task again once the extension is gone, so the sweeper finishes its
/// committed attempts without waiting (plan §4.2, §9).
extern NSString * const SeafResumableEntryShare;
/// Entry name of automatic photo backup uploads.
extern NSString * const SeafResumableEntryPhotoBackup;

typedef NS_ENUM(NSInteger, SeafResumableErrorCode) {
    /// The server refused the upload for good (quota, size, permission, path gone).
    SeafResumableErrorTerminal = 1,
    /// Worth another attempt later; the record is kept so the next one resumes.
    SeafResumableErrorRetryable = 2,
    /// The upload was cancelled.
    SeafResumableErrorCancelled = 3,
};

/// Attempt states (plan §5.1). Values are stored in SQLite; do not renumber.
typedef NS_ENUM(NSInteger, SeafResumableState) {
    SeafResumableStateUploading = 0,
    SeafResumableStateFinalPending = 1,
    SeafResumableStateCommitted = 2,
    SeafResumableStateRenamePending = 3,
    SeafResumableStateDone = 4,
    SeafResumableStateAbandoned = 5,
};

/// How a session ended, as reported to SeafUploadOperation.
typedef NS_ENUM(NSInteger, SeafResumableOutcome) {
    SeafResumableOutcomeSuccess = 0,
    /// Use the existing single-request upload instead (not enabled, bad response, header stripped ...).
    SeafResumableOutcomeFallback,
    SeafResumableOutcomeRetryable,
    SeafResumableOutcomeTerminal,
    SeafResumableOutcomeCancelled,
};

/// Result of interpreting a file-uploaded-bytes response (plan §6.2, first rows of the table).
typedef NS_ENUM(NSInteger, SeafResumableProbeKind) {
    SeafResumableProbeCancelled = 0,
    /// Network error, timeout, 5xx: try again after a delay.
    SeafResumableProbeTransient,
    /// 404 with seahub's `error_msg`: library or folder gone.
    SeafResumableProbeTerminal,
    /// Other 4xx, or 2xx with an unusable body: this file goes single-request.
    SeafResumableProbeInvalid,
    /// 2xx without `Accept-Ranges: bytes`: the server has resumable upload off.
    SeafResumableProbeNotEnabled,
    SeafResumableProbeSupported,
    /// 429: the account cools down; the record stays (hardening plan §3.4).
    SeafResumableProbeThrottled,
    /// 401: the record stays; the connection's login handling takes over.
    SeafResumableProbeUnauthorized,
    /// 404 without seahub's `error_msg`: the query route is not there (a
    /// deployment or proxy without it). This file goes single-request; not
    /// remembered for the account (PR #564 review).
    SeafResumableProbeUnsupported,
};

/// How a status code is handled by every resumable request (hardening plan §3.4).
typedef NS_ENUM(NSInteger, SeafResumableStatusClass) {
    /// 2xx, or a 3xx/4xx the caller interprets itself.
    SeafResumableStatusOther = 0,
    /// No answer, 5xx, or 408: try again after a delay (408 on a final segment or a rename: outcome unknown).
    SeafResumableStatusTransient,
    SeafResumableStatusThrottled,
    SeafResumableStatusUnauthorized,
};

/// The local file compared with what a record says was uploaded (hardening plan §3.5).
typedef NS_ENUM(NSInteger, SeafResumableContentMatch) {
    SeafResumableContentSame = 0,
    /// Changed, or the record's digest cannot prove it is the same (`digest-incomplete`).
    SeafResumableContentDifferent,
    /// Could not read the file now: keep the record, try again later.
    SeafResumableContentUnknown,
};

/// What the File Provider extension does with a receipt of an earlier delivery (hardening plan §3.7).
typedef NS_ENUM(NSInteger, SeafResumableReceiptUse) {
    /// The published file is this item: adopt it instead of uploading.
    SeafResumableReceiptAdopt = 0,
    /// Different content: upload under a free name, and adopt nothing of the same name and size.
    SeafResumableReceiptUploadNew,
    /// Content unreadable now: answer a retryable error and keep the receipt.
    SeafResumableReceiptRetryLater,
};

/// Whether a new attempt (a whole-file upload) may start (hardening plan §3.1).
typedef NS_ENUM(NSInteger, SeafResumableRebuildDecision) {
    SeafResumableRebuildAllowed = 0,
    /// Too soon after a failed commit: end retryable, send nothing.
    SeafResumableRebuildWait,
    /// The server failed to commit this content too often: give up.
    SeafResumableRebuildExhausted,
};

/// Offset alignment against the local record (plan §6.2, remaining rows).
typedef NS_ENUM(NSInteger, SeafResumableAlignment) {
    /// Server offset equals the confirmed offset: send the next segment.
    SeafResumableAlignContinue = 0,
    /// The in-flight segment arrived (its response was lost) and the local bytes still match.
    SeafResumableAlignAdvanceInflight,
    /// The in-flight segment arrived but the local bytes changed: start a new attempt.
    SeafResumableAlignContentChanged,
    /// Offset equals the file size while the final segment is pending: the server is committing.
    SeafResumableAlignCommitting,
    /// Anything else: count an offset regression and start a new attempt.
    SeafResumableAlignUntrusted,
};

/// Classification of one segment POST (plan §6.2, §6.3, §7).
typedef NS_ENUM(NSInteger, SeafResumableChunkOutcome) {
    SeafResumableChunkCancelled = 0,
    /// Intermediate segment stored (`{"success": true}`).
    SeafResumableChunkAccepted,
    /// Final segment committed and validated.
    SeafResumableChunkCommitted,
    /// The server treated a segment as a whole file (Content-Range lost on the way).
    SeafResumableChunkHeaderIgnored,
    SeafResumableChunkOffsetMismatch,
    SeafResumableChunkTokenExpired,
    SeafResumableChunkTerminal,
    /// Other 4xx: go single-request once and let that report the real error.
    SeafResumableChunkFallback,
    /// Intermediate segment: network error or 5xx, query and try again.
    SeafResumableChunkTransient,
    /// Final segment: outcome unknown (network error, timeout, 5xx, 408, unparseable).
    SeafResumableChunkUncertain,
    /// 429: the account cools down; a final segment stays pending (hardening plan §3.4).
    SeafResumableChunkThrottled,
    /// 401: the record stays as it is.
    SeafResumableChunkUnauthorized,
    /// Intermediate segment: a 2xx that is neither `{"success": true}` nor a
    /// commit (cut off, unparseable). Whether the server took it for a whole
    /// file is checked before deciding (hardening plan §3.9).
    SeafResumableChunkUncertainMiddle,
};

/// Next step while confirming an uncertain final segment (plan §6.3).
typedef NS_ENUM(NSInteger, SeafResumableFinalResolution) {
    SeafResumableFinalCommitted = 0,
    /// A staging file of the wrong size exists: delete it and keep confirming.
    SeafResumableFinalDeleteGarbage,
    SeafResumableFinalWait,
    SeafResumableFinalResend,
    /// The request finished without committing: check the staging file once more, then start over.
    SeafResumableFinalRecheck,
    SeafResumableFinalNewAttempt,
};

/// What the main app's sweeper does with one record (plan §9).
typedef NS_ENUM(NSInteger, SeafResumableSweepAction) {
    SeafResumableSweepNone = 0,
    /// Drop the record: an unacknowledged old receipt, or an abandoned attempt that never committed a file.
    SeafResumableSweepDeleteRecord,
    /// Delete the abandoned attempt's staging file, then the record.
    SeafResumableSweepDeleteStaging,
    /// Mark it abandoned; a staging file it left goes on the next pass.
    SeafResumableSweepAbandon,
    /// Hand it to a session that finishes without the source file: confirm the
    /// final segment, spot-check with the saved windows, rename.
    SeafResumableSweepFinish,
};

/// Next step while confirming an uncertain rename (plan §6.5).
typedef NS_ENUM(NSInteger, SeafResumableRenameResolution) {
    SeafResumableRenamePublished = 0,
    SeafResumableRenameRetry,
    SeafResumableRenameLost,
};

#if DEBUG
/// Fault injection for testing the session's failure paths on a simulator
/// (hardening plan §5). Debug builds only: Release has none of this code.
///
/// The list is comma separated, `name` or `name=value`, read on every check
/// from two places, so it can be changed without relaunching:
///   - the `SeafResumableFault` user default, which a launch argument sets
///     (`simctl launch <device> <bundle id> -SeafResumableFault final-408`);
///   - the file `resumable-faults.txt` at the root of the App Group container,
///     for the extensions (no launch arguments there).
@interface SeafResumableFaults : NSObject
+ (BOOL)isOn:(NSString *)name;
/// The value of `name=value`, or `fallback` when the fault is off or has no number.
+ (NSInteger)intValue:(NSString *)name fallback:(NSInteger)fallback;
/// YES the first time it is asked while the fault is on, then never again in
/// this process; a fault from the shared file is also removed from the file,
/// so the next process does not fire it again.
+ (BOOL)consume:(NSString *)name;
/// Per-process counter, starting at 1.
+ (NSInteger)nextCount:(NSString *)counter;
/// `time-scale=N`: waits on the order of minutes (final resend, budgets,
/// confirmation limits) run N times faster. 1 when off.
+ (double)timeScale;
@end
#endif

NS_ASSUME_NONNULL_END
