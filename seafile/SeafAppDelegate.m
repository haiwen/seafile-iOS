//
//  SeafAppDelegate.m
//  seafile
//
//  Created by Wei Wang on 7/7/12.
//  Copyright (c) 2012 Seafile Ltd. All rights reserved.
//

#import <Photos/Photos.h>
#import <UserNotifications/UserNotifications.h>
#import "SVProgressHUD.h"
#import "AFNetworking.h"

#import "SeafAppDelegate.h"
#import "IntelligentSplitViewController.h"
#import <WebKit/WebKit.h>
#import "SeafDataTaskManager.h"
#import "SeafStorage.h"

#import "Debug.h"
#import "Utils.h"
#import "Version.h"
#import "SeafWechatHelper.h"
#import "SeafCustomInputAlertViewController.h"
#import "SeafTheme.h"
#import "SeafTabBarStyler.h"
#import "SeafFileProviderDomainManager.h"
#import "SeafFileProviderLegacyMigrator.h"
#import "SeafFPIndexer.h"
#import "SeafPhotoGalleryViewController.h"
#import "SeafVideoPlayerViewController.h"
#import "SeafUploadDestinationViewController.h"
#import "SeafUploadFileModel.h"

@interface SeafAppDelegate () <UITabBarControllerDelegate, CLLocationManagerDelegate, WXApiDelegate>

@property UIBackgroundTaskIdentifier bgTask;
@property (nonatomic, strong) NSTimer *bgTaskTimer;
@property (nonatomic, assign) NSInteger bgTaskNum;

@property NSInteger moduleIdx;
@property (readonly) UITabBarController *tabbarController;
@property (readonly) SeafDetailViewController *detailVC;
@property (readonly) UINavigationController *disDetailNav;
@property (strong) NSArray *viewControllers;
@property (readwrite) SeafGlobal *global;

@property (strong, nonatomic) dispatch_block_t expirationHandler;
@property BOOL background;
@property (strong) NSMutableArray *monitors;
@property (readwrite) CLLocationManager *locationManager;

@property (retain) NSString *gotoRepo;
@property (retain) NSString *gotoPath;
// A file link is waiting for a viewer covering the file list to close before
// it navigates.
@property (nonatomic, assign) BOOL linkAwaitsCoverDismissal;
@property BOOL autoBackToDefaultAccount;
@property (nonatomic, assign) BOOL needReset;
@property (nonatomic, strong) NSMutableArray *backgroundTaskIDs;
@property (nonatomic, strong) NSDictionary *launchRemoteNotification;
@end

@implementation SeafAppDelegate
@synthesize startVC = _startVC;
@synthesize tabbarController = _tabbarController;
@synthesize globalMailComposer = _globalMailComposer;

// Determines whether the app has ongoing tasks that would require it to keep running in the background.
- (BOOL)shouldContinue
{
    // Check if any connection is in auto-sync mode.
    for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
        if (conn.inAutoSync) return true;
    }
    NSInteger totalOngoingNum = 0;
    for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
        SeafAccountTaskQueue *accountQueue =[SeafDataTaskManager.sharedObject accountQueueForConnection:conn];
        totalOngoingNum += [accountQueue getNeedUploadTasks].count + [accountQueue getNeedDownloadTasks].count;
    }
    // Continue if there are any active uploads or downloads.
    return totalOngoingNum != 0;
}

// Selects the provided Seafile connection as the active account, updates navigation state.
- (BOOL)selectAccount:(SeafConnection *)conn
{
    conn.delegate = self;
    BOOL updated = ([[SeafGlobal sharedObject] connection] != conn);
    @synchronized(self) {
        if (updated) {
            [[SeafGlobal sharedObject] setConnection: conn];
            [[self masterNavController:TABBED_SEAFILE] popToRootViewControllerAnimated:NO];
            [[self masterNavController:TABBED_STARRED] popToRootViewControllerAnimated:NO];
            [[self masterNavController:TABBED_SETTINGS] popToRootViewControllerAnimated:NO];
            [[self masterNavController:TABBED_ACTIVITY] popToRootViewControllerAnimated:NO];
            [[self masterNavController:TABBED_WIKI] popToRootViewControllerAnimated:NO];
            self.fileVC.connection = conn;
            self.starredVC.connection = conn;
            self.settingVC.connection = conn;
            self.actvityVC.connection = conn;
            self.wikiVC.connection = conn;

            // Clear web cookies for the target account host to avoid stale session after switching accounts
            NSString *host = [NSURL URLWithString:conn.address].host;
            if (host.length > 0) {
                // 1) Persist a one-shot flag for WebViews created later to also clear once before first load
                [[NSUserDefaults standardUserDefaults] setObject:host forKey:@"SEAF_COOKIE_CLEAR_HOST"];
                [[NSUserDefaults standardUserDefaults] synchronize];

                // 2) Proactively clear WKWebView cookie store for this host
                WKHTTPCookieStore *store = WKWebsiteDataStore.defaultDataStore.httpCookieStore;
                [store getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
                    for (NSHTTPCookie *c in cookies) {
                        if ([c.domain containsString:host]) {
                            [store deleteCookie:c completionHandler:nil];
                        }
                    }
                }];

                // 3) Also clear shared NSHTTPCookieStorage as a best-effort fallback
                NSHTTPCookieStorage *cookieStorage = NSHTTPCookieStorage.sharedHTTPCookieStorage;
                for (NSHTTPCookie *each in cookieStorage.cookies) {
                    if ([each.domain containsString:host]) {
                        [cookieStorage deleteCookie:each];
                    }
                }
            }
        }
    }
    // Register device for push notifications if token available.
#if !(TARGET_IPHONE_SIMULATOR)
    if (self.deviceToken)
        [conn registerDevice:self.deviceToken];
#endif
    return updated;
}

// Transition to the provided account's interface or maintain current if already displayed.
- (void)enterAccount:(SeafConnection *)conn
{
    BOOL updated = [self selectAccount:conn];

    Debug("isActivityEnabled:%d isWikiEnabled:%d tabbarController: %ld", conn.isActivityEnabled, conn.isWikiEnabled, (long)self.tabbarController.viewControllers.count);

    // Always update tabs based on the new connection's server features,
    // even if we are already showing the tabbar (e.g. switching accounts).
    [self updateTabsForConnection:conn];

    if (self.window.rootViewController == self.tabbarController)
        return;

    if (updated) {
        // Restart any unfinished tasks and default to the files tab.
        [SeafDataTaskManager.sharedObject startLastTimeUnfinshTaskWithConnection:conn];
        [self.tabbarController setSelectedIndex:TABBED_SEAFILE];
    }
    // Make the tab bar controller the root view controller and display it.
    self.window.rootViewController = self.tabbarController;
    [self.window makeKeyAndVisible];
}

