#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "SeafInputItemsProvider.h"
#import "SeafUploadDestinationViewController.h"

@interface NSObject (ExternalImportTestAPI)
- (instancetype)initWithUrl:(NSString *)url cacheProvider:(id)cacheProvider;
- (instancetype)initWithConnection:(id)connection oid:(NSString *)oid repoId:(NSString *)repoId
                              perm:(NSString *)perm name:(NSString *)name path:(NSString *)path
                             mtime:(long long)mtime;
- (NSString *)lpath;
- (NSString *)name;
- (NSString *)accountIdentifier;
- (NSDate *)lastModified;
- (void)cleanup;
- (void)onLeftButtonTapped:(id)sender;
- (void)onConfirm:(id)sender;
- (void)saveLastUsedPath:(id)dir;
- (void)removeAccountQueue:(id)connection;
+ (id)sharedObject;
+ (nullable NSString *)copyExternalFileURL:(NSURL *)url
                               toUploadDir:(NSString *)uploadDir
                              lastModified:(NSDate * _Nullable * _Nullable)outModDate
                                     error:(NSError * _Nullable * _Nullable)outError;
@end

@interface SecurityScopedMockURL : NSURL
@property (nonatomic, assign) NSInteger startCount;
@property (nonatomic, assign) NSInteger stopCount;
@property (nonatomic, assign) BOOL shouldGrantAccess;
@end

@implementation SecurityScopedMockURL

- (BOOL)startAccessingSecurityScopedResource {
    self.startCount++;
    return self.shouldGrantAccess;
}

- (void)stopAccessingSecurityScopedResource {
    self.stopCount++;
}

@end

static NSString *const kTestRepoA = @"00000000-0000-4000-8000-0000000000a1";
static NSString *const kTestRepoB = @"00000000-0000-4000-8000-0000000000b2";

@interface ExternalImportAndShareTests : XCTestCase
@property (nonatomic, strong) NSString *tempDir;
@property (nonatomic, strong) id connA;
@property (nonatomic, strong) id connB;
@end

@implementation ExternalImportAndShareTests

- (void)setUp {
    [super setUp];
    self.tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.tempDir withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *urlA = [NSString stringWithFormat:@"https://a-%@.example.invalid", NSUUID.UUID.UUIDString];
    NSString *urlB = [NSString stringWithFormat:@"https://b-%@.example.invalid", NSUUID.UUID.UUIDString];
    self.connA = [[NSClassFromString(@"SeafConnection") alloc] initWithUrl:urlA cacheProvider:nil];
    self.connB = [[NSClassFromString(@"SeafConnection") alloc] initWithUrl:urlB cacheProvider:nil];
}

- (void)tearDown {
    [[NSFileManager defaultManager] removeItemAtPath:self.tempDir error:nil];
    if (self.connA) [[NSClassFromString(@"SeafDataTaskManager") sharedObject] removeAccountQueue:self.connA];
    if (self.connB) [[NSClassFromString(@"SeafDataTaskManager") sharedObject] removeAccountQueue:self.connB];
    [super tearDown];
}

- (NSData *)samplePDFData {
    return [@"%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n" dataUsingEncoding:NSUTF8StringEncoding];
}

- (NSData *)samplePNGData {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(16, 16)];
    return [renderer PNGDataWithActions:^(UIGraphicsImageRendererContext *context) {
        [[UIColor systemBlueColor] setFill];
        [context fillRect:CGRectMake(0, 0, 16, 16)];
    }];
}

- (void)cleanupLoadedFiles:(NSArray *)files {
    for (id f in files) {
        [f cleanup];
    }
}

#pragma mark - SeafInputItemsProvider Tests

