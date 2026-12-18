//
//  SeafSettingsViewController.m
//  seafile
//
//  Created by Wang Wei on 10/27/12.
//  Copyright (c) 2012 Seafile Ltd. All rights reserved.
//

@import LocalAuthentication;
@import QuartzCore;
@import Photos;

#import "SVProgressHUD.h"

#import "SeafAppDelegate.h"
#import "SeafDetailViewController.h"
#import "SeafSettingsViewController.h"
#import "SeafDirViewController.h"
#import "SeafSyncInfoViewController.h"
#import "SeafRepos.h"
#import "SeafAvatar.h"
#import "SeafStorage.h"
#import "SeafDataTaskManager.h"

#import "UIViewController+Extend.h"
#import "FileSizeFormatter.h"
#import "ExtentedString.h"
#import "Utils.h"
#import "Debug.h"
#import "SeafPrivacyPolicyViewController.h"
#import "SeafBackupGuideViewController.h"
#import "SeafRealmManager.h"
#import "SeafTheme.h"
#import "SeafNavigationBarStyler.h"
#import "SeafFileProviderDomainManager.h"

#define CELL_PADDING_HORIZONTAL 10.0
#define CELL_CORNER_RADIUS 10.0

static const CGFloat kSettingsCellContentInset = 16.0;
static const CGFloat kSettingsCellHorizontalSpacing = 12.0;
static const CGFloat kSettingsHeaderFontSize = 14.0;
static const CGFloat kSettingsInfoIconPointSize = 15.0;
static const CGFloat kSettingsInfoButtonWidth = 30.0;
static const CGFloat kSettingsInfoButtonGap = 0.0;
static const NSInteger kSettingsInfoButtonTag = 889;

enum {
    SECTION_ACCOUNT = 0,
    SECTION_CAMERA,
    SECTION_UPDOWNLOAD,
    SECTION_WIKI,
    SECTION_CACHE,
    SECTION_ENC,
    SECTION_DISPLAY,
    SECTION_ABOUT,
    SECTION_LOGOUT,
};

enum ACCOUNT_CELL {
    // After the three storyboard rows; only while Face ID / Touch ID is on.
    CELL_ACCOUNT_FILES_ACCESS = 3,
};

enum CAMERA_CELL{
    CELL_CAMERA_AUTO = 0,
    CELL_CAMERA_VIDEOS,
    CELL_CAMERA_WIFIONLY,
    CELL_CAMERA_BACKGROUND,
    CELL_CAMERA_HEIC,
    CELL_CAMERA_USEJPG,
    CELL_CAMERA_DESTINATION,
    /// Programmatic row; visible only when photo access is Limited.
    CELL_CAMERA_MANAGE_PHOTOS,
    // The programmatic "Pause Auto Upload" switch row follows the manage-photos
    // row when that row is shown; see -backupControlRow.
};

enum UPDOWNLOAD_CELL{
    CELL_DOWNLOAD = 0,
    CELL_UPLOAD = 1,

};

enum {
    CELL_CACHE_SIZE = 0,
    CELL_CACHE_WIPE,
};

enum ENC_LIBRARIES{
    CELL_CLEAR_PASSWORD = 0,
};

enum {
    CELL_SERVER = 0,
    CELL_VERSION,
    CELL_PRIVACY,
};

#define MSG_RESET_UPLOADED NSLocalizedString(@"Do you want reset the uploaded photos?", @"Seafile")
#define MSG_CLEAR_CACHE NSLocalizedString(@"Are you sure to clear all the cache?", @"Seafile")
#define MSG_LOG_OUT NSLocalizedString(@"Are you sure to log out?", @"Seafile")

/// Run card-content alignment after UIKit has laid out its standard labels/accessory.
@interface SeafSettingsCell : UITableViewCell
@property (nonatomic, copy) void (^layoutCardContent)(UITableViewCell *cell);
@end

@implementation SeafSettingsCell
- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.layoutCardContent) self.layoutCardContent(self);
}
@end

@interface SeafSettingsViewController ()<SeafPhotoSyncWatcherDelegate, CLLocationManagerDelegate, SeafBackupGuideDelegate>
// Holds the cell that displays the username.
@property (strong, nonatomic) IBOutlet UITableViewCell *nameCell;
// Displays the amount of space used by the user.
@property (strong, nonatomic) IBOutlet UITableViewCell *usedspaceCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *serverCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *cacheCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *versionCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *autoSyncCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *syncRepoCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *videoSyncCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *backgroundSyncCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *clearEncRepoPasswordCell;
@property (strong, nonatomic) IBOutlet UITableViewCell *wipeCacheCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *uploadingCell;
@property (weak, nonatomic) IBOutlet UITableViewCell *downloadingCell;

@property (strong, nonatomic) IBOutlet UITableViewCell *wikiSwitchCell;
@property (strong, nonatomic) IBOutlet UISwitch *wikiSwitch;
@property (strong, nonatomic) IBOutlet UILabel *wikiSwitchLabel;
/// Snapshot of `connection.isServerWikiSupported` taken at the last full reload.
/// The data source reads this, never the live connection flag, so section row
/// counts cannot change between two data-source queries without a reloadData.
@property (nonatomic) BOOL wikiSectionVisible;
/// Snapshot of whether the "Pause Auto Upload" row is shown. Refreshed only
/// when the Camera section or the whole table reloads, like wikiSectionVisible.
@property (nonatomic) BOOL backupControlRowVisible;
/// Built once and reused, like the storyboard switch cells: upload progress
/// reloads the Camera section often, and a new cell would swap the switch out
/// from under the user's finger.
@property (strong, nonatomic) UITableViewCell *backupPauseCell;
@property (strong, nonatomic) UISwitch *backupPauseSwitch;
@property (strong, nonatomic) UILabel *backupPausedLabel;
/// Snapshot of whether the "Allow Access in Files App" row is shown (issue #562).
/// Refreshed only when the whole table reloads.
@property (nonatomic) BOOL filesAccessRowVisible;
/// Built once and reused, like backupPauseCell.
@property (strong, nonatomic) UITableViewCell *filesAccessSwitchCell;
@property (strong, nonatomic) UISwitch *filesAccessSwitch;
// The switch reflects the saved permission. Files may still be applying it.
@property (nonatomic) NSUInteger filesSyncGeneration;
@property (nonatomic) BOOL filesSyncInProgress;
@property (nonatomic, copy) NSString *filesSyncFailure;
@property (nonatomic, strong) UITableViewCell *filesSyncStatusCell;
@property (nonatomic, weak) UIAlertController *filesAlert;
@property (nonatomic) CGFloat lastLayoutWidth;


@property (strong, nonatomic) IBOutlet UILabel *autoCameraUploadLabel;
@property (strong, nonatomic) IBOutlet UILabel *wifiOnlyLabel;
@property (strong, nonatomic) IBOutlet UILabel *videoSyncLabel;
@property (strong, nonatomic) IBOutlet UILabel *backgroundSyncLable;
@property (strong, nonatomic) IBOutlet UILabel *autoClearPasswdLabel;
@property (strong, nonatomic) IBOutlet UILabel *localDecryLabel;
@property (strong, nonatomic) IBOutlet UILabel *enableTouchIDLabel;
@property (weak, nonatomic) IBOutlet UILabel *privacyPolicyLabel;

@property (strong, nonatomic) IBOutlet UISwitch *autoSyncSwitch;
@property (strong, nonatomic) IBOutlet UISwitch *wifiOnlySwitch;
@property (strong, nonatomic) IBOutlet UISwitch *videoSyncSwitch;
@property (strong, nonatomic) IBOutlet UISwitch *backgroundSyncSwitch;
@property (strong, nonatomic) IBOutlet UISwitch *autoClearPasswdSwitch;
@property (strong, nonatomic) IBOutlet UISwitch *localDecrySwitch;
@property (strong, nonatomic) IBOutlet UISwitch *enableTouchIDSwitch;
@property (weak, nonatomic) IBOutlet UISwitch *enableUploadHeic;
@property (weak, nonatomic) IBOutlet UILabel *enableHeicLabel;
@property (weak, nonatomic) IBOutlet UITableViewCell *useJpgCell;
@property (weak, nonatomic) IBOutlet UISwitch *useJpgSwitch;
@property (weak, nonatomic) IBOutlet UILabel *useJpgLabel;

@property (strong, nonatomic) CLLocationManager *locationManager; // Manages location services for background upload functionality.

@property int state;// Stores the current state of settings options selected.

@property NSString *version;// Stores the current version of the application.

/// Whether the storyboard switches/labels have been pinned with Auto Layout.
@property (nonatomic) BOOL settingsSwitchConstraintsInstalled;
@end

@implementation SeafSettingsViewController

- (id)initWithStyle:(UITableViewStyle)style
{
    self = [super initWithStyle:style];
    if (self) {
        // Custom initialization
    }
    return self;
}

// Returns whether auto-sync is enabled.
- (BOOL)autoSync
{
    return _connection.autoSync;
}

- (BOOL)wifiOnly
{
    return _connection.wifiOnly;
}

- (BOOL)videoSync
{
    return _connection.videoSync;
}

- (BOOL)backgroundSync
{
    return _connection.backgroundSync;
}

// Sets the auto-sync feature on or off.
- (void)setAutoSync:(BOOL)autoSync
{
    if (_connection.autoSync == autoSync)
        return;
    _connection.autoSync = autoSync;
    SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
    [appdelegate checkBackgroundUploadStatus];
    // Shows or hides the pause / resume backup row.
    [self reloadSectionIfConsistent:SECTION_CAMERA];
}

- (void)setVideoSync:(BOOL)videoSync
{
    _connection.videoSync = videoSync;
}

- (void)setWifiOnly:(BOOL)wifiOnly
{
    _connection.wifiOnly = wifiOnly;
}

- (void)setBackgroundSync:(BOOL)backgroundSync
{
    _connection.backgroundSync = backgroundSync;
    SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
    [appdelegate checkBackgroundUploadStatus];
}

