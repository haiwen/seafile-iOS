//
//  SeafWikiPublishViewController.m
//  seafilePro
//
//  Modal sheet for publishing, updating, viewing, and unpublishing a wiki2 library.
//

#import "SeafWikiPublishViewController.h"
#import "SeafWikiModel.h"
#import "SeafConnection.h"
#import "SeafTheme.h"
#import "ExtentedString.h"
#import "SVProgressHUD.h"
#import "Debug.h"

static NSString * const kWikiPublishFitDetentId = @"wikiPublishFit";
static NSString * const kAlamofireErrorDataKey  = @"com.alamofire.serialization.response.error.data";
static NSTimeInterval const kPublishInfoRetryDelay = 3.0;

typedef NS_ENUM(NSUInteger, SeafPublishInfoState) {
    SeafPublishInfoIdle,
    SeafPublishInfoLoading,
    SeafPublishInfoSlow,
    SeafPublishInfoReady,
    SeafPublishInfoFailed,
    SeafPublishInfoUnavailable,
};

static UIColor *SeafPublishDynamicColor(UIColor *light, UIColor *dark)
{
    return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traits) {
        return traits.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
    }];
}

static UIColor *SeafPublishHintErrorColor(void)
{
    return SeafPublishDynamicColor(
        [UIColor colorWithRed:180.0/255.0 green:35.0/255.0 blue:24.0/255.0 alpha:1.0],
        [UIColor colorWithRed:1.0 green:143.0/255.0 blue:136.0/255.0 alpha:1.0]);
}

static UIColor *SeafPublishSheetBackgroundColor(void)
{
    return SeafPublishDynamicColor(
        [UIColor colorWithRed:1.0 green:1.0 blue:1.0 alpha:1.0], // #FFFFFF
        [UIColor colorWithRed:28.0/255.0 green:28.0/255.0 blue:30.0/255.0 alpha:1.0]); // #1C1C1E
}

static UIColor *SeafPublishPrimaryTextColor(void)
{
    return SeafPublishDynamicColor(
        [UIColor colorWithRed:33.0/255.0 green:37.0/255.0 blue:41.0/255.0 alpha:1.0], // #212529
        UIColor.labelColor);
}

static UIColor *SeafPublishSecondaryTextColor(void)
{
    return SeafPublishDynamicColor(
        [UIColor colorWithRed:102.0/255.0 green:102.0/255.0 blue:102.0/255.0 alpha:1.0], // #666666
        UIColor.secondaryLabelColor);
}

static UIColor *SeafPublishPlaceholderColor(void)
{
    return SeafPublishDynamicColor(
        [UIColor colorWithRed:134.0/255.0 green:142.0/255.0 blue:150.0/255.0 alpha:1.0], // #868E96
        UIColor.placeholderTextColor);
}

static UIColor *SeafPublishDividerColor(void)
{
    return [SeafTheme cardBorder]; // #EEEEEE light / white 0.1 dark
}

static UIColor *SeafPublishBorderColor(void)
{
    return SeafPublishDynamicColor(
        [UIColor colorWithRed:0.0 green:40.0/255.0 blue:100.0/255.0 alpha:0.12],
        [UIColor colorWithWhite:1.0 alpha:0.16]);
}

static UIColor *SeafPublishFocusBorderColor(void)
{
    return [UIColor colorWithRed:62.0/255.0 green:132.0/255.0 blue:247.0/255.0 alpha:1.0]; // #3E84F7
}

static UIColor *SeafPublishPrefixBackgroundColor(void)
{
    return SeafPublishDynamicColor(
        [UIColor colorWithRed:245.0/255.0 green:245.0/255.0 blue:245.0/255.0 alpha:1.0], // #F5F5F5
        [UIColor colorWithRed:44.0/255.0 green:44.0/255.0 blue:46.0/255.0 alpha:1.0]); // #2C2C2E
}

static UIColor *SeafPublishCopyTintColor(void)
{
    return [UIColor colorWithRed:237.0/255.0 green:113.0/255.0 blue:9.0/255.0 alpha:1.0]; // #ED7109
}

static UIColor *SeafPublishActionOrangeColor(void)
{
    return [UIColor colorWithRed:1.0 green:128.0/255.0 blue:0.0 alpha:1.0]; // #FF8000
}

NSString *SeafWikiPublishErrorMessage(id _Nullable JSON, NSError * _Nullable error, NSString *fallback)
{
    if ([JSON isKindOfClass:[NSDictionary class]]) {
        id msg = ((NSDictionary *)JSON)[@"error_msg"];
        if ([msg isKindOfClass:[NSString class]] && [(NSString *)msg length] > 0) {
            return (NSString *)msg;
        }
    }
    NSData *errData = error.userInfo[kAlamofireErrorDataKey];
    if ([errData isKindOfClass:[NSData class]] && errData.length > 0) {
        id parsed = [NSJSONSerialization JSONObjectWithData:errData options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            id msg = ((NSDictionary *)parsed)[@"error_msg"];
            if ([msg isKindOfClass:[NSString class]] && [(NSString *)msg length] > 0) {
                return (NSString *)msg;
            }
        }
    }
    return fallback;
}

@interface SeafWikiPublishViewController () <UITextFieldDelegate, UIGestureRecognizerDelegate>

@property (nonatomic, strong) SeafWikiInfo *wiki;
@property (nonatomic, strong) SeafConnection *connection;
@property (nonatomic, copy) NSString *accountIdentifier;

@property (nonatomic, strong) UIView *headerView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *viewButton;
@property (nonatomic, strong) UIButton *closeButton;

@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *formStackView;

@property (nonatomic, strong) UIView *publishedSectionView;
@property (nonatomic, strong) UIStackView *publishedRow;
@property (nonatomic, strong) UILabel *urlSectionLabel;
@property (nonatomic, strong) UIView *urlCardView;
@property (nonatomic, strong) UIView *prefixContainer;
@property (nonatomic, strong) UILabel *prefixLabel;
@property (nonatomic, strong) UIView *urlHorizontalSeparator;
@property (nonatomic, strong) UITextField *suffixTextField;
@property (nonatomic, strong) UIButton *clearSuffixButton;
@property (nonatomic, strong) UIView *suffixRightSpacer;
@property (nonatomic, strong) UIButton *urlCopyButton;
@property (nonatomic, strong) UILabel *urlTipLabel;
@property (nonatomic, strong) UILabel *urlRequiredLabel;

@property (nonatomic, strong) UIView *seoContainer;
@property (nonatomic, strong) UIStackView *seoContentStack;
@property (nonatomic, strong) UIView *seoSectionDivider;
@property (nonatomic, strong) UILabel *seoTitleLabel;
@property (nonatomic, strong) UILabel *seoDescriptionLabel;
@property (nonatomic, strong) UISwitch *seoSwitch;

@property (nonatomic, strong) UIView *footerView;
@property (nonatomic, strong) UIStackView *footerStackView;
@property (nonatomic, strong) UIButton *secondaryButton;
@property (nonatomic, strong) UIButton *primaryButton;
@property (nonatomic, strong) UIButton *loadStatusButton;

@property (nonatomic, assign) SeafPublishInfoState publishInfoState;
@property (nonatomic, strong) NSURLSessionDataTask *publishInfoTask;
@property (nonatomic, assign) NSUInteger publishInfoGeneration;
@property (nonatomic, assign) CFTimeInterval publishInfoStartedAt;
@property (nonatomic, assign) BOOL hasAppeared;
@property (nonatomic, assign) BOOL hasAutoFocused;
@property (nonatomic, assign) BOOL isSubmitting;
@property (nonatomic, assign) BOOL hasUserEditedSuffix;
@property (nonatomic, assign) BOOL hasUserToggledSEO;
@property (nonatomic, assign) CGFloat lastMeasuredWidth;