- (void)testSingleProviderWithPDFAndWebURLLoadsPDFWithoutWarning {
    NSItemProvider *provider = [[NSItemProvider alloc] init];
    provider.suggestedName = @"SafariReport";
    NSData *pdfData = [self samplePDFData];
    [provider registerDataRepresentationForTypeIdentifier:UTTypePDF.identifier visibility:NSItemProviderRepresentationVisibilityAll loadHandler:^NSProgress * _Nullable(void (^ _Nonnull completionHandler)(NSData * _Nullable, NSError * _Nullable)) {
        completionHandler(pdfData, nil);
        return nil;
    }];
    NSURL *webURL = [NSURL URLWithString:@"https://example.invalid/SafariReport.pdf"];
    // Also register a URL data representation so registeredTypeIdentifiers contains public.url.
    NSData *urlBytes = [webURL.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
    [provider registerDataRepresentationForTypeIdentifier:UTTypeURL.identifier visibility:NSItemProviderRepresentationVisibilityAll loadHandler:^NSProgress * _Nullable(void (^ _Nonnull completionHandler)(NSData * _Nullable, NSError * _Nullable)) {
        completionHandler(urlBytes, nil);
        return nil;
    }];

    XCTestExpectation *exp = [self expectationWithDescription:@"load PDF+URL"];
    [SeafInputItemsProvider loadItemProviders:@[provider] complete:^(BOOL result, NSArray *array, NSString *errorDisplayMessage) {
        XCTAssertTrue(result);
        XCTAssertEqual(array.count, 1u);
        XCTAssertEqualObjects(errorDisplayMessage, @"");
        id ufile = array.firstObject;
        XCTAssertTrue([[ufile name] hasSuffix:@".pdf"], @"Expected .pdf file, got %@", [ufile name]);
        NSData *loaded = [NSData dataWithContentsOfFile:[ufile lpath]];
        XCTAssertEqualObjects(loaded, pdfData);
        [self cleanupLoadedFiles:array];
        [exp fulfill];
    }];
    [self waitForExpectationsWithTimeout:10 handler:nil];
}

- (void)testTwoProvidersPDFAndWebURLSkipsURLSilently {
    NSItemProvider *pdfProvider = [[NSItemProvider alloc] init];
    pdfProvider.suggestedName = @"Quarterly";
    NSData *pdfData = [self samplePDFData];
    [pdfProvider registerDataRepresentationForTypeIdentifier:UTTypePDF.identifier visibility:NSItemProviderRepresentationVisibilityAll loadHandler:^NSProgress * _Nullable(void (^ _Nonnull completionHandler)(NSData * _Nullable, NSError * _Nullable)) {
        completionHandler(pdfData, nil);
        return nil;
    }];

    NSItemProvider *urlProvider = [[NSItemProvider alloc] initWithObject:[NSURL URLWithString:@"https://example.invalid/doc"]];

    XCTestExpectation *exp = [self expectationWithDescription:@"load two providers"];
    [SeafInputItemsProvider loadItemProviders:@[pdfProvider, urlProvider] complete:^(BOOL result, NSArray *array, NSString *errorDisplayMessage) {
        XCTAssertTrue(result);
        XCTAssertEqual(array.count, 1u);
        XCTAssertEqualObjects(errorDisplayMessage, @"");
        XCTAssertTrue([[array.firstObject name] hasSuffix:@".pdf"]);
        [self cleanupLoadedFiles:array];
        [exp fulfill];
    }];
    [self waitForExpectationsWithTimeout:10 handler:nil];
}

- (void)testPureWebURLOnlyReturnsFailure {
    NSItemProvider *urlProvider = [[NSItemProvider alloc] initWithObject:[NSURL URLWithString:@"https://example.invalid/page"]];

    XCTestExpectation *exp = [self expectationWithDescription:@"pure web URL"];
    [SeafInputItemsProvider loadItemProviders:@[urlProvider] complete:^(BOOL result, NSArray *array, NSString *errorDisplayMessage) {
        XCTAssertFalse(result);
        XCTAssertEqual(array.count, 0u);
        [exp fulfill];
    }];
    [self waitForExpectationsWithTimeout:10 handler:nil];
}

- (void)testFileURLPreferredOverWebURLPreservesNameAndDate {
    NSString *srcPath = [self.tempDir stringByAppendingPathComponent:@"NotesDoc.txt"];
    NSData *content = [@"hello local file" dataUsingEncoding:NSUTF8StringEncoding];
    XCTAssertTrue([content writeToFile:srcPath atomically:YES]);
    NSDate *expectedDate = [NSDate dateWithTimeIntervalSince1970:1700000000];
    [[NSFileManager defaultManager] setAttributes:@{ NSFileModificationDate: expectedDate } ofItemAtPath:srcPath error:nil];

    NSURL *fileURL = [NSURL fileURLWithPath:srcPath];
    NSItemProvider *provider = [[NSItemProvider alloc] init];
    [provider registerObject:fileURL visibility:NSItemProviderRepresentationVisibilityAll];

    XCTestExpectation *exp = [self expectationWithDescription:@"file URL"];
    [SeafInputItemsProvider loadItemProviders:@[provider] complete:^(BOOL result, NSArray *array, NSString *errorDisplayMessage) {
        XCTAssertTrue(result);
        XCTAssertEqual(array.count, 1u);
        XCTAssertEqualObjects(errorDisplayMessage, @"");
        id ufile = array.firstObject;
        XCTAssertEqualObjects([ufile name], @"NotesDoc.txt");
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:[ufile lpath]], content);
        [self cleanupLoadedFiles:array];
        [exp fulfill];
    }];
    [self waitForExpectationsWithTimeout:10 handler:nil];
}