// Checks the authorization status of the photo library.
- (void)checkPhotoLibraryAuthorizationStatus
{
    PHAuthorizationStatus status = [Utils photoLibraryAuthorizationStatus];
    Debug("Current AuthorizationStatus:%ld", (long)status);

    if(status == PHAuthorizationStatusNotDetermined) {
        [Utils requestPhotoLibraryAuthorization:^(PHAuthorizationStatus newStatus) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([Utils isPhotoLibraryAccessible:newStatus]) {
                    self.autoSync = _autoSyncSwitch.on;
                } else {
                    _autoSyncSwitch.on = false;
                }
            });
        }];
    } else if(status == PHAuthorizationStatusRestricted ||
              status == PHAuthorizationStatusDenied) {
        [self alertWithTitle:NSLocalizedString(@"This app does not have access to your photos and videos.", @"Seafile") message:NSLocalizedString(@"You can enable access in Privacy Settings", @"Seafile")];
        _autoSyncSwitch.on = false;
    } else if([Utils isPhotoLibraryAccessible:status]) {
        self.autoSync = _autoSyncSwitch.on;
    }
}

// Handles the toggle of the auto-sync switch.
- (void)autoSyncSwitchFlip:(id)sender
{
    if (_autoSyncSwitch.on) {
        // The block to run on success
        void (^proceed)(void) = ^{
            NSString *key = [NSString stringWithFormat:@"hasCompletedBackupGuide_%@_%@", self.connection.address, self.connection.username];
            BOOL hasCompletedGuide = [[NSUserDefaults standardUserDefaults] boolForKey:key];

            if (!self.connection.autoSyncRepo) {
                if (hasCompletedGuide) {
                    [self checkPhotoLibraryAuthorizationStatus];
                } else {
                    SeafBackupGuideViewController *guideVC = [[SeafBackupGuideViewController alloc] initWithConnection:self.connection];
                    guideVC.delegate = self;
                    guideVC.hidesBottomBarWhenPushed = YES;
                    [self.navigationController pushViewController:guideVC animated:YES];
                }
            } else {
                [self checkPhotoLibraryAuthorizationStatus];
            }
        };

        // Check permissions
        PHAuthorizationStatus status = [Utils photoLibraryAuthorizationStatus];
        if ([Utils isPhotoLibraryAccessible:status]) {
            proceed();
        } else if (status == PHAuthorizationStatusNotDetermined) {
            [Utils requestPhotoLibraryAuthorization:^(PHAuthorizationStatus newStatus) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if ([Utils isPhotoLibraryAccessible:newStatus]) {
                        proceed();
                    } else {
                        // Denied, turn switch off
                        self->_autoSyncSwitch.on = false;
                    }
                });
            }];
        } else { // Restricted or Denied
            [self alertWithTitle:NSLocalizedString(@"This app does not have access to your photos and videos.", @"Seafile") message:NSLocalizedString(@"You can enable access in Privacy Settings", @"Seafile")];
            _autoSyncSwitch.on = false;
        }
    } else {
        self.autoSync = _autoSyncSwitch.on;
        _syncRepoCell.detailTextLabel.text = @"";
        _connection.autoSyncRepo = nil;
        [_connection scheduleCheckAutoSync];
    }
}

- (void)wifiOnlySwitchFlip:(id)sender
{
    self.wifiOnly = _wifiOnlySwitch.on;
}

- (void)videoSyncSwitchFlip:(id)sender
{
    self.videoSync = _videoSyncSwitch.on;
}

- (CLLocationManager *)locationManager {
    if (!_locationManager) {
        _locationManager = [[CLLocationManager alloc] init];
        _locationManager.delegate = self;
    }
    return _locationManager;
}

- (IBAction)autoClearPasswdSwtichFlip:(id)sender
{
    _connection.autoClearRepoPasswd = _autoClearPasswdSwitch.on;
}

- (IBAction)localDecryptionSwtichFlip:(id)sender
{
    _connection.localDecryptionEnabled = _localDecrySwitch.on;
}

- (IBAction)enableUploadHeicFlip:(UISwitch *)sender {
    _connection.uploadLivePhotoEnabled = sender.on;
}

- (IBAction)useJpgForStaticPhotoFlip:(UISwitch *)sender {
    _connection.useJpgForStaticPhoto = sender.on;
}

// Handles the toggle of the TouchID/FaceID switch.
- (IBAction)enableTouchIDSwtichFlip:(id)sender
{
    SeafConnection *conn = _connection;
    if (!conn || self.filesSyncInProgress) {
        _enableTouchIDSwitch.on = conn.touchIdEnabled;
        return;
    }
    if (!_enableTouchIDSwitch.on) {
        [self applyTouchIdEnabled:NO connection:conn];
        return;
    }
    NSError *error = nil;
    LAContext *context = [[LAContext alloc] init];
    if (![context canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&error]) {
        Warning("TouchID unavailable: %@", error);
        [self alertWithTitle:context.biometryType == LABiometryTypeFaceID ? STR_19 : STR_15];
        _enableTouchIDSwitch.on = conn.touchIdEnabled;
        return;
    }
    [self requestTouchIdForConnection:conn biometry:context.biometryType];
}

- (void)requestTouchIdForConnection:(SeafConnection *)conn biometry:(LABiometryType)biometry
{
    // Check the old policy before writing either key. An add may still be
    // queued, so even a domain that isn't registered yet can be removed.
    if (![SeafFileProviderDomainManager connectionWantsDomain:conn]) {
        [self applyTouchIdEnabled:YES connection:conn];
        return;
    }
    NSUInteger generation = self.filesSyncGeneration;
    [self confirmRemovalFromFilesAppForBiometry:biometry completion:^(BOOL confirmed) {
        if (self.connection != conn || generation != self.filesSyncGeneration) return;
        if (confirmed) {
            [self applyTouchIdEnabled:YES connection:conn];
        } else {
            [self.enableTouchIDSwitch setOn:conn.touchIdEnabled animated:YES];
        }
    }];
}

- (void)applyTouchIdEnabled:(BOOL)enabled connection:(SeafConnection *)conn
{
    conn.touchIdEnabled = enabled; // also turns Files access off
    [_enableTouchIDSwitch setOn:enabled animated:NO];
    [self syncFilesDomainForConnection:conn reportFailure:YES];
}

// Handles the toggle of the background sync switch.
- (void)backgroundSyncSwitchFlip:(id)sender
{
    Debug("_backgroundSyncSwitch status:%d", _backgroundSyncSwitch.on);
    if (!_backgroundSyncSwitch.on) {
        self.backgroundSync = _backgroundSyncSwitch.on;
        return;
    }
    CLAuthorizationStatus status = self.locationManager.authorizationStatus;
    Debug("AuthorizationStatus: %d", status);
    if (status == kCLAuthorizationStatusNotDetermined) {
        [self.locationManager requestAlwaysAuthorization];
        return;
    }
    if (status != kCLAuthorizationStatusAuthorizedAlways) {
        [self alertWithTitle:NSLocalizedString(@"This app does not have access to your location service.", @"Seafile") message:NSLocalizedString(@"You can enable access in Privacy Settings", @"Seafile")];
        _backgroundSyncSwitch.on = false;
    } else {
        self.backgroundSync = true;
    }
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(retryFailedFilesSyncIfVisible:)
                                                 name:UIApplicationDidBecomeActiveNotification object:nil];
    self.wikiSectionVisible = _connection.isServerWikiSupported;
    self.backupControlRowVisible = [self shouldShowBackupControlRow];
    self.filesAccessRowVisible = [self shouldShowFilesAccessRow];
    _nameCell.textLabel.text = NSLocalizedString(@"Username", @"Seafile");
    _nameCell.detailTextLabel.textColor = BAR_COLOR_ORANGE;
    _nameCell.detailTextLabel.text = NSLocalizedString(@"Switch Account", @"Seafile");
    _usedspaceCell.textLabel.text = NSLocalizedString(@"Space Used", @"Seafile");
    
    // Set table view properties to remove top separator
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    
    LAContext *lac = [[LAContext alloc] init];
    [lac canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:NULL];
    if (lac.biometryType == LABiometryTypeFaceID) {
        _enableTouchIDLabel.text = NSLocalizedString(@"Enable FaceID", @"Seafile");
    } else {
        _enableTouchIDLabel.text = NSLocalizedString(@"Enable TouchID", @"Seafile");
    }
    _autoCameraUploadLabel.text = NSLocalizedString(@"Auto Upload", @"Seafile");
    _videoSyncLabel.text = NSLocalizedString(@"Upload Videos", @"Seafile");
    _wifiOnlyLabel.text = NSLocalizedString(@"Wifi Only", @"Seafile");
    _backgroundSyncLable.text = NSLocalizedString(@"Background Upload", @"Seafile");
    _syncRepoCell.textLabel.text = NSLocalizedString(@"Upload Destination", @"Seafile");
    _enableHeicLabel.text = NSLocalizedString(@"Upload Live Photo", @"Seafile");
    _useJpgLabel.text = NSLocalizedString(@"Use JPG Format", @"Seafile");

    _downloadingCell.textLabel.text = NSLocalizedString(@"Downloading", @"Seafile");
    _uploadingCell.textLabel.text = NSLocalizedString(@"Uploading", @"Seafile");

    _cacheCell.textLabel.text = NSLocalizedString(@"Local Cache", @"Seafile");
    _wipeCacheCell.textLabel.text = NSLocalizedString(@"Wipe Cache", @"Seafile");

    _clearEncRepoPasswordCell.textLabel.text = NSLocalizedString(@"Clear remembered passwords", @"Seafile");
    _autoClearPasswdLabel.text = NSLocalizedString(@"Auto clear passwords", @"Auto cleay library password");
    _localDecryLabel.text = NSLocalizedString(@"Local decryption", @"Local decryption");

    _serverCell.textLabel.text = NSLocalizedString(@"Server", @"Seafile");
    _versionCell.textLabel.text = NSLocalizedString(@"Version", @"Seafile");

    _privacyPolicyLabel.text = NSLocalizedString(@"Privacy Policy", @"Seafile");

    self.title = NSLocalizedString(@"Settings", @"Seafile");
    self.navigationController.title = NSLocalizedString(@"Settings", @"Seafile");

    self.navigationController.navigationBar.tintColor = BAR_COLOR;
    [_autoSyncSwitch addTarget:self action:@selector(autoSyncSwitchFlip:) forControlEvents:UIControlEventValueChanged];
    [_wifiOnlySwitch addTarget:self action:@selector(wifiOnlySwitchFlip:) forControlEvents:UIControlEventValueChanged];
    [_videoSyncSwitch addTarget:self action:@selector(videoSyncSwitchFlip:) forControlEvents:UIControlEventValueChanged];
    [_backgroundSyncSwitch addTarget:self action:@selector(backgroundSyncSwitchFlip:) forControlEvents:UIControlEventValueChanged];

    [_autoClearPasswdSwitch addTarget:self action:@selector(autoClearPasswdSwtichFlip:) forControlEvents:UIControlEventValueChanged];
    [_localDecrySwitch addTarget:self action:@selector(localDecryptionSwtichFlip:) forControlEvents:UIControlEventValueChanged];
    [_enableTouchIDSwitch addTarget:self action:@selector(enableTouchIDSwtichFlip:) forControlEvents:UIControlEventValueChanged];

    _wikiSwitchLabel.text = NSLocalizedString(@"Enable Wiki", @"Seafile");
    [_wikiSwitch addTarget:self action:@selector(wikiSwitchFlip:) forControlEvents:UIControlEventValueChanged];


    NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
    _version = [infoDictionary objectForKey:@"CFBundleShortVersionString"];
    _versionCell.detailTextLabel.text = _version;
    [self installSettingsSwitchConstraintsIfNeeded];
    [self configureView];

    __weak typeof(self) weakSelf = self;
    SeafDataTaskManager.sharedObject.finishBlock = ^(id<SeafTask>  _Nonnull task) {
        [weakSelf updateSyncInfo];
    };
    
    [SeafNavigationBarStyler applyStandardAppearanceToNavigationController:self.navigationController];
    if ([SeafNavigationBarStyler usesSystemBarsOnIpad]) {
        [SeafNavigationBarStyler applyOpaqueAppearanceToNavigationItem:self.navigationItem
                                                      backgroundColor:[SeafTheme primaryBackgroundColor]];
        self.extendedLayoutIncludesOpaqueBars = YES;
    }
    self.tableView.sectionHeaderTopPadding = 0;
    
    self.tableView.backgroundColor = kPrimaryBackgroundColor;
    
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(uploadTaskStatusChanged:) name:@"SeafUploadTaskStatusChanged" object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(uploadTaskStatusChanged:) name:@"SeafDownloadTaskStatusChanged" object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(backupPreparationChanged:) name:SeafPhotoBackupPreparationChangedNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self 
                                             selector:@selector(accountInfoUpdated:) 
                                                 name:@"SeafAccountInfoUpdated" 
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(serverInfoDidUpdate:)
                                                 name:SeafServerInfoUpdatedNotification
                                               object:nil];

}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    CGFloat width = CGRectGetWidth(self.tableView.bounds);
    if (fabs(width - self.lastLayoutWidth) > 0.5) {
        self.lastLayoutWidth = width;
        // Row heights depend on wrapping, including when the sidebar is resized.
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.tableView beginUpdates];
            [self.tableView endUpdates];
        });
    }
    for (UITableViewCell *cell in self.tableView.visibleCells) {
        [self layoutSettingsChromeForCell:cell];
    }
    NSInteger sections = [self.tableView numberOfSections];
    for (NSInteger section = 0; section < sections; section++) {
        UIView *header = [self.tableView headerViewForSection:section];
        if (header) {
            [self layoutSettingsHeader:header];
        }
    }
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    [self retryFailedFilesSyncIfVisible:nil];
    dispatch_async(dispatch_get_main_queue(), ^ {
        [self configureView];
    });
    
    // If the user navigates back from the guide without saving, turn off the switch.
    if (!self.connection.autoSyncRepo) {
        self.autoSyncSwitch.on = NO;
        self.autoSync = NO;
    }
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    // Dispose of any resources that can be recreated.
}

