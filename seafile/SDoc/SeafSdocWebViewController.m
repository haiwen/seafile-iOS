//  SeafSdocWebViewController.m
//  Seafile

#import "SeafSdocWebViewController.h"
#import "SeafFPIndexer.h"
#import "SeafWebViewBridge.h"
#import "SeafSdocStylePopupViewController.h"
#import "SeafSdocEditorToolbar.h"
#import "SeafAppDelegate.h"
#import "SeafFile.h"
#import "SeafConnection.h"
#import "SDocPageOptionsModel.h"
#import "OutlineItemModel.h"
#import "SeafSDocOutlineSheetViewController.h"
#import "SeafSdocCommentsViewController.h"
#import "SeafSdocService.h"
#import "SeafSdocProfileAssembler.h"
#import "SeafNavLeftItem.h"
#import "SeafSdocProfileSheetViewController.h"
#import "SeafDocsCommentService.h"
#import "SeafImagePickerHelper.h"
#import "SVProgressHUD.h"
#import "Constants.h"
#import "Debug.h"
#import "SeafNavigationBarStyler.h"
#import "SeafLoadingView.h"
#import <AVFoundation/AVFoundation.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <string.h>
#import <objc/runtime.h>

typedef void (^SeafJSCallback)(NSString * _Nullable data);

#pragma mark - Rail-aware bottom sheet

/// Bottom sheet that stays inside the horizontal safe area. In compact width a system page
/// sheet always spans the window, which on iPhone Duo covers the system rail; this keeps the
/// same dimming, grabber, tap-outside and swipe-down dismissal while leaving the rail clear.
@interface SeafRailSheetPresentationController : UIPresentationController <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *dimmingView;
@property (nonatomic, strong) UIView *grabberView;
@property (nonatomic, strong) UIPanGestureRecognizer *dismissPan;
@end

@implementation SeafRailSheetPresentationController

static const CGFloat kSeafRailSheetMargin = 8.0;
static const CGFloat kSeafRailSheetCornerRadius = 32.0;

- (CGRect)frameOfPresentedViewInContainerView
{
    UIView *container = self.containerView;
    if (!container) return CGRectZero;
    CGRect bounds = container.bounds;
    UIEdgeInsets safe = container.safeAreaInsets;
    CGFloat x = safe.left + kSeafRailSheetMargin;
    CGFloat width = CGRectGetWidth(bounds) - safe.left - safe.right - 2 * kSeafRailSheetMargin;
    CGFloat bottomGap = MAX(kSeafRailSheetMargin, safe.bottom);
    CGFloat maxHeight = CGRectGetHeight(bounds) - safe.top - bottomGap - kSeafRailSheetMargin;
    CGFloat height = MIN(maxHeight, MAX(240.0, round(CGRectGetHeight(bounds) * 0.55)));
    return CGRectMake(x, CGRectGetHeight(bounds) - bottomGap - height, MAX(0, width), height);
}

- (void)presentationTransitionWillBegin
{
    UIView *container = self.containerView;
    self.dimmingView = [[UIView alloc] initWithFrame:container.bounds];
    self.dimmingView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.2];
    self.dimmingView.alpha = 0;
    [self.dimmingView addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissSheet)]];
    [container insertSubview:self.dimmingView atIndex:0];

    UIView *sheet = self.presentedView;
    sheet.layer.cornerRadius = kSeafRailSheetCornerRadius;
    sheet.layer.cornerCurve = kCACornerCurveContinuous;
    sheet.clipsToBounds = YES;

    self.grabberView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 36, 5)];
    self.grabberView.backgroundColor = [UIColor tertiaryLabelColor];
    self.grabberView.layer.cornerRadius = 2.5;
    self.grabberView.userInteractionEnabled = NO;
    [sheet addSubview:self.grabberView];

    self.dismissPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDismissPan:)];
    self.dismissPan.delegate = self;
    [sheet addGestureRecognizer:self.dismissPan];

    [self.presentedViewController.transitionCoordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        self.dimmingView.alpha = 1;
    } completion:nil];
}

- (void)dismissalTransitionWillBegin
{
    [self.presentedViewController.transitionCoordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        self.dimmingView.alpha = 0;
    } completion:nil];
}

- (void)containerViewWillLayoutSubviews
{
    [super containerViewWillLayoutSubviews];
    self.dimmingView.frame = self.containerView.bounds;
    self.presentedView.frame = [self frameOfPresentedViewInContainerView];
}

- (void)containerViewDidLayoutSubviews
{
    [super containerViewDidLayoutSubviews];
    UIView *sheet = self.presentedView;
    self.grabberView.center = CGPointMake(CGRectGetMidX(sheet.bounds), 8.5);
    [sheet bringSubviewToFront:self.grabberView];
}

- (void)dismissSheet
{
    [self.presentedViewController dismissViewControllerAnimated:YES completion:nil];
}

/// Begin only for downward drags, and inside a scroll view only once it is scrolled to the top.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer
{
    if (gestureRecognizer != self.dismissPan) return YES;
    CGPoint velocity = [self.dismissPan velocityInView:self.presentedView];
    if (velocity.y <= 0 || fabs(velocity.y) < fabs(velocity.x)) return NO;
    UIView *hit = [self.presentedView hitTest:[self.dismissPan locationInView:self.presentedView] withEvent:nil];
    for (UIView *v = hit; v && v != self.presentedView; v = v.superview) {
        if ([v isKindOfClass:UIScrollView.class]) {
            UIScrollView *scroll = (UIScrollView *)v;
            return scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 0.5;
        }
    }
    return YES;
}

- (void)handleDismissPan:(UIPanGestureRecognizer *)pan
{
    UIView *sheet = self.presentedView;
    CGFloat dy = MAX(0, [pan translationInView:sheet.superview].y);
    switch (pan.state) {
        case UIGestureRecognizerStateChanged:
            sheet.transform = CGAffineTransformMakeTranslation(0, dy);
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGFloat velocity = [pan velocityInView:sheet.superview].y;
            if (pan.state == UIGestureRecognizerStateEnded
                && (dy > CGRectGetHeight(sheet.bounds) * 0.25 || velocity > 800)) {
                [self dismissSheet];
            } else {
                [UIView animateWithDuration:0.25 animations:^{ sheet.transform = CGAffineTransformIdentity; }];
            }
            break;
        }
        default:
            break;
    }
}

@end

@interface SeafRailSheetTransitioningDelegate : NSObject <UIViewControllerTransitioningDelegate>
@end

@implementation SeafRailSheetTransitioningDelegate

- (UIPresentationController *)presentationControllerForPresentedViewController:(UIViewController *)presented
                                                      presentingViewController:(UIViewController *)presenting
                                                          sourceViewController:(UIViewController *)source
{
    return [[SeafRailSheetPresentationController alloc] initWithPresentedViewController:presented
                                                               presentingViewController:presenting];
}

@end

@interface SeafSdocWebViewController () <SeafSdocStylePopupDelegate, SeafSdocEditorToolbarDelegate,
    UINavigationControllerDelegate, UIImagePickerControllerDelegate,
    UIDocumentPickerDelegate, SeafImagePickerHelperDelegate>

@property (nonatomic, strong) WKWebView *webView;
// Re-routes of a login redirect through mobile-login (see -shouldRerouteToMobileLogin).
@property (nonatomic, assign) NSUInteger mobileLoginReroutes;
@property (nonatomic, strong) NSDate *mobileLoginRerouteWindowStart;
@property (nonatomic, strong) UIBarButtonItem *editItem;
@property (nonatomic, assign) BOOL nextEditMode; // YES -> edit
@property (nonatomic, strong) NSTimer *timeoutTimer;
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, strong) SDocPageOptionsModel *pageOptions;
@property (nonatomic, strong) NSArray *outlineOriginArray; // original JSON array for precise callback
@property (nonatomic, strong) NSMutableArray<SeafJSCallback> *callbackQueue;

// Preview Bottom Bar
@property (nonatomic, strong) UIView *bottomBar;
@property (nonatomic, strong) UIView *bottomDivider;
@property (nonatomic, strong) UIButton *btnOutline;
@property (nonatomic, strong) UIButton *btnProfile;
@property (nonatomic, strong) UIButton *btnComment;
@property (nonatomic, strong) UIStackView *bottomStack;
@property (nonatomic, strong) NSLayoutConstraint *bottomBarHeightConstraint;

// Editor Toolbar
@property (nonatomic, strong) SeafSdocEditorToolbar *editorToolbar;
@property (nonatomic, strong) NSLayoutConstraint *editorBarBottomConstraint;


@property (nonatomic, strong) SeafWeakScriptMessageHandler *weakBridgeHandler;
@property (nonatomic, strong) NSLayoutConstraint *webViewBottomConstraint;

@property (nonatomic, assign) BOOL isEditing;
@property (nonatomic, assign) CGFloat keyboardVisibleHeight;

@property (nonatomic, strong) SeafNavLeftItem *navLeftItem;

@property (nonatomic, copy) NSString *currentStyleType; // Current paragraph style type

// Insert-image (sdoc local image) state
@property (nonatomic, strong) SeafDocsCommentService *imageService;
@property (nonatomic, assign) BOOL isUploadingImages;
@property (nonatomic, assign) BOOL isPreparingImages;
/// Nesting count so overlapping picker batches keep the preparing state alive.
@property (nonatomic, assign) NSUInteger preparingImagesCount;
/// Items waiting while an upload is already in flight (avoids silent drop).
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pendingUploadImageItems;
@property (nonatomic, strong) SeafImagePickerHelper *imagePickerHelper;
/// Toolbar button used to anchor ActionSheet / PHPicker / DocumentPicker on iPad.
@property (nonatomic, weak) UIView *insertImageAnchor;

