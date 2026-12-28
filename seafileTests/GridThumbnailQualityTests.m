#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>

@interface NSObject (GridThumbQualityTestAPI)
+ (id)sharedManager;
+ (id)sharedObject;
- (instancetype)initWithUrl:(NSString *)url cacheProvider:(id)cacheProvider;
- (instancetype)initWithConnection:(id)connection oid:(NSString *)oid repoId:(NSString *)repoId
                              perm:(NSString *)perm name:(NSString *)name path:(NSString *)path
                             mtime:(long long)mtime;
- (instancetype)initWithConnection:(id)connection oid:(NSString *)oid repoId:(NSString *)repoId
                              name:(NSString *)name path:(NSString *)path
                             mtime:(long long)mtime size:(unsigned long long)size;
- (void)setToken:(NSString *)token forUser:(NSString *)username isShib:(BOOL)isshib s2faToken:(NSString *)s2faToken;
- (id)sessionMgr;
- (id)thumbSessionMgr;
- (NSURLSession *)session;
- (dispatch_queue_t)completionQueue;
- (NSUInteger)authGeneration;
- (NSString *)token;
- (NSString *)accountIdentifier;
- (NSString *)buildThumbnailRequestPathForFile:(id)sFile pixelSize:(int)pixelSize;
- (void)setServerVersion:(NSString *)version;
- (void)removeAccountQueue:(id)connection;

- (NSUInteger)thumbCacheClearGeneration;
- (BOOL)gridHighResThumbEnabled;
- (void)setGridHighResThumbEnabled:(BOOL)enabled;
- (BOOL)gridHighResThumbForLegacyApiEnabled;
- (void)setGridHighResThumbForLegacyApiEnabled:(BOOL)enabled;
- (void)clearThumbMemoryAndFailureCaches;
- (BOOL)isGridHighResPhotoFileName:(NSString *)fileName;
- (int)preferredGridThumbPixelSizeForFile:(id)file;
- (NSString *)thumbCachePathForFile:(id)file pixelSize:(int)pixelSize;
- (void)saveThumbToCache:(UIImage *)image key:(NSString *)key;
- (UIImage *)getThumbFromCache:(NSString *)key;
- (UIImage *)thumbForFile:(id)file;
- (UIImage *)memoryThumbForFile:(id)file preferredSize:(int)preferredSize resolvedSize:(int *)outResolvedSize;
- (void)markThumbDownloadPermanentlyFailedForFile:(id)file pixelSize:(int)pixelSize;
- (void)markThumbDownloadTransientlyFailedForFile:(id)file pixelSize:(int)pixelSize;
- (NSInteger)markThumbDownloadBusyForFile:(id)file pixelSize:(int)pixelSize retryAfter:(NSTimeInterval)retryAfter;
- (void)markThumbDownloadForbiddenForFile:(id)file pixelSize:(int)pixelSize;
- (void)markThumbDownloadUnauthorizedForConnection:(id)connection authGeneration:(NSUInteger)authGeneration;
- (void)clearThumbAuthBackoffForAccount:(NSString *)accountIdentifier;
- (BOOL)shouldSkipThumbDownloadForFile:(id)file pixelSize:(int)pixelSize;
- (NSInteger)busyFailureCountForFile:(id)file pixelSize:(int)pixelSize;
- (void)seedGridThumbFromLocalImageData:(NSData *)imageData forOid:(NSString *)oid;
- (void)saveThumbFromEncrypetedFile:(id)seafFile;

- (void)configureMainAppThumbnailSchedulerWithMaxConcurrentPerOrigin:(NSUInteger)maxConcurrent
                                                        maxLongTasks:(NSUInteger)maxLongTasks;
- (id)subscribeThumbForFile:(id)file
                  pixelSize:(int)pixelSize
                   priority:(NSInteger)priority
                 completion:(void (^)(BOOL success, UIImage *image, int pixelSize, BOOL fallbackEligible))completion;
- (void)cancelThumbSubscription:(id)token;
- (void)drainOriginThumbScheduler;

- (instancetype)initWithPath:(NSString *)path;
- (void)finishUpload:(BOOL)result oid:(NSString *)oid error:(NSError *)error;
- (void)seaf_setThumbForFile:(id)file
                  targetSize:(int)pixelSize
                 placeholder:(UIImage *)placeholder
                   completed:(void (^)(UIImage *image, int resolvedSize))completed;
- (int)seaf_displayedThumbPixelSize;
- (void)seaf_cancelThumbLoad;
- (void)configureWithFile:(id)file;
- (int)displayedThumbPixelSize;
- (void)thumbnailDownload:(id)file complete:(BOOL)success;

- (NSString *)documentPath:(NSString *)oid;
- (NSString *)thumbsDir;
- (void)reloadActiveContentView;
- (void)setGridModeEnabled:(BOOL)enabled;
- (BOOL)tableNeedsReload;
- (BOOL)collectionNeedsReload;
@end

@interface SeafCacheManager : NSObject
@end

@interface SeafTimedThumbCache : SeafCacheManager
@property (nonatomic) NSTimeInterval now;
@end
@implementation SeafTimedThumbCache
- (NSTimeInterval)thumbFailureTime { return self.now; }
@end

typedef void (^GridThumbApplyBlock)(UIImage *image, int size, NSInteger style, BOOL animated);

@interface UIImageView (GridThumbQualityTestAPI)
- (void)seaf_setThumbForFile:(id)file targetSize:(int)pixelSize placeholder:(UIImage *)placeholder
          progressiveUpgrade:(BOOL)progressiveUpgrade allowsFallback:(BOOL)allowsFallback
                  applyBlock:(GridThumbApplyBlock)applyBlock completed:(void (^)(UIImage *, int))completed;
@end