// Configures the view initially with current settings and updates UI components.
- (void)configureView
{
    if (!_connection)
        return;

    _nameCell.textLabel.text = _connection.name;
    
    _enableTouchIDSwitch.on = _connection.touchIdEnabled;

    Debug("Account : %@, %lld, quota: %lld", _connection.username, _connection.usage, _connection.quota);
    long long cacheSize = [SeafStorage.sharedObject cacheSize];
    Debug("Total cache: %lld", cacheSize);
    if (_connection.quota <= 0) {
        if (_connection.usage < 0)
            _usedspaceCell.detailTextLabel.text = NSLocalizedString(@"Unknown", @"Seafile");
        else
            _usedspaceCell.detailTextLabel.text = [FileSizeFormatter stringFromLongLong:_connection.usage];
    } else {
        // Format as "123.5KB / 5GB" instead of percentage
        NSString *usageString = [FileSizeFormatter stringFromLongLong:_connection.usage];
        NSString *quotaString = [FileSizeFormatter stringFromLongLong:_connection.quota];
        _usedspaceCell.detailTextLabel.text = [NSString stringWithFormat:@"%@ / %@", usageString, quotaString];
    }

    _autoSyncSwitch.on = self.autoSync;
    if (self.autoSync)
        [self checkPhotoLibraryAuthorizationStatus];
    _videoSyncSwitch.on = self.videoSync;
    _wifiOnlySwitch.on = self.wifiOnly;
    _backgroundSyncSwitch.on = self.backgroundSync;
    SeafRepo *cameraRepo = [_connection getRepo:_connection.autoSyncRepo];
    _syncRepoCell.detailTextLabel.text = cameraRepo ? cameraRepo.name : nil;

    _cacheCell.detailTextLabel.text = [FileSizeFormatter stringFromLongLong:cacheSize];

    _autoClearPasswdSwitch.on = _connection.autoClearRepoPasswd;
    _localDecrySwitch.on = _connection.localDecryptionEnabled;
    _serverCell.detailTextLabel.text = [_connection.address trimUrl];
    
    // ============ Live Photo / Motion Photo upload setting ============
    // Switch state now reflects uploadLivePhotoEnabled
    self.enableUploadHeic.on = _connection.isUploadLivePhotoEnabled;
    
    // ============ Use JPG format for static photo setting (default YES) ============
    self.useJpgSwitch.on = _connection.isUseJpgForStaticPhoto;

    // ============ Wiki switch ============
    _wikiSwitch.on = _connection.wikiSwitchEnabled;

    [self updateSyncInfo];

    [self reloadTableData];
}

// Updates the upload and download tasks information.
-(void)updateSyncInfo{
    SeafConnection *connection = self.connection;
    if (!connection || connection.accountIdentifier.length == 0) {
        return;
    }
    SeafAccountTaskQueue *accountTaskQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:connection];
    NSUInteger uploadingNum = accountTaskQueue.getOngoingTasks.count;
    NSUInteger downloadingNum = accountTaskQueue.getOngoingDownloadTasks.count;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.tableView.dragging == false && self.tableView.decelerating == false && self.tableView.tracking == false) {
            _downloadingCell.detailTextLabel.text = [NSString stringWithFormat:@"%lu",(long)downloadingNum];
            _uploadingCell.detailTextLabel.text = [NSString stringWithFormat:@"%lu",(long)uploadingNum];
        }
    });
}

// Fetches and updates the account information.
- (void)updateAccountInfo
{
    [_connection getAccountInfo:^(bool result) {
        if (result) {
            dispatch_async(dispatch_get_main_queue(), ^ {
                if (self.isVisible) {
                    [self configureView];
                }
            });
        }
    }];
}

// Sets the current connection and updates the UI.
- (void)setConnection:(SeafConnection *)connection
{
    if (_connection != connection) {
        self.filesSyncGeneration++;
        self.filesSyncInProgress = NO;
        self.filesSyncFailure = nil;
        [self.filesAlert dismissViewControllerAnimated:NO completion:nil];
        self.enableTouchIDSwitch.enabled = YES;
        self.enableTouchIDSwitch.on = connection.touchIdEnabled;
    }
    _connection = connection;
    // Only reload when visible to avoid brief flash of Settings content
    // (e.g. "Local Cache" cell) during tab layout recomposition triggered
    // by setViewControllers: when switching accounts.
    // viewDidAppear: → configureView will refresh the data when user navigates here.
    if (self.isViewLoaded && self.view.window) {
        [self reloadTableData];
    }
    [self updateAccountInfo];
}

// Presents the repository selection view.
- (void)popupRepoChoose:(SeafDirChoose)choose cancel:(SeafDirCancelChoose)cancel
{
    SeafDirViewController *c = [[SeafDirViewController alloc] initWithSeafDir:self.connection.rootFolder dirChosen:choose cancel:cancel chooseRepo:true];
    c.operationState = OPERATION_STATE_OTHER;
    [self.navigationController pushViewController:c animated:true];
}

- (void)backupPreparationChanged:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (notification.object == self.connection) [self reloadSectionIfConsistent:SECTION_CAMERA];
    });
}

- (void)uploadTaskStatusChanged:(NSNotification *)notification {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.connection || self.connection.accountIdentifier.length == 0) {
            return;
        }
        // update the number of uploading and downloading
        [self updateSyncInfo];
        [self reloadSectionIfConsistent:SECTION_CAMERA];
    });
}

/// Reloads a single section, or falls back to a full reload when the row
/// counts of the *other* sections no longer match what the table has cached.
///
/// The Wiki section is 0 or 1 rows depending on `connection.isServerWikiSupported`,
/// which changes asynchronously (logout / re-login / server info fetch) while
/// this view may be off-screen and therefore never got a `reloadData`. A partial
/// `reloadSections:` in that state makes UIKit validate every section and throw
/// "Invalid batch updates detected" because the Wiki row count went 1 -> 0.
- (void)reloadSectionIfConsistent:(NSInteger)section
{
    if (section == SECTION_CAMERA) {
        self.backupControlRowVisible = [self shouldShowBackupControlRow];
    }
    if (!self.isViewLoaded) {
        return;
    }
    UITableView *tableView = self.tableView;
    NSInteger sectionCount = [self numberOfSectionsInTableView:tableView];
    BOOL consistent = (tableView.numberOfSections == sectionCount);
    for (NSInteger s = 0; consistent && s < sectionCount; s++) {
        if (s == section) {
            continue;
        }
        if ([tableView numberOfRowsInSection:s] != [self tableView:tableView numberOfRowsInSection:s]) {
            consistent = NO;
        }
    }
    if (consistent) {
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:section] withRowAnimation:UITableViewRowAnimationNone];
    } else {
        [self reloadTableData];
    }
}

/// The only place that refreshes the table from scratch. Refreshes the Wiki
/// section snapshot first so the data source and the table agree afterwards.
- (void)reloadTableData
{
    self.wikiSectionVisible = _connection.isServerWikiSupported;
    self.backupControlRowVisible = [self shouldShowBackupControlRow];
    self.filesAccessRowVisible = [self shouldShowFilesAccessRow];
    self.filesSyncStatusCell = [self filesSyncCell];
    self.enableTouchIDSwitch.enabled = !self.filesSyncInProgress;
    self.filesAccessSwitch.enabled = !self.filesSyncInProgress;
    [self.tableView reloadData];
}