// Native loading overlay shown while WKWebView loads the SDoc page
@property (nonatomic, strong) SeafLoadingView *loadingView;

@end

@implementation SeafSdocWebViewController

- (instancetype)initWithFile:(SeafFile *)file fileName:(NSString *)fileName
{
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _file = file;
        _fileName = fileName;
        [[SeafFPIndexer shared] noteFileOpened:file];   // Files app Recents / search
        _nextEditMode = YES;
        _isEditing = NO;
        _keyboardVisibleHeight = 0;
    }
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    [self setupAppearance];
    [self configureNavigationItems];
    [self configureEditButton];
    [self setupWebView];
    [self setupBottomToolbar];
    [self setupEditorToolbar];
    [self showNativeLoadingView];
    [self setupUserAgentAndLoad];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    // Observe keyboard frame changes; used to adjust WebView bottom in editing mode
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onKeyboardWillChangeFrame:)
                                                 name:UIKeyboardWillChangeFrameNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onKeyboardWillHide:)
                                                 name:UIKeyboardWillHideNotification
                                               object:nil];
}

- (void)setupAppearance
{
    self.hidesBottomBarWhenPushed = YES;
    self.edgesForExtendedLayout = UIRectEdgeNone;
    self.view.backgroundColor = [SeafTheme primarySurface];
}

- (void)configureNavigationItems
{
    self.navigationItem.title = self.fileName ?: self.file.name ?: @"";
    self.navLeftItem = [SeafNavLeftItem titleViewWithTitle:self.navigationItem.title];
    self.navigationItem.titleView = self.navLeftItem;
    self.navigationItem.leftBarButtonItem = [SeafNavigationBarStyler createBackButtonWithTarget:self
                                                                                      action:@selector(onTapBack) color:nil];

    // Tint color
    [SeafNavigationBarStyler applyStandardAppearanceToNavigationController:self.navigationController];
    self.navigationController.navigationBar.tintColor = BAR_COLOR;
}

- (void)configureEditButton
{
    self.editItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"pencil.line"]
                                                  style:UIBarButtonItemStylePlain target:self action:@selector(onToggleEdit)];
    self.editItem.title = NSLocalizedString(@"Edit", nil);
    self.editItem.accessibilityLabel = self.editItem.title;
    self.editItem.accessibilityIdentifier = @"sdoc_edit_button";
    self.editItem.tintColor = [UIColor systemBlueColor];
    self.editItem.enabled = NO;
    self.navigationItem.rightBarButtonItems = @[self.editItem];
}

- (void)setupWebView
{
    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    // Respect the page's focus-zoom limit while retaining user pinch-to-zoom.
    // Otherwise WebKit enlarges the editor's small text when the keyboard opens,
    // shifting the document horizontally inside the safe-area-sized web view.
    config.ignoresViewportScaleLimits = YES;
    WKUserContentController *uc = [[WKUserContentController alloc] init];
    NSString *viewportScript = @"(() => {"
        "let viewport = document.querySelector('meta[name=viewport]');"
        "if (!viewport) {"
            "viewport = document.createElement('meta');"
            "viewport.name = 'viewport';"
            "viewport.content = 'width=device-width, initial-scale=1';"
            "document.head.appendChild(viewport);"
        "}"
        "const values = viewport.content.split(/[,;]/).filter(value => !/^\\s*maximum-scale\\s*=/i.test(value));"
        "values.push('maximum-scale=1');"
        "viewport.content = values.join(', ');"
    "})();";
    [uc addUserScript:[[WKUserScript alloc] initWithSource:viewportScript
                                           injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                        forMainFrameOnly:YES]];
    self.weakBridgeHandler = [uc seaf_addBridgeMessageHandlerWithTarget:self];
    [uc seaf_injectBridgeScripts];
    config.userContentController = uc;

    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:config];
    self.webView.accessibilityIdentifier = @"sdoc_content";
    self.webView.navigationDelegate = self;
    self.webView.backgroundColor = [SeafTheme primarySurface];
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:self.webView];

    NSLayoutYAxisAnchor *topAnchor = nil;
    topAnchor = self.view.safeAreaLayoutGuide.topAnchor;
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [self.webView.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
        [self.webView.topAnchor constraintEqualToAnchor:topAnchor]
    ]];
    // By default the WebView bottom follows the safe area bottom to avoid being covered by the home indicator
    [self updateWebViewBottomConstraintWithAnchor:[self contentBottomAnchor] constant:0];
    if (self.webViewBottomConstraint) {
        [constraints addObject:self.webViewBottomConstraint];
    }
    [NSLayoutConstraint activateConstraints:constraints];

    self.callbackQueue = [NSMutableArray array];
}



- (void)updateWebViewBottomConstraintWithAnchor:(NSLayoutYAxisAnchor *)anchor constant:(CGFloat)constant
{
    if (!self.webView) return;
    if (self.webViewBottomConstraint) {
        self.webViewBottomConstraint.active = NO;
    }
    self.webViewBottomConstraint = [self.webView.bottomAnchor constraintEqualToAnchor:anchor constant:constant];
    self.webViewBottomConstraint.active = YES;
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    [self stopEditTimeout];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardWillChangeFrameNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIKeyboardWillHideNotification object:nil];
}

