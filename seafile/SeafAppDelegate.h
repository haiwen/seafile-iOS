//
//  SeafAppDelegate.h
//  seafile
//
//  Created by Wei Wang on 7/7/12.
//  Copyright (c) 2012 Seafile Ltd. All rights reserved.
//

#import <UIKit/UIKit.h>
#import <MessageUI/MFMailComposeViewController.h>
#import <CoreLocation/CoreLocation.h>

#import "SeafConnection.h"
#import "StartViewController.h"
#import "SeafFileViewController.h"
#import "SeafStarredFilesViewController.h"
#import "SeafDetailViewController.h"
#import "SeafSettingsViewController.h"
#import "SeafActivityViewController.h"
#import "SeafGlobal.h"

#import "SeafWikiViewController.h"

enum {
    TABBED_SEAFILE = 0,
    TABBED_STARRED,
    TABBED_WIKI,
    TABBED_ACTIVITY,
    TABBED_SETTINGS,
    TABBED_COUNT,
};


/* Additional strings for agi18n */
#define STR_1 NSLocalizedString(@"Release to refresh...", @"Release to refresh status")
#define STR_2 NSLocalizedString(@"Pull to refresh...", @"Pull to refresh status")
#define STR_3 NSLocalizedString(@"Loading...", @"Loading Status")
#define STR_4 NSLocalizedString(@"Last Updated: %@", nil)
#define STR_5 NSLocalizedString(@"SEAFILE_LOC_KEY_FORMAT", @"Seafile push notification message")
#define STR_6 NSLocalizedString(@"Send", nil)
#define STR_7 NSLocalizedString(@"%@ can't verify the identity of the website \"%@\"", @"Seafile"), challenge.protectionSpace.host];
#define STR_8 NSLocalizedString(@"The certificate from this website has been changed. Would you like to connect to the server anyway?", @"Seafile")
#define STR_9 NSLocalizedString(@"The certificate from this website is invalid. Would you like to connect to the server anyway?", @"Seafile");
#define STR_10 NSLocalizedString(@"uploading", @"Seafile")
#define STR_11 NSLocalizedString(@"modified", @"Seafile")
#define STR_12 NSLocalizedString(@"A file with the same name already exists, do you want to overwrite?", @"Seafile")
#define STR_13 NSLocalizedString(@"Files with the same name already exist, do you want to overwrite?", @"Seafile")
#define STR_15 NSLocalizedString(@"Your device cannot authenticate using Touch ID.", @"Seafile")
#define STR_19 NSLocalizedString(@"Your device cannot authenticate using Face ID.", @"Seafile")

@interface SeafAppDelegate : UIResponder <UIApplicationDelegate, SeafConnectionDelegate>
@property (strong, nonatomic) UIWindow *window;

@property (readonly) UINavigationController *startNav;

@property (strong, readonly) StartViewController *startVC;
@property (readonly) SeafFileViewController *fileVC;
@property (readonly) SeafStarredFilesViewController *starredVC;
@property (readonly) SeafSettingsViewController *settingVC;
@property (readonly) SeafActivityViewController *actvityVC;
@property (readonly) SeafWikiViewController *wikiVC;
@property (readonly) MFMailComposeViewController *globalMailComposer;
@property (readonly) NSData *deviceToken;

- (void)enterAccount:(SeafConnection *)conn;
- (void)exitAccount;

// Scene lifecycle, forwarded by SeafSceneDelegate (the app has a single scene).
- (void)sceneDidConnectWithWindow:(UIWindow *)window options:(UISceneConnectionOptions *)options;
- (BOOL)handleOpenURL:(NSURL *)url;
- (void)sceneDidBecomeActive;
- (void)sceneWillEnterForeground;
- (void)sceneDidEnterBackground;

- (UIViewController *)detailViewControllerAtIndex:(int)index;

- (void)showDetailView:(UIViewController *) c;
- (void)cycleTheGlobalMailComposer;

- (void)addBackgroundMonitor:(id<SeafBackgroundMonitor>)monitor;

- (void)startSignificantChangeUpdates;
- (void)stopSignificantChangeUpdates;
- (void)checkBackgroundUploadStatus;

+ (UIViewController *)topViewController;
+ (void)checkOpenLink:(SeafFileViewController *)c;
/// Library of the file link still being opened, nil when there is none.
- (NSString *)pendingLinkRepo;
/// Drops the pending file link if it still targets `repoId`.
- (void)endGotoForRepo:(NSString *)repoId;

/// The window currently presenting UI. Use instead of -[UIApplication keyWindow].
+ (UIWindow *)activeWindow;

/// Height of the status bar, or 0 while no window is attached yet.
+ (CGFloat)statusBarHeight;

/// Copies an external (possibly security-scoped / File Provider) file URL into `uploadDir`
/// using NSFileCoordinator and balanced security-scoped resource access.
+ (nullable NSString *)copyExternalFileURL:(NSURL *)url
                               toUploadDir:(NSString *)uploadDir
                              lastModified:(NSDate * _Nullable * _Nullable)outModDate
                                     error:(NSError * _Nullable * _Nullable)outError;

@end
