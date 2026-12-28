//
//  UIImageView+SeafThumb.h
//  Seafile
//

#import <UIKit/UIKit.h>
#import "Utils.h"

@class SeafFile;

NS_ASSUME_NONNULL_BEGIN

typedef void (^SeafThumbLoadCompletion)(UIImage * _Nullable image,
                                        int resolvedSize,
                                        SeafThumbPreviewStyle style,
                                        BOOL animated);

@interface UIImageView (SeafThumb)

/// Pixel size of the thumbnail currently displayed on this image view (0 for placeholder/icon).
@property (nonatomic, assign, readonly) int seaf_displayedThumbPixelSize;

/// Load a file thumbnail with strict encryption gating (checked before cache read and before
/// every async UI update). Automatically cancels any previous load on this image view.
- (void)seaf_setThumbForFile:(nullable SeafFile *)file
                  targetSize:(int)pixelSize
                 placeholder:(nullable UIImage *)placeholder
                   completed:(void (^ _Nullable)(UIImage * _Nullable image, int resolvedSize))completed;

/// Extended loader supporting progressive resolution upgrades (e.g. 256px -> 512px) and
/// size fallback for grid cells. When `applyBlock` is provided, the caller is responsible
/// for applying `image` / `style` (e.g. updating layout constraints or running transitions).
- (void)seaf_setThumbForFile:(nullable SeafFile *)file
                  targetSize:(int)pixelSize
                 placeholder:(nullable UIImage *)placeholder
          progressiveUpgrade:(BOOL)progressiveUpgrade
              allowsFallback:(BOOL)allowsFallback
                  applyBlock:(nullable SeafThumbLoadCompletion)applyBlock;

/// Keep the tracked displayed pixel size in sync when a caller updates the image externally.
- (void)seaf_setDisplayedThumbPixelSize:(int)pixelSize;

/// Cancel any in-flight thumbnail load or remote subscription associated with this image view.
- (void)seaf_cancelThumbLoad;

@end

NS_ASSUME_NONNULL_END
