//
//  SeafUploadDestinationViewController.m
//  seafilePro
//
//  Shared destination picker UI used by Share Extension, Action Extension,
//  and main-app external file import Sheet.
//

#import "SeafUploadDestinationViewController.h"
#import "SeafUploadDestinationDirViewController.h"
#import "SeafUploadDestinationStarredViewController.h"
#import "SeafUploadDestinationRecentViewController.h"
#import "SeafRecentDirsStore.h"
#import "SeafGlobal.h"
#import "SeafRepos.h"
#import "SeafConnection.h"
#import "SeafTheme.h"
#import "SeafNavigationBarStyler.h"
#import "UIViewController+Extend.h"
#import "Debug.h"
#import "Constants.h"
#import "ExtentedString.h"
#import "SeafFileOperationManager.h"

static NSString *const kShareLastRepoId = @"SeafShare_LastRepoId";
static NSString *const kShareLastPath = @"SeafShare_LastPath";
static NSString *const kShareLastAccount = @"SeafShare_LastAccount";
static NSString *const kShareLastPathsByAccount = @"SeafShare_LastPathsByAccount";

typedef NS_ENUM(NSInteger, SeafUploadDestTab) {
    SeafUploadDestTabLibraries = 0,
    SeafUploadDestTabStarred = 1,
    SeafUploadDestTabRecent = 2,
};

@interface SeafUploadDestinationViewController () <UINavigationControllerDelegate>

@property (nonatomic, strong, readwrite) SeafConnection *connection;
@property (nonatomic, copy) NSString *startRepoId;
@property (nonatomic, copy) NSString *startPath;

@property (nonatomic, strong) UIView *tabsBar;
@property (nonatomic, strong) NSArray<UIButton *> *tabButtons;
@property (nonatomic, strong) UIView *underlineView;
@property (nonatomic, strong) NSLayoutConstraint *underlineLeadingConstraint;
@property (nonatomic, strong) NSLayoutConstraint *underlineWidthConstraint;

@property (nonatomic, strong) UIView *contentContainerView;
@property (nonatomic, strong) UIView *cardContainerView;
@property (nonatomic, strong) UIView *listContainerView;
@property (nonatomic, strong) NSLayoutConstraint *listTopConstraint;

@property (nonatomic, strong) UIView *fixedReturnHeaderView;
@property (nonatomic, strong) NSLayoutConstraint *fixedReturnHeaderHeightConstraint;
@property (nonatomic, strong) UIImageView *returnIcon;
@property (nonatomic, strong) UILabel *headerLabel;
@property (nonatomic, strong) UILabel *currentPathLabel;

@property (nonatomic, strong) NSLayoutConstraint *tabsBarHeightConstraint;

@property (nonatomic, strong) UINavigationController *childNavController;
@property (nonatomic, strong) SeafUploadDestinationDirViewController *rootDirController;
@property (nonatomic, strong) SeafUploadDestinationStarredViewController *starredVC;
@property (nonatomic, strong) SeafUploadDestinationRecentViewController *recentVC;

@property (nonatomic, assign) SeafUploadDestTab currentTab;

@end

@implementation SeafUploadDestinationViewController

#pragma mark - Init

- (instancetype)initWithConnection:(SeafConnection *)connection {
    return [self initWithConnection:connection repoId:nil path:nil];
}

- (instancetype)initWithConnection:(SeafConnection *)connection repoId:(NSString *)repoId path:(NSString *)path {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _connection = connection;
        _startRepoId = [repoId copy];
        _startPath = [path copy];
        _leftButtonStyle = SeafUploadDestinationLeftButtonStyleBack;
    }
    return self;
}

#pragma mark - Shared Appearance

+ (void)applyOpaqueNavigationBarAppearanceToNavigationController:(UINavigationController *)navController {
    if (!navController) return;
    UINavigationBarAppearance *appearance = [UINavigationBarAppearance new];
    [appearance configureWithOpaqueBackground];
    UIColor *navBarColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        if (tc.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor secondarySystemBackgroundColor];
        }
        return [UIColor colorWithRed:249.0/255.0 green:249.0/255.0 blue:249.0/255.0 alpha:1.0];
    }];
    appearance.backgroundColor = navBarColor;
    navController.navigationBar.standardAppearance = appearance;
    navController.navigationBar.scrollEdgeAppearance = appearance;
}

#pragma mark - Lifecycle

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [SeafTheme primaryBackgroundColor];

    [self setupNavigationBar];
    [self setupTabsBar];
    [self setupContentContainer];
    [self setupFixedReturnHeader];
    [self setupContentBottomConstraint];

    self.currentTab = SeafUploadDestTabLibraries;
    [self showLibrariesTab];
    [self updateUnderlineForIndex:SeafUploadDestTabLibraries];
}

#pragma mark - Navigation Bar

