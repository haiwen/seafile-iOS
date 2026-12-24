#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#import "../seafile/SeafTheme.h"

// App-hosted, offline tests for wiki publish model helpers, sheet UI states,
// request encoding, error extraction, cancellation, unpublishing, and card badge taps.

typedef void (^WikiPublishRequestSuccess)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON);
typedef void (^WikiPublishRequestFailure)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error);

@interface NSObject (WikiPublishTestAPI)
// SeafWikiInfo
- (instancetype)initWithWiki2JSON:(NSDictionary *)json;
- (instancetype)initWithWiki1JSON:(NSDictionary *)json;
- (NSString *)wikiId;
- (BOOL)isPublished;
- (NSString *)publicUrl;
- (NSString *)publicUrlPrefix;
- (NSString *)publicUrlSuffix;
- (BOOL)enableServerRender;
- (BOOL)supportsServerRender;
+ (nullable NSString *)extractPublicUrlPrefixFromURL:(nullable NSString *)url;
+ (nullable NSString *)normalizedPublicUrlPrefix:(nullable NSString *)prefixOrBaseURL;
- (NSString *)publicUrlPrefixWithServerAddress:(NSString *)address;
- (NSString *)effectivePublicUrlSuffixWithServerAddress:(NSString *)address;
- (NSString *)resolvedPublicUrlWithServerAddress:(NSString *)address;
- (void)updatePublishStateWithSuffix:(NSString *)suffix enableServerRender:(BOOL)enableServerRender serverAddress:(NSString *)address;

// SeafWikiPublishViewController
- (instancetype)initWithWiki:(id)wiki connection:(id)connection;
- (void)setOnPublishInfoLoaded:(void (^)(id wiki, CFTimeInterval startedAt))handler;
- (void)setOnPublishStateChanged:(void (^)(id wiki))handler;
- (void)setOnPublishRefreshNeeded:(void (^)(void))handler;
- (void)setOnViewPublishedWiki:(void (^)(id wiki, NSString *publicUrl))handler;
+ (NSString *)errorMessageFromJSON:(id)JSON error:(NSError *)error fallback:(NSString *)fallback;
+ (NSString *)publishFormBodyWithSuffix:(NSString *)suffix supportsServerRender:(BOOL)supportsServerRender enableServerRender:(BOOL)enableServerRender;

// SeafWikiViewController
- (void)loadData;
- (void)processWiki1:(NSDictionary *)wiki1JSON wiki2:(NSDictionary *)wiki2JSON;
- (void)presentPublishSheetForWiki:(id)wiki;

// SeafWikiCell
- (void)configureWithWiki:(id)wiki;
- (UIControl *)publishBadge;
- (void)setOnPublishedBadgeTapped:(void (^)(void))handler;
@end

@interface WikiPublishRecordedRequest : NSObject
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *form;
@property (nonatomic, copy) WikiPublishRequestSuccess success;
@property (nonatomic, copy) WikiPublishRequestFailure failure;
@property (nonatomic, assign) BOOL cancelled;
- (void)failWithStatus:(NSInteger)status headers:(NSDictionary *)headers;
@end

@implementation WikiPublishRecordedRequest

- (void)cancel
{
    self.cancelled = YES;
}

- (void)failWithStatus:(NSInteger)status headers:(NSDictionary *)headers
{
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:@"https://example.com"]
                                                             statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:headers];
    self.failure(nil, response, nil, nil);
}

@end

@interface WikiPublishTestConnection : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *accountIdentifier;
@property (nonatomic, strong) NSMutableArray<WikiPublishRecordedRequest *> *requests;
@end

@implementation WikiPublishTestConnection

- (instancetype)initWithAddress:(NSString *)address
{
    if (self = [super init]) {
        _address = [address copy];
        _accountIdentifier = [address stringByAppendingString:@"/test"];
        _requests = [NSMutableArray array];
    }
    return self;
}

- (id)sendRequest:(NSString *)url
          success:(WikiPublishRequestSuccess)success
          failure:(WikiPublishRequestFailure)failure
{
    WikiPublishRecordedRequest *req = [WikiPublishRecordedRequest new];
    req.method = @"GET";
    req.url = url;
    req.success = success;
    req.failure = failure;
    [self.requests addObject:req];
    return req;
}

- (id)sendPost:(NSString *)url
          form:(NSString *)form
       success:(WikiPublishRequestSuccess)success
       failure:(WikiPublishRequestFailure)failure
{
    WikiPublishRecordedRequest *req = [WikiPublishRecordedRequest new];
    req.method = @"POST";
    req.url = url;
    req.form = form;
    req.success = success;
    req.failure = failure;
    [self.requests addObject:req];
    return nil;
}

- (void)sendDelete:(NSString *)url
           success:(WikiPublishRequestSuccess)success
           failure:(WikiPublishRequestFailure)failure
{
    WikiPublishRecordedRequest *req = [WikiPublishRecordedRequest new];
    req.method = @"DELETE";
    req.url = url;
    req.success = success;
    req.failure = failure;
    [self.requests addObject:req];
}

- (NSArray<WikiPublishRecordedRequest *> *)requestsWithMethod:(NSString *)method
{
    NSMutableArray *result = [NSMutableArray array];
    for (WikiPublishRecordedRequest *req in self.requests) {
        if ([req.method isEqualToString:method]) {
            [result addObject:req];
        }
    }
    return result;
}

@end

@interface WikiPublishTests : XCTestCase
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIWindow *originalKeyWindow;
@property (nonatomic, strong) UIViewController *hostVC;
@end

@implementation WikiPublishTests

- (void)setUp
{
    [super setUp];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) self.originalKeyWindow = window;
        }
    }
    // Restoring the default account can replace the app's root during a test.
    // Keep the test sheet on its own window in the same scene.
    UIWindowScene *scene = self.originalKeyWindow.windowScene;
    XCTAssertNotNil(scene);
    self.window = [[UIWindow alloc] initWithWindowScene:scene];
    self.window.frame = scene.coordinateSpace.bounds;
    self.hostVC = [UIViewController new];
    self.hostVC.view.backgroundColor = UIColor.systemBackgroundColor;
    self.window.rootViewController = self.hostVC;
    [self.window makeKeyAndVisible];
    [self.window layoutIfNeeded];
    [self spin:0.05];
}

- (void)tearDown
{
    if (self.hostVC.presentedViewController) {
        [self.hostVC dismissViewControllerAnimated:NO completion:nil];
        [self spin:0.05];
    }
    self.window.hidden = YES;
    [self spin:0.05];
    self.window.rootViewController = nil;
    [self.originalKeyWindow makeKeyWindow];
    self.window = nil;
    self.originalKeyWindow = nil;
    self.hostVC = nil;
    [super tearDown];
}

- (void)spin:(NSTimeInterval)seconds
{
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

- (BOOL)waitFor:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout
{
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!condition()) {
        if ([deadline timeIntervalSinceNow] <= 0) return NO;
        [self spin:0.02];
    }
    return YES;
}

- (id)makeWikiWithJSON:(NSDictionary *)json
{
    Class wikiCls = NSClassFromString(@"SeafWikiInfo");
    XCTAssertNotNil(wikiCls);
    return [[wikiCls alloc] initWithWiki2JSON:json];
}

- (UIViewController *)makePublishVCWithWiki:(id)wiki connection:(WikiPublishTestConnection *)conn
{
    Class vcCls = NSClassFromString(@"SeafWikiPublishViewController");
    XCTAssertNotNil(vcCls);
    return [[vcCls alloc] initWithWiki:wiki connection:conn];
}

- (void)completeLoadFor:(UIViewController *)vc connection:(WikiPublishTestConnection *)conn info:(NSDictionary *)info
{
    WikiPublishRecordedRequest *request = [conn requestsWithMethod:@"GET"].lastObject;
    XCTAssertNotNil(request);
    if (request.success) request.success(nil, nil, info);
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    XCTAssertTrue([self waitFor:^BOOL{ return field.enabled; } timeout:1]);
}

#pragma mark - Model Tests

- (void)testWikiInfoParsesSuffixAndServerRenderFlags
{
    id wiki = [self makeWikiWithJSON:@{
        @"id": @"w-1",
        @"name": @"Docs",
        @"type": @"mine",
        @"is_published": @YES,
        @"public_url_suffix": @"my-docs",
        @"public_url": @"https://dev.seafile.com/seahub/wiki/publish/my-docs",
        @"enable_server_render": @YES
    }];

    XCTAssertTrue([wiki isPublished]);
    XCTAssertEqualObjects([wiki publicUrlSuffix], @"my-docs");
    XCTAssertTrue([wiki supportsServerRender]);
    XCTAssertTrue([wiki enableServerRender]);
    XCTAssertEqualObjects([wiki effectivePublicUrlSuffixWithServerAddress:@"https://dev.seafile.com/seahub/"], @"my-docs");
    XCTAssertEqualObjects([wiki resolvedPublicUrlWithServerAddress:@"https://dev.seafile.com/seahub/"],
                          @"https://dev.seafile.com/seahub/wiki/publish/my-docs");
}

- (void)testPublishActionsFollowSavedSuffixWhenPublishFlagIsMissingOrStale
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id published = [self makeWikiWithJSON:@{@"id": @"live", @"public_url_suffix": @"team-wiki"}];
    XCTAssertTrue([published isPublished]);
    UIViewController *liveSheet = [self makePublishVCWithWiki:published connection:conn];
    [liveSheet loadViewIfNeeded];
    [self completeLoadFor:liveSheet connection:conn info:@{@"publish_url": @"team-wiki"}];
    XCTAssertEqualObjects(((UIButton *)[liveSheet valueForKey:@"primaryButton"]).currentTitle,
                          NSLocalizedString(@"Republish", @"Seafile"));

    id unpublished = [self makeWikiWithJSON:@{
        @"id": @"draft", @"is_published": @YES, @"public_url_suffix": @"",
        @"public_url": @"https://example.com/wiki/publish/old-slug"
    }];
    XCTAssertFalse([unpublished isPublished]);
    XCTAssertNil([unpublished resolvedPublicUrlWithServerAddress:conn.address]);
    UIViewController *draftSheet = [self makePublishVCWithWiki:unpublished connection:conn];
    [draftSheet loadViewIfNeeded];
    [self completeLoadFor:draftSheet connection:conn info:@{@"publish_url": @""}];
    XCTAssertEqualObjects(((UITextField *)[draftSheet valueForKey:@"suffixTextField"]).text, @"");
    XCTAssertTrue(((UIButton *)[draftSheet valueForKey:@"secondaryButton"]).hidden);
    XCTAssertEqualObjects(((UIButton *)[draftSheet valueForKey:@"primaryButton"]).currentTitle,
                          NSLocalizedString(@"Publish", @"Seafile"));
}

