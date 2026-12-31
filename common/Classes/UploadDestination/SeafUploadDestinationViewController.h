//
//  SeafUploadDestinationViewController.h
//  seafilePro
//
//  Shared destination picker UI used by Share Extension, Action Extension,
//  and main-app external file import Sheet.
//

#import <UIKit/UIKit.h>

@class SeafConnection;
@class SeafDir;

typedef NS_ENUM(NSInteger, SeafUploadDestinationLeftButtonStyle) {
    SeafUploadDestinationLeftButtonStyleBack = 0,
    SeafUploadDestinationLeftButtonStyleClose = 1,
};

NS_ASSUME_NONNULL_BEGIN

@interface SeafUploadDestinationViewController : UIViewController

@property (nonatomic, strong, readonly) SeafConnection *connection;

/// Controls the top-left bar button icon (back arrow for extensions, close X for main app import).
@property (nonatomic, assign) SeafUploadDestinationLeftButtonStyle leftButtonStyle;

/// Invoked after target validation, path memory save, and encrypted library password verification.
@property (nonatomic, copy, nullable) void (^onConfirmDirectory)(SeafUploadDestinationViewController *vc, SeafDir *directory);

/// Invoked when the user taps the top-left bar button (Back or Close).
@property (nonatomic, copy, nullable) void (^onCancel)(SeafUploadDestinationViewController *vc);

- (instancetype)initWithConnection:(SeafConnection *)connection;

/// Optionally pre-navigate to a remembered path.
- (instancetype)initWithConnection:(SeafConnection *)connection
                            repoId:(nullable NSString *)repoId
                              path:(nullable NSString *)path;

/// Applies the shared opaque navigation bar appearance (light #F9F9F9 / dark secondarySystemBackground).
+ (void)applyOpaqueNavigationBarAppearanceToNavigationController:(UINavigationController *)navController;

/// Returns the most recently used path info across accounts (@"account", @"repoId", @"path") or nil.
+ (nullable NSDictionary *)lastUsedPathInfo;

/// Returns the remembered path info for a specific account (@"account", @"repoId", @"path") or nil.
+ (nullable NSDictionary *)lastUsedPathInfoForAccount:(NSString *)accountIdentifier;

/// Subclass hook invoked when a destination directory is validated and confirmed.
/// Default implementation forwards to `onConfirmDirectory`.
- (void)handleConfirmedDirectory:(SeafDir *)dir;

/// Returns the currently selected directory across the active tab (nil on Starred or repo list).
- (nullable SeafDir *)selectedDirectory;

/// Persists the last used path for the current account (App Group shared).
- (void)saveLastUsedPath:(SeafDir *)dir;

@end

NS_ASSUME_NONNULL_END
