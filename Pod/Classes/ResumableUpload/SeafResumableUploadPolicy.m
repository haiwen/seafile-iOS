//
//  SeafResumableUploadPolicy.m
//  Seafile
//

#import "SeafResumableUploadPolicy.h"
#import <Security/Security.h>

static NSString * const kAFResponseDataKey = @"com.alamofire.serialization.response.error.data";
static NSString * const kAFResponseKey = @"com.alamofire.serialization.response.error.response";

@implementation SeafResumableProbeResult
+ (instancetype)resultWithKind:(SeafResumableProbeKind)kind uploadedBytes:(long long)bytes
{
    SeafResumableProbeResult *r = [SeafResumableProbeResult new];
    r->_kind = kind;
    r->_uploadedBytes = bytes;
    return r;
}
- (NSString *)description
{
    return [NSString stringWithFormat:@"<probe kind=%ld bytes=%lld>", (long)_kind, _uploadedBytes];
}
@end

@implementation SeafResumableChunkResult
+ (instancetype)resultWithOutcome:(SeafResumableChunkOutcome)outcome status:(NSInteger)status
{
    return [self resultWithOutcome:outcome status:status name:nil fileId:nil size:-1];
}
+ (instancetype)resultWithOutcome:(SeafResumableChunkOutcome)outcome status:(NSInteger)status
                             name:(NSString *)name fileId:(NSString *)fileId size:(long long)size
{
    SeafResumableChunkResult *r = [SeafResumableChunkResult new];
    r->_outcome = outcome;
    r->_status = status;
    r->_committedName = [name copy];
    r->_committedId = [fileId copy];
    r->_committedSize = size;
    return r;
}
- (NSString *)description
{
    return [NSString stringWithFormat:@"<chunk outcome=%ld status=%ld name=%@ size=%lld>",
            (long)_outcome, (long)_status, _committedName, _committedSize];
}
@end

@implementation SeafResumableUploadPolicy

#pragma mark - Eligibility and naming

+ (BOOL)shouldSegmentFileOfSize:(long long)size
{
    return SeafResumableUploadEnabled && size > SeafResumableMinFileSize;
}

+ (NSString *)stagingNameForTargetName:(NSString *)targetName randomHex:(NSString *)randomHex
{
    NSString *ext = targetName.pathExtension;
    BOOL keepExt = ext.length > 0 && ext.length <= 16;
    if (keepExt) {
        NSCharacterSet *allowed = [NSCharacterSet alphanumericCharacterSet];
        for (NSUInteger i = 0; i < ext.length; i++) {
            unichar c = [ext characterAtIndex:i];
            if (c > 127 || ![allowed characterIsMember:c]) { keepExt = NO; break; }
        }
    }
    NSString *base = [SeafResumableStagingPrefix stringByAppendingString:randomHex];
    return keepExt ? [base stringByAppendingPathExtension:ext] : base;
}

+ (NSString *)stagingNameForTargetName:(NSString *)targetName
{
    uint8_t bytes[8];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) {
        arc4random_buf(bytes, sizeof(bytes));
    }
    NSMutableString *hex = [NSMutableString stringWithCapacity:16];
    for (size_t i = 0; i < sizeof(bytes); i++) [hex appendFormat:@"%02x", bytes[i]];
    return [self stagingNameForTargetName:targetName randomHex:hex];
}

/// Only what -stagingNameForTargetName: makes (prefix, 16 lowercase hex digits,
/// the kept extension), or the server's auto-renamed form of it ("… (2).mov").
/// The prefix alone is a name anyone can give a file, and listings hide staging
/// names (PR #564 review).
+ (BOOL)isStagingName:(NSString *)name
{
    if (![name hasPrefix:SeafResumableStagingPrefix]) return NO;
    static NSRegularExpression *pattern;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *prefix = [NSRegularExpression escapedPatternForString:SeafResumableStagingPrefix];
        NSString *source = [NSString stringWithFormat:@"^%@[0-9a-f]{16}( \\([0-9]+\\))?(\\.[A-Za-z0-9]{1,16})?\\z", prefix];
        pattern = [NSRegularExpression regularExpressionWithPattern:source options:0 error:nil];
    });
    return [pattern numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] == 1;
}