- (void)testWikiInfoOlderServerFallbackAndCustomPublicDomainPreservation
{
    // Missing enable_server_render and public_url_suffix; custom public domain differs from login address.
    id wiki = [self makeWikiWithJSON:@{
        @"id": @"w-2",
        @"name": @"Legacy",
        @"type": @"mine",
        @"is_published": @YES,
        @"public_url": @"https://wiki.public.example/wiki/publish/old-slug"
    }];

    XCTAssertFalse([wiki supportsServerRender]);
    XCTAssertFalse([wiki enableServerRender]);
    XCTAssertEqualObjects([wiki effectivePublicUrlSuffixWithServerAddress:@"https://internal.example/seahub/"], @"old-slug");
    XCTAssertEqualObjects([wiki publicUrlPrefixWithServerAddress:@"https://internal.example/seahub/"],
                          @"https://wiki.public.example/wiki/publish/");

    // Republish with a new suffix must update publicUrl while preserving the custom public prefix.
    [wiki updatePublishStateWithSuffix:@"new-slug"
                    enableServerRender:NO
                         serverAddress:@"https://internal.example/seahub/"];
    XCTAssertTrue([wiki isPublished]);
    XCTAssertEqualObjects([wiki publicUrlSuffix], @"new-slug");
    XCTAssertEqualObjects([wiki resolvedPublicUrlWithServerAddress:@"https://internal.example/seahub/"],
                          @"https://wiki.public.example/wiki/publish/new-slug");

    // Unpublish clears published state while preserving the known custom public domain prefix.
    [wiki updatePublishStateWithSuffix:nil
                    enableServerRender:NO
                         serverAddress:@"https://internal.example/seahub/"];
    XCTAssertFalse([wiki isPublished]);
    XCTAssertNil([wiki publicUrl]);
    XCTAssertNil([wiki publicUrlSuffix]);
    XCTAssertEqualObjects([wiki publicUrlPrefix], @"https://wiki.public.example/wiki/publish/");
    XCTAssertEqualObjects([wiki publicUrlPrefixWithServerAddress:@"https://internal.example/seahub/"],
                          @"https://wiki.public.example/wiki/publish/");
}

#pragma mark - Helper Tests

- (void)testErrorMessageExtractionFromJSONAndAFNetworkingData
{
    Class vcCls = NSClassFromString(@"SeafWikiPublishViewController");
    XCTAssertNotNil(vcCls);

    NSString *direct = [vcCls errorMessageFromJSON:@{@"error_msg": @"URL无效"} error:nil fallback:@"Fallback"];
    XCTAssertEqualObjects(direct, @"URL无效");

    NSData *errData = [NSJSONSerialization dataWithJSONObject:@{@"error_msg": @"URL 的自定义部分应包含 5-30 个字符。"}
                                                      options:0
                                                        error:nil];
    NSError *afErr = [NSError errorWithDomain:@"AFNetworking"
                                         code:-1011
                                     userInfo:@{@"com.alamofire.serialization.response.error.data": errData}];
    NSString *fromAF = [vcCls errorMessageFromJSON:nil error:afErr fallback:@"Fallback"];
    XCTAssertEqualObjects(fromAF, @"URL 的自定义部分应包含 5-30 个字符。");

    NSError *emptyErr = [NSError errorWithDomain:@"NSURLErrorDomain" code:-1001 userInfo:nil];
    XCTAssertEqualObjects([vcCls errorMessageFromJSON:nil error:emptyErr fallback:@"Fallback"], @"Fallback");
}

- (void)testPublishFormBodyEncodingRespectsServerRenderSupport
{
    Class vcCls = NSClassFromString(@"SeafWikiPublishViewController");
    NSString *withSR = [vcCls publishFormBodyWithSuffix:@"my-wiki-01"
                                   supportsServerRender:YES
                                     enableServerRender:YES];
    XCTAssertEqualObjects(withSR, @"publish_url=my-wiki-01&enable_server_render=true");

    NSString *withSRFalse = [vcCls publishFormBodyWithSuffix:@"my-wiki-01"
                                        supportsServerRender:YES
                                          enableServerRender:NO];
    XCTAssertEqualObjects(withSRFalse, @"publish_url=my-wiki-01&enable_server_render=false");

    NSString *withoutSR = [vcCls publishFormBodyWithSuffix:@"my-wiki-01"
                                      supportsServerRender:NO
                                        enableServerRender:YES];
    XCTAssertEqualObjects(withoutSR, @"publish_url=my-wiki-01");
}

#pragma mark - Publish info loading

- (void)testInitialLoadBlocksActionsAndFocusUntilPublishedStateIsConfirmed
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"stale", @"is_published": @NO}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    [self spin:0.05];
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    UIButton *primary = [vc valueForKey:@"primaryButton"];
    UIButton *secondary = [vc valueForKey:@"secondaryButton"];
    UIButton *status = [vc valueForKey:@"loadStatusButton"];
    XCTAssertTrue(status.configuration.showsActivityIndicator);
    [self attachView:self.window name:@"wiki-publish-loading"];
    XCTAssertFalse(field.isFirstResponder);
    XCTAssertFalse(vc.modalInPresentation);
    XCTAssertTrue(((UIButton *)[vc valueForKey:@"closeButton"]).enabled);
    for (NSString *key in @[@"suffixTextField", @"seoSwitch", @"urlCopyButton", @"viewButton", @"primaryButton", @"secondaryButton"]) {
        XCTAssertFalse(((UIControl *)[vc valueForKey:key]).enabled, @"%@", key);
    }
    field.text = @"stale-text";
    [field.delegate textFieldShouldReturn:field];
    [primary sendActionsForControlEvents:UIControlEventTouchUpInside];
    [secondary sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqual(conn.requests.count, 1);
    XCTAssertFalse(vc.isBeingDismissed);

    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"published-elsewhere", @"enable_server_render": @YES}];
    XCTAssertTrue(status.hidden);
    XCTAssertTrue([self waitFor:^BOOL{ return field.isFirstResponder; } timeout:1.5]);
    XCTAssertEqualObjects(field.text, @"published-elsewhere");
    XCTAssertEqualObjects(primary.currentTitle, NSLocalizedString(@"Republish", @"Seafile"));
    XCTAssertEqualObjects(secondary.currentTitle, NSLocalizedString(@"Unpublish", @"Seafile"));
    XCTAssertTrue(secondary.enabled);
    XCTAssertEqual([conn requestsWithMethod:@"DELETE"].count, 0);
    [secondary sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([self waitFor:^BOOL{ return [vc.presentedViewController isKindOfClass:[UIAlertController class]]; } timeout:1]);
    XCTAssertEqual([conn requestsWithMethod:@"DELETE"].count, 0);
    UIAlertAction *confirmAction = ((UIAlertController *)vc.presentedViewController).actions[1];
    [vc dismissViewControllerAnimated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return vc.presentedViewController == nil; } timeout:1]);
    [self triggerAlertAction:confirmAction];
    WikiPublishRecordedRequest *deletion = [conn requestsWithMethod:@"DELETE"].firstObject;
    XCTAssertNotNil(deletion);
    if (deletion.success) deletion.success(nil, nil, @{@"success": @YES});
    XCTAssertTrue([self waitFor:^BOOL{ return !self.hostVC.presentedViewController; } timeout:2]);
}

- (void)testDetailsMergeSEOCapabilityWithoutOverwritingDraftAndPostTheVisibleValues
{
    for (NSNumber *enabled in @[@NO, @YES]) {
        WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
        id wiki = [self makeWikiWithJSON:@{@"id": @"seo"}];
        UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
        [vc loadViewIfNeeded];
        UITextField *field = [vc valueForKey:@"suffixTextField"];
        UIView *container = [vc valueForKey:@"seoContainer"];
        UISwitch *seo = [vc valueForKey:@"seoSwitch"];
        XCTAssertTrue(container.hidden);
        // Inject a draft directly to exercise the merge independently of the loading lock.
        field.text = @"my-draft";
        [field sendActionsForControlEvents:UIControlEventEditingChanged];
        [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"server-value", @"enable_server_render": enabled}];
        XCTAssertTrue([wiki supportsServerRender]);
        XCTAssertEqualObjects([wiki publicUrlSuffix], @"server-value");
        XCTAssertEqualObjects(field.text, @"my-draft");
        XCTAssertFalse(container.hidden);
        XCTAssertEqual(seo.on, enabled.boolValue);
        [field.delegate textFieldShouldReturn:field];
        WikiPublishRecordedRequest *post = [conn requestsWithMethod:@"POST"].firstObject;
        XCTAssertEqualObjects(post.form, enabled.boolValue ? @"publish_url=my-draft&enable_server_render=true" :
                                                           @"publish_url=my-draft&enable_server_render=false");
        if (post.success) post.success(nil, nil, @{@"publish_url": @"my-draft", @"enable_server_render": enabled});
        XCTAssertTrue([self waitFor:^BOOL{ return [[wiki publicUrlSuffix] isEqual:@"my-draft"]; } timeout:1]);
    }
}

- (void)testCloseCancelsGETAndIgnoresCompletionDuringDismissal
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"close", @"public_url_suffix": @"original"}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [vc setOnPublishInfoLoaded:^(id changed, CFTimeInterval startedAt) { XCTFail(@"Closed sheet must not update the list"); }];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    WikiPublishRecordedRequest *get = conn.requests.firstObject;
    XCTAssertEqual(conn.requests.count, 1);
    [[vc valueForKey:@"closeButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue(get.cancelled);
    get.success(nil, nil, @{@"publish_url": @"", @"enable_server_render": @NO});
    XCTAssertTrue([self waitFor:^BOOL{ return !self.hostVC.presentedViewController; } timeout:2]);
    XCTAssertEqualObjects([wiki publicUrlSuffix], @"original");
    XCTAssertEqual(conn.requests.count, 1, @"Unexpected requests: %@", [conn.requests valueForKey:@"method"]);
}

- (void)testInterruptedDismissalRestartsOnlyTheCancelledLoad
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"swipe"}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return vc.view.window != nil; } timeout:1]);
    WikiPublishRecordedRequest *first = conn.requests.firstObject;
    [vc beginAppearanceTransition:NO animated:NO];
    [vc endAppearanceTransition];
    XCTAssertTrue(first.cancelled);
    [vc beginAppearanceTransition:YES animated:NO];
    [vc endAppearanceTransition];
    XCTAssertEqual([conn requestsWithMethod:@"GET"].count, 2);
    first.success(nil, nil, @{@"publish_url": @"stale"});
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"current"}];
    XCTAssertEqualObjects([wiki publicUrlSuffix], @"current");
}

