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

static UIColor *SeafPublishPrimaryTextColor(void)
{
    // The accent fill stays orange in both appearances. Use dark text for extra contrast.
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
        BOOL useDarkText = traits.userInterfaceStyle == UIUserInterfaceStyleDark ||
                           traits.accessibilityContrast == UIAccessibilityContrastHigh;
        return useDarkText ? UIColor.blackColor : UIColor.whiteColor;
    }];
}

static UIColor *SeafPublishSuccessColor(void)
{
    return SeafPublishDynamicColor(
        [UIColor colorWithRed:47.0/255.0 green:117.0/255.0 blue:82.0/255.0 alpha:1.0],
        [UIColor colorWithRed:128.0/255.0 green:199.0/255.0 blue:160.0/255.0 alpha:1.0]);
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

@property (nonatomic, strong) UILabel *introLabel;
@property (nonatomic, strong) UIStackView *publishedRow;
@property (nonatomic, strong) UILabel *characterCountLabel;
@property (nonatomic, strong) UILabel *urlSectionLabel;
@property (nonatomic, strong) UIView *urlCardView;
@property (nonatomic, strong) UIView *prefixContainer;
@property (nonatomic, strong) UILabel *prefixLabel;
@property (nonatomic, strong) UIView *urlHorizontalSeparator;
@property (nonatomic, strong) UITextField *suffixTextField;
@property (nonatomic, strong) UIButton *urlCopyButton;
@property (nonatomic, strong) UILabel *urlTipLabel;
@property (nonatomic, strong) UILabel *urlRequiredLabel;

@property (nonatomic, strong) UIStackView *seoContainer;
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
    sheet.preferredCornerRadius = 26.0;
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
    CGFloat contentWidth = MAX(1.0, width - 40.0);
    CGSize targetSize = CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height);
    CGFloat formHeight = [self.formStackView systemLayoutSizeFittingSize:targetSize
                                           withHorizontalFittingPriority:UILayoutPriorityRequired
                                                 verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    CGFloat footerContentHeight = [self.footerStackView systemLayoutSizeFittingSize:targetSize
                                                    withHorizontalFittingPriority:UILayoutPriorityRequired
                                                          verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    CGFloat headerHeight = 14.0 + [self.headerView systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
                                                    withHorizontalFittingPriority:UILayoutPriorityRequired
                                                          verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    CGFloat scrollPadding = 0.0;
    CGFloat footerPadding = 18.0 + 8.0;
    // A phone detent excludes the bottom safe area; UIKit adds it to the sheet.
    CGFloat bottomSafeArea = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad ? self.view.safeAreaInsets.bottom : 0;
    return ceil(headerHeight + scrollPadding + formHeight + footerPadding + footerContentHeight + bottomSafeArea);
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
    self.view.backgroundColor = [SeafTheme groupedSurface];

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
    }
    if (![self.traitCollection.preferredContentSizeCategory isEqualToString:previousTraitCollection.preferredContentSizeCategory]) {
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
    UIImageSymbolConfiguration *closeConfig = [[UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightRegular]
        configurationByApplyingConfiguration:[UIImageSymbolConfiguration configurationWithPaletteColors:@[[SeafTheme secondaryText], [SeafTheme fill]]]];
    [_closeButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill" withConfiguration:closeConfig] forState:UIControlStateNormal];
    _closeButton.accessibilityLabel = NSLocalizedString(@"Close", @"Seafile");
    [_closeButton addTarget:self action:@selector(closeButtonTapped:) forControlEvents:UIControlEventTouchUpInside];

    _titleLabel = [self labelWithText:NSLocalizedString(@"Publish Wiki", @"Seafile") size:17 weight:UIFontWeightSemibold style:UIFontTextStyleHeadline color:[SeafTheme primaryText]];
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
    _formStackView.spacing = 18;

    UIColor *detailColor = [SeafTheme secondaryText];
    UIColor *accent = [SeafTheme accentOrange];
    _introLabel = [self labelWithText:NSLocalizedString(@"Anyone with the link can view this wiki after publishing.", @"Seafile") size:14 weight:UIFontWeightRegular style:UIFontTextStyleSubheadline color:detailColor];
    _introLabel.textAlignment = NSTextAlignmentCenter;
    [_formStackView addArrangedSubview:_introLabel];
    [_formStackView setCustomSpacing:20 afterView:_introLabel];

    UILabel *publishedLabel = [self labelWithText:NSLocalizedString(@"Published", @"Seafile") size:13 weight:UIFontWeightRegular style:UIFontTextStyleFootnote color:SeafPublishSuccessColor()];
    UIImageView *publishedIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:14]]];
    publishedIcon.tintColor = SeafPublishSuccessColor();
    publishedIcon.isAccessibilityElement = NO;
    UIStackView *publishedStatus = [[UIStackView alloc] initWithArrangedSubviews:@[publishedIcon, publishedLabel]];
    publishedStatus.alignment = UIStackViewAlignmentCenter;
    publishedStatus.spacing = 5;
    [publishedIcon setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIButtonConfiguration *viewConfig = [UIButtonConfiguration plainButtonConfiguration];
    viewConfig.title = NSLocalizedString(@"View", @"Seafile");
    viewConfig.image = [UIImage systemImageNamed:@"arrow.up.right" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightMedium]];
    viewConfig.imagePlacement = NSDirectionalRectEdgeTrailing;
    viewConfig.imagePadding = 4;
    viewConfig.baseForegroundColor = accent;
    viewConfig.contentInsets = NSDirectionalEdgeInsetsMake(14, 8, 14, 0);
    viewConfig.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey,id> *(NSDictionary<NSAttributedStringKey,id> *incoming) {
        NSMutableDictionary *attrs = [incoming mutableCopy];
        attrs[NSFontAttributeName] = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont systemFontOfSize:13]];
        return attrs;
    };
    _viewButton = [UIButton buttonWithConfiguration:viewConfig primaryAction:nil];
    [_viewButton addTarget:self action:@selector(viewButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    [_viewButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_viewButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    _publishedRow = [[UIStackView alloc] initWithArrangedSubviews:@[publishedStatus, _viewButton]];
    _publishedRow.alignment = UIStackViewAlignmentCenter;
    _publishedRow.spacing = 12;
    [_formStackView addArrangedSubview:_publishedRow];
    [_formStackView setCustomSpacing:12 afterView:_publishedRow];

    _urlSectionLabel = [self labelWithText:NSLocalizedString(@"Custom address", @"Seafile") size:14 weight:UIFontWeightMedium style:UIFontTextStyleSubheadline color:[SeafTheme primaryText]];
    _characterCountLabel = [self labelWithText:@"" size:13 weight:UIFontWeightRegular style:UIFontTextStyleFootnote color:detailColor];
    _characterCountLabel.isAccessibilityElement = NO;
    [_characterCountLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [_characterCountLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *urlHeading = [[UIStackView alloc] initWithArrangedSubviews:@[_urlSectionLabel, _characterCountLabel]];
    urlHeading.alignment = UIStackViewAlignmentCenter;
    urlHeading.spacing = 12;

    _urlCardView = [[UIView alloc] init];
    _urlCardView.translatesAutoresizingMaskIntoConstraints = NO;
    _urlCardView.layer.cornerRadius = 12;
    _urlCardView.clipsToBounds = YES;
    _urlCardView.backgroundColor = [SeafTheme primarySurface];
    _prefixLabel = [self labelWithText:@"" size:13 weight:UIFontWeightRegular style:UIFontTextStyleFootnote color:detailColor];
    _prefixLabel.lineBreakMode = NSLineBreakByCharWrapping;
    UIImageView *linkIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"link" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:14]]];
    linkIcon.translatesAutoresizingMaskIntoConstraints = NO;
    linkIcon.tintColor = detailColor;
    linkIcon.isAccessibilityElement = NO;
    _prefixContainer = [[UIView alloc] init];
    _prefixContainer.translatesAutoresizingMaskIntoConstraints = NO;
    [_prefixContainer addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(focusSuffixField)]];
    [_prefixContainer addSubview:linkIcon];
    [_prefixContainer addSubview:_prefixLabel];

    _suffixTextField = [[UITextField alloc] init];
    _suffixTextField.translatesAutoresizingMaskIntoConstraints = NO;
    _suffixTextField.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:17] compatibleWithTraitCollection:self.traitCollection];
    _suffixTextField.adjustsFontForContentSizeCategory = YES;
    _suffixTextField.textColor = [SeafTheme primaryText];
    _suffixTextField.tintColor = accent;
    _suffixTextField.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:NSLocalizedString(@"e.g. team-wiki", @"Seafile")
            attributes:@{NSForegroundColorAttributeName: [SeafTheme placeholderText]}];
    // Keep the padding inside the text field so the entire row accepts taps.
    _suffixTextField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 14, 1)];
    _suffixTextField.leftView.userInteractionEnabled = NO;
    _suffixTextField.leftViewMode = UITextFieldViewModeAlways;
    _suffixTextField.contentVerticalAlignment = UIControlContentVerticalAlignmentCenter;
    _suffixTextField.accessibilityLabel = NSLocalizedString(@"Custom address", @"Seafile");
    _suffixTextField.accessibilityHint = NSLocalizedString(@"Wiki URL requirements", @"Seafile");
    _suffixTextField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _suffixTextField.autocorrectionType = UITextAutocorrectionTypeNo;
    _suffixTextField.spellCheckingType = UITextSpellCheckingTypeNo;
    _suffixTextField.keyboardType = UIKeyboardTypeASCIICapable;
    _suffixTextField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _suffixTextField.returnKeyType = UIReturnKeySend;
    _suffixTextField.delegate = self;
    [_suffixTextField addTarget:self action:@selector(suffixEditingChanged:) forControlEvents:UIControlEventEditingChanged];

    UIButtonConfiguration *copyConfig = [UIButtonConfiguration plainButtonConfiguration];
    copyConfig.image = [UIImage systemImageNamed:@"doc.on.doc"];
    copyConfig.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:17
                                                                                                    weight:UIImageSymbolWeightRegular
                                                                                                     scale:UIImageSymbolScaleMedium];
    copyConfig.baseForegroundColor = accent;
    copyConfig.contentInsets = NSDirectionalEdgeInsetsMake(10, 12, 10, 12);
    _urlCopyButton = [UIButton buttonWithConfiguration:copyConfig primaryAction:nil];
    _urlCopyButton.translatesAutoresizingMaskIntoConstraints = NO;
    _urlCopyButton.accessibilityLabel = NSLocalizedString(@"Copy", @"Seafile");
    _urlCopyButton.configurationUpdateHandler = ^(UIButton *button) {
        UIButtonConfiguration *updated = button.configuration;
        updated.baseForegroundColor = button.enabled ? accent : [SeafTheme tertiaryText];
        button.configuration = updated;
    };
    [_urlCopyButton addTarget:self action:@selector(copyButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    UIView *copySeparator = [self makeHairlineSeparator];
    copySeparator.userInteractionEnabled = NO;
    [_urlCopyButton addSubview:copySeparator];
    UIStackView *inputRow = [[UIStackView alloc] initWithArrangedSubviews:@[_suffixTextField, _urlCopyButton]];
    inputRow.translatesAutoresizingMaskIntoConstraints = NO;
    inputRow.alignment = UIStackViewAlignmentFill;

    _urlHorizontalSeparator = [self makeHairlineSeparator];
    [_urlCardView addSubview:_prefixContainer];
    [_urlCardView addSubview:_urlHorizontalSeparator];
    [_urlCardView addSubview:inputRow];
    CGFloat hairline = 1.0 / UIScreen.mainScreen.scale;
    [NSLayoutConstraint activateConstraints:@[
        [linkIcon.topAnchor constraintEqualToAnchor:_prefixContainer.topAnchor constant:14],
        [linkIcon.leadingAnchor constraintEqualToAnchor:_prefixContainer.leadingAnchor constant:14],
        [linkIcon.widthAnchor constraintEqualToConstant:14],
        [linkIcon.heightAnchor constraintEqualToConstant:14],
        [_prefixLabel.topAnchor constraintEqualToAnchor:_prefixContainer.topAnchor constant:12],
        [_prefixLabel.bottomAnchor constraintEqualToAnchor:_prefixContainer.bottomAnchor constant:-12],
        [_prefixLabel.leadingAnchor constraintEqualToAnchor:linkIcon.trailingAnchor constant:8],
        [_prefixLabel.trailingAnchor constraintEqualToAnchor:_prefixContainer.trailingAnchor constant:-14],
        [_prefixContainer.topAnchor constraintEqualToAnchor:_urlCardView.topAnchor],
        [_prefixContainer.leadingAnchor constraintEqualToAnchor:_urlCardView.leadingAnchor],
        [_prefixContainer.trailingAnchor constraintEqualToAnchor:_urlCardView.trailingAnchor],
        [_urlHorizontalSeparator.topAnchor constraintEqualToAnchor:_prefixContainer.bottomAnchor],
        [_urlHorizontalSeparator.leadingAnchor constraintEqualToAnchor:_urlCardView.leadingAnchor constant:14],
        [_urlHorizontalSeparator.trailingAnchor constraintEqualToAnchor:_urlCardView.trailingAnchor],
        [_urlHorizontalSeparator.heightAnchor constraintEqualToConstant:hairline],
        [inputRow.topAnchor constraintEqualToAnchor:_urlHorizontalSeparator.bottomAnchor],
        [inputRow.leadingAnchor constraintEqualToAnchor:_urlCardView.leadingAnchor],
        [inputRow.trailingAnchor constraintEqualToAnchor:_urlCardView.trailingAnchor],
        [inputRow.bottomAnchor constraintEqualToAnchor:_urlCardView.bottomAnchor],
        [inputRow.heightAnchor constraintGreaterThanOrEqualToConstant:52],
        [_urlCopyButton.widthAnchor constraintEqualToConstant:44],
        [copySeparator.leadingAnchor constraintEqualToAnchor:_urlCopyButton.leadingAnchor],
        [copySeparator.centerYAnchor constraintEqualToAnchor:_urlCopyButton.centerYAnchor],
        [copySeparator.heightAnchor constraintEqualToConstant:24],
        [copySeparator.widthAnchor constraintEqualToConstant:hairline],
    ]];

    _urlTipLabel = [self labelWithText:NSLocalizedString(@"Wiki URL requirements", @"Seafile") size:13 weight:UIFontWeightRegular style:UIFontTextStyleFootnote color:detailColor];
    _urlRequiredLabel = [self labelWithText:NSLocalizedString(@"URL is required", @"Seafile") size:13 weight:UIFontWeightRegular style:UIFontTextStyleFootnote color:SeafPublishHintErrorColor()];
    _urlRequiredLabel.hidden = YES;
    UIStackView *urlGroup = [[UIStackView alloc] initWithArrangedSubviews:@[urlHeading, _urlCardView, _urlTipLabel, _urlRequiredLabel]];
    urlGroup.axis = UILayoutConstraintAxisVertical;
    urlGroup.spacing = 8;

    UIView *seoCard = [[UIView alloc] init];
    seoCard.translatesAutoresizingMaskIntoConstraints = NO;
    seoCard.backgroundColor = [SeafTheme primarySurface];
    seoCard.layer.cornerRadius = 12;
    _seoTitleLabel = [self labelWithText:NSLocalizedString(@"Search engine optimization", @"Seafile") size:16 weight:UIFontWeightRegular style:UIFontTextStyleBody color:[SeafTheme primaryText]];
    _seoTitleLabel.isAccessibilityElement = NO;
    _seoDescriptionLabel = [self labelWithText:NSLocalizedString(@"Pre-render public pages to help search engines index them.", @"Seafile") size:13 weight:UIFontWeightRegular style:UIFontTextStyleFootnote color:detailColor];
    _seoDescriptionLabel.isAccessibilityElement = NO;
    _seoSwitch = [[UISwitch alloc] init];
    _seoSwitch.onTintColor = accent;
    _seoSwitch.accessibilityLabel = _seoTitleLabel.text;
    _seoSwitch.accessibilityHint = _seoDescriptionLabel.text;
    [_seoSwitch addTarget:self action:@selector(seoSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    [_seoSwitch setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *seoText = [[UIStackView alloc] initWithArrangedSubviews:@[_seoTitleLabel, _seoDescriptionLabel]];
    seoText.axis = UILayoutConstraintAxisVertical;
    seoText.spacing = 5;
    UIStackView *seoContent = [[UIStackView alloc] initWithArrangedSubviews:@[seoText, _seoSwitch]];
    seoContent.translatesAutoresizingMaskIntoConstraints = NO;
    seoContent.alignment = UIStackViewAlignmentCenter;
    seoContent.spacing = 12;
    [seoContent.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    [seoCard addSubview:seoContent];
    NSLayoutConstraint *seoBottom = [seoContent.bottomAnchor constraintEqualToAnchor:seoCard.bottomAnchor constant:-15];
    seoBottom.priority = UILayoutPriorityRequired - 1; // Allow the server-unsupported section to collapse.
    [NSLayoutConstraint activateConstraints:@[
        [seoContent.topAnchor constraintEqualToAnchor:seoCard.topAnchor constant:15],
        [seoContent.leadingAnchor constraintEqualToAnchor:seoCard.leadingAnchor constant:14],
        [seoContent.trailingAnchor constraintEqualToAnchor:seoCard.trailingAnchor constant:-14],
        seoBottom,
    ]];
    _seoContainer = [[UIStackView alloc] initWithArrangedSubviews:@[seoCard]];
    _seoContainer.axis = UILayoutConstraintAxisVertical;
    [_formStackView addArrangedSubview:urlGroup];
    [_formStackView addArrangedSubview:_seoContainer];
    [_scrollView addSubview:_formStackView];
    [self.view addSubview:_scrollView];
}

- (void)setupFooter
{
    _footerView = [[UIView alloc] init];
    _footerView.translatesAutoresizingMaskIntoConstraints = NO;
    _primaryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _primaryButton.translatesAutoresizingMaskIntoConstraints = NO;
    [_primaryButton setTitleColor:SeafPublishPrimaryTextColor() forState:UIControlStateNormal];
    [_primaryButton setTitleColor:[SeafTheme secondaryText] forState:UIControlStateDisabled];
    _primaryButton.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleHeadline] scaledFontForFont:[UIFont systemFontOfSize:17 weight:UIFontWeightBold] compatibleWithTraitCollection:self.traitCollection];
    _primaryButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    _primaryButton.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    _primaryButton.layer.cornerRadius = 12;
    [_primaryButton addTarget:self action:@selector(primaryButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    _secondaryButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _secondaryButton.translatesAutoresizingMaskIntoConstraints = NO;
    _secondaryButton.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody] scaledFontForFont:[UIFont systemFontOfSize:15] compatibleWithTraitCollection:self.traitCollection];
    _secondaryButton.titleLabel.adjustsFontForContentSizeCategory = YES;
    _secondaryButton.contentEdgeInsets = UIEdgeInsetsMake(10, 10, 10, 10);
    [_secondaryButton addTarget:self action:@selector(secondaryButtonTapped:) forControlEvents:UIControlEventTouchUpInside];
    _footerStackView = [[UIStackView alloc] initWithArrangedSubviews:@[_primaryButton, _secondaryButton]];
    _footerStackView.translatesAutoresizingMaskIntoConstraints = NO;
    _footerStackView.axis = UILayoutConstraintAxisVertical;
    _footerStackView.spacing = 6;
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
    NSLayoutConstraint *headerHeight = [_headerView.heightAnchor constraintEqualToConstant:50];
    headerHeight.priority = UILayoutPriorityDefaultLow;
    headerHeight.active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [_headerView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:14],
        [_headerView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_headerView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_headerView.heightAnchor constraintGreaterThanOrEqualToConstant:50],
        [_closeButton.trailingAnchor constraintEqualToAnchor:_headerView.trailingAnchor constant:-12],
        [_closeButton.centerYAnchor constraintEqualToAnchor:_headerView.centerYAnchor],
        [_closeButton.widthAnchor constraintEqualToConstant:44],
        [_closeButton.heightAnchor constraintEqualToConstant:44],
        [_titleLabel.centerXAnchor constraintEqualToAnchor:_headerView.centerXAnchor],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:_headerView.centerYAnchor],
        [_titleLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_headerView.leadingAnchor constant:60],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_closeButton.leadingAnchor constant:-4],
        [_titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:_headerView.topAnchor constant:8],
        [_titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:_headerView.bottomAnchor constant:-8],
        [_scrollView.topAnchor constraintEqualToAnchor:_headerView.bottomAnchor],
        [_scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:_footerView.topAnchor],
        [_formStackView.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [_formStackView.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor constant:20],
        [_formStackView.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor constant:-20],
        [_formStackView.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor],
        [_formStackView.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor constant:-40],
        [_footerView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_footerView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [_footerView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_footerStackView.topAnchor constraintEqualToAnchor:_footerView.topAnchor constant:18],
        [_footerStackView.leadingAnchor constraintEqualToAnchor:_footerView.leadingAnchor constant:20],
        [_footerStackView.trailingAnchor constraintEqualToAnchor:_footerView.trailingAnchor constant:-20],
        [_footerStackView.bottomAnchor constraintEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-8],
        [_loadStatusButton.leadingAnchor constraintEqualToAnchor:_footerStackView.leadingAnchor],
        [_loadStatusButton.trailingAnchor constraintEqualToAnchor:_footerStackView.trailingAnchor],
        [_loadStatusButton.centerYAnchor constraintEqualToAnchor:_footerStackView.centerYAnchor],
        [_loadStatusButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
        [_primaryButton.heightAnchor constraintGreaterThanOrEqualToConstant:50],
        [_secondaryButton.heightAnchor constraintGreaterThanOrEqualToConstant:44],
    ]];
}

- (UIView *)makeHairlineSeparator
{
    UIView *line = [[UIView alloc] init];
    line.translatesAutoresizingMaskIntoConstraints = NO;
    line.backgroundColor = [SeafTheme separator];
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
    config.baseForegroundColor = retry ? [SeafTheme accentOrange] : [SeafTheme secondaryText];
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
    BOOL publishedRowChanged = (self.publishedRow.hidden == published);
    self.introLabel.hidden = published;
    self.publishedRow.hidden = !published;
    BOOL hasLiveURL = (published && [self.wiki resolvedPublicUrlWithServerAddress:self.connection.address].length > 0);
    self.viewButton.hidden = !hasLiveURL;
    [self.secondaryButton setTitle:published ? NSLocalizedString(@"Unpublish", @"Seafile") : NSLocalizedString(@"Cancel", @"Seafile") forState:UIControlStateNormal];
    [self.secondaryButton setTitleColor:published ? UIColor.systemRedColor : [SeafTheme primaryText] forState:UIControlStateNormal];
    [self.primaryButton setTitle:published ? NSLocalizedString(@"Republish", @"Seafile") : NSLocalizedString(@"Submit", @"Seafile") forState:UIControlStateNormal];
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
    BOOL interactive = [self canEditPublishInfo];
    self.characterCountLabel.text = [NSString stringWithFormat:@"%lu / 30", (unsigned long)suffix.length];
    if (hasText) [self showRequiredURLMessage:NO];
    // Seahub allows copying the URL prefix even before a suffix is entered.
    self.urlCopyButton.enabled = interactive;
    self.urlCopyButton.alpha = 1.0;
    [self.urlCopyButton setNeedsUpdateConfiguration];
    self.primaryButton.enabled = (hasText && interactive);
    self.primaryButton.alpha = 1.0;
    self.primaryButton.backgroundColor = self.primaryButton.enabled ? [SeafTheme accentOrange] : [SeafTheme fill];
    self.secondaryButton.enabled = interactive;
    self.secondaryButton.alpha = interactive ? 1.0 : 0.5;
    self.viewButton.enabled = interactive;
    self.closeButton.enabled = !self.isSubmitting;
    self.suffixTextField.enabled = interactive;
    self.seoSwitch.enabled = interactive;
    self.modalInPresentation = self.isSubmitting;
}

- (void)updateURLCardBorder
{
    BOOL focused = self.suffixTextField.isFirstResponder;
    self.urlCardView.layer.borderWidth = focused ? 1.0 : 0.0;
    self.urlCardView.layer.borderColor = focused ? [[SeafTheme accentOrange] resolvedColorWithTraitCollection:self.traitCollection].CGColor : nil;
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
