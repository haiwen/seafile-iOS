#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>

// The app-hosted target links the SDK through the host, without Pod headers.
@interface SeafConnection : NSObject
- (instancetype)initWithUrl:(NSString *)url cacheProvider:(id)provider;
@property (nonatomic, strong) id photoBackup;
@property (nonatomic, copy) NSString *autoSyncRepo;
@property (nonatomic) BOOL inAutoSync;
@property (nonatomic, getter=isFirstTimeSync) BOOL firstTimeSync;
@property (nonatomic, readonly) NSString *accountIdentifier;
- (void)checkPhotosUploadDirForRetry:(BOOL)retry;
- (BOOL)photoBackupNeedsUploadDir;
- (void)photosDidChange:(NSNotification *)note;
- (id)sendRequest:(NSString *)url success:(id)success failure:(id)failure;
@end

@interface NSObject (PhotoBackupTestsAPI)
+ (id)shared;
+ (id)sharedObject;
- (void)removeAccountQueue:(id)connection;
- (instancetype)initWithConnection:(id)connection oid:(NSString *)oid repoId:(NSString *)repoId
                              perm:(NSString *)perm name:(NSString *)name path:(NSString *)path mtime:(long long)mtime;
- (NSUInteger)currentScanGeneration;
- (void)resetUploadedPhotos;
- (void)resetAll;
- (void)pickPhotosForUploadForGeneration:(NSUInteger)generation;
- (BOOL)filterFetchedPhotos:(id)assets cachedIdentifiers:(NSSet *)cached firstTimeSync:(BOOL)first generation:(NSUInteger)generation;
- (NSSet *)cachedPhotoIdentifiersForAccount:(NSString *)account;
- (void)clearAllCachedPhotosInAccount:(NSString *)account;
- (void)deleteFileStatusesWithDirIdsNotIn:(NSSet *)dirIds forAccount:(NSString *)account;
@end

@interface SeafSettingsViewController : UITableViewController
@property (nonatomic, strong) SeafConnection *connection;
@end

@interface OfflineBackupSettings : SeafSettingsViewController
@end
@implementation OfflineBackupSettings
- (void)updateAccountInfo {}
@end

typedef void (^DirectoryReply)(NSURLResponse *, id, NSError *);

// Exercise the actual directory parser and request builder. Capture the HTTP
// callbacks and the scan handoff so no server, photo permission or upload is needed.
@interface OfflineBackupConnection : SeafConnection
@property (nonatomic, strong) NSMutableArray<DirectoryReply> *replies;
@property (nonatomic, strong) NSURLRequest *lastRequest;
@property (nonatomic, strong) id folder;
@property (nonatomic) NSUInteger scans;
@property (nonatomic) NSUInteger passwordRefreshes;
@property (nonatomic) NSUInteger loginRequests;
@property (nonatomic) NSUInteger quotaWarnings;
@end

@implementation OfflineBackupConnection
- (void)setAttribute:(id)value forKey:(NSString *)key {
    [[self valueForKey:@"settings"] setValue:value forKey:key];
}
- (void)checkMakeUploadDirectory:(NSString *)repo subdir:(NSString *)name completion:(void (^)(id, NSError *))completion {
    if (![[self.folder valueForKey:@"repoId"] isEqual:repo]) {
        self.folder = [[NSClassFromString(@"SeafDir") alloc] initWithConnection:self oid:nil repoId:repo
            perm:@"rw" name:name path:[@"/" stringByAppendingString:name] mtime:0];
    }
    completion(self.folder, nil);
}
- (id)sessionMgr { return self; }
- (id)dataTaskWithRequest:(NSURLRequest *)request uploadProgress:(id)upload downloadProgress:(id)download
        completionHandler:(DirectoryReply)reply {
    self.lastRequest = request;
    [self.replies addObject:[reply copy]];
    return nil;
}
- (void)checkPhotos:(BOOL)force { self.scans++; }
- (void)refreshRepoPasswordsAfterBadRequest { self.passwordRefreshes++; }
- (void)handleUnauthorizedErrorResponse:(id)response { self.loginRequests++; }
- (void)outOfQuota:(id)connection { self.quotaWarnings++; }
@end

@interface OfflinePhoto : NSObject
@property (nonatomic, copy) NSString *localIdentifier;
@property (nonatomic, copy) dispatch_block_t onRead;
@end
@implementation OfflinePhoto
- (NSString *)filename {
    if (self.onRead) self.onRead();
    return [self.localIdentifier stringByAppendingPathExtension:@"HEIC"];
}
@end