- (void)testSlowGETStillUnlocksTheFormWithoutRetry
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"slow"}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    UIButton *status = [vc valueForKey:@"loadStatusButton"];
    XCTAssertTrue([self waitFor:^BOOL{ return status.enabled; } timeout:5]);
    XCTAssertFalse(((UITextField *)[vc valueForKey:@"suffixTextField"]).enabled);
    XCTAssertFalse(conn.requests.firstObject.cancelled);
    UIView *actions = [vc valueForKey:@"footerStackView"];
    __block BOOL blockedDuringTransition = NO;
    [vc setOnPublishInfoLoaded:^(id changed, CFTimeInterval startedAt) {
        blockedDuringTransition = !actions.userInteractionEnabled;
    }];
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"confirmed", @"enable_server_render": @YES}];
    XCTAssertTrue(status.hidden);
    XCTAssertFalse(status.enabled);
    XCTAssertFalse(status.configuration.showsActivityIndicator);
    XCTAssertTrue(blockedDuringTransition);
    XCTAssertTrue([self waitFor:^BOOL{ return actions.userInteractionEnabled; } timeout:1]);
    XCTAssertEqualObjects([wiki publicUrlSuffix], @"confirmed");
    XCTAssertTrue(((UISwitch *)[vc valueForKey:@"seoSwitch"]).on);
    XCTAssertEqual(conn.requests.count, 1);
}

- (void)testRetryCancelsSlowGETAndIgnoresPreviousResponse
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"retry", @"public_url_suffix": @"cached", @"enable_server_render": @YES}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    UIButton *status = [vc valueForKey:@"loadStatusButton"];
    WikiPublishRecordedRequest *first = conn.requests.firstObject;
    XCTAssertTrue([self waitFor:^BOOL{ return status.enabled; } timeout:5]);
    XCTAssertFalse(first.cancelled);
    XCTAssertTrue(status.configuration.showsActivityIndicator);
    [self attachView:self.window name:@"wiki-publish-retry"];
    [[vc valueForKey:@"secondaryButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
    [[vc valueForKey:@"primaryButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqual(conn.requests.count, 1);
    [status sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue(first.cancelled);
    XCTAssertEqual([conn requestsWithMethod:@"GET"].count, 2);
    first.failure(nil, nil, nil, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]);
    first.success(nil, nil, @{@"publish_url": @""});
    [self spin:0.05];
    XCTAssertEqualObjects([wiki publicUrlSuffix], @"cached");
    XCTAssertFalse(((UIButton *)[vc valueForKey:@"secondaryButton"]).enabled);
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"fresh", @"enable_server_render": @NO}];
    XCTAssertEqualObjects([wiki publicUrlSuffix], @"fresh");
    XCTAssertFalse([wiki enableServerRender]);
    XCTAssertTrue(((UIButton *)[vc valueForKey:@"secondaryButton"]).enabled);
}

- (void)testDetailsUpdateUneditedURLWhilePreservingSEOChoiceBeforePresentation
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"edit", @"public_url_suffix": @"cached", @"enable_server_render": @NO}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [vc loadViewIfNeeded];
    UISwitch *seo = [vc valueForKey:@"seoSwitch"];
    seo.on = YES;
    [seo sendActionsForControlEvents:UIControlEventValueChanged];
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"updated", @"enable_server_render": @NO}];
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    XCTAssertEqualObjects(field.text, @"updated");
    XCTAssertFalse([wiki enableServerRender]);
    XCTAssertTrue(seo.on);
    XCTAssertFalse(field.isFirstResponder);
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return field.isFirstResponder; } timeout:1.5]);
    [field resignFirstResponder];
    [vc beginAppearanceTransition:NO animated:NO];
    [vc endAppearanceTransition];
    [vc beginAppearanceTransition:YES animated:NO];
    [vc endAppearanceTransition];
    [self spin:0.05];
    XCTAssertFalse(field.isFirstResponder);
}

- (void)testInvalidResponseAndHTTPFailuresCannotUnlockCachedPublishActions
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"bad", @"public_url_suffix": @"cached"}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [vc loadViewIfNeeded];
    UIButton *retry = [vc valueForKey:@"loadStatusButton"];
    for (id result in @[@[], @{}, @{@"publish_url": NSNull.null}, @{@"publish_url": @"   "},
                        @{@"publish_url": @"", @"enable_server_render": @[]}, @{@"publish_url": @"", @"enable_server_render": @"bad"},
                        @404, @405, @503]) {
        WikiPublishRecordedRequest *get = conn.requests.lastObject;
        if ([result isKindOfClass:NSNumber.class]) [get failWithStatus:[result integerValue] headers:nil];
        else get.success(nil, nil, result);
        XCTAssertTrue([self waitFor:^BOOL{ return retry.enabled; } timeout:1]);
        XCTAssertEqualObjects([wiki publicUrlSuffix], @"cached");
        XCTAssertFalse(((UIButton *)[vc valueForKey:@"secondaryButton"]).enabled);
        XCTAssertFalse(((UIButton *)[vc valueForKey:@"primaryButton"]).enabled);
        [retry sendActionsForControlEvents:UIControlEventTouchUpInside];
    }
    // Only a server explicitly offering writes without GET can use list metadata.
    [conn.requests.lastObject failWithStatus:405 headers:@{@"Allow": @"POST, DELETE, OPTIONS"}];
    UIButton *primary = [vc valueForKey:@"primaryButton"];
    XCTAssertTrue([self waitFor:^BOOL{ return primary.enabled; } timeout:1]);
    XCTAssertEqualObjects(primary.currentTitle, NSLocalizedString(@"Republish", @"Seafile"));
    XCTAssertTrue(((UIView *)[vc valueForKey:@"seoContainer"]).hidden);
}

- (void)testMissingContextAndPermissionFailuresLeaveOnlyCloseAvailable
{
    for (NSNumber *code in @[@0, @401, @403]) {
        WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
        id wiki = [self makeWikiWithJSON:@{@"id": code.integerValue ? @"denied" : @"", @"public_url_suffix": @"cached"}];
        UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
        [vc loadViewIfNeeded];
        if (code.integerValue) [conn.requests.firstObject failWithStatus:code.integerValue headers:nil];
        else XCTAssertEqual(conn.requests.count, 0);
        UIButton *status = [vc valueForKey:@"loadStatusButton"];
        XCTAssertTrue([self waitFor:^BOOL{ return !status.configuration.showsActivityIndicator; } timeout:1]);
        XCTAssertFalse(status.enabled);
        XCTAssertTrue(((UIButton *)[vc valueForKey:@"closeButton"]).enabled);
        XCTAssertFalse(((UIButton *)[vc valueForKey:@"primaryButton"]).enabled);
        XCTAssertFalse(((UIButton *)[vc valueForKey:@"secondaryButton"]).enabled);
    }
}

#pragma mark - Publish VC UI & Flow Tests