/// Dynamically add/remove Wiki and Activity tabs based on server features.
- (void)updateTabsForConnection:(SeafConnection *)conn
{
    NSMutableArray *vcs = [NSMutableArray arrayWithArray:self.viewControllers];
    NSMutableArray *visible = [NSMutableArray new];
    for (UIViewController *vc in vcs) {
        // Always include Files, Starred, Settings
        NSInteger idx = [vcs indexOfObject:vc];
        if (idx == TABBED_SEAFILE || idx == TABBED_STARRED || idx == TABBED_SETTINGS) {
            [visible addObject:vc];
        } else if (idx == TABBED_WIKI && conn.isWikiEnabled) {
            [visible addObject:vc];
        } else if (idx == TABBED_ACTIVITY && conn.isActivityEnabled) {
            [visible addObject:vc];
        }
    }
    // Rebuild only when visibility changed to avoid tab churn.
    if (![self.tabbarController.viewControllers isEqualToArray:visible])
        [self.tabbarController setViewControllers:visible];
}

// Server info arrives async after enterAccount:, so re-evaluate feature tabs.
- (void)serverInfoDidUpdate:(NSNotification *)note
{
    dispatch_async(dispatch_get_main_queue(), ^{
        SeafConnection *conn = [SeafGlobal sharedObject].connection;
        if (conn && note.object == conn) {
            [self updateTabsForConnection:conn];
        }
    });
}

// Exit current account and display the start (login) screen.
- (void)exitAccount
{
    [_startVC reloadAccountList];
    self.window.rootViewController = _startNav;
    [self.window makeKeyAndVisible];
}

// Handle opening Seafile-specific URLs, typically used for navigating to a specific file or folder.
- (BOOL)openSeafileURL:(NSURL*)url
{
    Debug("open %@", url);
    NSDictionary *dict = [Utils queryToDict:url.query];
    NSString *repoId = [dict objectForKey:@"repo_id"];
    NSString *path = [dict objectForKey:@"path"];
    if (repoId == nil || path == nil) {
        Warning("Invalid url: %@", url);
        return false;
    }

    if (self.window.rootViewController == self.startNav) {
        [self.startVC selectDefaultAccount:^(bool success) {
            if (!success) {
                NSString *title = NSLocalizedString(@"Failed to open file", @"Seafile");
                return [Utils alertWithTitle:title message:nil handler:nil from:self.startVC];
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0.5*NSEC_PER_SEC), dispatch_get_main_queue(), ^(void){
                [self openFile:repoId path:path];
            });
        }];
    } else
        [self openFile:repoId path:path];
    return true;
}

// Handle opening file URLs to upload local files to Seafile.
- (BOOL)openFileURL:(NSURL*)url
{
    Debug("open %@", url);
    if (self.window.rootViewController == self.startNav) {
        [self.startVC selectDefaultAccount:^(bool success) {
            Debug("enter default account: %d", success);
            if (success) {
                [self handleUploadPathWithUrl:url];
            } else {
                NSString *title = NSLocalizedString(@"Failed to upload file", @"Seafile");
                [Utils alertWithTitle:title message:nil handler:nil from:self.startVC];
            }
        }];
    } else
        [self handleUploadPathWithUrl:url];

    return true;
}

// Copies an external (possibly security-scoped / File Provider) file URL into uploadDir.
+ (nullable NSString *)copyExternalFileURL:(NSURL *)url
                               toUploadDir:(NSString *)uploadDir
                              lastModified:(NSDate * _Nullable * _Nullable)outModDate
                                     error:(NSError * _Nullable * _Nullable)outError
{
    if (!url || !url.isFileURL || uploadDir.length == 0) {
        return nil;
    }

    BOOL accessed = [url startAccessingSecurityScopedResource];
    __block NSString *copiedPath = nil;
    __block NSDate *modDate = nil;
    __block NSError *copyError = nil;
    NSError *coordError = nil;

    @try {
        NSFileCoordinator *coordinator = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
        [coordinator coordinateReadingItemAtURL:url
                                        options:NSFileCoordinatorReadingWithoutChanges
                                          error:&coordError
                                     byAccessor:^(NSURL * _Nonnull newURL) {
            NSDate *modificationDate = nil;
            [newURL getResourceValue:&modificationDate forKey:NSURLContentModificationDateKey error:nil];

            NSDate *creationDate = nil;
            [newURL getResourceValue:&creationDate forKey:NSURLCreationDateKey error:nil];
            modDate = modificationDate ?: creationDate;

            if (![Utils checkMakeDir:uploadDir]) {
                return;
            }
            NSString *fileName = newURL.lastPathComponent.length > 0 ? newURL.lastPathComponent : @"file";
            NSURL *to = [NSURL fileURLWithPath:[uploadDir stringByAppendingPathComponent:fileName]];
            NSFileManager *fm = [NSFileManager defaultManager];
            [fm removeItemAtURL:to error:nil];
            NSError *fmError = nil;
            if ([fm copyItemAtURL:newURL toURL:to error:&fmError]) {
                copiedPath = to.path;
            } else {
                copyError = fmError;
                Warning("[OpenIn] Failed to copy external file %@ to %@: %@", newURL.lastPathComponent, to.lastPathComponent, fmError);
            }
        }];
    } @finally {
        if (accessed) {
            [url stopAccessingSecurityScopedResource];
        }
    }

    if (!copiedPath) {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray *contents = [fm contentsOfDirectoryAtPath:uploadDir error:nil];
        if (contents && contents.count == 0) {
            [fm removeItemAtPath:uploadDir error:nil];
        }
        if (outError) {
            *outError = coordError ?: copyError;
        }
        return nil;
    }

    if (outModDate) {
        *outModDate = modDate;
    }
    return copiedPath;
}

// Processes the file URL for uploading by copying it to a designated upload directory.
// Uses security-scoped access + NSFileCoordinator so Files app "Open With" URLs
// (Downloads, iCloud Drive, third-party File Providers) can be read safely.
- (void)handleUploadPathWithUrl:(NSURL *)url {
    SeafConnection *conn = [SeafGlobal sharedObject].connection;
    if (!conn || !url || !url.isFileURL) {
        Warning("[OpenIn] Cannot import external file: conn=%d isFileURL=%d", conn != nil, url.isFileURL);
        return;
    }

    NSString *uploadDir = [conn uniqueUploadDir];
    BOOL accessed = [url startAccessingSecurityScopedResource];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDate *modDate = nil;
        NSError *error = nil;
        NSString *copiedPath = nil;
        @try {
            copiedPath = [SeafAppDelegate copyExternalFileURL:url
                                                  toUploadDir:uploadDir
                                                 lastModified:&modDate
                                                        error:&error];
        } @finally {
            if (accessed) {
                [url stopAccessingSecurityScopedResource];
            }
        }

        if (copiedPath.length > 0) {
            [weakSelf uploadFile:copiedPath lastModified:modDate];
        } else {
            Warning("[OpenIn] Failed to import external file %@: %@", url.lastPathComponent, error);
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                UIViewController *presenter = [strongSelf topViewController] ?: strongSelf.window.rootViewController;
                if (presenter) {
                    NSString *title = NSLocalizedString(@"Failed to upload file", @"Seafile");
                    [Utils alertWithTitle:title message:nil handler:nil from:presenter];
                }
            });
        }
    });
}