- (void)accountInfoUpdated:(NSNotification *)notification
{
    SeafConnection *connection = notification.object;
    BOOL success = [notification.userInfo[@"success"] boolValue];
    
    // Only update if this is the currently displayed account
    if (success && connection == self.connection && self.isVisible) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self configureView];
        });
    }
}

#pragma mark - Table view data source

- (BOOL)isAppearanceIndexPath:(NSIndexPath *)indexPath
{
    return indexPath.section == SECTION_DISPLAY && indexPath.row == 0;
}

- (BOOL)shouldShowManageSelectedPhotosRow
{
    return [Utils photoLibraryAuthorizationStatus] == PHAuthorizationStatusLimited;
}

- (BOOL)isManageSelectedPhotosIndexPath:(NSIndexPath *)indexPath
{
    return indexPath.section == SECTION_CAMERA
        && indexPath.row == CELL_CAMERA_MANAGE_PHOTOS
        && [self shouldShowManageSelectedPhotosRow];
}

/// The pause / resume row needs a backup target, otherwise there is nothing to pause.
- (BOOL)shouldShowBackupControlRow
{
    return _connection.isAutoSync && _connection.autoSyncRepo.length > 0;
}

/// Last row of the Camera section, after the optional manage-photos row.
- (NSInteger)backupControlRow
{
    return CELL_CAMERA_MANAGE_PHOTOS + ([self shouldShowManageSelectedPhotosRow] ? 1 : 0);
}

- (BOOL)isBackupControlIndexPath:(NSIndexPath *)indexPath
{
    return indexPath.section == SECTION_CAMERA
        && self.backupControlRowVisible
        && indexPath.row == [self backupControlRow];
}

/// Face ID / Touch ID keeps the account out of Files unless this row allows it.
- (BOOL)shouldShowFilesAccessRow
{
    return _connection.touchIdEnabled;
}

- (BOOL)isFilesAccessIndexPath:(NSIndexPath *)indexPath
{
    return indexPath.section == SECTION_ACCOUNT
        && self.filesAccessRowVisible
        && indexPath.row == CELL_ACCOUNT_FILES_ACCESS;
}

// The status/retry row remains available when turning off Face ID hides the switch.
- (BOOL)isFilesSyncIndexPath:(NSIndexPath *)indexPath
{
    return indexPath.section == SECTION_ACCOUNT
        && self.filesSyncStatusCell
        && indexPath.row == CELL_ACCOUNT_FILES_ACCESS + self.filesAccessRowVisible;
}

/// Maps a logical section index to the corresponding storyboard section index.
/// SECTION_DISPLAY is fully programmatic (no storyboard counterpart),
/// so sections after it are shifted by -1.
- (NSInteger)storyboardSectionForSection:(NSInteger)section {
    if (section > SECTION_DISPLAY) {
        return section - 1;
    }
    return section;
}

- (NSIndexPath *)storyboardIndexPathForIndexPath:(NSIndexPath *)indexPath {
    NSInteger sbSection = [self storyboardSectionForSection:indexPath.section];
    if (sbSection != indexPath.section) {
        return [NSIndexPath indexPathForRow:indexPath.row inSection:sbSection];
    }
    return indexPath;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [super numberOfSectionsInTableView:tableView] + 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    if (section == SECTION_WIKI && ![self shouldShowWikiSection]) {
        return 0;
    }
    if (section == SECTION_DISPLAY) {
        return 1;
    }
    NSInteger count = [super tableView:tableView numberOfRowsInSection:[self storyboardSectionForSection:section]];
    if (section == SECTION_ACCOUNT) {
        NSAssert(count == CELL_ACCOUNT_FILES_ACCESS,
                 @"Account storyboard has %ld rows, expected %ld; update CELL_ACCOUNT_FILES_ACCESS",
                 (long)count, (long)CELL_ACCOUNT_FILES_ACCESS);
        if (self.filesAccessRowVisible) {
            count += 1;
        }
        if (self.filesSyncStatusCell) {
            count += 1;
        }
    }
    if (section == SECTION_CAMERA) {
        NSAssert(count == CELL_CAMERA_MANAGE_PHOTOS,
                 @"Camera storyboard has %ld rows, expected %ld; update CELL_CAMERA_MANAGE_PHOTOS",
                 (long)count, (long)CELL_CAMERA_MANAGE_PHOTOS);
        if ([self shouldShowManageSelectedPhotosRow]) {
            count += 1;
        }
        if (self.backupControlRowVisible) {
            count += 1;
        }
    }
    return count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell;
    if ([self isAppearanceIndexPath:indexPath]) {
        cell = [self appearanceCell];
    } else if ([self isManageSelectedPhotosIndexPath:indexPath]) {
        cell = [self manageSelectedPhotosCell];
    } else if ([self isBackupControlIndexPath:indexPath]) {
        cell = [self backupControlCell];
    } else if ([self isFilesAccessIndexPath:indexPath]) {
        cell = [self filesAccessCell];
    } else if ([self isFilesSyncIndexPath:indexPath]) {
        cell = self.filesSyncStatusCell;
    } else {
        cell = [super tableView:tableView cellForRowAtIndexPath:[self storyboardIndexPathForIndexPath:indexPath]];
    }
    [self configureSettingsAccessoryForCell:cell atIndexPath:indexPath];
    [self configureFontsForCell:cell];
    return cell;
}

// Configure content before measuring, including storyboard rows whose title is empty.
- (void)configureSettingsAccessoryForCell:(UITableViewCell *)cell atIndexPath:(NSIndexPath *)indexPath
{
    // Appearance cell keeps its segmented-control accessoryView untouched.
    if ([self isAppearanceIndexPath:indexPath] || [self isBackupControlIndexPath:indexPath]
        || [self isFilesAccessIndexPath:indexPath] || [self isFilesSyncIndexPath:indexPath]) {
        cell.accessoryType = UITableViewCellAccessoryNone;
    } else
    // Check if this is the logout cell, privacy policy, or manage-selected-photos cell
    if (indexPath.section == SECTION_LOGOUT ||
        (indexPath.section == SECTION_ABOUT && indexPath.row == CELL_PRIVACY) ||
        [self isManageSelectedPhotosIndexPath:indexPath]) {
        // Create a custom accessory view with the chevron shifted 5px to the left
        // Instead of using the standard accessory type
        cell.accessoryType = UITableViewCellAccessoryNone;

        // Create a custom view for the accessory
        UIView *customAccessoryView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 15, 20)];

        // Create a chevron image view
        UIImage *chevronImage = nil;
        chevronImage = [UIImage systemImageNamed:@"chevron.right"];
        if (!chevronImage) {
            chevronImage = [UIImage imageNamed:@"arrowright2"];
        }
        UIImageView *chevronImageView = [[UIImageView alloc] initWithImage:chevronImage];

        // Keep the chevron within its accessory bounds.
        chevronImageView.frame = CGRectMake(0, 2, 12, 16); // Reduced size from 15x20 to 12x16
        chevronImageView.contentMode = UIViewContentModeScaleAspectFit;
        chevronImageView.tintColor = [SeafTheme tertiaryText];

        [customAccessoryView addSubview:chevronImageView];
        cell.accessoryView = customAccessoryView;

        // Only set the specific logout styling for the logout cell
        if (indexPath.section == SECTION_LOGOUT) {
            // Ensure the logout text is set properly
            cell.textLabel.text = NSLocalizedString(@"Log out", @"Seafile");
            cell.textLabel.textAlignment = NSTextAlignmentLeft;
            cell.textLabel.textColor = BAR_COLOR_ORANGE;
        }
    } else {
        // Card padding supplies the trailing spacing.
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
    }

}

static void ConfigureSettingsLabel(UILabel *label, UIFont *font)
{
    label.font = font;
    label.adjustsFontForContentSizeCategory = NO;
    label.numberOfLines = 0;
    label.lineBreakMode = NSLineBreakByWordWrapping;
}

- (void)configureFontsForCell:(UITableViewCell *)cell
{
    UIFont *font = [UIFont systemFontOfSize:17.0];
    UILabel *title = cell.textLabel;
    UILabel *detail = cell.detailTextLabel;
    ConfigureSettingsLabel(title, font);
    BOOL smallDetail = cell == self.backupPauseCell || cell == self.filesAccessSwitchCell || cell == self.filesSyncStatusCell;
    ConfigureSettingsLabel(detail, smallDetail ? [UIFont systemFontOfSize:14.0] : font);
    for (UIView *view in cell.contentView.subviews) {
        if (view != title && view != detail && [view isKindOfClass:UILabel.class]) {
            ConfigureSettingsLabel((UILabel *)view, font);
        }
    }
}

// Measure and position the labels using the same wrapping rule.
static CGFloat SettingsLabelFrames(UILabel *title, UILabel *detail, CGFloat width, CGRect *titleFrame, CGRect *detailFrame)
{
    CGSize fittingSize = CGSizeMake(width, CGFLOAT_MAX);
    CGSize titleSize = title.text.length ? [title sizeThatFits:fittingSize] : CGSizeZero;
    *titleFrame = CGRectMake(0, 0, width, titleSize.height);
    *detailFrame = CGRectZero;
    if (!detail.text.length || detail.hidden) return titleSize.height;

    CGSize detailSize = [detail sizeThatFits:fittingSize];
    CGFloat detailWidth = ceil(detailSize.width);
    if (ceil(titleSize.width) + kSettingsCellHorizontalSpacing + detailWidth > width) {
        *detailFrame = CGRectMake(0, titleSize.height + 4.0, width, detailSize.height);
        return CGRectGetMaxY(*detailFrame);
    }

    CGFloat height = MAX(titleSize.height, detailSize.height);
    *titleFrame = CGRectMake(0, (height - titleSize.height) / 2,
                             width - detailWidth - kSettingsCellHorizontalSpacing, titleSize.height);
    *detailFrame = CGRectMake(width - detailWidth, (height - detailSize.height) / 2, detailWidth, detailSize.height);
    return height;
}

