//
//  Logic tests for resumable uploads (plan §13.2).
//  Pure Foundation + SQLite, compiled and run on macOS by run_tests.sh.
//

#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <sqlite3.h>
#import "SeafResumableUploadPolicy.h"
#import "SeafResumableUploadStore.h"
#import "SeafChunkRequestBuilder.h"

static int gFailures = 0;
static int gChecks = 0;

#define CHECK(cond, ...) do { gChecks++; if (!(cond)) { gFailures++; \
    NSLog(@"FAIL %s:%d %@", __FILE__, __LINE__, [NSString stringWithFormat:__VA_ARGS__]); } } while (0)

typedef SeafResumableUploadPolicy P;

static NSError *URLError(NSInteger code) { return [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:nil]; }

static NSString *SHA1Hex(NSData *data)
{
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static void testNaming(void)
{
    CHECK(![P shouldSegmentFileOfSize:SeafResumableMinFileSize - 1], @"10 MiB - 1");
    CHECK(![P shouldSegmentFileOfSize:SeafResumableMinFileSize], @"exactly 10 MiB");
    CHECK([P shouldSegmentFileOfSize:SeafResumableMinFileSize + 1], @"10 MiB + 1");

    NSString *hex = @"0123456789abcdef";
    CHECK([[P stagingNameForTargetName:@"IMG_0001.MOV" randomHex:hex] isEqualToString:@".seafile-upload-0123456789abcdef.MOV"], @"keeps ext");
    CHECK([[P stagingNameForTargetName:@"README" randomHex:hex] isEqualToString:@".seafile-upload-0123456789abcdef"], @"no ext");
    CHECK([[P stagingNameForTargetName:@"a.文档" randomHex:hex] isEqualToString:@".seafile-upload-0123456789abcdef"], @"non-ascii ext dropped");
    CHECK([[P stagingNameForTargetName:@"a.abcdefghijklmnopq" randomHex:hex] isEqualToString:@".seafile-upload-0123456789abcdef"], @"long ext dropped");
    NSString *random = [P stagingNameForTargetName:@"x.mp4"];
    CHECK([P isStagingName:random] && random.length == 16 + 16 + 4, @"random staging name %@", random);
    CHECK(![P isStagingName:@"seafile-upload-x"], @"prefix needs the dot");
    CHECK([[P normalizedName:@"é"] isEqualToString:@"é"], @"NFC");
    CHECK([P segmentCountForFileSize:SeafResumableChunkSize * 2 chunkSize:SeafResumableChunkSize] == 2, @"exact multiple");
    CHECK([P segmentCountForFileSize:SeafResumableChunkSize * 2 + 1 chunkSize:SeafResumableChunkSize] == 3, @"remainder");
    CHECK([P segmentEndForStart:0 fileSize:100 chunkSize:8] == 7, @"first end");
    CHECK([P segmentEndForStart:96 fileSize:100 chunkSize:8] == 99, @"last end");
}

static void testProbe(void)
{
    NSDictionary *ok = @{@"uploadedBytes": @(16)};
    CHECK([P interpretProbeWithStatus:0 acceptRanges:nil body:nil error:URLError(NSURLErrorCancelled)].kind == SeafResumableProbeCancelled, @"cancel");
    CHECK([P interpretProbeWithStatus:0 acceptRanges:nil body:nil error:URLError(NSURLErrorTimedOut)].kind == SeafResumableProbeTransient, @"timeout");
    CHECK([P interpretProbeWithStatus:500 acceptRanges:nil body:nil error:nil].kind == SeafResumableProbeTransient, @"500");
    CHECK([P interpretProbeWithStatus:502 acceptRanges:nil body:nil error:nil].kind == SeafResumableProbeTransient, @"502");
    // seahub's own 404 (library or folder gone) carries error_msg; any other 404 is a missing route (PR #564 review).
    CHECK([P interpretProbeWithStatus:404 acceptRanges:nil body:@{@"error_msg": @"Folder /a not found."} error:nil].kind
          == SeafResumableProbeTerminal, @"404 from seahub");
    CHECK([P interpretProbeWithStatus:404 acceptRanges:nil body:nil error:nil].kind == SeafResumableProbeUnsupported, @"404 without a body");
    CHECK([P interpretProbeWithStatus:404 acceptRanges:nil body:@"<html>Not Found</html>" error:nil].kind == SeafResumableProbeUnsupported, @"404 page");
    CHECK([P interpretProbeWithStatus:404 acceptRanges:nil body:@{@"detail": @"Not found."} error:nil].kind == SeafResumableProbeUnsupported, @"404 other JSON");
    CHECK([P interpretProbeWithStatus:404 acceptRanges:nil body:@{@"error_msg": @3} error:nil].kind == SeafResumableProbeUnsupported, @"404 odd error_msg");
    CHECK([P interpretProbeWithStatus:400 acceptRanges:@"bytes" body:nil error:nil].kind == SeafResumableProbeInvalid, @"400");
    CHECK([P interpretProbeWithStatus:200 acceptRanges:@"bytes" body:nil error:nil].kind == SeafResumableProbeInvalid, @"empty body");
    CHECK([P interpretProbeWithStatus:200 acceptRanges:@"bytes" body:@{} error:nil].kind == SeafResumableProbeInvalid, @"missing field");
    CHECK([P interpretProbeWithStatus:200 acceptRanges:@"bytes" body:@{@"uploadedBytes": @(-1)} error:nil].kind == SeafResumableProbeInvalid, @"negative");
    CHECK([P interpretProbeWithStatus:200 acceptRanges:@"bytes" body:@{@"uploadedBytes": @(1.5)} error:nil].kind == SeafResumableProbeInvalid, @"float");
    CHECK([P interpretProbeWithStatus:200 acceptRanges:@"bytes" body:@{@"uploadedBytes": @"16"} error:nil].kind == SeafResumableProbeInvalid, @"string");
    SeafResumableProbeResult *notEnabled = [P interpretProbeWithStatus:200 acceptRanges:nil body:ok error:nil];
    CHECK(notEnabled.kind == SeafResumableProbeNotEnabled && notEnabled.uploadedBytes == 16, @"no header keeps bytes for confirmation");
    CHECK([P interpretProbeWithStatus:200 acceptRanges:@"none" body:ok error:nil].kind == SeafResumableProbeNotEnabled, @"none");
    SeafResumableProbeResult *supported = [P interpretProbeWithStatus:200 acceptRanges:@"Bytes" body:ok error:nil];
    CHECK(supported.kind == SeafResumableProbeSupported && supported.uploadedBytes == 16, @"case-insensitive");
    CHECK([P interpretProbeWithStatus:200 acceptRanges:@"foo, bytes" body:ok error:nil].kind == SeafResumableProbeSupported, @"list");
}

static void testAlignment(void)
{
    long long size = 100;
    CHECK([P alignServerOffset:0 confirmedOffset:0 inflightEnd:0 inflightHash:nil localInflightHash:nil fileSize:size finalPending:NO] == SeafResumableAlignContinue, @"new attempt");
    CHECK([P alignServerOffset:40 confirmedOffset:40 inflightEnd:48 inflightHash:@"h" localInflightHash:@"x" fileSize:size finalPending:NO] == SeafResumableAlignContinue, @"in-flight lost");
    CHECK([P alignServerOffset:48 confirmedOffset:40 inflightEnd:48 inflightHash:@"h" localInflightHash:@"h" fileSize:size finalPending:NO] == SeafResumableAlignAdvanceInflight, @"advance");
    CHECK([P alignServerOffset:48 confirmedOffset:40 inflightEnd:48 inflightHash:@"h" localInflightHash:@"x" fileSize:size finalPending:NO] == SeafResumableAlignContentChanged, @"changed");
    CHECK([P alignServerOffset:48 confirmedOffset:40 inflightEnd:48 inflightHash:nil localInflightHash:@"h" fileSize:size finalPending:NO] == SeafResumableAlignContentChanged, @"no stored hash");
    CHECK([P alignServerOffset:100 confirmedOffset:96 inflightEnd:100 inflightHash:@"h" localInflightHash:@"h" fileSize:size finalPending:YES] == SeafResumableAlignCommitting, @"committing");
    CHECK([P alignServerOffset:100 confirmedOffset:96 inflightEnd:100 inflightHash:@"h" localInflightHash:@"h" fileSize:size finalPending:NO] == SeafResumableAlignUntrusted, @"size but not pending");
    CHECK([P alignServerOffset:0 confirmedOffset:40 inflightEnd:0 inflightHash:nil localInflightHash:nil fileSize:size finalPending:NO] == SeafResumableAlignUntrusted, @"lost temp file");
    CHECK([P alignServerOffset:32 confirmedOffset:40 inflightEnd:0 inflightHash:nil localInflightHash:nil fileSize:size finalPending:NO] == SeafResumableAlignUntrusted, @"smaller");
    CHECK([P alignServerOffset:56 confirmedOffset:40 inflightEnd:48 inflightHash:@"h" localInflightHash:@"h" fileSize:size finalPending:NO] == SeafResumableAlignUntrusted, @"beyond in-flight");
}

static SeafResumableChunkOutcome Classify(NSInteger status, id body, NSString *text, NSError *error, BOOL last)
{
    return [P classifyChunkResponseWithStatus:status body:body bodyString:text error:error isLast:last fileSize:100
                                  stagingName:@".seafile-upload-0123456789abcdef.mov"].outcome;
}

static void testChunk(void)
{
    NSString *staging = @".seafile-upload-0123456789abcdef.mov";
    NSString *fid = @"0123456789abcdef0123456789abcdef01234567";
    NSArray *good = @[@{@"name": staging, @"id": fid, @"size": @100}];
    CHECK(Classify(0, nil, nil, URLError(NSURLErrorCancelled), NO) == SeafResumableChunkCancelled, @"cancel");
    CHECK(Classify(200, @{@"success": @YES}, nil, nil, NO) == SeafResumableChunkAccepted, @"accepted");
    CHECK(Classify(200, good, nil, nil, NO) == SeafResumableChunkHeaderIgnored, @"intermediate committed");
    // An odd body is no proof the server took the segment as a file (hardening plan §3.9).
    CHECK(Classify(200, @"\"abc\"", nil, nil, NO) == SeafResumableChunkUncertainMiddle, @"intermediate odd body");
    CHECK(Classify(200, nil, nil, URLError(NSURLErrorNetworkConnectionLost), NO) == SeafResumableChunkUncertainMiddle, @"200 cut off");
    // Whose file before its size: another name of the wrong size is confirmed, not deleted.
    CHECK(Classify(200, @[@{@"name": @"other.mov", @"id": fid, @"size": @8}], nil, nil, YES) == SeafResumableChunkUncertain, @"other name, other size");
    CHECK(Classify(200, @[@{@"name": staging, @"id": @"xyz", @"size": @8}], nil, nil, YES) == SeafResumableChunkUncertain, @"bad id, other size");
    CHECK([P isCommittedName:staging forStagingName:staging], @"staging name");
    CHECK([P isCommittedName:@".seafile-upload-0123456789abcdef (2).mov" forStagingName:staging], @"auto-renamed staging");
    CHECK(![P isCommittedName:@".seafile-upload-fedcba9876543210.mov" forStagingName:staging], @"another attempt's staging");
    CHECK(![P isCommittedName:@"IMG_0001.mov" forStagingName:staging], @"ordinary name");
    CHECK(![P isCommittedName:@".seafile-upload-0123456789abcdef.mov.bak" forStagingName:staging], @"prefix only");
    CHECK(![P isCommittedName:@".seafile-upload-0123456789abcdef (x).mov" forStagingName:staging], @"not a number");
    CHECK(![P isCommittedName:@"IMG (1).mov" forStagingName:@"IMG.mov"], @"a target is never a staging name");
    CHECK(![P isCommittedName:nil forStagingName:staging] && ![P isCommittedName:staging forStagingName:nil], @"nil");
    CHECK(Classify(200, good, nil, nil, YES) == SeafResumableChunkCommitted, @"final ok");
    SeafResumableChunkResult *r = [P classifyChunkResponseWithStatus:200 body:good bodyString:nil error:nil isLast:YES fileSize:100 stagingName:staging];
    CHECK([r.committedName isEqualToString:staging] && [r.committedId isEqualToString:fid] && r.committedSize == 100, @"committed fields");
    CHECK(Classify(200, @[@{@"name": staging, @"id": fid, @"size": @8}], nil, nil, YES) == SeafResumableChunkHeaderIgnored, @"final size mismatch");
    CHECK(Classify(200, @[@{@"name": @".seafile-upload-0123456789abcdef (1).mov", @"id": fid, @"size": @100}], nil, nil, YES) == SeafResumableChunkCommitted, @"auto-renamed staging");
    CHECK(Classify(200, @[@{@"name": @"other.mov", @"id": fid, @"size": @100}], nil, nil, YES) == SeafResumableChunkUncertain, @"other name");
    CHECK(Classify(200, @[@{@"name": staging, @"id": @"xyz", @"size": @100}], nil, nil, YES) == SeafResumableChunkUncertain, @"bad id");
    CHECK(Classify(200, @{@"success": @YES}, nil, nil, YES) == SeafResumableChunkUncertain, @"final unparseable");
    CHECK(Classify(400, nil, @"{\"error\": \"Upload offset is invalid.\n\"}", nil, NO) == SeafResumableChunkOffsetMismatch, @"offset");
    CHECK(Classify(400, nil, @"Upload offset is invalid.\n", nil, YES) == SeafResumableChunkOffsetMismatch, @"offset final, plain text");
    CHECK(Classify(403, nil, @"Access token not found", nil, NO) == SeafResumableChunkTokenExpired, @"token");
    CHECK(Classify(403, nil, @"Permission denied", nil, NO) == SeafResumableChunkTerminal, @"403 perm");
    for (NSNumber *code in @[@440, @442, @443, @404]) {
        CHECK(Classify(code.integerValue, nil, nil, nil, YES) == SeafResumableChunkTerminal, @"%@ terminal", code);
    }
    CHECK(Classify(400, nil, @"Parent dir doesn't exist.\n", nil, YES) == SeafResumableChunkTerminal, @"parent dir");
    CHECK(Classify(400, nil, @"Invalid filename in mime header.", nil, NO) == SeafResumableChunkFallback, @"other 400");
    CHECK(Classify(413, nil, nil, nil, NO) == SeafResumableChunkFallback, @"413");
    CHECK(Classify(500, nil, nil, nil, NO) == SeafResumableChunkTransient, @"500 intermediate");
    CHECK(Classify(502, nil, nil, nil, YES) == SeafResumableChunkUncertain, @"502 final");
    CHECK(Classify(0, nil, nil, URLError(NSURLErrorNetworkConnectionLost), YES) == SeafResumableChunkUncertain, @"lost final");
    CHECK(Classify(0, nil, nil, URLError(NSURLErrorNetworkConnectionLost), NO) == SeafResumableChunkTransient, @"lost intermediate");

    NSError *afError = [NSError errorWithDomain:@"AF" code:1 userInfo:@{@"com.alamofire.serialization.response.error.data": [@"Upload offset is invalid.\n" dataUsingEncoding:NSUTF8StringEncoding]}];
    CHECK([[P bodyStringFromResponseObject:nil error:afError] hasPrefix:@"Upload offset"], @"raw body");
    CHECK([[P bodyStringFromResponseObject:@{@"error": @"x"} error:nil] isEqualToString:@"x"], @"json error");
}

static void testFinalAndRename(void)
{
    CHECK([P resolveFinalWithStagingExists:YES stagingSize:100 serverOffset:0 confirmedOffset:96 fileSize:100 secondsSinceFinalSent:1] == SeafResumableFinalCommitted, @"committed");
    CHECK([P resolveFinalWithStagingExists:YES stagingSize:8 serverOffset:0 confirmedOffset:96 fileSize:100 secondsSinceFinalSent:1] == SeafResumableFinalDeleteGarbage, @"garbage");
    CHECK([P resolveFinalWithStagingExists:NO stagingSize:-1 serverOffset:100 confirmedOffset:96 fileSize:100 secondsSinceFinalSent:1] == SeafResumableFinalWait, @"committing");
    CHECK([P resolveFinalWithStagingExists:NO stagingSize:-1 serverOffset:96 confirmedOffset:96 fileSize:100 secondsSinceFinalSent:30] == SeafResumableFinalWait, @"queued");
    CHECK([P resolveFinalWithStagingExists:NO stagingSize:-1 serverOffset:96 confirmedOffset:96 fileSize:100 secondsSinceFinalSent:601] == SeafResumableFinalResend, @"resend");
    CHECK([P resolveFinalWithStagingExists:NO stagingSize:-1 serverOffset:0 confirmedOffset:96 fileSize:100 secondsSinceFinalSent:1] == SeafResumableFinalRecheck, @"recheck");
    CHECK([P resolveFinalWithStagingExists:NO stagingSize:-1 serverOffset:40 confirmedOffset:96 fileSize:100 secondsSinceFinalSent:1] == SeafResumableFinalNewAttempt, @"other");

    CHECK([P isName:@"a.mov" candidateForTarget:@"a.mov"], @"exact");
    CHECK([P isName:@"a (1).mov" candidateForTarget:@"a.mov"], @"(1)");
    CHECK([P isName:@"a (12).mov" candidateForTarget:@"a.mov"], @"(12)");
    CHECK(![P isName:@"a (x).mov" candidateForTarget:@"a.mov"], @"(x)");
    CHECK(![P isName:@"a(1).mov" candidateForTarget:@"a.mov"], @"no space");
    CHECK(![P isName:@"b (1).mov" candidateForTarget:@"a.mov"], @"other base");
    CHECK([P isName:@"README (2)" candidateForTarget:@"README"], @"no ext");

    NSString *oid = @"1111111111111111111111111111111111111111";
    NSArray *listing = @[@{@"name": @"a.mov", @"id": @"2222222222222222222222222222222222222222"},
                         @{@"name": @"a (1).mov", @"id": oid},
                         @{@"name": @"other.txt", @"id": oid}];
    NSDictionary *snapshot = @{@"a.mov": @"2222222222222222222222222222222222222222"};
    NSString *published = nil;
    CHECK([P resolveRenameWithStagingExists:YES listing:listing snapshot:snapshot targetName:@"a.mov" oid:oid publishedName:&published] == SeafResumableRenameRetry, @"staging still there");
    CHECK([P resolveRenameWithStagingExists:NO listing:listing snapshot:snapshot targetName:@"a.mov" oid:oid publishedName:&published] == SeafResumableRenamePublished
          && [published isEqualToString:@"a (1).mov"], @"found (1): %@", published);
    NSDictionary *snapshotHadIt = @{@"a.mov": @"2222222222222222222222222222222222222222", @"a (1).mov": oid};
    CHECK([P resolveRenameWithStagingExists:NO listing:listing snapshot:snapshotHadIt targetName:@"a.mov" oid:oid publishedName:&published] == SeafResumableRenameLost, @"pre-existing copy is not ours");
    NSDictionary *snap = [P renameSnapshotFromListing:listing targetName:@"a.mov"];
    CHECK(snap.count == 2 && snap[@"other.txt"] == nil, @"snapshot keeps candidates only");

}

static void testProbeWindow(void)
{
    NSData *ab = [NSData dataWithBytes:"ab" length:2];
    SeafProbeWindow *w = [SeafProbeWindow windowWithOffset:8 length:2 sha1:SHA1Hex(ab)];
    CHECK([w matchesData:ab], @"same bytes");
    CHECK(![w matchesData:[NSData dataWithBytes:"\0\0" length:2]], @"hole");
    CHECK(![w matchesData:[NSData dataWithBytes:"abc" length:3]], @"length");
    CHECK(![w matchesData:nil], @"no data");
    SeafProbeWindow *upper = [SeafProbeWindow windowWithOffset:8 length:2 sha1:SHA1Hex(ab).uppercaseString];
    CHECK([upper matchesData:ab], @"hex case");
    SeafProbeWindow *back = [SeafProbeWindow windowWithDictionary:w.dictionaryRepresentation];
    CHECK([back isEqual:w], @"dictionary round trip");
    CHECK(([SeafProbeWindow windowWithDictionary:@{@"offset": @-1, @"length": @2, @"sha1": SHA1Hex(ab)}] == nil), @"negative offset");
    CHECK(([SeafProbeWindow windowWithDictionary:@{@"offset": @0, @"length": @0, @"sha1": SHA1Hex(ab)}] == nil), @"empty window");
    CHECK(([SeafProbeWindow windowWithDictionary:@{@"offset": @0, @"length": @2, @"sha1": @"abc"}] == nil), @"short hash");
    CHECK(([SeafProbeWindow windowWithDictionary:@{@"offset": @"0", @"length": @2, @"sha1": SHA1Hex(ab)}] == nil), @"string offset");
    CHECK([SeafProbeWindow windowWithDictionary:@[]] == nil, @"not a dict");
}

static SeafResumableUploadRecord *SweepRecord(SeafResumableState state, NSString *entry, NSTimeInterval age)
{
    SeafResumableUploadRecord *r = [SeafResumableUploadRecord new];
    r.state = state;
    r.entry = entry;
    r.updatedAt = 1000000 - age;
    return r;
}

static void testSweepPolicy(void)
{
    NSTimeInterval now = 1000000, day = 24 * 3600, week = 7 * day;
    NSString *reason = nil;
#define SWEEP(rec, isLive) [P sweepActionForRecord:(rec) live:(isLive) now:now reason:&reason]
    CHECK(SWEEP(SweepRecord(SeafResumableStateDone, @"manual", day), NO) == SeafResumableSweepNone, @"fresh receipt kept");
    CHECK(SWEEP(SweepRecord(SeafResumableStateDone, @"manual", week + 1), NO) == SeafResumableSweepDeleteRecord, @"old receipt dropped");
    SeafResumableUploadRecord *abandoned = SweepRecord(SeafResumableStateAbandoned, @"manual", 0);
    CHECK(SWEEP(abandoned, NO) == SeafResumableSweepDeleteRecord, @"abandoned, no file");
    abandoned.stagingCommitted = YES;
    CHECK(SWEEP(abandoned, NO) == SeafResumableSweepDeleteStaging, @"abandoned with file");
    CHECK(SWEEP(abandoned, YES) == SeafResumableSweepDeleteStaging, @"abandoned ignores owner");

    // Share-extension attempts are finished once nobody holds them.
    SeafResumableUploadRecord *final = SweepRecord(SeafResumableStateFinalPending, SeafResumableEntryShare, 10 * 60);
    CHECK(SWEEP(final, YES) == SeafResumableSweepNone, @"live owner left alone");
    CHECK(SWEEP(final, NO) == SeafResumableSweepFinish, @"share final pending finished");
    SeafResumableUploadRecord *committed = SweepRecord(SeafResumableStateCommitted, SeafResumableEntryShare, 10 * 60);
    CHECK(SWEEP(committed, NO) == SeafResumableSweepNone, @"no windows: cannot check yet");
    committed.probeWindows = @[];
    CHECK(SWEEP(committed, NO) == SeafResumableSweepFinish, @"windows saved: finish");
    SeafResumableUploadRecord *verified = SweepRecord(SeafResumableStateCommitted, SeafResumableEntryShare, 10 * 60);
    verified.verified = YES;
    CHECK(SWEEP(verified, NO) == SeafResumableSweepFinish, @"verified: rename");
    CHECK(SWEEP(SweepRecord(SeafResumableStateRenamePending, SeafResumableEntryShare, 10 * 60), NO) == SeafResumableSweepFinish, @"rename pending");
    CHECK(SWEEP(SweepRecord(SeafResumableStateUploading, SeafResumableEntryShare, 10 * 60), NO) == SeafResumableSweepNone, @"share mid-upload kept a day");
    reason = nil;
    CHECK(SWEEP(SweepRecord(SeafResumableStateUploading, SeafResumableEntryShare, day), NO) == SeafResumableSweepAbandon
          && [reason isEqualToString:@"sweep-orphaned"], @"share mid-upload given up after a day: %@", reason);
    reason = nil;
    CHECK(SWEEP(SweepRecord(SeafResumableStateCommitted, SeafResumableEntryShare, day), NO) == SeafResumableSweepAbandon
          && [reason isEqualToString:@"sweep-orphaned"], @"share unverifiable given up");

    // Other entries get a day to come back themselves.
    CHECK(SWEEP(SweepRecord(SeafResumableStateFinalPending, @"manual", day - 1), NO) == SeafResumableSweepNone, @"manual waits");
    CHECK(SWEEP(SweepRecord(SeafResumableStateFinalPending, @"extension", day), NO) == SeafResumableSweepFinish, @"after a day: finish");
    CHECK(SWEEP(SweepRecord(SeafResumableStateRenamePending, nil, day), NO) == SeafResumableSweepFinish, @"old record without entry");
    CHECK(SWEEP(SweepRecord(SeafResumableStateUploading, @"manual", week - 1), NO) == SeafResumableSweepNone, @"manual mid-upload kept");
    CHECK(SWEEP(SweepRecord(SeafResumableStateCommitted, @"manual", day), NO) == SeafResumableSweepNone, @"manual unverifiable waits for its task");
    reason = nil;
    CHECK(SWEEP(SweepRecord(SeafResumableStateUploading, @"manual", week + 1), NO) == SeafResumableSweepAbandon
          && [reason isEqualToString:@"expired"], @"expired: %@", reason);
    reason = nil;
    CHECK(SWEEP(SweepRecord(SeafResumableStateRenamePending, SeafResumableEntryShare, week + 1), NO) == SeafResumableSweepAbandon
          && [reason isEqualToString:@"expired"], @"a week of failed finishing gives up");
    CHECK(SWEEP(SweepRecord(SeafResumableStateUploading, @"manual", week + 1), YES) == SeafResumableSweepNone, @"live never expires");
#undef SWEEP
}

static SeafResumableUploadRecord *NewRecord(NSString *task, NSString *target, NSString *token)
{
    SeafResumableUploadRecord *r = [SeafResumableUploadRecord new];
    r.taskId = task;
    r.account = @"acct";
    r.repoId = @"repo";
    r.parentDir = @"/dir";
    r.targetName = target;
    r.stagingName = [P stagingNameForTargetName:target];
    r.fileSize = 100;
    r.runToken = token;
    return r;
}

static void testStore(NSString *dir)
{
    NSString *path = [dir stringByAppendingPathComponent:@"store.sqlite"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    SeafResumableUploadStore *a = [[SeafResumableUploadStore alloc] initWithPath:path];
    SeafResumableUploadStore *b = [[SeafResumableUploadStore alloc] initWithPath:path]; // a second process
    CHECK(a && b, @"open");

    SeafResumableUploadRecord *r1 = NewRecord(@"task1", @"a.mov", @"run1");
    NSArray *replaced = nil;
    CHECK([a insertAttempt:r1 replaced:&replaced] == SeafResumableClaimGranted && replaced.count == 0, @"insert");
    CHECK([[b recordForTaskId:@"task1"].attemptId isEqualToString:r1.attemptId], @"visible to the other connection");

    SeafResumableUploadRecord *sameTarget = NewRecord(@"task2", @"a.mov", @"run2");
    CHECK([b insertAttempt:sameTarget replaced:nil] == SeafResumableClaimBusy, @"target busy across connections");
    CHECK([b claimAttempt:r1.attemptId runToken:@"run2"] == SeafResumableClaimBusy, @"claim busy");
    CHECK([a claimAttempt:r1.attemptId runToken:@"run1"] == SeafResumableClaimGranted, @"own claim");

    r1.confirmedOffset = 48;
    r1.chunkHashes = @[@"h1", @"h2"];
    r1.renameSnapshot = @{@"a.mov": @"x"};
    r1.entry = SeafResumableEntryShare;
    NSString *h = SHA1Hex([NSData dataWithBytes:"ab" length:2]);
    r1.probeWindows = @[[SeafProbeWindow windowWithOffset:0 length:2 sha1:h], [SeafProbeWindow windowWithOffset:9 length:2 sha1:h]];
    CHECK([a saveRecord:r1], @"save");
    SeafResumableUploadRecord *wrong = [r1 copy];
    wrong.runToken = @"intruder";
    wrong.confirmedOffset = 96;
    CHECK(![b saveRecord:wrong], @"save without ownership");
    SeafResumableUploadRecord *loaded = [b recordForTaskId:@"task1"];
    CHECK(loaded.confirmedOffset == 48 && [loaded.chunkHashes isEqualToArray:(@[@"h1", @"h2"])]
          && [loaded.renameSnapshot[@"a.mov"] isEqualToString:@"x"], @"round trip %@", loaded);
    CHECK([loaded.entry isEqualToString:SeafResumableEntryShare] && [loaded.probeWindows isEqualToArray:r1.probeWindows], @"entry and windows round trip");
    SeafResumableUploadRecord *copied = [[b recordForTaskId:@"task1"] copy];
    CHECK(copied.probeWindows.count == 2, @"copy keeps windows");
    SeafResumableUploadRecord *noWindows = NewRecord(@"task5", @"c.mov", @"run5");
    [a insertAttempt:noWindows replaced:nil];
    CHECK([b recordWithAttemptId:noWindows.attemptId].probeWindows == nil, @"no windows stays nil");
    noWindows.probeWindows = @[];
    CHECK([a saveRecord:noWindows] && [b recordWithAttemptId:noWindows.attemptId].probeWindows.count == 0
          && [b recordWithAttemptId:noWindows.attemptId].probeWindows != nil, @"empty windows differ from none");
    [a deleteAttempt:noWindows.attemptId];

    [a releaseAttempt:r1.attemptId runToken:@"run1"];
    CHECK([b claimAttempt:r1.attemptId runToken:@"run3"] == SeafResumableClaimGranted, @"released record is claimable");
    CHECK([a heartbeatAttempt:r1.attemptId runToken:@"run1"] == NO, @"old owner lost it");

    // A stale owner is replaced by a new attempt of another task on the same target.
    b.staleAfter = 0;
    CHECK([b insertAttempt:sameTarget replaced:&replaced] == SeafResumableClaimGranted && replaced.count == 1, @"stale replaced");
    CHECK([b recordWithAttemptId:r1.attemptId].state == SeafResumableStateAbandoned, @"old attempt abandoned");
    b.staleAfter = 300;

    // A relaunched main app takes over what its previous launch left, without
    // waiting for the heartbeat; an extension's execution keeps the heartbeat rule.
    SeafResumableUploadStore *launch1 = [[SeafResumableUploadStore alloc] initWithPath:path];
    SeafResumableUploadStore *launch2 = [[SeafResumableUploadStore alloc] initWithPath:path];
    launch1.mainAppLaunchId = @"L1";
    launch2.mainAppLaunchId = @"L2";
    NSString *token1 = [launch1 makeRunToken], *token2 = [launch2 makeRunToken];
    CHECK(![launch1 isRunTokenOfEndedLaunch:token1] && [launch2 isRunTokenOfEndedLaunch:token1]
          && ![b isRunTokenOfEndedLaunch:token1] && ![launch2 isRunTokenOfEndedLaunch:@"run1"], @"ended launch tokens");
    SeafResumableUploadRecord *killed = NewRecord(@"task6", @"d.mov", token1);
    CHECK([launch1 insertAttempt:killed replaced:nil] == SeafResumableClaimGranted, @"insert in launch 1");
    CHECK([launch1 claimAttempt:killed.attemptId runToken:[launch1 makeRunToken]] == SeafResumableClaimBusy, @"same launch waits");
    CHECK([b claimAttempt:killed.attemptId runToken:@"ext1"] == SeafResumableClaimBusy, @"extension waits for the app's heartbeat");
    CHECK([[launch1 liveRunTokens] containsObject:token1] && ![[launch2 liveRunTokens] containsObject:token1], @"live tokens");
    CHECK([launch2 isRecordLive:[launch2 recordWithAttemptId:killed.attemptId] now:[NSDate date].timeIntervalSince1970] == NO, @"dead for the next launch");
    CHECK([launch2 claimAttempt:killed.attemptId runToken:token2] == SeafResumableClaimGranted, @"next launch takes over at once");
    CHECK([[launch2 liveRunTokens] containsObject:token2], @"new owner live");
    [launch2 releaseAttempt:killed.attemptId runToken:token2];
    CHECK([b claimAttempt:killed.attemptId runToken:@"ext1"] == SeafResumableClaimGranted, @"extension claims a released attempt");
    CHECK([launch2 claimAttempt:killed.attemptId runToken:token2] == SeafResumableClaimBusy, @"app waits for a live extension");
    [b deleteAttempt:killed.attemptId];

    sameTarget.state = SeafResumableStateDone;
    sameTarget.finalName = @"a.mov";
    sameTarget.oid = @"oid";
    CHECK([b saveRecord:sameTarget], @"done");
    CHECK([a recordForTaskId:@"task2"].state == SeafResumableStateDone, @"receipt");
    [a acknowledgeTaskId:@"task2"];
    CHECK([a recordForTaskId:@"task2"] == nil, @"acknowledged");

    SeafResumableUploadRecord *r4 = NewRecord(@"task4", @"b.mov", @"run4");
    [a insertAttempt:r4 replaced:nil];
    [b abandonTaskIds:@[@"task4"] reason:@"user"];
    CHECK([a recordWithAttemptId:r4.attemptId].state == SeafResumableStateAbandoned, @"user cancel");

    [a addTombstoneForAccount:@"acct" repoId:@"repo" parentDir:@"/dir" stagingName:@"s" checkUntil:1];
    CHECK([b tombstonesForAccount:@"acct"].count == 1, @"tombstone");
    [b removeTombstoneForAccount:@"acct" repoId:@"repo" parentDir:@"/dir" stagingName:@"s"];
    CHECK([a tombstonesForAccount:@"acct"].count == 0, @"tombstone removed");

    CHECK(![a isSegmentingDisabledForAccount:@"acct" serverVersion:@"13.0.29"], @"enabled");
    [a markNotEnabledForAccount:@"acct"];
    CHECK([b isSegmentingDisabledForAccount:@"acct" serverVersion:@"13.0.29"], @"not enabled");
    [a disableForAccount:@"acct2" serverVersion:@"12.0.14" reason:@"holes"];
    CHECK([a isSegmentingDisabledForAccount:@"acct2" serverVersion:@"12.0.14"], @"version bound");
    CHECK(![a isSegmentingDisabledForAccount:@"acct2" serverVersion:@"13.0.29"], @"new version re-enables");
    CHECK([a noteOffsetRegressionForAccount:@"acct3"] == 1 && [b noteOffsetRegressionForAccount:@"acct3"] == 2, @"regressions");

    [a deleteAllForAccount:@"acct"];
    CHECK([b recordsForAccount:@"acct"].count == 0, @"account cleared");
}

static void testBuilder(NSString *dir)
{
    NSString *src = [dir stringByAppendingPathComponent:@"source.bin"];
    NSMutableData *content = [NSMutableData dataWithLength:1000];
    for (NSUInteger i = 0; i < content.length; i++) ((uint8_t *)content.mutableBytes)[i] = (uint8_t)(i % 251);
    memset((uint8_t *)content.mutableBytes + 400, 0, 200); // a zero region
    [content writeToFile:src atomically:YES];

    NSString *outDir = [dir stringByAppendingPathComponent:@"chunks"];
    NSError *error = nil;
    SeafChunkRequest *req = [SeafChunkRequestBuilder buildRequestForURL:[NSURL URLWithString:@"https://h/seafhttp/upload-api/t"]
                                                              filePath:src start:300 end:699 fileSize:1000
                                                           stagingName:@".seafile-upload-0123456789abcdef.bin"
                                                             parentDir:@"/dir" lastModify:@"2026-11-20T10:00:00+08:00"
                                                           isLastChunk:NO outputDirectory:outDir error:&error];
    CHECK(req != nil, @"build %@", error);
    NSURLRequest *r = req.request;
    CHECK([r.URL.absoluteString isEqualToString:@"https://h/seafhttp/upload-api/t?ret-json=1"], @"ret-json %@", r.URL);
    CHECK([[r valueForHTTPHeaderField:@"Content-Range"] isEqualToString:@"bytes 300-699/1000"], @"range");
    CHECK([[r valueForHTTPHeaderField:@"Content-Disposition"] isEqualToString:@"attachment; filename=\".seafile-upload-0123456789abcdef.bin\""], @"disposition");
    CHECK([r valueForHTTPHeaderField:@"Authorization"] == nil, @"no token");
    NSData *body = [NSData dataWithContentsOfURL:req.bodyFileURL];
    CHECK([[r valueForHTTPHeaderField:@"Content-Length"] longLongValue] == (long long)body.length, @"length");
    NSString *text = [[NSString alloc] initWithData:body encoding:NSISOLatin1StringEncoding];
    CHECK([text containsString:@"name=\"file\"; filename=\".seafile-upload-0123456789abcdef.bin\""], @"part filename");
    CHECK([text containsString:@"name=\"last_modify\"\r\n\r\n2026-11-20T10:00:00+08:00"], @"last_modify");
    CHECK([text containsString:@"name=\"file_mtime\"\r\n\r\n2026-11-20T10:00:00+08:00"], @"file_mtime");
    CHECK(![text containsString:@"name=\"replace\""], @"no replace");
    NSData *segment = [content subdataWithRange:NSMakeRange(300, 400)];
    CHECK([body rangeOfData:segment options:0 range:NSMakeRange(0, body.length)].location != NSNotFound, @"segment bytes");
    CHECK([req.segmentHash isEqualToString:[SeafChunkRequestBuilder sha1OfFileAtPath:src start:300 length:400]], @"hash");
    CHECK(req.request.timeoutInterval == 60, @"timeout");
    [SeafChunkRequestBuilder removeBodyFile:req];
    CHECK(![[NSFileManager defaultManager] fileExistsAtPath:req.bodyFileURL.path], @"body removed");

    SeafChunkRequest *last = [SeafChunkRequestBuilder buildRequestForURL:[NSURL URLWithString:@"https://h/u?x=1"] filePath:src
                                                                   start:700 end:999 fileSize:1000 stagingName:@"s" parentDir:@"/"
                                                              lastModify:nil isLastChunk:YES outputDirectory:outDir error:&error];
    CHECK([last.request.URL.absoluteString isEqualToString:@"https://h/u?x=1&ret-json=1"], @"query append");
    CHECK(last.request.timeoutInterval == 600, @"final timeout");
    CHECK(![[[NSString alloc] initWithData:[NSData dataWithContentsOfURL:last.bodyFileURL] encoding:NSISOLatin1StringEncoding] containsString:@"last_modify"], @"no mtime fields");

    NSArray<SeafProbeWindow *> *windows = [SeafChunkRequestBuilder probeWindowsForFileAtPath:src fileSize:1000 chunkSize:200 windowLength:16 error:&error];
    CHECK(windows.count == 4, @"zero segment [400,600) skipped, got %lu", (unsigned long)windows.count);
    for (SeafProbeWindow *w in windows) {
        CHECK(w.offset < 400 || w.offset >= 600, @"window in zero area %lld", w.offset);
        NSData *bytes = [content subdataWithRange:NSMakeRange((NSUInteger)w.offset, w.length)];
        CHECK(w.length == 16 && [w matchesData:bytes], @"window hash at %lld", w.offset);
        NSMutableData *hole = [NSMutableData dataWithLength:w.length];
        CHECK(![w matchesData:hole], @"zero-filled read rejected at %lld", w.offset);
    }
}

/// A store created before the entry / probe_windows columns existed.
static void testStoreMigration(NSString *dir)
{
    NSString *path = [dir stringByAppendingPathComponent:@"old-store.sqlite"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    sqlite3 *db = NULL;
    sqlite3_open(path.fileSystemRepresentation, &db);
    const char *oldSchema = "CREATE TABLE attempts ("
        "attempt_id TEXT PRIMARY KEY, task_id TEXT NOT NULL, account TEXT NOT NULL, repo_id TEXT NOT NULL, "
        "parent_dir TEXT NOT NULL, target_name TEXT NOT NULL, target_key TEXT NOT NULL, staging_name TEXT NOT NULL, "
        "overwrite INTEGER NOT NULL DEFAULT 0, file_size INTEGER NOT NULL, last_modify TEXT, file_identity TEXT, "
        "chunk_size INTEGER NOT NULL, chunk_hashes TEXT NOT NULL DEFAULT '', confirmed_offset INTEGER NOT NULL DEFAULT 0, "
        "inflight_end INTEGER NOT NULL DEFAULT 0, inflight_hash TEXT, state INTEGER NOT NULL, final_sent_at REAL NOT NULL DEFAULT 0, "
        "committed_name TEXT, oid TEXT, rename_snapshot TEXT, final_name TEXT, staging_committed INTEGER NOT NULL DEFAULT 0, "
        "verified INTEGER NOT NULL DEFAULT 0, run_token TEXT, heartbeat_at REAL NOT NULL DEFAULT 0, reason TEXT, "
        "created_at REAL NOT NULL, updated_at REAL NOT NULL);"
        "INSERT INTO attempts (attempt_id, task_id, account, repo_id, parent_dir, target_name, target_key, staging_name, "
        "file_size, chunk_size, state, created_at, updated_at) VALUES ('old', 't', 'acct', 'r', '/', 'a', 'acct|r|/|a', 's', 9, 8, 2, 1, 1);";
    CHECK(sqlite3_exec(db, oldSchema, NULL, NULL, NULL) == SQLITE_OK, @"old schema");
    sqlite3_close(db);

    SeafResumableUploadStore *store = [[SeafResumableUploadStore alloc] initWithPath:path];
    CHECK(store != nil, @"opens an old store");
    SeafResumableUploadRecord *old = [store recordWithAttemptId:@"old"];
    CHECK(old && old.state == SeafResumableStateCommitted && old.entry == nil && old.probeWindows == nil, @"old row readable: %@", old);
    SeafResumableUploadRecord *r = NewRecord(@"t2", @"b", @"run");
    r.entry = @"manual";
    CHECK([store insertAttempt:r replaced:nil] == SeafResumableClaimGranted, @"insert after migration");
    CHECK([[store recordWithAttemptId:r.attemptId].entry isEqualToString:@"manual"], @"new column written");
    SeafResumableUploadStore *again = [[SeafResumableUploadStore alloc] initWithPath:path];
    CHECK(again != nil, @"migration runs once");

    // A damaged window list is dropped rather than half-read.
    sqlite3_open(path.fileSystemRepresentation, &db);
    sqlite3_exec(db, "UPDATE attempts SET probe_windows = '[{\"offset\":0,\"length\":2,\"sha1\":\"x\"}]' WHERE attempt_id = 'old'", NULL, NULL, NULL);
    sqlite3_close(db);
    CHECK([again recordWithAttemptId:@"old"].probeWindows == nil, @"damaged windows dropped");
}

#pragma mark - Hardening plan (docs/versions/_unreleased/features/upload-resume-hardening-plan.md)

static void testStatusClasses(void)
{
    // §3.4: every request class of status codes.
    CHECK([P statusClassForStatus:0] == SeafResumableStatusTransient, @"no answer");
    CHECK([P statusClassForStatus:503] == SeafResumableStatusTransient, @"5xx");
    CHECK([P statusClassForStatus:408] == SeafResumableStatusTransient, @"408");
    CHECK([P statusClassForStatus:429] == SeafResumableStatusThrottled, @"429");
    CHECK([P statusClassForStatus:401] == SeafResumableStatusUnauthorized, @"401");
    CHECK([P statusClassForStatus:403] == SeafResumableStatusOther, @"403 is the caller's");
    CHECK([P statusClassForStatus:200] == SeafResumableStatusOther, @"200");

    CHECK([P interpretProbeWithStatus:429 acceptRanges:nil body:nil error:nil].kind == SeafResumableProbeThrottled, @"probe 429");
    CHECK([P interpretProbeWithStatus:401 acceptRanges:nil body:nil error:nil].kind == SeafResumableProbeUnauthorized, @"probe 401");
    CHECK([P interpretProbeWithStatus:408 acceptRanges:nil body:nil error:nil].kind == SeafResumableProbeTransient, @"probe 408");
    CHECK([P interpretProbeWithStatus:400 acceptRanges:nil body:nil error:nil].kind == SeafResumableProbeInvalid, @"probe 400 unchanged");

    // A 408 may come from a proxy after the whole final segment went through: unknown, not "not committed".
    CHECK(Classify(408, nil, nil, nil, YES) == SeafResumableChunkUncertain, @"final 408 uncertain");
    CHECK(Classify(408, nil, nil, nil, NO) == SeafResumableChunkTransient, @"middle 408 transient");
    CHECK(Classify(429, nil, nil, nil, YES) == SeafResumableChunkThrottled, @"final 429");
    CHECK(Classify(429, nil, nil, nil, NO) == SeafResumableChunkThrottled, @"middle 429");
    CHECK(Classify(401, nil, nil, nil, YES) == SeafResumableChunkUnauthorized, @"final 401");
    CHECK(Classify(413, nil, nil, nil, YES) == SeafResumableChunkFallback, @"other 4xx unchanged");
}

static void testCooldownPolicy(void)
{
    NSDate *now = [NSDate dateWithTimeIntervalSince1970:1000000];
    CHECK([P throttleDelayForRetryAfter:@"60" streak:1 now:now] == 60, @"seconds");
    CHECK([P throttleDelayForRetryAfter:@" 120 " streak:1 now:now] == 120, @"trimmed");
    CHECK([P throttleDelayForRetryAfter:@"1" streak:1 now:now] == 5, @"lower bound");
    CHECK([P throttleDelayForRetryAfter:@"99999" streak:1 now:now] == 3600, @"upper bound");
    CHECK([P throttleDelayForRetryAfter:@"0" streak:1 now:now] == 5, @"zero");
    NSString *date = @"Mon, 12 Jan 1970 13:48:20 GMT";   // 1000100
    CHECK([P throttleDelayForRetryAfter:date streak:1 now:now] == 100, @"HTTP date: %f", [P throttleDelayForRetryAfter:date streak:1 now:now]);
    CHECK([P throttleDelayForRetryAfter:nil streak:1 now:now] == 30, @"no header, first");
    CHECK([P throttleDelayForRetryAfter:@"soon" streak:2 now:now] == 60, @"bad header, second");
    CHECK([P throttleDelayForRetryAfter:nil streak:5 now:now] == 480, @"fifth");
    CHECK([P throttleDelayForRetryAfter:nil streak:6 now:now] == 600, @"capped");
    CHECK([P throttleDelayForRetryAfter:nil streak:60 now:now] == 600, @"no overflow");
    CHECK([P outerRetryDelayForRetryAfter:1] == 5 && [P outerRetryDelayForRetryAfter:60] == 60
          && [P outerRetryDelayForRetryAfter:3600] == 120, @"outer retry clamp");
}

static void testBudgetPolicy(void)
{
    // §3.1
    NSTimeInterval wait = -1;
    CHECK([P rebuildDecisionWithFailures:0 nextAllowedAt:0 now:100 retryAfter:&wait] == SeafResumableRebuildAllowed, @"0 failures");
    CHECK([P rebuildDecisionWithFailures:1 nextAllowedAt:700 now:100 retryAfter:&wait] == SeafResumableRebuildWait && wait == 600, @"1 failure waits");
    CHECK([P rebuildDecisionWithFailures:1 nextAllowedAt:700 now:701 retryAfter:NULL] == SeafResumableRebuildAllowed, @"1 failure, waited");
    CHECK([P rebuildDecisionWithFailures:2 nextAllowedAt:3700 now:200 retryAfter:&wait] == SeafResumableRebuildWait && wait == 3500, @"2 failures");
    CHECK([P rebuildDecisionWithFailures:3 nextAllowedAt:0 now:999999 retryAfter:NULL] == SeafResumableRebuildExhausted, @"3 failures");
    CHECK([P rebuildDelayAfterFailures:1] == 600 && [P rebuildDelayAfterFailures:2] == 3600, @"delays");
    NSString *k1 = [P contentKeyForFileSize:100 lastModify:@"2026-01-01T00:00:00+08:00" chunkSize:8];
    NSString *k2 = [P contentKeyForFileSize:101 lastModify:@"2026-01-01T00:00:00+08:00" chunkSize:8];
    NSString *k3 = [P contentKeyForFileSize:100 lastModify:nil chunkSize:8];
    CHECK(![k1 isEqualToString:k2] && ![k1 isEqualToString:k3], @"content keys differ");

    // §3.2: polls back off, 10 minutes take about a dozen polls instead of 60.
    NSTimeInterval total = 0;
    NSInteger polls = 0;
    while (total < 600) total += [P finalPollIntervalAfter:polls++];
    CHECK([P finalPollIntervalAfter:0] == 10 && [P finalPollIntervalAfter:2] == 40 && [P finalPollIntervalAfter:9] == 60, @"intervals");
    CHECK(polls <= 13, @"%ld polls in 10 minutes", (long)polls);
    CHECK(SeafResumableMaxFinalSends == 3, @"three final sends");
}

static void testHardeningStore(NSString *dir)
{
    NSString *path = [dir stringByAppendingPathComponent:@"hardening.sqlite"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    SeafResumableUploadStore *a = [[SeafResumableUploadStore alloc] initWithPath:path];
    SeafResumableUploadStore *b = [[SeafResumableUploadStore alloc] initWithPath:path];   // another process

    // Rebuild budget, per task and content.
    NSTimeInterval next = 0;
    CHECK([a rebuildFailuresForTaskId:@"t" contentKey:@"k" nextAllowedAt:&next] == 0 && next == 0, @"no budget row");
    NSTimeInterval before = [NSDate date].timeIntervalSince1970;
    NSInteger n = [a noteRebuildFailureForTaskId:@"t" contentKey:@"k" account:@"acct" delay:^NSTimeInterval(NSInteger f) { return f * 100; }];
    CHECK(n == 1, @"first failure");
    n = [b noteRebuildFailureForTaskId:@"t" contentKey:@"k" account:@"acct" delay:^NSTimeInterval(NSInteger f) { return f * 100; }];
    CHECK(n == 2, @"counted across processes");
    CHECK([a rebuildFailuresForTaskId:@"t" contentKey:@"k" nextAllowedAt:&next] == 2 && next >= before + 200, @"next allowed %f", next - before);
    CHECK([a rebuildFailuresForTaskId:@"t" contentKey:@"other" nextAllowedAt:NULL] == 0, @"new content, new row");
    [a clearRebuildBudgetForTaskId:@"t"];
    CHECK([b rebuildFailuresForTaskId:@"t" contentKey:@"k" nextAllowedAt:NULL] == 0, @"cleared on success");
    [a noteRebuildFailureForTaskId:@"t" contentKey:@"k" account:@"acct" delay:^NSTimeInterval(NSInteger f) { return 0; }];
    [a pruneRebuildBudgetOlderThan:3600];
    CHECK([a rebuildFailuresForTaskId:@"t" contentKey:@"k" nextAllowedAt:NULL] == 1, @"fresh row kept");
    [a pruneRebuildBudgetOlderThan:-1];
    CHECK([a rebuildFailuresForTaskId:@"t" contentKey:@"k" nextAllowedAt:NULL] == 0, @"old row pruned");
    [a noteRebuildFailureForTaskId:@"t" contentKey:@"k" account:@"acct" delay:^NSTimeInterval(NSInteger f) { return 0; }];
    [a deleteAllForAccount:@"acct"];
    CHECK([a rebuildFailuresForTaskId:@"t" contentKey:@"k" nextAllowedAt:NULL] == 0, @"deleted with the account");

    // Cooldown: shared, only ever later, streak counted.
    NSInteger streak = -1;
    CHECK([a throttledUntilForAccount:@"acct" streak:&streak] == 0 && streak == 0, @"no cooldown");
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSTimeInterval until = [a noteThrottledForAccount:@"acct" delay:^NSTimeInterval(NSInteger s) { return 3600; }];
    CHECK(until >= now + 3599, @"one hour");
    NSTimeInterval later = [b noteThrottledForAccount:@"acct" delay:^NSTimeInterval(NSInteger s) { return 60; }];
    CHECK(later == until, @"a shorter Retry-After does not shorten it");
    CHECK([a throttledUntilForAccount:@"acct" streak:&streak] == until && streak == 2, @"streak %ld", (long)streak);
    [b clearThrottleStreakForAccount:@"acct"];
    CHECK([a throttledUntilForAccount:@"acct" streak:&streak] == until && streak == 0, @"success clears the streak, not the cooldown");
    CHECK([a throttledUntilForAccount:@"other" streak:NULL] == 0, @"per account");

    // Final sends survive a restart.
    SeafResumableUploadRecord *r = NewRecord(@"sends", @"f.bin", @"run");
    CHECK([a insertAttempt:r replaced:nil] == SeafResumableClaimGranted, @"insert");
    r.finalSends = 2;
    CHECK([a saveRecord:r], @"save");
    CHECK([b recordWithAttemptId:r.attemptId].finalSends == 2, @"final sends persisted");
    CHECK(((SeafResumableUploadRecord *)[[b recordWithAttemptId:r.attemptId] copy]).finalSends == 2, @"final sends copied");
}

static void testHardeningMigration(NSString *dir)
{
    // An account_flags table from before the cooldown columns.
    NSString *path = [dir stringByAppendingPathComponent:@"old-flags.sqlite"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    sqlite3 *db = NULL;
    sqlite3_open(path.fileSystemRepresentation, &db);
    CHECK(sqlite3_exec(db, "CREATE TABLE account_flags (account TEXT PRIMARY KEY, not_enabled_until REAL NOT NULL DEFAULT 0, "
                       "disabled_until REAL NOT NULL DEFAULT 0, disabled_version TEXT, disabled_reason TEXT, "
                       "regressions TEXT NOT NULL DEFAULT '');"
                       "INSERT INTO account_flags (account, disabled_reason) VALUES ('acct', 'x');", NULL, NULL, NULL) == SQLITE_OK, @"old flags");
    sqlite3_close(db);
    SeafResumableUploadStore *store = [[SeafResumableUploadStore alloc] initWithPath:path];
    CHECK(store != nil, @"opens");
    CHECK([store throttledUntilForAccount:@"acct" streak:NULL] == 0, @"default cooldown");
    CHECK([store noteThrottledForAccount:@"acct" delay:^NSTimeInterval(NSInteger s) { return 30; }] > 0, @"cooldown after migration");
    CHECK([store rebuildFailuresForTaskId:@"t" contentKey:@"k" nextAllowedAt:NULL] == 0, @"budget table created");
}

/// A record for `data` cut into `chunk`-byte segments, in `state`, with the first `hashed` segment hashes.
static SeafResumableUploadRecord *DigestRecord(NSData *data, long long chunk, SeafResumableState state, NSInteger hashed,
                                               NSString *identity)
{
    SeafResumableUploadRecord *r = NewRecord(@"cmp", @"f.bin", @"run");
    r.fileSize = (long long)data.length;
    r.chunkSize = chunk;
    r.lastModify = @"2026-11-24T10:00:00+08:00";
    r.state = state;
    r.fileIdentity = identity;
    NSMutableArray *hashes = [NSMutableArray array];
    for (NSInteger i = 0; i < hashed; i++) {
        long long start = (long long)i * chunk;
        [hashes addObject:SHA1Hex([data subdataWithRange:NSMakeRange((NSUInteger)start, (NSUInteger)MIN(chunk, (long long)data.length - start))])];
    }
    r.chunkHashes = hashes;
    r.confirmedOffset = MIN((long long)hashed * chunk, (long long)data.length);
    return r;
}

static void testContentCompare(NSString *dir)
{
    // The compare runs with the real segment size; three segments plus a tail.
    long long chunk = SeafResumableChunkSize;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)(chunk * 3 + 1000)];
    arc4random_buf(data.mutableBytes, data.length);
    NSString *path = [dir stringByAppendingPathComponent:@"compare.bin"];
    NSString *copy = [dir stringByAppendingPathComponent:@"compare-copy.bin"];
    [data writeToFile:path atomically:NO];
    [[NSFileManager defaultManager] removeItemAtPath:copy error:nil];
    [[NSFileManager defaultManager] copyItemAtPath:path toPath:copy error:nil];
    NSString *identity = [SeafChunkRequestBuilder fileIdentityAtPath:path];
    NSString *lm = @"2026-11-24T10:00:00+08:00";
    long long size = (long long)data.length;
    NSString *why = nil, *now = nil;

    // Coverage (§3.5): which hashes a state needs.
    NSInteger count = -1; BOOL inflight = YES;
    SeafResumableUploadRecord *up = DigestRecord(data, chunk, SeafResumableStateUploading, 2, identity);
    CHECK([P digestCoverageForRecord:up hashCount:&count inflight:&inflight] && count == 2 && !inflight, @"uploading: confirmed");
    SeafResumableUploadRecord *fp = DigestRecord(data, chunk, SeafResumableStateFinalPending, 3, identity);
    fp.inflightEnd = size;
    fp.inflightHash = SHA1Hex([data subdataWithRange:NSMakeRange((NSUInteger)(chunk * 3), 1000)]);
    CHECK([P digestCoverageForRecord:fp hashCount:&count inflight:&inflight] && count == 3 && inflight, @"final_pending: plus in flight");
    SeafResumableUploadRecord *fpNoHash = [fp copy];
    fpNoHash.inflightHash = nil;
    CHECK(![P digestCoverageForRecord:fpNoHash hashCount:NULL inflight:NULL], @"final_pending without in-flight hash");
    SeafResumableUploadRecord *done = DigestRecord(data, chunk, SeafResumableStateDone, 4, identity);
    CHECK([P digestCoverageForRecord:done hashCount:&count inflight:&inflight] && count == 4 && !inflight, @"done: whole file");
    SeafResumableUploadRecord *oldDone = DigestRecord(data, chunk, SeafResumableStateDone, 3, identity);
    CHECK(![P digestCoverageForRecord:oldDone hashCount:NULL inflight:NULL], @"done missing the last hash");

    // Step 1: size, segment size, last_modify.
    CHECK([SeafChunkRequestBuilder compareFileAtPath:path fileSize:size + 1 lastModify:lm toRecord:done reason:&why identity:NULL] == SeafResumableContentDifferent, @"size");
    CHECK([SeafChunkRequestBuilder compareFileAtPath:path fileSize:size lastModify:@"2026-11-24T10:00:01+08:00" toRecord:done reason:&why identity:NULL] == SeafResumableContentDifferent, @"last_modify");
    // Step 2: same identity.
    CHECK([SeafChunkRequestBuilder compareFileAtPath:path fileSize:size lastModify:lm toRecord:oldDone reason:&why identity:&now] == SeafResumableContentSame
          && [now isEqualToString:identity], @"same identity is same, even with an old digest");
    // Step 3: new identity, same bytes.
    now = nil;
    CHECK([SeafChunkRequestBuilder compareFileAtPath:copy fileSize:size lastModify:lm toRecord:done reason:&why identity:&now] == SeafResumableContentSame
          && now.length > 0 && ![now isEqualToString:identity], @"copy is same, with its own identity");
    CHECK([SeafChunkRequestBuilder compareFileAtPath:copy fileSize:size lastModify:lm toRecord:fp reason:&why identity:NULL] == SeafResumableContentSame, @"final_pending copy");
    why = nil;
    CHECK([SeafChunkRequestBuilder compareFileAtPath:copy fileSize:size lastModify:lm toRecord:oldDone reason:&why identity:NULL] == SeafResumableContentDifferent
          && [why isEqualToString:@"digest-incomplete"], @"old digest cannot prove a copy: %@", why);

    // Only the in-flight final segment changed: a final_pending record must see it.
    NSMutableData *tail = [data mutableCopy];
    ((uint8_t *)tail.mutableBytes)[tail.length - 10] ^= 0xff;
    NSString *tailPath = [dir stringByAppendingPathComponent:@"compare-tail.bin"];
    [tail writeToFile:tailPath atomically:NO];
    why = nil;
    CHECK([SeafChunkRequestBuilder compareFileAtPath:tailPath fileSize:size lastModify:lm toRecord:fp reason:&why identity:NULL] == SeafResumableContentDifferent
          && [why isEqualToString:@"in-flight-changed"], @"tail change seen: %@", why);
    CHECK([SeafChunkRequestBuilder compareFileAtPath:tailPath fileSize:size lastModify:lm toRecord:up reason:&why identity:NULL] == SeafResumableContentSame,
          @"uploading only relies on its confirmed segments");
    // A change inside a confirmed segment.
    NSMutableData *mid = [data mutableCopy];
    ((uint8_t *)mid.mutableBytes)[chunk / 2] ^= 0xff;
    NSString *midPath = [dir stringByAppendingPathComponent:@"compare-mid.bin"];
    [mid writeToFile:midPath atomically:NO];
    CHECK([SeafChunkRequestBuilder compareFileAtPath:midPath fileSize:size lastModify:lm toRecord:up reason:&why identity:NULL] == SeafResumableContentDifferent, @"mid change");
    // Unreadable: unknown, not different.
    NSString *gone = [dir stringByAppendingPathComponent:@"compare-gone.bin"];
    [[NSFileManager defaultManager] removeItemAtPath:gone error:nil];
    why = nil;
    CHECK([SeafChunkRequestBuilder compareFileAtPath:gone fileSize:size lastModify:lm toRecord:done reason:&why identity:NULL] == SeafResumableContentUnknown
          && [why isEqualToString:@"content-unreadable"], @"missing file is unknown");
    NSString *shortPath = [dir stringByAppendingPathComponent:@"compare-short.bin"];
    [[data subdataWithRange:NSMakeRange(0, (NSUInteger)chunk)] writeToFile:shortPath atomically:NO];
    CHECK([SeafChunkRequestBuilder compareFileAtPath:shortPath fileSize:size lastModify:lm toRecord:done reason:&why identity:NULL] == SeafResumableContentUnknown,
          @"short file is unknown");

    // §3.7: what the extension does with a receipt.
    CHECK([P receiptUseForMatch:SeafResumableContentSame hasContent:YES] == SeafResumableReceiptAdopt, @"adopt same");
    CHECK([P receiptUseForMatch:SeafResumableContentDifferent hasContent:YES] == SeafResumableReceiptUploadNew, @"different uploads");
    CHECK([P receiptUseForMatch:SeafResumableContentUnknown hasContent:YES] == SeafResumableReceiptRetryLater, @"unknown retries");
    CHECK([P receiptUseForMatch:SeafResumableContentDifferent hasContent:NO] == SeafResumableReceiptAdopt, @"no content: as before");
    for (NSString *f in @[path, copy, tailPath, midPath, shortPath]) [[NSFileManager defaultManager] removeItemAtPath:f error:nil];
}

static void testRangeResponse(void)
{
    // §3.10: decided from the headers, before the body.
    CHECK([P isRangeResponseWithStatus:206 contentRange:@"bytes 100-163/9000" expectedLength:64 offset:100 length:64], @"exact range");
    CHECK([P isRangeResponseWithStatus:206 contentRange:@"bytes 100-163/*" expectedLength:-1 offset:100 length:64], @"unknown total and length");
    CHECK(![P isRangeResponseWithStatus:200 contentRange:nil expectedLength:9000 offset:100 length:64], @"200 whole file");
    CHECK(![P isRangeResponseWithStatus:206 contentRange:@"bytes 0-8999/9000" expectedLength:9000 offset:100 length:64], @"other range");
    CHECK(![P isRangeResponseWithStatus:206 contentRange:@"bytes 100-163/9000" expectedLength:9000 offset:100 length:64], @"too long a body");
    CHECK(![P isRangeResponseWithStatus:206 contentRange:nil expectedLength:64 offset:100 length:64], @"no Content-Range");
    CHECK(![P isRangeResponseWithStatus:206 contentRange:@"bytes 100-x/9000" expectedLength:64 offset:100 length:64], @"garbage");
    CHECK([P isRangeResponseWithStatus:206 contentRange:@"BYTES 100-163/9000" expectedLength:64 offset:100 length:64], @"case");
}

/// What AFNetworking hands back for a refused request, optionally with the body.
static NSError *AFError(NSInteger status, NSString *body)
{
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    info[@"com.alamofire.serialization.response.error.response"] =
        [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:@"https://example.invalid/upload"] statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:nil];
    if (body) info[@"com.alamofire.serialization.response.error.data"] = [body dataUsingEncoding:NSUTF8StringEncoding];
    return [NSError errorWithDomain:@"com.alamofire.error.serialization.response" code:-1011 userInfo:info];
}

static void testPermanentUploadErrors(void)
{
    // A single-request upload refused for good is not sent again.
    CHECK([P isPermanentUploadError:AFError(443, @"Out of quota.\n")], @"quota");
    CHECK([P isPermanentUploadError:AFError(442, nil)], @"too large");
    CHECK([P isPermanentUploadError:AFError(440, nil)], @"invalid name");
    CHECK([P isPermanentUploadError:AFError(404, nil)], @"folder gone");
    CHECK([P isPermanentUploadError:AFError(507, nil)], @"507");
    CHECK([P isPermanentUploadError:AFError(403, @"{\"error_msg\": \"Permission denied.\"}")], @"no permission");
    CHECK([P isPermanentUploadError:AFError(520, @"{\"error_msg\": \"Above quota\"}")], @"520 quota");
    // Plain text: JSON parse failure on top, the response underneath.
    NSError *plain = [NSError errorWithDomain:NSCocoaErrorDomain code:3840 userInfo:@{NSUnderlyingErrorKey: AFError(443, @"Out of quota.\n")}];
    CHECK([P isPermanentUploadError:plain], @"plain-text quota");
    // Plain-text 4xx body extraction must unwrap NSUnderlyingErrorKey too.
    NSError *plain403 = [NSError errorWithDomain:NSCocoaErrorDomain code:3840
                                        userInfo:@{NSUnderlyingErrorKey: AFError(403, @"Access token not found.\n")}];
    NSString *body403 = [P bodyStringFromResponseObject:nil error:plain403];
    CHECK([body403 containsString:@"Access token not found"], @"unwrapped 403 body");
    CHECK([P classifyChunkResponseWithStatus:403 body:nil bodyString:body403 error:plain403
                                     isLast:NO fileSize:1000 stagingName:@".seafile-upload-x"].outcome == SeafResumableChunkTokenExpired,
          @"wrapped 403 token expired");
    NSError *plain400Offset = [NSError errorWithDomain:NSCocoaErrorDomain code:3840
                                              userInfo:@{NSUnderlyingErrorKey: AFError(400, @"Upload offset is invalid.\n")}];
    NSString *body400 = [P bodyStringFromResponseObject:nil error:plain400Offset];
    CHECK([P classifyChunkResponseWithStatus:400 body:nil bodyString:body400 error:plain400Offset
                                     isLast:NO fileSize:1000 stagingName:@".seafile-upload-x"].outcome == SeafResumableChunkOffsetMismatch,
          @"wrapped 400 offset mismatch");
    NSError *plain400Dir = [NSError errorWithDomain:NSCocoaErrorDomain code:3840
                                           userInfo:@{NSUnderlyingErrorKey: AFError(400, @"Parent dir doesn't exist.\n")}];
    NSString *body400Dir = [P bodyStringFromResponseObject:nil error:plain400Dir];
    CHECK([P classifyChunkResponseWithStatus:400 body:nil bodyString:body400Dir error:plain400Dir
                                     isLast:NO fileSize:1000 stagingName:@".seafile-upload-x"].outcome == SeafResumableChunkTerminal,
          @"wrapped 400 missing parent dir");
    // Worth another try.
    CHECK(![P isPermanentUploadError:AFError(403, @"Access token not found\n")], @"expired upload link");
    CHECK(![P isPermanentUploadError:AFError(520, @"{\"error_msg\": \"Internal error\"}")], @"520 other");
    for (NSNumber *code in @[@400, @401, @408, @409, @429, @500, @502]) {
        CHECK(![P isPermanentUploadError:AFError(code.integerValue, nil)], @"%@ is retried", code);
    }
    CHECK(![P isPermanentUploadError:URLError(NSURLErrorTimedOut)], @"timeout");
    CHECK(![P isPermanentUploadError:nil], @"no error");
    NSError *wrapped = [NSError errorWithDomain:SeafResumableErrorDomain code:SeafResumableErrorRetryable
                                       userInfo:@{NSUnderlyingErrorKey: AFError(500, nil)}];
    CHECK(![P isPermanentUploadError:wrapped], @"a retryable session error over a 500");
}

static void testReviewFixes(NSString *dir)
{
    NSString *path = [dir stringByAppendingPathComponent:@"review.sqlite"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    SeafResumableUploadStore *a = [[SeafResumableUploadStore alloc] initWithPath:path];
    SeafResumableUploadStore *b = [[SeafResumableUploadStore alloc] initWithPath:path];
    NSTimeInterval (^tenMinutes)(NSInteger) = ^NSTimeInterval(NSInteger f) { return 600; };

    // P1-3: abandon, tombstone and count in one transaction, only for the owner, once.
    SeafResumableUploadRecord *r = NewRecord(@"atomic", @"a.bin", @"run-a");
    r.state = SeafResumableStateFinalPending;
    CHECK([a insertAttempt:r replaced:nil] == SeafResumableClaimGranted, @"insert");
    SeafResumableUploadRecord *intruder = [r copy];
    intruder.runToken = @"run-other";
    CHECK([b abandonFailedCommit:intruder reason:@"x" tombstoneUntil:1e10 contentKey:@"k" delay:tenMinutes] == 0, @"not the owner: nothing");
    CHECK([a recordForTaskId:@"atomic"].isActive && [a rebuildFailuresForTaskId:@"atomic" contentKey:@"k" nextAllowedAt:NULL] == 0
          && [a tombstonesForAccount:@"acct"].count == 0, @"not the owner changes nothing");
    CHECK([a abandonFailedCommit:r reason:@"final-not-committed" tombstoneUntil:1e10 contentKey:@"k" delay:tenMinutes] == 1, @"counted");
    SeafResumableUploadRecord *after = [b recordWithAttemptId:r.attemptId];
    CHECK(after.state == SeafResumableStateAbandoned && [after.reason isEqualToString:@"final-not-committed"], @"abandoned: %@", after);
    CHECK([b rebuildFailuresForTaskId:@"atomic" contentKey:@"k" nextAllowedAt:NULL] == 1, @"count visible to another process");
    CHECK([b tombstonesForAccount:@"acct"].count == 1, @"tombstone with it");
    CHECK([a abandonFailedCommit:r reason:@"again" tombstoneUntil:0 contentKey:@"k" delay:tenMinutes] == 0
          && [a rebuildFailuresForTaskId:@"atomic" contentKey:@"k" nextAllowedAt:NULL] == 1, @"a second call counts nothing");

    // The insert checks the budget in its own transaction.
    SeafResumableUploadRecord *next = NewRecord(@"atomic", @"a.bin", @"run-b");
    CHECK([b insertAttempt:next budgetKey:@"k" replaced:nil] == SeafResumableClaimBudgetBlocked, @"waiting after a failure");
    CHECK([b recordForTaskId:@"atomic"] == nil || ![b recordForTaskId:@"atomic"].isActive, @"nothing inserted");
    CHECK([b insertAttempt:next budgetKey:@"other-content" replaced:nil] == SeafResumableClaimGranted, @"other content may start");
    SeafResumableUploadRecord *done3 = NewRecord(@"spent", @"s.bin", @"run-c");
    for (int i = 0; i < 3; i++) [a noteRebuildFailureForTaskId:@"spent" contentKey:@"k" account:@"acct" delay:^NSTimeInterval(NSInteger f) { return -1; }];
    CHECK([a insertAttempt:done3 budgetKey:@"k" replaced:nil] == SeafResumableClaimBudgetBlocked, @"exhausted, even after the wait");

    // P1-2: one gate for every way of sending.
    NSTimeInterval wait = -1;
    CHECK([a uploadDecisionForAccount:@"acct" taskId:@"fresh" contentKey:@"k" retryAfter:&wait] == SeafResumableRebuildAllowed, @"nothing holds back");
    CHECK([a uploadDecisionForAccount:@"acct" taskId:@"atomic" contentKey:@"k" retryAfter:&wait] == SeafResumableRebuildWait
          && wait > 590 && wait <= 600, @"budget wait %f", wait);
    CHECK([a uploadDecisionForAccount:@"acct" taskId:@"spent" contentKey:@"k" retryAfter:NULL] == SeafResumableRebuildExhausted, @"exhausted");
    [a noteThrottledForAccount:@"acct" delay:^NSTimeInterval(NSInteger s) { return 1200; }];
    CHECK([a uploadDecisionForAccount:@"acct" taskId:@"fresh" contentKey:@"k" retryAfter:&wait] == SeafResumableRebuildWait
          && wait > 1190, @"cooldown %f", wait);
    CHECK([a uploadDecisionForAccount:@"acct" taskId:@"atomic" contentKey:@"k" retryAfter:&wait] == SeafResumableRebuildWait
          && wait > 1190, @"the longer of cooldown and budget");
    CHECK([a uploadDecisionForAccount:@"acct" taskId:@"spent" contentKey:@"k" retryAfter:NULL] == SeafResumableRebuildExhausted, @"exhausted wins");
    CHECK([a uploadDecisionForAccount:@"other" taskId:nil contentKey:nil retryAfter:NULL] == SeafResumableRebuildAllowed, @"other account");

    // P1-1: a file that grew since the caller took its size is never "same".
    long long chunk = SeafResumableChunkSize;
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)(chunk + 100)];
    arc4random_buf(data.mutableBytes, data.length);
    NSString *file = [dir stringByAppendingPathComponent:@"grow.bin"];
    [data writeToFile:file atomically:NO];
    SeafResumableUploadRecord *up = DigestRecord(data, chunk, SeafResumableStateUploading, 1, [SeafChunkRequestBuilder fileIdentityAtPath:file]);
    NSString *why = nil;
    CHECK([SeafChunkRequestBuilder compareFileAtPath:file fileSize:(long long)data.length lastModify:up.lastModify toRecord:up reason:&why identity:NULL]
          == SeafResumableContentSame, @"before");
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:file];
    [fh seekToEndOfFile];
    [fh writeData:[@"12345678" dataUsingEncoding:NSUTF8StringEncoding]];
    [fh closeFile];
    why = nil;
    CHECK([SeafChunkRequestBuilder compareFileAtPath:file fileSize:(long long)data.length lastModify:up.lastModify toRecord:up reason:&why identity:NULL]
          == SeafResumableContentUnknown && [why isEqualToString:@"source-changed"], @"appended 8 bytes: %@", why);
    [[NSFileManager defaultManager] removeItemAtPath:file error:nil];
}