- (void)testPlainTextProviderCreatesTxtFile {
    NSItemProvider *provider = [[NSItemProvider alloc] initWithObject:@"MeetingNotes"];

    XCTestExpectation *exp = [self expectationWithDescription:@"plain text"];
    [SeafInputItemsProvider loadItemProviders:@[provider] complete:^(BOOL result, NSArray *array, NSString *errorDisplayMessage) {
        XCTAssertTrue(result);
        XCTAssertEqual(array.count, 1u);
        XCTAssertEqualObjects(errorDisplayMessage, @"");
        id ufile = array.firstObject;
        XCTAssertTrue([[ufile name] hasSuffix:@".txt"]);
        NSString *text = [NSString stringWithContentsOfFile:[ufile lpath] encoding:NSUTF8StringEncoding error:nil];
        XCTAssertEqualObjects(text, @"MeetingNotes");
        [self cleanupLoadedFiles:array];
        [exp fulfill];
    }];
    [self waitForExpectationsWithTimeout:10 handler:nil];
}

- (void)testStaticPNGImageProviderCreatesPngFile {
    NSData *pngData = [self samplePNGData];
    NSItemProvider *provider = [[NSItemProvider alloc] init];
    provider.suggestedName = @"Snapshot";
    [provider registerDataRepresentationForTypeIdentifier:UTTypePNG.identifier visibility:NSItemProviderRepresentationVisibilityAll loadHandler:^NSProgress * _Nullable(void (^ _Nonnull completionHandler)(NSData * _Nullable, NSError * _Nullable)) {
        completionHandler(pngData, nil);
        return nil;
    }];

    XCTestExpectation *exp = [self expectationWithDescription:@"png image"];
    [SeafInputItemsProvider loadItemProviders:@[provider] complete:^(BOOL result, NSArray *array, NSString *errorDisplayMessage) {
        XCTAssertTrue(result);
        XCTAssertEqual(array.count, 1u);
        XCTAssertEqualObjects(errorDisplayMessage, @"");
        id ufile = array.firstObject;
        XCTAssertTrue([[ufile name] hasSuffix:@".png"], @"Expected .png file, got %@", [ufile name]);
        [self cleanupLoadedFiles:array];
        [exp fulfill];
    }];
    [self waitForExpectationsWithTimeout:10 handler:nil];
}

#pragma mark - SeafUploadDestinationViewController Tests

- (void)testPerAccountPathMemoryIsIsolated {
    SeafUploadDestinationViewController *vcA = [[SeafUploadDestinationViewController alloc] initWithConnection:self.connA];
    SeafUploadDestinationViewController *vcB = [[SeafUploadDestinationViewController alloc] initWithConnection:self.connB];

    id dirA = [[NSClassFromString(@"SeafDir") alloc] initWithConnection:self.connA oid:nil repoId:kTestRepoA perm:@"rw" name:@"FolderA" path:@"/FolderA" mtime:0];
    id dirB = [[NSClassFromString(@"SeafDir") alloc] initWithConnection:self.connB oid:nil repoId:kTestRepoB perm:@"rw" name:@"FolderB" path:@"/FolderB/Sub" mtime:0];

    [vcA saveLastUsedPath:dirA];
    [vcB saveLastUsedPath:dirB];

    NSDictionary *savedA = [SeafUploadDestinationViewController lastUsedPathInfoForAccount:[self.connA accountIdentifier]];
    NSDictionary *savedB = [SeafUploadDestinationViewController lastUsedPathInfoForAccount:[self.connB accountIdentifier]];

    XCTAssertEqualObjects(savedA[@"repoId"], kTestRepoA);
    XCTAssertEqualObjects(savedA[@"path"], @"/FolderA");
    XCTAssertEqualObjects(savedB[@"repoId"], kTestRepoB);
    XCTAssertEqualObjects(savedB[@"path"], @"/FolderB/Sub");

    NSDictionary *latest = [SeafUploadDestinationViewController lastUsedPathInfo];
    XCTAssertEqualObjects(latest[@"account"], [self.connB accountIdentifier]);
}