- (void)onTapBack
{
    if (self.navigationController && self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

#pragma mark - Bottom Toolbar (Visual)

- (UIButton *)makeBottomIconButtonWithImage:(UIImage *)image
{
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.tintColor = [SeafTheme galleryOperationText];
    [btn setImage:image forState:UIControlStateNormal];
    btn.contentEdgeInsets = UIEdgeInsetsZero;
    btn.imageEdgeInsets = UIEdgeInsetsZero;
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    btn.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    return btn;
}

- (UIImage *)symbolImageNamed:(NSString *)name fallback:(UIImage *)fallback
{
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightRegular];
    UIImage *img = [UIImage systemImageNamed:name withConfiguration:cfg];
    if (img) return img;
    return fallback;
}

- (void)setupBottomToolbar
{
    if (self.bottomBar) return;

    UIView *bar = [[UIView alloc] initWithFrame:CGRectZero];
    bar.backgroundColor = [SeafTheme primarySurface];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:bar];
    self.bottomBar = bar;
    bar.accessibilityIdentifier = @"sdoc_reading_toolbar";
    // Top divider inside bar
    UIView *divider = [[UIView alloc] initWithFrame:CGRectZero];
    divider.backgroundColor = [SeafTheme separator];
    divider.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:divider];
    self.bottomDivider = divider;

    // Build buttons via config array
    UIImage *outlineImg = [[UIImage imageNamed:@"outline"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    UIImage *infoImg = [[UIImage imageNamed:@"attribute"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    UIImage *commentImg = [[UIImage imageNamed:@"comment"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];

    NSArray<NSDictionary *> *items = @[
        @{ @"img": outlineImg ?: [NSNull null], @"sel": NSStringFromSelector(@selector(onBottomOutlineTapped)) },
        @{ @"img": infoImg ?: [NSNull null],    @"sel": NSStringFromSelector(@selector(onBottomProfileTapped)) },
        @{ @"img": commentImg ?: [NSNull null], @"sel": NSStringFromSelector(@selector(onBottomCommentTapped)) }
    ];

    NSMutableArray<UIButton *> *buttons = [NSMutableArray arrayWithCapacity:items.count];
    for (NSDictionary *it in items) {
        UIImage *img = ([it[@"img"] isKindOfClass:[UIImage class]] ? it[@"img"] : nil);
        UIButton *btn = [self makeBottomIconButtonWithImage:img];
        SEL action = NSSelectorFromString(it[@"sel"] ?: @"");
        if (action) {
            [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
        }
        [buttons addObject:btn];
    }
    self.btnOutline = buttons.count > 0 ? buttons[0] : nil;
    self.btnProfile = buttons.count > 1 ? buttons[1] : nil;
    self.btnProfile.accessibilityIdentifier = @"sdoc_profile_toolbar_button";
    self.btnComment = buttons.count > 2 ? buttons[2] : nil;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:buttons];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:stack];
    self.bottomStack = stack;

    CGFloat dividerHeight = SEAF_SEPARATOR_HEIGHT_IN(self);
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray array];
    [constraints addObjectsFromArray:@[
        [bar.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [bar.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
        [bar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [divider.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
        [divider.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
        [divider.topAnchor constraintEqualToAnchor:bar.topAnchor],
        [divider.heightAnchor constraintEqualToConstant:dividerHeight],
        [stack.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:divider.bottomAnchor]
    ]];
    [constraints addObject:[stack.heightAnchor constraintEqualToConstant:36.0]];
    self.bottomBarHeightConstraint = [bar.heightAnchor constraintEqualToConstant:36.0 + [self currentSafeAreaBottomInset]];
    [constraints addObject:self.bottomBarHeightConstraint];
    [NSLayoutConstraint activateConstraints:constraints];

    [self updateWebViewBottomConstraintWithAnchor:bar.topAnchor constant:0];
    [self refreshBottomBarHeight];
}

#pragma mark - Editor Toolbar

- (void)setupEditorToolbar
{
    if (self.editorToolbar) return;
    
    self.editorToolbar = [[SeafSdocEditorToolbar alloc] initWithFrame:CGRectZero];
    self.editorToolbar.accessibilityIdentifier = @"sdoc_editor_toolbar";
    self.editorToolbar.delegate = self;
    self.editorToolbar.translatesAutoresizingMaskIntoConstraints = NO;
    self.editorToolbar.hidden = YES;
    [self.view addSubview:self.editorToolbar];
    
    CGFloat height = 40.0;
    NSLayoutConstraint *bottomC = [self.editorToolbar.bottomAnchor constraintEqualToAnchor:[self contentBottomAnchor]];
    self.editorBarBottomConstraint = bottomC;
    
    [NSLayoutConstraint activateConstraints:@[
        [self.editorToolbar.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor],
        [self.editorToolbar.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor],
        bottomC,
        [self.editorToolbar.heightAnchor constraintEqualToConstant:height]
    ]];
}

#pragma mark - Editor Actions

- (void)triggerJsSdocEditorMenu:(NSString *)type
{
    [self triggerJsSdocEditorMenuWithType:type images:nil];
}

// Mirrors Android's TextTypeModel{type, images}. When `images` is non-empty and `type`
// is "local_image" we normalize it to the JS-side "local-image" key.
- (void)triggerJsSdocEditorMenuWithType:(NSString *)type images:(NSArray<NSDictionary *> * _Nullable)images
{
    NSString *normalizedType = type ?: @"";
    if ([normalizedType isEqualToString:@"local_image"]) {
        normalizedType = @"local-image";
    }
    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[@"type"] = normalizedType;
    if (images.count > 0) {
        payload[@"images"] = images;
    }
    [self callJsFunction:@"sdoc.toolbar.menu.trigger" payload:payload completion:^(NSString * _Nullable data) {
        [self updateUndoRedoState];
    }];
}

#pragma mark - SeafSdocEditorToolbarDelegate

- (void)editorToolbarDidTapUndo { [self triggerJsSdocEditorMenu:@"undo"]; }
- (void)editorToolbarDidTapRedo { [self triggerJsSdocEditorMenu:@"redo"]; }
- (void)editorToolbarDidTapUnorderedList { [self triggerJsSdocEditorMenu:@"unordered_list"]; }
- (void)editorToolbarDidTapOrderedList { [self triggerJsSdocEditorMenu:@"ordered_list"]; }
- (void)editorToolbarDidTapCheckList { [self triggerJsSdocEditorMenu:@"check_list_item"]; }
- (void)editorToolbarDidTapKeyboard { [self.view endEditing:YES]; }

- (void)editorToolbarDidTapInsertImage:(UIButton *)sender
{
    // Debounce: while a previous batch is preparing or uploading, ignore extra taps.
    if (self.isUploadingImages || self.isPreparingImages) return;
    [self readPageOptionsEnsuringWithCompletion:^(BOOL ok) {
        if (!ok) {
            [self showToast:NSLocalizedString(@"Server error, please refresh", nil)];
            return;
        }
        [self presentInsertImageActionSheetFromAnchor:sender];
    }];
}

#pragma mark - Insert Image (sdoc local-image)

- (SeafDocsCommentService *)imageService
{
    if (!_imageService) {
        SeafConnection *conn = self.file ? self.file.connection : nil;
        _imageService = [[SeafDocsCommentService alloc] initWithConnection:conn];
    }
    return _imageService;
}

- (void)presentInsertImageActionSheetFromAnchor:(UIView *)anchor
{
    [self.view endEditing:YES];
    self.insertImageAnchor = anchor;

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:nil
                          message:nil
                    preferredStyle:UIAlertControllerStyleActionSheet];

    if ([UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) {
        [sheet addAction:[UIAlertAction
            actionWithTitle:NSLocalizedString(@"Take Photo", nil)
                       style:UIAlertActionStyleDefault
                     handler:^(UIAlertAction * _Nonnull action) {
            [self requestCameraThenPresent];
        }]];
    }

    [sheet addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"Photo Library", nil)
                   style:UIAlertActionStyleDefault
                 handler:^(UIAlertAction * _Nonnull action) {
        [self presentPhotoLibraryPicker];
    }]];

    [sheet addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"From Files", nil)
                   style:UIAlertActionStyleDefault
                 handler:^(UIAlertAction * _Nonnull action) {
        [self presentDocumentPicker];
    }]];

    [sheet addAction:[UIAlertAction
        actionWithTitle:NSLocalizedString(@"Cancel", nil)
                   style:UIAlertActionStyleCancel
                 handler:nil]];

    // iPad popover anchoring
    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop && anchor) {
        pop.sourceView = anchor;
        pop.sourceRect = anchor.bounds;
        pop.permittedArrowDirections = UIPopoverArrowDirectionDown | UIPopoverArrowDirectionUp;
    }

    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)requestCameraThenPresent
{
    AVAuthorizationStatus st = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (st == AVAuthorizationStatusAuthorized) {
        [self presentCameraPicker];
    } else if (st == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) {
                    [self presentCameraPicker];
                } else {
                    [self showOpenSettingsAlertWithMessage:NSLocalizedString(@"Camera permission is required.", nil)];
                }
            });
        }];
    } else {
        [self showOpenSettingsAlertWithMessage:NSLocalizedString(@"Camera permission is required.", nil)];
    }
}

- (void)presentCameraPicker
{
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeCamera]) return;
    UIImagePickerController *picker = [UIImagePickerController new];
    picker.sourceType = UIImagePickerControllerSourceTypeCamera;
    picker.mediaTypes = @[UTTypeImage.identifier];
    picker.delegate = self;
    picker.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)presentPhotoLibraryPicker
{
    if (!_imagePickerHelper) {
        _imagePickerHelper = [[SeafImagePickerHelper alloc] init];
        _imagePickerHelper.delegate = self;
        _imagePickerHelper.allowsMultipleSelection = YES;
        _imagePickerHelper.mediaType = SeafImagePickerMediaTypeImage;
        _imagePickerHelper.maximumNumberOfSelection = 20;
    }
    [_imagePickerHelper presentFromViewController:self
                                   barButtonItem:nil
                                      sourceView:self.insertImageAnchor];
}

- (void)presentDocumentPicker
{
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeImage] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    if (IsIpad()) {
        picker.modalPresentationStyle = UIModalPresentationPopover;
        UIView *anchor = self.insertImageAnchor ?: self.view;
        picker.popoverPresentationController.sourceView = anchor;
        picker.popoverPresentationController.sourceRect = anchor.bounds;
        picker.popoverPresentationController.permittedArrowDirections =
            UIPopoverArrowDirectionDown | UIPopoverArrowDirectionUp;
    }
    [self presentViewController:picker animated:YES completion:nil];
}

#pragma mark - SeafImagePickerHelperDelegate

static dispatch_queue_t SeafSdocImageProcessingQueue(void)
{
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.seafile.sdoc.image-processing", DISPATCH_QUEUE_CONCURRENT);
    });
    return queue;
}

/// Decoding a 12MP HEIC costs ~48MB of bitmap, so cap how many run at once to
/// keep the peak footprint bounded when a full batch is picked.
static dispatch_semaphore_t SeafSdocImageProcessingLimiter(void)
{
    static dispatch_semaphore_t limiter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        limiter = dispatch_semaphore_create(2);
    });
    return limiter;
}

- (void)updateInsertImageButtonEnabled
{
    BOOL enabled = !self.isUploadingImages && !self.isPreparingImages;
    [self.editorToolbar setInsertImageEnabled:enabled];
}

- (void)beginPreparingImages
{
    self.preparingImagesCount += 1;
    if (self.preparingImagesCount == 1) {
        self.isPreparingImages = YES;
        [self updateInsertImageButtonEnabled];
        [SVProgressHUD showWithStatus:NSLocalizedString(@"Preparing files …", @"Seafile")];
    }
}

- (void)endPreparingImages
{
    if (self.preparingImagesCount > 0) {
        self.preparingImagesCount -= 1;
    }
    if (self.preparingImagesCount == 0) {
        self.isPreparingImages = NO;
        [self updateInsertImageButtonEnabled];
        [SVProgressHUD dismiss];
    }
}

/// Build one upload item from on-disk file URL. Intended for background queues.
- (NSDictionary *)imageItemFromFileURL:(NSURL *)url fileOrder:(NSUInteger)fileOrder
{
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (data.length == 0) return nil;

    NSString *fileName = url.lastPathComponent ?: [NSString stringWithFormat:@"IMG_%@.jpg", [[NSUUID UUID] UUIDString]];
    NSString *mime = [self mimeTypeForURL:url] ?: @"image/jpeg";
    NSData *payload = data;
    if ([self isHEICMime:mime]
        || [fileName.pathExtension.lowercaseString hasPrefix:@"heic"]
        || [fileName.pathExtension.lowercaseString hasPrefix:@"heif"]) {
        UIImage *img = [UIImage imageWithData:data];
        NSData *jpeg = img ? UIImageJPEGRepresentation(img, 0.92) : nil;
        if (jpeg.length > 0) {
            payload = jpeg;
            mime = @"image/jpeg";
            fileName = [[fileName stringByDeletingPathExtension] stringByAppendingPathExtension:@"jpg"];
        }
    }
    return @{ @"_fileOrder": @(fileOrder),
              @"data": payload,
              @"fileName": fileName,
              @"mime": mime };
}