+ (NSString *)normalizedName:(NSString *)name
{
    return name.precomposedStringWithCanonicalMapping ?: @"";
}

+ (NSString *)lastModifyStringForDate:(NSDate *)date
{
    if (!date) return nil;
    static NSDateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ssZZZZZ";
    });
    @synchronized (formatter) {
        return [formatter stringFromDate:date];
    }
}

+ (long long)segmentCountForFileSize:(long long)fileSize chunkSize:(long long)chunkSize
{
    if (fileSize <= 0 || chunkSize <= 0) return 0;
    return (fileSize + chunkSize - 1) / chunkSize;
}

+ (long long)segmentEndForStart:(long long)start fileSize:(long long)fileSize chunkSize:(long long)chunkSize
{
    return MIN(start + chunkSize, fileSize) - 1;
}

#pragma mark - Query decision table

+ (BOOL)acceptsByteRanges:(NSString *)headerValue
{
    if (headerValue.length == 0) return NO;
    for (NSString *token in [headerValue componentsSeparatedByString:@","]) {
        NSString *t = [token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([t caseInsensitiveCompare:@"bytes"] == NSOrderedSame) return YES;
    }
    return NO;
}

+ (SeafResumableProbeResult *)interpretProbeWithStatus:(NSInteger)status
                                          acceptRanges:(NSString *)acceptRanges
                                                  body:(id)body
                                                 error:(NSError *)error
{
    if ([self isCancellationError:error]) {
        return [SeafResumableProbeResult resultWithKind:SeafResumableProbeCancelled uploadedBytes:0];
    }
    // No HTTP answer at all, a server-side failure or a timeout: try again later.
    switch ([self statusClassForStatus:status]) {
        case SeafResumableStatusTransient:
            return [SeafResumableProbeResult resultWithKind:SeafResumableProbeTransient uploadedBytes:0];
        case SeafResumableStatusThrottled:
            return [SeafResumableProbeResult resultWithKind:SeafResumableProbeThrottled uploadedBytes:0];
        case SeafResumableStatusUnauthorized:
            return [SeafResumableProbeResult resultWithKind:SeafResumableProbeUnauthorized uploadedBytes:0];
        case SeafResumableStatusOther:
            break;
    }
    if (status == 404) {
        // seahub answers a missing library or folder with {"error_msg": …}; a
        // 404 without it comes from elsewhere: a route that is not there, a proxy.
        id message = [body isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)body)[@"error_msg"] : nil;
        SeafResumableProbeKind kind = [message isKindOfClass:[NSString class]] ? SeafResumableProbeTerminal : SeafResumableProbeUnsupported;
        return [SeafResumableProbeResult resultWithKind:kind uploadedBytes:0];
    }
    if (status < 200 || status >= 300) {
        return [SeafResumableProbeResult resultWithKind:SeafResumableProbeInvalid uploadedBytes:0];
    }
    if (![body isKindOfClass:[NSDictionary class]]) {
        return [SeafResumableProbeResult resultWithKind:SeafResumableProbeInvalid uploadedBytes:0];
    }
    id value = ((NSDictionary *)body)[@"uploadedBytes"];
    if (![value isKindOfClass:[NSNumber class]] || CFNumberIsFloatType((__bridge CFNumberRef)value)) {
        return [SeafResumableProbeResult resultWithKind:SeafResumableProbeInvalid uploadedBytes:0];
    }
    long long bytes = [value longLongValue];
    if (bytes < 0) {
        return [SeafResumableProbeResult resultWithKind:SeafResumableProbeInvalid uploadedBytes:0];
    }
    if (![self acceptsByteRanges:acceptRanges]) {
        return [SeafResumableProbeResult resultWithKind:SeafResumableProbeNotEnabled uploadedBytes:bytes];
    }
    return [SeafResumableProbeResult resultWithKind:SeafResumableProbeSupported uploadedBytes:bytes];
}

