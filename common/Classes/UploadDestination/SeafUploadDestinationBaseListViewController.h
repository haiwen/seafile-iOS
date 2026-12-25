//
//  SeafUploadDestinationBaseListViewController.h
//  seafilePro
//
//  Base class for list-style upload destination picker tabs (Recent / Starred).
//

#import <UIKit/UIKit.h>
@class SeafConnection;
@class SeafDir;
@class SeafUploadDestinationCell;

/// Cell reuse identifier registered by the base class for SeafUploadDestinationCell.
extern NSString * const kUploadDestCellId;

@interface SeafUploadDestinationBaseListViewController : UIViewController <UITableViewDelegate, UITableViewDataSource>

@property (nonatomic, strong, readonly) SeafConnection *connection;
@property (nonatomic, strong, readonly) UITableView *tableView;
@property (nonatomic, strong, readonly) UILabel *emptyLabel;
@property (nonatomic, strong, readonly) UIActivityIndicatorView *loadingView;

/// Index of the currently selected row (-1 = no selection).
@property (nonatomic, assign) NSInteger selectedIndex;

- (instancetype)initWithConnection:(SeafConnection *)connection;

#pragma mark - Subclass hooks (override in subclasses)

- (NSInteger)dataSourceCount;
- (BOOL)isItemSelectableAtIndex:(NSInteger)index;
- (SeafDir *)selectedDirectory;

#pragma mark - Helpers for subclasses

- (void)handleSelectionAtIndexPath:(NSIndexPath *)indexPath inTableView:(UITableView *)tableView;
- (void)updateEmptyStateWithMessage:(NSString *)message;

@end
