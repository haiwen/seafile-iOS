//
//  SeafUploadDestinationStarredViewController.h
//  seafilePro
//
//  Starred directory list for shared upload destination picker.
//  Tapping a library/folder navigates into Libraries (via directoryTapHandler).
//

#import "SeafUploadDestinationBaseListViewController.h"
@class SeafDir;

typedef void (^SeafUploadDestinationStarredDirectoryTapHandler)(SeafDir *dir);

@interface SeafUploadDestinationStarredViewController : SeafUploadDestinationBaseListViewController

/// Called when the user taps a starred library or directory.
@property (nonatomic, copy) SeafUploadDestinationStarredDirectoryTapHandler directoryTapHandler;

/// Always returns nil — Starred is browse-to-Libraries, not a selection source.
- (SeafDir *)selectedDirectory;

@end