@end

@implementation SeafWikiPublishViewController

- (instancetype)initWithWiki:(SeafWikiInfo *)wiki connection:(SeafConnection *)connection
{
    if (self = [super initWithNibName:nil bundle:nil]) {
        _wiki = wiki;
        _connection = connection;
        _accountIdentifier = [connection.accountIdentifier copy];
        [self configurePresentation];
    }
    return self;
}

- (void)dealloc
{
    [_publishInfoTask cancel];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

+ (NSString *)errorMessageFromJSON:(nullable id)JSON error:(nullable NSError *)error fallback:(NSString *)fallback
{
    return SeafWikiPublishErrorMessage(JSON, error, fallback);
}

+ (NSString *)publishFormBodyWithSuffix:(NSString *)suffix
                   supportsServerRender:(BOOL)supportsServerRender
                     enableServerRender:(BOOL)enableServerRender
{
    NSString *escapedSuffix = [suffix escapedPostForm] ?: @"";
    if (supportsServerRender) {
        return [NSString stringWithFormat:@"publish_url=%@&enable_server_render=%@",
                escapedSuffix,
                enableServerRender ? @"true" : @"false"];
    }
    return [NSString stringWithFormat:@"publish_url=%@", escapedSuffix];
}

#pragma mark - Presentation

- (void)configurePresentation
{
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        self.modalPresentationStyle = UIModalPresentationFormSheet;
        self.preferredContentSize = CGSizeMake(500.0, 460.0);
        return;
    }

    self.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = self.sheetPresentationController;
    sheet.prefersGrabberVisible = YES;
    sheet.preferredCornerRadius = 24.0;
    sheet.prefersScrollingExpandsWhenScrolledToEdge = NO;

    __weak typeof(self) weakSelf = self;
    UISheetPresentationControllerDetent *fitDetent =
        [UISheetPresentationControllerDetent customDetentWithIdentifier:kWikiPublishFitDetentId
                                                               resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
        CGFloat width = weakSelf.viewIfLoaded.bounds.size.width;
        if (width <= 0) {
            width = UIScreen.mainScreen.bounds.size.width;
        }
        CGFloat desired = [weakSelf preferredSheetHeightForWidth:width];
        return MIN(desired, context.maximumDetentValue * 0.9);
    }];
    sheet.detents = @[fitDetent, [UISheetPresentationControllerDetent largeDetent]];
}

- (CGFloat)preferredSheetHeightForWidth:(CGFloat)width
{
    if (!self.isViewLoaded || width <= 0) {
        return 460.0;
    }
    CGFloat contentWidth = MAX(1.0, width - 48.0);
    CGSize targetSize = CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height);
    CGFloat formHeight = [self.formStackView systemLayoutSizeFittingSize:targetSize
                                           withHorizontalFittingPriority:UILayoutPriorityRequired
                                                 verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    CGFloat footerContentHeight = [self.footerStackView systemLayoutSizeFittingSize:targetSize
                                                    withHorizontalFittingPriority:UILayoutPriorityRequired
                                                          verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    CGFloat headerContentHeight = [self.headerView systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
                                                 withHorizontalFittingPriority:UILayoutPriorityRequired
                                                       verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    CGFloat headerHeight = 16.0 + headerContentHeight + 16.0;
    CGFloat scrollBottomPadding = 24.0;
    CGFloat footerPadding = 24.0 + 14.0;
    // A phone detent excludes the bottom safe area; UIKit adds it to the sheet.
    CGFloat bottomSafeArea = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? self.view.safeAreaInsets.bottom : 0;
    return ceil(headerHeight + formHeight + scrollBottomPadding + footerPadding + footerContentHeight + bottomSafeArea);
}

- (void)invalidateSheetDetentsIfNeeded
{
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        self.preferredContentSize = CGSizeMake(500, [self preferredSheetHeightForWidth:500]);
        return;
    }
    UISheetPresentationController *sheet = self.sheetPresentationController;
    if (!sheet) return;
    [sheet animateChanges:^{
        [sheet invalidateDetents];
    }];
}

#pragma mark - Lifecycle

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = SeafPublishSheetBackgroundColor();

    [self setupHeader];
    [self setupScrollForm];
    [self setupFooter];
    [self setupConstraints];
    [self registerKeyboardObservers];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissKeyboard)];
    tap.delegate = self;
    tap.cancelsTouchesInView = NO;
    [self.view addGestureRecognizer:tap];

    [self loadPublishInfo];
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    self.hasAppeared = YES;
    // Resume an interrupted load if the user abandoned a swipe to dismiss.
    if (self.publishInfoState == SeafPublishInfoIdle) [self loadPublishInfo];
    [self autoFocusIfReady];
}

- (void)viewWillDisappear:(BOOL)animated
{
    [super viewWillDisappear:animated];
    self.hasAppeared = NO;
    [self cancelPublishInfoLoad];
}

- (void)autoFocusIfReady
{
    if (!self.hasAppeared || self.hasAutoFocused || ![self canEditPublishInfo]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.hasAppeared || self.hasAutoFocused || !self.viewIfLoaded.window || self.isBeingDismissed) return;
        [self focusSuffixField];
    });
}