- (void)setupNavigationBar {
    self.title = @"Seafile";

    if (self.leftButtonStyle == SeafUploadDestinationLeftButtonStyleClose) {
        self.navigationItem.leftBarButtonItem = [SeafNavigationBarStyler createCloseButtonWithTarget:self
                                                                                            action:@selector(onLeftButtonTapped:)];
    } else {
        self.navigationItem.leftBarButtonItem = [SeafNavigationBarStyler createBackButtonWithTarget:self
                                                                                           action:@selector(onLeftButtonTapped:)
                                                                                            color:nil];
    }

    UIImageSymbolConfiguration *symbolConfig =
        [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightRegular];
    UIImage *folderIcon = [UIImage systemImageNamed:@"folder.badge.plus" withConfiguration:symbolConfig];
    UIBarButtonItem *plusItem = [[UIBarButtonItem alloc] initWithImage:folderIcon
                                                                 style:UIBarButtonItemStylePlain
                                                                target:self
                                                                action:@selector(onCreateFolder:)];
    plusItem.accessibilityLabel = NSLocalizedString(@"New folder", @"Seafile");
    if (@available(iOS 26.0, *)) {
        plusItem.sharesBackground = NO;
    }

    UIBarButtonItem *confirmItem = [[UIBarButtonItem alloc] initWithTitle:NSLocalizedString(@"OK", @"Seafile")
                                                                    style:UIBarButtonItemStyleDone
                                                                   target:self
                                                                   action:@selector(onConfirm:)];
    confirmItem.tintColor = [UIColor colorWithRed:0.22 green:0.52 blue:0.95 alpha:1.0];

    self.navigationItem.rightBarButtonItems = @[confirmItem, plusItem];
}

#pragma mark - Tabs Bar

- (UIButton *)createTabButtonWithTitle:(NSString *)title tag:(NSInteger)tag {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn setTitle:title forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    btn.contentEdgeInsets = UIEdgeInsetsMake(0, 8, 0, 8);
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.85;
    btn.titleLabel.textAlignment = NSTextAlignmentCenter;
    [btn setTitleColor:[SeafTheme secondaryText] forState:UIControlStateNormal];
    [btn addTarget:self action:@selector(onTabTapped:) forControlEvents:UIControlEventTouchUpInside];
    btn.tag = tag;
    return btn;
}

- (void)setupTabsBar {
    self.tabsBar = [[UIView alloc] init];
    self.tabsBar.translatesAutoresizingMaskIntoConstraints = NO;
    self.tabsBar.backgroundColor = [SeafTheme primarySurface];
    [self.view addSubview:self.tabsBar];

    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    self.tabsBarHeightConstraint = [self.tabsBar.heightAnchor constraintEqualToConstant:44];
    [NSLayoutConstraint activateConstraints:@[
        [self.tabsBar.topAnchor constraintEqualToAnchor:guide.topAnchor],
        [self.tabsBar.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor],
        [self.tabsBar.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
        self.tabsBarHeightConstraint,
    ]];

    UIButton *b0 = [self createTabButtonWithTitle:NSLocalizedString(@"Libraries", @"Seafile") tag:SeafUploadDestTabLibraries];
    UIButton *b1 = [self createTabButtonWithTitle:NSLocalizedString(@"Starred", @"Seafile") tag:SeafUploadDestTabStarred];
    UIButton *b2 = [self createTabButtonWithTitle:NSLocalizedString(@"Recent", @"Seafile") tag:SeafUploadDestTabRecent];
    self.tabButtons = @[b0, b1, b2];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:self.tabButtons];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentFill;
    stack.distribution = UIStackViewDistributionFillEqually;
    [self.tabsBar addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.tabsBar.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:self.tabsBar.trailingAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:self.tabsBar.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.tabsBar.bottomAnchor constant:-2],
    ]];

    self.underlineView = [[UIView alloc] init];
    self.underlineView.translatesAutoresizingMaskIntoConstraints = NO;
    UIColor *primaryColor = BAR_COLOR_ORANGE ?: [UIColor systemOrangeColor];
    self.underlineView.backgroundColor = primaryColor;
    [self.tabsBar addSubview:self.underlineView];

    UIView *first = b0;
    self.underlineLeadingConstraint = [self.underlineView.leadingAnchor constraintEqualToAnchor:first.leadingAnchor];
    self.underlineWidthConstraint = [self.underlineView.widthAnchor constraintEqualToAnchor:first.widthAnchor];
    [NSLayoutConstraint activateConstraints:@[
        [self.underlineView.bottomAnchor constraintEqualToAnchor:self.tabsBar.bottomAnchor],
        [self.underlineView.heightAnchor constraintEqualToConstant:3],
        self.underlineLeadingConstraint,
        self.underlineWidthConstraint,
    ]];
}

