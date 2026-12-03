//
//  SeafConnection+ResumableUpload.m
//  Seafile
//

#import "SeafConnection+ResumableUpload.h"
#import "SeafResumableUploadDefines.h"
#import "SeafResumableUploadStore.h"
#import "SeafResumableUploadPolicy.h"
#import "ExtentedString.h"
#import "Debug.h"

/// The answer given in place of a request that does not go out (cooldown, Debug faults).
static NSHTTPURLResponse *SeafSyntheticResponse(NSURL *url, NSInteger status, NSDictionary *headers)
{
    return [[NSHTTPURLResponse alloc] initWithURL:url ?: [NSURL URLWithString:@"https://localhost/"]
                                       statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:headers];
}

#if DEBUG
static NSHTTPURLResponse *SeafFaultResponse(NSURL *url, NSInteger status, NSDictionary *headers)
{
    return SeafSyntheticResponse(url, status, headers);
}

static NSError *SeafFaultHTTPError(NSInteger status)
{
    return [NSError errorWithDomain:SeafResumableErrorDomain code:SeafResumableErrorRetryable
                           userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Fault: HTTP %ld", (long)status],
                                      @"HTTPStatus": @(status)}];
}

static NSError *SeafFaultNetworkError(NSInteger code)
{
    return [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: @"Fault: network"}];
}
#endif

@implementation SeafConnection (ResumableUpload)

/// A response for a request that must not go out, else nil. Every resumable
/// request asks first, so a cooldown written by any session or process stops
/// all of them before their next request (hardening plan §3.4). The answer goes
/// to the request's completion as if it came from the server.
- (NSHTTPURLResponse *)resumable_blockedResponseForURL:(NSURL *)url
{
    SeafResumableUploadStore *store = [SeafResumableUploadStore sharedStore];
    NSString *account = self.accountIdentifier;
    if (store && account.length > 0) {
        NSTimeInterval left = [store throttledUntilForAccount:account streak:NULL] - [NSDate date].timeIntervalSince1970;
        if (left > 0) {
            return SeafSyntheticResponse(url, 429, @{@"Retry-After": [NSString stringWithFormat:@"%.0f", ceil(left)]});
        }
    }
#if DEBUG
    // Faults stand for the server's own 429, so they start a cooldown like one.
    NSInteger count = [SeafResumableFaults nextCount:@"requests"];
    NSInteger first = [SeafResumableFaults intValue:@"throttle" fallback:0];
    NSInteger once = [SeafResumableFaults intValue:@"throttle-once-after" fallback:0];
    NSHTTPURLResponse *fault = nil;
    if (first > 0 && count <= first) fault = SeafFaultResponse(url, 429, @{@"Retry-After": @"60"});
    else if (once > 0 && count == once) fault = SeafFaultResponse(url, 429, @{@"Retry-After": @"120"});
    if (fault) {
        [self resumable_noteResponse:fault];
        return fault;
    }
#endif
    return nil;
}

/// Every answer of a resumable request passes here: a 429 starts or extends the
/// account's cooldown, a success ends a run of 429s.
- (void)resumable_noteResponse:(NSURLResponse *)response
{
    if (![response isKindOfClass:[NSHTTPURLResponse class]]) return;
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    SeafResumableUploadStore *store = [SeafResumableUploadStore sharedStore];
    NSString *account = self.accountIdentifier;
    if (!store || account.length == 0) return;
    if (http.statusCode == 429) {
        NSString *retryAfter = [http valueForHTTPHeaderField:@"Retry-After"];
        NSTimeInterval until = [store noteThrottledForAccount:account delay:^NSTimeInterval(NSInteger streak) {
            return [SeafResumableUploadPolicy throttleDelayForRetryAfter:retryAfter streak:streak now:nil];
        }];
        Warning("[ResumableUpload] throttled (Retry-After %@), account cools down until %@", retryAfter ?: @"-",
                [NSDate dateWithTimeIntervalSince1970:until]);
    } else if (http.statusCode >= 200 && http.statusCode < 300) {
        NSInteger streak = 0;
        [store throttledUntilForAccount:account streak:&streak];
        if (streak > 0) [store clearThrottleStreakForAccount:account];
    }
}