- (void)focusSuffixField
{
    if ([self canEditPublishInfo]) [self.suffixTextField becomeFirstResponder];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch
{
    return ![touch.view isDescendantOfView:self.urlCardView];
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    CGFloat width = self.view.bounds.size.width;
    if (width > 0 && fabs(width - self.lastMeasuredWidth) > 1.0) {
        self.lastMeasuredWidth = width;
        [self invalidateSheetDetentsIfNeeded];
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection
{
    [super traitCollectionDidChange:previousTraitCollection];
    if ([self.traitCollection hasDifferentColorAppearanceComparedToTraitCollection:previousTraitCollection]) {
        [self updateURLCardBorder];
        [self updateSecondaryButtonBorder];
    }
    if (![self.traitCollection.preferredContentSizeCategory isEqualToString:previousTraitCollection.preferredContentSizeCategory]) {
        BOOL accessibilitySize = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
        self.footerStackView.axis = accessibilitySize ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
        self.seoContentStack.spacing = accessibilitySize ? 16.0 : 24.0;
        [self invalidateSheetDetentsIfNeeded];
    }
}

#pragma mark - UI Setup

- (UILabel *)labelWithText:(NSString *)text size:(CGFloat)size weight:(UIFontWeight)weight style:(UIFontTextStyle)style color:(UIColor *)color
{
    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text;
    label.font = [[UIFontMetrics metricsForTextStyle:style] scaledFontForFont:[UIFont systemFontOfSize:size weight:weight] compatibleWithTraitCollection:self.traitCollection];
    label.adjustsFontForContentSizeCategory = YES;
    label.textColor = color;
    label.numberOfLines = 0;
    return label;
}

- (void)setupHeader
{
    _headerView = [[UIView alloc] init];
    _headerView.translatesAutoresizingMaskIntoConstraints = NO;

    _closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _closeButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *closeConfig = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightRegular];
    [_closeButton setImage:[UIImage systemImageNamed:@"xmark" withConfiguration:closeConfig] forState:UIControlStateNormal];
    _closeButton.tintColor = SeafPublishSecondaryTextColor();
    _closeButton.accessibilityLabel = NSLocalizedString(@"Close", @"Seafile");
    [_closeButton addTarget:self action:@selector(closeButtonTapped:) forControlEvents:UIControlEventTouchUpInside];

    _titleLabel = [self labelWithText:NSLocalizedString(@"Publish", @"Seafile") size:18 weight:UIFontWeightMedium style:UIFontTextStyleHeadline color:SeafPublishPrimaryTextColor()];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.accessibilityTraits |= UIAccessibilityTraitHeader;
    [_headerView addSubview:_titleLabel];
    [_headerView addSubview:_closeButton];
    [self.view addSubview:_headerView];
}

- (void)setupScrollForm
{
    _scrollView = [[UIScrollView alloc] init];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;

    _formStackView = [[UIStackView alloc] init];
    _formStackView.translatesAutoresizingMaskIntoConstraints = NO;
    _formStackView.axis = UILayoutConstraintAxisVertical;
    _formStackView.spacing = 0;

    UIColor *primaryText = SeafPublishPrimaryTextColor();
    UIColor *secondaryText = SeafPublishSecondaryTextColor();
    UIColor *copyOrange = SeafPublishCopyTintColor();
    UIColor *actionOrange = SeafPublishActionOrangeColor();

    // Section 1: Published status row (hidden when unpublished)
    _publishedSectionView = [[UIView alloc] init];
    _publishedSectionView.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *publishedLabel = [self labelWithText:NSLocalizedString(@"Wiki published", @"Seafile") size:16 weight:UIFontWeightMedium style:UIFontTextStyleBody color:primaryText];

    UIButtonConfiguration *viewConfig = [UIButtonConfiguration plainButtonConfiguration];
    viewConfig.title = NSLocalizedString(@"View", @"Seafile");
    viewConfig.image = [UIImage systemImageNamed:@"chevron.right" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightRegular]];
    viewConfig.imagePlacement = NSDirectionalRectEdgeTrailing;
    viewConfig.imagePadding = 8;
    viewConfig.baseForegroundColor = secondaryText;
    viewConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 8, 10, 0);
    viewConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey,id> *(NSDictionary<NSAttributedStringKey,id> *incoming) {
        NSMutableDictionary *attrs = [incoming mutableCopy];
        attrs[NSFontAttributeName] = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:16 weight:UIFontWeightRegular]];
        return attrs;
    };
    _viewButton = [UIButton buttonWithConfiguration:viewConfig primaryAction:nil];
    _viewButton.configurationUpdateHandler = ^(UIButton *button) {
        UIButtonConfiguration *updated = button.configuration;
        updated.baseForegroundColor = button.enabled ? secondaryText : [SeafTheme tertiaryText];
        button.configuration = updated;
    };
    [_viewButton addTarget:self action:@selector(viewButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    [_viewButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_viewButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    _publishedRow = [[UIStackView alloc] initWithArrangedSubviews:@[publishedLabel, _viewButton]];
    _publishedRow.translatesAutoresizingMaskIntoConstraints = NO;
    _publishedRow.alignment = UIStackViewAlignmentCenter;
    _publishedRow.spacing = 12;

    UIView *publishedDivider = [self makeSectionDivider];
    [_publishedSectionView addSubview:_publishedRow];
    [_publishedSectionView addSubview:publishedDivider];

    NSLayoutConstraint *publishedMinHeight = [_publishedSectionView.heightAnchor constraintGreaterThanOrEqualToConstant:64.0];
    publishedMinHeight.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *publishedRowBottom = [_publishedRow.bottomAnchor constraintLessThanOrEqualToAnchor:publishedDivider.topAnchor constant:-12.0];
    publishedRowBottom.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *publishedRowTop = [_publishedRow.topAnchor constraintGreaterThanOrEqualToAnchor:_publishedSectionView.topAnchor constant:12.0];
    publishedRowTop.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *publishedDividerBottom = [publishedDivider.bottomAnchor constraintEqualToAnchor:_publishedSectionView.bottomAnchor];
    publishedDividerBottom.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *publishedDividerHeight = [publishedDivider.heightAnchor constraintEqualToConstant:1.0];
    publishedDividerHeight.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        publishedMinHeight,
        [_publishedRow.leadingAnchor constraintEqualToAnchor:_publishedSectionView.leadingAnchor],
        [_publishedRow.trailingAnchor constraintEqualToAnchor:_publishedSectionView.trailingAnchor],
        [_publishedRow.centerYAnchor constraintEqualToAnchor:_publishedSectionView.centerYAnchor],
        publishedRowTop,
        publishedRowBottom,
        [publishedDivider.leadingAnchor constraintEqualToAnchor:_publishedSectionView.leadingAnchor],
        [publishedDivider.trailingAnchor constraintEqualToAnchor:_publishedSectionView.trailingAnchor],
        publishedDividerBottom,
        publishedDividerHeight,
    ]];
    [_formStackView addArrangedSubview:_publishedSectionView];

    // Section 2: Customize URL
    UIView *urlSectionView = [[UIView alloc] init];
    urlSectionView.translatesAutoresizingMaskIntoConstraints = NO;

    _urlSectionLabel = [self labelWithText:NSLocalizedString(@"Customize URL", @"Seafile") size:16 weight:UIFontWeightRegular style:UIFontTextStyleBody color:primaryText];

    UIButtonConfiguration *copyConfig = [UIButtonConfiguration plainButtonConfiguration];
    copyConfig.title = NSLocalizedString(@"Copy link", @"Seafile");
    copyConfig.image = [UIImage systemImageNamed:@"square.on.square" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightRegular]];
    copyConfig.imagePlacement = NSDirectionalRectEdgeLeading;
    copyConfig.imagePadding = 8;
    copyConfig.baseForegroundColor = copyOrange;
    copyConfig.contentInsets = NSDirectionalEdgeInsetsMake(6, 4, 6, 0);
    copyConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey,id> *(NSDictionary<NSAttributedStringKey,id> *incoming) {
        NSMutableDictionary *attrs = [incoming mutableCopy];
        attrs[NSFontAttributeName] = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:16 weight:UIFontWeightMedium]];
        return attrs;
    };
    _urlCopyButton = [UIButton buttonWithConfiguration:copyConfig primaryAction:nil];
    _urlCopyButton.translatesAutoresizingMaskIntoConstraints = NO;
    _urlCopyButton.accessibilityLabel = NSLocalizedString(@"Copy link", @"Seafile");
    _urlCopyButton.configurationUpdateHandler = ^(UIButton *button) {
        UIButtonConfiguration *updated = button.configuration;
        updated.baseForegroundColor = button.enabled ? copyOrange : [SeafTheme tertiaryText];
        button.configuration = updated;
    };
    [_urlCopyButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_urlCopyButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_urlCopyButton addTarget:self action:@selector(copyButtonTapped:) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *urlHeading = [[UIStackView alloc] initWithArrangedSubviews:@[_urlSectionLabel, _urlCopyButton]];
    urlHeading.alignment = UIStackViewAlignmentCenter;
    urlHeading.spacing = 12;

    _urlCardView = [[UIView alloc] init];
    _urlCardView.translatesAutoresizingMaskIntoConstraints = NO;
    _urlCardView.layer.cornerRadius = 4.0;
    _urlCardView.layer.borderWidth = 1.0;
    _urlCardView.clipsToBounds = YES;
    _urlCardView.backgroundColor = SeafPublishSheetBackgroundColor();

    _prefixContainer = [[UIView alloc] init];
    _prefixContainer.translatesAutoresizingMaskIntoConstraints = NO;
    _prefixContainer.backgroundColor = SeafPublishPrefixBackgroundColor();
    [_prefixContainer addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(focusSuffixField)]];

    _prefixLabel = [self labelWithText:@"" size:16 weight:UIFontWeightRegular style:UIFontTextStyleBody color:secondaryText];
    _prefixLabel.lineBreakMode = NSLineBreakByCharWrapping;
    [_prefixContainer addSubview:_prefixLabel];

    _urlHorizontalSeparator = [[UIView alloc] init];
    _urlHorizontalSeparator.translatesAutoresizingMaskIntoConstraints = NO;
    _urlHorizontalSeparator.backgroundColor = SeafPublishBorderColor();

    _suffixTextField = [[UITextField alloc] init];
    _suffixTextField.translatesAutoresizingMaskIntoConstraints = NO;
    _suffixTextField.backgroundColor = SeafPublishSheetBackgroundColor();
    _suffixTextField.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:16 weight:UIFontWeightRegular] compatibleWithTraitCollection:self.traitCollection];
    _suffixTextField.adjustsFontForContentSizeCategory = YES;
    _suffixTextField.textColor = primaryText;
    _suffixTextField.tintColor = SeafPublishFocusBorderColor();
    // Keep the padding inside the text field so the entire row accepts taps.
    _suffixTextField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 16, 1)];
    _suffixTextField.leftView.userInteractionEnabled = NO;
    _suffixTextField.leftViewMode = UITextFieldViewModeAlways;
    _suffixRightSpacer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 16, 1)];
    _suffixRightSpacer.userInteractionEnabled = NO;
    _suffixTextField.rightView = _suffixRightSpacer;
    _suffixTextField.rightViewMode = UITextFieldViewModeAlways;
    _suffixTextField.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    _suffixTextField.accessibilityLabel = NSLocalizedString(@"Customize URL", @"Seafile");
    _suffixTextField.accessibilityHint = NSLocalizedString(@"Wiki URL requirements", @"Seafile");
    _suffixTextField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _suffixTextField.autocorrectionType = UITextAutocorrectionTypeNo;
    _suffixTextField.spellCheckingType = UITextSpellCheckingTypeNo;
    _suffixTextField.keyboardType = UIKeyboardTypeASCIICapable;
    _suffixTextField.clearButtonMode = UITextFieldViewModeNever;
    _suffixTextField.returnKeyType = UIReturnKeySend;
    _suffixTextField.delegate = self;
    [_suffixTextField addTarget:self action:@selector(suffixEditingChanged:) forControlEvents:UIControlEventEditingChanged];

    UIButtonConfiguration *clearConfig = [UIButtonConfiguration plainButtonConfiguration];
    clearConfig.image = [UIImage systemImageNamed:@"xmark" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightRegular]];
    clearConfig.baseForegroundColor = secondaryText;
    clearConfig.contentInsets = NSDirectionalEdgeInsetsMake(0, 14, 0, 16);
    _clearSuffixButton = [UIButton buttonWithConfiguration:clearConfig primaryAction:nil];
    _clearSuffixButton.frame = CGRectMake(0, 0, 44, 48);
    _clearSuffixButton.accessibilityLabel = NSLocalizedString(@"Clear", @"Seafile");
    [_clearSuffixButton addTarget:self action:@selector(clearSuffixTapped:) forControlEvents:UIControlEventTouchUpInside];

    [_urlCardView addSubview:_prefixContainer];
    [_urlCardView addSubview:_urlHorizontalSeparator];
    [_urlCardView addSubview:_suffixTextField];

    [NSLayoutConstraint activateConstraints:@[
        [_prefixContainer.topAnchor constraintEqualToAnchor:_urlCardView.topAnchor],
        [_prefixContainer.leadingAnchor constraintEqualToAnchor:_urlCardView.leadingAnchor],
        [_prefixContainer.trailingAnchor constraintEqualToAnchor:_urlCardView.trailingAnchor],
        [_prefixContainer.heightAnchor constraintGreaterThanOrEqualToConstant:48.0],
        [_prefixLabel.leadingAnchor constraintEqualToAnchor:_prefixContainer.leadingAnchor constant:16.0],
        [_prefixLabel.trailingAnchor constraintEqualToAnchor:_prefixContainer.trailingAnchor constant:-16.0],
        [_prefixLabel.centerYAnchor constraintEqualToAnchor:_prefixContainer.centerYAnchor],
        [_prefixLabel.topAnchor constraintGreaterThanOrEqualToAnchor:_prefixContainer.topAnchor constant:8.0],
        [_prefixLabel.bottomAnchor constraintLessThanOrEqualToAnchor:_prefixContainer.bottomAnchor constant:-8.0],
        [_urlHorizontalSeparator.topAnchor constraintEqualToAnchor:_prefixContainer.bottomAnchor],
        [_urlHorizontalSeparator.leadingAnchor constraintEqualToAnchor:_urlCardView.leadingAnchor],
        [_urlHorizontalSeparator.trailingAnchor constraintEqualToAnchor:_urlCardView.trailingAnchor],
        [_urlHorizontalSeparator.heightAnchor constraintEqualToConstant:1.0],
        [_suffixTextField.topAnchor constraintEqualToAnchor:_urlHorizontalSeparator.bottomAnchor],
        [_suffixTextField.leadingAnchor constraintEqualToAnchor:_urlCardView.leadingAnchor],
        [_suffixTextField.trailingAnchor constraintEqualToAnchor:_urlCardView.trailingAnchor],
        [_suffixTextField.bottomAnchor constraintEqualToAnchor:_urlCardView.bottomAnchor],
        [_suffixTextField.heightAnchor constraintGreaterThanOrEqualToConstant:48.0],
    ]];
    [self updateURLCardBorder];

    _urlTipLabel = [self labelWithText:NSLocalizedString(@"Wiki URL requirements", @"Seafile") size:14 weight:UIFontWeightRegular style:UIFontTextStyleSubheadline color:secondaryText];
    _urlTipLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _urlRequiredLabel = [self labelWithText:NSLocalizedString(@"URL is required", @"Seafile") size:14 weight:UIFontWeightRegular style:UIFontTextStyleSubheadline color:SeafPublishHintErrorColor()];
    _urlRequiredLabel.hidden = YES;

    UIStackView *urlGroup = [[UIStackView alloc] initWithArrangedSubviews:@[urlHeading, _urlCardView, _urlTipLabel, _urlRequiredLabel]];
    urlGroup.translatesAutoresizingMaskIntoConstraints = NO;
    urlGroup.axis = UILayoutConstraintAxisVertical;
    urlGroup.spacing = 8;
    [urlGroup setCustomSpacing:16 afterView:urlHeading];

    UIView *urlDivider = [self makeSectionDivider];
    [urlSectionView addSubview:urlGroup];
    [urlSectionView addSubview:urlDivider];
    [NSLayoutConstraint activateConstraints:@[
        [urlGroup.topAnchor constraintEqualToAnchor:urlSectionView.topAnchor constant:24.0],
        [urlGroup.leadingAnchor constraintEqualToAnchor:urlSectionView.leadingAnchor],
        [urlGroup.trailingAnchor constraintEqualToAnchor:urlSectionView.trailingAnchor],
        [urlGroup.bottomAnchor constraintEqualToAnchor:urlDivider.topAnchor constant:-24.0],
        [urlDivider.leadingAnchor constraintEqualToAnchor:urlSectionView.leadingAnchor],
        [urlDivider.trailingAnchor constraintEqualToAnchor:urlSectionView.trailingAnchor],
        [urlDivider.bottomAnchor constraintEqualToAnchor:urlSectionView.bottomAnchor],
        [urlDivider.heightAnchor constraintEqualToConstant:1.0],
    ]];
    [_formStackView addArrangedSubview:urlSectionView];

    // Section 3: SEO section (flat, hidden when unsupported by server)
    _seoContainer = [[UIView alloc] init];
    _seoContainer.translatesAutoresizingMaskIntoConstraints = NO;

    _seoTitleLabel = [self labelWithText:NSLocalizedString(@"SEO: Pre-render published pages", @"Seafile") size:16 weight:UIFontWeightMedium style:UIFontTextStyleBody color:primaryText];
    _seoTitleLabel.isAccessibilityElement = NO;
    _seoDescriptionLabel = [self labelWithText:NSLocalizedString(@"Pre-render published wiki pages on the server so search engines can index their content more reliably.", @"Seafile") size:14 weight:UIFontWeightRegular style:UIFontTextStyleSubheadline color:secondaryText];
    _seoDescriptionLabel.isAccessibilityElement = NO;

    _seoSwitch = [[UISwitch alloc] init];
    _seoSwitch.onTintColor = actionOrange;
    _seoSwitch.accessibilityLabel = _seoTitleLabel.text;
    _seoSwitch.accessibilityHint = _seoDescriptionLabel.text;
    [_seoSwitch addTarget:self action:@selector(seoSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [_seoSwitch setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_seoSwitch setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *seoText = [[UIStackView alloc] initWithArrangedSubviews:@[_seoTitleLabel, _seoDescriptionLabel]];
    seoText.axis = UILayoutConstraintAxisVertical;
    seoText.spacing = 8;

    BOOL accessibilitySize = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    _seoContentStack = [[UIStackView alloc] initWithArrangedSubviews:@[seoText, _seoSwitch]];
    _seoContentStack.translatesAutoresizingMaskIntoConstraints = NO;
    _seoContentStack.alignment = UIStackViewAlignmentCenter;
    _seoContentStack.spacing = accessibilitySize ? 16.0 : 24.0;

    _seoSectionDivider = [self makeSectionDivider];
    [_seoContainer addSubview:_seoContentStack];
    [_seoContainer addSubview:_seoSectionDivider];

    NSLayoutConstraint *seoTop = [_seoContentStack.topAnchor constraintEqualToAnchor:_seoContainer.topAnchor constant:24.0];
    seoTop.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *seoBottom = [_seoContentStack.bottomAnchor constraintEqualToAnchor:_seoSectionDivider.topAnchor constant:-24.0];
    seoBottom.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *seoDividerBottom = [_seoSectionDivider.bottomAnchor constraintEqualToAnchor:_seoContainer.bottomAnchor];
    seoDividerBottom.priority = UILayoutPriorityRequired - 1;
    NSLayoutConstraint *seoDividerHeight = [_seoSectionDivider.heightAnchor constraintEqualToConstant:1.0];
    seoDividerHeight.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[
        seoTop,
        [_seoContentStack.leadingAnchor constraintEqualToAnchor:_seoContainer.leadingAnchor],
        [_seoContentStack.trailingAnchor constraintEqualToAnchor:_seoContainer.trailingAnchor],
        seoBottom,
        [_seoSectionDivider.leadingAnchor constraintEqualToAnchor:_seoContainer.leadingAnchor],
        [_seoSectionDivider.trailingAnchor constraintEqualToAnchor:_seoContainer.trailingAnchor],
        seoDividerBottom,
        seoDividerHeight,
    ]];

    [_formStackView addArrangedSubview:_seoContainer];
    [_scrollView addSubview:_formStackView];
    [self.view addSubview:_scrollView];
}

- (void)setupFooter
{
    _footerView = [[UIView alloc] init];
    _footerView.translatesAutoresizingMaskIntoConstraints = NO;

    _secondaryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _secondaryButton.translatesAutoresizingMaskIntoConstraints = NO;
    _secondaryButton.backgroundColor = UIColor.clearColor;
    _secondaryButton.layer.cornerRadius = 4.0;
    _secondaryButton.layer.borderWidth = 1.0;
    [_secondaryButton setTitleColor:SeafPublishPrimaryTextColor() forState:UIControlStateNormal];
    [_secondaryButton setTitleColor:[SeafTheme tertiaryText] forState:UIControlStateDisabled];
    _secondaryButton.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:14 weight:UIFontWeightRegular] compatibleWithTraitCollection:self.traitCollection];
    _secondaryButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    _secondaryButton.contentEdgeInsets = UIEdgeInsetsMake(8, 12, 8, 12);
    [_secondaryButton addTarget:self action:@selector(secondaryButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    [self updateSecondaryButtonBorder];

    _primaryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _primaryButton.translatesAutoresizingMaskIntoConstraints = NO;
    _primaryButton.backgroundColor = SeafPublishActionOrangeColor();
    _primaryButton.layer.cornerRadius = 4.0;
    [_primaryButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [_primaryButton setTitleColor:UIColor.whiteColor forState:UIControlStateDisabled];
    _primaryButton.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:14 weight:UIFontWeightRegular] compatibleWithTraitCollection:self.traitCollection];
    _primaryButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    _primaryButton.contentEdgeInsets = UIEdgeInsetsMake(8, 12, 8, 12);
    [_primaryButton addTarget:self action:@selector(primaryButtonTapped:) forControlEvents:UIControlEventTouchUpInside];

    BOOL accessibilitySize = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    _footerStackView = [[UIStackView alloc] initWithArrangedSubviews:@[_secondaryButton, _primaryButton]];
    _footerStackView.translatesAutoresizingMaskIntoConstraints = NO;
    _footerStackView.axis = accessibilitySize ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
    _footerStackView.distribution = UIStackViewDistributionFillEqually;
    _footerStackView.spacing = 8.0;
    [_footerView addSubview:_footerStackView];

    // Keep the footer's measured height while neither action is available.
    _loadStatusButton = [UIButton buttonWithConfiguration:[UIButtonConfiguration plainButtonConfiguration] primaryAction:nil];
    _loadStatusButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_loadStatusButton addTarget:self action:@selector(loadPublishInfo) forControlEvents:UIControlEventTouchUpInside];
    [_footerView addSubview:_loadStatusButton];
    [self.view addSubview:_footerView];
}