/// Build one upload item from PHAsset image bytes. Intended for background queues.
- (NSDictionary *)imageItemFromImageData:(NSData *)imageData
                                 dataUTI:(NSString *)dataUTI
                                   asset:(PHAsset *)asset
                                   index:(NSUInteger)idx
{
    if (!imageData || imageData.length == 0) return nil;

    NSData *data = imageData;
    NSString *mime = @"image/jpeg";
    NSString *fileName = nil;

    NSArray<PHAssetResource *> *resources = [PHAssetResource assetResourcesForAsset:asset];
    for (PHAssetResource *res in resources) {
        if (res.type == PHAssetResourceTypePhoto) {
            fileName = [Utils filenameForAssetResource:res];
            break;
        }
    }
    if (!fileName) {
        fileName = [NSString stringWithFormat:@"IMG_%@.jpg", [[NSUUID UUID] UUIDString]];
    }

    NSString *ext = fileName.pathExtension.lowercaseString;
    BOOL isHEIC = [ext isEqualToString:@"heic"] || [ext isEqualToString:@"heif"]
               || [dataUTI isEqualToString:@"public.heic"] || [dataUTI isEqualToString:@"public.heif"];
    if (isHEIC) {
        UIImage *img = [UIImage imageWithData:data];
        NSData *jpeg = img ? UIImageJPEGRepresentation(img, 0.92) : nil;
        if (jpeg.length > 0) {
            data = jpeg;
            mime = @"image/jpeg";
            fileName = [[fileName stringByDeletingPathExtension] stringByAppendingPathExtension:@"jpg"];
        }
    } else if ([ext isEqualToString:@"png"]) {
        mime = @"image/png";
    } else if ([ext isEqualToString:@"webp"]) {
        mime = @"image/webp";
    } else if ([ext isEqualToString:@"gif"]) {
        mime = @"image/gif";
    } else {
        mime = @"image/jpeg";
    }

    return @{ @"_order": @(idx),
              @"data": data,
              @"fileName": fileName,
              @"mime": mime };
}

- (NSArray<NSDictionary *> *)mergedUploadItemsFromCollectedItems:(NSArray<NSDictionary *> *)collectedItems
{
    if (collectedItems.count == 0) return @[];

    NSMutableArray<NSDictionary *> *assetItems = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *fileItems = [NSMutableArray array];
    for (NSDictionary *item in collectedItems) {
        if (item[@"_order"] != nil) {
            [assetItems addObject:item];
        } else if (item[@"_fileOrder"] != nil) {
            [fileItems addObject:item];
        }
    }

    NSArray *sortedAssets = [assetItems sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"_order"] compare:b[@"_order"]];
    }];
    NSArray *sortedFiles = [fileItems sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"_fileOrder"] compare:b[@"_fileOrder"]];
    }];

    NSMutableArray<NSDictionary *> *merged = [NSMutableArray arrayWithCapacity:sortedAssets.count + sortedFiles.count];
    for (NSDictionary *item in sortedAssets) {
        NSMutableDictionary *clean = [item mutableCopy];
        [clean removeObjectForKey:@"_order"];
        [merged addObject:clean.copy];
    }
    for (NSDictionary *item in sortedFiles) {
        NSMutableDictionary *clean = [item mutableCopy];
        [clean removeObjectForKey:@"_fileOrder"];
        [merged addObject:clean.copy];
    }
    return merged.copy;
}

- (void)processPickedImageAssets:(NSArray<PHAsset *> *)assets
                        fileURLs:(NSArray<NSURL *> *)fileURLs
{
    if (assets.count == 0 && fileURLs.count == 0) return;

    [self beginPreparingImages];

    __weak typeof(self) weakSelf = self;
    NSMutableArray<NSDictionary *> *collectedItems = [NSMutableArray array];
    NSObject *lock = [NSObject new];
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t processingQueue = SeafSdocImageProcessingQueue();
    dispatch_semaphore_t limiter = SeafSdocImageProcessingLimiter();

    NSUInteger fileOrder = 0;
    for (NSURL *url in fileURLs) {
        NSUInteger idx = fileOrder++;
        dispatch_group_enter(group);
        dispatch_async(processingQueue, ^{
            dispatch_semaphore_wait(limiter, DISPATCH_TIME_FOREVER);
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                dispatch_semaphore_signal(limiter);
                dispatch_group_leave(group);
                return;
            }
            @autoreleasepool {
                NSDictionary *item = [strongSelf imageItemFromFileURL:url fileOrder:idx];
                if (item) {
                    @synchronized (lock) {
                        [collectedItems addObject:item];
                    }
                }
            }
            dispatch_semaphore_signal(limiter);
            dispatch_group_leave(group);
        });
    }

    PHImageRequestOptions *opts = [PHImageRequestOptions new];
    opts.networkAccessAllowed = YES;
    opts.version = PHImageRequestOptionsVersionCurrent;

    NSUInteger assetOrder = 0;
    for (PHAsset *asset in assets) {
        NSUInteger idx = assetOrder++;
        dispatch_group_enter(group);
        [[PHImageManager defaultManager] requestImageDataAndOrientationForAsset:asset
                                                                        options:opts
                                                                  resultHandler:^(NSData * _Nullable imageData,
                                                                                  NSString * _Nullable dataUTI,
                                                                                  CGImagePropertyOrientation __unused orientation,
                                                                                  NSDictionary * _Nullable info) {
            if (!imageData || imageData.length == 0) {
                dispatch_group_leave(group);
                return;
            }
            dispatch_async(processingQueue, ^{
                dispatch_semaphore_wait(limiter, DISPATCH_TIME_FOREVER);
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) {
                    dispatch_semaphore_signal(limiter);
                    dispatch_group_leave(group);
                    return;
                }
                @autoreleasepool {
                    NSDictionary *item = [strongSelf imageItemFromImageData:imageData
                                                                    dataUTI:dataUTI
                                                                      asset:asset
                                                                      index:idx];
                    if (item) {
                        @synchronized (lock) {
                            [collectedItems addObject:item];
                        }
                    }
                }
                dispatch_semaphore_signal(limiter);
                dispatch_group_leave(group);
            });
        }];
    }

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        [strongSelf endPreparingImages];

        NSArray *merged = [strongSelf mergedUploadItemsFromCollectedItems:collectedItems.copy];
        if (merged.count == 0) {
            [strongSelf showToast:NSLocalizedString(@"Failed to read image", @"Seafile")];
            return;
        }
        [strongSelf uploadAndInsertImagesWithItems:merged];
    });
}

- (void)processDocumentPickerImageURLs:(NSArray<NSURL *> *)urls
{
    if (urls.count == 0) return;

    [self beginPreparingImages];

    __weak typeof(self) weakSelf = self;
    NSMutableArray<NSDictionary *> *collectedItems = [NSMutableArray array];
    NSObject *lock = [NSObject new];
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t processingQueue = SeafSdocImageProcessingQueue();
    dispatch_semaphore_t limiter = SeafSdocImageProcessingLimiter();

    NSUInteger fileOrder = 0;
    for (NSURL *url in urls) {
        NSUInteger idx = fileOrder++;
        dispatch_group_enter(group);
        dispatch_async(processingQueue, ^{
            dispatch_semaphore_wait(limiter, DISPATCH_TIME_FOREVER);
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                dispatch_semaphore_signal(limiter);
                dispatch_group_leave(group);
                return;
            }
            @autoreleasepool {
                BOOL secured = [url startAccessingSecurityScopedResource];
                NSDictionary *item = [strongSelf imageItemFromFileURL:url fileOrder:idx];
                if (secured) {
                    [url stopAccessingSecurityScopedResource];
                }
                if (item) {
                    @synchronized (lock) {
                        [collectedItems addObject:item];
                    }
                }
            }
            dispatch_semaphore_signal(limiter);
            dispatch_group_leave(group);
        });
    }

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        [strongSelf endPreparingImages];

        NSArray *merged = [strongSelf mergedUploadItemsFromCollectedItems:collectedItems.copy];
        if (merged.count == 0) {
            [strongSelf showToast:NSLocalizedString(@"Failed to read image", @"Seafile")];
            return;
        }
        [strongSelf uploadAndInsertImagesWithItems:merged];
    });
}

- (void)imagePickerHelper:(SeafImagePickerHelper *)helper
    didFinishPickingAssets:(NSArray<PHAsset *> *)assets
                  fileURLs:(NSArray<NSURL *> *)fileURLs
{
    [self processPickedImageAssets:assets fileURLs:fileURLs];
}

- (void)imagePickerHelper:(SeafImagePickerHelper *)helper didFailWithMessage:(NSString *)message
{
    [self showToast:message.length ? message : NSLocalizedString(@"Failed to load selected photos", @"Seafile")];
}