- (void)onTabTapped:(UIButton *)sender {
    NSInteger idx = sender.tag;
    if (idx == self.currentTab) return;

    self.currentTab = (SeafUploadDestTab)idx;
    [self updateUnderlineForIndex:idx];

    if (self.navigationItem.rightBarButtonItems.count > 1) {
        UIBarButtonItem *plusItem = self.navigationItem.rightBarButtonItems[1];
        BOOL showPlus = (idx == SeafUploadDestTabLibraries);
        plusItem.enabled = showPlus;
        plusItem.tintColor = showPlus ? nil : [UIColor clearColor];
    }

    switch (self.currentTab) {
        case SeafUploadDestTabLibraries: [self showLibrariesTab]; break;
        case SeafUploadDestTabStarred:   [self showStarredTab]; break;
        case SeafUploadDestTabRecent:    [self showRecentTab]; break;
    }
}

- (void)updateUnderlineForIndex:(NSInteger)idx {
    if (idx < 0 || idx >= (NSInteger)self.tabButtons.count) return;
    UIView *target = self.tabButtons[idx];
    self.underlineLeadingConstraint.active = NO;
    self.underlineWidthConstraint.active = NO;
    self.underlineLeadingConstraint = [self.underlineView.leadingAnchor constraintEqualToAnchor:target.leadingAnchor];
    self.underlineWidthConstraint = [self.underlineView.widthAnchor constraintEqualToAnchor:target.widthAnchor];
    self.underlineLeadingConstraint.active = YES;
    self.underlineWidthConstraint.active = YES;

    UIColor *primaryColor = BAR_COLOR_ORANGE ?: [UIColor systemOrangeColor];
    UIColor *normalColor = [SeafTheme secondaryText];
    [self.tabButtons enumerateObjectsUsingBlock:^(UIButton *b, NSUInteger i, BOOL *stop) {
        BOOL selected = (i == (NSUInteger)idx);
        [b setTitleColor:(selected ? primaryColor : normalColor) forState:UIControlStateNormal];
    }];
    [UIView animateWithDuration:0.25 animations:^{ [self.tabsBar layoutIfNeeded]; }];
}

#pragma mark - Content Container

- (void)setupContentContainer {
    self.contentContainerView = [[UIView alloc] init];
    self.contentContainerView.translatesAutoresizingMaskIntoConstraints = NO;
    self.contentContainerView.backgroundColor = [SeafTheme primaryBackgroundColor];
    [self.view addSubview:self.contentContainerView];

    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.contentContainerView.topAnchor constraintEqualToAnchor:self.tabsBar.bottomAnchor],
        [self.contentContainerView.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor],
        [self.contentContainerView.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
    ]];

    self.cardContainerView = [[UIView alloc] init];
    self.cardContainerView.translatesAutoresizingMaskIntoConstraints = NO;
    self.cardContainerView.backgroundColor = [UIColor clearColor];
    [self.contentContainerView addSubview:self.cardContainerView];

    [NSLayoutConstraint activateConstraints:@[
        [self.cardContainerView.topAnchor constraintEqualToAnchor:self.contentContainerView.topAnchor],
        [self.cardContainerView.leadingAnchor constraintEqualToAnchor:self.contentContainerView.leadingAnchor],
        [self.cardContainerView.trailingAnchor constraintEqualToAnchor:self.contentContainerView.trailingAnchor],
        [self.cardContainerView.bottomAnchor constraintEqualToAnchor:self.contentContainerView.bottomAnchor],
    ]];

    self.listContainerView = [[UIView alloc] init];
    self.listContainerView.translatesAutoresizingMaskIntoConstraints = NO;
    self.listContainerView.backgroundColor = [UIColor clearColor];
    [self.cardContainerView addSubview:self.listContainerView];

    self.listTopConstraint = [self.listContainerView.topAnchor constraintEqualToAnchor:self.cardContainerView.topAnchor];
    [NSLayoutConstraint activateConstraints:@[
        self.listTopConstraint,
        [self.listContainerView.leadingAnchor constraintEqualToAnchor:self.cardContainerView.leadingAnchor],
        [self.listContainerView.trailingAnchor constraintEqualToAnchor:self.cardContainerView.trailingAnchor],
        [self.listContainerView.bottomAnchor constraintEqualToAnchor:self.cardContainerView.bottomAnchor],
    ]];
}

#pragma mark - Fixed Return Header