- (void)testCloseButtonStyleInvokesCancelCallback {
    SeafUploadDestinationViewController *vc = [[SeafUploadDestinationViewController alloc] initWithConnection:self.connA];
    vc.leftButtonStyle = SeafUploadDestinationLeftButtonStyleClose;

    __block BOOL cancelled = NO;
    vc.onCancel = ^(SeafUploadDestinationViewController *picker) {
        cancelled = YES;
    };

    [vc onLeftButtonTapped:nil];
    XCTAssertTrue(cancelled);
}

- (void)testConfirmOnReposRootDoesNotInvokeCallback {
    SeafUploadDestinationViewController *vc = [[SeafUploadDestinationViewController alloc] initWithConnection:self.connA];
    [vc loadViewIfNeeded];

    __block BOOL confirmed = NO;
    vc.onConfirmDirectory = ^(SeafUploadDestinationViewController *picker, SeafDir *directory) {
        confirmed = YES;
    };

    // At initial Libraries root (SeafRepos), selectedDirectory is SeafRepos and must be rejected.
    [vc onConfirm:nil];
    XCTAssertFalse(confirmed);
}

#pragma mark - External Open In Security-Scoped Copy Tests

- (void)testCopyExternalFileURLUsesBalancedSecurityScopedAccessAndPreservesDate {
    NSString *srcPath = [self.tempDir stringByAppendingPathComponent:@"AirDroppedDoc.pdf"];
    NSData *payload = [self samplePDFData];
    XCTAssertTrue([payload writeToFile:srcPath atomically:YES]);
    NSDate *expectedDate = [NSDate dateWithTimeIntervalSince1970:1710000000];
    [[NSFileManager defaultManager] setAttributes:@{ NSFileModificationDate: expectedDate } ofItemAtPath:srcPath error:nil];

    SecurityScopedMockURL *mockURL = [[SecurityScopedMockURL alloc] initFileURLWithPath:srcPath];
    mockURL.shouldGrantAccess = YES;

    NSString *uploadDir = [self.tempDir stringByAppendingPathComponent:@"upload-success"];
    NSDate *actualDate = nil;
    NSError *error = nil;
    NSString *copiedPath = [NSClassFromString(@"SeafAppDelegate") copyExternalFileURL:mockURL
                                                                           toUploadDir:uploadDir
                                                                          lastModified:&actualDate
                                                                                 error:&error];
    XCTAssertNotNil(copiedPath);
    XCTAssertNil(error);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:copiedPath], payload);
    XCTAssertEqualObjects(copiedPath.lastPathComponent, @"AirDroppedDoc.pdf");
    XCTAssertEqualWithAccuracy(actualDate.timeIntervalSince1970, expectedDate.timeIntervalSince1970, 1.0);
    XCTAssertEqual(mockURL.startCount, 1);
    XCTAssertEqual(mockURL.stopCount, 1);
}

- (void)testCopyExternalFileURLBalancesAccessAndCleansDirOnFailure {
    NSString *missingPath = [self.tempDir stringByAppendingPathComponent:@"DoesNotExist.pdf"];
    SecurityScopedMockURL *mockURL = [[SecurityScopedMockURL alloc] initFileURLWithPath:missingPath];
    mockURL.shouldGrantAccess = YES;

    NSString *uploadDir = [self.tempDir stringByAppendingPathComponent:@"upload-failure"];
    NSError *error = nil;
    NSString *copiedPath = [NSClassFromString(@"SeafAppDelegate") copyExternalFileURL:mockURL
                                                                           toUploadDir:uploadDir
                                                                          lastModified:nil
                                                                                 error:&error];
    XCTAssertNil(copiedPath);
    XCTAssertNotNil(error);
    XCTAssertEqual(mockURL.startCount, 1);
    XCTAssertEqual(mockURL.stopCount, 1);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:uploadDir]);
}

@end