/// Runs `answer` on the main queue with the blocked response, like a real completion.
- (BOOL)resumable_answerIfBlocked:(NSString *)relativeURL answer:(void (^)(NSHTTPURLResponse *response, NSError *error))answer
{
    NSURL *url = [NSURL URLWithString:relativeURL relativeToURL:[NSURL URLWithString:self.address ?: @""]];
    NSHTTPURLResponse *blocked = [self resumable_blockedResponseForURL:url];
    if (!blocked) return NO;
    NSError *error = [NSError errorWithDomain:SeafResumableErrorDomain code:SeafResumableErrorRetryable
                                     userInfo:@{NSLocalizedDescriptionKey: @"Request not sent",
                                                @"HTTPStatus": @(blocked.statusCode)}];
    dispatch_async(dispatch_get_main_queue(), ^{ answer(blocked, error); });
    return YES;
}

- (BOOL)isResumableUploadSupported
{
    if (!SeafResumableUploadEnabled) return NO;
    if (![self isServerVersionAtLeast:@"7.0.0"]) return NO;
    SeafResumableUploadStore *store = [SeafResumableUploadStore sharedStore];
    if (!store || self.accountIdentifier.length == 0) return NO;
    return ![store isSegmentingDisabledForAccount:self.accountIdentifier serverVersion:self.serverVersion];
}

- (NSURLSessionDataTask *)resumable_uploadedBytesInRepo:(NSString *)repoId
                                              parentDir:(NSString *)parentDir
                                               fileName:(NSString *)fileName
                                             lastModify:(NSString *)lastModify
                                             completion:(void (^)(NSInteger, NSString *, id, NSError *))completion
{
    NSMutableString *url = [NSMutableString stringWithFormat:API_URL_V21"/repos/%@/file-uploaded-bytes/?parent_dir=%@&file_name=%@",
                            repoId, parentDir.escapedUrl, fileName.escapedUrl];
    if (lastModify.length > 0) {
        // 13.0.29 reads last_modify, master reads file_mtime; older servers ignore both.
        [url appendFormat:@"&last_modify=%@&file_mtime=%@", lastModify.escapedUrl, lastModify.escapedUrl];
    }
    if ([self resumable_answerIfBlocked:url answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(response.statusCode, nil, nil, error);
    }]) return nil;
#if DEBUG
    // PR #564 review: a deployment (or proxy) without the query route answers 404, not seahub's JSON.
    if ([SeafResumableFaults isOn:@"query-404-no-route"]) {
        NSLog(@"[ResumableUpload] fault query-404-no-route fired");
        dispatch_async(dispatch_get_main_queue(), ^{ completion(404, nil, nil, SeafFaultHTTPError(404)); });
        return nil;
    }
#endif
    return [self sendRequest:url success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        [self resumable_noteResponse:response];
        completion(response.statusCode, [response valueForHTTPHeaderField:@"Accept-Ranges"], JSON, nil);
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
        [self resumable_noteResponse:response];
        completion(response.statusCode, [response valueForHTTPHeaderField:@"Accept-Ranges"], JSON, error);
    }];
}

- (NSURLSessionDataTask *)resumable_uploadLinkInRepo:(NSString *)repoId
                                           parentDir:(NSString *)parentDir
                                          completion:(void (^)(NSString *, NSInteger, NSError *))completion
{
    NSString *url = [NSString stringWithFormat:API_URL"/repos/%@/upload-link/?p=%@", repoId, parentDir.escapedUrl];
    if ([self resumable_answerIfBlocked:url answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(nil, response.statusCode, error);
    }]) return nil;
    return [self sendRequest:url success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        [self resumable_noteResponse:response];
        if ([JSON isKindOfClass:[NSString class]] && [(NSString *)JSON length] > 0) {
            completion(JSON, response.statusCode, nil);
        } else {
            completion(nil, response.statusCode, [NSError errorWithDomain:SeafResumableErrorDomain code:SeafResumableErrorRetryable
                                                                 userInfo:@{NSLocalizedDescriptionKey: @"Invalid upload link"}]);
        }
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
        [self resumable_noteResponse:response];
        completion(nil, response.statusCode, error);
    }];
}