- (void)setupFixedReturnHeader {
    self.fixedReturnHeaderView = [[UIView alloc] init];
    self.fixedReturnHeaderView.translatesAutoresizingMaskIntoConstraints = NO;
    self.fixedReturnHeaderView.backgroundColor = [UIColor clearColor];
    self.fixedReturnHeaderView.hidden = YES;
    [self.cardContainerView addSubview:self.fixedReturnHeaderView];

    self.returnIcon = [[UIImageView alloc] initWithImage:[[UIImage imageNamed:@"return"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate]];
    self.returnIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.returnIcon.tintColor = [SeafTheme primaryText];
    self.returnIcon.contentMode = UIViewContentModeScaleAspectFit;
    [self.fixedReturnHeaderView addSubview:self.returnIcon];

    self.headerLabel = [[UILabel alloc] init];
    self.headerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.headerLabel.textColor = [SeafTheme primaryText];
    self.headerLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightRegular];
    self.headerLabel.text = NSLocalizedString(@"Return to previous level", @"Seafile");
    [self.fixedReturnHeaderView addSubview:self.headerLabel];

    self.currentPathLabel = [[UILabel alloc] init];
    self.currentPathLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.currentPathLabel.textColor = [SeafTheme secondaryText];
    self.currentPathLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightRegular];
    self.currentPathLabel.textAlignment = NSTextAlignmentRight;
    self.currentPathLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.fixedReturnHeaderView addSubview:self.currentPathLabel];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTapFixedReturnHeader)];
    [self.fixedReturnHeaderView addGestureRecognizer:tap];
    self.fixedReturnHeaderView.isAccessibilityElement = YES;
    self.fixedReturnHeaderView.accessibilityLabel = self.headerLabel.text;

    self.fixedReturnHeaderHeightConstraint = [self.fixedReturnHeaderView.heightAnchor constraintEqualToConstant:0];
    [NSLayoutConstraint activateConstraints:@[
        [self.fixedReturnHeaderView.topAnchor constraintEqualToAnchor:self.cardContainerView.topAnchor],
        [self.fixedReturnHeaderView.leadingAnchor constraintEqualToAnchor:self.cardContainerView.leadingAnchor],
        [self.fixedReturnHeaderView.trailingAnchor constraintEqualToAnchor:self.cardContainerView.trailingAnchor],
        self.fixedReturnHeaderHeightConstraint,

        [self.returnIcon.leadingAnchor constraintEqualToAnchor:self.fixedReturnHeaderView.leadingAnchor constant:16],
        [self.returnIcon.centerYAnchor constraintEqualToAnchor:self.fixedReturnHeaderView.centerYAnchor],
        [self.returnIcon.widthAnchor constraintEqualToConstant:20],
        [self.returnIcon.heightAnchor constraintEqualToConstant:20],

        [self.headerLabel.leadingAnchor constraintEqualToAnchor:self.returnIcon.trailingAnchor constant:8],
        [self.headerLabel.centerYAnchor constraintEqualToAnchor:self.fixedReturnHeaderView.centerYAnchor],

        [self.currentPathLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.headerLabel.trailingAnchor constant:8],
        [self.currentPathLabel.trailingAnchor constraintEqualToAnchor:self.fixedReturnHeaderView.trailingAnchor constant:-16],
        [self.currentPathLabel.centerYAnchor constraintEqualToAnchor:self.fixedReturnHeaderView.centerYAnchor],
        [self.currentPathLabel.widthAnchor constraintLessThanOrEqualToConstant:220],
    ]];

    if (self.listTopConstraint) {
        self.listTopConstraint.active = NO;
    }
    self.listTopConstraint = [self.listContainerView.topAnchor constraintEqualToAnchor:self.fixedReturnHeaderView.bottomAnchor];
    self.listTopConstraint.active = YES;
}

- (void)onTapFixedReturnHeader {
    if (self.currentTab != SeafUploadDestTabLibraries) return;
    if (self.childNavController.viewControllers.count > 1) {
        [self.childNavController popViewControllerAnimated:YES];
    }
}

- (void)updateFixedHeaderVisibility {
    [self updateFixedHeaderVisibilityAnimated:NO];
}

- (void)updateFixedHeaderVisibilityAnimated:(BOOL)animated {
    BOOL isInSubDir = (self.currentTab == SeafUploadDestTabLibraries) && (self.childNavController.viewControllers.count > 1);
    BOOL currentlyVisible = !self.fixedReturnHeaderView.hidden && self.fixedReturnHeaderHeightConstraint.constant > 0;

    if (isInSubDir) {
        NSString *newPath = @"";
        UIViewController *topVC = self.childNavController.topViewController;
        if ([topVC isKindOfClass:[SeafUploadDestinationDirViewController class]]) {
            SeafDir *dir = ((SeafUploadDestinationDirViewController *)topVC).currentDirectory;
            newPath = [self locationTextForDir:dir] ?: @"";
        }

        if (currentlyVisible) {
            if (![self.currentPathLabel.text isEqualToString:newPath]) {
                if (animated) {
                    [UIView transitionWithView:self.currentPathLabel
                                      duration:0.25
                                       options:UIViewAnimationOptionTransitionCrossDissolve
                                    animations:^{
                        self.currentPathLabel.text = newPath;
                    } completion:nil];
                } else {
                    self.currentPathLabel.text = newPath;
                }
            }
            return;
        }

        self.currentPathLabel.text = newPath;
        self.fixedReturnHeaderView.hidden = NO;
        if (animated) {
            self.fixedReturnHeaderView.alpha = 0;
            self.fixedReturnHeaderHeightConstraint.constant = 0;
            [self.view layoutIfNeeded];
            self.fixedReturnHeaderHeightConstraint.constant = 44.0;
            [UIView animateWithDuration:0.25 animations:^{
                self.fixedReturnHeaderView.alpha = 1;
                [self.view layoutIfNeeded];
            }];
        } else {
            self.fixedReturnHeaderView.alpha = 1;
            self.fixedReturnHeaderHeightConstraint.constant = 44.0;
            [self.view setNeedsLayout];
            [self.view layoutIfNeeded];
        }
    } else {
        if (!currentlyVisible) {
            self.fixedReturnHeaderHeightConstraint.constant = 0;
            self.fixedReturnHeaderView.hidden = YES;
            self.fixedReturnHeaderView.alpha = 1;
            return;
        }

        if (animated) {
            self.fixedReturnHeaderHeightConstraint.constant = 0;
            [UIView animateWithDuration:0.25 animations:^{
                self.fixedReturnHeaderView.alpha = 0;
                [self.view layoutIfNeeded];
            } completion:^(BOOL finished) {
                BOOL stillShouldHide = !(self.currentTab == SeafUploadDestTabLibraries
                                         && self.childNavController.viewControllers.count > 1);
                if (stillShouldHide) {
                    self.fixedReturnHeaderView.hidden = YES;
                    self.fixedReturnHeaderView.alpha = 1;
                }
            }];
        } else {
            self.fixedReturnHeaderHeightConstraint.constant = 0;
            self.fixedReturnHeaderView.hidden = YES;
            self.fixedReturnHeaderView.alpha = 1;
            [self.view setNeedsLayout];
            [self.view layoutIfNeeded];
        }
    }
}

