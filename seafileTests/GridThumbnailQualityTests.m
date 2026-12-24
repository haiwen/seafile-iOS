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

- (NSString *)documentPath:(NSString *)oid;
- (NSString *)thumbsDir;
- (void)reloadActiveContentView;
- (void)setGridModeEnabled:(BOOL)enabled;
- (BOOL)tableNeedsReload;
- (BOOL)collectionNeedsReload;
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
@end
@implementation SeafMockReloadCollectionView
- (void)reloadData {
    self.reloadCount += 1;
}
@end

@interface SeafEncryptedRepoStub : NSObject
@property (nonatomic, copy) NSString *repoId;
@property (nonatomic, assign) BOOL encrypted;
- (BOOL)passwordRequired;
@end
@implementation SeafEncryptedRepoStub
- (BOOL)passwordRequired { return NO; }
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

@end