- (NSString *)resumable_fileURLForRepo:(NSString *)repoId path:(NSString *)path
{
    return [NSString stringWithFormat:API_URL_V21"/repos/%@/file/?p=%@", repoId, path.escapedUrl];
}

- (NSURLSessionDataTask *)resumable_fileInfoInRepo:(NSString *)repoId
                                              path:(NSString *)path
                                        completion:(void (^)(NSInteger, NSDictionary *, NSError *))completion
{
    NSString *url = [self resumable_fileURLForRepo:repoId path:path];
    if ([self resumable_answerIfBlocked:url answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(response.statusCode, nil, error);
    }]) return nil;
    return [self sendRequest:url
                     success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        [self resumable_noteResponse:response];
        completion(response.statusCode, [JSON isKindOfClass:[NSDictionary class]] ? JSON : nil, nil);
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
        [self resumable_noteResponse:response];
        completion(response.statusCode, nil, error);
    }];
}

- (NSURLSessionDataTask *)resumable_listDirInRepo:(NSString *)repoId
                                             path:(NSString *)path
                                       completion:(void (^)(NSInteger, NSArray<NSDictionary *> *, NSError *))completion
{
    NSString *url = [NSString stringWithFormat:API_URL"/repos/%@/dir/?p=%@", repoId, path.escapedUrl];
    if ([self resumable_answerIfBlocked:url answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(response.statusCode, nil, error);
    }]) return nil;
    return [self sendRequest:url success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        [self resumable_noteResponse:response];
        completion(response.statusCode, [JSON isKindOfClass:[NSArray class]] ? JSON : nil, nil);
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
        [self resumable_noteResponse:response];
        completion(response.statusCode, nil, error);
    }];
}

- (NSURLSessionDataTask *)resumable_renameFileInRepo:(NSString *)repoId
                                                path:(NSString *)path
                                             newName:(NSString *)newName
                                          completion:(void (^)(NSInteger, NSDictionary *, NSError *))completion
{
    NSString *form = [NSString stringWithFormat:@"operation=rename&newname=%@", newName.escapedPostForm];
    NSString *url = [self resumable_fileURLForRepo:repoId path:path];
    if ([self resumable_answerIfBlocked:url answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(response.statusCode, nil, error);
    }]) return nil;
    void (^answer)(NSInteger, NSDictionary *, NSError *) = completion;
#if DEBUG
    // The rename reaches the server; only its answer is replaced.
    if ([SeafResumableFaults isOn:@"rename-response-lost"]) {
        answer = ^(NSInteger status, NSDictionary *info, NSError *error) {
            if (status >= 200 && status < 300) completion(0, nil, SeafFaultNetworkError(NSURLErrorNetworkConnectionLost));
            else completion(status, info, error);
        };
    } else if ([SeafResumableFaults isOn:@"rename-408"]) {
        answer = ^(NSInteger status, NSDictionary *info, NSError *error) {
            completion(408, nil, SeafFaultHTTPError(408));
        };
    }
#endif
    return [self sendPost:url form:form
                  success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        [self resumable_noteResponse:response];
        answer(response.statusCode, [JSON isKindOfClass:[NSDictionary class]] ? JSON : nil, nil);
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
        [self resumable_noteResponse:response];
        answer(response.statusCode, nil, error);
    }];
}

#if DEBUG
- (void)resumable_debugCreateEmptyFileInRepo:(NSString *)repoId
                                        path:(NSString *)path
                                  completion:(void (^)(NSInteger status))completion
{
    [self sendPost:[self resumable_fileURLForRepo:repoId path:path] form:@"operation=create"
           success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        [self resumable_noteResponse:response];
        completion(response.statusCode);
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
        [self resumable_noteResponse:response];
        completion(response.statusCode);
    }];
}
#endif

- (void)resumable_deleteFileInRepo:(NSString *)repoId
                              path:(NSString *)path
                        completion:(void (^)(NSInteger, NSError *))completion
{
    NSString *url = [self resumable_fileURLForRepo:repoId path:path];
    if ([self resumable_answerIfBlocked:url answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(response.statusCode, error);
    }]) return;
    [self sendDelete:url
             success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        [self resumable_noteResponse:response];
        completion(response.statusCode, nil);
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
        [self resumable_noteResponse:response];
        completion(response.statusCode, error);
    }];
}

