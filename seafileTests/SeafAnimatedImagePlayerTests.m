//
//  SeafAnimatedImagePlayerTests.m
//  seafileLayoutTests
//
//  Unit tests for Issue #570 (GIF/APNG animated image probing, scaling, playback, and lifecycle).
//

#import <XCTest/XCTest.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import "../seafile/SeafAnimatedImagePlayer.h"
#import "../seafile/SeafPGThumbnailCell.h"

// Narrow declarations keep this app-hosted test independent of Pod headers.
@interface SeafPhotoContentViewController : UIViewController
@property (nonatomic, strong, nullable) id seafFile;
@property (nonatomic, strong, readonly) UIImageView *imageView;
@property (nonatomic, assign, readonly) BOOL isDisplayingPlaceholderOrErrorImage;
@property (nonatomic, strong, nullable) SeafAnimatedImagePlayer *animatedImagePlayer;
- (void)loadImage;
- (void)releaseImageMemory;
- (void)didBecomeCurrentVisiblePage;
- (void)didResignCurrentVisiblePage;
- (void)prepareForReuse;
- (nullable NSString *)resolvedAnimatedImagePathForSeafFile:(id)sFile;
- (void)configureAnimatedPlayerWithFileURL:(nullable NSURL *)fileURL
                                      data:(nullable NSData *)data
                                  metadata:(SeafAnimatedImageMetadata *)metadata
                          coverDisplaySize:(CGSize)coverDisplaySize;
- (void)handleAppDidEnterBackground:(NSNotification *)notification;
- (void)handleAppWillEnterForeground:(NSNotification *)notification;
- (void)handleAnimatedImagesSettingChanged:(NSNotification *)notification;
@end

@interface SeafPhotoGalleryViewController : UIViewController
@property (nonatomic, readonly) UICollectionView *thumbnailCollection;
@property (nonatomic, readonly) SeafPhotoContentViewController *currentContentVC;
- (instancetype)initWithPhotos:(NSArray *)files currentItem:(id)item master:(nullable id)master;
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView;
- (void)centerThumbnailForIndex:(NSUInteger)index animated:(BOOL)animated;
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate;
@end

@interface SeafPGThumbnailCellViewModel : NSObject
@property (nonatomic, readonly) UIImage *thumbnailImage;
@property (nonatomic, readonly) BOOL isLoading;
- (instancetype)initWithPreviewItem:(id)item;
- (void)loadThumbnailIfNeeded;
- (void)cancelThumbnailLoad;
@end

@interface SeafFile : NSObject
- (BOOL)hasCache;
- (NSString *)thumbPath:(NSString *)oid;
- (UIImage *)icon;
- (UIImage *)thumb;
- (void)finishDownload:(NSString *)oid;
- (void)setThumbCompleteBlock:(void (^)(BOOL))block;
@end

@interface NSObject (AnimatedImageTestModelAPI)
+ (id)sharedObject;
- (NSString *)documentPath:(NSString *)fileId;
- (instancetype)initWithUrl:(NSString *)url cacheProvider:(id)cacheProvider;
- (void)removeAccountQueue:(id)connection;
- (instancetype)initWithConnection:(id)connection
                               oid:(nullable NSString *)anId
                            repoId:(NSString *)aRepoId
                              name:(NSString *)aName
                              path:(NSString *)aPath
                             mtime:(long long)mtime
                              size:(unsigned long long)size;
- (void)setOoid:(nullable NSString *)ooid;
- (nullable NSString *)ooid;
- (void)setMpath:(nullable NSString *)mpath;
- (nullable NSString *)mpath;
- (void)setDelegate:(nullable id)delegate;
- (nullable id)delegate;
- (void)finishDownloadThumb:(BOOL)success;
+ (BOOL)isImageFile:(NSString *)name;
+ (BOOL)isServerThumbImageFile:(NSString *)name;
+ (NSString *)mimeType:(NSString *)fileName;
@end

static const void *kPendingCompletionsKey = &kPendingCompletionsKey;
static const void *kMockImageKey = &kMockImageKey;

static BOOL TestFakeSeafFileHasCache(id self, SEL _cmd) {
    return YES;
}

static void TestFakeSeafFileGetImageWithCompletion(id self, SEL _cmd, void (^completion)(UIImage * _Nullable image)) {
    NSMutableArray *pending = objc_getAssociatedObject(self, kPendingCompletionsKey);
    if (pending) {
        [pending addObject:[completion copy]];
        return;
    }
    UIImage *mockImage = objc_getAssociatedObject(self, kMockImageKey);
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (completion) {
            completion(mockImage);
        }
    });
}

static Class TestFakeSeafFileClass(void) {
    static Class fakeClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class baseClass = NSClassFromString(@"SeafFile");
        NSString *name = @"SeafAnimatedImageTestFakeFile";
        fakeClass = NSClassFromString(name);
        if (!fakeClass && baseClass) {
            fakeClass = objc_allocateClassPair(baseClass, name.UTF8String, 0);
            class_addMethod(fakeClass, @selector(hasCache), (IMP)TestFakeSeafFileHasCache, "B@:");
            class_addMethod(fakeClass, NSSelectorFromString(@"getImageWithCompletion:"), (IMP)TestFakeSeafFileGetImageWithCompletion, "v@:@?");
            objc_registerClassPair(fakeClass);
        }
    });
    return fakeClass;
}

@interface SeafAnimatedImagePlayerTests : XCTestCase
@property (nonatomic, strong) NSString *tempDir;
@property (nonatomic, strong) NSMutableArray<NSString *> *cleanupPaths;
@property (nonatomic, strong) id testConnection;
@end

@implementation SeafAnimatedImagePlayerTests

- (void)setUp {
    [super setUp];
    [SeafAnimatedImagePlayer setAutoPlayEnabledOverride:@(YES)];
    self.tempDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.tempDir withIntermediateDirectories:YES attributes:nil error:nil];
    self.cleanupPaths = [NSMutableArray array];
    NSString *url = [NSString stringWithFormat:@"https://%@.example.invalid", NSUUID.UUID.UUIDString];
    self.testConnection = [[NSClassFromString(@"SeafConnection") alloc] initWithUrl:url cacheProvider:nil];
}