// Exercise the real cache lookup, stopping at the network subscription boundary.
@interface SeafThumbRequestSpy : UIImageView
@property (nonatomic) int requestedSize;
@end
@implementation SeafThumbRequestSpy
- (void)seaf_subscribeThumbForFile:(id)file pixelSize:(int)pixelSize placeholder:(UIImage *)placeholder
                    loadGeneration:(NSUInteger)loadGen progressiveUpgrade:(BOOL)progressiveUpgrade
                    allowsFallback:(BOOL)allowsFallback applyBlock:(GridThumbApplyBlock)applyBlock
                         completed:(void (^)(UIImage *, int))completed {
    self.requestedSize = pixelSize;
    if (completed) completed(nil, 0);
}
@end

@interface SeafAlwaysReachableStub : NSObject
@property (nonatomic, assign, readonly) BOOL isReachable;
@end
@implementation SeafAlwaysReachableStub
- (BOOL)isReachable { return YES; }
@end

@interface SeafMockReloadTableView : UITableView
@property (nonatomic, assign) NSInteger reloadCount;
@end
@implementation SeafMockReloadTableView
- (void)reloadData {
    self.reloadCount += 1;
}
@end

@interface SeafMockReloadCollectionView : UICollectionView
@property (nonatomic, assign) NSInteger reloadCount;
@property (nonatomic, strong) UICollectionViewCell *visibleCell;
@end
@implementation SeafMockReloadCollectionView
- (UICollectionViewCell *)cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    return self.visibleCell ?: [super cellForItemAtIndexPath:indexPath];
}
- (void)reloadData {
    self.reloadCount += 1;
}
@end

@interface SeafEncryptedRepoStub : NSObject
@property (nonatomic, copy) NSString *repoId;
@property (nonatomic, assign) BOOL encrypted;
@property (nonatomic, assign) BOOL locked;
- (BOOL)passwordRequired;
@end
@implementation SeafEncryptedRepoStub
- (BOOL)passwordRequired { return self.locked; }
@end

@interface GridThumbnailQualityTests : XCTestCase
@property (nonatomic, strong) id connection;
@property (nonatomic, strong) id cache;
@property (nonatomic, strong) id taskMgr;
@property (nonatomic, strong) NSMutableArray<NSString *> *createdPaths;
@property (nonatomic, assign) BOOL prevGridHighRes;
@property (nonatomic, assign) BOOL prevLegacyHighRes;
@end

static UIImage *MakeTestImage(CGSize size) {
    UIGraphicsImageRendererFormat *format = [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = 1.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [[UIColor systemBlueColor] setFill];
        [ctx fillRect:CGRectMake(0, 0, size.width, size.height)];
        [[UIColor whiteColor] setFill];
        [ctx fillRect:CGRectMake(0, 0, size.width * 0.5, size.height * 0.5)];
    }];
}

@implementation GridThumbnailQualityTests

- (void)setUp {
    [super setUp];
    self.createdPaths = [NSMutableArray array];
    NSString *url = [NSString stringWithFormat:@"https://grid-test-%@.example.invalid", NSUUID.UUID.UUIDString];
    self.connection = [[NSClassFromString(@"SeafConnection") alloc] initWithUrl:url cacheProvider:nil];
    [self.connection setValue:@"test-token" forKey:@"token"];
    [self.connection setValue:[@{@"username": @"tester", @"token": @"test-token", @"link": url} mutableCopy] forKey:@"info"];
    self.cache = [NSClassFromString(@"SeafCacheManager") sharedManager];
    self.taskMgr = [NSClassFromString(@"SeafDataTaskManager") sharedObject];
    self.prevGridHighRes = [self.cache gridHighResThumbEnabled];
    self.prevLegacyHighRes = [self.cache gridHighResThumbForLegacyApiEnabled];
    [self.cache setGridHighResThumbEnabled:YES];
    [self.cache setGridHighResThumbForLegacyApiEnabled:YES];
    [self.cache clearThumbMemoryAndFailureCaches];
}

- (void)tearDown {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in self.createdPaths) {
        [fm removeItemAtPath:path error:nil];
    }
    [self.cache setGridHighResThumbEnabled:self.prevGridHighRes];
    [self.cache setGridHighResThumbForLegacyApiEnabled:self.prevLegacyHighRes];
    [self.cache clearThumbMemoryAndFailureCaches];
    [self.taskMgr removeAccountQueue:self.connection];
    [super tearDown];
}

- (id)makeFileNamed:(NSString *)name oid:(NSString *)oid path:(NSString *)path {
    return [[NSClassFromString(@"SeafFile") alloc] initWithConnection:self.connection
                                                                  oid:oid
                                                               repoId:@"repo-grid-test"
                                                                 name:name
                                                                 path:path
                                                                mtime:1700000000
                                                                 size:1024];
}

- (void)testDedicatedThumbSessionAndParameterizedURLs {
    id regular = [self.connection sessionMgr];
    id thumb = [self.connection thumbSessionMgr];
    XCTAssertNotNil(thumb);
    XCTAssertNotEqual(regular, thumb);
    NSURLSession *thumbSession = [thumb valueForKey:@"session"];
    XCTAssertEqual(thumbSession.configuration.HTTPMaximumConnectionsPerHost, 4);
    dispatch_queue_t completionQueue = [thumb completionQueue];
    XCTAssertNotNil(completionQueue);
    XCTAssertNotEqual(completionQueue, dispatch_get_main_queue());

    id photo = [self makeFileNamed:@"sample.JPG" oid:@"oid-url-1" path:@"/Photos/sample.JPG"];
    NSMutableDictionary *settings = [self.connection valueForKey:@"settings"];
    settings[@"serverInfo"] = @{@"version": @"14.0.0"};
    NSString *new256 = [self.connection buildThumbnailRequestPathForFile:photo pixelSize:256];
    NSString *new512 = [self.connection buildThumbnailRequestPathForFile:photo pixelSize:512];
    NSString *newInvalid = [self.connection buildThumbnailRequestPathForFile:photo pixelSize:768];
    XCTAssertEqualObjects(new256, @"/thumbnail/repo-grid-test/256/Photos/sample.JPG");
    XCTAssertEqualObjects(new512, @"/thumbnail/repo-grid-test/512/Photos/sample.JPG");
    XCTAssertEqualObjects(newInvalid, @"/thumbnail/repo-grid-test/256/Photos/sample.JPG");

    settings[@"serverInfo"] = @{@"version": @"12.0.5"};
    settings[@"thumbnailServerAvailable"] = @NO;
    NSString *old256 = [self.connection buildThumbnailRequestPathForFile:photo pixelSize:256];
    NSString *old512 = [self.connection buildThumbnailRequestPathForFile:photo pixelSize:512];
    XCTAssertEqualObjects(old256, @"/api2/repos/repo-grid-test/thumbnail/?size=256&p=/Photos/sample.JPG");
    XCTAssertEqualObjects(old512, @"/api2/repos/repo-grid-test/thumbnail/?size=512&p=/Photos/sample.JPG");
}