#pragma mark - Camera picker delegates (UIImagePickerController)

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey,id> *)info
{
    [picker dismissViewControllerAnimated:YES completion:nil];
    UIImage *image = info[UIImagePickerControllerOriginalImage];
    NSURL *url = info[UIImagePickerControllerImageURL];
    if (!image) {
        [self showToast:NSLocalizedString(@"Failed to read image", nil)];
        return;
    }
    NSData *data = UIImageJPEGRepresentation(image, 0.92);
    if (data.length == 0) {
        [self showToast:NSLocalizedString(@"Failed to read image", nil)];
        return;
    }
    NSString *fileName = url.lastPathComponent ?: [NSString stringWithFormat:@"IMG_%@.jpg", [[NSUUID UUID] UUIDString]];
    [self uploadAndInsertImagesWithItems:@[ @{ @"data": data, @"fileName": fileName, @"mime": @"image/jpeg" } ]];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker
{
    [picker dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - Document picker delegates

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    [self processDocumentPickerImageURLs:urls];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller
{
}

- (NSString *)mimeTypeForURL:(NSURL *)url
{
    NSString *ext = url.pathExtension.lowercaseString ?: @"";
    if (ext.length == 0) return nil;
    NSDictionary *map = @{ @"jpg": @"image/jpeg", @"jpeg": @"image/jpeg",
                           @"png": @"image/png", @"webp": @"image/webp",
                           @"gif": @"image/gif", @"bmp": @"image/bmp",
                           @"heic": @"image/heic", @"heif": @"image/heif",
                           @"tiff": @"image/tiff", @"tif": @"image/tiff" };
    return map[ext];
}

- (BOOL)isHEICMime:(NSString *)mime
{
    return [mime caseInsensitiveCompare:@"image/heic"] == NSOrderedSame
        || [mime caseInsensitiveCompare:@"image/heif"] == NSOrderedSame;
}

#pragma mark - Upload + insert pipeline

- (void)uploadAndInsertImagesWithItems:(NSArray<NSDictionary *> *)items
{
    if (items.count == 0) return;
    if (self.isUploadingImages) {
        if (!self.pendingUploadImageItems) {
            self.pendingUploadImageItems = [NSMutableArray array];
        }
        [self.pendingUploadImageItems addObjectsFromArray:items];
        return;
    }
    if (!self.pageOptions || ![self.pageOptions canUse]) {
        [self showToast:NSLocalizedString(@"Server error, please refresh", nil)];
        return;
    }

    self.isUploadingImages = YES;
    [self updateInsertImageButtonEnabled];
    [SVProgressHUD showWithStatus:NSLocalizedString(@"Uploading", nil)];

    __weak typeof(self) wself = self;
    [self.imageService uploadImagesForDocUUID:self.pageOptions.docUuid
                                  seadocServer:self.pageOptions.seadocServerUrl
                                         token:self.pageOptions.seadocAccessToken
                                         items:items
                                    completion:^(NSArray<NSString *> * _Nonnull relativePaths,
                                                  NSUInteger failedCount,
                                                  NSError * _Nullable lastError) {
        __strong typeof(wself) sself = wself; if (!sself) return;
        sself.isUploadingImages = NO;
        [sself updateInsertImageButtonEnabled];
        [SVProgressHUD dismiss];

        if (relativePaths.count == 0) {
            [sself showToast:NSLocalizedString(@"Upload failed", nil)];
        } else {
            NSMutableArray<NSDictionary *> *imageNodes = [NSMutableArray arrayWithCapacity:relativePaths.count];
            for (NSString *p in relativePaths) {
                if (p.length > 0) [imageNodes addObject:@{ @"src": p }];
            }
            if (imageNodes.count == 0) {
                [sself showToast:NSLocalizedString(@"Upload failed", nil)];
            } else {
                [sself triggerJsSdocEditorMenuWithType:@"local-image" images:imageNodes.copy];
                if (failedCount > 0) {
                    NSString *fmt = NSLocalizedString(@"%lu image(s) failed to upload", nil);
                    [sself showToast:[NSString stringWithFormat:fmt, (unsigned long)failedCount]];
                }
            }
        }

        NSArray *pending = sself.pendingUploadImageItems.copy;
        [sself.pendingUploadImageItems removeAllObjects];
        if (pending.count > 0) {
            [sself uploadAndInsertImagesWithItems:pending];
        }
    }];
}

#pragma mark - Permission helpers

- (void)showOpenSettingsAlertWithMessage:(NSString *)message
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
                                                                     message:message
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", nil)
                                               style:UIAlertActionStyleCancel
                                             handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Settings", nil)
                                               style:UIAlertActionStyleDefault
                                             handler:^(UIAlertAction * _Nonnull action) {
        NSURL *url = [NSURL URLWithString:UIApplicationOpenSettingsURLString];
        if (url) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)editorToolbarDidTapStyle:(UIButton *)sender
{
    SeafSdocStylePopupViewController *popupVC = [[SeafSdocStylePopupViewController alloc] init];
    popupVC.delegate = self;
    popupVC.currentStyle = self.currentStyleType ?: @"paragraph";
    
    popupVC.modalPresentationStyle = UIModalPresentationPopover;
    UIPopoverPresentationController *popover = popupVC.popoverPresentationController;
    if (popover) {
        popover.sourceView = sender;
        popover.sourceRect = sender.bounds;
        popover.permittedArrowDirections = UIPopoverArrowDirectionDown | UIPopoverArrowDirectionUp;
        popover.delegate = (id<UIPopoverPresentationControllerDelegate>)self;
        popover.backgroundColor = [SeafTheme primarySurface];
    }
    
    [self presentViewController:popupVC animated:YES completion:nil];
}

#pragma mark - SeafSdocStylePopupDelegate

- (void)didSelectStyle:(NSString *)style {
    [self triggerJsSdocEditorMenu:style];
}

#pragma mark - UIPopoverPresentationControllerDelegate

- (UIModalPresentationStyle)adaptivePresentationStyleForPresentationController:(UIPresentationController *)controller {
    return UIModalPresentationNone;
}

- (void)updateEditorBarStateWithModel:(NSDictionary *)model
{
    [self.editorToolbar updateWithStyleModel:model];
    
    // Save current style type for style popup
    NSString *type = model[@"type"];
    if (type) {
        self.currentStyleType = type;
    }
}

- (void)updateUndoRedoState
{
    NSString *js = @"(function(){if(window.seadroid&&window.seadroid.history){return JSON.stringify(window.seadroid.history);}else{return null;}})();";
    [self.webView evaluateJavaScript:js completionHandler:^(id _Nullable result, NSError * _Nullable error) {
        NSString *val = [self normalizedJSONStringFromEvaluateResult:result];
        if (val.length > 0) {
            NSData *d = [val dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *history = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([history isKindOfClass:[NSDictionary class]]) {
                NSArray *undos = history[@"undos"];
                NSArray *redos = history[@"redos"];
                BOOL canUndo = (undos && undos.count > 0);
                BOOL canRedo = (redos && redos.count > 0);
                [self.editorToolbar updateUndoEnabled:canUndo redoEnabled:canRedo];
            }
        }
    }];
}

/// Whether a compact-width sheet would cover the iPhone Duo system rail on the trailing edge.
- (BOOL)sheetWouldCoverVerticalBar
{
    if (@available(iOS 27.1, *)) {
        return self.traitCollection.verticalBarEdge == UIVerticalBarEdgeTrailing
            && self.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassCompact
            && self.view.safeAreaInsets.right > 0;
    }
    return NO;
}

- (void)presentSheetViewController:(UIViewController *)vc
{
    if (!vc) return;
    if ([self sheetWouldCoverVerticalBar]) {
        // transitioningDelegate is weak; keep the delegate alive with the presented controller.
        SeafRailSheetTransitioningDelegate *delegate = [SeafRailSheetTransitioningDelegate new];
        objc_setAssociatedObject(vc, @selector(presentSheetViewController:), delegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        vc.modalPresentationStyle = UIModalPresentationCustom;
        vc.transitioningDelegate = delegate;
        [self presentViewController:vc animated:YES completion:nil];
        return;
    }
    vc.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = vc.sheetPresentationController;
    if (sheet) {
        sheet.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sheet.selectedDetentIdentifier = UISheetPresentationControllerDetentIdentifierMedium;
        sheet.prefersGrabberVisible = YES;
        sheet.prefersScrollingExpandsWhenScrolledToEdge = YES;
        sheet.largestUndimmedDetentIdentifier = nil;
    }
    vc.modalInPresentation = NO;
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)presentOutlineViewController:(SeafSDocOutlineSheetViewController *)vc
{
    if (!vc) return;
    // On iPad, present outline as a popover anchored to the outline button for better UX
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        vc.modalPresentationStyle = UIModalPresentationPopover;
        UIPopoverPresentationController *popover = vc.popoverPresentationController;
        UIView *sourceView = self.btnOutline ?: self.bottomBar ?: self.view;
        popover.sourceView = sourceView;
        CGRect sourceRect = CGRectZero;
        if (self.btnOutline) {
            sourceRect = self.btnOutline.bounds;
        } else if (self.bottomBar) {
            CGFloat midX = CGRectGetMidX(self.bottomBar.bounds);
            CGFloat maxY = CGRectGetMaxY(self.bottomBar.bounds);
            sourceRect = CGRectMake(midX, maxY, 1, 1);
        } else {
            CGFloat midX = CGRectGetMidX(self.view.bounds);
            CGFloat maxY = CGRectGetMaxY(self.view.bounds);
            sourceRect = CGRectMake(midX, maxY, 1, 1);
        }
        popover.sourceRect = sourceRect;
        popover.permittedArrowDirections = UIPopoverArrowDirectionAny;
        popover.backgroundColor = [SeafTheme primarySurface];
        [self presentViewController:vc animated:YES completion:nil];
    } else {
        [self presentSheetViewController:vc];
    }
}

- (BOOL)ensureEditModeAndEndEditing
{
    if (!self.nextEditMode) {
        [self onToggleEdit];
    }
    [self.view endEditing:YES];
    return YES;
}
- (void)onBottomProfileTapped
{
    [self ensureEditModeAndEndEditing];
    [SVProgressHUD showWithStatus:NSLocalizedString(@"Loading...", nil)];
    SeafSdocService *service = [[SeafSdocService alloc] initWithConnection:self.file.connection];
    NSString *repoId = self.file.repoId ?: @"";
    NSString *path = self.file.path ?: @"";

    __weak typeof(self) wself = self;
    [service fetchFileProfileAggregateWithRepoId:repoId path:path completion:^(id agg, NSError *error) {
        __strong typeof(wself) sself = wself; if (!sself) return;
        NSDictionary *aggregate = nil;
        if (agg) {
            aggregate = @{
                @"fileDetail": [agg valueForKey:@"fileDetail"] ?: @{},
                @"metadataConfig": [agg valueForKey:@"metadataConfig"] ?: @{},
                @"recordWrapper": [agg valueForKey:@"recordWrapper"] ?: @{},
                @"relatedUsers": [agg valueForKey:@"relatedUsers"] ?: @{},
                @"tagWrapper": [agg valueForKey:@"tagWrapper"] ?: @{}
            };
        } else {
            aggregate = @{};
        }
        NSArray *rows = [SeafSdocProfileAssembler buildRowsFromAggregate:aggregate];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!agg) {
                // Real network/API error
                [SVProgressHUD dismiss];
                NSString *msg = [Utils userFacingMessageForError:error fallback:NSLocalizedString(@"Failed to load file profile", nil)];
                [sself showToast:msg];
                return;
            }
            if (rows.count == 0) {
                // API succeeded but no displayable data
                [SVProgressHUD dismiss];
                [sself showToast:NSLocalizedString(@"No file profile data", nil)];
                return;
            }
            SeafFileProfileAggregate *aggTyped = (SeafFileProfileAggregate *)agg;
            BOOL metaEnabled = [aggTyped.metadataConfig[@"enabled"] boolValue];
            SeafSdocProfileSheetViewController *vc = [[SeafSdocProfileSheetViewController alloc]
                                                       initWithRows:rows
                                                         connection:sself.file.connection
                                                             repoId:repoId
                                                          aggregate:aggTyped
                                                    metadataEnabled:metaEnabled];

            [sself presentSheetViewController:vc];
            // Dismiss SVProgressHUD one frame after the presentation completes
            dispatch_async(dispatch_get_main_queue(), ^{
                [SVProgressHUD dismiss];
            });
        });

    }];
}

// Profile loading overlay removed; using SVProgressHUD instead


- (void)onBottomOutlineTapped
{
    [self ensureEditModeAndEndEditing];

    __weak typeof(self) wself = self;
    [self readOutlinesWithCompletion:^(NSArray<OutlineItemModel *> *items) {
        __strong typeof(wself) sself = wself;
        if (!sself) return;
        SeafSDocOutlineSheetViewController *vc = [[SeafSDocOutlineSheetViewController alloc] initWithItems:items origin:sself.outlineOriginArray];
        vc.onSelect = ^(NSDictionary * _Nullable payload, NSUInteger index, OutlineItemModel * _Nonnull item) {
            if (payload && [payload isKindOfClass:[NSDictionary class]]) {
                NSDictionary *finalPayload = payload;
                NSString *payloadText = [[payload objectForKey:@"text"] isKindOfClass:[NSString class]] ? [payload objectForKey:@"text"] : @"";
                if (item.text.length > 0 && ![payloadText isEqualToString:item.text]) {
                    NSMutableDictionary *md = [payload mutableCopy];
                    if (!md) md = [NSMutableDictionary dictionary];
                    [md setObject:item.text forKey:@"text"];
                    finalPayload = md.copy;
                }
                [sself callJsFunction:@"sdoc.outline.data.select" payload:finalPayload completion:^(NSString * _Nullable data) { }];
            } else {
                [sself selectOutlineAtIndex:index];
            }
        };
        [sself presentOutlineViewController:vc];
    }];
}

- (void)onBottomCommentTapped
{
    [self ensureEditModeAndEndEditing];

    __weak typeof(self) wself = self;
    [self readPageOptionsEnsuringWithCompletion:^(BOOL ok) {
        __strong typeof(wself) sself = wself; if (!sself) return;
        if (ok) {
            SeafSdocCommentsViewController *vc = [SeafSdocCommentsViewController new];
            vc.pageOptions = sself.pageOptions;
            vc.docDisplayName = sself.fileName ?: sself.file.name;
            vc.connection = sself.file.connection;
            vc.repoId = sself.file.repoId;
            vc.latestContributor = sself.pageOptions.latestContributor ?: @"";
            UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
            nav.modalPresentationStyle = UIModalPresentationFullScreen;
            [sself presentViewController:nav animated:YES completion:nil];
        } else {
            [sself showToast:NSLocalizedString(@"Unknown error", nil)];
        }
    }];
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    if (!self.webView) return;
    UIEdgeInsets contentInset = UIEdgeInsetsZero;
    [self refreshBottomBarHeight];
    self.webView.scrollView.contentInset = contentInset;
    self.webView.scrollView.scrollIndicatorInsets = contentInset;
}

- (void)viewSafeAreaInsetsDidChange
{
    [super viewSafeAreaInsetsDidChange];
    [self refreshBottomBarHeight];
}

- (void)setupUserAgentAndLoad
{
    __weak typeof(self) wself = self;
    [self.webView evaluateJavaScript:@"navigator.userAgent" completionHandler:^(id _Nullable result, NSError * _Nullable error) {
        __strong typeof(wself) sself = wself;
        if (!sself) return;
        NSString *ua = ([result isKindOfClass:[NSString class]]) ? (NSString *)result : nil;
        NSString *appVersion = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"] ?: @"";
        NSString *suffix = [NSString stringWithFormat:@" Seafile iOS/%@", appVersion.length > 0 ? appVersion : @"unknown"];
        if (ua && [ua isKindOfClass:[NSString class]]) {
            if ([ua rangeOfString:suffix].location == NSNotFound) {
                sself.webView.customUserAgent = [ua stringByAppendingString:suffix];
            } else {
                sself.webView.customUserAgent = ua; // already appended
            }
        } else {
            sself.webView.customUserAgent = suffix;
        }
        [sself loadSdocPage];
    }];
}

- (void)dealloc
{
    self.webView.navigationDelegate = nil;
    [self stopEditTimeout];
    WKUserContentController *uc = self.webView.configuration.userContentController;
    if (uc) {
        [uc seaf_removeBridgeMessageHandler];
    }
}

#pragma mark - Loading
- (void)loadSdocPage
{
    if (![_file isWebOpenFile]) return;
    NSString *urlString = [_file getWebViewURLString];
    if (urlString.length == 0) return;
    // One-shot cookie cleanup after account switch to avoid stale Seahub session
    NSString *clearHost = [[NSUserDefaults standardUserDefaults] objectForKey:@"SEAF_COOKIE_CLEAR_HOST"];
    NSString *currentHost = [NSURL URLWithString:_file.connection.address].host;
    if (clearHost.length > 0 && currentHost.length > 0 && [clearHost isEqualToString:currentHost]) {
        WKHTTPCookieStore *store = WKWebsiteDataStore.defaultDataStore.httpCookieStore;
        [store getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
            for (NSHTTPCookie *c in cookies) {
                if ([c.domain containsString:currentHost]) {
                    [store deleteCookie:c completionHandler:nil];
                }
            }
        }];
        NSHTTPCookieStorage *cookieStorage = NSHTTPCookieStorage.sharedHTTPCookieStorage;
        for (NSHTTPCookie *each in cookieStorage.cookies) {
            if ([each.domain containsString:currentHost]) {
                [cookieStorage deleteCookie:each];
            }
        }
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"SEAF_COOKIE_CLEAR_HOST"];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
    NSURLRequest *req = [_file.connection buildRequest:urlString method:@"GET" form:nil];
    [self.webView loadRequest:req];
}