- (void)tearDown {
    [SeafAnimatedImagePlayer setAutoPlayEnabledOverride:nil];
    for (NSString *path in self.cleanupPaths) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
    if (self.testConnection) {
        [[NSClassFromString(@"SeafDataTaskManager") sharedObject] removeAccountQueue:self.testConnection];
    }
    if (self.tempDir) {
        [[NSFileManager defaultManager] removeItemAtPath:self.tempDir error:nil];
    }
    [super tearDown];
}

- (id)createFakeSeafFileWithName:(NSString *)name
                            ooid:(NSString *)ooid
                            data:(NSData *)data
                   mockCoverSize:(CGSize)coverSize
                   deferCallback:(BOOL)deferCallback
              pendingCompletions:(NSMutableArray * _Nullable * _Nullable)outPending {
    id storage = [NSClassFromString(@"SeafStorage") sharedObject];
    NSString *docPath = [storage documentPath:ooid];
    NSString *parentDir = [docPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:parentDir withIntermediateDirectories:YES attributes:nil error:nil];
    XCTAssertTrue([data writeToFile:docPath atomically:YES]);
    [self.cleanupPaths addObject:docPath];

    Class fakeClass = TestFakeSeafFileClass();
    XCTAssertNotNil(fakeClass);
    id file = [[fakeClass alloc] initWithConnection:self.testConnection
                                                oid:ooid
                                             repoId:@"00000000-0000-4000-8000-000000000001"
                                               name:name
                                               path:[@"/" stringByAppendingString:name]
                                              mtime:1700000000
                                               size:data.length];
    [file setOoid:ooid];

    UIImage *cover = [UIImage imageWithCGImage:[self createSolidCGImageWithSize:coverSize color:UIColor.blueColor hasAlpha:NO]];
    objc_setAssociatedObject(file, kMockImageKey, cover, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (deferCallback) {
        NSMutableArray *pending = [NSMutableArray array];
        objc_setAssociatedObject(file, kPendingCompletionsKey, pending, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (outPending) {
            *outPending = pending;
        }
    }
    return file;
}

- (void)waitForCondition:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout description:(NSString *)description {
    XCTestExpectation *exp = [self expectationWithDescription:description];
    __block BOOL done = NO;
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.02 repeats:YES block:^(NSTimer * _Nonnull t) {
        if (condition() && !done) {
            done = YES;
            [t invalidate];
            [exp fulfill];
        }
    }];
    [self waitForExpectations:@[exp] timeout:timeout];
    [timer invalidate];
}

#pragma mark - Fixture Helpers

- (CGImageRef)createSolidCGImageWithSize:(CGSize)size color:(UIColor *)color hasAlpha:(BOOL)hasAlpha CF_RETURNS_RETAINED {
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.scale = 1.0;
    fmt.opaque = !hasAlpha;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    UIImage *img = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull context) {
        if (hasAlpha) {
            [[UIColor clearColor] setFill];
            CGContextClearRect(context.CGContext, CGRectMake(0, 0, size.width, size.height));
            [color setFill];
            CGContextFillRect(context.CGContext, CGRectMake(2, 2, size.width - 4, size.height - 4));
        } else {
            [color setFill];
            CGContextFillRect(context.CGContext, CGRectMake(0, 0, size.width, size.height));
        }
    }];
    return CGImageRetain(img.CGImage);
}

- (NSData *)createGIFDataWithFrameCount:(NSUInteger)frameCount
                              loopCount:(NSUInteger)loopCount
                                   size:(CGSize)size
                             frameDelay:(NSTimeInterval)delay
                               hasAlpha:(BOOL)hasAlpha {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
                                                                  (__bridge CFStringRef)UTTypeGIF.identifier,
                                                                  frameCount,
                                                                  NULL);
    NSDictionary *fileProps = @{
        (id)kCGImagePropertyGIFDictionary: @{
            (id)kCGImagePropertyGIFLoopCount: @(loopCount)
        }
    };
    CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)fileProps);

    NSArray<UIColor *> *colors = @[UIColor.redColor, UIColor.greenColor, UIColor.blueColor, UIColor.orangeColor];
    NSDictionary *frameProps = @{
        (id)kCGImagePropertyGIFDictionary: @{
            (id)kCGImagePropertyGIFDelayTime: @(delay),
            (id)kCGImagePropertyGIFUnclampedDelayTime: @(delay)
        }
    };

    for (NSUInteger i = 0; i < frameCount; i++) {
        CGImageRef cgImg = [self createSolidCGImageWithSize:size color:colors[i % colors.count] hasAlpha:hasAlpha];
        CGImageDestinationAddImage(dest, cgImg, (__bridge CFDictionaryRef)frameProps);
        CGImageRelease(cgImg);
    }
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    XCTAssertTrue(ok);
    return data;
}

- (NSData *)createAPNGDataWithFrameCount:(NSUInteger)frameCount size:(CGSize)size loopCount:(NSUInteger)loopCount {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
                                                                  (__bridge CFStringRef)UTTypePNG.identifier,
                                                                  frameCount,
                                                                  NULL);
    NSDictionary *fileProps = @{
        (id)kCGImagePropertyPNGDictionary: @{
            (id)kCGImagePropertyAPNGLoopCount: @(loopCount)
        }
    };
    CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)fileProps);

    NSArray<UIColor *> *colors = @[UIColor.cyanColor, UIColor.magentaColor, UIColor.yellowColor];
    NSDictionary *frameProps = @{
        (id)kCGImagePropertyPNGDictionary: @{
            (id)kCGImagePropertyAPNGDelayTime: @(0.05)
        }
    };
    for (NSUInteger i = 0; i < frameCount; i++) {
        CGImageRef cgImg = [self createSolidCGImageWithSize:size color:colors[i % colors.count] hasAlpha:YES];
        CGImageDestinationAddImage(dest, cgImg, (__bridge CFDictionaryRef)frameProps);
        CGImageRelease(cgImg);
    }
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    XCTAssertTrue(ok);
    return data;
}

- (NSData *)createJPEGDataWithSize:(CGSize)size {
    CGImageRef cgImg = [self createSolidCGImageWithSize:size color:UIColor.purpleColor hasAlpha:NO];
    UIImage *img = [UIImage imageWithCGImage:cgImg];
    CGImageRelease(cgImg);
    return UIImageJPEGRepresentation(img, 0.9);
}

#pragma mark - Probing Tests