- (NSString *)locationTextForDir:(SeafDir *)dir {
    if (!dir) return @"";

    NSString *libraryName = @"";
    SeafRepo *repo = dir.repoId ? [dir.connection getRepo:dir.repoId] : nil;
    if (repo.name.length > 0) {
        libraryName = repo.name;
    } else if (dir.repoName.length > 0) {
        libraryName = dir.repoName;
    } else if ([dir isKindOfClass:[SeafRepo class]]) {
        libraryName = dir.name ?: @"";
    }

    NSString *path = dir.path ?: @"/";
    if (path.length > 1 && [path hasSuffix:@"/"]) {
        path = [path substringToIndex:path.length - 1];
    }
    if (path.length <= 1) {
        return libraryName;
    }
    return [libraryName stringByAppendingString:path];
}

#pragma mark - Content Bottom Constraint

- (void)setupContentBottomConstraint {
    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [self.contentContainerView.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor].active = YES;
}

#pragma mark - Embedding Tabs

- (void)hideAllTabContents {
    if (self.childNavController) {
        self.childNavController.view.hidden = YES;
    }
    if (self.starredVC) {
        self.starredVC.view.hidden = YES;
    }
    if (self.recentVC) {
        self.recentVC.view.hidden = YES;
    }
}

- (void)showLibrariesTab {
    [self hideAllTabContents];

    if (!self.childNavController) {
        self.rootDirController = [[SeafUploadDestinationDirViewController alloc] initWithSeafDir:self.connection.rootFolder];
        self.rootDirController.browseOnly = YES;
        self.rootDirController.useDestinationStyle = YES;

        self.childNavController = [[UINavigationController alloc] initWithRootViewController:self.rootDirController];
        self.childNavController.navigationBarHidden = YES;
        self.childNavController.view.translatesAutoresizingMaskIntoConstraints = NO;
        self.childNavController.delegate = self;

        [self addChildViewController:self.childNavController];
        [self.cardContainerView addSubview:self.childNavController.view];
        [self.childNavController didMoveToParentViewController:self];

        [NSLayoutConstraint activateConstraints:@[
            [self.childNavController.view.topAnchor constraintEqualToAnchor:self.listContainerView.topAnchor],
            [self.childNavController.view.leadingAnchor constraintEqualToAnchor:self.listContainerView.leadingAnchor],
            [self.childNavController.view.trailingAnchor constraintEqualToAnchor:self.listContainerView.trailingAnchor],
            [self.childNavController.view.bottomAnchor constraintEqualToAnchor:self.listContainerView.bottomAnchor],
        ]];
        self.childNavController.view.backgroundColor = [UIColor clearColor];

        [self navigateToRememberedPathIfNeeded];
    }

    self.childNavController.view.hidden = NO;
    [self.cardContainerView bringSubviewToFront:self.childNavController.view];
    if (self.fixedReturnHeaderView) {
        [self.cardContainerView bringSubviewToFront:self.fixedReturnHeaderView];
    }
    [self updateFixedHeaderVisibility];
}

#pragma mark - Remembered Path Navigation