- (void)testPhotoWhitelistAndRollbackSwitch {
    NSArray<NSString *> *eligible = @[@"a.jpg", @"B.JPEG", @"c.png", @"d.HEIC"];
    NSArray<NSString *> *ineligible = @[@"a.heif", @"b.gif", @"c.webp", @"d.pdf", @"e.mp4", @"f.sdoc", @"g.xmind"];

    for (NSString *name in eligible) {
        id file = [self makeFileNamed:name oid:NSUUID.UUID.UUIDString path:[@"/" stringByAppendingString:name]];
        XCTAssertTrue([self.cache isGridHighResPhotoFileName:name], @"Expected eligible: %@", name);
        XCTAssertEqual([self.cache preferredGridThumbPixelSizeForFile:file], 512, @"Expected 512 for %@", name);
    }
    for (NSString *name in ineligible) {
        id file = [self makeFileNamed:name oid:NSUUID.UUID.UUIDString path:[@"/" stringByAppendingString:name]];
        XCTAssertFalse([self.cache isGridHighResPhotoFileName:name], @"Expected ineligible: %@", name);
        XCTAssertEqual([self.cache preferredGridThumbPixelSizeForFile:file], 256, @"Expected 256 for %@", name);
    }

    [self.cache setGridHighResThumbEnabled:NO];
    id photo = [self makeFileNamed:@"rollback.jpg" oid:@"oid-rollback" path:@"/rollback.jpg"];
    XCTAssertEqual([self.cache preferredGridThumbPixelSizeForFile:photo], 256);
}

- (void)testDualSizeCacheReuseAndClearGeneration {
    id photo = [self makeFileNamed:@"reuse.jpg" oid:@"oid-dual-reuse" path:@"/reuse.jpg"];
    NSString *path256 = [self.cache thumbCachePathForFile:photo pixelSize:256];
    NSString *path512 = [self.cache thumbCachePathForFile:photo pixelSize:512];
    XCTAssertTrue([path256 hasSuffix:@"oid-dual-reuse-256px"]);
    XCTAssertTrue([path512 hasSuffix:@"oid-dual-reuse-512px"]);
    XCTAssertNotEqualObjects(path256, path512);

    UIImage *img512 = MakeTestImage(CGSizeMake(512, 384));
    [self.cache saveThumbToCache:img512 key:path512];

    int resolvedSize = 0;
    UIImage *listMem = [self.cache memoryThumbForFile:photo preferredSize:256 resolvedSize:&resolvedSize];
    XCTAssertEqual(listMem, img512);
    XCTAssertEqual(resolvedSize, 512);
    XCTAssertEqual([self.cache thumbForFile:photo], img512);

    NSUInteger genBefore = [self.cache thumbCacheClearGeneration];
    [self.cache markThumbDownloadPermanentlyFailedForFile:photo pixelSize:512];
    XCTAssertTrue([self.cache shouldSkipThumbDownloadForFile:photo pixelSize:512]);

    [self.cache clearThumbMemoryAndFailureCaches];
    XCTAssertGreaterThan([self.cache thumbCacheClearGeneration], genBefore);
    XCTAssertNil([self.cache getThumbFromCache:path512]);
    XCTAssertFalse([self.cache shouldSkipThumbDownloadForFile:photo pixelSize:512]);
}

- (void)testFailurePolicyAuthForbiddenPermanentAndBusyCap {
    id photo = [self makeFileNamed:@"policy.jpg" oid:@"oid-policy" path:@"/policy.jpg"];

    // 404/permanent on 512 does not block 256.
    [self.cache markThumbDownloadPermanentlyFailedForFile:photo pixelSize:512];
    XCTAssertTrue([self.cache shouldSkipThumbDownloadForFile:photo pixelSize:512]);
    XCTAssertFalse([self.cache shouldSkipThumbDownloadForFile:photo pixelSize:256]);
    [self.cache clearThumbMemoryAndFailureCaches];

    // 401 records short account backoff without clearing token or marking permanent.
    NSString *tokenBefore = [self.connection token];
    [self.cache markThumbDownloadUnauthorizedForConnection:self.connection authGeneration:[self.connection authGeneration]];
    XCTAssertEqualObjects([self.connection token], tokenBefore);
    XCTAssertTrue([self.cache shouldSkipThumbDownloadForFile:photo pixelSize:256]);
    [self.cache clearThumbAuthBackoffForAccount:[self.connection accountIdentifier]];
    XCTAssertFalse([self.cache shouldSkipThumbDownloadForFile:photo pixelSize:256]);

    // 403 is non-permanent short backoff.
    [self.cache markThumbDownloadForbiddenForFile:photo pixelSize:512];
    XCTAssertTrue([self.cache shouldSkipThumbDownloadForFile:photo pixelSize:512]);
    [self.cache clearThumbMemoryAndFailureCaches];

    // 503 busy retries cap at 2.
    XCTAssertEqual([self.cache markThumbDownloadBusyForFile:photo pixelSize:512 retryAfter:5], 1);
    XCTAssertEqual([self.cache markThumbDownloadBusyForFile:photo pixelSize:512 retryAfter:5], 2);
    XCTAssertEqual([self.cache busyFailureCountForFile:photo pixelSize:512], 2);
    XCTAssertTrue([self.cache shouldSkipThumbDownloadForFile:photo pixelSize:512]);
}