#pragma mark - Edit Toggle

- (void)onToggleEdit
{
    [self startEditTimeout];
    NSString *payload = self.nextEditMode ? @"{\"edit\": true}" : @"{\"edit\": false}";
    [self callJsFunction:@"sdoc.editor.data.edit" payload:(id)payload completion:^(NSString * _Nullable data){
        [self stopEditTimeout];
        if (data.length == 0) return;
        if ([data rangeOfString:@"success" options:NSCaseInsensitiveSearch].location == NSNotFound) return;
        if ([data rangeOfString:@"true" options:NSCaseInsensitiveSearch].location == NSNotFound) return;
        self.nextEditMode = !self.nextEditMode;
        BOOL isEditing = !self.nextEditMode; // nextEditMode == NO means we are currently in editing mode
        self.isEditing = isEditing;

        // When first entering edit mode, disable undo/redo by default to avoid incorrect button states; then asynchronously sync the actual state from JS
        if (isEditing && self.editorToolbar) {
            [self.editorToolbar updateUndoEnabled:NO redoEnabled:NO];
            [self updateUndoRedoState];
        }

        NSString *newTitle = self.nextEditMode ? NSLocalizedString(@"Edit", nil) : NSLocalizedString(@"Done", nil);
        [self updateBottomBarForEditing:isEditing];
        [self updateEditButtonWithTitle:newTitle];
    }];
}

- (void)updateEditButtonWithTitle:(NSString *)title
{
    self.editItem.title = title;
    self.editItem.accessibilityLabel = title;
    self.editItem.image = [UIImage systemImageNamed:self.isEditing ? @"checkmark" : @"pencil.line"];
    // Match the text editor's Save item with the system Done style and blue tint.
    self.editItem.style = self.isEditing ? UIBarButtonItemStyleDone : UIBarButtonItemStylePlain;
    self.editItem.tintColor = [UIColor systemBlueColor];
}

- (void)startEditTimeout
{
    [self stopEditTimeout];
    __weak typeof(self) wself = self;
    self.timeoutTimer = [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:NO block:^(NSTimer * _){
        __strong typeof(wself) sself = wself;
        if (!sself) return;
        [sself showToast:NSLocalizedString(@"Not supported feature", nil)];
    }];
}

- (void)stopEditTimeout
{
    [self.timeoutTimer invalidate];
    self.timeoutTimer = nil;
}