// Present the shared non-fullscreen upload destination sheet for an externally imported file.
- (void)uploadFile:(NSString *)path lastModified:(NSDate *)modDate
{
    dispatch_async(dispatch_get_main_queue(), ^{
        SeafConnection *conn = [SeafGlobal sharedObject].connection;
        if (!conn) {
            [self removeTemporaryImportFileAtPath:path];
            return;
        }

        SeafUploadFile *ufile = [[SeafUploadFile alloc] initWithPath:path];
        if (modDate) {
            ufile.lastModified = modDate;
        }

        NSDictionary *lastPath = [SeafUploadDestinationViewController lastUsedPathInfoForAccount:conn.accountIdentifier];
        NSString *repoId = lastPath[@"repoId"];
        NSString *rememberedPath = lastPath[@"path"];

        SeafUploadDestinationViewController *destVC = [[SeafUploadDestinationViewController alloc] initWithConnection:conn
                                                                                                               repoId:repoId
                                                                                                                 path:rememberedPath];
        destVC.leftButtonStyle = SeafUploadDestinationLeftButtonStyleClose;

        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:destVC];
        [SeafUploadDestinationViewController applyOpaqueNavigationBarAppearanceToNavigationController:nav];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        nav.modalInPresentation = YES;

        __weak typeof(self) weakSelf = self;
        __weak typeof(nav) weakNav = nav;
        __block BOOL isConfirming = NO;
        destVC.onCancel = ^(SeafUploadDestinationViewController *vc) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            __strong typeof(weakNav) strongNav = weakNav;
            [strongNav dismissViewControllerAnimated:YES completion:^{
                [strongSelf removeTemporaryImportFileAtPath:path];
            }];
        };

        destVC.onConfirmDirectory = ^(SeafUploadDestinationViewController *vc, SeafDir *targetDir) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            __strong typeof(weakNav) strongNav = weakNav;
            if (!strongSelf || !strongNav || isConfirming) return;
            isConfirming = YES;
            [strongSelf confirmAndUploadExternalFile:ufile
                                               toDir:targetDir
                                       inSheetNavVC:strongNav
                                         presenterVC:vc
                                   onCancelOverwrite:^{
                isConfirming = NO;
            }];
        };

        UIViewController *presenter = [self topViewController] ?: self.window.rootViewController;
        if (!presenter) {
            [self removeTemporaryImportFileAtPath:path];
            return;
        }
        [presenter presentViewController:nav animated:YES completion:nil];
    });
}

- (void)confirmAndUploadExternalFile:(SeafUploadFile *)ufile
                               toDir:(SeafDir *)targetDir
                       inSheetNavVC:(UINavigationController *)nav
                         presenterVC:(UIViewController *)presenterVC
                   onCancelOverwrite:(void (^)(void))onCancelOverwrite
{
    __weak typeof(self) weakSelf = self;
    __weak typeof(nav) weakNav = nav;
    __weak typeof(presenterVC) weakPresenter = presenterVC;

    void (^proceedBlock)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        __strong typeof(weakNav) strongNav = weakNav;
        __strong typeof(weakPresenter) strongPresenter = weakPresenter;
        if (!strongSelf || !strongNav) return;

        if ([targetDir nameExist:ufile.name]) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:STR_12
                                                                           message:ufile.name
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Overwrite", @"Seafile")
                                                      style:UIAlertActionStyleDestructive
                                                    handler:^(UIAlertAction *action) {
                [strongSelf dismissSheet:strongNav andStartUpload:ufile toDir:targetDir overwrite:YES];
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"No", @"Seafile")
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *action) {
                [strongSelf dismissSheet:strongNav andStartUpload:ufile toDir:targetDir overwrite:NO];
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", @"Seafile")
                                                      style:UIAlertActionStyleCancel
                                                    handler:^(UIAlertAction *action) {
                if (onCancelOverwrite) onCancelOverwrite();
            }]];
            UIViewController *alertHost = strongPresenter ?: strongNav;
            [alertHost presentViewController:alert animated:YES completion:nil];
        } else {
            [strongSelf dismissSheet:strongNav andStartUpload:ufile toDir:targetDir overwrite:NO];
        }
    };

    [targetDir loadContentSuccess:^(SeafDir *loadedDir) {
        dispatch_async(dispatch_get_main_queue(), proceedBlock);
    } failure:^(SeafDir *failedDir, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), proceedBlock);
    }];
}

- (void)dismissSheet:(UINavigationController *)nav
      andStartUpload:(SeafUploadFile *)ufile
               toDir:(SeafDir *)targetDir
           overwrite:(BOOL)overwrite
{
    [nav dismissViewControllerAnimated:YES completion:^{
        [SVProgressHUD showInfoWithStatus:[NSString stringWithFormat:NSLocalizedString(@"%@, uploading", @"Seafile"), ufile.name]];
        ufile.model.overwrite = overwrite;
        [targetDir addUploadFile:ufile];
        [SeafDataTaskManager.sharedObject addUploadTask:ufile];
    }];
}

- (void)removeTemporaryImportFileAtPath:(NSString *)path
{
    if (path.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:path error:nil];
    NSString *parentDir = [path stringByDeletingLastPathComponent];
    NSArray *contents = [fm contentsOfDirectoryAtPath:parentDir error:nil];
    if (contents && contents.count == 0) {
        [fm removeItemAtPath:parentDir error:nil];
    }
}

// Generic method to handle different URL schemes with appropriate actions.
- (BOOL)openURL:(NSURL*)url
{
    if (!url) return false;
    self.autoBackToDefaultAccount = false;
    if ([@"seafile" isEqualToString:url.scheme]) {
        return [self openSeafileURL:url];
    } else if (url != nil && [url isFileURL]) {
        return [self openFileURL: url];
    }
    Warning("Unknown scheme %@", url);
    return false;
}

- (BOOL)handleOpenURL:(NSURL *)url
{
    Debug("handleOpenURL: %@", url);
    if ([url.host isEqualToString:@"platformId=wechat"]) {
        return [SeafWechatHelper handleOpenURL:url delegate:self];
    } else {
        return [self openURL:url];
    }
}

- (void)photosDidChange:(NSNotification *)notification
{
    Debug("Start check photos changes.");
    for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
        [conn photosDidChange:notification];
    }
}