- (int)requestedGridSizeForFile:(id)file allowsFallback:(BOOL)allowsFallback {
    SeafThumbRequestSpy *view = [SeafThumbRequestSpy new];
    XCTestExpectation *finished = [self expectationWithDescription:@"grid thumbnail lookup"];
    [view seaf_setThumbForFile:file targetSize:512 placeholder:nil progressiveUpgrade:YES
               allowsFallback:allowsFallback applyBlock:nil completed:^(UIImage *image, int size) {
        [finished fulfill];
    }];
    [self waitForExpectations:@[finished] timeout:3.0];
    return view.requestedSize;
}

- (void)testSkippedHighResRequestFallsBackOnlyWhenNeededAndAllowed {
    id photo = [self makeFileNamed:@"fallback.jpg" oid:NSUUID.UUID.UUIDString path:@"/fallback.jpg"];
    [self.cache markThumbDownloadTransientlyFailedForFile:photo pixelSize:512];
    XCTAssertEqual([self requestedGridSizeForFile:photo allowsFallback:YES], 256);
    XCTAssertEqual([self requestedGridSizeForFile:photo allowsFallback:NO], 0);

    [self.cache markThumbDownloadForbiddenForFile:photo pixelSize:256];
    XCTAssertEqual([self requestedGridSizeForFile:photo allowsFallback:YES], 0);

    [self.cache clearThumbMemoryAndFailureCaches];
    [self.cache markThumbDownloadPermanentlyFailedForFile:photo pixelSize:512];
    [self.cache saveThumbToCache:MakeTestImage(CGSizeMake(256, 192))
                            key:[self.cache thumbCachePathForFile:photo pixelSize:256]];
    XCTAssertEqual([self requestedGridSizeForFile:photo allowsFallback:YES], 0);
}

- (void)testBusyBackoffExpiresAndStartsANewRoundAtBothSizes {
    SeafTimedThumbCache *cache = [SeafTimedThumbCache new];
    id photo = [self makeFileNamed:@"busy.jpg" oid:NSUUID.UUID.UUIDString path:@"/busy.jpg"];
    for (NSNumber *size in @[@256, @512]) {
        int px = size.intValue;
        cache.now = 100;
        XCTAssertEqual([cache markThumbDownloadBusyForFile:photo pixelSize:px retryAfter:0], 1);
        cache.now += 5;
        XCTAssertFalse([cache shouldSkipThumbDownloadForFile:photo pixelSize:px]);
        XCTAssertEqual([cache markThumbDownloadBusyForFile:photo pixelSize:px retryAfter:20], 2);
        cache.now += 19;
        XCTAssertTrue([cache shouldSkipThumbDownloadForFile:photo pixelSize:px]);
        cache.now += 1;
        XCTAssertFalse([cache shouldSkipThumbDownloadForFile:photo pixelSize:px]);
        XCTAssertEqual([cache markThumbDownloadBusyForFile:photo pixelSize:px retryAfter:0], 1);
    }
}

- (void)testEncryptedGIFUpgradesVisibleGridCellWhenLocalThumbArrives {
    SeafEncryptedRepoStub *repo = [SeafEncryptedRepoStub new];
    repo.repoId = @"repo-grid-test";
    repo.encrypted = YES;
    [[self.connection valueForKey:@"rootFolder"] setValue:@[repo] forKey:@"items"];
    id gif = [self makeFileNamed:@"local.gif" oid:NSUUID.UUID.UUIDString path:@"/local.gif"];
    [self.cache saveThumbToCache:MakeTestImage(CGSizeMake(256, 192))
                            key:[self.cache thumbCachePathForFile:gif pixelSize:256]];

    SeafMockReloadCollectionView *grid = [[SeafMockReloadCollectionView alloc]
        initWithFrame:CGRectZero collectionViewLayout:[UICollectionViewFlowLayout new]];
    grid.visibleCell = [[NSClassFromString(@"SeafGridCell") alloc] initWithFrame:CGRectMake(0, 0, 140, 180)];
    UIViewController *vc = [NSClassFromString(@"SeafFileViewController") new];
    [vc setValue:grid forKey:@"collectionView"];
    [vc setValue:@YES forKey:@"gridModeEnabled"];
    [vc setValue:@[gif] forKey:@"allItems"];
    [grid.visibleCell configureWithFile:gif];
    XCTAssertEqual([grid.visibleCell displayedThumbPixelSize], 256);

    [self.cache saveThumbToCache:MakeTestImage(CGSizeMake(512, 384))
                            key:[self.cache thumbCachePathForFile:gif pixelSize:512]];
    [vc thumbnailDownload:gif complete:YES];
    XCTAssertEqual([grid.visibleCell displayedThumbPixelSize], 512);
    XCTAssertEqual(grid.reloadCount, 0);
}