+ (SeafResumableAlignment)alignServerOffset:(long long)serverOffset
                            confirmedOffset:(long long)confirmedOffset
                                inflightEnd:(long long)inflightEnd
                               inflightHash:(NSString *)inflightHash
                          localInflightHash:(NSString *)localInflightHash
                                   fileSize:(long long)fileSize
                               finalPending:(BOOL)finalPending
{
    if (finalPending && serverOffset == fileSize) {
        return SeafResumableAlignCommitting;
    }
    if (serverOffset == confirmedOffset && serverOffset < fileSize) {
        return SeafResumableAlignContinue;
    }
    if (inflightEnd > confirmedOffset && serverOffset == inflightEnd && inflightEnd < fileSize) {
        if (inflightHash.length > 0 && [inflightHash isEqualToString:localInflightHash]) {
            return SeafResumableAlignAdvanceInflight;
        }
        return SeafResumableAlignContentChanged;
    }
    return SeafResumableAlignUntrusted;
}

#pragma mark - Segment responses

+ (BOOL)isCancellationError:(NSError *)error
{
    return [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
}

+ (NSString *)bodyStringFromResponseObject:(id)responseObject error:(NSError *)error
{
    if ([responseObject isKindOfClass:[NSString class]]) return responseObject;
    if ([responseObject isKindOfClass:[NSDictionary class]]) {
        id msg = ((NSDictionary *)responseObject)[@"error"] ?: ((NSDictionary *)responseObject)[@"error_msg"];
        if ([msg isKindOfClass:[NSString class]]) return msg;
    }
    // Plain-text 4xx responses under AFJSONResponseSerializer sit inside NSUnderlyingErrorKey.
    NSError *e = error;
    for (int depth = 0; e && depth < 3; depth++) {
        NSData *data = e.userInfo[kAFResponseDataKey];
        if ([data isKindOfClass:[NSData class]] && data.length > 0) {
            return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        }
        id underlying = e.userInfo[NSUnderlyingErrorKey];
        e = [underlying isKindOfClass:[NSError class]] ? underlying : nil;
    }
    return nil;
}

+ (BOOL)body:(NSString *)body contains:(NSString *)needle
{
    return body.length > 0 && [body rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}

+ (BOOL)isTerminalStatus:(NSInteger)status bodyString:(NSString *)bodyString
{
    switch (status) {
        case 440: // invalid file name
        case 442: // file too large
        case 443: // out of quota
        case 404:
            return YES;
        case 403:
            return ![self body:bodyString contains:@"Access token not found"];
        case 400:
            return [self body:bodyString contains:@"Parent dir doesn't exist"];
        default:
            return NO;
    }
}

+ (BOOL)isPermanentUploadError:(NSError *)error
{
    // The response sits on the AFNetworking error, one level down when the body was plain text.
    NSError *e = error;
    for (int depth = 0; e && depth < 2; depth++) {
        id response = e.userInfo[kAFResponseKey];
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
            NSString *body = [self bodyStringFromResponseObject:nil error:e];
            return status == 507 || [self isTerminalStatus:status bodyString:body]
                || (status == 520 && [self body:body contains:@"quota"]);
        }
        id underlying = e.userInfo[NSUnderlyingErrorKey];
        e = [underlying isKindOfClass:[NSError class]] ? underlying : nil;
    }
    return NO;
}

/// `name` as committed for staging name `staging`: exact, or the server's auto-renamed `base (n).ext`.
+ (BOOL)isCommittedName:(NSString *)name forStagingName:(NSString *)staging
{
    if (![self isStagingName:staging] || name.length == 0) return NO;
    if ([name isEqualToString:staging]) return YES;
    return [self isName:name candidateForTarget:staging];
}

+ (BOOL)isFileId:(id)value
{
    if (![value isKindOfClass:[NSString class]]) return NO;
    NSString *s = value;
    if (s.length != 40) return NO;
    NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"];
    return [s stringByTrimmingCharactersInSet:hex].length == 0;
}

+ (SeafResumableChunkResult *)committedResultFromBody:(id)body status:(NSInteger)status
{
    NSDictionary *entry = nil;
    if ([body isKindOfClass:[NSArray class]] && [(NSArray *)body count] == 1
        && [((NSArray *)body).firstObject isKindOfClass:[NSDictionary class]]) {
        entry = ((NSArray *)body).firstObject;
    }
    if (!entry) return nil;
    id name = entry[@"name"];
    id fileId = entry[@"id"];
    id size = entry[@"size"];
    if (![name isKindOfClass:[NSString class]] || ![size isKindOfClass:[NSNumber class]]) return nil;
    return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkCommitted status:status
                                                  name:name fileId:[fileId isKindOfClass:[NSString class]] ? fileId : nil
                                                  size:[size longLongValue]];
}