@interface PhotoBackupTests : XCTestCase
@property (nonatomic, strong) OfflineBackupConnection *conn;
@property (nonatomic, strong) id backup;
@property (nonatomic, strong) id realm;
@end

@implementation PhotoBackupTests

- (void)setUp {
    [super setUp];
    self.continueAfterFailure = NO;
    NSString *url = [NSString stringWithFormat:@"https://%@.example.invalid", NSUUID.UUID.UUIDString];
    self.conn = [[OfflineBackupConnection alloc] initWithUrl:url cacheProvider:nil];
    self.conn.replies = [NSMutableArray array];
    [self.conn setAttribute:@YES forKey:@"autoSync"];
    self.backup = [NSClassFromString(@"SeafPhotoBackupTool") new];
    self.conn.photoBackup = self.backup;
    [self.backup setValue:self.conn forKey:@"connection"];
    [self.backup setValue:self.conn.accountIdentifier forKey:@"accountIdentifier"];
    [self.backup setValue:@YES forKey:@"inAutoSync"];
    self.conn.inAutoSync = YES;
    self.conn.autoSyncRepo = @"library-A";
    self.realm = [NSClassFromString(@"SeafRealmManager") shared];
}

- (void)tearDown {
    self.conn.inAutoSync = NO;
    [self.conn.replies removeAllObjects];
    [[NSClassFromString(@"SeafDataTaskManager") sharedObject] removeAccountQueue:self.conn];
    [self.realm clearAllCachedPhotosInAccount:self.conn.accountIdentifier];
    [self.realm deleteFileStatusesWithDirIdsNotIn:[NSSet set] forAccount:self.conn.accountIdentifier];
    [self.backup setValue:nil forKey:@"connection"];
    [super tearDown];
}

- (void)reply:(NSUInteger)index files:(NSArray *)files {
    self.conn.replies[index](nil, @{@"dir_id": NSUUID.UUID.UUIDString, @"dirent_list": files}, nil);
}

- (void)timeout:(NSUInteger)index {
    self.conn.replies[index](nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]);
}

- (void)testTimeoutRetryAndEmptyListing {
    [self.conn checkPhotosUploadDirForRetry:NO];
    XCTAssertEqual(self.conn.lastRequest.timeoutInterval, 60);
    XCTAssertTrue([self.conn.lastRequest.URL.query containsString:@"with_thumbnail=true"]);
    // Even a tick past the original 30s deadline cannot start a second check.
    [self.conn setValue:NSDate.distantPast forKey:@"syncDirCheckNotBefore"];
    [self.conn photosDidChange:nil];
    [self.conn checkPhotosUploadDirForRetry:NO];
    XCTAssertEqual(self.conn.replies.count, 1u);
    [self timeout:0];
    XCTAssertTrue(self.conn.firstTimeSync);
    XCTAssertTrue(self.conn.photoBackupNeedsUploadDir);
    XCTAssertEqual(self.conn.scans, 0u);
    [self.conn photosDidChange:nil];
    [self reply:1 files:@[]];
    XCTAssertEqual(self.conn.scans, 1u);
    XCTAssertFalse(self.conn.photoBackupNeedsUploadDir);
    [self.conn sendRequest:@"/api2/account/info/" success:nil failure:nil];
    XCTAssertEqual(self.conn.lastRequest.timeoutInterval, 15);
}

- (void)testMalformedListingMustNotStartFirstScan {
    [self.conn photosDidChange:nil];
    self.conn.replies[0](nil, @{@"error": @"not a listing"}, nil);
    XCTAssertTrue(self.conn.firstTimeSync);
    XCTAssertTrue(self.conn.photoBackupNeedsUploadDir);
    XCTAssertEqual(self.conn.scans, 0u);
}

- (void)testSettingsHeaderWhileWaitingForDirectory {
    OfflineBackupSettings *settings = [OfflineBackupSettings new];
    settings.connection = self.conn;
    UITableView *table = [UITableView new];
    [self.conn photosDidChange:nil];
    NSString *preparing = NSLocalizedString(@"Prepare for backup", nil);
    XCTAssertTrue([[settings tableView:table titleForHeaderInSection:1] containsString:preparing]);
    [self timeout:0];
    XCTAssertTrue([[settings tableView:table titleForHeaderInSection:1] containsString:preparing]);
    [self.conn photosDidChange:nil];
    [self reply:1 files:@[]];
    self.conn.firstTimeSync = NO;
    XCTAssertTrue([[settings tableView:table titleForHeaderInSection:1] containsString:NSLocalizedString(@"All photos synced", nil)]);
}