- (void)testPerOriginSchedulerHeadOfLineSkipAndSubscriptionIsolation {
    id originalReachability = [self.taskMgr valueForKey:@"reachabilityManager"];
    NSOperationQueue *originQueue = [self.taskMgr valueForKey:@"originThumbQueue"];
    BOOL wasSuspended = originQueue.isSuspended;
    [originQueue setSuspended:YES];
    [self.taskMgr setValue:[SeafAlwaysReachableStub new] forKey:@"reachabilityManager"];
    [self.taskMgr configureMainAppThumbnailSchedulerWithMaxConcurrentPerOrigin:3 maxLongTasks:1];

    id pdf1 = [self makeFileNamed:@"doc1.pdf" oid:@"oid-sched-pdf1" path:@"/doc1.pdf"];
    id pdf2 = [self makeFileNamed:@"doc2.pdf" oid:@"oid-sched-pdf2" path:@"/doc2.pdf"];
    id img1 = [self makeFileNamed:@"img1.jpg" oid:@"oid-sched-img1" path:@"/img1.jpg"];
    id img2 = [self makeFileNamed:@"img2.jpg" oid:@"oid-sched-img2" path:@"/img2.jpg"];
    id img3 = [self makeFileNamed:@"img3.jpg" oid:@"oid-sched-img3" path:@"/img3.jpg"];

    id tPdf1 = [self.taskMgr subscribeThumbForFile:pdf1 pixelSize:256 priority:200 completion:nil];
    id tPdf2 = [self.taskMgr subscribeThumbForFile:pdf2 pixelSize:256 priority:200 completion:nil];
    id tImg1 = [self.taskMgr subscribeThumbForFile:img1 pixelSize:512 priority:200 completion:nil];
    id tImg2 = [self.taskMgr subscribeThumbForFile:img2 pixelSize:512 priority:200 completion:nil];
    id tImg3A = [self.taskMgr subscribeThumbForFile:img3 pixelSize:512 priority:100 completion:nil];
    id tImg3B = [self.taskMgr subscribeThumbForFile:img3 pixelSize:512 priority:150 completion:nil];

    NSDictionary *active = [self.taskMgr valueForKey:@"activeThumbEntries"];
    NSDictionary *waiting = [self.taskMgr valueForKey:@"waitingThumbEntries"];
    NSMutableSet<NSString *> *activeNames = [NSMutableSet set];
    for (id entry in active.allValues) {
        [activeNames addObject:[[entry valueForKey:@"file"] valueForKey:@"name"]];
    }
    NSMutableSet<NSString *> *waitingNames = [NSMutableSet set];
    for (id entry in waiting.allValues) {
        [waitingNames addObject:[[entry valueForKey:@"file"] valueForKey:@"name"]];
    }

    // 1st PDF + 2 photos occupy the 3 slots while 2nd PDF is skipped to avoid head-of-line blocking.
    XCTAssertEqual(activeNames.count, 3u);
    XCTAssertTrue([activeNames containsObject:@"doc1.pdf"]);
    XCTAssertTrue([activeNames containsObject:@"img1.jpg"]);
    XCTAssertTrue([activeNames containsObject:@"img2.jpg"]);
    XCTAssertTrue([waitingNames containsObject:@"doc2.pdf"]);
    XCTAssertTrue([waitingNames containsObject:@"img3.jpg"]);

    // Cancelling one subscriber on waiting img3 must leave the second subscriber queued.
    [self.taskMgr cancelThumbSubscription:tImg3A];
    waiting = [self.taskMgr valueForKey:@"waitingThumbEntries"];
    BOOL img3StillWaiting = NO;
    for (id entry in waiting.allValues) {
        if ([[[entry valueForKey:@"file"] valueForKey:@"name"] isEqualToString:@"img3.jpg"]) {
            img3StillWaiting = YES;
        }
    }
    XCTAssertTrue(img3StillWaiting);

    // Cancelling the last subscriber removes img3 from waitingEntries immediately.
    [self.taskMgr cancelThumbSubscription:tImg3B];
    waiting = [self.taskMgr valueForKey:@"waitingThumbEntries"];
    img3StillWaiting = NO;
    for (id entry in waiting.allValues) {
        if ([[[entry valueForKey:@"file"] valueForKey:@"name"] isEqualToString:@"img3.jpg"]) {
            img3StillWaiting = YES;
        }
    }
    XCTAssertFalse(img3StillWaiting);

    [self.taskMgr cancelThumbSubscription:tPdf1];
    [self.taskMgr cancelThumbSubscription:tPdf2];
    [self.taskMgr cancelThumbSubscription:tImg1];
    [self.taskMgr cancelThumbSubscription:tImg2];
    [self.taskMgr removeAccountQueue:self.connection];
    [originQueue cancelAllOperations];
    [originQueue setSuspended:wasSuspended];
    [self.taskMgr setValue:originalReachability forKey:@"reachabilityManager"];
}