- (void)setupConstraints
{
    // A content-sized header must not absorb the scroll view's available height.
    // Keep the default height soft so accessibility text can grow the header.
    NSLayoutConstraint *headerHeight = [_headerView.heightAnchor constraintEqualToConstant:48];
    headerHeight.priority = UILayoutPriorityDefaultLow;
    headerHeight.active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [_headerView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:16],
        [_headerView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_headerView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_headerView.heightAnchor constraintGreaterThanOrEqualToConstant:48],
        [_closeButton.trailingAnchor constraintEqualToAnchor:_headerView.trailingAnchor constant:-8],
        [_closeButton.centerYAnchor constraintEqualToAnchor:_headerView.centerYAnchor],
        [_closeButton.widthAnchor constraintEqualToConstant:48],
        [_closeButton.heightAnchor constraintEqualToConstant:48],
        [_titleLabel.centerXAnchor constraintEqualToAnchor:_headerView.centerXAnchor],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:_headerView.centerYAnchor],
        [_titleLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_headerView.leadingAnchor constant:64],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_closeButton.leadingAnchor constant:-4],
        [_titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:_headerView.topAnchor constant:8],
        [_titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:_headerView.bottomAnchor constant:-8],
        [_scrollView.topAnchor constraintEqualToAnchor:_headerView.bottomAnchor constant:16],
        [_scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:_footerView.topAnchor],
        [_formStackView.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [_formStackView.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor constant:24],
        [_formStackView.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor constant:-24],
        [_formStackView.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor constant:-24],
        [_formStackView.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor constant:-48],
        [_footerView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_footerView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_footerView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_footerStackView.topAnchor constraintEqualToAnchor:_footerView.topAnchor constant:24],
        [_footerStackView.leadingAnchor constraintEqualToAnchor:_footerView.leadingAnchor constant:24],
        [_footerStackView.trailingAnchor constraintEqualToAnchor:_footerView.trailingAnchor constant:-24],
        [_footerStackView.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-14],
        [_loadStatusButton.leadingAnchor constraintEqualToAnchor:_footerStackView.leadingAnchor],
        [_loadStatusButton.trailingAnchor constraintEqualToAnchor:_footerStackView.trailingAnchor],
        [_loadStatusButton.centerYAnchor constraintEqualToAnchor:_footerStackView.centerYAnchor],
        [_loadStatusButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [_primaryButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [_secondaryButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
    ]];
}

- (UIView *)makeSectionDivider
{
    UIView *line = [[UIView alloc] init];
    line.translatesAutoresizingMaskIntoConstraints = NO;
    line.backgroundColor = SeafPublishDividerColor();
    return line;
}

#pragma mark - State & UI Refresh

- (BOOL)isLoadingPublishInfo
{
    return self.publishInfoState == SeafPublishInfoLoading || self.publishInfoState == SeafPublishInfoSlow;
}

- (BOOL)canEditPublishInfo
{
    return self.publishInfoState == SeafPublishInfoReady && !self.isSubmitting &&
           [self.accountIdentifier isEqualToString:self.connection.accountIdentifier];
}

- (void)updateLoadStatus
{
    BOOL ready = self.publishInfoState == SeafPublishInfoReady;
    BOOL replacingRetry = ready && self.loadStatusButton.enabled && !self.loadStatusButton.hidden;
    self.loadStatusButton.hidden = ready;
    UIButtonConfiguration *config = self.loadStatusButton.configuration;
    config.showsActivityIndicator = [self isLoadingPublishInfo];
    if (ready) {
        self.loadStatusButton.enabled = NO;
        self.loadStatusButton.configuration = config;
        if (replacingRetry) {
            // The retry target overlaps both actions. Ignore touches until the new buttons are visible.
            self.footerStackView.userInteractionEnabled = NO;
            [UIView animateWithDuration:0.2 animations:^{
                self.footerStackView.alpha = 1;
            } completion:^(BOOL finished) {
                self.footerStackView.userInteractionEnabled = YES;
            }];
        } else {
            self.footerStackView.alpha = 1;
        }
        return;
    }

    self.footerStackView.alpha = 0;
    BOOL slow = self.publishInfoState == SeafPublishInfoSlow;
    BOOL retry = slow || self.publishInfoState == SeafPublishInfoFailed;
    config.imagePadding = 8;
    config.baseForegroundColor = retry ? SeafPublishActionOrangeColor() : SeafPublishSecondaryTextColor();
    if (slow) {
        config.title = NSLocalizedString(@"Retry", @"Seafile");
    } else if ([self isLoadingPublishInfo]) {
        config.title = NSLocalizedString(@"Loading...", @"Seafile");
    } else {
        config.title = retry ? NSLocalizedString(@"Load failed, tap to retry", @"Seafile") : NSLocalizedString(@"Load failed", @"Seafile");
    }
    self.loadStatusButton.configuration = config;
    self.loadStatusButton.enabled = retry;
}

- (void)refreshUIAnimatedDetents:(BOOL)animatedDetents
{
    self.prefixLabel.text = [self.wiki publicUrlPrefixWithServerAddress:self.connection.address];
    if (!self.hasUserEditedSuffix) {
        self.suffixTextField.text = [self.wiki effectivePublicUrlSuffixWithServerAddress:self.connection.address] ?: @"";
    }
    if (!self.hasUserToggledSEO) {
        self.seoSwitch.on = self.wiki.enableServerRender;
    }
    BOOL showSEO = self.wiki.supportsServerRender;
    BOOL seoVisibilityChanged = (self.seoContainer.hidden == showSEO);
    self.seoContainer.hidden = !showSEO;
    BOOL published = self.wiki.isPublished;
    BOOL publishedRowChanged = (self.publishedSectionView.hidden == published);
    self.publishedSectionView.hidden = !published;
    BOOL hasLiveURL = (published && [self.wiki resolvedPublicUrlWithServerAddress:self.connection.address].length > 0);
    self.viewButton.hidden = !hasLiveURL;
    NSString *placeholder = published
        ? NSLocalizedString(@"Enter a URL suffix", @"Seafile")
        : NSLocalizedString(@"Enter a custom path", @"Seafile");
    self.suffixTextField.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:placeholder
            attributes:@{NSForegroundColorAttributeName: SeafPublishPlaceholderColor()}];
    self.secondaryButton.hidden = !published;
    [self.secondaryButton setTitle:NSLocalizedString(@"Unpublish", @"Seafile") forState:UIControlStateNormal];
    [self.primaryButton setTitle:published ? NSLocalizedString(@"Republish", @"Seafile") : NSLocalizedString(@"Publish", @"Seafile") forState:UIControlStateNormal];
    [self updateLoadStatus];
    [self updateActionStates];
    if (animatedDetents && (seoVisibilityChanged || publishedRowChanged)) {
        [self invalidateSheetDetentsIfNeeded];
    }
}