#pragma mark - JS Bridge
- (void)callJsFunction:(NSString *)action payload:(id)payload completion:(SeafJSCallback)completion
{
    if (action.length == 0 || !self.webView) {
        if (completion) completion(nil);
        return;
    }

    NSString *payloadString = nil;
    if ([payload isKindOfClass:[NSString class]]) {
        payloadString = (NSString *)payload;
    } else if (payload) {
        payloadString = [self jsonStringFromObject:payload];
    }
    if (payloadString.length == 0) {
        payloadString = @"{}";
    }

    NSDictionary *model = @{ @"action": action ?: @"",
                              @"data": payloadString,
                              @"v": @2 };
    NSString *modelString = [self jsonStringFromObject:model];
    if (modelString.length == 0) {
        if (completion) completion(nil);
        return;
    }

    NSString *escaped = [self escapedJavaScriptString:modelString];
    if (completion) {
        if (!self.callbackQueue) {
            self.callbackQueue = [NSMutableArray array];
        }
        [self.callbackQueue addObject:[completion copy]];
    }

    NSString *js = [NSString stringWithFormat:
                    @"(function(){\n"
                    @"  var d=\"%@\";\n"
                    @"  if(window.WebViewJavascriptBridge && typeof WebViewJavascriptBridge._invoke==='function'){\n"
                    @"    WebViewJavascriptBridge._invoke('callJsFunction', d);\n"
                    @"    return 'OK';\n"
                    @"  }\n"
                    @"  return 'NO_BRIDGE';\n"
                    @"})();",
                    escaped ?: @"" ];
    [self.webView evaluateJavaScript:js completionHandler:^(id _Nullable result, NSError * _Nullable error) {
        if (error) {
            SeafJSCallback callback = [self dequeuePendingCallbackFromFront:NO];
            if (callback) callback(nil);
            return;
        }
        if ([result isKindOfClass:[NSString class]] && [(NSString *)result isEqualToString:@"NO_BRIDGE"]) {
            SeafJSCallback callback = [self dequeuePendingCallbackFromFront:NO];
            if (callback) callback(nil);
        }
    }];
}

- (void)readPageOptionsIfNeeded
{
    [self readPageOptionsEnsuringWithCompletion:^(BOOL ok){}];
}

- (void)readPageOptionsEnsuringWithCompletion:(void(^)(BOOL ok))completion
{
    if (self.pageOptions && [self.pageOptions canUse]) {
        if (completion) completion(YES);
        return;
    }
    NSString *js = @"(function(){if(window.app&&window.app.pageOptions){return JSON.stringify(window.app.pageOptions);}else{return null;}})();";
    [self.webView evaluateJavaScript:js completionHandler:^(id _Nullable result, NSError * _Nullable error) {
        BOOL ok = NO;
        NSString *value = [self normalizedJSONStringFromEvaluateResult:result];
        if (value.length > 0) {
            self.pageOptions = [SDocPageOptionsModel fromJSONString:value];
            ok = (self.pageOptions && [self.pageOptions canUse]);
        }
        if (completion) completion(ok);
    }];
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message
{
    if ([message.name isEqualToString:@"callAndroidFunction"]) {
        if (![message.body isKindOfClass:[NSString class]]) return;
        NSString *data = (NSString *)message.body;
        NSData *d = [data dataUsingEncoding:NSUTF8StringEncoding];
        if (!d) return;
        NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) return;
        NSString *action = obj[@"action"];
        id payload = obj[@"data"];
        
        // Handle JS callback (iOS → JS → iOS response)
        if ([action isEqualToString:@"N_N_N_N_Callback"]) {
            NSString *text = [payload isKindOfClass:[NSString class]] ? (NSString *)payload : nil;
            SeafJSCallback callback = [self dequeuePendingCallbackFromFront:YES];
            if (callback) {
                callback(text);
            }
            return;
        }
        
        id callbackId = obj[@"__cbId"]; // response-callback id from the bridge shim

        if ([action isEqualToString:@"app.version.get"]) {
            NSDictionary *infoDict = [[NSBundle mainBundle] infoDictionary];
            NSString *version = [infoDict objectForKey:@"CFBundleShortVersionString"] ?: @"";
            NSString *build = [infoDict objectForKey:@"CFBundleVersion"] ?: @"";
            // Android returns "{versionName}-{versionCode}"
            NSString *result = build.length > 0 ? [NSString stringWithFormat:@"%@-%@", version, build] : version;
            [self sendBridgeCallback:result forCallbackId:callbackId];
        } else if ([action isEqualToString:@"app.toast.show"]) {
            if ([payload isKindOfClass:[NSString class]]) [self showToast:(NSString *)payload];
        } else if ([action isEqualToString:@"page.finish"]) {
        } else if ([action isEqualToString:@"page.status.height.get"]) {
            CGFloat h = [SeafAppDelegate statusBarHeight];
            [self sendBridgeCallback:[@(h) stringValue] forCallbackId:callbackId];
        } else if ([action isEqualToString:@"sdoc.editor.content.select"]) {
            // Handle selection change
            if ([payload isKindOfClass:[NSString class]]) {
                NSData *pd = [(NSString *)payload dataUsingEncoding:NSUTF8StringEncoding];
                NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:pd options:0 error:nil];
                if (dict) [self updateEditorBarStateWithModel:dict];
            } else if ([payload isKindOfClass:[NSDictionary class]]) {
                 [self updateEditorBarStateWithModel:(NSDictionary *)payload];
            }
        } else if ([action isEqualToString:@"sdoc.editor.operation.execute"]) {
            [self updateUndoRedoState];
        } else if ([action isEqualToString:@"sdoc.editor.system.event"]) {
            if ([payload isKindOfClass:[NSDictionary class]] || [payload isKindOfClass:[NSString class]]) {
                NSDictionary *dict = nil;
                if ([payload isKindOfClass:[NSString class]]) {
                    NSData *pd = [(NSString *)payload dataUsingEncoding:NSUTF8StringEncoding];
                    dict = [NSJSONSerialization JSONObjectWithData:pd options:0 error:nil];
                } else {
                    dict = (NSDictionary *)payload;
                }
                
                if (dict) {
                    NSString *eventType = dict[@"type"];
                    [self handleSdocSystemEvent:eventType];
                }
            }
        }
    }
}

- (void)handleSdocSystemEvent:(NSString *)event
{
    if (!event) return;
    // Android maps these events to UI updates (Toolbar status text) or Toasts
    
    if ([event isEqualToString:@"document_is_saved"]) {
        [self updateNavigationTitleWithStatus:NSLocalizedString(@"Saved", nil) isTemporary:YES];
    } else if ([event isEqualToString:@"document_is_saving"]) {
        [self updateNavigationTitleWithStatus:NSLocalizedString(@"Saving", nil) isTemporary:NO];
    } else if ([event isEqualToString:@"server_is_reconnected"]) {
         [self updateNavigationTitleWithStatus:NSLocalizedString(@"Reconnected", nil) isTemporary:YES];
    } else if ([event isEqualToString:@"server_is_disconnected_reconnecting"]) {
         [self updateNavigationTitleWithStatus:NSLocalizedString(@"Reconnecting", nil) isTemporary:NO];
    } else if ([event isEqualToString:@"token_expired_Please_refresh_the_page"] ||
               [event isEqualToString:@"internal_server_exec_operations_error"] ||
               [event isEqualToString:@"failed_to_sync_with_server_operations"] ||
               [event isEqualToString:@"failed_to_execute_operation_on_server"]) {
         [self showToast:NSLocalizedString(@"Server error, please refresh", nil)];
         [self updateNavigationTitleWithStatus:@"" isTemporary:NO];
    }
}

- (void)updateNavigationTitleWithStatus:(NSString *)status isTemporary:(BOOL)temp
{
    if (self.navLeftItem) {
        [self applyNavStatusText:status];
        if (temp) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if ([self.navLeftItem.statusText isEqualToString:status]) {
                    [self applyNavStatusText:nil];
                }
            });
        }
    }
}

- (void)applyNavStatusText:(NSString *)status
{
    [self.navLeftItem applyStatusText:status];
}

- (void)sendBridgeCallback:(NSString *)text forCallbackId:(id)callbackId
{
    // Empty results never fire the callback, matching Android.
    [self.webView seaf_sendBridgeResponse:text forCallbackId:callbackId];
}

- (SeafJSCallback)dequeuePendingCallbackFromFront:(BOOL)front
{
    if (self.callbackQueue.count == 0) return nil;
    NSUInteger index = front ? 0 : self.callbackQueue.count - 1;
    SeafJSCallback callback = self.callbackQueue[index];
    [self.callbackQueue removeObjectAtIndex:index];
    return callback;
}

 

- (NSString *)jsonStringFromObject:(id)object
{
    if (!object) return nil;
    if ([object isKindOfClass:[NSNumber class]]) {
        const char *ctype = [(NSNumber *)object objCType];
        if (ctype && strcmp(ctype, @encode(BOOL)) == 0) {
            return [(NSNumber *)object boolValue] ? @"true" : @"false";
        }
        return [(NSNumber *)object stringValue];
    }
    if (![NSJSONSerialization isValidJSONObject:object]) {
        return nil;
    }
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:&error];
    if (error || !data) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

- (NSString *)escapedJavaScriptString:(NSString *)string
{
    if (string.length == 0) return @"";
    NSMutableString *escaped = [string mutableCopy];
    [escaped replaceOccurrencesOfString:@"\\" withString:@"\\\\" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"\"" withString:@"\\\"" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"\n" withString:@"\\n" options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"\r" withString:@"\\r" options:0 range:NSMakeRange(0, escaped.length)];
    return escaped;
}

- (NSString *)normalizedJSONStringFromEvaluateResult:(id)result
{
    if (![result isKindOfClass:[NSString class]]) return nil;
    NSString *value = (NSString *)result;
    if (value.length >= 2 && [value hasPrefix:@"\""] && [value hasSuffix:@"\""]) {
        value = [value substringWithRange:NSMakeRange(1, value.length - 2)];
        value = [value stringByReplacingOccurrencesOfString:@"\\\"" withString:@"\""];
        value = [value stringByReplacingOccurrencesOfString:@"\\\\" withString:@"\\"];
    }
    return value;
}