- (void)delayedInit
{
    NSUserDefaults *defs = [[NSUserDefaults alloc] initWithSuiteName:SEAFILE_SUITE_NAME];
    NSMutableArray *array = [NSMutableArray new];
    for(NSString *key in defs.dictionaryRepresentation) {
        if ([key hasPrefix:@"EXPORTED/"]) {
            [array addObject:key];
        }
    }
    for(NSString *key in array) {
        [defs removeObjectForKey:key];
    }

    Debug("clear tmp dir: %@", SeafStorage.sharedObject.tempDir);
    [Utils clearAllFiles:SeafStorage.sharedObject.tempDir];

    Debug("Current app version is %@\n", SEAFILE_VERSION);
    [SeafGlobal.sharedObject startTimer];
    [self addBackgroundMonitor:SeafGlobal.sharedObject];

    for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
        [conn checkAutoSync];
    }

    [self checkBackgroundUploadStatus];
    
    //from 2.9.28
    [self clearUserCacheFile];
}

- (void)themePreferenceDidChange:(NSNotification *)notification
{
    [SeafTheme applyPreferenceToWindow:self.window];
    // Refresh tab bar appearance for the new theme
    [SeafTabBarStyler applyStandardAppearanceToTabBar:_tabbarController.tabBar];
    // Refresh SVProgressHUD colors
    [SVProgressHUD setBackgroundColor:[SeafTheme secondarySurface]];
    [SVProgressHUD setForegroundColor:[SeafTheme primaryText]];
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
    Info("%@", [[NSBundle mainBundle] infoDictionary]);
    
    // Setup the custom input view presenter for the Utils class in the Pod
    [Utils setCustomInputViewPresenter:^(NSString *title, NSString *placeholder, NSString *initialInput, BOOL secure, UIViewController *presentingController, void (^completionHandler)(NSString *input), void (^cancelHandler)(void)) {
        // This is where the main application takes responsibility for showing the UI
        SeafCustomInputAlertViewController *customAlert = [[SeafCustomInputAlertViewController alloc] initWithTitle:title
                                                                                                        placeholder:placeholder
                                                                                                       initialInput:initialInput
                                                                                                  completionHandler:completionHandler
                                                                                                      cancelHandler:cancelHandler]; // You can pass the cancelHandler if SeafCustomInputAlertViewController supports it
        dispatch_async(dispatch_get_main_queue(), ^{
            // Ensure 'presentOverViewController:' is a valid method on your SeafCustomInputAlertViewController
            // and that 'presentingController' is appropriate.
            [customAlert presentOverViewController:presentingController];
        });
    }];
    
    _global = [SeafGlobal sharedObject];
    [_global migrate];
    // Pace main-app thumbnails across all accounts per origin so 512px grid photos
    // and slow PDF/video previews never overrun thumbnail-server or block navigation.
    [[SeafDataTaskManager sharedObject] configureMainAppThumbnailSchedulerWithMaxConcurrentPerOrigin:3 maxLongTasks:1];
    [self initTabController];
    [SeafTabBarStyler applyStandardAppearanceToTabBar:_tabbarController.tabBar];
    [SeafGlobal.sharedObject loadAccounts];
    // Replicated File Provider: one domain per account. Clean the storage of
    // the old extension, then make the registered domains match the accounts.
    // SDK change notifications are forwarded to the domains from here on.
    [[SeafFileProviderDomainManager shared] startObservingChangeNotifications];
    // Files app search (#228): what the app lists, renames, moves, stars,
    // searches and opens is copied into the File Provider store.
    [[SeafFPIndexer shared] start];
    // Legacy cleanup and migration touch the file system and sqlite: off the
    // main thread, before any domain is registered.
    NSArray *accountsAtLaunch = [SeafGlobal.sharedObject.conns copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [[SeafFileProviderDomainManager shared] cleanupLegacyStorageIfNeeded];
        BOOL migratedFavorites = [SeafFileProviderLegacyMigrator migrateIfNeededWithConnections:accountsAtLaunch];
        dispatch_async(dispatch_get_main_queue(), ^{
            [[SeafFileProviderDomainManager shared] reconcileDomainsWithConnections:SeafGlobal.sharedObject.conns completion:^{
                if (migratedFavorites) {
                    // Domains that already existed (development builds) must re-read
                    // the working set to pick up the migrated favorites.
                    [[SeafFileProviderDomainManager shared] signalWorkingSetForConnections:SeafGlobal.sharedObject.conns];
                }
            }];
        });
    });

    // Run the theme preference one-time migration *after* SeafGlobal has migrated
    // accounts into App Group storage, so SeafTheme can reliably distinguish
    // upgrade-from-legacy users (existing accounts) from fresh installs and
    // pick a sensible default. Must run *before* applyPreferenceToWindow:,
    // which happens once the scene connects.
    [SeafTheme migrateLegacyPreferenceIfNeeded];

    self.autoBackToDefaultAccount = false;
    _monitors = [[NSMutableArray alloc] init];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(themePreferenceDidChange:)
                                                 name:SeafThemeDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(serverInfoDidUpdate:)
                                                 name:SeafServerInfoUpdatedNotification
                                               object:nil];


#if !(TARGET_IPHONE_SIMULATOR)
    UNAuthorizationOptions options = UNAuthorizationOptionSound | UNAuthorizationOptionAlert | UNAuthorizationOptionBadge;
    [[UNUserNotificationCenter currentNotificationCenter] requestAuthorizationWithOptions:options completionHandler:^(BOOL granted, NSError *error) {
        if (error) Warning("Failed to request notification authorization: %@", error);
    }];
    [[UIApplication sharedApplication] registerForRemoteNotifications];
#endif

    NSDictionary *locationOptions = [launchOptions objectForKey:UIApplicationLaunchOptionsLocationKey];
    if (locationOptions) {
        Debug("Location: %@", locationOptions);
    }
    // Handled once the scene connects and the start screen exists.
    self.launchRemoteNotification = [launchOptions objectForKey:UIApplicationLaunchOptionsRemoteNotificationKey];

    self.bgTask = UIBackgroundTaskInvalid;
    self.needReset = NO;
    @weakify(self);
    self.expirationHandler = ^{
        @strongify(self);
        Debug("Expired, Time Remain = %f, restart background task.", [application backgroundTimeRemaining]);
        if (self.bgTask != UIBackgroundTaskInvalid) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [[UIApplication sharedApplication] endBackgroundTask:self.bgTask];
                self.bgTask = UIBackgroundTaskInvalid;
            });
        }

        self.needReset = YES;
        for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
            if (conn.accountIdentifier) {
                SeafAccountTaskQueue *accountQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:conn];
                // Keeps the periodic check from lifting this pause before the foreground resume.
                accountQueue.pausedForBackground = YES;
                [accountQueue pauseAllTasks];
            }
        }
    };

    [SVProgressHUD setBackgroundColor:[SeafTheme secondarySurface]];
    [SVProgressHUD setForegroundColor:[SeafTheme primaryText]];

    [self performSelectorInBackground:@selector(delayedInit) withObject:nil];

    return YES;
}