- (void)navigateToRememberedPathIfNeeded {
    if (self.startRepoId.length == 0) return;

    SeafRepo *repo = [self.connection getRepo:self.startRepoId];
    if (!repo) return;

    if (repo.passwordRequired && ![self.connection getRepoPassword:repo.repoId]) {
        __weak typeof(self) weakSelf = self;
        [self popupSetRepoPassword:repo handler:^{
            __strong typeof(weakSelf) selfRef = weakSelf;
            if (!selfRef) return;
            [selfRef pushPathStackForRepoRoot:repo path:selfRef.startPath animated:NO];
        }];
        return;
    }

    [self pushPathStackForRepoRoot:repo path:self.startPath animated:NO];
}

- (void)pushPathStackForRepoRoot:(SeafDir *)repoRoot path:(NSString *)path animated:(BOOL)animated {
    if (!repoRoot || !self.childNavController) return;

    [self pushDestinationDirViewControllerForDir:repoRoot animated:animated];

    NSString *normalizedPath = path.length > 0 ? path : @"/";
    if ([normalizedPath isEqualToString:@"/"]) return;

    NSString *libraryName = repoRoot.name ?: repoRoot.repoName ?: @"";
    NSArray<NSString *> *comps = [normalizedPath componentsSeparatedByString:@"/"];
    NSMutableString *accum = [NSMutableString stringWithString:@""];
    for (NSString *seg in comps) {
        if (seg.length == 0) continue;
        [accum appendFormat:@"/%@", seg];
        SeafDir *levelDir = [[SeafDir alloc] initWithConnection:self.connection
                                                            oid:nil
                                                         repoId:repoRoot.repoId
                                                           perm:nil
                                                           name:seg
                                                           path:[accum copy]
                                                          mtime:0];
        levelDir.repoName = libraryName;
        [self pushDestinationDirViewControllerForDir:levelDir animated:animated];
    }
}

- (void)pushDestinationDirViewControllerForDir:(SeafDir *)dir animated:(BOOL)animated {
    SeafUploadDestinationDirViewController *vc = [[SeafUploadDestinationDirViewController alloc] initWithSeafDir:dir];
    vc.browseOnly = YES;
    vc.useDestinationStyle = YES;
    [self.childNavController pushViewController:vc animated:animated];
}

#pragma mark - Starred → Libraries Navigation

- (void)navigateLibrariesToDirectory:(SeafDir *)dir {
    if (!dir || dir.repoId.length == 0) {
        [self alertWithTitle:NSLocalizedString(@"Unable to load library information, please try again", @"Seafile")];
        return;
    }

    SeafRepo *repo = [self.connection getRepo:dir.repoId];
    if (!repo) {
        [self alertWithTitle:NSLocalizedString(@"Unable to load library information, please try again", @"Seafile")];
        return;
    }

    NSString *path = dir.path.length > 0 ? dir.path : @"/";

    if (repo.passwordRequired && ![self.connection getRepoPassword:repo.repoId]) {
        __weak typeof(self) weakSelf = self;
        [self popupSetRepoPassword:repo handler:^{
            __strong typeof(weakSelf) selfRef = weakSelf;
            if (!selfRef) return;
            [selfRef finishNavigateLibrariesToRepoRoot:repo path:path];
        }];
        return;
    }

    [self finishNavigateLibrariesToRepoRoot:repo path:path];
}

- (void)finishNavigateLibrariesToRepoRoot:(SeafDir *)repoRoot path:(NSString *)path {
    self.currentTab = SeafUploadDestTabLibraries;
    [self updateUnderlineForIndex:SeafUploadDestTabLibraries];

    if (self.navigationItem.rightBarButtonItems.count > 1) {
        UIBarButtonItem *plusItem = self.navigationItem.rightBarButtonItems[1];
        plusItem.enabled = YES;
        plusItem.tintColor = nil;
    }

    [self showLibrariesTab];

    if (self.childNavController.viewControllers.count > 1) {
        [self.childNavController popToRootViewControllerAnimated:NO];
    }

    [self pushPathStackForRepoRoot:repoRoot path:path animated:NO];
    [self updateFixedHeaderVisibility];
}

- (void)showStarredTab {
    [self hideAllTabContents];

    if (!self.starredVC) {
        self.starredVC = [[SeafUploadDestinationStarredViewController alloc] initWithConnection:self.connection];
        __weak typeof(self) weakSelf = self;
        self.starredVC.directoryTapHandler = ^(SeafDir *dir) {
            __strong typeof(weakSelf) selfRef = weakSelf;
            if (!selfRef) return;
            [selfRef navigateLibrariesToDirectory:dir];
        };

        [self addChildViewController:self.starredVC];
        self.starredVC.view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.listContainerView addSubview:self.starredVC.view];
        [self.starredVC didMoveToParentViewController:self];

        [NSLayoutConstraint activateConstraints:@[
            [self.starredVC.view.topAnchor constraintEqualToAnchor:self.listContainerView.topAnchor],
            [self.starredVC.view.leadingAnchor constraintEqualToAnchor:self.listContainerView.leadingAnchor],
            [self.starredVC.view.trailingAnchor constraintEqualToAnchor:self.listContainerView.trailingAnchor],
            [self.starredVC.view.bottomAnchor constraintEqualToAnchor:self.listContainerView.bottomAnchor],
        ]];
    }

    self.starredVC.view.hidden = NO;
    [self.listContainerView bringSubviewToFront:self.starredVC.view];
    [self updateFixedHeaderVisibility];
}