- (CGFloat)heightForSettingsCell:(UITableViewCell *)cell width:(CGFloat)width
{
    [self installSettingsSwitchConstraintsIfNeeded];
    CGFloat available = MAX(1, width - 2 * (CELL_PADDING_HORIZONTAL + kSettingsCellContentInset));
    CGFloat accessoryWidth = cell.accessoryView.bounds.size.width;
    if (accessoryWidth > 0) available = MAX(1, available - accessoryWidth - kSettingsCellHorizontalSpacing);
    for (UIView *view in cell.contentView.subviews) {
        if ([view isKindOfClass:UISwitch.class]) {
            available = MAX(1, available - view.bounds.size.width - kSettingsCellHorizontalSpacing);
        } else if (view.tag == kSettingsInfoButtonTag) {
            available = MAX(1, available - kSettingsInfoButtonWidth - kSettingsInfoButtonGap);
        }
    }
    UILabel *title = cell.textLabel;
    UILabel *detail = cell.detailTextLabel;
    CGRect titleFrame, detailFrame;
    CGFloat height = SettingsLabelFrames(title, detail, available, &titleFrame, &detailFrame);
    for (UIView *view in cell.contentView.subviews) {
        if (![view isKindOfClass:UILabel.class] || view == title || view == detail || view.hidden) continue;
        height = MAX(height, [view sizeThatFits:CGSizeMake(available, CGFLOAT_MAX)].height);
    }
    return MAX(50, ceil(height) + 20);
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if (indexPath.section == SECTION_WIKI && ![self shouldShowWikiSection]) return 0;
    UITableViewCell *cell = [self tableView:tableView cellForRowAtIndexPath:indexPath];
    CGFloat width = CGRectGetWidth(tableView.bounds) - tableView.safeAreaInsets.left - tableView.safeAreaInsets.right;
    return [self heightForSettingsCell:cell width:width];
}

- (NSInteger)tableView:(UITableView *)tableView indentationLevelForRowAtIndexPath:(NSIndexPath *)indexPath
{
    if ([self isAppearanceIndexPath:indexPath] || [self isManageSelectedPhotosIndexPath:indexPath]
        || [self isBackupControlIndexPath:indexPath] || [self isFilesAccessIndexPath:indexPath]
        || [self isFilesSyncIndexPath:indexPath]) {
        return 1;
    }
    return [super tableView:tableView indentationLevelForRowAtIndexPath:[self storyboardIndexPathForIndexPath:indexPath]];
}

