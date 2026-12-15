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
- (NSString *)publicUrlSuffix;
- (BOOL)enableServerRender;
- (BOOL)supportsServerRender;
- (NSString *)publicUrlPrefixWithServerAddress:(NSString *)address;
- (NSString *)effectivePublicUrlSuffixWithServerAddress:(NSString *)address;
- (NSString *)resolvedPublicUrlWithServerAddress:(NSString *)address;
- (void)updatePublishStateWithSuffix:(NSString *)suffix enableServerRender:(BOOL)enableServerRender serverAddress:(NSString *)address;

// SeafWikiPublishViewController
- (instancetype)initWithWiki:(id)wiki connection:(id)connection;
- (void)setOnPublishStateChanged:(void (^)(id wiki))handler;
- (void)setOnViewPublishedWiki:(void (^)(id wiki, NSString *publicUrl))handler;
+ (NSString *)errorMessageFromJSON:(id)JSON error:(NSError *)error fallback:(NSString *)fallback;
+ (NSString *)publishFormBodyWithSuffix:(NSString *)suffix supportsServerRender:(BOOL)supportsServerRender enableServerRender:(BOOL)enableServerRender;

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
@end

@implementation WikiPublishRecordedRequest
@end

@interface WikiPublishTestConnection : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, strong) NSMutableArray<WikiPublishRecordedRequest *> *requests;
@end

@implementation WikiPublishTestConnection