- (NSURLSessionDataTask *)resumable_downloadURLInRepo:(NSString *)repoId
                                                 path:(NSString *)path
                                           completion:(void (^)(NSString *, NSInteger, NSError *))completion
{
    NSString *url = [NSString stringWithFormat:API_URL"/repos/%@/file/?p=%@&reuse=1", repoId, path.escapedUrl];
    if ([self resumable_answerIfBlocked:url answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(nil, response.statusCode, error);
    }]) return nil;
    return [self sendRequest:url success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        [self resumable_noteResponse:response];
        completion([JSON isKindOfClass:[NSString class]] ? JSON : nil, response.statusCode, nil);
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
        [self resumable_noteResponse:response];
        completion(nil, response.statusCode, error);
    }];
}

- (NSURLSessionDownloadTask *)resumable_readRangeFromURL:(NSString *)url
                                                  offset:(long long)offset
                                                  length:(NSUInteger)length
                                              completion:(void (^)(NSData *, NSInteger, NSError *))completion
{
    NSURL *target = [NSURL URLWithString:url];
    if (!target || length == 0) {
        completion(nil, 0, [NSError errorWithDomain:SeafResumableErrorDomain code:SeafResumableErrorRetryable userInfo:nil]);
        return nil;
    }
    if ([self resumable_answerIfBlocked:url answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(nil, response.statusCode, error);
    }]) return nil;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:target];
    request.timeoutInterval = 60;
    // A compressed body has no byte ranges of the file (hardening plan §3.10).
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    BOOL sendRange = YES;
#if DEBUG
    sendRange = ![SeafResumableFaults isOn:@"strip-range"];   // the server then answers 200 with the whole file
#endif
    if (sendRange) {
        [request setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", offset, offset + (long long)length - 1] forHTTPHeaderField:@"Range"];
    }
    // A server that ignores Range sends the whole file: stop as soon as the
    // headers show it, so a check downloads kilobytes, not the file (hardening plan §3.10).
    BOOL (^isRange)(NSURLResponse *) = ^BOOL(NSURLResponse *response) {
        if (![response isKindOfClass:[NSHTTPURLResponse class]]) return NO;
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        return [SeafResumableUploadPolicy isRangeResponseWithStatus:http.statusCode
                                                       contentRange:[http valueForHTTPHeaderField:@"Content-Range"]
                                                     expectedLength:http.expectedContentLength offset:offset length:length];
    };
    NSObject *lock = [NSObject new];
    __block BOOL rejected = NO;
    __block __weak NSURLSessionDownloadTask *weakTask = nil;
    // The process's own tmp: the shared tempDir is emptied at main-app launch, when the sweeper reads too.
    NSString *dest = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    NSURLSessionDownloadTask *task = [self.sessionMgr downloadTaskWithRequest:request progress:^(NSProgress *progress) {
        NSURLSessionDownloadTask *running = weakTask;
        NSURLResponse *response = running.response;
        if (!response || isRange(response)) return;
        @synchronized (lock) {
            if (rejected) return;
            rejected = YES;
        }
        [running cancel];
    } destination:^NSURL *(NSURL *targetPath, NSURLResponse *response) {
        return [NSURL fileURLWithPath:dest];
    } completionHandler:^(NSURLResponse *response, NSURL *filePath, NSError *error) {
        [self resumable_noteResponse:response];
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        BOOL wasRejected;
        @synchronized (lock) { wasRejected = rejected; }
        NSData *data = nil;
        if (!error && filePath && isRange(response)) {
            // At most the window, whatever the body holds.
            NSFileHandle *fh = [NSFileHandle fileHandleForReadingFromURL:filePath error:nil];
            data = [fh readDataOfLength:length];
            [fh closeFile];
        }
        if (filePath) [[NSFileManager defaultManager] removeItemAtURL:filePath error:nil];
        if (wasRejected || (!error && !isRange(response))) {
            // Not the range: the status tells the verifier why (200 = Range ignored).
            completion(nil, status == 206 ? 0 : status, nil);
            return;
        }
        completion(error ? nil : data, status, error);
    }];
    weakTask = task;
    [task resume];
    return task;
}