- (void)testProbeMultiFrameGIF_InfiniteAndFiniteLoopCount {
    NSData *infData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(40, 30) frameDelay:0.04 hasAlpha:NO];
    NSString *infPath = [self.tempDir stringByAppendingPathComponent:@"ooid_inf"];
    [infData writeToFile:infPath atomically:YES];

    XCTestExpectation *exp1 = [self expectationWithDescription:@"probe infinite gif"];
    [SeafAnimatedImagePlayer probeAnimatableAtURL:[NSURL fileURLWithPath:infPath]
                                         fileName:@"sample.GIF"
                                 coverDisplaySize:CGSizeMake(40, 30)
                                       completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        XCTAssertNotNil(metadata);
        XCTAssertEqual(metadata.frameCount, (size_t)3);
        XCTAssertEqual(metadata.loopCount, (NSUInteger)0);
        XCTAssertEqual(metadata.pixelSize.width, 40.0);
        XCTAssertEqual(metadata.pixelSize.height, 30.0);
        [exp1 fulfill];
    }];

    NSData *onceData = [self createGIFDataWithFrameCount:3 loopCount:1 size:CGSizeMake(40, 30) frameDelay:0.04 hasAlpha:YES];
    NSString *oncePath = [self.tempDir stringByAppendingPathComponent:@"ooid_once"];
    [onceData writeToFile:oncePath atomically:YES];

    XCTestExpectation *exp2 = [self expectationWithDescription:@"probe finite loop gif with alpha"];
    [SeafAnimatedImagePlayer probeAnimatableAtURL:[NSURL fileURLWithPath:oncePath]
                                         fileName:@"transparent.gif"
                                 coverDisplaySize:CGSizeMake(20, 15)
                                       completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        XCTAssertNotNil(metadata);
        XCTAssertEqual(metadata.frameCount, (size_t)3);
        XCTAssertEqual(metadata.loopCount, (NSUInteger)1);
        XCTAssertTrue(metadata.hasAlpha);
        XCTAssertNotNil(metadata.alphaCoverImage);
        XCTAssertEqualWithAccuracy(metadata.alphaCoverImage.size.width, 20.0, 0.1);
        XCTAssertEqualWithAccuracy(metadata.alphaCoverImage.size.height, 15.0, 0.1);
        [exp2 fulfill];
    }];

    [self waitForExpectations:@[exp1, exp2] timeout:5.0];
}

- (void)testProbeAPNG_Succeeds {
    NSData *apngData = [self createAPNGDataWithFrameCount:3 size:CGSizeMake(32, 32) loopCount:0];
    XCTestExpectation *exp = [self expectationWithDescription:@"probe apng"];
    [SeafAnimatedImagePlayer probeAnimatableWithData:apngData
                                            fileName:@"anim.png"
                                    coverDisplaySize:CGSizeMake(32, 32)
                                          completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        XCTAssertNotNil(metadata);
        XCTAssertEqual(metadata.frameCount, (size_t)3);
        XCTAssertEqual(metadata.loopCount, (NSUInteger)0);
        [exp fulfill];
    }];
    [self waitForExpectations:@[exp] timeout:5.0];
}

- (void)testProbeRejectsSingleFrameGIF_FakeGIF_AndCorruptData {
    NSData *singleData = [self createGIFDataWithFrameCount:1 loopCount:0 size:CGSizeMake(20, 20) frameDelay:0.1 hasAlpha:NO];
    NSData *jpegData = [self createJPEGDataWithSize:CGSizeMake(20, 20)];
    NSData *corruptData = [@"GIF89a_corrupt_bytes" dataUsingEncoding:NSUTF8StringEncoding];

    XCTestExpectation *exp1 = [self expectationWithDescription:@"single frame"];
    [SeafAnimatedImagePlayer probeAnimatableWithData:singleData
                                            fileName:@"single.gif"
                                    coverDisplaySize:CGSizeMake(20, 20)
                                          completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        XCTAssertNil(metadata);
        [exp1 fulfill];
    }];

    XCTestExpectation *exp2 = [self expectationWithDescription:@"jpeg masquerading as gif"];
    [SeafAnimatedImagePlayer probeAnimatableWithData:jpegData
                                            fileName:@"fake.gif"
                                    coverDisplaySize:CGSizeMake(20, 20)
                                          completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        XCTAssertNil(metadata);
        [exp2 fulfill];
    }];

    XCTestExpectation *exp3 = [self expectationWithDescription:@"corrupt data"];
    [SeafAnimatedImagePlayer probeAnimatableWithData:corruptData
                                            fileName:@"broken.gif"
                                    coverDisplaySize:CGSizeMake(20, 20)
                                          completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        XCTAssertNil(metadata);
        [exp3 fulfill];
    }];

    [self waitForExpectations:@[exp1, exp2, exp3] timeout:5.0];
}

#pragma mark - Budget & Scale Alignment Tests

- (void)testPixelBudgetAllowsScreenRecordingAndRejectsOversized {
    XCTAssertTrue([SeafAnimatedImagePlayer isPixelSizeWithinBudget:CGSizeMake(1206, 2622)]);
    XCTAssertTrue([SeafAnimatedImagePlayer isPixelSizeWithinBudget:CGSizeMake(2048, 4096)]);
    XCTAssertFalse([SeafAnimatedImagePlayer isPixelSizeWithinBudget:CGSizeMake(4096, 4096)]);
    XCTAssertFalse([SeafAnimatedImagePlayer isPixelSizeWithinBudget:CGSizeMake(5000, 5000)]);
    XCTAssertFalse([SeafAnimatedImagePlayer isPixelSizeWithinBudget:CGSizeMake(0, 100)]);
}

- (void)testFrameImageScalePreservesCoverDisplaySize {
    // 3000x2000 raw frame displayed with a 2000x1333.33 (@1x) or 1000x666.67 (@2x) cover
    CGImageRef wideCG = [self createSolidCGImageWithSize:CGSizeMake(300, 200) color:UIColor.redColor hasAlpha:NO];
    UIImage *at2x = [SeafAnimatedImagePlayer frameImageFromCGImage:wideCG
                                                         orientation:UIImageOrientationUp
                                                    coverDisplaySize:CGSizeMake(150, 100)];
    XCTAssertEqualWithAccuracy(at2x.size.width, 150.0, 0.01);
    XCTAssertEqualWithAccuracy(at2x.size.height, 100.0, 0.01);
    XCTAssertEqualWithAccuracy(at2x.scale, 2.0, 0.01);

    // Sideways EXIF orientation (Right): pixelWidth for display is CGImageGetHeight (200)
    UIImage *rotated = [SeafAnimatedImagePlayer frameImageFromCGImage:wideCG
                                                            orientation:UIImageOrientationRight
                                                       coverDisplaySize:CGSizeMake(100, 150)];
    XCTAssertEqualWithAccuracy(rotated.size.width, 100.0, 0.01);
    XCTAssertEqualWithAccuracy(rotated.size.height, 150.0, 0.01);
    CGImageRelease(wideCG);
}