- (UITableViewCell *)appearanceCell
{
    UITableViewCell *cell = [[SeafSettingsCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = NSLocalizedString(@"Appearance", @"Seafile");

    NSArray *items = @[NSLocalizedString(@"System", @"Seafile"),
                       NSLocalizedString(@"Light", @"Seafile"),
                       NSLocalizedString(@"Dark", @"Seafile")];
    UISegmentedControl *segmented = [[UISegmentedControl alloc] initWithItems:items];
    segmented.selectedSegmentIndex = (NSInteger)[SeafTheme currentPreference];
    [segmented addTarget:self action:@selector(appearanceSegmentedChanged:) forControlEvents:UIControlEventValueChanged];
    [segmented sizeToFit];
    cell.accessoryView = segmented;
    return cell;
}

- (UITableViewCell *)manageSelectedPhotosCell
{
    UITableViewCell *cell = [[SeafSettingsCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = NSLocalizedString(@"Manage Selected Photos", @"Seafile");
    cell.textLabel.textColor = [SeafTheme primaryText];
    return cell;
}

/// Keep the switch aligned with the title and paused status in narrow windows.
- (UITableViewCell *)backupControlCell
{
    if (!self.backupPauseCell) {
        UITableViewCell *cell = [[SeafSettingsCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.textLabel.text = NSLocalizedString(@"Pause Auto Upload", @"Seafile");
        cell.detailTextLabel.text = NSLocalizedString(@"Paused", @"Seafile");
        UISwitch *pauseSwitch = [[UISwitch alloc] init];
        pauseSwitch.accessibilityIdentifier = @"backup_pause_switch";
        pauseSwitch.accessibilityLabel = cell.textLabel.text;
        [pauseSwitch addTarget:self action:@selector(backupPauseSwitchFlip:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = pauseSwitch;
        self.backupPauseCell = cell;
        self.backupPauseSwitch = pauseSwitch;
        self.backupPausedLabel = cell.detailTextLabel;
    }
    BOOL paused = _connection.photoBackupPaused;
    [self.backupPauseSwitch setOn:paused animated:NO];
    self.backupPausedLabel.hidden = !paused;
    return self.backupPauseCell;
}

- (void)backupPauseSwitchFlip:(UISwitch *)sender
{
    _connection.photoBackupPaused = sender.on;
    self.backupPausedLabel.hidden = !sender.on;
    // Drops the "N photos remain" header status while paused.
    [self reloadSectionIfConsistent:SECTION_CAMERA];
    SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
    [appdelegate checkBackgroundUploadStatus];
}

#pragma mark - Files access with Face ID / Touch ID (issue #562)

- (UITableViewCell *)filesAccessCell
{
    if (!self.filesAccessSwitchCell) {
        UITableViewCell *cell = [[SeafSettingsCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
        cell.textLabel.text = NSLocalizedString(@"Allow Access in Files App", @"Seafile");
        cell.detailTextLabel.textColor = [SeafTheme secondaryText];
        UISwitch *accessSwitch = [[UISwitch alloc] init];
        accessSwitch.accessibilityIdentifier = @"allow_files_app_switch";
        accessSwitch.accessibilityLabel = cell.textLabel.text;
        [accessSwitch addTarget:self action:@selector(filesAccessSwitchFlip:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = accessSwitch;
        self.filesAccessSwitchCell = cell;
        self.filesAccessSwitch = accessSwitch;
    }
    BOOL allowed = _connection.allowFilesAppWithTouchId;
    [self.filesAccessSwitch setOn:allowed animated:NO];
    self.filesAccessSwitch.enabled = !self.filesSyncInProgress;
    self.filesAccessSwitchCell.detailTextLabel.text = allowed
        ? NSLocalizedString(@"You allow access from the Files app and other apps' file pickers without Seafile's Face ID / Touch ID lock.", @"Seafile")
        : NSLocalizedString(@"Seafile blocks access to this account from the Files app and other apps' file pickers.", @"Seafile");
    return self.filesAccessSwitchCell;
}

- (void)filesAccessSwitchFlip:(UISwitch *)sender
{
    SeafConnection *conn = _connection;
    if (!conn.touchIdEnabled || self.filesSyncInProgress) {
        sender.on = conn.allowFilesAppWithTouchId;
        return;
    }
    BOOL allow = sender.on;
    NSUInteger generation = self.filesSyncGeneration;
    void (^apply)(BOOL) = ^(BOOL confirmed) {
        if (conn != self.connection || generation != self.filesSyncGeneration) return;
        if (!confirmed) {
            [sender setOn:conn.allowFilesAppWithTouchId animated:YES];
            return;
        }
        conn.allowFilesAppWithTouchId = allow;
        [self syncFilesDomainForConnection:conn reportFailure:YES];
    };
    if (allow) {
        [self confirmAllowFilesAccess:apply];
    } else {
        [self confirmRemovalFromFilesAppForBiometry:LABiometryTypeNone completion:apply];
    }
}

- (UITableViewCell *)filesSyncCell
{
    if (!self.filesSyncInProgress && !self.filesSyncFailure) return nil;
    UITableViewCell *cell = [[SeafSettingsCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.accessibilityIdentifier = @"files_sync_status";
    if (self.filesSyncInProgress) {
        cell.textLabel.text = NSLocalizedString(@"Updating Files access…", @"Seafile");
        cell.textLabel.textColor = [SeafTheme secondaryText];
    } else {
        cell.textLabel.text = NSLocalizedString(@"Retry", @"Seafile");
        cell.textLabel.textColor = BAR_COLOR_ORANGE;
        cell.detailTextLabel.text = self.filesSyncFailure;
        cell.accessibilityTraits |= UIAccessibilityTraitButton;
    }
    return cell;
}

- (void)retryFailedFilesSyncIfVisible:(NSNotification *)notification
{
    if (self.filesSyncFailure && self.isVisible && !self.presentedViewController) {
        [self syncFilesDomainForConnection:self.connection reportFailure:NO];
    }
}

- (SeafFileProviderDomainManager *)filesDomainManager
{
    return [SeafFileProviderDomainManager shared];
}

- (void)syncFilesDomainForConnection:(SeafConnection *)conn reportFailure:(BOOL)reportFailure
{
    if (!conn || conn != self.connection || self.filesSyncInProgress) return;
    BOOL wantsDomain = [SeafFileProviderDomainManager connectionWantsDomain:conn];
    NSUInteger generation = ++self.filesSyncGeneration;
    self.filesSyncInProgress = YES;
    self.filesSyncFailure = nil;
    // A section reload leaves the reused storyboard cells at their old heights
    // when showing or hiding the Files switch and status rows.
    [self reloadTableData];

    __weak typeof(self) weakSelf = self;
    [self.filesDomainManager ensureDomainForConnection:conn completion:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self = weakSelf;
            if (self.connection != conn || generation != self.filesSyncGeneration) return;
            self.filesSyncInProgress = NO;
            // Lookup or update can fail with a domain still present. Reverting
            // permission could cause a later reconcile to remove it.
            if (error) {
                self.filesSyncFailure = wantsDomain
                    ? NSLocalizedString(@"Access is allowed, but the system couldn't update this account in the Files app.", @"Seafile")
                    : NSLocalizedString(@"Seafile has blocked access, but the account and downloaded copies may still appear in the Files app.", @"Seafile");
            }
            [self reloadTableData];
            if (error && reportFailure) {
                [self reportFilesSyncError:error wantsDomain:wantsDomain generation:generation];
            }
        });
    }];
}

- (void)reportFilesSyncError:(NSError *)error wantsDomain:(BOOL)wantsDomain generation:(NSUInteger)generation
{
    if (generation != self.filesSyncGeneration || !self.isVisible) return;
    // The system can answer before the confirmation alert finishes dismissing.
    // Keep the inline retry row if the user has opened another screen instead.
    UIViewController *presented = self.presentedViewController;
    if (presented) {
        if (presented == self.filesAlert && presented.isBeingDismissed) {
            [presented.transitionCoordinator animateAlongsideTransition:nil completion:^(id context) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self reportFilesSyncError:error wantsDomain:wantsDomain generation:generation];
                });
            }];
        }
        return;
    }
    NSString *title = wantsDomain ? NSLocalizedString(@"Couldn't update Files access", @"Seafile")
                                  : NSLocalizedString(@"Couldn't remove account from Files", @"Seafile");
    [self confirmWithTitle:title
                   message:[NSString stringWithFormat:@"%@\n\n%@", self.filesSyncFailure, error.localizedDescription]
              confirmTitle:NSLocalizedString(@"Retry", @"Seafile")
               destructive:NO
                completion:^(BOOL retry) {
        if (retry && generation == self.filesSyncGeneration) {
            [self syncFilesDomainForConnection:self.connection reportFailure:YES];
        }
    }];
}

- (void)confirmAllowFilesAccess:(void (^)(BOOL confirmed))completion
{
    [self confirmWithTitle:NSLocalizedString(@"Allow Access in Files App?", @"Seafile")
                   message:NSLocalizedString(@"Files from this account will be available in the Files app, other apps' file pickers and system search, without Seafile's Face ID / Touch ID lock.", @"Seafile")
              confirmTitle:NSLocalizedString(@"Allow", @"Seafile")
               destructive:NO
                completion:completion];
}

/// Removing a domain is RemoveAll only: Files edits that are not uploaded yet are lost.
- (void)confirmRemovalFromFilesAppForBiometry:(LABiometryType)biometry completion:(void (^)(BOOL confirmed))completion
{
    NSString *title = NSLocalizedString(@"Remove from Files App?", @"Seafile");
    NSString *message = NSLocalizedString(@"Changes made in the Files app that haven't been uploaded yet will be lost, and downloaded copies will be removed from this device. Make sure your changes have been uploaded first.", @"Seafile");
    if (biometry != LABiometryTypeNone) {
        title = biometry == LABiometryTypeFaceID
            ? NSLocalizedString(@"Enable Face ID?", @"Seafile")
            : NSLocalizedString(@"Enable Touch ID?", @"Seafile");
        message = NSLocalizedString(@"If this account is in the Files app, enabling protection will remove it and its downloaded copies. Any changes that haven't been uploaded will be lost. Make sure your changes have been uploaded first.", @"Seafile");
    }
    [self confirmWithTitle:title
                   message:message
              confirmTitle:NSLocalizedString(@"Continue", @"Seafile")
               destructive:YES
                completion:completion];
}

- (void)confirmWithTitle:(NSString *)title message:(NSString *)message
            confirmTitle:(NSString *)confirmTitle destructive:(BOOL)destructive
              completion:(void (^)(BOOL confirmed))completion
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    self.filesAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", @"Seafile")
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) { completion(NO); }]];
    [alert addAction:[UIAlertAction actionWithTitle:confirmTitle
                                              style:destructive ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) { completion(YES); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)appearanceSegmentedChanged:(UISegmentedControl *)sender
{
    [SeafTheme setPreference:(SeafThemePreference)sender.selectedSegmentIndex];
}

#pragma mark - Duo outer-display layout

// How far `view` still sticks into the table's horizontal unsafe area.
// Measured from the table, not from the view's own safeAreaInsets. The outer
// display keeps an ~84pt status/camera column on the right. The table insets
// each cell's contentView into the safe area, but not the cell itself, so the
// card / separator added directly to the cell and the custom section headers
// still need this.
- (UIEdgeInsets)safeInsetsOfViewInTable:(UIView *)view
{
    if (!view || !self.tableView) return UIEdgeInsetsZero;
    CGFloat tableWidth = CGRectGetWidth(self.tableView.bounds);
    CGFloat width = CGRectGetWidth(view.bounds);
    if (tableWidth < 1 || width < 1) return UIEdgeInsetsZero;
    UIEdgeInsets tableSafe = self.tableView.safeAreaInsets;
    if (!view.superview) {
        // A header just built in viewForHeader is not in the hierarchy yet.
        // It is created at the table's width and placed at x = 0.
        CGFloat right = tableSafe.right - (tableWidth - width);
        return UIEdgeInsetsMake(0, tableSafe.left, 0, MAX(0, right));
    }
    CGRect rect = [view convertRect:view.bounds toView:self.tableView];
    CGFloat left = tableSafe.left - CGRectGetMinX(rect);
    CGFloat right = CGRectGetMaxX(rect) - (tableWidth - tableSafe.right);
    return UIEdgeInsetsMake(0, MAX(0, left), 0, MAX(0, right));
}

- (void)layoutSettingsChromeForCell:(UITableViewCell *)cell
{
    UIEdgeInsets safe = [self safeInsetsOfViewInTable:cell];
    UIView *card = [cell viewWithTag:999];
    if (card) {
        card.autoresizingMask = UIViewAutoresizingFlexibleHeight;
        CGFloat left = CELL_PADDING_HORIZONTAL + safe.left;
        CGFloat right = CELL_PADDING_HORIZONTAL + safe.right;
        card.frame = CGRectMake(left,
                                 0,
                                 MAX(0, CGRectGetWidth(cell.bounds) - left - right),
                                 CGRectGetHeight(cell.bounds));
    }
    if (card) {
        CGRect inner = CGRectInset(card.frame, kSettingsCellContentInset, 0);
        CGRect contentRect = [cell.contentView convertRect:inner fromView:cell];
        cell.contentView.insetsLayoutMarginsFromSafeArea = NO;
        cell.contentView.preservesSuperviewLayoutMargins = NO;
        UIEdgeInsets margins = UIEdgeInsetsMake(0, MAX(0, CGRectGetMinX(contentRect)), 0,
                                                MAX(0, CGRectGetWidth(cell.contentView.bounds) - CGRectGetMaxX(contentRect)));
        if (!UIEdgeInsetsEqualToEdgeInsets(cell.contentView.layoutMargins, margins)) {
            cell.contentView.layoutMargins = margins;
        }
        // Standard cells use UIKit's frame layout. Keep both labels and the
        // accessory within the same card padding after that layout completes.
        CGFloat trailing = CGRectGetMaxX(contentRect);
        if (cell.accessoryView) {
            CGRect accessory = cell.accessoryView.frame;
            accessory.origin.x = CGRectGetMaxX(inner) - accessory.size.width;
            cell.accessoryView.frame = accessory;
            CGFloat accessoryLeading = accessory.origin.x - kSettingsCellHorizontalSpacing;
            trailing = MIN(trailing, [cell.contentView convertPoint:CGPointMake(accessoryLeading, 0) fromView:cell].x);
        }
        UILabel *detail = cell.detailTextLabel;
        UILabel *label = cell.textLabel;
        CGFloat leading = CGRectGetMinX(contentRect);
        CGFloat width = MAX(1, trailing - leading);
        CGRect titleFrame, detailFrame;
        CGFloat height = SettingsLabelFrames(label, detail, width, &titleFrame, &detailFrame);
        CGFloat top = (contentRect.size.height - height) / 2;
        if (label.text.length) {
            label.frame = CGRectOffset(titleFrame, leading, top);
        }
        if (detail.text.length && !detail.hidden) {
            detail.frame = CGRectOffset(detailFrame, leading, top);
        }
        BOOL hasSwitch = NO;
        for (UIView *view in cell.contentView.subviews) {
            if ([view isKindOfClass:UISwitch.class]) hasSwitch = YES;
        }
        if (!hasSwitch) {
            // Storyboard-only labels, such as Privacy Policy, use frame layout.
            for (UIView *view in cell.contentView.subviews) {
                if (![view isKindOfClass:UILabel.class] || view == label || view == detail) continue;
                CGFloat height = [view sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height;
                view.frame = CGRectMake(leading, (contentRect.size.height - height) / 2, width, height);
            }
        }
    }
    UIView *separator = [cell viewWithTag:888];
    if (separator) {
        CGFloat leftInset = SEAF_SEPARATOR_LEFT_INSET + safe.left;
        CGFloat rightInset = SEAF_SEPARATOR_RIGHT_INSET + safe.right;
        CGFloat height = SEAF_SEPARATOR_HEIGHT_IN(cell);
        separator.autoresizingMask = UIViewAutoresizingFlexibleTopMargin;
        separator.frame = CGRectMake(leftInset,
                                      CGRectGetHeight(cell.bounds) - height,
                                      MAX(0, CGRectGetWidth(cell.bounds) - leftInset - rightInset),
                                      height);
    }
}

- (void)pinSwitch:(UISwitch *)toggle label:(UILabel *)label
{
    UIView *content = toggle.superview;
    if (!toggle || !content) return;
    toggle.translatesAutoresizingMaskIntoConstraints = NO;
    [toggle setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [toggle setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    // Card-relative margins are updated after every cell layout.
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithObjects:
        [toggle.trailingAnchor constraintEqualToAnchor:content.layoutMarginsGuide.trailingAnchor],
        [toggle.centerYAnchor constraintEqualToAnchor:content.centerYAnchor],
        nil];

    if (label && label.superview == content) {
        label.translatesAutoresizingMaskIntoConstraints = NO;
        label.numberOfLines = 0;
        label.lineBreakMode = NSLineBreakByWordWrapping;
        [label setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
        [constraints addObject:[label.leadingAnchor constraintEqualToAnchor:content.layoutMarginsGuide.leadingAnchor]];
        [constraints addObject:[label.centerYAnchor constraintEqualToAnchor:content.centerYAnchor]];
        // Multiline labels grow with the measured row height.
        [constraints addObject:[label.trailingAnchor constraintLessThanOrEqualToAnchor:toggle.leadingAnchor constant:-kSettingsCellHorizontalSpacing]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
}

/// An "i" right after the label of a format switch; it explains the switch on demand
/// instead of a help row that is always on screen.
- (void)addInfoButtonAfterLabel:(UILabel *)label toggle:(UISwitch *)toggle action:(SEL)action
{
    UIView *content = toggle.superview;
    if (!label || !content || label.superview != content) return;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *symbolConfig =
        [UIImageSymbolConfiguration configurationWithPointSize:kSettingsInfoIconPointSize
                                                        weight:UIImageSymbolWeightRegular
                                                         scale:UIImageSymbolScaleMedium];
    UIImage *infoImage = [UIImage systemImageNamed:@"info.circle" withConfiguration:symbolConfig];
    [button setImage:infoImage forState:UIControlStateNormal];
    [button setPreferredSymbolConfiguration:symbolConfig forImageInState:UIControlStateNormal];
    button.tintColor = [SeafTheme secondaryText];
    button.tag = kSettingsInfoButtonTag;
    NSString *about = NSLocalizedString(@"About", @"Seafile");
    button.accessibilityLabel = label.text.length > 0 ? [NSString stringWithFormat:@"%@, %@", about, label.text] : about;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [content addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [button.leadingAnchor constraintEqualToAnchor:label.trailingAnchor constant:kSettingsInfoButtonGap],
        [button.centerYAnchor constraintEqualToAnchor:label.centerYAnchor],
        [button.trailingAnchor constraintLessThanOrEqualToAnchor:toggle.leadingAnchor constant:-kSettingsCellHorizontalSpacing],
        [button.widthAnchor constraintEqualToConstant:kSettingsInfoButtonWidth],
        [button.heightAnchor constraintEqualToConstant:44],
    ]];
}

- (void)showLivePhotoUploadHelp
{
    [self showSettingHelpWithTitle:_enableHeicLabel.text
                           message:NSLocalizedStringWithDefaultValue(
        @"CameraUploadLivePhotoHelp", nil, NSBundle.mainBundle,
        @"When on, Live Photos are uploaded as HEIC files that include the video. When off, only the still photo is uploaded.\n\nChanges apply to photos backed up from now on. Photos already uploaded are not uploaded again.",
        @"Explanation of the Upload Live Photo switch in camera upload settings")];
}

- (void)showJpgFormatHelp
{
    [self showSettingHelpWithTitle:_useJpgLabel.text
                           message:NSLocalizedStringWithDefaultValue(
        @"CameraUploadFormatHelp", nil, NSBundle.mainBundle,
        @"When on, HEIC and HEIF photos are converted to JPG before upload. With “Upload Live Photo” on, Live Photos are still uploaded as HEIC.\n\nChanges apply to photos backed up from now on. Photos already uploaded are not uploaded again.",
        @"Explanation of the Use JPG Format switch in camera upload settings")];
}

- (void)showSettingHelpWithTitle:(NSString *)title message:(NSString *)message
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"OK", @"Seafile")
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)installSettingsSwitchConstraintsIfNeeded
{
    if (self.settingsSwitchConstraintsInstalled) return;
    if (!_enableTouchIDSwitch.superview) return;
    [self pinSwitch:_enableTouchIDSwitch label:_enableTouchIDLabel];
    [self pinSwitch:_autoSyncSwitch label:_autoCameraUploadLabel];
    [self pinSwitch:_videoSyncSwitch label:_videoSyncLabel];
    [self pinSwitch:_wifiOnlySwitch label:_wifiOnlyLabel];
    [self pinSwitch:_backgroundSyncSwitch label:_backgroundSyncLable];
    [self pinSwitch:_enableUploadHeic label:_enableHeicLabel];
    [self pinSwitch:_useJpgSwitch label:_useJpgLabel];
    [self addInfoButtonAfterLabel:_enableHeicLabel toggle:_enableUploadHeic action:@selector(showLivePhotoUploadHelp)];
    [self addInfoButtonAfterLabel:_useJpgLabel toggle:_useJpgSwitch action:@selector(showJpgFormatHelp)];
    [self pinSwitch:_wikiSwitch label:_wikiSwitchLabel];
    [self pinSwitch:_autoClearPasswdSwitch label:_autoClearPasswdLabel];
    [self pinSwitch:_localDecrySwitch label:_localDecryLabel];
    self.settingsSwitchConstraintsInstalled = YES;
}

- (void)layoutSettingsHeader:(UIView *)header
{
    UILabel *titleLabel = (UILabel *)[header viewWithTag:770];
    if (![titleLabel isKindOfClass:[UILabel class]]) return;
    UIEdgeInsets safe = [self safeInsetsOfViewInTable:header];
    CGFloat leading = 30.0 + safe.left;
    CGFloat trailing = 16.0 + safe.right;
    CGFloat width = MAX(0, CGRectGetWidth(header.bounds) - leading - trailing);
    titleLabel.frame = CGRectMake(leading, 5, width, [titleLabel sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height);
}

#pragma mark - Table view delegate

- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([cell isKindOfClass:[SeafSettingsCell class]]) {
        __weak typeof(self) weakSelf = self;
        ((SeafSettingsCell *)cell).layoutCardContent = ^(UITableViewCell *layoutCell) {
            [weakSelf layoutSettingsChromeForCell:layoutCell];
        };
    }
    // Ensure cell and content view are clear to show the custom background
    cell.backgroundColor = [UIColor clearColor];
    cell.contentView.backgroundColor = [UIColor clearColor];
    // Set selection style to none to remove the highlighting effect when tapped
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    // For all cells, apply indentation
    cell.indentationLevel = 1;  // Each indentation level is typically 10 points
    cell.indentationWidth = 30; // Override the default width

    // Define vertical padding (minimal, just for visual separation if needed)
    CGFloat verticalPadding = 0; // Remove extra vertical padding
    CGFloat bottomPadding = 0;

    // Remove previous custom background view if reusing cell
    UIView *existingBackground = [cell viewWithTag:999];
    [existingBackground removeFromSuperview];
    
    // Remove any existing separator view
    UIView *existingSeparator = [cell viewWithTag:888];
    [existingSeparator removeFromSuperview];

    // Create the card background view
    UIView *cardBackgroundView = [[UIView alloc] init];
    cardBackgroundView.tag = 999;
    cardBackgroundView.backgroundColor = [SeafTheme primarySurface];
    cardBackgroundView.layer.cornerRadius = CELL_CORNER_RADIUS;
    cardBackgroundView.clipsToBounds = YES;

    // Determine corners to round
    NSInteger numberOfRowsInSection = [tableView numberOfRowsInSection:indexPath.section];
    BOOL isFirstCell = (indexPath.row == 0);
    BOOL isLastCell = (indexPath.row == numberOfRowsInSection - 1);

    if (isFirstCell && isLastCell) {
        cardBackgroundView.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner | kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
    } else if (isFirstCell) {
        cardBackgroundView.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    } else if (isLastCell) {
        cardBackgroundView.layer.maskedCorners = kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
    } else {
        cardBackgroundView.layer.cornerRadius = 0; // No rounding for middle cells
    }

    // Insert the custom background view BELOW the cell's content view.
    // Frame follows the safe area; FlexibleWidth would stretch it back under
    // the Duo camera column on the next bounds change.
    cardBackgroundView.autoresizingMask = UIViewAutoresizingFlexibleHeight;
    [cell insertSubview:cardBackgroundView belowSubview:cell.contentView];

    // Add separator line for all cells except the last one in each section
    if (!isLastCell) {
        UIView *separatorView = [[UIView alloc] init];
        separatorView.tag = 888;
        separatorView.backgroundColor = [SeafTheme separator];
        separatorView.autoresizingMask = UIViewAutoresizingFlexibleTopMargin;
        [cell insertSubview:separatorView aboveSubview:cardBackgroundView];
    }
    [self layoutSettingsChromeForCell:cell];
    [self installSettingsSwitchConstraintsIfNeeded];

    // Manage Separators - hide default separators
    cell.separatorInset = UIEdgeInsetsMake(0, 0, 0, cell.bounds.size.width);
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    // Keep existing selection logic, but deselect visually immediately
    // The visual feedback comes from the row action itself (navigation, alert, etc.)
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    if (indexPath.section == SECTION_ACCOUNT) {
        if ([self isFilesSyncIndexPath:indexPath] && self.filesSyncFailure) {
            [self syncFilesDomainForConnection:self.connection reportFailure:YES];
        } else if (indexPath.row == 0) {
            Debug("Switch Account");
            UIStoryboard *startStoryboard = [UIStoryboard storyboardWithName:@"SeafStart" bundle:nil];
            UINavigationController *navController = [startStoryboard instantiateInitialViewController];
            StartViewController *startVC = (StartViewController *)navController.topViewController;
            startVC.hidesBottomBarWhenPushed = YES;
            
            if (IsIpad()) {
                // Configure modal presentation style for iPad
                navController.modalPresentationStyle = UIModalPresentationFormSheet;
                
                // Configure navigation bar appearance
                navController.navigationBar.tintColor = BAR_COLOR;
                navController.navigationBar.barTintColor = [SeafTheme primarySurface];
                navController.navigationBar.translucent = NO;

                [SeafNavigationBarStyler applyStandardAppearanceToNavigationController:navController];
                
                // Present the new view controller after dismissing any existing one
                dispatch_async(dispatch_get_main_queue(), ^ {
                    SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
                    [appdelegate.window.rootViewController presentViewController:navController animated:YES completion:nil];
                });
            } else {
                [self.navigationController pushViewController:startVC animated:YES];
            }
        } else if (indexPath.row == 1) {// Select the quota cell
            [self updateAccountInfo];
        }
    } else if (indexPath.section == SECTION_CAMERA) {
        Debug("selected %ld, autoSync: %d", (long)indexPath.row, self.autoSync);
        if (indexPath.row == CELL_CAMERA_DESTINATION) {
            if (self.autoSync) {
                [self popupRepoChoose:^(UIViewController *c, SeafDir *dir) {
                    SeafRepo *repo = (SeafRepo *)dir;
                    Debug("Choose repo %@ for photo auto upload, encryped:%d", repo.name, repo.encrypted);
                    if (repo.encrypted) {
                        return;
                    } else {
                        [self dismissViewController:c];
                    }
                    [self setAutoSyncRepo:repo];
                } cancel:^(UIViewController *c) {
                    [self dismissViewController:c];
                }];
            } else {
                [self alertWithTitle:NSLocalizedString(@"Auto upload should be enabled first.", @"Seafile")];
            }
        } else if ([self isManageSelectedPhotosIndexPath:indexPath]) {
            [Utils presentLimitedLibraryPickerFromViewController:self];
        }
    } else if (indexPath.section == SECTION_UPDOWNLOAD) {
        Debug("selected %ld, autoSync: %d", (long)indexPath.row, self.autoSync);
        if (indexPath.row == CELL_UPLOAD) {
            SeafSyncInfoViewController *syncInfoVC = [[SeafSyncInfoViewController alloc] initWithType:UPLOAD_DETAIL];
            syncInfoVC.hidesBottomBarWhenPushed = YES;
            [self.navigationController pushViewController:syncInfoVC animated:YES];
        } else if (indexPath.row == CELL_DOWNLOAD) {
            SeafSyncInfoViewController *syncInfoVC = [[SeafSyncInfoViewController alloc] initWithType:DOWNLOAD_DETAIL];
            syncInfoVC.hidesBottomBarWhenPushed = YES;
            [self.navigationController pushViewController:syncInfoVC animated:YES];
        }
    } else if (indexPath.section == SECTION_CACHE) {
        Debug("selected %ld, autoSync: %d", (long)indexPath.row, self.autoSync);
        if (indexPath.row == CELL_CACHE_SIZE) {
        } else if (indexPath.row == CELL_CACHE_WIPE) {
            [self alertWithTitle:MSG_CLEAR_CACHE message:nil yes:^{
                SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
                [(SeafDetailViewController *)[appdelegate detailViewControllerAtIndex:TABBED_SETTINGS] setPreViewItem:nil master:nil];
                [_connection clearAccountCache];
                long long cacheSize = [SeafStorage.sharedObject cacheSize];
                _cacheCell.detailTextLabel.text = [FileSizeFormatter stringFromLongLong:cacheSize];
            } no:nil];
        }
    } else if (indexPath.section == SECTION_ENC) {
        if (indexPath.row == CELL_CLEAR_PASSWORD) {
            [_connection clearRepoPasswords];
            [SVProgressHUD showSuccessWithStatus:NSLocalizedString(@"Clear libraries passwords successfully.", @"Seafile")];
        }
    } else if (indexPath.section == SECTION_ABOUT) {
        _state = (int)indexPath.row;
        switch ((indexPath.row)) {
            case CELL_SERVER:
                [[UIApplication sharedApplication] openURL:[NSURL URLWithString:[NSString stringWithFormat:@"%@/", _connection.address]] options:@{} completionHandler:nil];
                break;
            case CELL_PRIVACY:
                [self privacyPolicyVC];
                break;
            default:
                break;
        }
    } else if (indexPath.section == SECTION_LOGOUT) {
        [self logOut];
    }
}

- (void)privacyPolicyVC {
    SeafPrivacyPolicyViewController *vc = [[SeafPrivacyPolicyViewController alloc] init];
    if (IsIpad()) {
        SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
        [appdelegate showDetailView:vc];
    } else {
        vc.hidesBottomBarWhenPushed = true;
        [self.navigationController pushViewController:vc animated:true];
    }
}

- (void)logOut
{
    [self alertWithTitle:MSG_LOG_OUT message:nil yes:^{
        Debug("Log out %@ %@", _connection.address, _connection.username);
        [_connection logout];
        
        SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
        [appdelegate exitAccount];
    } no:nil];
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (section == SECTION_WIKI && ![self shouldShowWikiSection]) {
        return nil;
    }
    NSString *sectionNames[] = {
        NSLocalizedString(@"Account Info", @"Seafile"),
        NSLocalizedString(@"Camera Upload", @"Seafile"),
        NSLocalizedString(@"Upload & Download", @"Seafile"),
        NSLocalizedString(@"Wiki", @"Seafile"),
        NSLocalizedString(@"Cache", @"Seafile"),
        NSLocalizedString(@"Encrypted Libraries", @"Seafile"),
        NSLocalizedString(@"Display", @"Seafile"),
        NSLocalizedString(@"About", @"Seafile"),
        @"",
    };
    if (section < SECTION_ACCOUNT || section > SECTION_LOGOUT)
        return nil;
    // While paused the switch row shows the state (as on Android); a leftover
    // "N photos remain" from before the pause would be misleading.
    if (section == SECTION_CAMERA && _connection.inAutoSync && !_connection.photoBackupPaused) {
        NSString *remainStr = @"";
        if (_connection.isCheckingPhotoLibrary || [_connection photoBackupNeedsUploadDir]) {
            remainStr = NSLocalizedString(@"Prepare for backup", @"Seafile");
        } else {
            NSUInteger num = _connection.photosInSyncing;
            if (num == 0) {
                remainStr = NSLocalizedString(@"All photos synced", @"Seafile");
            } else if (num == 1) {
                remainStr = NSLocalizedString(@"1 photo remain", @"Seafile");
            } else {
                remainStr = [NSString stringWithFormat:NSLocalizedString(@"%ld photos remain", @"Seafile"), num];
            }
#if DEBUG
//            remainStr = [remainStr stringByAppendingFormat:@" /uploading count is %ld", _connection.photoBackup.photosInUploadingArray];
#endif
        }
        return [sectionNames[section] stringByAppendingFormat:@"\t %@", remainStr];
    }
    return sectionNames[section];
}

// Custom header view with 30-point left indentation for the title
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section
{
    // First get the title from the standard method
    NSString *title = [self tableView:tableView titleForHeaderInSection:section];
    if (!title || [title isEqualToString:@""]) {
        return nil;
    }
    
    // Width matches the table so safe-area math works before the header is inserted.
    UIView *headerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tableView.bounds.size.width, 35)];
    headerView.backgroundColor = [UIColor clearColor];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.tag = 770;
    titleLabel.font = [UIFont systemFontOfSize:kSettingsHeaderFontSize];
    titleLabel.numberOfLines = 0;
    titleLabel.textColor = [SeafTheme secondaryText];
    titleLabel.text = title;
    titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    [headerView addSubview:titleLabel];
    [self layoutSettingsHeader:headerView];

    return headerView;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section
{
    if (section == SECTION_WIKI && ![self shouldShowWikiSection]) {
        return CGFLOAT_MIN;
    }
    NSString *title = [self tableView:tableView titleForHeaderInSection:section];
    if (!title || [title isEqualToString:@""]) {
        return 12; // Small height for empty header
    }
    UIFont *font = [UIFont systemFontOfSize:kSettingsHeaderFontSize];
    CGFloat width = MAX(1, tableView.bounds.size.width - tableView.safeAreaInsets.left - tableView.safeAreaInsets.right - 46);
    CGRect bounds = [title boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX) options:NSStringDrawingUsesLineFragmentOrigin attributes:@{NSFontAttributeName:font} context:nil];
    return MAX(35, ceil(bounds.size.height) + 10);
}

- (CGFloat)tableView:(UITableView *)tableView heightForFooterInSection:(NSInteger)section
{
    if (section == SECTION_WIKI && ![self shouldShowWikiSection]) {
        return CGFLOAT_MIN;
    }
    return UITableViewAutomaticDimension;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section == SECTION_DISPLAY) {
        return nil;
    }
    return [super tableView:tableView titleForFooterInSection:[self storyboardSectionForSection:section]];
}

- (UIView *)tableView:(UITableView *)tableView viewForFooterInSection:(NSInteger)section
{
    if (section == SECTION_DISPLAY) {
        return nil;
    }
    return [super tableView:tableView viewForFooterInSection:[self storyboardSectionForSection:section]];
}

- (void)viewDidUnload {
    [self setNameCell:nil];
    [self setUsedspaceCell:nil];
    [self setServerCell:nil];
    [self setCacheCell:nil];
    [self setVersionCell:nil];
    [super viewDidUnload];
}

#pragma mark - SeafDirDelegate
- (void)setSyncRepo:(SeafRepo *)repo
{
    _connection.autoSyncRepo = repo.repoId;
    _syncRepoCell.detailTextLabel.text = repo.name;
    [_connection scheduleCheckAutoSync];
    SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
    [appdelegate checkBackgroundUploadStatus];
    // Shows the pause / resume backup row once a backup target exists.
    [self reloadSectionIfConsistent:SECTION_CAMERA];
}

- (void)setAutoSyncRepo:(SeafRepo *)repo
{
    NSString *old = _connection.autoSyncRepo;
    if ([repo.repoId isEqualToString:old]) {
        return;
    }
    
    if (!_connection.photoBackup){
        _connection.photoBackup = [[SeafPhotoBackupTool alloc] initWithConnection:_connection andLocalUploadDir:_connection.localUploadDir];
    }
    
    [_connection resetUploadedPhotos];

    dispatch_async(dispatch_get_main_queue(), ^ {
        [self setSyncRepo:repo];
    });
}

- (void)dismissViewController:(UIViewController *)c
{
    if (c.navigationController == self.navigationController) {
        [self.navigationController popToRootViewControllerAnimated:true];
    } else {
        [c.navigationController dismissViewControllerAnimated:YES completion:nil];
    }
}

#pragma mark - SeafPhotoSyncWatcherDelegate
- (void)photoSyncChanged:(long)remain
{
    Debug("%ld photos remain to uplaod", remain);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isVisible) {
            [self updateSyncInfo];
            // Update header view text instead of reloading the whole section
            // This avoids potential visual glitches with cell styling updates
            [self reloadSectionIfConsistent:SECTION_CAMERA];
        }
    });
}

#pragma mark - CLLocationManagerDelegate

- (void)locationManagerDidChangeAuthorization:(CLLocationManager *)manager
{
    CLAuthorizationStatus status = manager.authorizationStatus;
    Debug("AuthorizationStatus: %d", status);
    if (status != kCLAuthorizationStatusAuthorizedAlways) {
        _backgroundSyncSwitch.on = false;
    } else {
        _backgroundSyncSwitch.on = true;
        self.backgroundSync = true;
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIApplicationDidBecomeActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:@"SeafUploadTaskStatusChanged" object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:@"SeafDownloadTaskStatusChanged" object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:SeafPhotoBackupPreparationChangedNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:@"SeafAccountInfoUpdated" object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:SeafServerInfoUpdatedNotification object:nil];
}

#pragma mark - SeafBackupGuideDelegate
- (void)backupGuide:(SeafBackupGuideViewController *)guideVC didFinishWithRepo:(SeafRepo *)repo {
    [self.navigationController popToViewController:self animated:YES];
    [self setAutoSyncRepo:repo];
    [self checkPhotoLibraryAuthorizationStatus];
}

- (void)backupGuideDidCancel:(SeafBackupGuideViewController *)guideVC {
    [self.navigationController popToViewController:self animated:YES];
    _autoSyncSwitch.on = false;
    self.autoSync = false;
}

#pragma mark - Wiki Switch
- (BOOL)shouldShowWikiSection {
    return self.wikiSectionVisible;
}

- (void)wikiSwitchFlip:(id)sender {
    _connection.wikiSwitchEnabled = _wikiSwitch.on;
    // Reuse existing notification to trigger AppDelegate's tab update
    [[NSNotificationCenter defaultCenter] postNotificationName:SeafServerInfoUpdatedNotification object:_connection];
}

- (void)serverInfoDidUpdate:(NSNotification *)note {
    if (note.object == _connection) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self reloadTableData];
        });
    }
}

@end