/// PR #564 review: staging names hidden from listings, claims that continue
/// from what they found.
static void testPR564Fixes(NSString *dir)
{
    // Only names the client makes count as staging names, whatever the target.
    NSString *hex = @"0123456789abcdef";
    for (NSString *target in @[@"IMG_0001.MOV", @"README", @"a.文档", @"a.abcdefghijklmnopq", @"x.tar.gz", @".hidden"]) {
        NSString *made = [P stagingNameForTargetName:target randomHex:hex];
        NSString *random = [P stagingNameForTargetName:target];
        CHECK([P isStagingName:made] && [P isStagingName:random], @"generated for %@: %@ %@", target, made, random);
        NSString *renamed = made.pathExtension.length > 0
            ? [NSString stringWithFormat:@"%@ (2).%@", made.stringByDeletingPathExtension, made.pathExtension]
            : [made stringByAppendingString:@" (2)"];
        CHECK([P isStagingName:renamed], @"auto-renamed %@", renamed);
    }
    NSArray *userNames = @[@".seafile-upload-notes.txt", @".seafile-upload-", @".seafile-upload-x",
                           @".seafile-upload-0123456789ABCDEF.mov", @".seafile-upload-0123456789abcde.mov",
                           @".seafile-upload-0123456789abcdef0.mov", @".seafile-upload-0123456789abcdef.mov.bak",
                           @".seafile-upload-0123456789abcdef (x).mov", @".seafile-upload-0123456789abcdef copy.mov",
                           @".seafile-upload-0123456789abcdef.abcdefghijklmnopq", @".seafile-upload-0123456789abcdef.文档",
                           @"a.seafile-upload-0123456789abcdef", @".seafile-upload-0123456789abcdef\n"];
    for (NSString *name in userNames) {
        CHECK(![P isStagingName:name], @"user file %@ is not a staging name", name);
    }
    CHECK(![P isCommittedName:@".seafile-upload-0123456789abcdef.mov" forStagingName:@".seafile-upload-notes.mov"],
          @"a record whose staging name is not one of ours deletes nothing");

    NSString *path = [dir stringByAppendingPathComponent:@"pr564.sqlite"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    SeafResumableUploadStore *a = [[SeafResumableUploadStore alloc] initWithPath:path];   // the execution that moves on
    SeafResumableUploadStore *b = [[SeafResumableUploadStore alloc] initWithPath:path];   // the one taking over

    // Read, then moved on and released by the other execution, then claimed:
    // the claim gives the state it took over, not the earlier read.
    SeafResumableUploadRecord *r = NewRecord(@"behind", @"a.bin", @"run-a");
    CHECK([a insertAttempt:r replaced:nil] == SeafResumableClaimGranted, @"insert");
    SeafResumableUploadRecord *firstLook = [b recordForTaskId:@"behind"];
    r.state = SeafResumableStateCommitted;
    r.confirmedOffset = 100;
    r.stagingCommitted = YES;
    r.committedName = r.stagingName;
    CHECK([a saveRecord:r], @"committed");
    [a releaseAttempt:r.attemptId runToken:@"run-a"];
    SeafResumableUploadRecord *current = nil;
    CHECK([b claimAttempt:firstLook.attemptId runToken:@"run-b" current:&current] == SeafResumableClaimGranted, @"claim");
    CHECK(firstLook.state == SeafResumableStateUploading && current.state == SeafResumableStateCommitted
          && current.confirmedOffset == 100 && current.stagingCommitted && [current.committedName isEqualToString:r.stagingName],
          @"the claim's own state: %@", current);
    CHECK([current.runToken isEqualToString:@"run-b"], @"carries the new owner's token");
    CHECK([b saveRecord:current] && [a recordWithAttemptId:r.attemptId].state == SeafResumableStateCommitted
          && [a recordWithAttemptId:r.attemptId].stagingCommitted, @"saving it keeps the commit");
    current = nil;
    CHECK([a claimAttempt:r.attemptId runToken:@"run-c" current:&current] == SeafResumableClaimBusy
          && [current.runToken isEqualToString:@"run-b"], @"busy: the live owner's row");
    [b deleteAttempt:r.attemptId];

    // Published between the read and the claim: gone, as done.
    SeafResumableUploadRecord *d = NewRecord(@"published", @"d.bin", @"run-a");
    CHECK([a insertAttempt:d replaced:nil] == SeafResumableClaimGranted, @"insert");
    SeafResumableUploadRecord *before = [b recordForTaskId:@"published"];
    d.state = SeafResumableStateDone;
    d.finalName = @"d.bin";
    d.oid = @"0123456789012345678901234567890123456789";
    CHECK([a saveRecord:d], @"done");
    [a releaseAttempt:d.attemptId runToken:@"run-a"];
    current = nil;
    CHECK([b claimAttempt:before.attemptId runToken:@"run-b" current:&current] == SeafResumableClaimGone
          && current.state == SeafResumableStateDone && [current.finalName isEqualToString:@"d.bin"], @"gone as done: %@", current);
    CHECK([b recordWithAttemptId:d.attemptId].runToken.length == 0, @"a gone claim takes nothing");
    [a acknowledgeTaskId:@"published"];
    current = d;
    CHECK([b claimAttempt:d.attemptId runToken:@"run-b" current:&current] == SeafResumableClaimGone && current == nil, @"deleted: nil");
}

/// Moves an attempt's update and heartbeat times back, through a connection of its own.
static void Backdate(NSString *path, NSString *attemptId, NSTimeInterval seconds)
{
    sqlite3 *db = NULL;
    if (sqlite3_open(path.fileSystemRepresentation, &db) != SQLITE_OK) return;
    sqlite3_busy_timeout(db, 5000);
    NSString *sql = [NSString stringWithFormat:@"UPDATE attempts SET updated_at = updated_at - %f, heartbeat_at = heartbeat_at - %f "
                     @"WHERE attempt_id = '%@'", seconds, seconds, attemptId];
    sqlite3_exec(db, sql.UTF8String, NULL, NULL, NULL);
    sqlite3_close(db);
}

/// PR #564 review, second part: results only once committed; abandons only by
/// the owner, or by the sweeper on the row as it is now.
static void testPR564StoreFixes(NSString *dir)
{
    NSString *path = [dir stringByAppendingPathComponent:@"pr564-store.sqlite"];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    SeafResumableUploadStore *a = [[SeafResumableUploadStore alloc] initWithPath:path];
    SeafResumableUploadStore *b = [[SeafResumableUploadStore alloc] initWithPath:path];   // another process
    BOOL storeFailed = NO;

    // A COMMIT that fails (full disk, I/O error) reports failure, never success.
    SeafResumableUploadRecord *r = NewRecord(@"commit", @"c.bin", @"run-a");
    CHECK([a insertAttempt:r replaced:nil] == SeafResumableClaimGranted, @"insert");
    [a setCommitsFailForTesting:YES];
    r.confirmedOffset = 64;
    storeFailed = NO;
    CHECK(![a saveRecord:r storeFailed:&storeFailed] && storeFailed, @"save: not committed");
    CHECK([b recordWithAttemptId:r.attemptId].confirmedOffset == 0, @"nothing written");
    storeFailed = NO;
    CHECK(![a heartbeatAttempt:r.attemptId runToken:@"run-a" storeFailed:&storeFailed] && storeFailed, @"heartbeat: not committed");
    SeafResumableUploadRecord *current = nil;
    CHECK([a claimAttempt:r.attemptId runToken:@"run-a" current:&current] == SeafResumableClaimFailed && current, @"claim: not granted");
    storeFailed = NO;
    CHECK(![a abandonAttempt:r.attemptId reason:@"x" runToken:@"run-a" storeFailed:&storeFailed] && storeFailed, @"abandon: not committed");
    CHECK([b recordWithAttemptId:r.attemptId].isActive, @"still active");
    CHECK([a abandonAttemptIfStillAbandonable:r.attemptId reason:@"x" now:[NSDate date].timeIntervalSince1970 + 8 * 86400] == NO,
          @"sweeper abandon: not committed");
    [a setCommitsFailForTesting:NO];
    storeFailed = YES;
    CHECK([a saveRecord:r storeFailed:&storeFailed] && !storeFailed && [b recordWithAttemptId:r.attemptId].confirmedOffset == 64, @"saves again");
    CHECK([a saveRecord:r] && [a heartbeatAttempt:r.attemptId runToken:@"run-a"], @"old selectors");

    // Lost to another execution: NO, but not a store failure.
    SeafResumableUploadRecord *intruder = [r copy];
    intruder.runToken = @"run-other";
    storeFailed = YES;
    CHECK(![b saveRecord:intruder storeFailed:&storeFailed] && !storeFailed, @"save without ownership");
    storeFailed = YES;
    CHECK(![b heartbeatAttempt:r.attemptId runToken:@"run-other" storeFailed:&storeFailed] && !storeFailed, @"heartbeat without ownership");

    // Only the owner abandons.
    storeFailed = YES;
    CHECK(![b abandonAttempt:r.attemptId reason:@"x" runToken:@"run-other" storeFailed:&storeFailed] && !storeFailed, @"not the owner");
    CHECK([b recordWithAttemptId:r.attemptId].isActive && [[b recordWithAttemptId:r.attemptId].runToken isEqualToString:@"run-a"],
          @"untouched");
    CHECK([a abandonAttempt:r.attemptId reason:@"terminal" runToken:@"run-a" storeFailed:NULL], @"owner abandons");
    SeafResumableUploadRecord *gone = [b recordWithAttemptId:r.attemptId];
    CHECK(gone.state == SeafResumableStateAbandoned && gone.runToken.length == 0 && [gone.reason isEqualToString:@"terminal"], @"abandoned: %@", gone);
    CHECK(![a abandonAttempt:r.attemptId reason:@"again" runToken:@"run-a" storeFailed:NULL], @"only once");
    CHECK(![a abandonAttempt:r.attemptId reason:@"x" runToken:@"" storeFailed:NULL], @"no token");

    // The sweeper: an expired attempt nobody touched is abandoned...
    NSTimeInterval eightDays = 8 * 86400;
    SeafResumableUploadRecord *old = NewRecord(@"old", @"o.bin", @"run-old");
    CHECK([a insertAttempt:old replaced:nil] == SeafResumableClaimGranted, @"insert old");
    Backdate(path, old.attemptId, eightDays);
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    SeafResumableUploadRecord *seen = [b recordWithAttemptId:old.attemptId];
    CHECK([P sweepActionForRecord:seen live:[b isRecordLive:seen now:now] now:now reason:NULL] == SeafResumableSweepAbandon, @"expired");
    CHECK([b abandonAttemptIfStillAbandonable:old.attemptId reason:@"expired" now:now], @"abandoned");
    CHECK([a recordWithAttemptId:old.attemptId].state == SeafResumableStateAbandoned, @"state");

    // ...but not one the task took back after the sweeper looked.
    SeafResumableUploadRecord *back = NewRecord(@"back", @"k.bin", @"run-dead");
    CHECK([a insertAttempt:back replaced:nil] == SeafResumableClaimGranted, @"insert back");
    Backdate(path, back.attemptId, eightDays);
    now = [NSDate date].timeIntervalSince1970;
    SeafResumableUploadRecord *snapshot = [b recordWithAttemptId:back.attemptId];
    CHECK([P sweepActionForRecord:snapshot live:[b isRecordLive:snapshot now:now] now:now reason:NULL] == SeafResumableSweepAbandon,
          @"the snapshot says abandon");
    CHECK([a claimAttempt:back.attemptId runToken:@"run-new"] == SeafResumableClaimGranted, @"the task comes back");
    CHECK(![b abandonAttemptIfStillAbandonable:back.attemptId reason:@"expired" now:[NSDate date].timeIntervalSince1970], @"left alone");
    SeafResumableUploadRecord *kept = [a recordWithAttemptId:back.attemptId];
    CHECK(kept.isActive && [kept.runToken isEqualToString:@"run-new"], @"still the new owner's: %@", kept);
    CHECK(![b abandonAttemptIfStillAbandonable:@"no-such-attempt" reason:@"x" now:now], @"missing");

    // abandonTaskIds: on a FinalPending attempt leaves a tombstone so a late commit is cleaned up.
    SeafResumableUploadRecord *fp = NewRecord(@"fp-abandon", @"fp.bin", @"run-fp");
    fp.state = SeafResumableStateFinalPending;
    fp.stagingName = @".seafile-upload-fp";
    CHECK([a insertAttempt:fp replaced:nil] == SeafResumableClaimGranted, @"insert final pending");
    [a abandonTaskIds:@[fp.taskId] reason:@"user-cancelled"];
    SeafResumableUploadRecord *fpAfter = [b recordWithAttemptId:fp.attemptId];
    CHECK(fpAfter.state == SeafResumableStateAbandoned, @"abandoned by taskId");
    BOOL foundTombstone = NO;
    for (NSDictionary *t in [b tombstonesForAccount:fp.account]) {
        if ([t[@"staging_name"] isEqualToString:fp.stagingName]) foundTombstone = YES;
    }
    CHECK(foundTombstone, @"FinalPending abandon creates tombstone");

    // abandonUnclaimedAttempt:expectedState: handles finishable attempts when backup target changed.
    SeafResumableUploadRecord *fpSweep = NewRecord(@"fp-sweep", @"fps.bin", @"run-dead");
    fpSweep.state = SeafResumableStateFinalPending;
    fpSweep.stagingName = @".seafile-upload-fps";
    CHECK([a insertAttempt:fpSweep replaced:nil] == SeafResumableClaimGranted, @"insert fpSweep");
    Backdate(path, fpSweep.attemptId, 2 * 86400);
    NSTimeInterval sweepNow = [NSDate date].timeIntervalSince1970;
    CHECK([b abandonUnclaimedAttempt:fpSweep.attemptId expectedState:SeafResumableStateFinalPending reason:@"backup-target-changed" now:sweepNow],
          @"unclaimed FinalPending abandoned on target change");
    CHECK([a recordWithAttemptId:fpSweep.attemptId].state == SeafResumableStateAbandoned, @"fpSweep state is Abandoned");
    BOOL foundSweepTomb = NO;
    for (NSDictionary *t in [b tombstonesForAccount:fpSweep.account]) {
        if ([t[@"staging_name"] isEqualToString:fpSweep.stagingName]) foundSweepTomb = YES;
    }
    CHECK(foundSweepTomb, @"fpSweep abandon creates tombstone");

    SeafResumableUploadRecord *rnSweep = NewRecord(@"rn-sweep", @"rns.bin", @"run-dead");
    rnSweep.state = SeafResumableStateRenamePending;
    rnSweep.stagingName = @".seafile-upload-rns";
    rnSweep.stagingCommitted = YES;
    CHECK([a insertAttempt:rnSweep replaced:nil] == SeafResumableClaimGranted, @"insert rnSweep");
    Backdate(path, rnSweep.attemptId, 2 * 86400);
    CHECK(![b abandonUnclaimedAttempt:rnSweep.attemptId expectedState:SeafResumableStateFinalPending reason:@"backup-target-changed" now:sweepNow],
          @"state mismatch rejected");
    CHECK([b abandonUnclaimedAttempt:rnSweep.attemptId expectedState:SeafResumableStateRenamePending reason:@"backup-target-changed" now:sweepNow],
          @"unclaimed RenamePending abandoned");
    CHECK([a recordWithAttemptId:rnSweep.attemptId].state == SeafResumableStateAbandoned, @"rnSweep state is Abandoned");

    SeafResumableUploadRecord *liveSweep = NewRecord(@"live-sweep", @"ls.bin", @"run-live");
    liveSweep.state = SeafResumableStateFinalPending;
    liveSweep.stagingName = @".seafile-upload-ls";
    CHECK([a insertAttempt:liveSweep replaced:nil] == SeafResumableClaimGranted, @"insert liveSweep");
    CHECK(![b abandonUnclaimedAttempt:liveSweep.attemptId expectedState:SeafResumableStateFinalPending reason:@"backup-target-changed" now:[NSDate date].timeIntervalSince1970],
          @"live attempt is not abandoned");
    CHECK([a recordWithAttemptId:liveSweep.attemptId].state == SeafResumableStateFinalPending, @"liveSweep remains FinalPending");
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"resumable-logic-tests"];
        if (argc > 1) dir = [NSString stringWithUTF8String:argv[1]];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        testNaming();
        testProbe();
        testAlignment();
        testChunk();
        testFinalAndRename();
        testProbeWindow();
        testSweepPolicy();
        testStore(dir);
        testStoreMigration(dir);
        testBuilder(dir);
        testStatusClasses();
        testCooldownPolicy();
        testBudgetPolicy();
        testHardeningStore(dir);
        testHardeningMigration(dir);
        testContentCompare(dir);
        testRangeResponse();
        testPermanentUploadErrors();
        testReviewFixes(dir);
        testPR564Fixes(dir);
        testPR564StoreFixes(dir);
        NSLog(@"%d checks, %d failures", gChecks, gFailures);
        return gFailures == 0 ? 0 : 1;
    }
}