#pragma mark - Playback, Invalidate, Accessibility & Finite Loop Tests

- (void)testAutoPlayDisabledPreventsStart {
    [SeafAnimatedImagePlayer setAutoPlayEnabledOverride:@(NO)];
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(24, 24) frameDelay:0.03 hasAlpha:NO];
    SeafAnimatedImageMetadata *meta = [[SeafAnimatedImageMetadata alloc] init];
    meta.frameCount = 3;
    meta.loopCount = 0;
    meta.pixelSize = CGSizeMake(24, 24);

    __block NSUInteger frames = 0;
    SeafAnimatedImagePlayer *player = [[SeafAnimatedImagePlayer alloc] initWithData:gifData
                                                                           metadata:meta
                                                                   coverDisplaySize:CGSizeMake(24, 24)
                                                                       frameHandler:^(UIImage * _Nonnull frame) {
        frames++;
    }];
    [player start];
    XCTAssertFalse(player.isPlaying);
    XCTAssertEqual(frames, (NSUInteger)0);
    [player invalidate];
}

- (void)testPlaybackEmitsFrames_PauseAndInvalidateStopCallbacks {
    NSData *gifData = [self createGIFDataWithFrameCount:4 loopCount:0 size:CGSizeMake(24, 24) frameDelay:0.03 hasAlpha:NO];
    NSString *path = [self.tempDir stringByAppendingPathComponent:@"play_test"];
    [gifData writeToFile:path atomically:YES];

    SeafAnimatedImageMetadata *meta = [[SeafAnimatedImageMetadata alloc] init];
    meta.frameCount = 4;
    meta.loopCount = 0;
    meta.pixelSize = CGSizeMake(24, 24);

    XCTestExpectation *firstFramesExp = [self expectationWithDescription:@"emits frames on main thread"];
    __block NSUInteger count = 0;
    __block BOOL fulfilled = NO;

    SeafAnimatedImagePlayer *player = [[SeafAnimatedImagePlayer alloc] initWithFileURL:[NSURL fileURLWithPath:path]
                                                                              metadata:meta
                                                                      coverDisplaySize:CGSizeMake(24, 24)
                                                                          frameHandler:^(UIImage * _Nonnull frame) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertEqualWithAccuracy(frame.size.width, 24.0, 0.01);
        count++;
        if (count >= 2 && !fulfilled) {
            fulfilled = YES;
            [firstFramesExp fulfill];
        }
    }];
    [player start];
    XCTAssertTrue(player.isPlaying);
    [self waitForExpectations:@[firstFramesExp] timeout:3.0];

    [player pause];
    XCTAssertFalse(player.isPlaying);
    NSUInteger countAtPause = count;

    // Wait briefly to ensure paused player emits no more frames, then resume
    XCTestExpectation *pauseHoldExp = [self expectationWithDescription:@"pause holds"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [pauseHoldExp fulfill];
    });
    [self waitForExpectations:@[pauseHoldExp] timeout:1.0];
    XCTAssertEqual(count, countAtPause);

    XCTestExpectation *resumeExp = [self expectationWithDescription:@"resume emits"];
    __block BOOL resumed = NO;
    // Recreate isn't needed; re-start same player and wait for count to increase
    [player start];
    XCTAssertTrue(player.isPlaying);
    NSTimer *pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.02 repeats:YES block:^(NSTimer * _Nonnull timer) {
        if (count > countAtPause && !resumed) {
            resumed = YES;
            [timer invalidate];
            [resumeExp fulfill];
        }
    }];
    [self waitForExpectations:@[resumeExp] timeout:3.0];
    [pollTimer invalidate];

    [player invalidate];
    XCTAssertFalse(player.isPlaying);
    NSUInteger countAtInvalidate = count;

    XCTestExpectation *invalidateHoldExp = [self expectationWithDescription:@"invalidate drops all further callbacks"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [invalidateHoldExp fulfill];
    });
    [self waitForExpectations:@[invalidateHoldExp] timeout:1.0];
    XCTAssertEqual(count, countAtInvalidate);
}

- (void)testFiniteLoopCountCompletesAndDoesNotReplay {
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:1 size:CGSizeMake(20, 20) frameDelay:0.03 hasAlpha:NO];
    SeafAnimatedImageMetadata *meta = [[SeafAnimatedImageMetadata alloc] init];
    meta.frameCount = 3;
    meta.loopCount = 1;
    meta.pixelSize = CGSizeMake(20, 20);

    XCTestExpectation *doneExp = [self expectationWithDescription:@"single loop finishes"];
    __block NSUInteger emitted = 0;
    __block SeafAnimatedImagePlayer *player = nil;
    player = [[SeafAnimatedImagePlayer alloc] initWithData:gifData
                                                  metadata:meta
                                          coverDisplaySize:CGSizeMake(20, 20)
                                              frameHandler:^(UIImage * _Nonnull frame) {
        emitted++;
    }];
    [player start];

    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.02 repeats:YES block:^(NSTimer * _Nonnull t) {
        if (player.hasFinished) {
            [t invalidate];
            [doneExp fulfill];
        }
    }];
    [self waitForExpectations:@[doneExp] timeout:3.0];
    [timer invalidate];

    XCTAssertTrue(player.hasFinished);
    XCTAssertFalse(player.isPlaying);
    XCTAssertEqual(emitted, (NSUInteger)3);

    // Calling start again after natural finish must be a no-op
    [player start];
    XCTAssertFalse(player.isPlaying);
    XCTAssertEqual(emitted, (NSUInteger)3);
    [player invalidate];
}

#pragma mark - Content ViewController Lifecycle Tests