- (NSString *)trimmedSuffix
{
    return [self.suffixTextField.text ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

- (void)showRequiredURLMessage:(BOOL)show
{
    if (show == !self.urlRequiredLabel.hidden) return;
    self.urlRequiredLabel.hidden = !show;
    self.suffixTextField.accessibilityHint = show ? self.urlRequiredLabel.text : self.urlTipLabel.text;
    [self invalidateSheetDetentsIfNeeded];
    if (show) UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, self.urlRequiredLabel.text);
}

- (void)updateActionStates
{
    NSString *suffix = [self trimmedSuffix];
    BOOL hasText = (suffix.length > 0);
    BOOL hasRawText = (self.suffixTextField.text.length > 0);
    BOOL interactive = [self canEditPublishInfo];
    if (hasText) [self showRequiredURLMessage:NO];
    // Seahub allows copying the URL prefix even before a suffix is entered.
    self.urlCopyButton.enabled = interactive;
    self.urlCopyButton.alpha = 1.0;
    [self.urlCopyButton setNeedsUpdateConfiguration];
    self.primaryButton.enabled = (hasText && interactive);
    self.primaryButton.backgroundColor = SeafPublishActionOrangeColor();
    self.primaryButton.alpha = self.primaryButton.enabled ? 1.0 : 0.65;
    self.secondaryButton.enabled = interactive;
    self.secondaryButton.alpha = interactive ? 1.0 : 0.5;
    self.viewButton.enabled = interactive;
    self.closeButton.enabled = !self.isSubmitting;
    self.suffixTextField.enabled = interactive;
    UIView *desiredRightView = (hasRawText && interactive) ? self.clearSuffixButton : self.suffixRightSpacer;
    if (self.suffixTextField.rightView != desiredRightView) {
        self.suffixTextField.rightView = desiredRightView;
    }
    self.clearSuffixButton.enabled = interactive;
    self.seoSwitch.enabled = interactive;
    self.modalInPresentation = self.isSubmitting;
}

- (void)updateURLCardBorder
{
    BOOL focused = self.suffixTextField.isFirstResponder;
    self.urlCardView.layer.borderWidth = 1.0;
    UIColor *borderColor = focused ? SeafPublishFocusBorderColor() : SeafPublishBorderColor();
    self.urlCardView.layer.borderColor = [borderColor resolvedColorWithTraitCollection:self.traitCollection].CGColor;
}

- (void)updateSecondaryButtonBorder
{
    self.secondaryButton.layer.borderColor = [SeafPublishBorderColor() resolvedColorWithTraitCollection:self.traitCollection].CGColor;
}

#pragma mark - Keyboard Handling

- (void)registerKeyboardObservers
{
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillChangeFrame:)
                                                 name:UIKeyboardWillChangeFrameNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(keyboardWillHide:)
                                                 name:UIKeyboardWillHideNotification
                                               object:nil];
}