- (instancetype)initWithAddress:(NSString *)address
{
    if (self = [super init]) {
        _address = [address copy];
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
    return nil;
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
    XCTAssertEqualObjects(((UITextField *)[draftSheet valueForKey:@"suffixTextField"]).text, @"");
    XCTAssertEqualObjects(((UIButton *)[draftSheet valueForKey:@"secondaryButton"]).currentTitle,
                          NSLocalizedString(@"Cancel", @"Seafile"));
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

    // Unpublish clears published state.
    [wiki updatePublishStateWithSuffix:nil
                    enableServerRender:NO
                         serverAddress:@"https://internal.example/seahub/"];
    XCTAssertFalse([wiki isPublished]);
    XCTAssertNil([wiki publicUrl]);
    XCTAssertNil([wiki publicUrlSuffix]);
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

    UIButton *viewBtn1 = [vc1 valueForKey:@"viewButton"];
    UIButton *copyBtn1 = [vc1 valueForKey:@"urlCopyButton"];
    UIButton *primaryBtn1 = [vc1 valueForKey:@"primaryButton"];
    UIButton *secondaryBtn1 = [vc1 valueForKey:@"secondaryButton"];
    UITextField *tf1 = [vc1 valueForKey:@"suffixTextField"];
    UIView *seo1 = [vc1 valueForKey:@"seoContainer"];

    XCTAssertTrue(viewBtn1.hidden);
    XCTAssertFalse(copyBtn1.hidden);
    XCTAssertFalse(seo1.hidden);
    XCTAssertFalse(secondaryBtn1.hidden);
    XCTAssertEqualObjects(secondaryBtn1.currentTitle, NSLocalizedString(@"Cancel", @"Seafile"));
    XCTAssertEqualObjects(primaryBtn1.currentTitle, NSLocalizedString(@"Submit", @"Seafile"));
    XCTAssertTrue(copyBtn1.enabled);
    XCTAssertFalse(primaryBtn1.enabled);
    [copyBtn1 sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertEqualObjects(UIPasteboard.generalPasteboard.string, @"https://dev.seafile.com/seahub/wiki/publish/");

    tf1.text = @"   ";
    [tf1 sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertTrue(copyBtn1.enabled);
    XCTAssertFalse(primaryBtn1.enabled);

    tf1.text = @"   my-wiki-01 ";
    [tf1 sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertTrue(copyBtn1.enabled);
    XCTAssertTrue(primaryBtn1.enabled);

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
    XCTAssertEqual([conn requestsWithMethod:@"POST"].count, 0);
    XCTAssertEqual([conn requestsWithMethod:@"DELETE"].count, 0);
}

- (void)testWebFormKeepsFormatRulesStaticAndGatesOnlyOnTrimmedEmptiness
{
    WikiPublishTestConnection *conn = [[WikiPublishTestConnection alloc] initWithAddress:@"https://example.com"];
    id wiki = [self makeWikiWithJSON:@{@"id": @"hints", @"type": @"mine", @"is_published": @NO}];
    UIViewController *vc = [self makePublishVCWithWiki:wiki connection:conn];
    [vc loadViewIfNeeded];
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    UILabel *tip = [vc valueForKey:@"urlTipLabel"];
    UILabel *count = [vc valueForKey:@"characterCountLabel"];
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
        XCTAssertEqualObjects(count.text, ([NSString stringWithFormat:@"%lu / 30", (unsigned long)length]));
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
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    field.text = @"team-wiki";
    [field sendActionsForControlEvents:UIControlEventEditingChanged];
    UISwitch *seo = [vc valueForKey:@"seoSwitch"];
    seo.on = YES;
    [seo sendActionsForControlEvents:UIControlEventValueChanged];
    [[vc valueForKey:@"secondaryButton"] sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == nil; } timeout:3]);
    XCTAssertEqual([conn requestsWithMethod:@"POST"].count, 0);
    XCTAssertEqual([conn requestsWithMethod:@"DELETE"].count, 0);
    UIViewController *reopened = [self makePublishVCWithWiki:wiki connection:conn];
    [reopened loadViewIfNeeded];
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
    UITextField *field = [vc valueForKey:@"suffixTextField"];
    XCTAssertTrue([self waitFor:^BOOL{ return field.isFirstResponder; } timeout:1.5]);
    UIView *card = [vc valueForKey:@"urlCardView"];
    UISwitch *seo = [vc valueForKey:@"seoSwitch"];
    UILabel *seoDescription = [vc valueForKey:@"seoDescriptionLabel"];
    UIButton *primary = [vc valueForKey:@"primaryButton"];
    UIButton *copyButton = [vc valueForKey:@"urlCopyButton"];
    UIButton *viewButton = [vc valueForKey:@"viewButton"];
    UIColor *title = [primary titleColorForState:UIControlStateNormal];
    for (NSNumber *style in @[@(UIUserInterfaceStyleLight), @(UIUserInterfaceStyleDark)]) {
        vc.overrideUserInterfaceStyle = style.integerValue;
        [self spin:0.3];
        UITraitCollection *traits = vc.traitCollection;
        BOOL dark = traits.userInterfaceStyle == UIUserInterfaceStyleDark;
        XCTAssertEqual(traits.userInterfaceStyle, style.integerValue);
        UIColor *accent = [SeafTheme accentOrange];
        XCTAssertEqualObjects(field.tintColor, accent);
        XCTAssertTrue(CGColorEqualToColor(card.layer.borderColor, [accent resolvedColorWithTraitCollection:traits].CGColor));
        XCTAssertEqualObjects(copyButton.configuration.baseForegroundColor, accent);
        XCTAssertEqualObjects(viewButton.configuration.baseForegroundColor, accent);
        XCTAssertEqualObjects(seo.onTintColor, accent);
        XCTAssertEqualObjects(primary.backgroundColor, accent);
        BOOL darkTitle = dark || traits.accessibilityContrast == UIAccessibilityContrastHigh;
        XCTAssertEqualObjects([title resolvedColorWithTraitCollection:traits], darkTitle ? UIColor.blackColor : UIColor.whiteColor);
        XCTAssertEqualObjects([vc.view.backgroundColor resolvedColorWithTraitCollection:traits],
                              [[SeafTheme groupedSurface] resolvedColorWithTraitCollection:traits]);
        XCTAssertEqualObjects(card.backgroundColor, [SeafTheme primarySurface]);
        XCTAssertEqualObjects(seoDescription.textColor, [SeafTheme secondaryText]);
        [self attachView:self.window name:dark ? @"wiki-publish-theme-dark" : @"wiki-publish-theme-light"];
    }
    UITraitCollection *highContrast = [UITraitCollection traitCollectionWithTraitsFromCollections:@[
        [UITraitCollection traitCollectionWithUserInterfaceStyle:UIUserInterfaceStyleLight],
        [UITraitCollection traitCollectionWithAccessibilityContrast:UIAccessibilityContrastHigh]
    ]];
    XCTAssertEqualObjects([title resolvedColorWithTraitCollection:highContrast], UIColor.blackColor);
    field.text = @"";
    [field sendActionsForControlEvents:UIControlEventEditingChanged];
    XCTAssertFalse(primary.enabled);
    XCTAssertEqualObjects(primary.backgroundColor, [SeafTheme fill]);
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
        XCTAssertGreaterThanOrEqual(field.bounds.size.height, 52);
        XCTAssertGreaterThan(scroll.bounds.size.height, 100);
        XCTAssertLessThanOrEqual(scroll.contentSize.width, width + 1, @"Long prefixes must wrap rather than scroll horizontally");
        for (UILabel *label in @[prefix, description]) {
            CGSize fitted = [label sizeThatFits:CGSizeMake(label.bounds.size.width, CGFLOAT_MAX)];
            XCTAssertGreaterThanOrEqual(label.bounds.size.height + 1, fitted.height, @"Multiline copy must not clip");
        }
        CGRect prefixFrame = [prefix convertRect:prefix.bounds toView:vc.view];
        CGRect fieldFrame = [field convertRect:field.bounds toView:vc.view];
        UIView *card = [vc valueForKey:@"urlCardView"];
        CGRect input = [field convertRect:field.bounds toView:card];
        XCTAssertEqualWithAccuracy(CGRectGetMinX(input), 0, 0.5);
        XCTAssertEqualWithAccuracy(CGRectGetMaxY(input), CGRectGetMaxY(card.bounds), 0.5);
        for (NSValue *point in @[[NSValue valueWithCGPoint:CGPointMake(2, CGRectGetMinY(input) + 2)],
                                 [NSValue valueWithCGPoint:CGPointMake(CGRectGetMidX(input), CGRectGetMaxY(input) - 2)]]) {
            UIView *hit = [card hitTest:point.CGPointValue withEvent:nil];
            XCTAssertTrue([hit isDescendantOfView:field], @"Input padding should focus the text field");
        }
        UIButton *copyButton = [vc valueForKey:@"urlCopyButton"];
        CGPoint copyCenter = [copyButton convertPoint:CGPointMake(22, 22) toView:card];
        XCTAssertTrue([[card hitTest:copyCenter withEvent:nil] isDescendantOfView:copyButton]);
        CGRect buttonFrame = [primary convertRect:primary.bounds toView:vc.view];
        XCTAssertLessThanOrEqual(CGRectGetMaxY(prefixFrame), CGRectGetMinY(fieldFrame));
        XCTAssertGreaterThanOrEqual(CGRectGetMinX(fieldFrame), 20);
        XCTAssertLessThanOrEqual(CGRectGetMaxX(fieldFrame), width - 20 + 1);
        XCTAssertGreaterThanOrEqual(CGRectGetMinY(buttonFrame), CGRectGetMaxY(scroll.frame));
        XCTAssertLessThanOrEqual(CGRectGetMaxY(buttonFrame), CGRectGetMaxY(vc.view.bounds));
        if (largeText) XCTAssertGreaterThan(field.font.pointSize, 17);
        [self attachView:vc.view name:[NSString stringWithFormat:@"wiki-publish-%.0f-%@", width, largeText ? @"large-dark" : @"standard"]];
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
    XCTAssertLessThanOrEqual(scroll.contentSize.height, scroll.bounds.size.height + 2, @"Standard text should fit the content detent");
    XCTAssertLessThanOrEqual(scroll.bounds.size.height - scroll.contentSize.height, 8, @"The sheet must not introduce a large empty gap above its action");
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
    __block NSInteger refreshCount = 0;
    [vc setOnPublishStateChanged:^(id w) {
        refreshCount++;
    }];

    [self.hostVC presentViewController:vc animated:NO completion:nil];
    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == vc; } timeout:1.0]);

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
    XCTAssertEqual(refreshCount, 0, @"explicit 4xx should not refresh list");

    // Network timeout (resp == nil) triggers reconciliation refresh while still keeping sheet open
    [primaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    posts = [conn requestsWithMethod:@"POST"];
    XCTAssertEqual(posts.count, 2);
    NSError *timeoutErr = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    posts.lastObject.failure(nil, nil, nil, timeoutErr);
    XCTAssertTrue([self waitFor:^BOOL{ return primaryBtn.enabled; } timeout:3.0]);

    XCTAssertEqual(self.hostVC.presentedViewController, vc);
    XCTAssertEqual(refreshCount, 1);
}

