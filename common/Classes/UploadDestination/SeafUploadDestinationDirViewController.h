//
//  SeafUploadDestinationDirViewController.h
//  seafilePro
//
//  Directory browser used inside SeafUploadDestinationViewController.
//

#import <UIKit/UIKit.h>
@class SeafDir;

@interface SeafUploadDestinationDirViewController : UIViewController

/// When YES, hides the toolbar OK button and new-folder button.
/// The parent container (SeafUploadDestinationViewController) manages those.
@property (nonatomic, assign) BOOL browseOnly;

/// When YES, uses SeafCell / SeafDirCell with card-style list UI,
/// matching the main app's SeafFileViewController visual style.
@property (nonatomic, assign) BOOL useDestinationStyle;

/// The currently displayed directory. Use this to get the selected dir in browseOnly mode.
@property (nonatomic, readonly) SeafDir *currentDirectory;

- (id)initWithSeafDir:(SeafDir *)directory;

@end