+ (SeafResumableChunkResult *)classifyChunkResponseWithStatus:(NSInteger)status
                                                         body:(id)body
                                                   bodyString:(NSString *)bodyString
                                                        error:(NSError *)error
                                                       isLast:(BOOL)isLast
                                                     fileSize:(long long)fileSize
                                                  stagingName:(NSString *)stagingName
{
    if ([self isCancellationError:error]) {
        return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkCancelled status:status];
    }
    // No HTTP answer, a gateway/server failure, or a 408 (a proxy may answer it
    // after forwarding the whole request): on the final segment the server may
    // still be committing, so the outcome is unknown (hardening plan §3.4).
    switch ([self statusClassForStatus:status]) {
        case SeafResumableStatusTransient:
            return [SeafResumableChunkResult resultWithOutcome:isLast ? SeafResumableChunkUncertain : SeafResumableChunkTransient
                                                        status:status];
        case SeafResumableStatusThrottled:
            return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkThrottled status:status];
        case SeafResumableStatusUnauthorized:
            return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkUnauthorized status:status];
        case SeafResumableStatusOther:
            break;
    }
    if (status >= 400) {
        // Any other 4xx comes from the server before anything is committed (plan §6.3).
        if (status == 400 && [self body:bodyString contains:@"Upload offset is invalid"]) {
            return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkOffsetMismatch status:status];
        }
        if (status == 403 && [self body:bodyString contains:@"Access token not found"]) {
            return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkTokenExpired status:status];
        }
        if ([self isTerminalStatus:status bodyString:bodyString]) {
            return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkTerminal status:status];
        }
        return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkFallback status:status];
    }
    if (status < 200 || status >= 300) {
        return [SeafResumableChunkResult resultWithOutcome:isLast ? SeafResumableChunkUncertain : SeafResumableChunkTransient
                                                    status:status];
    }

    SeafResumableChunkResult *committed = [self committedResultFromBody:body status:status];
    if (!isLast) {
        if ([body isKindOfClass:[NSDictionary class]]
            && [((NSDictionary *)body)[@"success"] isKindOfClass:[NSNumber class]]
            && [((NSDictionary *)body)[@"success"] boolValue]) {
            return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkAccepted status:status];
        }
        // A commit answer is proof the server took this segment as a whole file.
        if (committed) {
            return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkHeaderIgnored status:status
                                                          name:committed.committedName fileId:committed.committedId
                                                          size:committed.committedSize];
        }
        // Cut off or unreadable: not proof of anything (hardening plan §3.9).
        return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkUncertainMiddle status:status];
    }

    if (!committed) {
        return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkUncertain status:status];
    }
    // Whose file it is first, then its size: a commit under another name is
    // confirmed, never taken for this attempt's (hardening plan §3.9).
    if (![self isFileId:committed.committedId] || ![self isCommittedName:committed.committedName forStagingName:stagingName]) {
        return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkUncertain status:status];
    }
    if (committed.committedSize != fileSize) {
        return [SeafResumableChunkResult resultWithOutcome:SeafResumableChunkHeaderIgnored status:status
                                                      name:committed.committedName fileId:committed.committedId
                                                      size:committed.committedSize];
    }
    return committed;
}