- (void)testUnpublishedAndPublishedUIStatesAndEmptyInputGating
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://dev.seafile.com/seahub/"];
    id unpublishedWiki = [self makeWikiWithJSON:@{
        @"id": @"w-unpub",
        @"name": @"Unpub",
        @"type": @"mine",
        @"is_published": @NO,
        @"enable_server_render": @NO
    }];
    UIViewController *vc1 = [self makePublishVCWithWiki:unpublishedWiki connection:conn];
    [vc1 loadViewIfNeeded];
    [self completeLoadFor:vc1 connection:conn info:@{@"publish_url": @"", @"enable_server_render": @NO}];

    UIButton *viewBtn1 = [vc1 valueForKey:@"viewButton"];
    UIButton *copyBtn1 = [vc1 valueForKey:@"urlCopyButton"];
    UIButton *primaryBtn1 = [vc1 valueForKey:@"primaryButton"];
    UIButton *secondaryBtn1 = [vc1 valueForKey:@"secondaryButton"];
    UITextField *tf1 = [vc1 valueForKey:@"suffixTextField"];
    UIView *seo1 = [vc1 valueForKey:@"seoContainer"];

    XCTAssertTrue(viewBtn1.hidden);
    XCTAssertFalse(copyBtn1.hidden);
    XCTAssertFalse(seo1.hidden);
    XCTAssertTrue(secondaryBtn1.hidden);
    XCTAssertEqualObjects(primaryBtn1.currentTitle, NSLocalizedString(@"Publish", @"Seafile"));
    XCTAssertEqualObjects(tf1.placeholder, NSLocalizedString(@"Enter a custom path", @"Seafile"));
    XCTAssertTrue(copyBtn1.enabled);
    XCTAssertFalse(primaryBtn1.enabled);
    XCTAssertEqualWithAccuracy(primaryBtn1.alpha, 0.65, 0.01);
    [copyBtn1 sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqualObjects(UIPasteboard.generalPasteboard.string, @"https://dev.seafile.com/seahub/wiki/publish/");

    tf1.text = @"   ";
    [tf1 sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertTrue(copyBtn1.enabled);
    XCTAssertFalse(primaryBtn1.enabled);
    XCTAssertEqualWithAccuracy(primaryBtn1.alpha, 0.65, 0.01);

    tf1.text = @"   my-wiki-01 ";
    [tf1 sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertTrue(copyBtn1.enabled);
    XCTAssertTrue(primaryBtn1.enabled);
    XCTAssertEqualWithAccuracy(primaryBtn1.alpha, 1.0, 0.01);

    [copyBtn1 sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqualObjects(UIPasteboard.generalPasteboard.string, @"https://dev.seafile.com/seahub/wiki/publish/my-wiki-01");

    // Published wiki without SEO support hides SEO section and shows View / Unpublish / Republish
    id publishedNoSEO = [self makeWikiWithJSON:@{
        @"id": @"w-pub",
        @"name": @"Pub",
        @"type": @"mine",
        @"is_published": @YES,
        @"public_url_suffix": @"live-wiki",
        @"public_url": @"https://dev.seafile.com/seahub/wiki/publish/live-wiki"
    }];
    UIViewController *vc2 = [self makePublishVCWithWiki:publishedNoSEO connection:conn];
    [vc2 loadViewIfNeeded];
    [self completeLoadFor:vc2 connection:conn info:@{@"publish_url": @"live-wiki"}];

    UIButton *viewBtn2 = [vc2 valueForKey:@"viewButton"];
    UIButton *secondaryBtn2 = [vc2 valueForKey:@"secondaryButton"];
    UIButton *primaryBtn2 = [vc2 valueForKey:@"primaryButton"];
    UITextField *tf2 = [vc2 valueForKey:@"suffixTextField"];
    UIView *seo2 = [vc2 valueForKey:@"seoContainer"];

    XCTAssertFalse(viewBtn2.hidden);
    XCTAssertFalse(((UIButton *)[vc2 valueForKey:@"urlCopyButton"]).hidden);
    XCTAssertTrue(seo2.hidden);
    XCTAssertFalse(secondaryBtn2.hidden);
    XCTAssertEqualObjects(tf2.text, @"live-wiki");
    XCTAssertEqualObjects([secondaryBtn2 titleForState:UIControlStateNormal], NSLocalizedString(@"Unpublish", @"Seafile"));
    XCTAssertEqualObjects(primaryBtn2.currentTitle, NSLocalizedString(@"Republish", @"Seafile"));
    XCTAssertTrue(primaryBtn2.enabled);
    tf2.text = @"  edited-wiki ";
    [tf2 sendActionsForControlEvents:UIControlEventEditingChanged];
    [[vc2 valueForKey:@"urlCopyButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqualObjects(UIPasteboard.generalPasteboard.string, @"https://dev.seafile.com/seahub/wiki/publish/edited-wiki");
    XCTAssertEqualObjects([publishedNoSEO publicUrlSuffix], @"live-wiki");
    tf2.text = @"";
    [tf2 sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertEqualObjects(secondaryBtn2.currentTitle, NSLocalizedString(@"Unpublish", @"Seafile"));
    XCTAssertFalse(primaryBtn2.enabled);
    XCTAssertEqualWithAccuracy(primaryBtn2.alpha, 0.65, 0.01);
    tf2.text = @"restored";
    [tf2 sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertTrue(primaryBtn2.enabled);
    UIButton *clearBtn2 = [vc2 valueForKey:@"clearSuffixButton"];
    XCTAssertEqual(tf2.rightView, clearBtn2);
    [clearBtn2 sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqualObjects(tf2.text, @"");
    XCTAssertFalse(primaryBtn2.enabled);
    XCTAssertEqual([conn requestsWithMethod:@"POST"].count, 0);
    XCTAssertEqual([conn requestsWithMethod:@"DELETE"].count, 0);
}

- (void)testWebFormKeepsFormatRulesStaticAndGatesOnlyOnTrimmedEmptiness
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"hints", @"type": @"mine", @"is_published": @NO}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [vc loadViewIfNeeded];
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @""}];
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    UILabel *tip = [vc valueForKey:@"urlTipLabel"];
    UIButton *primary = [vc valueForKey:@"primaryButton"];
    NSString *rules = NSLocalizedString(@"Wiki URL requirements", @"Seafile");
    NSString *maxLength = [@"a" stringByPaddingToLength:30 withString:@"a" startingAtIndex:0];
    UILabel *required = [vc valueForKey:@"urlRequiredLabel"];
    for (NSString *input in @[@"abc", @"abc-1", @"Team_wiki", @"abc中1", @"  team-wiki ", @"   ", @"",
                              maxLength, [maxLength stringByAppendingString:@"b"]]) {
        field.text = input;
        [field sendActionsForControlEvents:UIControlEventEditingChanged];
        XCTAssertEqualObjects(field.text, input);
        XCTAssertEqualObjects(tip.text, rules);
        XCTAssertTrue(required.hidden);
        XCTAssertEqualObjects(field.accessibilityHint, tip.text);
        NSUInteger length = [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length;
        XCTAssertEqual(primary.enabled, length > 0);
    }
    XCTAssertEqual([conn requestsWithMethod:@"POST"].count, 0);
}

- (void)testReturnRequiresANonblankSuffixAndSubmitsTrimmedDraftWithSEOOnce
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"return", @"is_published": @NO, @"enable_server_render": @NO}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [vc loadViewIfNeeded];
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"", @"enable_server_render": @NO}];
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    UILabel *required = [vc valueForKey:@"urlRequiredLabel"];
    UISwitch *seo = [vc valueForKey:@"seoSwitch"];
    UIButton *primary = [vc valueForKey:@"primaryButton"];
    seo.on = YES;
    [seo sendActionsForControlEvents:UIControlEventValueChanged];
    field.text = @"  ";
    [field sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertFalse(primary.enabled);
    XCTAssertEqual(field.returnKeyType, UIReturnKeySend);
    [field.delegate textFieldShouldReturn:field];
    XCTAssertEqualObjects(field.text, @"");
    XCTAssertFalse(required.hidden);
    XCTAssertEqualObjects(required.text, NSLocalizedString(@"URL is required", @"Seafile"));
    XCTAssertEqual([conn requestsWithMethod:@"POST"].count, 0);
    field.text = @"  team-wiki ";
    [field sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertTrue(required.hidden);
    [field.delegate textFieldShouldReturn:field];
    [field.delegate textFieldShouldReturn:field];
    NSArray<WikiPublishRecordedRequest *> *posts = [conn requestsWithMethod:@"POST"];
    XCTAssertEqual(posts.count, 1);
    XCTAssertEqualObjects(posts.firstObject.form, @"publish_url=team-wiki&enable_server_render=true");
    XCTAssertFalse(primary.enabled);
    XCTAssertFalse(((UIButton *)[vc valueForKey:@"urlCopyButton"]).enabled);
    XCTAssertFalse(((UIButton *)[vc valueForKey:@"secondaryButton"]).enabled);
    if (posts.firstObject.success) posts.firstObject.success(nil, nil, @{@"publish_url": @"team-wiki", @"enable_server_render": @YES});
    XCTAssertTrue([self waitFor:^BOOL{ return [wiki isPublished] && [wiki enableServerRender]; } timeout:1]);
}

- (void)testCancelDiscardsUnpublishedDraftAndSEOWithoutSendingChanges
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"draft", @"is_published": @NO, @"enable_server_render": @NO}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"", @"enable_server_render": @NO}];
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    field.text = @"team-wiki";
    [field sendActionsForControlEvents:UIControlEventEditingChanged];
    UISwitch *seo = [vc valueForKey:@"seoSwitch"];
    seo.on = YES;
    [seo sendActionsForControlEvents:UIControlEventValueChanged];
    [[vc valueForKey:@"closeButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == nil; } timeout:3]);
    XCTAssertEqual([conn requestsWithMethod:@"POST"].count, 0);
    XCTAssertEqual([conn requestsWithMethod:@"DELETE"].count, 0);
    UIViewController *reopened = [self makePublishVCWithWiki:wiki connection:conn];
    [reopened loadViewIfNeeded];
    [self completeLoadFor:reopened connection:conn info:@{@"publish_url": @"", @"enable_server_render": @NO}];
    XCTAssertEqualObjects(((UITextField *)[reopened valueForKey:@"suffixTextField"]).text, @"");
    XCTAssertFalse(((UISwitch *)[reopened valueForKey:@"seoSwitch"]).isOn);
}

- (void)attachView:(UIView *)view name:(NSString *)name
{
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:view.bounds];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [view drawViewHierarchyInRect:view.bounds afterScreenUpdates:YES];
    }];
    XCTAttachment *attachment = [XCTAttachment attachmentWithImage:image];
    attachment.name = name;
    attachment.lifetime = XCTAttachmentLifetimeKeepAlways;
    [self addAttachment:attachment];
}

- (void)testPublishSheetFollowsAppThemeWhileEditing
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://dev.seafile.com/seahub/"];
    id wiki = [self makeWikiWithJSON:@{
        @"id": @"theme", @"public_url_suffix": @"team-wiki", @"enable_server_render": @YES
    }];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    [self.window makeKeyWindow];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"team-wiki", @"enable_server_render": @YES}];
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    XCTAssertTrue([self waitFor:^BOOL{ return field.isFirstResponder; } timeout:1.5]);
    UIView *card = [vc valueForKey:@"urlCardView"];
    UIView *prefixContainer = [vc valueForKey:@"prefixContainer"];
    UISwitch *seo = [vc valueForKey:@"seoSwitch"];
    UILabel *seoDescription = [vc valueForKey:@"seoDescriptionLabel"];
    UIButton *primary = [vc valueForKey:@"primaryButton"];
    UIButton *copyButton = [vc valueForKey:@"urlCopyButton"];
    UIButton *viewButton = [vc valueForKey:@"viewButton"];
    UIColor *title = [primary titleColorForState:UIControlStateNormal];
    UIColor *focusBlue = [UIColor colorWithRed:62.0/255.0 green:132.0/255.0 blue:247.0/255.0 alpha:1.0];
    UIColor *copyOrange = [UIColor colorWithRed:237.0/255.0 green:113.0/255.0 blue:9.0/255.0 alpha:1.0];
    UIColor *actionOrange = [UIColor colorWithRed:1.0 green:128.0/255.0 blue:0.0 alpha:1.0];
    UIColor *lightSecondary = [UIColor colorWithRed:102.0/255.0 green:102.0/255.0 blue:102.0/255.0 alpha:1.0];
    UIColor *lightPrefixBg = [UIColor colorWithRed:245.0/255.0 green:245.0/255.0 blue:245.0/255.0 alpha:1.0];
    UIColor *darkPrefixBg = [UIColor colorWithRed:44.0/255.0 green:44.0/255.0 blue:46.0/255.0 alpha:1.0];
    UIColor *lightSheetBg = [UIColor colorWithRed:1.0 green:1.0 blue:1.0 alpha:1.0];
    UIColor *darkSheetBg = [UIColor colorWithRed:28.0/255.0 green:28.0/255.0 blue:30.0/255.0 alpha:1.0];
    UIColor *lightBorder = [UIColor colorWithRed:0.0 green:40.0/255.0 blue:100.0/255.0 alpha:0.12];
    for (NSNumber *style in @[@(UIUserInterfaceStyleLight), @(UIUserInterfaceStyleDark)]) {
        vc.overrideUserInterfaceStyle = style.integerValue;
        [self spin:0.3];
        UITraitCollection *traits = vc.traitCollection;
        BOOL dark = traits.userInterfaceStyle == UIUserInterfaceStyleDark;
        XCTAssertEqual(traits.userInterfaceStyle, style.integerValue);
        XCTAssertEqualObjects(field.tintColor, focusBlue);
        XCTAssertTrue(CGColorEqualToColor(card.layer.borderColor, focusBlue.CGColor));
        XCTAssertEqualObjects(copyButton.configuration.baseForegroundColor, copyOrange);
        XCTAssertEqualObjects([viewButton.configuration.baseForegroundColor resolvedColorWithTraitCollection:traits],
                              [(dark ? UIColor.secondaryLabelColor : lightSecondary) resolvedColorWithTraitCollection:traits]);
        XCTAssertEqualObjects(seo.onTintColor, actionOrange);
        XCTAssertEqualObjects(primary.backgroundColor, actionOrange);
        XCTAssertEqualObjects([title resolvedColorWithTraitCollection:traits], UIColor.whiteColor);
        XCTAssertEqualObjects([vc.view.backgroundColor resolvedColorWithTraitCollection:traits],
                              dark ? darkSheetBg : lightSheetBg);
        XCTAssertEqualObjects([card.backgroundColor resolvedColorWithTraitCollection:traits],
                              dark ? darkSheetBg : lightSheetBg);
        XCTAssertEqualObjects([prefixContainer.backgroundColor resolvedColorWithTraitCollection:traits],
                              dark ? darkPrefixBg : lightPrefixBg);
        XCTAssertEqualObjects([seoDescription.textColor resolvedColorWithTraitCollection:traits],
                              [(dark ? UIColor.secondaryLabelColor : lightSecondary) resolvedColorWithTraitCollection:traits]);
        [self attachView:self.window name:dark ? @"wiki-publish-theme-dark" : @"wiki-publish-theme-light"];
    }
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    [field resignFirstResponder];
    [self spin:0.2];
    XCTAssertTrue(CGColorEqualToColor(card.layer.borderColor, [lightBorder resolvedColorWithTraitCollection:vc.traitCollection].CGColor));
    field.text = @"";
    [field sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertFalse(primary.enabled);
    XCTAssertEqualObjects(primary.backgroundColor, actionOrange);
    XCTAssertEqualWithAccuracy(primary.alpha, 0.65, 0.01);
}