- (void)testContentViewControllerLifecycleControlsAnimatedPlayer {
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(24, 24) frameDelay:0.03 hasAlpha:NO];
    SeafAnimatedImageMetadata *meta = [[SeafAnimatedImageMetadata alloc] init];
    meta.frameCount = 3;
    meta.loopCount = 0;
    meta.pixelSize = CGSizeMake(24, 24);

    SeafPhotoContentViewController *vc = [[SeafPhotoContentViewController alloc] init];
    [vc loadViewIfNeeded];
    [vc configureAnimatedPlayerWithFileURL:nil data:gifData metadata:meta coverDisplaySize:CGSizeMake(24, 24)];
    XCTAssertNotNil(vc.animatedImagePlayer);
    XCTAssertFalse(vc.animatedImagePlayer.isPlaying);

    [vc didBecomeCurrentVisiblePage];
    XCTAssertTrue(vc.animatedImagePlayer.isPlaying);

    [vc handleAppDidEnterBackground:[NSNotification notificationWithName:UIApplicationDidEnterBackgroundNotification object:nil]];
    XCTAssertFalse(vc.animatedImagePlayer.isPlaying);

    [vc handleAppWillEnterForeground:[NSNotification notificationWithName:UIApplicationWillEnterForegroundNotification object:nil]];
    XCTAssertTrue(vc.animatedImagePlayer.isPlaying);

    [vc didResignCurrentVisiblePage];
    XCTAssertFalse(vc.animatedImagePlayer.isPlaying);

    [vc prepareForReuse];
    XCTAssertNil(vc.animatedImagePlayer);
}

- (void)testPrepareForReuseWithSameFileReprobesAndResumesPlayback {
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(32, 32) frameDelay:0.04 hasAlpha:NO];
    NSString *ooid = [NSString stringWithFormat:@"test-reuse-%@", NSUUID.UUID.UUIDString];
    id fakeFile = [self createFakeSeafFileWithName:@"reuse.gif"
                                              ooid:ooid
                                              data:gifData
                                     mockCoverSize:CGSizeMake(32, 32)
                                     deferCallback:NO
                                pendingCompletions:nil];

    SeafPhotoContentViewController *vc = [[SeafPhotoContentViewController alloc] init];
    [vc loadViewIfNeeded];
    vc.seafFile = fakeFile;
    [vc didBecomeCurrentVisiblePage];

    [self waitForCondition:^BOOL{
        return vc.animatedImagePlayer != nil && vc.animatedImagePlayer.isPlaying;
    } timeout:3.0 description:@"initial gif playback starts"];

    // Simulate gallery caching & reusing the VC for the exact same file object
    [vc didResignCurrentVisiblePage];
    [vc prepareForReuse];
    XCTAssertNil(vc.animatedImagePlayer);
    XCTAssertNotNil(vc.imageView.image);

    vc.seafFile = fakeFile;
    [vc viewWillAppear:NO];
    [vc didBecomeCurrentVisiblePage];

    [self waitForCondition:^BOOL{
        return vc.animatedImagePlayer != nil && vc.animatedImagePlayer.isPlaying;
    } timeout:3.0 description:@"reused gif page reprobes and resumes"];

    [vc prepareForReuse];
}

- (void)testThumbnailScrubBackToOriginalIndexRestartsRecycledPage {
    NSData *gif = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(32, 32) frameDelay:0.04 hasAlpha:NO];
    NSMutableArray *files = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        [files addObject:[self createFakeSeafFileWithName:[NSString stringWithFormat:@"scrub-%d.gif", i]
                                                     ooid:NSUUID.UUID.UUIDString
                                                     data:gif
                                            mockCoverSize:CGSizeMake(32, 32)
                                            deferCallback:NO
                                       pendingCompletions:nil]];
    }
    SeafPhotoGalleryViewController *gallery = [[SeafPhotoGalleryViewController alloc] initWithPhotos:files
                                                                                       currentItem:files.firstObject
                                                                                            master:nil];
    UIWindowScene *windowScene = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)scene).keyWindow) {
            windowScene = (UIWindowScene *)scene;
            break;
        }
    }
    XCTAssertNotNil(windowScene);
    if (!windowScene) return;
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:windowScene];
    window.rootViewController = gallery;
    window.hidden = NO;
    [window layoutIfNeeded];
    [self waitForCondition:^BOOL{
        return gallery.currentContentVC.animatedImagePlayer.isPlaying;
    } timeout:3.0 description:@"initial page plays"];

    SeafPhotoContentViewController *original = gallery.currentContentVC;
    [gallery scrollViewWillBeginDragging:gallery.thumbnailCollection];
    [gallery centerThumbnailForIndex:3 animated:NO]; // Outside the current ± 1 window.
    XCTAssertNil(original.view.window);
    [gallery centerThumbnailForIndex:0 animated:NO];
    [gallery scrollViewDidEndDragging:gallery.thumbnailCollection willDecelerate:NO];

    XCTAssertEqual(gallery.currentContentVC, original);
    XCTAssertEqual(original.view.window, window);
    [self waitForCondition:^BOOL{
        return original.animatedImagePlayer.isPlaying;
    } timeout:3.0 description:@"recycled page resumes after scrubbing back"];
    window.hidden = YES;
    window.rootViewController = nil;
}

- (void)testHiddenPageStaysPausedThroughLateLoadAndForegroundUntilReappearing {
    NSData *gif = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(32, 32) frameDelay:0.04 hasAlpha:NO];
    NSMutableArray *pending = nil;
    id file = [self createFakeSeafFileWithName:@"hidden.gif"
                                          ooid:NSUUID.UUID.UUIDString
                                          data:gif
                                 mockCoverSize:CGSizeMake(32, 32)
                                 deferCallback:YES
                            pendingCompletions:&pending];
    SeafPhotoContentViewController *vc = [SeafPhotoContentViewController new];
    [vc beginAppearanceTransition:YES animated:NO];
    [vc endAppearanceTransition];
    [vc didBecomeCurrentVisiblePage];
    vc.seafFile = file;
    [vc beginAppearanceTransition:NO animated:NO];
    [vc endAppearanceTransition];

    XCTAssertEqual(pending.count, 1u);
    void (^complete)(UIImage *) = pending.firstObject;
    if (!complete) return;
    [pending removeAllObjects];
    complete(objc_getAssociatedObject(file, kMockImageKey));
    [self waitForCondition:^BOOL{
        return vc.animatedImagePlayer != nil;
    } timeout:3.0 description:@"probe completes while covered"];
    XCTAssertFalse(vc.animatedImagePlayer.isPlaying);

    [vc handleAppDidEnterBackground:[NSNotification notificationWithName:UIApplicationDidEnterBackgroundNotification object:nil]];
    [vc handleAppWillEnterForeground:[NSNotification notificationWithName:UIApplicationWillEnterForegroundNotification object:nil]];
    XCTAssertFalse(vc.animatedImagePlayer.isPlaying);
    NSNotification *settingChanged = [NSNotification notificationWithName:@"autoplay" object:nil];
    [SeafAnimatedImagePlayer setAutoPlayEnabledOverride:@NO];
    [vc handleAnimatedImagesSettingChanged:settingChanged];
    [SeafAnimatedImagePlayer setAutoPlayEnabledOverride:@YES];
    [vc handleAnimatedImagesSettingChanged:settingChanged];
    XCTAssertFalse(vc.animatedImagePlayer.isPlaying);

    [vc beginAppearanceTransition:YES animated:NO];
    [vc endAppearanceTransition];
    XCTAssertTrue(vc.animatedImagePlayer.isPlaying);
    [vc prepareForReuse];
}