- (void)testUploadSeedingAndEncryptedLocalThumbProduce512px {
    UIImage *sourceImg = MakeTestImage(CGSizeMake(1200, 900));
    NSData *pngData = UIImagePNGRepresentation(sourceImg);
    XCTAssertNotNil(pngData);

    // 1) Upload-complete seeding writes `{oid}-512px` with 512px long edge.
    NSString *uploadOid = [NSString stringWithFormat:@"oid-seed-%@", NSUUID.UUID.UUIDString];
    id uploadFile = [self makeFileNamed:@"seeded.png" oid:uploadOid path:@"/seeded.png"];
    NSString *seedPath = [self.cache thumbCachePathForFile:uploadFile pixelSize:512];
    [self.createdPaths addObject:seedPath];
    [self.cache seedGridThumbFromLocalImageData:pngData forOid:uploadOid];

    NSPredicate *seedExists = [NSPredicate predicateWithBlock:^BOOL(id obj, NSDictionary *bindings) {
        return [[NSFileManager defaultManager] fileExistsAtPath:seedPath];
    }];
    XCTestExpectation *seedExp = [self expectationForPredicate:seedExists evaluatedWithObject:self handler:nil];
    [self waitForExpectations:@[seedExp] timeout:5.0];

    UIImage *seeded = [UIImage imageWithContentsOfFile:seedPath];
    XCTAssertNotNil(seeded);
    XCTAssertEqual(CGImageGetWidth(seeded.CGImage), 512u);
    XCTAssertEqual(CGImageGetHeight(seeded.CGImage), 384u);

    // 2) Encrypted local thumbnail generation writes `{oid}-512px` via ImageIO.
    NSString *encOid = [NSString stringWithFormat:@"oid-enc-%@", NSUUID.UUID.UUIDString];
    NSString *docPath = [[NSClassFromString(@"SeafStorage") sharedObject] documentPath:encOid];
    [[NSFileManager defaultManager] createDirectoryAtPath:[docPath stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    XCTAssertTrue([pngData writeToFile:docPath atomically:YES]);
    [self.createdPaths addObject:docPath];

    id encFile = [self makeFileNamed:@"secret.png" oid:encOid path:@"/secret.png"];
    NSString *encThumbPath = [self.cache thumbCachePathForFile:encFile pixelSize:512];
    [self.createdPaths addObject:encThumbPath];

    SeafEncryptedRepoStub *repo = [SeafEncryptedRepoStub new];
    repo.repoId = @"repo-grid-test";
    repo.encrypted = YES;
    id rootFolder = [self.connection valueForKey:@"rootFolder"];
    [rootFolder setValue:@[repo] forKey:@"items"];

    [self.cache saveThumbFromEncrypetedFile:encFile];
    NSPredicate *encExists = [NSPredicate predicateWithBlock:^BOOL(id obj, NSDictionary *bindings) {
        return [[NSFileManager defaultManager] fileExistsAtPath:encThumbPath];
    }];
    XCTestExpectation *encExp = [self expectationForPredicate:encExists evaluatedWithObject:self handler:nil];
    [self waitForExpectations:@[encExp] timeout:5.0];

    UIImage *encThumb = [UIImage imageWithContentsOfFile:encThumbPath];
    XCTAssertNotNil(encThumb);
    XCTAssertEqual(CGImageGetWidth(encThumb.CGImage), 512u);
    XCTAssertEqual(CGImageGetHeight(encThumb.CGImage), 384u);
}

- (void)testLazyReloadMarksHiddenTableDirtyWithoutReloading {
    UIViewController *vc = [[NSClassFromString(@"SeafFileViewController") alloc] init];
    SeafMockReloadTableView *mockTable = [[SeafMockReloadTableView alloc] initWithFrame:CGRectMake(0, 0, 390, 844) style:UITableViewStylePlain];
    UICollectionViewFlowLayout *layout = [[UICollectionViewFlowLayout alloc] init];
    SeafMockReloadCollectionView *mockGrid = [[SeafMockReloadCollectionView alloc] initWithFrame:CGRectMake(0, 0, 390, 844) collectionViewLayout:layout];

    [vc setValue:mockTable forKey:@"tableView"];
    [vc setValue:mockGrid forKey:@"collectionView"];
    [vc setValue:@YES forKey:@"gridModeEnabled"];

    // Set non-root directory so isGridModeActive evaluates to YES.
    id dir = [[NSClassFromString(@"SeafDir") alloc] initWithConnection:self.connection
                                                                   oid:@"dir-oid"
                                                                repoId:@"repo-grid-test"
                                                                  perm:@"rw"
                                                                  name:@"Photos"
                                                                  path:@"/Photos"
                                                                 mtime:1700000000];
    [vc setValue:dir forKey:@"_directory"];

    [vc reloadActiveContentView];
    XCTAssertEqual(mockGrid.reloadCount, 1);
    XCTAssertEqual(mockTable.reloadCount, 0);
    XCTAssertTrue([vc tableNeedsReload]);
    XCTAssertFalse([vc collectionNeedsReload]);
}

- (void)testEncryptedThumbBlockedBeforeCacheReadAndInCallbacks {
    UIImage *placeholder = MakeTestImage(CGSizeMake(32, 32));
    UIImage *secretThumb = MakeTestImage(CGSizeMake(512, 384));
    NSData *pngData = UIImagePNGRepresentation(secretThumb);
    XCTAssertNotNil(pngData);

    NSString *encOid = [NSString stringWithFormat:@"oid-enc-gate-%@", NSUUID.UUID.UUIDString];
    id encFile = [self makeFileNamed:@"secret.png" oid:encOid path:@"/secret.png"];
    NSString *thumbPath = [self.cache thumbCachePathForFile:encFile pixelSize:512];
    [[NSFileManager defaultManager] createDirectoryAtPath:[thumbPath stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    XCTAssertTrue([pngData writeToFile:thumbPath atomically:YES]);
    [self.createdPaths addObject:thumbPath];
    [self.cache saveThumbToCache:secretThumb key:thumbPath];

    SeafEncryptedRepoStub *repo = [SeafEncryptedRepoStub new];
    repo.repoId = @"repo-grid-test";
    repo.encrypted = YES;
    repo.locked = YES;
    id rootFolder = [self.connection valueForKey:@"rootFolder"];
    [rootFolder setValue:@[repo] forKey:@"items"];

    // 1) Locked repo must not read cached memory thumb.
    UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, 100, 100)];
    [iv seaf_setThumbForFile:encFile targetSize:256 placeholder:placeholder completed:nil];
    XCTAssertEqual(iv.image, placeholder);
    XCTAssertEqual([iv seaf_displayedThumbPixelSize], 0);

    // 2) Locking repo while disk read is queued must prevent async UI update.
    [self.cache clearThumbMemoryAndFailureCaches];
    repo.locked = NO;
    NSOperationQueue *warmQueue = [self.cache valueForKey:@"thumbWarmQueue"];
    BOOL wasSuspended = warmQueue.isSuspended;
    XCTestExpectation *cbExp = [self expectationWithDescription:@"disk callback after mid-flight lock"];
    __block UIImage *callbackImage = nil;
    __block int callbackSize = -1;
    @try {
        [warmQueue setSuspended:YES];
        [iv seaf_setThumbForFile:encFile targetSize:256 placeholder:placeholder completed:^(UIImage *image, int resolvedSize) {
            callbackImage = image;
            callbackSize = resolvedSize;
            [cbExp fulfill];
        }];
        repo.locked = YES;
        [warmQueue setSuspended:wasSuspended];
        [self waitForExpectations:@[cbExp] timeout:5.0];
    } @finally {
        [warmQueue setSuspended:wasSuspended];
    }
    XCTAssertEqual(callbackImage, placeholder);
    XCTAssertEqual(callbackSize, 0);
    XCTAssertEqual(iv.image, placeholder);
    XCTAssertEqual([iv seaf_displayedThumbPixelSize], 0);
}

- (void)testAutoSyncAndManualUploadSeed512pxBeforeCleanup {
    UIImage *sourceImg = MakeTestImage(CGSizeMake(1200, 900));
    NSData *pngData = UIImagePNGRepresentation(sourceImg);
    XCTAssertNotNil(pngData);
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"seaf-upload-seed-%@", NSUUID.UUID.UUIDString]];
    [fm createDirectoryAtPath:tempDir withIntermediateDirectories:YES attributes:nil error:nil];
    [self.createdPaths addObject:tempDir];

    id dir = [[NSClassFromString(@"SeafDir") alloc] initWithConnection:self.connection
                                                                   oid:@"dir-upload"
                                                                repoId:@"repo-grid-test"
                                                                  perm:@"rw"
                                                                  name:@"Photos"
                                                                  path:@"/Photos"
                                                                 mtime:1700000000];

    // 1) Auto-sync upload: cleanup removes lpath immediately, yet `{oid}-512px` is still seeded.
    NSString *autoLpath = [tempDir stringByAppendingPathComponent:@"auto.png"];
    XCTAssertTrue([pngData writeToFile:autoLpath atomically:YES]);
    NSString *autoOid = [NSString stringWithFormat:@"oid-auto-%@", NSUUID.UUID.UUIDString];
    id autoFile = [self makeFileNamed:@"auto.png" oid:autoOid path:@"/Photos/auto.png"];
    NSString *autoThumbPath = [self.cache thumbCachePathForFile:autoFile pixelSize:512];
    [self.createdPaths addObject:autoThumbPath];

    id autoUpload = [[NSClassFromString(@"SeafUploadFile") alloc] initWithPath:autoLpath];
    id autoModel = [autoUpload valueForKey:@"model"];
    [autoModel setValue:@YES forKey:@"uploading"];
    [autoModel setValue:@YES forKey:@"uploadFileAutoSync"];
    [autoUpload setValue:dir forKey:@"udir"];
    [autoUpload finishUpload:YES oid:autoOid error:nil];

    XCTAssertFalse([fm fileExistsAtPath:autoLpath]);
    NSPredicate *autoExists = [NSPredicate predicateWithBlock:^BOOL(id obj, NSDictionary *bindings) {
        return [fm fileExistsAtPath:autoThumbPath];
    }];
    XCTestExpectation *autoExp = [self expectationForPredicate:autoExists evaluatedWithObject:self handler:nil];
    [self waitForExpectations:@[autoExp] timeout:5.0];
    UIImage *autoThumb = [UIImage imageWithContentsOfFile:autoThumbPath];
    XCTAssertNotNil(autoThumb);
    XCTAssertEqual(CGImageGetWidth(autoThumb.CGImage), 512u);
    XCTAssertEqual(CGImageGetHeight(autoThumb.CGImage), 384u);

    // 2) Manual upload: links lpath -> documentPath:oid and seeds `{oid}-512px` from docPath.
    NSString *manualLpath = [tempDir stringByAppendingPathComponent:@"manual.png"];
    XCTAssertTrue([pngData writeToFile:manualLpath atomically:YES]);
    NSString *manualOid = [NSString stringWithFormat:@"oid-manual-%@", NSUUID.UUID.UUIDString];
    NSString *docPath = [[NSClassFromString(@"SeafStorage") sharedObject] documentPath:manualOid];
    [fm createDirectoryAtPath:[docPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    [self.createdPaths addObject:docPath];
    id manualFile = [self makeFileNamed:@"manual.png" oid:manualOid path:@"/Photos/manual.png"];
    NSString *manualThumbPath = [self.cache thumbCachePathForFile:manualFile pixelSize:512];
    [self.createdPaths addObject:manualThumbPath];

    id manualUpload = [[NSClassFromString(@"SeafUploadFile") alloc] initWithPath:manualLpath];
    id manualModel = [manualUpload valueForKey:@"model"];
    [manualModel setValue:@YES forKey:@"uploading"];
    [manualModel setValue:@NO forKey:@"uploadFileAutoSync"];
    [manualUpload setValue:dir forKey:@"udir"];
    [manualUpload finishUpload:YES oid:manualOid error:nil];

    XCTAssertTrue([fm fileExistsAtPath:docPath]);
    NSPredicate *manualExists = [NSPredicate predicateWithBlock:^BOOL(id obj, NSDictionary *bindings) {
        return [fm fileExistsAtPath:manualThumbPath];
    }];
    XCTestExpectation *manualExp = [self expectationForPredicate:manualExists evaluatedWithObject:self handler:nil];
    [self waitForExpectations:@[manualExp] timeout:5.0];
    UIImage *manualThumb = [UIImage imageWithContentsOfFile:manualThumbPath];
    XCTAssertNotNil(manualThumb);
    XCTAssertEqual(CGImageGetWidth(manualThumb.CGImage), 512u);
    XCTAssertEqual(CGImageGetHeight(manualThumb.CGImage), 384u);
}

- (void)testWaitingEntriesEvictedOnCacheClearGenerationBump {
    id originalReachability = [self.taskMgr valueForKey:@"reachabilityManager"];
    NSOperationQueue *originQueue = [self.taskMgr valueForKey:@"originThumbQueue"];
    BOOL wasSuspended = originQueue.isSuspended;
    id t1 = nil, t2Old = nil, t2New = nil;
    @try {
        [originQueue setSuspended:YES];
        [self.taskMgr setValue:[SeafAlwaysReachableStub new] forKey:@"reachabilityManager"];
        [self.taskMgr configureMainAppThumbnailSchedulerWithMaxConcurrentPerOrigin:1 maxLongTasks:1];

        id img1 = [self makeFileNamed:@"gen1.jpg" oid:@"oid-gen-1" path:@"/gen1.jpg"];
        id img2 = [self makeFileNamed:@"gen2.jpg" oid:@"oid-gen-2" path:@"/gen2.jpg"];

        XCTestExpectation *oldEvictedExp = [self expectationWithDescription:@"old waiting entry evicted on clear"];
        __block BOOL oldSuccess = YES;
        t1 = [self.taskMgr subscribeThumbForFile:img1 pixelSize:512 priority:200 completion:nil];
        t2Old = [self.taskMgr subscribeThumbForFile:img2 pixelSize:512 priority:200 completion:^(BOOL success, UIImage *image, int pixelSize, BOOL fallbackEligible) {
            oldSuccess = success;
            [oldEvictedExp fulfill];
        }];

        [self.cache clearThumbMemoryAndFailureCaches];
        NSUInteger newClearGen = [self.cache thumbCacheClearGeneration];

        t2New = [self.taskMgr subscribeThumbForFile:img2 pixelSize:512 priority:200 completion:nil];
        [self waitForExpectations:@[oldEvictedExp] timeout:5.0];
        XCTAssertFalse(oldSuccess);

        NSDictionary *waiting = [self.taskMgr valueForKey:@"waitingThumbEntries"];
        XCTAssertEqual(waiting.count, 1u);
        id remainingEntry = waiting.allValues.firstObject;
        XCTAssertEqual([[remainingEntry valueForKey:@"cacheClearGeneration"] unsignedIntegerValue], newClearGen);
    } @finally {
        [self.taskMgr cancelThumbSubscription:t1];
        [self.taskMgr cancelThumbSubscription:t2Old];
        [self.taskMgr cancelThumbSubscription:t2New];
        [self.taskMgr removeAccountQueue:self.connection];
        [originQueue cancelAllOperations];
        [originQueue setSuspended:wasSuspended];
        [self.taskMgr setValue:originalReachability forKey:@"reachabilityManager"];
    }
}

- (void)testWaitingEntriesEvictedOn401AuthBackoff {
    id originalReachability = [self.taskMgr valueForKey:@"reachabilityManager"];
    NSOperationQueue *originQueue = [self.taskMgr valueForKey:@"originThumbQueue"];
    BOOL wasSuspended = originQueue.isSuspended;
    id t1 = nil, t2 = nil;
    @try {
        [originQueue setSuspended:YES];
        [self.taskMgr setValue:[SeafAlwaysReachableStub new] forKey:@"reachabilityManager"];
        [self.taskMgr configureMainAppThumbnailSchedulerWithMaxConcurrentPerOrigin:1 maxLongTasks:1];

        id img1 = [self makeFileNamed:@"auth1.jpg" oid:@"oid-auth-1" path:@"/auth1.jpg"];
        id img2 = [self makeFileNamed:@"auth2.jpg" oid:@"oid-auth-2" path:@"/auth2.jpg"];

        XCTestExpectation *evictedExp = [self expectationWithDescription:@"waiting entry evicted on 401 backoff"];
        __block BOOL img2Success = YES;
        t1 = [self.taskMgr subscribeThumbForFile:img1 pixelSize:512 priority:200 completion:nil];
        t2 = [self.taskMgr subscribeThumbForFile:img2 pixelSize:512 priority:200 completion:^(BOOL success, UIImage *image, int pixelSize, BOOL fallbackEligible) {
            img2Success = success;
            [evictedExp fulfill];
        }];

        NSUInteger authGenBefore = [self.connection authGeneration];
        [self.cache markThumbDownloadUnauthorizedForConnection:self.connection authGeneration:authGenBefore];
        XCTAssertEqual([self.connection authGeneration], authGenBefore);

        [self.taskMgr drainOriginThumbScheduler];
        [self waitForExpectations:@[evictedExp] timeout:5.0];
        XCTAssertFalse(img2Success);

        NSDictionary *waiting = [self.taskMgr valueForKey:@"waitingThumbEntries"];
        NSDictionary *active = [self.taskMgr valueForKey:@"activeThumbEntries"];
        XCTAssertEqual(waiting.count, 0u);
        XCTAssertEqual(active.count, 1u);
    } @finally {
        [self.taskMgr cancelThumbSubscription:t1];
        [self.taskMgr cancelThumbSubscription:t2];
        [self.taskMgr removeAccountQueue:self.connection];
        [originQueue cancelAllOperations];
        [originQueue setSuspended:wasSuspended];
        [self.taskMgr setValue:originalReachability forKey:@"reachabilityManager"];
    }
}

- (void)testFailureCacheIsolatedByAccountIdentifierForSharedRepo {
    NSString *sharedUrl = [NSString stringWithFormat:@"https://shared-test-%@.example.invalid", NSUUID.UUID.UUIDString];
    id connA = [[NSClassFromString(@"SeafConnection") alloc] initWithUrl:sharedUrl cacheProvider:nil];
    id connB = [[NSClassFromString(@"SeafConnection") alloc] initWithUrl:sharedUrl cacheProvider:nil];
    [connA setValue:[@{@"username": @"userA", @"token": @"tokA", @"link": sharedUrl} mutableCopy] forKey:@"info"];
    [connB setValue:[@{@"username": @"userB", @"token": @"tokB", @"link": sharedUrl} mutableCopy] forKey:@"info"];

    id fileA = [[NSClassFromString(@"SeafFile") alloc] initWithConnection:connA
                                                                      oid:@"oid-shared-1"
                                                                   repoId:@"repo-shared"
                                                                     name:@"shared.jpg"
                                                                     path:@"/shared.jpg"
                                                                    mtime:1700000000
                                                                     size:1024];
    id fileB = [[NSClassFromString(@"SeafFile") alloc] initWithConnection:connB
                                                                      oid:@"oid-shared-1"
                                                                   repoId:@"repo-shared"
                                                                     name:@"shared.jpg"
                                                                     path:@"/shared.jpg"
                                                                    mtime:1700000000
                                                                     size:1024];

    [self.cache markThumbDownloadForbiddenForFile:fileA pixelSize:512];
    [self.cache markThumbDownloadPermanentlyFailedForFile:fileA pixelSize:256];

    XCTAssertTrue([self.cache shouldSkipThumbDownloadForFile:fileA pixelSize:512]);
    XCTAssertTrue([self.cache shouldSkipThumbDownloadForFile:fileA pixelSize:256]);
    XCTAssertFalse([self.cache shouldSkipThumbDownloadForFile:fileB pixelSize:512]);
    XCTAssertFalse([self.cache shouldSkipThumbDownloadForFile:fileB pixelSize:256]);

    [self.taskMgr removeAccountQueue:connA];
    [self.taskMgr removeAccountQueue:connB];
}

@end