- (void)keyboardWillChangeFrame:(NSNotification *)notification
{
    CGRect endFrameScreen = [notification.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect endFrameInView = [self.view convertRect:endFrameScreen fromView:nil];
    // Measure only actual overlap with scrollView so we don't double-pad when iOS shifts the sheet.
    CGRect intersection = CGRectIntersection(self.scrollView.frame, endFrameInView);
    CGFloat overlap = CGRectIsNull(intersection) ? 0.0 : CGRectGetHeight(intersection);
    [self applyScrollBottomInset:overlap fromNotification:notification];
}

- (void)keyboardWillHide:(NSNotification *)notification
{
    [self applyScrollBottomInset:0.0 fromNotification:notification];
}

- (void)applyScrollBottomInset:(CGFloat)bottomInset fromNotification:(NSNotification *)notification
{
    NSTimeInterval duration = [notification.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    UIViewAnimationOptions options = ([notification.userInfo[UIKeyboardAnimationCurveUserInfoKey] unsignedIntegerValue] << 16);
    [UIView animateWithDuration:duration delay:0 options:options animations:^{
        UIEdgeInsets inset = self.scrollView.contentInset;
        inset.bottom = bottomInset;
        self.scrollView.contentInset = inset;
        self.scrollView.verticalScrollIndicatorInsets = inset;
    } completion:nil];
}

- (void)dismissKeyboard
{
    [self.view endEditing:YES];
}

#pragma mark - UITextFieldDelegate

- (void)textFieldDidBeginEditing:(UITextField *)textField
{
    self.hasAutoFocused = YES;
    [self updateURLCardBorder];
}

- (void)textFieldDidEndEditing:(UITextField *)textField
{
    [self updateURLCardBorder];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField
{
    [self submitPublishRequest];
    return NO;
}

#pragma mark - Actions

- (void)suffixEditingChanged:(UITextField *)sender
{
    self.hasUserEditedSuffix = YES;
    [self updateActionStates];
}

- (void)clearSuffixTapped:(id)sender
{
    if (![self canEditPublishInfo]) return;
    self.suffixTextField.text = @"";
    self.hasUserEditedSuffix = YES;
    [self updateActionStates];
}

- (void)seoSwitchChanged:(UISwitch *)sender
{
    self.hasUserToggledSEO = YES;
}

- (void)closeButtonTapped:(id)sender
{
    if (self.isSubmitting) return;
    [self cancelPublishInfoLoad];
    // A close tap is final even if UIKit hasn't delivered viewDidAppear: yet.
    self.publishInfoState = SeafPublishInfoUnavailable;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewButtonTapped:(id)sender
{
    if (![self canEditPublishInfo]) return;
    NSString *publicUrl = [self.wiki resolvedPublicUrlWithServerAddress:self.connection.address];
    if (publicUrl.length == 0) return;

    [self dismissKeyboard];
    SeafWikiInfo *wiki = self.wiki;
    void (^onView)(SeafWikiInfo *, NSString *) = self.onViewPublishedWiki;
    [self dismissViewControllerAnimated:YES completion:^{
        if (onView) {
            onView(wiki, publicUrl);
        }
    }];
}

- (void)copyButtonTapped:(id)sender
{
    if (![self canEditPublishInfo]) return;
    [UIPasteboard generalPasteboard].string = [self.prefixLabel.text stringByAppendingString:[self trimmedSuffix]];
    [SVProgressHUD showSuccessWithStatus:NSLocalizedString(@"Link copied", @"Seafile")];
}

- (void)secondaryButtonTapped:(id)sender
{
    if (![self canEditPublishInfo]) return;
    if (self.wiki.isPublished) {
        [self executeUnpublishRequest];
    } else {
        [self closeButtonTapped:sender];
    }
}

- (void)primaryButtonTapped:(id)sender
{
    [self submitPublishRequest];
}

#pragma mark - Networking

- (void)cancelPublishInfoLoad
{
    if (![self isLoadingPublishInfo]) return;
    self.publishInfoState = SeafPublishInfoIdle;
    [self.publishInfoTask cancel];
    self.publishInfoTask = nil;
}

- (void)loadPublishInfo
{
    if (self.publishInfoState == SeafPublishInfoSlow) [self cancelPublishInfoLoad];
    if (self.publishInfoState != SeafPublishInfoIdle && self.publishInfoState != SeafPublishInfoFailed) return;
    if (self.wiki.wikiId.length == 0 || ![self.accountIdentifier isEqualToString:self.connection.accountIdentifier]) {
        self.publishInfoState = SeafPublishInfoUnavailable;
        [self refreshUIAnimatedDetents:NO];
        return;
    }
    self.publishInfoState = SeafPublishInfoLoading;
    [self refreshUIAnimatedDetents:NO];

    NSUInteger generation = ++self.publishInfoGeneration;
    self.publishInfoStartedAt = CACurrentMediaTime();
    NSString *url = [NSString stringWithFormat:@"%@/wiki2/%@/publish/", API_URL_V21, self.wiki.wikiId];
    __weak typeof(self) weakSelf = self;
    self.publishInfoTask = [self.connection sendRequest:url success:^(NSURLRequest *req, NSHTTPURLResponse *resp, id JSON) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishPublishInfoLoad:generation response:resp JSON:JSON];
        });
    } failure:^(NSURLRequest *req, NSHTTPURLResponse *resp, id JSON, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf finishPublishInfoLoad:generation response:resp JSON:nil];
        });
    }];
    // Offer retry without discarding a slow, otherwise valid response.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPublishInfoRetryDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf.publishInfoGeneration != generation || strongSelf.publishInfoState != SeafPublishInfoLoading) return;
        strongSelf.publishInfoState = SeafPublishInfoSlow;
        [strongSelf updateLoadStatus];
    });
}