#pragma mark - Final segment confirmation

#pragma mark - Status classes, cooldown and budgets (hardening plan §3.1–§3.4)

+ (SeafResumableStatusClass)statusClassForStatus:(NSInteger)status
{
    if (status == 0 || status >= 500 || status == 408) return SeafResumableStatusTransient;
    if (status == 429) return SeafResumableStatusThrottled;
    if (status == 401) return SeafResumableStatusUnauthorized;
    return SeafResumableStatusOther;
}

+ (NSTimeInterval)throttleDelayForRetryAfter:(NSString *)value streak:(NSInteger)streak now:(NSDate *)now
{
    NSString *trimmed = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSTimeInterval seconds = -1;
    if (trimmed.length > 0) {
        NSScanner *scanner = [NSScanner scannerWithString:trimmed];
        long long number = 0;
        if ([scanner scanLongLong:&number] && scanner.isAtEnd) {
            seconds = (NSTimeInterval)number;
        } else {
            static NSDateFormatter *formatter;
            static dispatch_once_t onceToken;
            dispatch_once(&onceToken, ^{
                formatter = [[NSDateFormatter alloc] init];
                formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
                formatter.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"GMT"];
                formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss zzz";
            });
            NSDate *date = nil;
            @synchronized (formatter) { date = [formatter dateFromString:trimmed]; }
            if (date) seconds = [date timeIntervalSinceDate:now ?: [NSDate date]];
        }
    }
    if (seconds >= 0) return MIN(MAX(seconds, 5), 3600);
    NSInteger n = MAX(streak, 1);
    return n > 5 ? 600 : MIN(30.0 * (double)(1 << (n - 1)), 600);
}

+ (NSTimeInterval)outerRetryDelayForRetryAfter:(NSTimeInterval)retryAfter
{
    return MIN(MAX(retryAfter, 5), 120);
}

+ (NSString *)contentKeyForFileSize:(long long)fileSize lastModify:(NSString *)lastModify chunkSize:(long long)chunkSize
{
    return [NSString stringWithFormat:@"%lld|%@|%lld", fileSize, lastModify ?: @"", chunkSize];
}

+ (NSTimeInterval)rebuildDelayAfterFailures:(NSInteger)failures
{
    if (failures <= 0) return 0;
    if (failures == 1) return 10 * 60;
    if (failures == 2) return 60 * 60;
    return 24 * 3600;
}

+ (SeafResumableRebuildDecision)rebuildDecisionWithFailures:(NSInteger)failures
                                              nextAllowedAt:(NSTimeInterval)nextAllowedAt
                                                        now:(NSTimeInterval)now
                                                 retryAfter:(NSTimeInterval *)retryAfter
{
    if (failures >= [self maxRebuildFailures]) return SeafResumableRebuildExhausted;
    if (failures > 0 && now < nextAllowedAt) {
        if (retryAfter) *retryAfter = nextAllowedAt - now;
        return SeafResumableRebuildWait;
    }
    return SeafResumableRebuildAllowed;
}

+ (NSInteger)maxRebuildFailures { return 3; }

+ (NSTimeInterval)finalPollIntervalAfter:(NSInteger)polls
{
    if (polls <= 0) return 10;
    if (polls == 1) return 20;
    if (polls == 2) return 40;
    return 60;
}

#pragma mark - Recovery checks