- (CGFloat)currentSafeAreaBottomInset
{
    return self.view.safeAreaInsets.bottom;
}

- (NSLayoutYAxisAnchor *)contentBottomAnchor
{
    return self.view.safeAreaLayoutGuide.bottomAnchor;
}

- (void)applyKeyboardHeight:(CGFloat)keyboardHeight duration:(NSTimeInterval)duration curve:(UIViewAnimationCurve)curve
{
    self.keyboardVisibleHeight = keyboardHeight;
    
    if (!self.isEditing) {
        // Only in editing mode do we lift the page to sit above the keyboard
        return;
    }
    // Update Editor Bar Constraint: it should sit on top of keyboard
    CGFloat safeBottom = [self currentSafeAreaBottomInset];
    CGFloat offset = 0;
    if (keyboardHeight > 0) {
        offset = -(keyboardHeight - safeBottom);
    }
    self.editorBarBottomConstraint.constant = offset;
    
    CGFloat webPaddingBottom = MAX(0.0, keyboardHeight - safeBottom) + 40.0 + 10.0;
    if (keyboardHeight <= 0) {
        webPaddingBottom = 0;
    }

    UIViewAnimationOptions options = (UIViewAnimationOptions)(curve << 16);
    options |= UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction;
    [UIView animateWithDuration:duration delay:0 options:options animations:^{
        [self.view layoutIfNeeded];
    } completion:^(BOOL finished) {
        if (finished) {
            [self updateWebPaddingAndScroll:webPaddingBottom];
        }
    }];
}

- (void)updateWebPaddingAndScroll:(CGFloat)padding {
    NSDictionary *payload = @{@"height": @(padding)};
    [self callJsFunction:@"sdoc.keyboard.height.change" payload:payload completion:nil];
}

- (void)onKeyboardWillChangeFrame:(NSNotification *)note
{
    NSDictionary *userInfo = note.userInfo;
    if (!userInfo) return;
    CGRect endFrame = [userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect endInView = [self.view convertRect:endFrame fromView:nil];

    // Compute effective keyboard overlap height relative to the view (excluding bottom safe area)
    CGFloat viewBottom = CGRectGetMaxY(self.view.bounds);
    CGFloat overlap = MAX(0.0, viewBottom - CGRectGetMinY(endInView));
    
    // We pass full overlap height to helper
    CGFloat keyboardHeight = overlap;

    NSTimeInterval duration = [userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationCurve curve = (UIViewAnimationCurve)[userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    [self applyKeyboardHeight:keyboardHeight duration:duration curve:curve];
}

- (void)onKeyboardWillHide:(NSNotification *)note
{
    NSDictionary *userInfo = note.userInfo;
    if (!userInfo) return;
    self.keyboardVisibleHeight = 0;
    NSTimeInterval duration = [userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationCurve curve = (UIViewAnimationCurve)[userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    [self applyKeyboardHeight:0 duration:duration curve:curve];
}

- (void)refreshBottomBarHeight
{
    if (!self.bottomBarHeightConstraint) return;
    self.bottomBarHeightConstraint.constant = 36.0 + [self currentSafeAreaBottomInset];
}

- (void)updateBottomBarForEditing:(BOOL)isEditing
{
    if (!self.bottomBar) return;
    CGFloat barHeight = self.bottomBarHeightConstraint.constant;

    // If the bar is already in the target state, just ensure constraints are correct (no animation)
    if (isEditing && self.bottomBar.hidden) {
        [self.bottomBar setTransform:CGAffineTransformMakeTranslation(0, barHeight)];
        self.editorToolbar.hidden = NO;
        self.bottomBar.hidden = YES;
        [self.view layoutIfNeeded];
        return;
    }
    if (!isEditing && !self.bottomBar.hidden && CGAffineTransformIsIdentity(self.bottomBar.transform)) {
        self.editorToolbar.hidden = YES;
        [self updateWebViewBottomConstraintWithAnchor:self.bottomBar.topAnchor constant:0];
        [self.view layoutIfNeeded];
        return;
    }

    if (isEditing) {
        self.editorToolbar.hidden = NO;
        self.editorToolbar.alpha = 0.0;
        
        self.editorBarBottomConstraint.constant = 0;
        [self updateWebViewBottomConstraintWithAnchor:[self contentBottomAnchor] constant:0];
        [self updateWebPaddingAndScroll:0];
        
        [UIView animateWithDuration:0.25 animations:^{
            self.bottomBar.transform = CGAffineTransformMakeTranslation(0, barHeight);
            self.editorToolbar.alpha = 1.0;
            self.view.backgroundColor = [SeafTheme groupedSurface];
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            self.bottomBar.hidden = YES;
        }];
    } else {
        [self.view endEditing:YES];
        
        self.bottomBar.hidden = NO;
        self.bottomBar.transform = CGAffineTransformMakeTranslation(0, barHeight);
        
        self.editorBarBottomConstraint.constant = 0;
        
        [UIView animateWithDuration:0.25 animations:^{
            self.bottomBar.transform = CGAffineTransformIdentity;
            self.editorToolbar.alpha = 0.0;
            self.view.backgroundColor = [SeafTheme primarySurface];
            
            [self updateWebPaddingAndScroll:0];
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
             self.editorToolbar.hidden = YES;
             [self updateWebViewBottomConstraintWithAnchor:self.bottomBar.topAnchor constant:0];
        }];
    }
}

#pragma mark - WKNavigationDelegate
- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation
{
    [self dismissNativeLoadingView];
    self.editItem.enabled = YES;
    [self readPageOptionsIfNeeded];
    NSString *initTitle = self.nextEditMode ? NSLocalizedString(@"Edit", nil) : NSLocalizedString(@"Done", nil);
    // Initial state is typically non-editing, ensure bottom bar is visible
    [self updateBottomBarForEditing:!self.nextEditMode ? YES : NO];
    [self updateEditButtonWithTitle:initTitle];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error
{
    [self dismissNativeLoadingView];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error
{
    [self dismissNativeLoadingView];
}

#pragma mark - Native Loading View

- (void)showNativeLoadingView
{
    if (self.loadingView) return;
    self.loadingView = [SeafLoadingView loadingViewWithParentView:self.view];
    [self.loadingView showInView:self.view];
}

- (void)dismissNativeLoadingView
{
    if (!self.loadingView) return;
    [self.loadingView dismiss];
    self.loadingView = nil;
}

- (void)readOutlinesWithCompletion:(void(^)(NSArray<OutlineItemModel *> *items))completion
{
    NSString *js = @"(function(){if(window.seadroid&&window.seadroid.outlines){return JSON.stringify(window.seadroid.outlines);}else{return null;}})();";
    [self.webView evaluateJavaScript:js completionHandler:^(id _Nullable result, NSError * _Nullable error) {
        NSString *value = [self normalizedJSONStringFromEvaluateResult:result];
        if (value.length == 0) { if (completion) completion(@[]); return; }
        // keep origin array for callback payload
        NSData *originData = [value dataUsingEncoding:NSUTF8StringEncoding];
        id origin = originData ? [NSJSONSerialization JSONObjectWithData:originData options:0 error:nil] : nil;
        if ([origin isKindOfClass:[NSArray class]]) {
            self.outlineOriginArray = (NSArray *)origin;
        } else {
            self.outlineOriginArray = @[];
        }
        NSArray<OutlineItemModel *> *items = [OutlineItemModel arrayFromJSONString:value];
        if (completion) completion(items ?: @[]);
    }];
}

 

- (void)selectOutlineAtIndex:(NSUInteger)index
{
    if (index >= self.outlineOriginArray.count) return;
    id obj = self.outlineOriginArray[index];
    if (![obj isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *payload = (NSDictionary *)obj;
    [self callJsFunction:@"sdoc.outline.data.select" payload:payload completion:^(NSString * _Nullable data) {
        // no-op
    }];
}

/// A login redirect is answered by loading mobile-login, which signs the web
/// view in and sends it back. When the page then redirects to the login page
/// again (the session cookie was not kept) that would go round for as long as
/// the page is open: after a few re-routes in a short time the login page is
/// let through instead.
- (BOOL)shouldRerouteToMobileLogin
{
    NSDate *now = [NSDate date];
    if (!self.mobileLoginRerouteWindowStart || [now timeIntervalSinceDate:self.mobileLoginRerouteWindowStart] > 30.0) {
        self.mobileLoginRerouteWindowStart = now;
        self.mobileLoginReroutes = 0;
    }
    self.mobileLoginReroutes += 1;
    return self.mobileLoginReroutes <= 3;
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
    NSURL *originalURL = navigationAction.request.URL;
    NSString *abs = originalURL.absoluteString ?: @"";
    if ([_file isWebOpenFile]) {
        if ([abs containsString:@"login/?next"] && ![abs containsString:@"mobile-login/?next"]
            && [self shouldRerouteToMobileLogin]) {
            decisionHandler(WKNavigationActionPolicyCancel);
            NSString *webViewURLString = [_file getWebViewURLString];
            NSString *mobileLoginURLString = [NSString stringWithFormat:@"%@/mobile-login/?next=%@", _file.connection.address, webViewURLString];
            NSURLRequest *urlRequest = [_file.connection buildRequest:mobileLoginURLString method:@"GET" form:nil];
            [webView loadRequest:urlRequest];
            return;
        }
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

#pragma mark - Helpers
- (void)showToast:(NSString *)text
{
    if (text.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil message:text preferredStyle:UIAlertControllerStyleAlert];
        [self presentViewController:ac animated:YES completion:nil];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [ac dismissViewControllerAnimated:YES completion:nil];
        });
    });
}

@end