- (void)finishPublishInfoLoad:(NSUInteger)generation response:(NSHTTPURLResponse *)response JSON:(id)JSON
{
    // Only the first completion of the current attempt may mutate the shared wiki.
    if (![self isLoadingPublishInfo] || self.publishInfoGeneration != generation) return;
    self.publishInfoTask = nil;
    BOOL sameAccount = [self.accountIdentifier isEqualToString:self.connection.accountIdentifier];
    BOOL loaded = sameAccount && [self applyPublishInfo:JSON];
    if (!sameAccount) {
        self.publishInfoState = SeafPublishInfoUnavailable;
    } else if (loaded || [self supportsWriteOnlyPublishEndpoint:response]) {
        self.publishInfoState = SeafPublishInfoReady;
    } else {
        BOOL denied = response.statusCode == 401 || response.statusCode == 403;
        self.publishInfoState = denied ? SeafPublishInfoUnavailable : SeafPublishInfoFailed;
    }
    [self refreshUIAnimatedDetents:YES];
    if (loaded && self.onPublishInfoLoaded) {
        self.onPublishInfoLoaded(self.wiki, self.publishInfoStartedAt);
    }
    [self autoFocusIfReady];
}

- (BOOL)supportsWriteOnlyPublishEndpoint:(NSHTTPURLResponse *)response
{
    // Only trust cached metadata when the endpoint explicitly allows writes
    // without GET. A 404 can also mean the wiki no longer exists.
    if (response.statusCode != 405) return NO;
    NSString *allow = [response valueForHTTPHeaderField:@"Allow"];
    NSArray *methods = [allow.uppercaseString componentsSeparatedByCharactersInSet:
                        [NSCharacterSet characterSetWithCharactersInString:@", \t"]];
    return [methods containsObject:@"POST"] && [methods containsObject:@"DELETE"] && ![methods containsObject:@"GET"];
}