- (void)testPublishLayoutFitsNarrowWidthsAndAccessibilityText
{
    NSArray<NSDictionary *> *cases = @[
        @{@"width": @320, @"category": UIContentSizeCategoryLarge, @"published": @YES},
        @{@"width": @402, @"category": UIContentSizeCategoryLarge, @"published": @NO},
        @{@"width": @320, @"category": UIContentSizeCategoryAccessibilityExtraExtraExtraLarge, @"published": @YES},
    ];
    for (NSDictionary *testCase in cases) {
        CGFloat width = [testCase[@"width"] doubleValue];
        BOOL largeText = [testCase[@"category"] isEqual:UIContentSizeCategoryAccessibilityExtraExtraExtraLarge];
        WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://a-long-server-name.example.com/seafile-with-a-long-subpath/"];
        id wiki = [self makeWikiWithJSON:@{
            @"id": @"layout-wiki", @"name": @"Layout", @"type": @"mine",
            @"is_published": testCase[@"published"],
            @"public_url_suffix": [testCase[@"published"] boolValue] ? @"team-wiki" : @"", @"enable_server_render": @NO
        }];
        UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
        [self.hostVC addChildViewController:vc];
        UITraitCollection *traits = [UITraitCollection traitCollectionWithTraitsFromCollections:@[
            [UITraitCollection traitCollectionWithPreferredContentSizeCategory:testCase[@"category"]],
            [UITraitCollection traitCollectionWithUserInterfaceStyle:largeText ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight]
        ]];
        [self.hostVC setOverrideTraitCollection:traits forChildViewController:vc];
        vc.view.frame = CGRectMake(0, 0, width, 640);
        // Resolve the mock before attaching each size variant and starting keyboard transitions.
        [self completeLoadFor:vc connection:conn info:@{@"publish_url": [wiki publicUrlSuffix], @"enable_server_render": @NO}];
        [self.hostVC.view addSubview:vc.view];
        [vc didMoveToParentViewController:self.hostVC];
        UITextField *field = [vc valueForKey:@"suffixTextField"];
        field.text = @"team-wiki";
        [field sendActionsForControlEvents:UIControlEventEditingChanged];
        [vc.view setNeedsLayout];
        [vc.view layoutIfNeeded];
        [self spin:0.05];
        [vc.view layoutIfNeeded];

        UILabel *prefix = [vc valueForKey:@"prefixLabel"];
        UILabel *description = [vc valueForKey:@"seoDescriptionLabel"];
        UIButton *close = [vc valueForKey:@"closeButton"];
        UIButton *primary = [vc valueForKey:@"primaryButton"];
        UIScrollView *scroll = [vc valueForKey:@"scrollView"];
        XCTAssertGreaterThanOrEqual(close.bounds.size.width, 44);
        XCTAssertGreaterThanOrEqual(close.bounds.size.height, 44);
        XCTAssertGreaterThan(field.bounds.size.width, 80);
        XCTAssertGreaterThanOrEqual(field.bounds.size.height, 48);
        XCTAssertGreaterThan(scroll.bounds.size.height, 100);
        XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1, @"Long prefixes must wrap rather than scroll horizontally");
        for (UILabel *label in @[prefix, description]) {
            CGSize fitted = [label sizeThatFits:CGSizeMake(label.bounds.size.width, CGFLOAT_MAX)];
            XCTAssertGreaterThanOrEqual(label.bounds.size.height + 1, fitted.height, @"Multiline copy must not clip");
        }
        CGRect prefixFrame = [prefix convertRect:prefix.bounds toView:vc.view];
        CGRect fieldFrame = [field convertRect:field.bounds toView:vc.view];
        UIView *card = [vc valueForKey:@"urlCardView"];
        CGRect cardFrame = [card convertRect:card.bounds toView:vc.view];
        CGRect input = [field convertRect:field.bounds toView:card];
        XCTAssertEqualWithAccuracy(CGRectGetMinX(input), 0, 0.5);
        XCTAssertEqualWithAccuracy(CGRectGetMaxY(input), CGRectGetMaxY(card.bounds), 0.5);
        for (NSValue *point in @[[NSValue valueWithCGPoint:CGPointMake(2, CGRectGetMinY(input) + 2)],
                                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(input), CGRectGetMaxY(input) - 2)]]) {
            UIView *hit = [card hitTest:point.CGPointValue withEvent:nil];
            XCTAssertTrue([hit isDescendantOfView:field], @"Input padding should focus the text field");
        }
        UIButton *copyButton = [vc valueForKey:@"urlCopyButton"];
        UIButton *secondary = [vc valueForKey:@"secondaryButton"];
        XCTAssertEqualWithAccuracy(copyButton.configuration.image.size.width, 16.0, 0.5);
        XCTAssertEqualWithAccuracy(copyButton.configuration.image.size.height, 16.0, 0.5);
        XCTAssertGreaterThanOrEqual(copyButton.bounds.size.height, 44.0);
        if (!largeText) {
            XCTAssertEqualWithAccuracy(copyButton.bounds.size.height, 44.0, 0.5);
            XCTAssertEqualWithAccuracy(primary.bounds.size.height, 44.0, 0.5);
            if (!secondary.hidden) {
                XCTAssertEqualWithAccuracy(secondary.bounds.size.height, 44.0, 0.5);
            }
        }
        CGRect copyFrame = [copyButton convertRect:copyButton.bounds toView:vc.view];
        XCTAssertLessThanOrEqual(CGRectGetMaxY(copyFrame), CGRectGetMinY(cardFrame));
        CGPoint copyCenter = [copyButton convertPoint:CGPointMake(CGRectGetMidX(copyButton.bounds), CGRectGetMidY(copyButton.bounds)) toView:vc.view];
        XCTAssertTrue([[vc.view hitTest:copyCenter withEvent:nil] isDescendantOfView:copyButton]);
        CGRect buttonFrame = [primary convertRect:primary.bounds toView:vc.view];
        XCTAssertLessThanOrEqual(CGRectGetMaxY(prefixFrame), CGRectGetMinY(fieldFrame));
        XCTAssertGreaterThanOrEqual(CGRectGetMinX(fieldFrame), 24);
        XCTAssertLessThanOrEqual(CGRectGetMaxX(fieldFrame), width - 24 + 1);
        XCTAssertGreaterThanOrEqual(CGRectGetMinY(buttonFrame), CGRectGetMaxY(scroll.frame));
        XCTAssertLessThanOrEqual(CGRectGetMaxY(buttonFrame), CGRectGetMaxY(vc.view.bounds));
        if (largeText) XCTAssertGreaterThan(field.font.pointSize, 16);
        [self attachView:vc.view name:[NSString stringWithFormat:@"wiki-publish-%.0f-%@", width, largeText ? @"large-dark" : @"standard"]];
        [vc.view endEditing:YES];
        [vc willMoveToParentViewController:nil];
        [vc.view removeFromSuperview];
        [vc removeFromParentViewController];
    }
}