- (void)testDirectoryErrorUsesSharedHandlerAndBackoff {
    [self.conn photosDidChange:nil];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.conn.lastRequest.URL
        statusCode:400 HTTPVersion:@"HTTP/1.1" headerFields:nil];
    self.conn.replies[0](response, nil, [NSError errorWithDomain:@"HTTP" code:400 userInfo:nil]);
    XCTAssertEqual(self.conn.passwordRefreshes, 1u);
    [self.conn photosDidChange:nil];
    XCTAssertEqual(self.conn.replies.count, 1u);
    XCTAssertEqual(self.conn.scans, 0u);
}

- (void)testIncrementalScanStillUsesLocalRecordsOnTimeout {
    self.conn.firstTimeSync = NO;
    [self.conn photosDidChange:nil];
    [self timeout:0];
    XCTAssertEqual(self.conn.scans, 1u);
    XCTAssertFalse(self.conn.photoBackupNeedsUploadDir);
}

- (void)testDirectoryRequestsKeepAuthenticationAndQuotaHandlers {
    [self.conn setValue:self.conn forKey:@"delegate"];
    for (NSNumber *status in @[@401, @520]) {
        [self.conn checkPhotosUploadDirForRetry:NO];
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.conn.lastRequest.URL
            statusCode:status.integerValue HTTPVersion:@"HTTP/1.1" headerFields:nil];
        self.conn.replies.lastObject(response, @{@"error_msg": @"Above quota"},
            [NSError errorWithDomain:@"HTTP" code:status.integerValue userInfo:nil]);
    }
    XCTAssertEqual(self.conn.loginRequests, 1u);
    XCTAssertEqual(self.conn.quotaWarnings, 1u);
    XCTAssertEqual(self.conn.scans, 0u);
}

- (void)testRetryWhenOnlyBackupToolLostItsDirectory {
    [self.conn photosDidChange:nil];
    [self reply:0 files:@[]];
    [self.backup resetAll];
    [self.backup setValue:@YES forKey:@"inAutoSync"];
    XCTAssertTrue(self.conn.photoBackupNeedsUploadDir);
    [self.conn photosDidChange:nil];
    XCTAssertEqual(self.conn.replies.count, 2u);
    [self reply:1 files:@[]];
    XCTAssertFalse(self.conn.photoBackupNeedsUploadDir);
}

- (void)testLateRepliesAcrossRepeatedPausesDoNotReplaceOrReleaseCurrentCheck {
    for (NSUInteger i = 0; i < 5; i++) {
        [self.conn checkPhotosUploadDirForRetry:NO];
        [self.backup resetAll];
        [self.backup setValue:@YES forKey:@"inAutoSync"];
    }
    [self.conn checkPhotosUploadDirForRetry:NO];
    [self reply:0 files:@[]];
    [self timeout:1];
    [self.conn photosDidChange:nil];
    XCTAssertEqual(self.conn.replies.count, 6u);
    XCTAssertEqual(self.conn.scans, 0u);
    [self reply:5 files:@[@{@"type": @"file", @"name": @"current.jpg", @"id": @"a"}]];
    id current = [self.backup valueForKey:@"syncDir"];
    [self timeout:2];
    [self reply:3 files:@[]];
    [self timeout:4];
    XCTAssertEqual(self.conn.scans, 1u);
    XCTAssertEqual([self.backup valueForKey:@"syncDir"], current);
    XCTAssertEqualObjects([current valueForKeyPath:@"items.name"], (@[@"current.jpg"]));
    XCTAssertFalse(self.conn.photoBackupNeedsUploadDir);
}

- (void)testOldLibraryCannotStartScanForNewLibrary {
    [self.conn photosDidChange:nil];
    self.conn.autoSyncRepo = @"library-B";
    [self.conn photosDidChange:nil];
    [self reply:1 files:@[]];
    [self reply:0 files:@[]];
    XCTAssertEqualObjects([self.backup valueForKeyPath:@"syncDir.repoId"], @"library-B");
    XCTAssertEqual(self.conn.scans, 1u);
}