+ (BOOL)digestCoverageForRecord:(SeafResumableUploadRecord *)r hashCount:(NSInteger *)hashCount inflight:(BOOL *)inflight
{
    long long chunk = r.chunkSize;
    if (chunk <= 0 || r.fileSize <= 0) return NO;
    long long confirmedSegments = (r.confirmedOffset + chunk - 1) / chunk;
    long long count = (long long)r.chunkHashes.count;
    BOOL withInflight = NO;
    long long required;
    switch (r.state) {
        case SeafResumableStateUploading:
            required = confirmedSegments;
            break;
        case SeafResumableStateFinalPending:
            // The final segment's hash is still in inflightHash, not in chunkHashes.
            required = confirmedSegments;
            withInflight = YES;
            if (r.inflightHash.length == 0 || r.inflightEnd != r.fileSize || r.inflightEnd <= r.confirmedOffset) return NO;
            break;
        default:
            required = [self segmentCountForFileSize:r.fileSize chunkSize:chunk];
            break;
    }
    if (count != required) return NO;
    if (hashCount) *hashCount = (NSInteger)required;
    if (inflight) *inflight = withInflight;
    return YES;
}

+ (SeafResumableReceiptUse)receiptUseForMatch:(SeafResumableContentMatch)match hasContent:(BOOL)hasContent
{
    // A re-import without content is matched by name and oid, as before.
    if (!hasContent) return SeafResumableReceiptAdopt;
    switch (match) {
        case SeafResumableContentSame: return SeafResumableReceiptAdopt;
        case SeafResumableContentDifferent: return SeafResumableReceiptUploadNew;
        case SeafResumableContentUnknown: return SeafResumableReceiptRetryLater;
    }
    return SeafResumableReceiptRetryLater;
}

#pragma mark - Range reads

+ (BOOL)isRangeResponseWithStatus:(NSInteger)status
                     contentRange:(NSString *)contentRange
                   expectedLength:(long long)expectedLength
                           offset:(long long)offset
                           length:(NSUInteger)length
{
    if (status != 206) return NO;
    if (expectedLength > (long long)length) return NO;
    // "bytes first-last/total" (total may be "*").
    NSString *value = [contentRange stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (![value.lowercaseString hasPrefix:@"bytes "]) return NO;
    NSString *spec = [value substringFromIndex:6];
    NSRange slash = [spec rangeOfString:@"/"];
    if (slash.location == NSNotFound) return NO;
    NSArray<NSString *> *bounds = [[spec substringToIndex:slash.location] componentsSeparatedByString:@"-"];
    if (bounds.count != 2) return NO;
    long long first = 0, last = 0;
    NSScanner *a = [NSScanner scannerWithString:bounds[0]], *b = [NSScanner scannerWithString:bounds[1]];
    if (![a scanLongLong:&first] || !a.isAtEnd || ![b scanLongLong:&last] || !b.isAtEnd) return NO;
    return first == offset && last == offset + (long long)length - 1;
}

#pragma mark - Final segment confirmation

+ (SeafResumableFinalResolution)resolveFinalWithStagingExists:(BOOL)stagingExists
                                                  stagingSize:(long long)stagingSize
                                                 serverOffset:(long long)serverOffset
                                              confirmedOffset:(long long)confirmedOffset
                                                     fileSize:(long long)fileSize
                                         secondsSinceFinalSent:(NSTimeInterval)elapsed
{
    if (stagingExists) {
        return stagingSize == fileSize ? SeafResumableFinalCommitted : SeafResumableFinalDeleteGarbage;
    }
    if (serverOffset == fileSize) return SeafResumableFinalWait;
    if (serverOffset == confirmedOffset && serverOffset > 0) {
        return elapsed < 600 ? SeafResumableFinalWait : SeafResumableFinalResend;
    }
    if (serverOffset == 0) return SeafResumableFinalRecheck;
    return SeafResumableFinalNewAttempt;
}

#pragma mark - Rename confirmation

+ (BOOL)isName:(NSString *)name candidateForTarget:(NSString *)target
{
    if (name.length == 0 || target.length == 0) return NO;
    if ([name isEqualToString:target]) return YES;
    NSString *ext = target.pathExtension;
    NSString *base = ext.length > 0 ? [target stringByDeletingPathExtension] : target;
    NSString *suffix = ext.length > 0 ? [@"." stringByAppendingString:ext] : @"";
    NSString *prefix = [base stringByAppendingString:@" ("];
    if (![name hasPrefix:prefix] || ![name hasSuffix:[@")" stringByAppendingString:suffix]]) return NO;
    NSUInteger start = prefix.length;
    NSUInteger end = name.length - suffix.length - 1;
    if (end <= start) return NO;
    NSString *digits = [name substringWithRange:NSMakeRange(start, end - start)];
    return [digits stringByTrimmingCharactersInSet:[NSCharacterSet decimalDigitCharacterSet]].length == 0;
}

+ (NSDictionary<NSString *, NSString *> *)renameSnapshotFromListing:(NSArray<NSDictionary *> *)listing
                                                         targetName:(NSString *)targetName
{
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in listing) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = entry[@"name"];
        NSString *fileId = entry[@"id"];
        if (![name isKindOfClass:[NSString class]]) continue;
        name = [self normalizedName:name];
        if ([self isName:name candidateForTarget:targetName]) {
            snapshot[name] = [fileId isKindOfClass:[NSString class]] ? fileId : @"";
        }
    }
    return snapshot;
}