- (void)sceneDidConnectWithWindow:(UIWindow *)window options:(UISceneConnectionOptions *)options
{
    // A scene the system disconnected in the background reconnects with a
    // fresh storyboard window; keep the UI the user already had.
    UIViewController *previousRoot = self.window.rootViewController;
    self.window = window;
    self.window.backgroundColor = [SeafTheme primarySurface];
    if (previousRoot) {
        self.window.rootViewController = previousRoot;
    } else {
        _startNav = (UINavigationController *)self.window.rootViewController;
        _startNav.view.backgroundColor = [SeafTheme primarySurface];
        _startVC = (StartViewController *)_startNav.topViewController;
    }
    [SeafTheme applyPreferenceToWindow:self.window];

    if (!previousRoot) {
        NSDictionary *notification = self.launchRemoteNotification ?: options.notificationResponse.notification.request.content.userInfo;
        self.launchRemoteNotification = nil;
        if (notification.count > 0) {
            [self handleRemoteNotification:notification];
        } else {
            [self.startVC performSelector:@selector(selectDefaultAccount:) withObject:^(bool success) {} afterDelay:0.5f];
        }
    }

    NSSet<UIOpenURLContext *> *urlContexts = options.URLContexts;
    if (urlContexts.count > 0) {
        // The window only becomes visible after this connection callback returns.
        dispatch_async(dispatch_get_main_queue(), ^{
            for (UIOpenURLContext *context in urlContexts) {
                [self handleOpenURL:context.URL];
            }
        });
    }
}

- (void)enterBackground
{
    Debug("Enter background");
    self.background = YES;
    [self startBackgroundTask];
    
    for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
        if (conn.accountIdentifier) {
            [conn cleanupOrphanedFileStatuses];
        }
    }
}

// Background tasks management to ensure the app can continue operations when sent to background.
- (void)startBackgroundTask {
    // Start the long-running task.
    if (![self shouldContinue]) {
        return;
    }
    self.bgTaskNum = 0;
    UIApplication* app = [UIApplication sharedApplication];
    if (UIBackgroundTaskInvalid != self.bgTask) {
        [app endBackgroundTask:self.bgTask];
        self.bgTask = UIBackgroundTaskInvalid;
    }
    Debug("start background task");
    self.bgTaskTimer = [NSTimer timerWithTimeInterval:1.0 target:self selector:@selector(bgTaskCount) userInfo:nil repeats:YES];
    [[NSRunLoop currentRunLoop] addTimer:self.bgTaskTimer forMode:NSRunLoopCommonModes];
    self.bgTask = [app beginBackgroundTaskWithExpirationHandler:self.expirationHandler];
}

- (void)bgTaskCount {
    if (self.bgTaskNum < 3000) {
        self.bgTaskNum++;
    } else {
        self.bgTaskNum = 0;
        [self.bgTaskTimer invalidate];
        self.bgTaskTimer = nil;
        [[UIApplication sharedApplication] endBackgroundTask:self.bgTask];
    }
}

- (void)application:(UIApplication *)application didRegisterForRemoteNotificationsWithDeviceToken:(NSData *)deviceToken
{
    Debug("token=%@, %ld\n", deviceToken, (unsigned long)deviceToken.length);
    _deviceToken = deviceToken;
    if (self.deviceToken)
        [SeafGlobal.sharedObject.connection registerDevice:self.deviceToken];
}
- (void)application:(UIApplication *)application didFailToRegisterForRemoteNotificationsWithError:(NSError *)error
{
    Debug("error=%@", error);
}

- (void)application:(UIApplication *)application didReceiveRemoteNotification:(NSDictionary *)userInfo fetchCompletionHandler:(void (^)(UIBackgroundFetchResult))completionHandler
{
    [self handleRemoteNotification:userInfo];
    completionHandler(UIBackgroundFetchResultNoData);
}

- (void)handleRemoteNotification:(NSDictionary *)userInfo
{
    if (!self.window) {
        // Background launch: the scene is not connected and there is no UI to
        // switch. Keep the payload for sceneDidConnectWithWindow:options:.
        self.launchRemoteNotification = userInfo;
        return;
    }
    NSString *status __attribute__((unused)) = [NSString stringWithFormat:@"Notification received:\n%@",[userInfo description]];
    NSString *badgeStr = [[userInfo objectForKey:@"aps"] objectForKey:@"badge"];
    NSDictionary *alert = [[userInfo objectForKey:@"aps"] objectForKey:@"alert"];
    NSArray *args = [alert objectForKey:@"loc-args"];
    Debug("status=%@, badge=%@", status, badgeStr);
    if ([args isKindOfClass:[NSArray class]] && args.count == 2) {
        NSString *username = [args objectAtIndex:0];
        NSString *server = [args objectAtIndex:1];
        if (badgeStr && [badgeStr intValue] > 0) {
            SeafConnection *connection = [[SeafGlobal sharedObject] getConnection:server username:username];
            if (!connection) return;
            self.window.backgroundColor = [SeafTheme primarySurface];
            self.window.rootViewController = self.startNav;
            [self.window makeKeyAndVisible];
            [self.startVC checkSelectAccount:connection];
        }
    }
}

- (void)sceneDidEnterBackground
{
    // Coalesced Files signals would die with the process otherwise.
    [[SeafFileProviderDomainManager shared] flushPendingSignals];
    [self enterBackground];
    
    //not used
    for (id <SeafBackgroundMonitor> monitor in _monitors) {
        [monitor enterBackground];
    }
    
    //Account Status
    if (self.window.rootViewController != self.startNav && SeafGlobal.sharedObject.connection.touchIdEnabled) {
        Debug("hiding contents when enter background");
        [self exitAccount];
        self.autoBackToDefaultAccount = true;
    } else
        self.autoBackToDefaultAccount = false;
}

- (void)sceneWillEnterForeground
{
    // Unlike applicationWillEnterForeground:, the scene callback also fires at
    // launch, where domain reconciliation must wait for the legacy migration
    // started in didFinishLaunching.
    if (!self.background)
        return;
    Debug("Seafile will enter foreground");
    [[SeafFileProviderDomainManager shared] reconcileDomainsWithConnections:SeafGlobal.sharedObject.conns completion:^{
        [[SeafFileProviderDomainManager shared] signalWorkingSetForConnections:SeafGlobal.sharedObject.conns];
    }];
    [[UIApplication sharedApplication] endBackgroundTask:self.bgTask];
    self.bgTaskNum = 0;
    [self.bgTaskTimer invalidate];
    self.bgTaskTimer = nil;
    // Called as part of the transition from the background to the inactive state; here you can undo many of the changes made on entering the background.
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (self.needReset == YES) {
            self.needReset = NO;
            for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
                if (!conn.accountIdentifier) {
                    continue;
                }
                
                [[SeafDataTaskManager.sharedObject accountQueueForConnection:conn] resumeAllTasks];
            }
        }
    });
    
    for (id <SeafBackgroundMonitor> monitor in _monitors) {
        [monitor enterForeground];
    }
    
    // if is FileVC refresh data and view
    UIViewController *topViewController = [self topViewController];
    if ([topViewController respondsToSelector:@selector(loadDataFromServerAndRefresh)]) {
        [(id)topViewController loadDataFromServerAndRefresh];
    }
}