- (void)testPresentedPublishSheetUsesContentHeightAndKeepsActionsVisible
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://dev.seafile.com/seahub/"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"sheet-layout", @"name": @"Docs", @"type": @"mine", @"is_published": @NO, @"enable_server_render": @NO}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    vc.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    [self.window makeKeyWindow];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return vc.view.window != nil; } timeout:1]);
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"", @"enable_server_render": @NO}];
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    XCTAssertTrue([self waitFor:^BOOL{ return field.isFirstResponder; } timeout:1.5],
                  @"The presented sheet should focus the suffix field (test window key: %d)", self.window.isKeyWindow);
    [self spin:0.3];
    [field resignFirstResponder];
    [self spin:0.3];
    [self attachView:self.window name:@"wiki-publish-empty"];
    field.text = @"team-wiki";
    [field sendActionsForControlEvents:UIControlEventEditingChanged];
    [self spin:0.2];
    [vc.view layoutIfNeeded];
    UIScrollView *scroll = [vc valueForKey:@"scrollView"];
    UIButton *primary = [vc valueForKey:@"primaryButton"];
    UIButton *copyButton = [vc valueForKey:@"urlCopyButton"];
    XCTAssertLessThanOrEqual(scroll.contentSize.height, scroll.bounds.size.height + 2, @"Standard text should fit without scrolling");
    XCTAssertLessThanOrEqual(scroll.bounds.size.height - scroll.contentSize.height, 8, @"The sheet must not introduce a large empty gap above its action");
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) {
        CGRect sheetFrame = [vc.view convertRect:vc.view.bounds toView:self.window];
        XCTAssertEqualWithAccuracy(CGRectGetMinX(sheetFrame), 0, 1.0);
        XCTAssertEqualWithAccuracy(CGRectGetMaxX(sheetFrame), CGRectGetWidth(self.window.bounds), 1.0);
        XCTAssertEqualWithAccuracy(CGRectGetMaxY(sheetFrame), CGRectGetHeight(self.window.bounds), 1.0);
        XCTAssertLessThan(CGRectGetHeight(sheetFrame), CGRectGetHeight(self.window.bounds) - 100, @"Standard content should hug content height rather than stretching full screen");
    }
    XCTAssertEqualWithAccuracy(primary.bounds.size.height, 44.0, 0.5);
    XCTAssertEqualWithAccuracy(copyButton.bounds.size.height, 44.0, 0.5);
    XCTAssertEqualWithAccuracy(copyButton.configuration.image.size.width, 16.0, 0.5);
    XCTAssertEqualWithAccuracy(copyButton.configuration.image.size.height, 16.0, 0.5);
    CGRect actionFrame = [primary convertRect:primary.bounds toView:vc.view];
    XCTAssertLessThanOrEqual(CGRectGetMaxY(actionFrame), CGRectGetHeight(vc.view.bounds) - vc.view.safeAreaInsets.bottom);
    [self attachView:self.window name:@"wiki-publish-presented-light"];

    [self.window makeKeyWindow];
    XCTAssertTrue([field becomeFirstResponder]);
    [self spin:0.4];
    [vc.view layoutIfNeeded];
    actionFrame = [primary convertRect:primary.bounds toView:vc.view];
    XCTAssertTrue(field.isFirstResponder);
    XCTAssertLessThanOrEqual(CGRectGetMaxY(actionFrame), CGRectGetMinY(vc.view.keyboardLayoutGuide.layoutFrame), @"Editing must keep the publish action above the keyboard");
    XCTAssertGreaterThan(scroll.bounds.size.height, 0);
    [self attachView:self.window name:@"wiki-publish-editing"];
    [field resignFirstResponder];
}

- (void)testPublishSuccessUpdatesURLInvokesCallbackAndDismisses
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://dev.seafile.com/seahub/"];
    id wiki = [self makeWikiWithJSON:@{
        @"id": @"w-post",
        @"name": @"PostWiki",
        @"type": @"mine",
        @"is_published": @YES,
        @"public_url_suffix": @"old-slug",
        @"public_url": @"https://dev.seafile.com/seahub/wiki/publish/old-slug",
        @"enable_server_render": @NO
    }];

    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    __block id changedWiki = nil;
    [vc setOnPublishStateChanged:^(id w) {
        changedWiki = w;
    }];

    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == vc; } timeout:1.0]);
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"old-slug", @"enable_server_render": @NO}];

    UITextField *tf = [vc valueForKey:@"suffixTextField"];
    UISwitch *seo = [vc valueForKey:@"seoSwitch"];
    UIButton *primaryBtn = [vc valueForKey:@"primaryButton"];
    tf.text = @"new-slug";
    [tf sendActionsForControlEvents:UIControlEventEditingChanged];
    seo.on = YES;
    [seo sendActionsForControlEvents:UIControlEventValueChanged];

    [primaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    NSArray<WikiPublishRecordedRequest *> *posts = [conn requestsWithMethod:@"POST"];
    XCTAssertEqual(posts.count, 1);
    XCTAssertEqualObjects(posts.firstObject.url, @"/api/v2.1/wiki2/w-post/publish/");
    XCTAssertEqualObjects(posts.firstObject.form, @"publish_url=new-slug&enable_server_render=true");

    posts.firstObject.success(nil, nil, @{@"publish_url": @"new-slug", @"enable_server_render": @YES});
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == nil; } timeout:1.0]);
    XCTAssertEqual(changedWiki, wiki);
    XCTAssertEqualObjects([wiki resolvedPublicUrlWithServerAddress:conn.address],
                          @"https://dev.seafile.com/seahub/wiki/publish/new-slug");
}

- (void)triggerAlertAction:(UIAlertAction *)action
{
    void (^handler)(UIAlertAction *) = [action valueForKey:@"handler"];
    if (handler) handler(action);
}

- (void)testPublish400FailureKeepsSheetOpenAndSkipsListRefresh
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://dev.seafile.com/seahub"];
    id wiki = [self makeWikiWithJSON:@{
        @"id": @"w-err",
        @"name": @"ErrWiki",
        @"type": @"mine",
        @"is_published": @NO,
        @"enable_server_render": @NO
    }];

    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    __block NSInteger stateChangedCount = 0;
    __block NSInteger refreshNeededCount = 0;
    [vc setOnPublishStateChanged:^(id w) {
        stateChangedCount++;
    }];
    [vc setOnPublishRefreshNeeded:^{
        refreshNeededCount++;
    }];

    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == vc; } timeout:1.0]);
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"", @"enable_server_render": @NO}];

    UITextField *tf = [vc valueForKey:@"suffixTextField"];
    UIButton *primaryBtn = [vc valueForKey:@"primaryButton"];
    tf.text = @"abc";
    [tf sendActionsForControlEvents:UIControlEventEditingChanged];
    [primaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];

    NSArray<WikiPublishRecordedRequest *> *posts = [conn requestsWithMethod:@"POST"];
    XCTAssertEqual(posts.count, 1);
    XCTAssertEqualObjects(posts.firstObject.form, @"publish_url=abc&enable_server_render=false");

    NSHTTPURLResponse *resp400 = [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:@"https://dev.seafile.com/seahub/api/v2.1/wiki2/w-err/publish/"]
                                                           statusCode:400
                                                          HTTPVersion:@"HTTP/1.1"
                                                         headerFields:nil];
    NSData *errData = [NSJSONSerialization dataWithJSONObject:@{@"error_msg": @"URL 的自定义部分应包含 5-30 个字符。"}
                                                      options:0
                                                        error:nil];
    NSError *err400 = [NSError errorWithDomain:@"AFNetworking"
                                          code:-1011
                                      userInfo:@{@"com.alamofire.serialization.response.error.data": errData}];
    posts.firstObject.failure(nil, resp400, nil, err400);
    XCTAssertTrue([self waitFor:^BOOL{ return primaryBtn.enabled; } timeout:3.0]);

    XCTAssertEqual(self.hostVC.presentedViewController, vc, @"4xx failure must keep sheet open");
    XCTAssertEqualObjects(tf.text, @"abc", @"user input must remain intact");
    XCTAssertEqual(stateChangedCount, 0, @"explicit 4xx should not report state changed");
    XCTAssertEqual(refreshNeededCount, 0, @"explicit 4xx should not refresh list");
    XCTAssertEqual([conn requestsWithMethod:@"GET"].count, 1, @"explicit 4xx should not trigger reconciliation GET");

    // Network timeout (resp == nil) locks controls, re-reads publish details, and preserves user draft
    [primaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    posts = [conn requestsWithMethod:@"POST"];
    XCTAssertEqual(posts.count, 2);
    NSError *timeoutErr = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    posts.lastObject.failure(nil, nil, nil, timeoutErr);
    XCTAssertTrue([self waitFor:^BOOL{ return [conn requestsWithMethod:@"GET"].count == 2; } timeout:3.0]);

    XCTAssertEqual(self.hostVC.presentedViewController, vc);
    XCTAssertEqual(stateChangedCount, 0);
    XCTAssertEqual(refreshNeededCount, 1);
    XCTAssertFalse(primaryBtn.enabled, @"actions must stay locked until reconciliation GET finishes");
    XCTAssertFalse(tf.enabled);

    [conn requestsWithMethod:@"GET"].lastObject.success(nil, nil, @{@"publish_url": @"abc", @"enable_server_render": @NO});
    XCTAssertTrue([self waitFor:^BOOL{ return primaryBtn.enabled; } timeout:3.0]);
    XCTAssertEqualObjects(tf.text, @"abc", @"reconciliation must preserve user draft");
    XCTAssertTrue([wiki isPublished]);
    XCTAssertEqualObjects(primaryBtn.currentTitle, NSLocalizedString(@"Republish", @"Seafile"));
}

- (void)testUnpublishRequiresConfirmationBeforeSendingSingleDelete
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://dev.seafile.com/seahub"];
    id wiki = [self makeWikiWithJSON:@{
        @"id": @"w-del",
        @"name": @"DelWiki",
        @"type": @"mine",
        @"is_published": @YES,
        @"public_url_suffix": @"del-slug",
        @"public_url": @"https://dev.seafile.com/seahub/wiki/publish/del-slug",
        @"enable_server_render": @YES
    }];

    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    __block id changedWiki = nil;
    [vc setOnPublishStateChanged:^(id w) {
        changedWiki = w;
    }];

    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == vc; } timeout:1.0]);
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"del-slug", @"enable_server_render": @YES}];

    UIButton *secondaryBtn = [vc valueForKey:@"secondaryButton"];
    XCTAssertEqualObjects(secondaryBtn.currentTitle, NSLocalizedString(@"Unpublish", @"Seafile"));

    // First tap presents confirmation alert without sending DELETE
    [secondaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([self waitFor:^BOOL{ return [vc.presentedViewController isKindOfClass:[UIAlertController class]]; } timeout:1.0]);
    XCTAssertEqual([conn requestsWithMethod:@"DELETE"].count, 0);

    UIAlertController *alert = (UIAlertController *)vc.presentedViewController;
    XCTAssertEqual(alert.actions.count, 2);
    UIAlertAction *cancelAction = alert.actions[0];
    XCTAssertEqual(cancelAction.style, UIAlertActionStyleCancel);
    [vc dismissViewControllerAnimated:NO completion:nil];
    [self triggerAlertAction:cancelAction];
    XCTAssertTrue([self waitFor:^BOOL{ return vc.presentedViewController == nil; } timeout:1.0]);
    XCTAssertEqual([conn requestsWithMethod:@"DELETE"].count, 0);
    XCTAssertTrue([wiki isPublished]);
    XCTAssertTrue(secondaryBtn.enabled);

    // Second tap -> confirm destructive action -> sends exactly one DELETE
    [secondaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([self waitFor:^BOOL{ return [vc.presentedViewController isKindOfClass:[UIAlertController class]]; } timeout:1.0]);
    alert = (UIAlertController *)vc.presentedViewController;
    UIAlertAction *confirmAction = alert.actions[1];
    XCTAssertEqual(confirmAction.style, UIAlertActionStyleDestructive);
    [vc dismissViewControllerAnimated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return vc.presentedViewController == nil; } timeout:1]);
    [self triggerAlertAction:confirmAction];
    XCTAssertTrue([self waitFor:^BOOL{ return vc.presentedViewController == nil; } timeout:1.0]);

    XCTAssertFalse(secondaryBtn.enabled);
    [secondaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([wiki isPublished]);
    NSArray<WikiPublishRecordedRequest *> *deletes = [conn requestsWithMethod:@"DELETE"];
    XCTAssertEqual(deletes.count, 1);
    XCTAssertEqualObjects(deletes.firstObject.url, @"/api/v2.1/wiki2/w-del/publish/");
    if (deletes.firstObject.success) deletes.firstObject.success(nil, nil, @{@"success": @YES});
    // A repeated completion of the initial GET must not restore the removed link.
    WikiPublishRecordedRequest *refresh = [conn requestsWithMethod:@"GET"].firstObject;
    XCTAssertNotNil(refresh);
    if (refresh.success) refresh.success(nil, nil, @{@"publish_url": @"del-slug", @"enable_server_render": @YES});

    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == nil; } timeout:3.0]);
    XCTAssertEqual(changedWiki, wiki);
    XCTAssertFalse([wiki isPublished]);
    XCTAssertFalse([wiki enableServerRender]);
    XCTAssertNil([wiki publicUrlSuffix]);
    XCTAssertEqualObjects([wiki publicUrlPrefix], @"https://dev.seafile.com/seahub/wiki/publish/");
}

