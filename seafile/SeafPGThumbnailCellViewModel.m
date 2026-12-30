#import "SeafPGThumbnailCellViewModel.h"
#import "SeafFile.h"
#import "SeafUploadFile.h"
#import "SeafDataTaskManager.h"
#import "SeafPhotoThumb.h"
#import "Debug.h"

@interface SeafPGThumbnailCellViewModel ()
@property (nonatomic, strong, readwrite, nullable) UIImage *thumbnailImage;
@property (nonatomic, assign, readwrite) BOOL isLoading;
@property (nonatomic, weak) SeafFile *currentSeafFileForThumbLoading; // Keep track of the SeafFile being loaded
@end

@implementation SeafPGThumbnailCellViewModel

- (instancetype)initWithPreviewItem:(id<SeafPreView>)previewItem {
    self = [super init];
    if (self) {
        _previewItem = previewItem;
        // Initial state based on the item
        [self updateStateFromPreviewItem];
    }
    return self;
}

- (void)updateStateFromPreviewItem {
    if ([self.previewItem isKindOfClass:[SeafFile class]]) {
        SeafFile *seafFile = (SeafFile *)self.previewItem;
        UIImage *thumb = [seafFile thumb];
        if (thumb) {
            self.thumbnailImage = thumb;
            self.isLoading = NO;
        } else {
            self.thumbnailImage = [UIImage imageNamed:@"gallery_placeholder.png"];
            self.isLoading = [Utils isServerThumbImageFile:seafFile.name] && seafFile.isImageFile;
        }
    } else if ([self.previewItem isKindOfClass:[SeafUploadFile class]]) {
        SeafUploadFile *uploadFile = (SeafUploadFile *)self.previewItem;
        UIImage *thumb = [uploadFile thumb];
        if (thumb) {
            self.thumbnailImage = thumb;
            self.isLoading = NO;
        } else {
            self.thumbnailImage = [UIImage imageNamed:@"gallery_placeholder.png"];
            self.isLoading = YES; // Assume upload items might need to generate/load thumbs
        }
    } else {
        self.thumbnailImage = [UIImage imageNamed:@"gallery_failed.png"];
        self.isLoading = NO;
    }
}

- (void)loadThumbnailIfNeeded {
    if (!self.previewItem) return;

    // If already has an image (and not a placeholder, or if loading is false)
    if (self.thumbnailImage && ![self.thumbnailImage isEqual:[UIImage imageNamed:@"gallery_placeholder.png"]] && !self.isLoading) {
        // Potentially trigger onUpdate if initial state was sufficient
        if (self.onUpdate) {
            self.onUpdate();
        }
        return;
    }

    if ([self.previewItem isKindOfClass:[SeafFile class]]) {
        SeafFile *seafFile = (SeafFile *)self.previewItem;
        self.currentSeafFileForThumbLoading = seafFile; // Store for callback

        UIImage *thumb = [seafFile thumb];
        if (thumb) {
            self.thumbnailImage = thumb;
            self.isLoading = NO;
            if (self.onUpdate) {
                self.onUpdate();
            }
            return;
        }

        if ([seafFile isImageFile]) {
            // Local-only images may have to wait for a future original download.
            // Keep the placeholder without spinning or requesting a server thumbnail.
            BOOL requestServerThumb = [Utils isServerThumbImageFile:seafFile.name];
            self.isLoading = requestServerThumb;
            // Ensure onUpdate is called for initial loading state if it wasn't already.
            if (self.onUpdate) {
                 self.onUpdate();
            }

            __weak typeof(self) weakSelf = self;
            __weak SeafFile *weakFile = seafFile;
            // Important: Use a new block each time, don't rely on a single stored block if this method can be called multiple times.
            [seafFile setThumbCompleteBlock:^(BOOL success) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                SeafFile *file = weakFile;
                if (!strongSelf || !file || strongSelf.currentSeafFileForThumbLoading != file) {
                    // ViewModel might have been reused for another item, or this is an old callback.
                    return;
                }

                // SeafFile delivers thumbnail completions on the main queue.
                UIImage *image = success ? file.thumb : nil;
                strongSelf.thumbnailImage = image ?: [UIImage imageNamed:requestServerThumb ? @"gallery_failed.png" : @"gallery_placeholder.png"];
                strongSelf.isLoading = NO;
                if (strongSelf.onUpdate) strongSelf.onUpdate();
            }];

            if (requestServerThumb) {
                SeafPhotoThumb *thumbTask = [[SeafPhotoThumb alloc] initWithSeafFile:seafFile];
                [[SeafDataTaskManager sharedObject] addThumbTask:thumbTask];
            }
        } else {
            // Not an image file
            self.thumbnailImage = [UIImage imageNamed:@"gallery_failed.png"];
            self.isLoading = NO;
            if (self.onUpdate) {
                self.onUpdate();
            }
        }
    } else if ([self.previewItem isKindOfClass:[SeafUploadFile class]]) {
        // For SeafUploadFile, the thumb is usually generated from the asset directly.
        // Assuming a synchronous or quickly available thumb for simplicity here.
        // If it were async, similar block-based callback logic would be needed.
        SeafUploadFile *uploadFile = (SeafUploadFile *)self.previewItem;
        UIImage *thumb = [uploadFile thumb];
        if (thumb) {
            self.thumbnailImage = thumb;
            self.isLoading = NO;
        } else {
            self.thumbnailImage = [UIImage imageNamed:@"gallery_placeholder.png"]; // Or specific upload placeholder
            self.isLoading = YES; // Or NO if we know it won't load further
        }
        if (self.onUpdate) {
            self.onUpdate();
        }
    }
}

- (void)cancelThumbnailLoad {
    if (self.currentSeafFileForThumbLoading) {
        // Clear the block to prevent old callbacks from firing
        [self.currentSeafFileForThumbLoading setThumbCompleteBlock:nil];
        // We don't directly remove from SeafDataTaskManager here, as tasks are typically identified by more than just the SeafFile object.
        // The SeafPhotoThumb task itself might not be easily removable without more complex tracking.
        self.currentSeafFileForThumbLoading = nil;
    }
    // If we were in a loading state, and it's cancelled, we might want to revert to a placeholder or stop the indicator
    if (self.isLoading) {
        self.isLoading = NO; // Stop showing loading
        // self.thumbnailImage = [UIImage imageNamed:@"gallery_placeholder.png"]; // Optionally reset image
        if (self.onUpdate) {
            self.onUpdate();
        }
    }
}

- (void)dealloc {
    [self cancelThumbnailLoad];
}

@end 
