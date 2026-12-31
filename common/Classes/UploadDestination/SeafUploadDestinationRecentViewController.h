//
//  SeafUploadDestinationRecentViewController.h
//  seafilePro
//
//  Recently used directories for shared upload destination picker.
//

#import "SeafUploadDestinationBaseListViewController.h"
@class SeafDir;

@interface SeafUploadDestinationRecentViewController : SeafUploadDestinationBaseListViewController

/// Returns the currently selected recent directory, or nil if nothing is selected.
- (SeafDir *)selectedDirectory;

@end
