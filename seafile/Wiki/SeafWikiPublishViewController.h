//
//  SeafWikiPublishViewController.h
//  seafilePro
//
//  Modal sheet for publishing, updating, viewing, and unpublishing a wiki2 library.
//

#import <UIKit/UIKit.h>

@class SeafWikiInfo;
@class SeafConnection;

NS_ASSUME_NONNULL_BEGIN

/// Extracts a server `error_msg` from a parsed JSON response or AFNetworking's
/// error `userInfo` payload, falling back to `fallback` when none is present.
FOUNDATION_EXPORT NSString *SeafWikiPublishErrorMessage(id _Nullable JSON,
                                                        NSError * _Nullable error,
                                                        NSString *fallback);

@interface SeafWikiPublishViewController : UIViewController

/// A validated details response. The monotonic request start orders it against concurrent list loads.
@property (nonatomic, copy, nullable) void (^onPublishInfoLoaded)(SeafWikiInfo *wiki, CFTimeInterval startedAt);
/// Fired when publish or unpublish is confirmed succeeded by the server.
@property (nonatomic, copy, nullable) void (^onPublishStateChanged)(SeafWikiInfo *wiki);
/// Fired when a write request finishes with an uncertain outcome (timeout, network loss, or 5xx).
@property (nonatomic, copy, nullable) void (^onPublishRefreshNeeded)(void);
@property (nonatomic, copy, nullable) void (^onViewPublishedWiki)(SeafWikiInfo *wiki, NSString *publicUrl);

- (instancetype)initWithWiki:(SeafWikiInfo *)wiki connection:(SeafConnection *)connection;

+ (NSString *)errorMessageFromJSON:(nullable id)JSON
                             error:(nullable NSError *)error
                          fallback:(NSString *)fallback;

+ (NSString *)publishFormBodyWithSuffix:(NSString *)suffix
                   supportsServerRender:(BOOL)supportsServerRender
                     enableServerRender:(BOOL)enableServerRender;

@end

NS_ASSUME_NONNULL_END