- (void)testUnpublishTimeoutReconcilesSheetAndHandlesRetryOnReadFailure
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://internal.example.com"];
    id wiki = [self makeWikiWithJSON:@{
        @"id": @"w-timeout",
        @"name": @"TimeoutWiki",
        @"type": @"mine",
        @"is_published": @YES,
        @"public_url_suffix": @"live-slug",
        @"public_url": @"https://docs.example.com/wiki/publish/live-slug",
        @"enable_server_render": @NO
    }];

    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    __block NSInteger stateChangedCount = 0;
    __block NSInteger refreshNeededCount = 0;
    [vc setOnPublishStateChanged:^(id w) { stateChangedCount++; }];
    [vc setOnPublishRefreshNeeded:^{ refreshNeededCount++; }];

    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == vc; } timeout:1.0]);
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"live-slug", @"enable_server_render": @NO}];

    UIButton *secondaryBtn = [vc valueForKey:@"secondaryButton"];
    UIButton *viewBtn = [vc valueForKey:@"viewButton"];
    UIButton *primaryBtn = [vc valueForKey:@"primaryButton"];
    UIButton *loadStatusBtn = [vc valueForKey:@"loadStatusButton"];
    UIView *publishedSection = [vc valueForKey:@"publishedSectionView"];

    [secondaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([self waitFor:^BOOL{ return [vc.presentedViewController isKindOfClass:[UIAlertController class]]; } timeout:1.0]);
    UIAlertAction *confirmAction = ((UIAlertController *)vc.presentedViewController).actions[1];
    [vc dismissViewControllerAnimated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return vc.presentedViewController == nil; } timeout:1]);
    [self triggerAlertAction:confirmAction];

    XCTAssertTrue([self waitFor:^BOOL{ return [conn requestsWithMethod:@"DELETE"].count == 1; } timeout:1.0]);
    NSError *timeoutErr = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    [conn requestsWithMethod:@"DELETE"].firstObject.failure(nil, nil, nil, timeoutErr);

    XCTAssertTrue([self waitFor:^BOOL{ return [conn requestsWithMethod:@"GET"].count == 2; } timeout:2.0]);
    XCTAssertEqual(stateChangedCount, 0);
    XCTAssertEqual(refreshNeededCount, 1);
    XCTAssertFalse(viewBtn.enabled);
    XCTAssertFalse(secondaryBtn.enabled);
    XCTAssertFalse(primaryBtn.enabled);

    // Reconciliation GET failure exposes Retry while keeping state-dependent buttons disabled
    [[conn requestsWithMethod:@"GET"].lastObject failWithStatus:503 headers:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return !loadStatusBtn.hidden && loadStatusBtn.enabled; } timeout:2.0]);
    XCTAssertFalse(viewBtn.enabled);
    XCTAssertFalse(secondaryBtn.enabled);
    XCTAssertFalse(primaryBtn.enabled);

    // User taps Retry -> GET confirms wiki is now unpublished
    [loadStatusBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([self waitFor:^BOOL{ return [conn requestsWithMethod:@"GET"].count == 3; } timeout:1.0]);
    [conn requestsWithMethod:@"GET"].lastObject.success(nil, nil, @{@"publish_url": @"", @"enable_server_render": @NO});

    XCTAssertTrue([self waitFor:^BOOL{ return loadStatusBtn.hidden; } timeout:2.0]);
    XCTAssertFalse([wiki isPublished]);
    XCTAssertTrue(publishedSection.hidden);
    XCTAssertTrue(viewBtn.hidden);
    XCTAssertTrue(secondaryBtn.hidden);
    XCTAssertEqualObjects(primaryBtn.currentTitle, NSLocalizedString(@"Publish", @"Seafile"));
    XCTAssertEqualObjects(((UILabel *)[vc valueForKey:@"prefixLabel"]).text, @"https://docs.example.com/wiki/publish/");
}

- (void)testPublishInfoPrefixOverridesConnectionAddress
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://internal.example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"w-prefix", @"type": @"mine", @"is_published": @NO}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == vc; } timeout:1.0]);
    [self completeLoadFor:vc connection:conn info:@{@"publish_url": @"", @"service_url": @"https://docs.example.com/"}];

    XCTAssertEqualObjects(((UILabel *)[vc valueForKey:@"prefixLabel"]).text, @"https://docs.example.com/wiki/publish/");
    UITextField *tf = [vc valueForKey:@"suffixTextField"];
    tf.text = @"team-wiki";
    [tf sendActionsForControlEvents:UIControlEventEditingChanged];
    [[vc valueForKey:@"urlCopyButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqualObjects(UIPasteboard.generalPasteboard.string, @"https://docs.example.com/wiki/publish/team-wiki");
}

#pragma mark - Card Badge Tests

- (UIViewController *)showListWithConnection:(WikiPublishTestConnection *)conn wiki:(NSDictionary *)json
{
    UIViewController *list = [NSClassFromString(@"SeafWikiViewController") new];
    [list setValue:conn forKey:@"connection"];
    [list loadViewIfNeeded];
    [list processWiki1:nil wiki2:@{@"wikis": @[json]}];
    self.hostVC = list;
    self.window.rootViewController = list;
    UICollectionView *collection = [list valueForKey:@"collectionView"];
    NSIndexPath *path = [NSIndexPath indexPathForItem:0 inSection:0];
    XCTAssertTrue([self waitFor:^BOOL{ return [collection cellForItemAtIndexPath:path] != nil; } timeout:1]);
    return list;
}

- (void)finishListLoad:(WikiPublishTestConnection *)conn wikis:(NSArray *)wikis
{
    for (WikiPublishRecordedRequest *request in conn.requests) {
        if ([request.url hasSuffix:@"/wikis2/"]) request.success(nil, nil, @{@"wikis": wikis});
        if ([request.url hasSuffix:@"/wikis/"]) request.success(nil, nil, @{@"data": @[]});
    }
}

- (void)testDetailsRefreshVisibleBadgeWithoutRequestingTheListAgain
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    UIViewController *list = [self showListWithConnection:conn wiki:@{@"id": @"card", @"type": @"mine", @"name": @"Docs"}];
    UICollectionView *collection = [list valueForKey:@"collectionView"];
    NSIndexPath *path = [NSIndexPath indexPathForItem:0 inSection:0];
    XCTAssertTrue([[collection cellForItemAtIndexPath:path] publishBadge].hidden);
    id wiki = [list valueForKey:@"sections"][0][1];
    [list presentPublishSheetForWiki:wiki];
    XCTAssertTrue([self waitFor:^BOOL{ return list.presentedViewController.view.window != nil; } timeout:1]);
    [self completeLoadFor:list.presentedViewController connection:conn info:@{@"publish_url": @"now-live"}];
    XCTAssertTrue([self waitFor:^BOOL{
        UIControl *badge = [[collection cellForItemAtIndexPath:path] publishBadge];
        return badge && !badge.hidden;
    } timeout:1]);
    XCTAssertEqual(conn.requests.count, 1);
}

- (void)testDetailsRefreshMovedCardAfterAnOlderListLoadRebuiltItsModel
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    UIViewController *list = [self showListWithConnection:conn wiki:@{@"id": @"card", @"type": @"mine"}];
    id original = [list valueForKey:@"sections"][0][1];
    [list loadData];
    [list presentPublishSheetForWiki:original];
    XCTAssertTrue([self waitFor:^BOOL{ return conn.requests.count == 3; } timeout:1]);
    [self finishListLoad:conn wikis:@[@{@"id": @"other", @"type": @"mine"},
                                     @{@"id": @"card", @"type": @"mine", @"name": @"Renamed"}]];
    XCTAssertTrue([self waitFor:^BOOL{ return [[list valueForKey:@"sections"][0] count] == 3; } timeout:1]);
    id rebuilt = [list valueForKey:@"sections"][0][2];
    XCTAssertNotEqual(rebuilt, original);
    [self completeLoadFor:list.presentedViewController connection:conn info:@{@"publish_url": @"live", @"enable_server_render": @YES}];
    XCTAssertTrue([rebuilt isPublished]);
    XCTAssertEqualObjects([rebuilt publicUrl], @"https://example.com/wiki/publish/live");
    XCTAssertTrue([rebuilt enableServerRender]);
    XCTAssertFalse([[list valueForKey:@"sections"][0][1] isPublished]);
    UICollectionView *collection = [list valueForKey:@"collectionView"];
    NSIndexPath *path = [NSIndexPath indexPathForItem:1 inSection:0];
    XCTAssertTrue([self waitFor:^BOOL{
        UIControl *badge = [[collection cellForItemAtIndexPath:path] publishBadge];
        return badge && !badge.hidden;
    } timeout:1]);
    XCTAssertEqual(conn.requests.count, 3);
}