- (void)testUnpublishSendsSingleDeleteDirectlyAndClearsPublishStateOnSuccess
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

    UIButton *secondaryBtn = [vc valueForKey:@"secondaryButton"];
    XCTAssertEqualObjects(secondaryBtn.currentTitle, NSLocalizedString(@"Unpublish", @"Seafile"));
    [secondaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertNil(vc.presentedViewController);
    XCTAssertFalse(secondaryBtn.enabled);
    [secondaryBtn sendActionsForControlEvents:UIControlEventTouchUpInside];
    XCTAssertTrue([wiki isPublished]);
    NSArray<WikiPublishRecordedRequest *> *deletes = [conn requestsWithMethod:@"DELETE"];
    XCTAssertEqual(deletes.count, 1);
    XCTAssertEqualObjects(deletes.firstObject.url, @"/api/v2.1/wiki2/w-del/publish/");
    if (deletes.firstObject.success) deletes.firstObject.success(nil, nil, @{@"success": @YES});
    // A slower refresh started on presentation must not restore the removed link.
    WikiPublishRecordedRequest *refresh = [conn requestsWithMethod:@"GET"].firstObject;
    XCTAssertNotNil(refresh);
    if (refresh.success) refresh.success(nil, nil, @{@"publish_url": @"del-slug", @"enable_server_render": @YES});

    XCTAssertTrue([self waitFor:^BOOL{ return self.hostVC.presentedViewController == nil; } timeout:3.0]);
    XCTAssertEqual(changedWiki, wiki);
    XCTAssertFalse([wiki isPublished]);
    XCTAssertFalse([wiki enableServerRender]);
    XCTAssertNil([wiki publicUrlSuffix]);
}

#pragma mark - Card Badge Tests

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