- (NSURLSessionUploadTask *)resumable_uploadSegment:(NSURLRequest *)request
                                           fromFile:(NSURL *)bodyFile
                                           progress:(void (^)(int64_t, int64_t))progress
                                         completion:(void (^)(NSHTTPURLResponse *, id, NSError *))completion
{
    if ([self resumable_answerIfBlocked:request.URL.absoluteString answer:^(NSHTTPURLResponse *response, NSError *error) {
        completion(response, nil, error);
    }]) return nil;
    void (^answer)(NSHTTPURLResponse *, id, NSError *) = completion;
#if DEBUG
    // "bytes start-end/total": the final segment ends at total - 1.
    NSString *range = [request valueForHTTPHeaderField:@"Content-Range"];
    NSArray<NSString *> *parts = [[range stringByReplacingOccurrencesOfString:@"bytes " withString:@""]
                                  componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-/"]];
    BOOL isLast = parts.count == 3 && parts[1].longLongValue == parts[2].longLongValue - 1;
    if ([SeafResumableFaults isOn:@"upload-443"]) {
        // The file server's plain-text refusal when the account is full.
        dispatch_async(dispatch_get_main_queue(), ^{
            NSLog(@"[ResumableUpload] fault upload-443 fired (segment)");
            NSError *quota = [NSError errorWithDomain:@"com.alamofire.error.serialization.response" code:-1011 userInfo:@{
                @"com.alamofire.serialization.response.error.data": [@"Out of quota.\n" dataUsingEncoding:NSUTF8StringEncoding]}];
            completion(SeafFaultResponse(request.URL, 443, nil), nil, quota);
        });
        return nil;
    }
    if (isLast && [SeafResumableFaults isOn:@"final-timeout"]) {
        // Never sent: like a final segment that keeps timing out on the way.
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, nil, SeafFaultNetworkError(NSURLErrorTimedOut)); });
        return nil;
    }
    if (isLast && [SeafResumableFaults isOn:@"final-response-lost"]) {
        answer = ^(NSHTTPURLResponse *response, id body, NSError *error) {
            if (!error && response.statusCode >= 200 && response.statusCode < 300) {
                completion(nil, nil, SeafFaultNetworkError(NSURLErrorNetworkConnectionLost));
            } else {
                completion(response, body, error);
            }
        };
    } else if (isLast && [SeafResumableFaults isOn:@"final-408"]) {
        // A proxy that forwarded the whole request and gave up waiting for the answer.
        answer = ^(NSHTTPURLResponse *response, id body, NSError *error) {
            completion(SeafFaultResponse(request.URL, 408, nil), nil, SeafFaultHTTPError(408));
        };
    } else if (!isLast && [SeafResumableFaults isOn:@"mid-200-cut"]) {
        answer = ^(NSHTTPURLResponse *response, id body, NSError *error) {
            if (!error && response.statusCode == 200 && [SeafResumableFaults consume:@"mid-200-cut"]) {
                completion(response, nil, SeafFaultNetworkError(NSURLErrorNetworkConnectionLost));
            } else {
                completion(response, body, error);
            }
        };
    }
    if (!isLast && [SeafResumableFaults isOn:@"strip-content-range"]) {
        NSMutableURLRequest *stripped = [request mutableCopy];
        [stripped setValue:nil forHTTPHeaderField:@"Content-Range"];
        [stripped setValue:nil forHTTPHeaderField:@"Content-Disposition"];
        request = stripped;
    }
#endif
    NSURLSessionUploadTask *task = [self.sessionMgr uploadTaskWithRequest:request fromFile:bodyFile progress:^(NSProgress *p) {
        if (progress) progress(p.completedUnitCount, p.totalUnitCount);
    } completionHandler:^(NSURLResponse *response, id responseObject, NSError *error) {
        [self resumable_noteResponse:response];
        answer([response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil, responseObject, error);
    }];
    [task resume];
    return task;
}

@end