- (void)sceneDidBecomeActive
{
    if (!self.background)
        return;
    // Restart any tasks that were paused (or not yet started) while the application was inactive. If the application was previously in the background, optionally refresh the user interface.
    self.background = false;
    if (self.autoBackToDefaultAccount) {
        self.autoBackToDefaultAccount = false;
        Debug("Verify TouchId and go back to the last account.");
        [self.startVC selectDefaultAccount:^(bool success) {}];
    }
}

- (void)applicationWillTerminate:(UIApplication *)application
{
    // Saves changes in the application's managed object context before the application terminates.
}

- (BOOL)tabBarController:(UITabBarController *)tabBarController shouldSelectViewController:(UIViewController *)viewController
{
    return YES;
}

#pragma mark - ViewController
// Method to initialize and setup the tab controller with all required tabs.
// The full tab set (Files, Starred, Wiki, Activity, Settings) and its order
// are declared in FolderView_iPhone.storyboard / FolderView_iPad.storyboard,
// matching the TABBED_* enum. Only localized titles and the iPad split
// delegate wiring are applied here.
- (void)initTabController
{
    UITabBarController *tabs;
    if (IsIpad()) {
        tabs = [[UIStoryboard storyboardWithName:@"FolderView_iPad" bundle:nil] instantiateViewControllerWithIdentifier:@"TABVC"];
        NSMutableArray<UIViewController *> *controllers = [tabs.viewControllers mutableCopy];
        for (NSUInteger index = 0; index < controllers.count; index++) {
            UIViewController *controller = controllers[index];
            if (![controller isKindOfClass:UISplitViewController.class]) continue;
            UISplitViewController *legacySplit = (UISplitViewController *)controller;
            NSArray *columns = legacySplit.viewControllers;
            // Storyboard split containers use the legacy unspecified style. Reuse
            // their content in a double-column container with native compact navigation.
            legacySplit.viewControllers = @[];
            IntelligentSplitViewController *split = [[IntelligentSplitViewController alloc]
                initWithPrimaryNavigationController:columns.firstObject
                secondaryNavigationController:columns.lastObject];
            split.tabBarItem = controller.tabBarItem;
            controllers[index] = split;
        }
        tabs.viewControllers = controllers;
    } else {
        tabs = [[UIStoryboard storyboardWithName:@"FolderView_iPhone" bundle:nil] instantiateViewControllerWithIdentifier:@"TABVC"];
    }

    NSArray<NSString *> *titles = @[
        NSLocalizedString(@"Libraries", @"Seafile"),
        NSLocalizedString(@"Starred", @"Seafile"),
        NSLocalizedString(@"Wikis", @"Seafile"),
        NSLocalizedString(@"Activity", @"Seafile"),
        NSLocalizedString(@"Settings", @"Seafile"),
    ];
    // Replace the storyboard-defined tabBarItem with a fresh one that carries
    // the localized title. The image is taken from the storyboard so we don't
    // have to hard-code image names here. Replacing (rather than mutating
    // .title) ensures UITabBar picks up the change reliably.
    [tabs.viewControllers enumerateObjectsUsingBlock:^(UIViewController *vc, NSUInteger idx, BOOL *stop) {
        if (idx < titles.count) {
            UIImage *image = [vc.tabBarItem.image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            vc.tabBarItem = [[UITabBarItem alloc] initWithTitle:titles[idx] image:image tag:idx];
            // On iPad, also set the master NavigationController's title for
            // SplitViewControllers so that displayModeButtonItem shows
            // localized text instead of the storyboard-hardcoded English title.
            if (IsIpad() && [vc isKindOfClass:[UISplitViewController class]]) {
                UINavigationController *masterNav = [(IntelligentSplitViewController *)vc primaryNavigationController];
                if ([masterNav isKindOfClass:[UINavigationController class]]) {
                    masterNav.title = titles[idx];
                }
            }
        }
    }];

    if (IsIpad()) {
        for (UIViewController *vc in tabs.viewControllers) {
            if ([vc isKindOfClass:[UISplitViewController class]]) {
                UISplitViewController *split = (UISplitViewController *)vc;
                split.view.backgroundColor = [SeafTheme primaryBackgroundColor];
            }
        }
    }

    self.viewControllers = tabs.viewControllers;
    _tabbarController = tabs;
    [SeafTabBarStyler applyStandardAppearanceToTabBar:_tabbarController.tabBar];
    _tabbarController.navigationController.navigationBar.backgroundColor = [SeafTheme primarySurface];
    _tabbarController.delegate = self;
    _tabbarController.view.backgroundColor = [SeafTheme primaryBackgroundColor];

}

- (UITabBarController *)tabbarController
{
    if (!_tabbarController)
        [self initTabController];
    return _tabbarController;
}

- (StartViewController *)startVC
{
    if (!_startVC)
        _startVC = [[StartViewController alloc] init];
    return _startVC;
}

- (UINavigationController *)masterNavController:(int)index
{
    if (!IsIpad())
        return [self.viewControllers objectAtIndex:index];
    else {
        // Wiki and Activity tabs use plain UINavigationController (not UISplitViewController)
        return (index == TABBED_ACTIVITY || index == TABBED_WIKI) ? [self.viewControllers objectAtIndex:index] : [(IntelligentSplitViewController *)self.viewControllers[index] primaryNavigationController];
    }
}

- (SeafFileViewController *)fileVC
{
    return (SeafFileViewController *)[[self masterNavController:TABBED_SEAFILE] topViewController];
}

// The library list at the bottom of the Files stack, which holds the file link
// bookkeeping. Unlike -fileVC, safe to message while any page is on top (an
// SDOC document is pushed onto this stack on iPhone).
- (SeafFileViewController *)fileRootVC
{
    UIViewController *root = [self masterNavController:TABBED_SEAFILE].viewControllers.firstObject;
    return [root isKindOfClass:[SeafFileViewController class]] ? (SeafFileViewController *)root : nil;
}

- (UIViewController *)detailViewControllerAtIndex:(int)index
{
    if (IsIpad()) {
        return [(IntelligentSplitViewController *)self.viewControllers[index] secondaryNavigationController].topViewController;
    } else {
        if (!_detailVC) {
            _detailVC = [[UIStoryboard storyboardWithName:@"FolderView_iPhone" bundle:nil] instantiateViewControllerWithIdentifier:@"DETAILVC"];
        }

        return _detailVC;
    }
}

- (SeafStarredFilesViewController *)starredVC
{
    return (SeafStarredFilesViewController *)[[self masterNavController:TABBED_STARRED] topViewController];
}

- (SeafSettingsViewController *)settingVC
{
    return (SeafSettingsViewController *)[[self masterNavController:TABBED_SETTINGS] topViewController];
}

- (SeafActivityViewController *)actvityVC
{
    return (SeafActivityViewController *)[[self.viewControllers objectAtIndex:TABBED_ACTIVITY] topViewController];
}

- (SeafWikiViewController *)wikiVC
{
    return (SeafWikiViewController *)[[self.viewControllers objectAtIndex:TABBED_WIKI] topViewController];
}

- (void)showDetailView:(UIViewController *) c
{
    UINavigationController *nc = [[UINavigationController alloc] initWithRootViewController:c];
    [nc setModalPresentationStyle:UIModalPresentationFullScreen];
    nc.navigationBar.tintColor = BAR_COLOR;
    [self.window.rootViewController presentViewController:nc animated:YES completion:nil];
}

// Gets or creates the global mail composer to handle email interactions.
- (MFMailComposeViewController *)globalMailComposer
{
    if (_globalMailComposer == nil)
        [self cycleTheGlobalMailComposer];
    return _globalMailComposer;
}

// Recreates the mail composer to handle known iOS bugs with its caching.
-(void)cycleTheGlobalMailComposer
{
    // we are cycling the damned GlobalMailComposer... due to horrible iOS issue
    // http://stackoverflow.com/questions/25604552/i-have-real-misunderstanding-with-mfmailcomposeviewcontroller-in-swift-ios8-in/25864182#25864182
    _globalMailComposer = nil;
    _globalMailComposer = [[MFMailComposeViewController alloc] init];
}

#pragma - SeafConnectionDelegate
- (void)loginRequired:(SeafConnection *)connection
{
    Debug("Token expired, should login again.");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0.5*NSEC_PER_SEC), dispatch_get_main_queue(), ^(void){
        self.window.rootViewController = _startNav;
        [self.window makeKeyAndVisible];
        [self.startVC performSelector:@selector(selectAccount:) withObject:connection afterDelay:0.5f];
    });
}