- (void)testPreviousBatchRefreshCannotOverwriteResumedDirectory {
    [self.conn photosDidChange:nil];
    [self reply:0 files:@[]];
    [self.backup setValue:[@[@"pending"] mutableCopy] forKey:@"photosArray"];
    [self.backup pickPhotosForUploadForGeneration:[self.backup currentScanGeneration]];
    XCTAssertEqual(self.conn.replies.count, 2u);
    [self.backup resetAll];
    [self.conn photosDidChange:nil];
    [self reply:2 files:@[@{@"type": @"file", @"name": @"new.jpg", @"id": @"b"}]];
    [self reply:1 files:@[]];
    XCTAssertEqualObjects([self.conn.folder valueForKeyPath:@"items.name"], (@[@"new.jpg"]));
}

- (NSArray<OfflinePhoto *> *)loadServerFiles:(NSUInteger)count additionalLocal:(NSUInteger)missing {
    NSMutableArray *entries = [NSMutableArray array];
    NSMutableArray *assets = [NSMutableArray array];
    for (NSUInteger i = 0; i < count + missing; i++) {
        OfflinePhoto *asset = [OfflinePhoto new];
        asset.localIdentifier = [NSString stringWithFormat:@"photo-%lu", (unsigned long)i];
        [assets addObject:asset];
        if (i < count) {
            [entries addObject:@{@"type":@"file", @"name":[asset.localIdentifier stringByAppendingString:@".jpg"],
                                 @"id":NSUUID.UUID.UUIDString, @"size":@1200, @"mtime":@1700000000}];
        }
    }
    [self.conn photosDidChange:nil];
    [self reply:self.conn.replies.count - 1 files:entries];
    return assets;
}

- (void)testLargeListingOnlyQueuesMissingAssetsAndKeepsIncrementalKeys {
    NSArray *assets = [self loadServerFiles:15200 additionalLocal:5];
    NSUInteger generation = [self.backup currentScanGeneration];
    XCTAssertTrue([self.backup filterFetchedPhotos:assets cachedIdentifiers:nil firstTimeSync:YES generation:generation]);
    NSSet *keys = [self.realm cachedPhotoIdentifiersForAccount:self.conn.accountIdentifier];
    XCTAssertEqual(keys.count, 15200u);
    XCTAssertTrue([keys containsObject:[self.conn.accountIdentifier stringByAppendingString:@"photo-15199"]]);
    NSArray *expected = @[@"photo-15200", @"photo-15201", @"photo-15202", @"photo-15203", @"photo-15204"];
    XCTAssertEqualObjects([self.backup valueForKey:@"photosArray"], expected);
    [self.backup resetAll];
    XCTAssertTrue([self.backup filterFetchedPhotos:assets cachedIdentifiers:keys firstTimeSync:NO
                                      generation:[self.backup currentScanGeneration]]);
    XCTAssertEqualObjects([self.backup valueForKey:@"photosArray"], expected);
}

- (void)testCachedListingSurvivesTimeoutButCannotStartFirstScan {
    [self loadServerFiles:11841 additionalLocal:0];
    self.conn.autoSyncRepo = nil;
    self.conn.autoSyncRepo = @"library-A";
    [self.conn checkPhotosUploadDirForRetry:NO];
    [self timeout:1];
    XCTAssertEqual([[self.conn.folder valueForKey:@"items"] count], 11841u);
    XCTAssertEqual(self.conn.scans, 1u);
    XCTAssertTrue(self.conn.photoBackupNeedsUploadDir);
    XCTAssertTrue(self.conn.firstTimeSync);
    [self loadServerFiles:15222 additionalLocal:0];
    XCTAssertEqual([[self.backup valueForKeyPath:@"syncDir.items"] count], 15222u);
    XCTAssertEqual(self.conn.scans, 2u);
}

- (void)testResetDuringEnumerationCannotRestoreOldMatches {
    NSArray<OfflinePhoto *> *assets = [self loadServerFiles:3 additionalLocal:0];
    assets[1].onRead = ^{ [self.backup resetUploadedPhotos]; };
    XCTAssertFalse([self.backup filterFetchedPhotos:assets cachedIdentifiers:nil firstTimeSync:YES
                                        generation:[self.backup currentScanGeneration]]);
    XCTAssertEqual([self.realm cachedPhotoIdentifiersForAccount:self.conn.accountIdentifier].count, 0u);
    XCTAssertTrue(self.conn.firstTimeSync);
}
@end
