//
//  SeafAnimatedImagePlayer.h
//  seafileApp
//
//  Created for Issue #570 (GIF/APNG animated playback in photo gallery).
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface SeafAnimatedImageMetadata : NSObject
@property (nonatomic, assign) size_t frameCount;
/// 0 means infinite loop; > 0 means finite loop count.
@property (nonatomic, assign) NSUInteger loopCount;
@property (nonatomic, assign) CGSize pixelSize;
@property (nonatomic, assign) UIImageOrientation orientation;
@property (nonatomic, assign) BOOL hasAlpha;
/// Optional alpha-preserving first frame scaled to match coverDisplaySize.
@property (nonatomic, strong, nullable) UIImage *alphaCoverImage;
@end

/// Drives frame-by-frame animated GIF/APNG playback via ImageIO's streaming
/// `CGAnimateImage*WithBlock` APIs without holding all decoded bitmaps in memory.
@interface SeafAnimatedImagePlayer : NSObject

@property (nonatomic, assign, readonly) BOOL isPlaying;
@property (nonatomic, assign, readonly) BOOL hasFinished;
@property (nonatomic, assign, readonly) size_t currentFrameIndex;
@property (nonatomic, strong, readonly) SeafAnimatedImageMetadata *metadata;

/// Returns YES on iOS < 17, or AXAnimatedImagesEnabled() on iOS 17+.
+ (BOOL)isSystemAutoPlayEnabled;

/// Test-only hook to override `isSystemAutoPlayEnabled`. Pass nil to restore system behavior.
+ (void)setAutoPlayEnabledOverride:(nullable NSNumber *)overrideValue;

/// Guards against pathological image dimensions while allowing high-resolution mobile screen recordings (e.g. 1206x2622).
+ (BOOL)isPixelSizeWithinBudget:(CGSize)pixelSize;

/// Wraps a decoded CGImageRef so its logical `.size` matches `coverDisplaySize` (preventing @2x or >2048px layout jumps).
+ (nullable UIImage *)frameImageFromCGImage:(CGImageRef)cgImage
                                orientation:(UIImageOrientation)orientation
                           coverDisplaySize:(CGSize)coverDisplaySize;

/// Probes a file URL on a background queue and invokes `completion` on the main queue with metadata if animatable (frameCount > 1).
+ (void)probeAnimatableAtURL:(NSURL *)fileURL
                    fileName:(nullable NSString *)fileName
            coverDisplaySize:(CGSize)coverDisplaySize
                  completion:(void (^)(SeafAnimatedImageMetadata * _Nullable metadata))completion;

/// Probes raw image data on a background queue and invokes `completion` on the main queue with metadata if animatable (frameCount > 1).
+ (void)probeAnimatableWithData:(NSData *)data
                       fileName:(nullable NSString *)fileName
               coverDisplaySize:(CGSize)coverDisplaySize
                     completion:(void (^)(SeafAnimatedImageMetadata * _Nullable metadata))completion;

- (instancetype)init NS_UNAVAILABLE;

- (instancetype)initWithFileURL:(NSURL *)fileURL
                       metadata:(SeafAnimatedImageMetadata *)metadata
               coverDisplaySize:(CGSize)coverDisplaySize
                   frameHandler:(void (^)(UIImage *frame))frameHandler NS_DESIGNATED_INITIALIZER;

- (instancetype)initWithData:(NSData *)data
                    metadata:(SeafAnimatedImageMetadata *)metadata
            coverDisplaySize:(CGSize)coverDisplaySize
                frameHandler:(void (^)(UIImage *frame))frameHandler NS_DESIGNATED_INITIALIZER;

/// Starts or resumes playback from the next unplayed frame. Idempotent if already playing or finished.
- (void)start;

/// Pauses playback and preserves current progress for resume.
- (void)pause;

/// Permanently stops playback and drops the frame handler. Subsequent `start` calls are no-ops.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