- (void)testOlderListCannotUndoConfirmedURLAndSEOWhenBadgeDidNotChange
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    UIViewController *list = [self showListWithConnection:conn wiki:@{@"id": @"card", @"type": @"mine", @"public_url_suffix": @"old"}];
    id original = [list valueForKey:@"sections"][0][1];
    [list loadData];
    [list presentPublishSheetForWiki:original];
    XCTAssertTrue([self waitFor:^BOOL{ return conn.requests.count == 3; } timeout:1]);
    [self completeLoadFor:list.presentedViewController connection:conn info:@{@"publish_url": @"new", @"enable_server_render": @YES}];
    [self finishListLoad:conn wikis:@[@{@"id": @"card", @"type": @"mine", @"name": @"Renamed",
                                       @"public_url": @"https://docs.example.com/wiki/publish/old", @"public_url_suffix": @"old"}]];
    XCTAssertTrue([self waitFor:^BOOL{ return [list valueForKey:@"sections"][0][1] != original; } timeout:1]);
    id current = [list valueForKey:@"sections"][0][1];
    XCTAssertEqualObjects([current valueForKey:@"name"], @"Renamed");
    XCTAssertEqualObjects([current publicUrl], @"https://docs.example.com/wiki/publish/new");
    XCTAssertTrue([current supportsServerRender]);
    XCTAssertTrue([current enableServerRender]);
    XCTAssertEqual(conn.requests.count, 3);
}

- (void)testOlderDetailsDoNotOverwriteANewerList
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    UIViewController *list = [self showListWithConnection:conn wiki:@{@"id": @"card", @"type": @"mine"}];
    id original = [list valueForKey:@"sections"][0][1];
    [list presentPublishSheetForWiki:original];
    XCTAssertTrue([self waitFor:^BOOL{ return conn.requests.count == 1; } timeout:1]);
    WikiPublishRecordedRequest *details = conn.requests.firstObject;
    [list loadData];
    [self finishListLoad:conn wikis:@[@{@"id": @"card", @"type": @"mine", @"public_url_suffix": @"newest"}]];
    XCTAssertTrue([self waitFor:^BOOL{ return [list valueForKey:@"sections"][0][1] != original; } timeout:1]);
    details.success(nil, nil, @{@"publish_url": @""});
    UITextField *field = [list.presentedViewController valueForKey:@"suffixTextField"];
    XCTAssertTrue([self waitFor:^BOOL{ return field.enabled; } timeout:1]);
    XCTAssertEqualObjects([[list valueForKey:@"sections"][0][1] publicUrlSuffix], @"newest");
}

- (void)testPreviousConnectionCannotUpdateSameWikiID
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    NSDictionary *card = @{@"id": @"card", @"type": @"mine"};
    UIViewController *list = [self showListWithConnection:conn wiki:card];
    [list presentPublishSheetForWiki:[list valueForKey:@"sections"][0][1]];
    XCTAssertTrue([self waitFor:^BOOL{ return conn.requests.count == 1; } timeout:1]);
    WikiPublishTestConnection *replacement = [[WikiPublishTestConnection alloc] initWithAddress:conn.address];
    [list setValue:replacement forKey:@"connection"];
    [list processWiki1:nil wiki2:@{@"wikis": @[card]}];
    [self completeLoadFor:list.presentedViewController connection:conn info:@{@"publish_url": @"other-account"}];
    XCTAssertFalse([[list valueForKey:@"sections"][0][1] isPublished]);
    XCTAssertEqual(replacement.requests.count, 0);
}

- (void)testAccountChangeOnSameConnectionDiscardsDetails
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"card"}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [vc loadViewIfNeeded];
    conn.accountIdentifier = @"https://example.com/another";
    conn.requests.firstObject.success(nil, nil, @{@"publish_url": @"other-account"});
    UIButton *status = [vc valueForKey:@"loadStatusButton"];
    XCTAssertTrue([self waitFor:^BOOL{ return !status.configuration.showsActivityIndicator; } timeout:1]);
    XCTAssertFalse([wiki isPublished]);
    XCTAssertFalse(((UIButton *)[vc valueForKey:@"secondaryButton"]).enabled);
    XCTAssertFalse(status.enabled);
}

- (void)testUnpublishSuccessUpdatesBadgeEvenWhenListReloadFails
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://internal.example.com"];
    UIViewController *list = [self showListWithConnection:conn wiki:@{
        @"id": @"w-badge",
        @"type": @"mine",
        @"name": @"Published",
        @"is_published": @YES,
        @"public_url_suffix": @"pub-slug",
        @"public_url": @"https://docs.example.com/wiki/publish/pub-slug"
    }];
    UICollectionView *collection = [list valueForKey:@"collectionView"];
    NSIndexPath *path = [NSIndexPath indexPathForItem:0 inSection:0];
    XCTAssertFalse([[collection cellForItemAtIndexPath:path] publishBadge].hidden);

    id wiki = [list valueForKey:@"sections"][0][1];
    [list presentPublishSheetForWiki:wiki];
    XCTAssertTrue([self waitFor:^BOOL{ return list.presentedViewController.view.window != nil; } timeout:1.0]);
    UIViewController *sheet = list.presentedViewController;
    [self completeLoadFor:sheet connection:conn info:@{@"publish_url": @"pub-slug"}];

    UIButton *secondaryBtn = [sheet valueForKey:@"secondaryButton"];
    [secondaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([self waitFor:^BOOL{ return [sheet.presentedViewController isKindOfClass:[UIAlertController class]]; } timeout:1.0]);
    UIAlertAction *confirmAction = ((UIAlertController *)sheet.presentedViewController).actions[1];
    [sheet dismissViewControllerAnimated:NO completion:nil];
    [self triggerAlertAction:confirmAction];

    XCTAssertTrue([self waitFor:^BOOL{ return [conn requestsWithMethod:@"DELETE"].count == 1; } timeout:1.0]);
    [conn requestsWithMethod:@"DELETE"].firstObject.success(nil, nil, @{@"success": @YES});

    // Fail both list reload requests.
    XCTAssertTrue([self waitFor:^BOOL{ return [conn requestsWithMethod:@"GET"].count == 3; } timeout:1.0]);
    for (WikiPublishRecordedRequest *req in [conn requestsWithMethod:@"GET"]) {
        if ([req.url hasSuffix:@"/wikis2/"] || [req.url hasSuffix:@"/wikis/"]) {
            [req failWithStatus:503 headers:nil];
        }
    }

    XCTAssertTrue([self waitFor:^BOOL{
        UIControl *badge = [[collection cellForItemAtIndexPath:path] publishBadge];
        return badge && badge.hidden;
    } timeout:2.0]);
    XCTAssertFalse([wiki isPublished]);
    XCTAssertEqualObjects([wiki publicUrlPrefix], @"https://docs.example.com/wiki/publish/");
}

- (void)testPartialRefreshFailurePreservesExistingWiki2Cards
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    UIViewController *list = [self showListWithConnection:conn wiki:@{@"id": @"keep-me", @"type": @"mine", @"name": @"Keep"}];
    [list loadData];
    XCTAssertTrue([self waitFor:^BOOL{ return conn.requests.count == 2; } timeout:1.0]);
    for (WikiPublishRecordedRequest *req in conn.requests) {
        if ([req.url hasSuffix:@"/wikis2/"]) [req failWithStatus:503 headers:nil];
        if ([req.url hasSuffix:@"/wikis/"]) req.success(nil, nil, @{@"data": @[]});
    }
    [self spin:0.1];
    NSArray *sections = [list valueForKey:@"sections"];
    XCTAssertEqual(sections.count, 1);
    XCTAssertEqualObjects([sections[0][1] wikiId], @"keep-me");
}

- (void)testUnpublishedWikiReusesCustomPublicPrefixFromList
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://internal.example.com"];
    UIViewController *list = [NSClassFromString(@"SeafWikiViewController") new];
    [list setValue:conn forKey:@"connection"];
    [list loadViewIfNeeded];
    // Put the unpublished wiki BEFORE the published wiki to verify second-pass propagation.
    [list processWiki1:nil wiki2:@{@"wikis": @[
        @{@"id": @"draft", @"type": @"mine", @"name": @"Draft", @"is_published": @NO},
        @{@"id": @"live", @"type": @"mine", @"name": @"Live", @"is_published": @YES,
          @"public_url_suffix": @"live-slug",
          @"public_url": @"https://docs.example.com/wiki/publish/live-slug"}
    ]}];
    self.hostVC = list;
    self.window.rootViewController = list;

    id draft = [list valueForKey:@"sections"][0][1];
    [list presentPublishSheetForWiki:draft];
    XCTAssertTrue([self waitFor:^BOOL{ return list.presentedViewController.view.window != nil; } timeout:1.0]);
    UIViewController *sheet = list.presentedViewController;
    [self completeLoadFor:sheet connection:conn info:@{@"publish_url": @""}];

    XCTAssertEqualObjects(((UILabel *)[sheet valueForKey:@"prefixLabel"]).text, @"https://docs.example.com/wiki/publish/");
    UITextField *tf = [sheet valueForKey:@"suffixTextField"];
    tf.text = @"draft-slug";
    [tf sendActionsForControlEvents:UIControlEventEditingChanged];
    [[sheet valueForKey:@"urlCopyButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqualObjects(UIPasteboard.generalPasteboard.string, @"https://docs.example.com/wiki/publish/draft-slug");
}

- (void)testPublishedBadgeIsAccessibleControlAndTappableForMineAndSharedWikis
{
    Class cellCls = NSClassFromString(@"SeafWikiCell");
    XCTAssertNotNil(cellCls);
    id cell = [[cellCls alloc] initWithFrame:CGRectMake(0, 0, 180, 180)];
    [cell layoutIfNeeded];

    id minePublished = [self makeWikiWithJSON:@{
        @"id": @"w-c1",
        @"name": @"Mine",
        @"type": @"mine",
        @"is_published": @YES
    }];
    [cell configureWithWiki:minePublished];
    UIControl *badge = [cell publishBadge];
    XCTAssertTrue([badge isKindOfClass:[UIControl class]]);
    XCTAssertFalse(badge.hidden);
    XCTAssertTrue(badge.isAccessibilityElement);
    XCTAssertTrue((badge.accessibilityTraits & UIAccessibilityTraitButton) != 0);

    __block NSInteger taps = 0;
    [cell setOnPublishedBadgeTapped:^{ taps++; }];
    [badge sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqual(taps, 1);

    id sharedPublished = [self makeWikiWithJSON:@{
        @"id": @"w-c2",
        @"name": @"Shared",
        @"type": @"shared",
        @"is_published": @YES
    }];
    [cell configureWithWiki:sharedPublished];
    XCTAssertFalse(badge.hidden);
    [badge sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqual(taps, 2);
}

@end