- (void)testStaleFailedLoadImageDoesNotOverwriteNewerSuccessfulLoad {
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(28, 28) frameDelay:0.04 hasAlpha:NO];
    NSString *ooid = [NSString stringWithFormat:@"test-stale-fail-%@", NSUUID.UUID.UUIDString];
    NSMutableArray *pending = nil;
    id fakeFile = [self createFakeSeafFileWithName:@"stale.gif"
                                              ooid:ooid
                                              data:gifData
                                     mockCoverSize:CGSizeMake(28, 28)
                                     deferCallback:YES
                                pendingCompletions:&pending];

    SeafPhotoContentViewController *vc = [[SeafPhotoContentViewController alloc] init];
    [vc loadViewIfNeeded];
    vc.seafFile = fakeFile; // triggers loadImage #1
    [vc loadImage];         // triggers loadImage #2
    [vc didBecomeCurrentVisiblePage];

    XCTAssertEqual(pending.count, (NSUInteger)2);
    void (^firstCompletion)(UIImage * _Nullable) = pending[0];
    void (^secondCompletion)(UIImage * _Nullable) = pending[1];
    UIImage *cover = objc_getAssociatedObject(fakeFile, kMockImageKey);

    // Older request fails first, newer request succeeds afterwards.
    firstCompletion(nil);
    secondCompletion(cover);

    [self waitForCondition:^BOOL{
        return vc.animatedImagePlayer != nil && vc.animatedImagePlayer.isPlaying;
    } timeout:3.0 description:@"newer loadImage succeeds and plays gif"];

    XCTAssertNotNil(vc.imageView.image);
    XCTAssertFalse(vc.isDisplayingPlaceholderOrErrorImage);
    [vc prepareForReuse];
}

- (void)testLateLoadCallbackAfterReleaseImageMemoryIsDropped {
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(28, 28) frameDelay:0.04 hasAlpha:NO];
    NSString *ooid = [NSString stringWithFormat:@"test-release-%@", NSUUID.UUID.UUIDString];
    NSMutableArray *pending = nil;
    id fakeFile = [self createFakeSeafFileWithName:@"release.gif"
                                              ooid:ooid
                                              data:gifData
                                     mockCoverSize:CGSizeMake(28, 28)
                                     deferCallback:YES
                                pendingCompletions:&pending];

    SeafPhotoContentViewController *vc = [[SeafPhotoContentViewController alloc] init];
    [vc loadViewIfNeeded];
    vc.seafFile = fakeFile;
    XCTAssertEqual(pending.count, (NSUInteger)1);

    [vc releaseImageMemory];
    XCTAssertNil(vc.imageView.image);

    void (^lateCompletion)(UIImage * _Nullable) = pending[0];
    UIImage *cover = objc_getAssociatedObject(fakeFile, kMockImageKey);
    lateCompletion(cover);

    XCTestExpectation *drainExp = [self expectationWithDescription:@"drain main queue"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [drainExp fulfill];
    });
    [self waitForExpectations:@[drainExp] timeout:1.0];

    XCTAssertNil(vc.imageView.image);
    XCTAssertNil(vc.animatedImagePlayer);
}

- (void)testAlphaCoverImageIsDownsampledAndReleasedAfterConfigure {
    NSData *alphaGIF = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(400, 400) frameDelay:0.05 hasAlpha:YES];
    XCTestExpectation *exp = [self expectationWithDescription:@"probe alpha gif"];
    __block SeafAnimatedImageMetadata *probedMeta = nil;
    [SeafAnimatedImagePlayer probeAnimatableWithData:alphaGIF
                                            fileName:@"alpha.gif"
                                    coverDisplaySize:CGSizeMake(120, 120)
                                          completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        probedMeta = metadata;
        [exp fulfill];
    }];
    [self waitForExpectations:@[exp] timeout:5.0];

    XCTAssertNotNil(probedMeta);
    XCTAssertNotNil(probedMeta.alphaCoverImage);
    XCTAssertLessThanOrEqual(CGImageGetWidth(probedMeta.alphaCoverImage.CGImage), (size_t)120);
    XCTAssertLessThanOrEqual(CGImageGetHeight(probedMeta.alphaCoverImage.CGImage), (size_t)120);
    XCTAssertEqualWithAccuracy(probedMeta.alphaCoverImage.size.width, 120.0, 0.5);
    XCTAssertEqualWithAccuracy(probedMeta.alphaCoverImage.size.height, 120.0, 0.5);

    SeafPhotoContentViewController *vc = [[SeafPhotoContentViewController alloc] init];
    [vc loadViewIfNeeded];
    [vc configureAnimatedPlayerWithFileURL:nil data:alphaGIF metadata:probedMeta coverDisplaySize:CGSizeMake(120, 120)];
    XCTAssertNotNil(vc.imageView.image);
    XCTAssertNil(probedMeta.alphaCoverImage);
    [vc prepareForReuse];
}

- (void)testViewWillDisappearPausesAndViewWillAppearResumesPlayer {
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(24, 24) frameDelay:0.03 hasAlpha:NO];
    SeafAnimatedImageMetadata *meta = [[SeafAnimatedImageMetadata alloc] init];
    meta.frameCount = 3;
    meta.loopCount = 0;
    meta.pixelSize = CGSizeMake(24, 24);

    SeafPhotoContentViewController *vc = [[SeafPhotoContentViewController alloc] init];
    [vc loadViewIfNeeded];
    vc.imageView.image = [UIImage imageWithCGImage:[self createSolidCGImageWithSize:CGSizeMake(24, 24) color:UIColor.redColor hasAlpha:NO]];
    [vc configureAnimatedPlayerWithFileURL:nil data:gifData metadata:meta coverDisplaySize:CGSizeMake(24, 24)];
    [vc didBecomeCurrentVisiblePage];
    XCTAssertTrue(vc.animatedImagePlayer.isPlaying);

    [vc viewWillDisappear:NO];
    XCTAssertFalse(vc.animatedImagePlayer.isPlaying);

    [vc viewWillAppear:NO];
    XCTAssertTrue(vc.animatedImagePlayer.isPlaying);
    [vc prepareForReuse];
}