+ (SeafResumableRenameResolution)resolveRenameWithStagingExists:(BOOL)stagingExists
                                                        listing:(NSArray<NSDictionary *> *)listing
                                                       snapshot:(NSDictionary<NSString *, NSString *> *)snapshot
                                                     targetName:(NSString *)targetName
                                                            oid:(NSString *)oid
                                                  publishedName:(NSString **)publishedName
{
    if (stagingExists) return SeafResumableRenameRetry;
    NSDictionary *now = [self renameSnapshotFromListing:listing targetName:targetName];
    // Prefer the exact target name, then the lowest-numbered auto-renamed form.
    NSArray *names = [now.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        if ([a isEqualToString:targetName]) return NSOrderedAscending;
        if ([b isEqualToString:targetName]) return NSOrderedDescending;
        return [a compare:b options:NSNumericSearch];
    }];
    for (NSString *name in names) {
        if (![now[name] isEqualToString:oid]) continue;
        if ([snapshot[name] isEqualToString:oid]) continue; // was already there before the rename
        if (publishedName) *publishedName = name;
        return SeafResumableRenamePublished;
    }
    return SeafResumableRenameLost;
}

#pragma mark - Sweeping

+ (NSTimeInterval)recordLifetime { return 7 * 24 * 3600; }
+ (NSTimeInterval)takeOverAfter { return 24 * 3600; }

+ (SeafResumableSweepAction)sweepActionForRecord:(SeafResumableUploadRecord *)r
                                            live:(BOOL)live
                                             now:(NSTimeInterval)now
                                          reason:(NSString **)reason
{
    NSTimeInterval age = now - r.updatedAt;
    switch (r.state) {
        case SeafResumableStateDone:
            return age > [self recordLifetime] ? SeafResumableSweepDeleteRecord : SeafResumableSweepNone;
        case SeafResumableStateAbandoned:
            return r.stagingCommitted ? SeafResumableSweepDeleteStaging : SeafResumableSweepDeleteRecord;
        default:
            break;
    }
    if (live) return SeafResumableSweepNone;
    if (age > [self recordLifetime]) {
        if (reason) *reason = @"expired";
        return SeafResumableSweepAbandon;
    }
    // A share-extension task never runs again; any other task gets a day to come back itself.
    BOOL orphan = [r.entry isEqualToString:SeafResumableEntryShare];
    BOOL waited = orphan || age >= [self takeOverAfter];
    // Finishing needs no source file once the spot-check windows are saved.
    BOOL finishable = r.state == SeafResumableStateFinalPending || r.state == SeafResumableStateRenamePending
        || (r.state == SeafResumableStateCommitted && (r.verified || r.probeWindows != nil));
    if (finishable && waited) return SeafResumableSweepFinish;
    if (orphan && age >= [self takeOverAfter]) {
        if (reason) *reason = @"sweep-orphaned";
        return SeafResumableSweepAbandon;
    }
    return SeafResumableSweepNone;
}

@end