- (BOOL)applyPublishInfo:(id)JSON
{
    if (![JSON isKindOfClass:NSDictionary.class]) return NO;
    NSString *suffix = JSON[@"publish_url"];
    // An empty string explicitly means unpublished. A missing or invalid key does not.
    if (![suffix isKindOfClass:NSString.class]) return NO;
    if (suffix.length && ![suffix stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length) {
        return NO;
    }
    id render = JSON[@"enable_server_render"];
    BOOL hasRender = render && render != NSNull.null;
    if ([render isKindOfClass:NSString.class]) render = [render lowercaseString];
    if (hasRender && ![@[@YES, @NO, @"true", @"false", @"1", @"0"] containsObject:render]) return NO;

    // Merge the server state even when the form contains a draft. The UI refresh
    // protects each edited field independently.
    if (hasRender) self.wiki.supportsServerRender = YES;
    [self.wiki updatePublishStateWithSuffix:suffix
                        enableServerRender:hasRender ? [render boolValue] : self.wiki.enableServerRender
                             serverAddress:self.connection.address];
    return YES;
}

- (void)submitPublishRequest
{
    if (![self canEditPublishInfo] || self.wiki.wikiId.length == 0) return;
    NSString *suffix = [self trimmedSuffix];
    // Return can reach this path while Submit is disabled. All other validation
    // belongs to the server, including length, allowed characters and uniqueness.
    if (suffix.length == 0) {
        self.suffixTextField.text = @"";
        [self showRequiredURLMessage:YES];
        return;
    }

    [self dismissKeyboard];
    self.isSubmitting = YES;
    [self updateActionStates];
    [SVProgressHUD showWithStatus:NSLocalizedString(@"Publishing...", @"Seafile")];

    BOOL sentServerRender = self.wiki.supportsServerRender;
    BOOL desiredServerRender = self.seoSwitch.isOn;
    NSString *url = [NSString stringWithFormat:@"%@/wiki2/%@/publish/", API_URL_V21, self.wiki.wikiId];
    NSString *form = [self.class publishFormBodyWithSuffix:suffix
                                      supportsServerRender:sentServerRender
                                        enableServerRender:desiredServerRender];

    __weak typeof(self) weakSelf = self;
    [self.connection sendPost:url form:form
                      success:^(NSURLRequest *req, NSHTTPURLResponse *resp, id JSON) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;

            NSString *finalSuffix = suffix;
            BOOL finalSR = desiredServerRender;
            if ([JSON isKindOfClass:[NSDictionary class]]) {
                id respUrl = ((NSDictionary *)JSON)[@"publish_url"];
                if ([respUrl isKindOfClass:[NSString class]] && [(NSString *)respUrl length] > 0) {
                    finalSuffix = (NSString *)respUrl;
                }
                id respSR = ((NSDictionary *)JSON)[@"enable_server_render"];
                if (respSR != nil && ![respSR isKindOfClass:[NSNull class]]) {
                    strongSelf.wiki.supportsServerRender = YES;
                    finalSR = [respSR boolValue];
                }
            }
            [strongSelf.wiki updatePublishStateWithSuffix:finalSuffix
                                       enableServerRender:finalSR
                                            serverAddress:strongSelf.connection.address];

            // Keep the sheet locked through dismissal to prevent a second submission.
            [SVProgressHUD showSuccessWithStatus:NSLocalizedString(@"Wiki published", @"Seafile")];
            if (strongSelf.onPublishStateChanged) {
                strongSelf.onPublishStateChanged(strongSelf.wiki);
            }
            [strongSelf dismissViewControllerAnimated:YES completion:nil];
        });
    } failure:^(NSURLRequest *req, NSHTTPURLResponse *resp, id JSON, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;

            strongSelf.isSubmitting = NO;
            [strongSelf updateActionStates];
            NSString *msg = [strongSelf.class errorMessageFromJSON:JSON
                                                             error:err
                                                          fallback:NSLocalizedString(@"Failed to publish wiki", @"Seafile")];
            [SVProgressHUD showErrorWithStatus:msg];

            // Skip list refresh on explicit 4xx rejection; reconcile on timeout/network/5xx.
            BOOL isExplicitClientReject = (resp != nil && resp.statusCode >= 400 && resp.statusCode < 500);
            if (!isExplicitClientReject && strongSelf.onPublishStateChanged) {
                strongSelf.onPublishStateChanged(strongSelf.wiki);
            }
        });
    }];
}

- (void)executeUnpublishRequest
{
    if (![self canEditPublishInfo] || !self.wiki.isPublished || self.wiki.wikiId.length == 0) return;

    [self dismissKeyboard];
    self.isSubmitting = YES;
    [self updateActionStates];
    [SVProgressHUD showWithStatus:NSLocalizedString(@"Processing...", @"Seafile")];

    NSString *url = [NSString stringWithFormat:@"%@/wiki2/%@/publish/", API_URL_V21, self.wiki.wikiId];
    __weak typeof(self) weakSelf = self;
    [self.connection sendDelete:url
                        success:^(NSURLRequest *req, NSHTTPURLResponse *resp, id JSON) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;

            [strongSelf.wiki updatePublishStateWithSuffix:nil
                                       enableServerRender:NO
                                            serverAddress:strongSelf.connection.address];
            [SVProgressHUD showSuccessWithStatus:NSLocalizedString(@"Wiki unpublished", @"Seafile")];
            if (strongSelf.onPublishStateChanged) {
                strongSelf.onPublishStateChanged(strongSelf.wiki);
            }
            [strongSelf dismissViewControllerAnimated:YES completion:nil];
        });
    } failure:^(NSURLRequest *req, NSHTTPURLResponse *resp, id JSON, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;

            strongSelf.isSubmitting = NO;
            [strongSelf updateActionStates];
            NSString *msg = [strongSelf.class errorMessageFromJSON:JSON
                                                             error:err
                                                          fallback:NSLocalizedString(@"Failed to unpublish wiki", @"Seafile")];
            [SVProgressHUD showErrorWithStatus:msg];

            BOOL isExplicitClientReject = (resp != nil && resp.statusCode >= 400 && resp.statusCode < 500);
            if (!isExplicitClientReject && strongSelf.onPublishStateChanged) {
                strongSelf.onPublishStateChanged(strongSelf.wiki);
            }
        });
    }];
}

@end