- (void)testStaleMpathFallsBackToOoidDocumentPath {
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(24, 24) frameDelay:0.04 hasAlpha:NO];
    NSString *ooid = [NSString stringWithFormat:@"test-mpath-%@", NSUUID.UUID.UUIDString];
    id fakeFile = [self createFakeSeafFileWithName:@"fallback.gif"
                                              ooid:ooid
                                              data:gifData
                                     mockCoverSize:CGSizeMake(24, 24)
                                     deferCallback:NO
                                pendingCompletions:nil];
    [fakeFile setMpath:[self.tempDir stringByAppendingPathComponent:@"missing_file.gif"]];

    SeafPhotoContentViewController *vc = [[SeafPhotoContentViewController alloc] init];
    [vc loadViewIfNeeded];
    NSString *expectedDocPath = [[NSClassFromString(@"SeafStorage") sharedObject] documentPath:ooid];
    XCTAssertEqualObjects([vc resolvedAnimatedImagePathForSeafFile:fakeFile], expectedDocPath);

    vc.seafFile = fakeFile;
    [vc didBecomeCurrentVisiblePage];
    [self waitForCondition:^BOOL{
        return vc.animatedImagePlayer != nil && vc.animatedImagePlayer.isPlaying;
    } timeout:3.0 description:@"falls back to ooid path and plays gif"];
    [vc prepareForReuse];
}

- (void)testProbeAPNGExtension_AndUtilsSupport {
    NSData *apngData = [self createAPNGDataWithFrameCount:3 size:CGSizeMake(32, 32) loopCount:0];
    XCTestExpectation *dataExp = [self expectationWithDescription:@"probe .apng data"];
    [SeafAnimatedImagePlayer probeAnimatableWithData:apngData
                                            fileName:@"anim.apng"
                                    coverDisplaySize:CGSizeMake(32, 32)
                                          completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        XCTAssertNotNil(metadata);
        XCTAssertEqual(metadata.frameCount, (size_t)3);
        XCTAssertEqual(metadata.loopCount, (NSUInteger)0);
        [dataExp fulfill];
    }];

    NSString *apngPath = [self.tempDir stringByAppendingPathComponent:@"anim.apng"];
    XCTAssertTrue([apngData writeToFile:apngPath atomically:YES]);
    XCTestExpectation *urlExp = [self expectationWithDescription:@"probe .apng url"];
    [SeafAnimatedImagePlayer probeAnimatableAtURL:[NSURL fileURLWithPath:apngPath]
                                         fileName:@"anim.apng"
                                 coverDisplaySize:CGSizeMake(32, 32)
                                       completion:^(SeafAnimatedImageMetadata * _Nullable metadata) {
        XCTAssertNotNil(metadata);
        XCTAssertEqual(metadata.frameCount, (size_t)3);
        XCTAssertEqual(metadata.loopCount, (NSUInteger)0);
        [urlExp fulfill];
    }];

    [self waitForExpectations:@[dataExp, urlExp] timeout:5.0];

    Class utilsClass = NSClassFromString(@"Utils");
    Class mimeClass = NSClassFromString(@"FileMimeType");
    XCTAssertNotNil(utilsClass);
    XCTAssertNotNil(mimeClass);
    XCTAssertTrue([utilsClass isImageFile:@"anim.apng"]);
    XCTAssertTrue([utilsClass isImageFile:@"ANIM.APNG"]);
    XCTAssertFalse([utilsClass isServerThumbImageFile:@"anim.apng"]);
    XCTAssertFalse([utilsClass isServerThumbImageFile:@"ANIM.APNG"]);
    XCTAssertTrue([utilsClass isServerThumbImageFile:@"anim.png"]);
    XCTAssertTrue([utilsClass isServerThumbImageFile:@"anim.gif"]);
    XCTAssertEqualObjects([mimeClass mimeType:@"anim.apng"], @"image/apng");
}

- (void)testAPNGThumbnailBackfillsCachedOriginalAndUsesFirstFrame {
    NSString *oid = NSUUID.UUID.UUIDString;
    NSData *data = [self createAPNGDataWithFrameCount:3 size:CGSizeMake(512, 256) loopCount:0];
    SeafFile *file = [self createFakeSeafFileWithName:@"cached.APNG" ooid:oid data:data
                                       mockCoverSize:CGSizeMake(32, 16) deferCallback:NO pendingCompletions:nil];
    NSString *path = [file thumbPath:oid];
    [self.cleanupPaths addObject:path];
    XCTestExpectation *ready = [self expectationWithDescription:@"generated thumbnail"];
    [file setThumbCompleteBlock:^(BOOL success) {
        XCTAssertTrue(success);
        [ready fulfill];
    }];
    // Repeated list/grid configuration must share one pending generation.
    [file icon];
    [file icon];
    [self waitForExpectations:@[ready] timeout:3];

    UIImage *thumb = file.thumb;
    XCTAssertNotNil(thumb);
    XCTAssertEqualObjects(file.icon, thumb);
    XCTAssertEqual(thumb.size.width, 256);
    XCTAssertEqual(thumb.size.height, 128);
    UIImage *disk = [UIImage imageWithContentsOfFile:path];
    XCTAssertNotNil(disk);
    XCTAssertTrue(CGSizeEqualToSize(disk.size, thumb.size));
    if (!disk.CGImage) return;
    // The fixture's first frame is cyan with a transparent border.
    uint8_t pixel[4] = {};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo info = (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big;
    CGContextRef ctx = CGBitmapContextCreate(pixel, 1, 1, 8, 4, space, info);
    CGColorSpaceRelease(space);
    XCTAssertNotEqual(ctx, NULL);
    if (!ctx) return;
    CGContextDrawImage(ctx, CGRectMake(-128, -64, 256, 128), disk.CGImage);
    XCTAssertLessThan(pixel[0], 50);
    XCTAssertGreaterThan(pixel[1], 200);
    XCTAssertGreaterThan(pixel[2], 200);
    CGContextClearRect(ctx, CGRectMake(0, 0, 1, 1));
    CGContextDrawImage(ctx, CGRectMake(0, 0, 256, 128), disk.CGImage);
    XCTAssertLessThan(pixel[3], 80);
    CGContextRelease(ctx);
}

- (void)testAPNGStripWaitsForOriginalAndRefreshesAfterDownload {
    NSString *oid = NSUUID.UUID.UUIDString;
    NSData *data = [self createAPNGDataWithFrameCount:3 size:CGSizeMake(40, 20) loopCount:0];
    SeafFile *file = [[NSClassFromString(@"SeafFile") alloc] initWithConnection:self.testConnection
                                                                         oid:oid repoId:@"00000000-0000-4000-8000-000000000001"
                                                                        name:@"remote.apng" path:@"/remote.apng"
                                                                       mtime:1700000000 size:data.length];
    NSString *original = [[NSClassFromString(@"SeafStorage") sharedObject] documentPath:oid];
    NSString *path = [file thumbPath:oid];
    [self.cleanupPaths addObjectsFromArray:@[original, path]];
    SeafPGThumbnailCellViewModel *vm = [[SeafPGThumbnailCellViewModel alloc] initWithPreviewItem:file];
    [vm loadThumbnailIfNeeded];
    XCTAssertFalse(vm.isLoading);
    XCTAssertEqualObjects(vm.thumbnailImage, [UIImage imageNamed:@"gallery_placeholder.png"]);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:path]);

    XCTAssertTrue([data writeToFile:original atomically:YES]);
    [file finishDownload:oid];
    [self waitForCondition:^BOOL{
        return [[NSFileManager defaultManager] fileExistsAtPath:path] && vm.thumbnailImage == file.thumb;
    } timeout:3 description:@"strip receives local APNG after download"];
    XCTAssertFalse(vm.isLoading);
    XCTAssertEqualObjects(file.icon, vm.thumbnailImage);
    [vm cancelThumbnailLoad];
}