- (void)showRecentTab {
    [self hideAllTabContents];

    if (!self.recentVC) {
        self.recentVC = [[SeafUploadDestinationRecentViewController alloc] initWithConnection:self.connection];

        [self addChildViewController:self.recentVC];
        self.recentVC.view.translatesAutoresizingMaskIntoConstraints = NO;
        [self.listContainerView addSubview:self.recentVC.view];
        [self.recentVC didMoveToParentViewController:self];

        [NSLayoutConstraint activateConstraints:@[
            [self.recentVC.view.topAnchor constraintEqualToAnchor:self.listContainerView.topAnchor],
            [self.recentVC.view.leadingAnchor constraintEqualToAnchor:self.listContainerView.leadingAnchor],
            [self.recentVC.view.trailingAnchor constraintEqualToAnchor:self.listContainerView.trailingAnchor],
            [self.recentVC.view.bottomAnchor constraintEqualToAnchor:self.listContainerView.bottomAnchor],
        ]];
    }

    self.recentVC.view.hidden = NO;
    [self.listContainerView bringSubviewToFront:self.recentVC.view];
    [self updateFixedHeaderVisibility];
}

#pragma mark - UINavigationControllerDelegate

- (void)navigationController:(UINavigationController *)navigationController didShowViewController:(UIViewController *)viewController animated:(BOOL)animated {
    [self updateFixedHeaderVisibilityAnimated:animated];
}

#pragma mark - Actions

- (void)onLeftButtonTapped:(id)sender {
    if (self.onCancel) {
        self.onCancel(self);
        return;
    }
    if (self.leftButtonStyle == SeafUploadDestinationLeftButtonStyleClose) {
        [self dismissViewControllerAnimated:YES completion:nil];
    } else {
        [self.navigationController popViewControllerAnimated:YES];
    }
}

- (void)onConfirm:(id)sender {
    SeafDir *targetDir = [self selectedDirectory];
    if (!targetDir || [targetDir isKindOfClass:[SeafRepos class]]) {
        [self alertWithTitle:NSLocalizedString(@"Please choose a library to save the file", @"Seafile")];
        return;
    }

    SeafRepo *repo = [targetDir.connection getRepo:targetDir.repoId];
    if (!repo) {
        [self alertWithTitle:NSLocalizedString(@"Unable to load library information, please try again", @"Seafile")];
        return;
    }

    [self saveLastUsedPath:targetDir];

    if (!repo.encrypted) {
        [self handleConfirmedDirectory:targetDir];
        return;
    }

    NSString *password = [targetDir.connection getRepoPassword:targetDir.repoId];
    if (password) {
        __weak typeof(self) weakSelf = self;
        [repo checkOrSetRepoPassword:password block:^(SeafBase *entry, int ret) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                if (ret == RET_SUCCESS) {
                    [strongSelf handleConfirmedDirectory:targetDir];
                } else {
                    [strongSelf promptPasswordForRepo:repo thenConfirmDir:targetDir];
                }
            });
        }];
    } else {
        [self promptPasswordForRepo:repo thenConfirmDir:targetDir];
    }
}

- (void)promptPasswordForRepo:(SeafRepo *)repo thenConfirmDir:(SeafDir *)dir {
    __weak typeof(self) weakSelf = self;
    [self popupSetRepoPassword:repo handler:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf handleConfirmedDirectory:dir];
    }];
}

- (void)handleConfirmedDirectory:(SeafDir *)dir {
    if (self.onConfirmDirectory) {
        self.onConfirmDirectory(self, dir);
    }
}

- (void)onCreateFolder:(id)sender {
    if (self.currentTab != SeafUploadDestTabLibraries) return;

    SeafDir *currentDir = [self currentLibraryDirectory];
    if (!currentDir || !currentDir.editable) {
        [self alertWithTitle:NSLocalizedString(@"Please choose a library to save the file", @"Seafile")];
        return;
    }

    [self popupInputView:NSLocalizedString(@"New Folder", @"Seafile")
             placeholder:NSLocalizedString(@"New folder name", @"Seafile")
                  secure:NO
                 handler:^(NSString *input) {
        if (!input) return;
        if (input.length == 0) {
            [self alertWithTitle:NSLocalizedString(@"Folder name must not be empty", @"Seafile")];
            return;
        }
        if (![input isValidFileName]) {
            [self alertWithTitle:NSLocalizedString(@"Folder name invalid", @"Seafile")];
            return;
        }
        [[SeafFileOperationManager sharedManager] mkdir:input inDir:currentDir completion:^(BOOL success, NSError * _Nullable error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!success) {
                    [self alertWithTitle:NSLocalizedString(@"Failed to create folder", @"Seafile")];
                } else {
                    [currentDir loadContent:YES];
                }
            });
        }];
    }];
}