// Handle quota-related issues by notifying the user if the server quota is exceeded.
- (void)outOfQuota:(SeafConnection *)connection
{
    Warning("Out of quota.");
    [Utils alertWithTitle:NSLocalizedString(@"Out of quota", @"Seafile") message:nil handler:nil from:self.window.rootViewController];
}

// Adds a background monitor to keep track of significant app events like entering or leaving the background.
- (void)addBackgroundMonitor:(id<SeafBackgroundMonitor>)monitor
{
    [_monitors addObject:monitor];
}

#pragma mark - CLLocationManagerDelegate
// Responds to location updates which might trigger background uploads based on significant location changes.
- (void)locationManager:(CLLocationManager *)manager didUpdateLocations:(NSArray *)locations
{
    Debug("Location updated: %@", locations);
    if (self.needReset == YES) {
        self.needReset = NO;
        for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
            if (!conn.accountIdentifier) {
                continue;
            }
            
            [[SeafDataTaskManager.sharedObject accountQueueForConnection:conn] resumeAllTasks];
        }
    }
}

// Starts or stops significant location updates based on the app's current needs.
- (void)startSignificantChangeUpdates
{
    Debug("_locationManager=%@", _locationManager);
    if (nil == _locationManager) {
        Debug("START");
        _locationManager = [[CLLocationManager alloc] init];
        _locationManager.delegate = self;
        [_locationManager startMonitoringSignificantLocationChanges];
    }
}

- (void)stopSignificantChangeUpdates
{
    if (_locationManager) {
        Debug("STOP");
        [_locationManager stopMonitoringSignificantLocationChanges];
        _locationManager = nil;
    }
}

/*from 2.9.28 Clear old cache files identified by the 'oid' field.
new identifier is "'mtime' + 'repoId' + 'path'"
 */
- (void)clearUserCacheFile {
    NSString *hasCleanCache = [[SeafStorage sharedObject] objectForKey:@"hasClearCachedByOid"];
    if (hasCleanCache.length == 0 || hasCleanCache.intValue < 2) {
        for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
            [conn clearAccountCache];
        }
        [[SeafStorage sharedObject] setObject:@"2" forKey:@"hasClearCachedByOid"];
    }
}

// Check and update the background upload status based on connectivity and user preferences.
- (void)checkBackgroundUploadStatus
{
    BOOL needLocationService = false;
    for (SeafConnection *conn in SeafGlobal.sharedObject.conns) {
        if (conn.autoSync && !conn.photoBackupPaused && conn.backgroundSync && conn.autoSyncRepo.length > 0) {
            Debug("account %@ %@ (%d %d %@) need location service", conn.address, conn.username, conn.autoSync, conn.backgroundSync, conn.autoSyncRepo);
            needLocationService = true;
        }
    }
    Debug("needLocationService: %d", needLocationService);
    // Use CLLocationManager to start or stop monitoring significant location changes based on active features.
    if (needLocationService) {
        [self startSignificantChangeUpdates];
    } else {
        [self stopSignificantChangeUpdates];
    }
}

// Generic method to open any file by path and repository ID.
- (void)openFile:(NSString *)repo path:(NSString *)path
{
    [SeafStorage.sharedObject setObject:repo forKey:@"SEAFILE-OPEN-REPO"];
    [SeafStorage.sharedObject setObject:path forKey:@"SEAFILE-OPEN-PATH"];

    Debug("open file %@ %@", repo, path);
    self.gotoRepo = repo;
    self.gotoPath = path;
    // Bookkeeping left by an earlier link must not decide this one.
    [self.fileRootVC resetLinkState];
    __block BOOL resumed = NO;
    void (^resume)(void) = ^{
        if (resumed) return;
        resumed = YES;
        self.linkAwaitsCoverDismissal = NO;
        if (self.tabbarController.selectedIndex != TABBED_SEAFILE)
            [self.tabbarController setSelectedIndex:TABBED_SEAFILE];
        [[self masterNavController:TABBED_SEAFILE] popToRootViewControllerAnimated:NO];
        // Resume from the root list every time. When pages had to be popped, the
        // link used to wait for the root's next refresh to report a change, so a
        // warm start with an unchanged library list dropped it without a word.
        [SeafAppDelegate checkOpenLink:self.fileRootVC];
    };
    // A viewer left open covers the file list: the link would land under it,
    // and opening the target could not present a second one. Close it and wait
    // until it is really gone before navigating. Anything else that covers the
    // list is left alone; the list picks the link up when it shows again.
    SeafPhotoGalleryViewController *gallery = [self presentedPhotoGallery];
    UIViewController *viewers = gallery ? nil : [self disposableViewerStack];
    if (!gallery && !viewers) {
        resume();
        return;
    }
    // Until then the page under the viewer may still count as on screen and on
    // top: a link check it queued earlier would take this link for its own and
    // drop it as belonging to another library. `resume` checks instead.
    self.linkAwaitsCoverDismissal = YES;
    if (gallery) {
        [gallery dismissGalleryAnimated:NO completion:resume];
    } else {
        // Stop playback the way the player's close button does; a player above
        // another viewer is not told it is being dismissed.
        for (UIViewController *vc = viewers; vc; vc = vc.presentedViewController) {
            if ([vc isKindOfClass:[SeafVideoPlayerViewController class]])
                [SeafVideoPlayerViewController closeActiveVideoPlayer];
        }
        [viewers.presentingViewController dismissViewControllerAnimated:NO completion:resume];
    }
    // UIKit drops a dismissal it cannot perform, completion and all; the link
    // must not stay blocked on it.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), resume);
}