- (void)testAPNGGalleryPlaysWhileStripShowsCachedFirstFrame {
    NSString *oid = NSUUID.UUID.UUIDString;
    NSData *data = [self createAPNGDataWithFrameCount:3 size:CGSizeMake(32, 32) loopCount:0];
    SeafFile *file = [self createFakeSeafFileWithName:@"review.APNG" ooid:oid data:data
                                       mockCoverSize:CGSizeMake(32, 32) deferCallback:NO pendingCompletions:nil];
    [self.cleanupPaths addObject:[file thumbPath:oid]];
    SeafPhotoGalleryViewController *gallery = [[SeafPhotoGalleryViewController alloc] initWithPhotos:@[file]
                                                                                       currentItem:file master:nil];
    UIWindow *window = [self showGalleryInTestWindow:gallery];
    if (!window) return;
    [self waitForCondition:^BOOL{
        SeafPGThumbnailCell *cell = (SeafPGThumbnailCell *)gallery.thumbnailCollection.visibleCells.firstObject;
        UIImageView *imageView = cell.thumbnailImageView;
        return gallery.currentContentVC.animatedImagePlayer.currentFrameIndex > 0 &&
               imageView.image != nil && imageView.image == file.thumb;
    } timeout:3 description:@"APNG plays beyond frame zero with the local thumbnail visible"];
    XCTAssertFalse(gallery.currentContentVC.isDisplayingPlaceholderOrErrorImage);
    XCTAssertEqualObjects(file.icon, file.thumb);
    [gallery.currentContentVC prepareForReuse];
    window.hidden = YES;
    window.rootViewController = nil;
}

- (UIWindow *)showGalleryInTestWindow:(SeafPhotoGalleryViewController *)gallery {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)scene).keyWindow) {
            UIWindow *window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
            window.rootViewController = gallery;
            window.hidden = NO;
            [window layoutIfNeeded];
            return window;
        }
    }
    XCTFail(@"Expected a window scene for the gallery");
    return nil;
}

- (void)testThumbnailDownloadCompletionDoesNotAbortInFlightFullImageLoad {
    NSData *gifData = [self createGIFDataWithFrameCount:3 loopCount:0 size:CGSizeMake(28, 28) frameDelay:0.04 hasAlpha:NO];
    NSString *ooid = [NSString stringWithFormat:@"test-thumb-race-%@", NSUUID.UUID.UUIDString];
    NSMutableArray *pending = nil;
    id fakeFile = [self createFakeSeafFileWithName:@"race.gif"
                                              ooid:ooid
                                              data:gifData
                                     mockCoverSize:CGSizeMake(28, 28)
                                     deferCallback:YES
                                pendingCompletions:&pending];

    SeafPhotoGalleryViewController *gallery = [[SeafPhotoGalleryViewController alloc] initWithPhotos:@[fakeFile]
                                                                                       currentItem:fakeFile
                                                                                            master:nil];
    XCTAssertTrue([gallery respondsToSelector:NSSelectorFromString(@"thumbnailDownload:complete:")]);

    UIWindow *window = [self showGalleryInTestWindow:gallery];
    if (!window) return;

    [self waitForCondition:^BOOL{
        return gallery.currentContentVC != nil && pending.count > 0;
    } timeout:3.0 description:@"gallery starts in-flight image load"];

    SeafPhotoContentViewController *contentVC = gallery.currentContentVC;
    [fakeFile setDelegate:gallery];
    [fakeFile finishDownloadThumb:YES];

    XCTestExpectation *drainExp = [self expectationWithDescription:@"drain main queue after thumb complete"];
    dispatch_async(dispatch_get_main_queue(), ^{
        [drainExp fulfill];
    });
    [self waitForExpectations:@[drainExp] timeout:2.0];

    XCTAssertFalse(contentVC.isDisplayingPlaceholderOrErrorImage);

    void (^completion)(UIImage * _Nullable) = pending.lastObject;
    UIImage *cover = objc_getAssociatedObject(fakeFile, kMockImageKey);
    completion(cover);

    [self waitForCondition:^BOOL{
        return contentVC.imageView.image != nil && contentVC.animatedImagePlayer != nil && contentVC.animatedImagePlayer.isPlaying;
    } timeout:3.0 description:@"in-flight full image load completes and plays gif"];

    XCTAssertFalse(contentVC.isDisplayingPlaceholderOrErrorImage);
    [contentVC prepareForReuse];
    [fakeFile setDelegate:nil];
    window.hidden = YES;
    window.rootViewController = nil;
}

@end