#pragma mark - Directory Helpers

- (SeafDir *)selectedDirectory {
    if (self.currentTab == SeafUploadDestTabLibraries) {
        return [self currentLibraryDirectory];
    } else if (self.currentTab == SeafUploadDestTabStarred) {
        return [self.starredVC selectedDirectory];
    } else if (self.currentTab == SeafUploadDestTabRecent) {
        return [self.recentVC selectedDirectory];
    }
    return nil;
}

- (SeafDir *)currentLibraryDirectory {
    if (!self.childNavController) return nil;
    UIViewController *topVC = self.childNavController.topViewController;
    if ([topVC isKindOfClass:[SeafUploadDestinationDirViewController class]]) {
        return ((SeafUploadDestinationDirViewController *)topVC).currentDirectory;
    }
    return nil;
}

#pragma mark - Path Memory (Per-Account in App Group)

- (void)saveLastUsedPath:(SeafDir *)dir {
    if (!dir || self.connection.accountIdentifier.length == 0) return;

    NSString *accountId = self.connection.accountIdentifier;
    NSString *repoId = dir.repoId ?: @"";
    NSString *path = dir.path ?: @"/";

    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:SEAFILE_SUITE_NAME];
    NSDictionary *existing = [defaults dictionaryForKey:kShareLastPathsByAccount];
    NSMutableDictionary *byAccount = [existing isKindOfClass:[NSDictionary class]]
        ? [existing mutableCopy]
        : [NSMutableDictionary dictionary];
    byAccount[accountId] = @{
        @"repoId": repoId,
        @"path": path,
    };
    [defaults setObject:byAccount forKey:kShareLastPathsByAccount];

    // Keep legacy global keys updated for ShareViewController auto-push backward compatibility.
    [defaults setObject:accountId forKey:kShareLastAccount];
    [defaults setObject:repoId forKey:kShareLastRepoId];
    [defaults setObject:path forKey:kShareLastPath];
    [defaults synchronize];

    [[SeafRecentDirsStore shared] addRecentDirectory:dir];
}

+ (nullable NSDictionary *)lastUsedPathInfo {
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:SEAFILE_SUITE_NAME];
    NSString *account = [defaults stringForKey:kShareLastAccount];
    NSString *repoId = [defaults stringForKey:kShareLastRepoId];
    NSString *path = [defaults stringForKey:kShareLastPath];

    if (account.length == 0 || repoId.length == 0) {
        NSUserDefaults *legacy = [[NSUserDefaults alloc] initWithSuiteName:APP_ID];
        account = [legacy stringForKey:kShareLastAccount];
        repoId = [legacy stringForKey:kShareLastRepoId];
        path = [legacy stringForKey:kShareLastPath];
        if (account.length > 0 && repoId.length > 0) {
            [defaults setObject:account forKey:kShareLastAccount];
            [defaults setObject:repoId forKey:kShareLastRepoId];
            [defaults setObject:path ?: @"/" forKey:kShareLastPath];
            NSMutableDictionary *byAccount = [[defaults dictionaryForKey:kShareLastPathsByAccount] mutableCopy] ?: [NSMutableDictionary dictionary];
            if (!byAccount[account]) {
                byAccount[account] = @{ @"repoId": repoId, @"path": path ?: @"/" };
                [defaults setObject:byAccount forKey:kShareLastPathsByAccount];
            }
            [defaults synchronize];
        }
    }

    if (account.length > 0 && repoId.length > 0) {
        return @{
            @"account": account,
            @"repoId": repoId,
            @"path": path ?: @"/",
        };
    }
    return nil;
}

+ (nullable NSDictionary *)lastUsedPathInfoForAccount:(NSString *)accountIdentifier {
    if (accountIdentifier.length == 0) return nil;

    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:SEAFILE_SUITE_NAME];
    NSDictionary *byAccount = [defaults dictionaryForKey:kShareLastPathsByAccount];
    NSDictionary *entry = [byAccount isKindOfClass:[NSDictionary class]] ? byAccount[accountIdentifier] : nil;
    if ([entry isKindOfClass:[NSDictionary class]]) {
        NSString *repoId = [entry[@"repoId"] isKindOfClass:[NSString class]] ? entry[@"repoId"] : @"";
        NSString *path = [entry[@"path"] isKindOfClass:[NSString class]] ? entry[@"path"] : @"/";
        if (repoId.length > 0) {
            return @{
                @"account": accountIdentifier,
                @"repoId": repoId,
                @"path": path.length > 0 ? path : @"/",
            };
        }
    }

    // Fallback to legacy global keys if they belong to this account.
    NSDictionary *legacy = [self lastUsedPathInfo];
    if (legacy && [legacy[@"account"] isEqualToString:accountIdentifier]) {
        return legacy;
    }
    return nil;
}

@end