// Full-screen viewers a file link may close to reach the file list: they hold
// nothing the user could lose. Quick Look is not one (a PDF can be under markup),
// nor is the text editor, an SDOC page, an alert or a share sheet.
- (BOOL)isDisposableViewer:(UIViewController *)vc
{
    if ([vc isKindOfClass:[SeafVideoPlayerViewController class]])
        return YES;
    if (![vc isKindOfClass:[UINavigationController class]])
        return NO;
    NSArray *pages = ((UINavigationController *)vc).viewControllers;
    return pages.count == 1 && [pages.firstObject isKindOfClass:[SeafDetailViewController class]];
}

// The first presentation over the window when the whole stack is made of
// viewers a link may close and none is in a transition, nil otherwise.
- (UIViewController *)disposableViewerStack
{
    UIViewController *first = self.window.rootViewController.presentedViewController;
    for (UIViewController *vc = first; vc; vc = vc.presentedViewController) {
        if (![self isDisposableViewer:vc] || vc.isBeingPresented || vc.isBeingDismissed)
            return nil;
    }
    return first;
}

- (SeafPhotoGalleryViewController *)presentedPhotoGallery
{
    for (UIViewController *vc = self.window.rootViewController.presentedViewController; vc; vc = vc.presentedViewController) {
        UIViewController *content = [vc isKindOfClass:[UINavigationController class]]
            ? ((UINavigationController *)vc).viewControllers.firstObject : vc;
        if ([content isKindOfClass:[SeafPhotoGalleryViewController class]])
            return (SeafPhotoGalleryViewController *)content;
    }
    return nil;
}

// Ensures navigation ends if a file link cannot be opened.
- (void)endGoto
{
    self.gotoRepo = nil;
    self.gotoPath = nil;
    [self.fileRootVC resetLinkState];
}

- (NSString *)pendingLinkRepo
{
    return (self.gotoRepo && self.gotoPath) ? self.gotoRepo : nil;
}

- (void)endGotoForRepo:(NSString *)repoId
{
    if (repoId && [self.gotoRepo isEqualToString:repoId])
        [self endGoto];
}

// Checks if a direct link to a file can be opened and navigates accordingly.
- (void)checkOpenLink:(SeafFileViewController *)c
{
    if (!self.gotoRepo || !self.gotoPath || !c)
        return;
    // -openFile:path: resumes the link itself once the viewer is gone.
    if (self.linkAwaitsCoverDismissal)
        return;
    Debug("open file %@ %@", self.gotoRepo, self.gotoPath);
    if (![c goTo:self.gotoRepo path:self.gotoPath]) {
        Debug("Stop open file %@ %@", self.gotoRepo, self.gotoPath);
        [self endGoto];
    }
}

+ (void)checkOpenLink:(SeafFileViewController *)c
{
    if ([NSThread isMainThread]) {
        // Already on the main thread, execute directly
        [self safeCheckOpenLink:c];
    } else {
        // Switch to the main thread for execution
        dispatch_async(dispatch_get_main_queue(), ^{
            [self safeCheckOpenLink:c];
        });
    }
}

+ (void)safeCheckOpenLink:(SeafFileViewController *)c
{
    SeafAppDelegate *appdelegate = (SeafAppDelegate *)[[UIApplication sharedApplication] delegate];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [appdelegate checkOpenLink:c];
    });
}

# pragma mark- wechat callback
#if !TARGET_OS_SIMULATOR
// Facilitates response handling for WeChat-specific actions within the app.
- (void)onResp:(BaseResp *)resp {
    if([resp isKindOfClass:[SendMessageToWXResp class]]) {
        switch (resp.errCode) {
            case WXSuccess:
                Debug(@"share to wechar success");
                break;
            case WXErrCodeSentFail:
                [SVProgressHUD showErrorWithStatus:NSLocalizedString(@"Failed to share to WeChat", @"Seafile")];
                break;
            case WXErrCodeUserCancel:
                [SVProgressHUD showErrorWithStatus:NSLocalizedString(@"Share Cancelled", @"Seafile")];
                break;
            default:
                [SVProgressHUD showErrorWithStatus:NSLocalizedString(@"Failed to share to WeChat", @"Seafile")];
                break;
        }
    }
}
#endif

#pragma mark topViewController
+ (UIViewController *)topViewController {
    SeafAppDelegate *delegate = (SeafAppDelegate*)[UIApplication sharedApplication].delegate;
    return  [delegate topViewController];
}

+ (UIWindow *)activeWindow {
    UIWindow *foregroundWindow = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]])
            continue;
        BOOL isForeground = (scene.activationState == UISceneActivationStateForegroundActive);
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow)
                return window;
            if (isForeground && !foregroundWindow && !window.hidden)
                foregroundWindow = window;
        }
    }
    if (foregroundWindow)
        return foregroundWindow;
    // Before any scene is active the delegate's window is the only one available.
    return ((SeafAppDelegate *)[UIApplication sharedApplication].delegate).window;
}

+ (CGFloat)statusBarHeight {
    return [self activeWindow].windowScene.statusBarManager.statusBarFrame.size.height;
}

// Finds the topmost view controller in the navigation stack to handle certain UI actions.
- (UIViewController *)topViewController {
    UIViewController *rootVC = [self.window rootViewController];
    UIViewController *topVC = [self findTopViewController:rootVC];
    while (topVC.presentedViewController) {
        topVC = [self findTopViewController:topVC.presentedViewController];
    }
    return topVC;
}

// Recursively searches for the topmost view controller.
- (UIViewController *)findTopViewController:(UIViewController *)vc {
    if ([vc isKindOfClass:[UINavigationController class]]) {
        return [self findTopViewController:[(UINavigationController *)vc topViewController]];
    } else if ([vc isKindOfClass:[UITabBarController class]]) {
        return [self findTopViewController:[(UITabBarController *)vc selectedViewController]];
    } else {
        return vc;
    }
    return nil;
}

@end
