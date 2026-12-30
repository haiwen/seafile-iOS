//
//  SeafAnimatedImagePlayer.m
//  seafileApp
//
//  Created for Issue #570 (GIF/APNG animated playback in photo gallery).
//

#import "SeafAnimatedImagePlayer.h"
#import "Debug.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Accessibility/Accessibility.h>

static const CGFloat kSeafMaxAnimatedDimension = 4096.0;
static const double kSeafMaxAnimatedPixels = 8.0 * 1024.0 * 1024.0;

static NSNumber *SeafAnimatedAutoPlayOverride = nil;

@implementation SeafAnimatedImageMetadata
@end

@interface SeafAnimatedImagePlayer ()
@property (nonatomic, strong, nullable) NSURL *fileURL;
@property (atomic, strong, nullable) NSData *imageData;
@property (nonatomic, strong, readwrite) SeafAnimatedImageMetadata *metadata;
@property (nonatomic, assign) CGSize coverDisplaySize;
@property (atomic, copy, nullable) void (^frameHandler)(UIImage *frame);

@property (atomic, assign, readwrite) BOOL isPlaying;
@property (nonatomic, assign, readwrite) BOOL hasFinished;
@property (atomic, assign) BOOL isInvalidated;
@property (atomic, assign) NSUInteger generation;
@property (nonatomic, assign, readwrite) size_t currentFrameIndex;
@property (nonatomic, assign) BOOL hasEmittedFrame;
@property (nonatomic, assign) NSUInteger completedLoops;
@end

@implementation SeafAnimatedImagePlayer

+ (dispatch_queue_t)workQueue {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        queue = dispatch_queue_create("com.seafile.animated-image-player", attr);
    });
    return queue;
}

+ (BOOL)isSystemAutoPlayEnabled {
    if (SeafAnimatedAutoPlayOverride != nil) {
        return SeafAnimatedAutoPlayOverride.boolValue;
    }
    if (@available(iOS 17.0, *)) {
        return AXAnimatedImagesEnabled();
    }
    return YES;
}

+ (void)setAutoPlayEnabledOverride:(nullable NSNumber *)overrideValue {
    SeafAnimatedAutoPlayOverride = overrideValue;
}

+ (BOOL)isPixelSizeWithinBudget:(CGSize)pixelSize {
    if (pixelSize.width <= 0 || pixelSize.height <= 0) {
        return NO;
    }
    if (pixelSize.width > kSeafMaxAnimatedDimension || pixelSize.height > kSeafMaxAnimatedDimension) {
        return NO;
    }
    double totalPixels = (double)pixelSize.width * (double)pixelSize.height;
    return totalPixels <= kSeafMaxAnimatedPixels;
}

+ (UIImageOrientation)uiImageOrientationFromCGImagePropertyOrientation:(CGImagePropertyOrientation)cgOrientation {
    switch (cgOrientation) {
        case kCGImagePropertyOrientationUp: return UIImageOrientationUp;
        case kCGImagePropertyOrientationUpMirrored: return UIImageOrientationUpMirrored;
        case kCGImagePropertyOrientationDown: return UIImageOrientationDown;
        case kCGImagePropertyOrientationDownMirrored: return UIImageOrientationDownMirrored;
        case kCGImagePropertyOrientationLeftMirrored: return UIImageOrientationLeftMirrored;
        case kCGImagePropertyOrientationRight: return UIImageOrientationRight;
        case kCGImagePropertyOrientationRightMirrored: return UIImageOrientationRightMirrored;
        case kCGImagePropertyOrientationLeft: return UIImageOrientationLeft;
        default: return UIImageOrientationUp;
    }
}

+ (nullable UIImage *)frameImageFromCGImage:(CGImageRef)cgImage
                                orientation:(UIImageOrientation)orientation
                           coverDisplaySize:(CGSize)coverDisplaySize {
    if (!cgImage) {
        return nil;
    }
    BOOL isSideways = (orientation == UIImageOrientationLeft ||
                       orientation == UIImageOrientationRight ||
                       orientation == UIImageOrientationLeftMirrored ||
                       orientation == UIImageOrientationRightMirrored);
    CGFloat pixelWidth = isSideways ? (CGFloat)CGImageGetHeight(cgImage) : (CGFloat)CGImageGetWidth(cgImage);
    CGFloat scale = (coverDisplaySize.width > 0.0 && pixelWidth > 0.0)
        ? (pixelWidth / coverDisplaySize.width)
        : 1.0;
    if (scale <= 0.0) {
        scale = 1.0;
    }
    return [UIImage imageWithCGImage:cgImage scale:scale orientation:orientation];
}

+ (BOOL)isSupportedFileNameForProbing:(nullable NSString *)fileName {
    if (fileName.length == 0) {
        return YES;
    }
    NSString *ext = fileName.pathExtension.lowercaseString;
    if (ext.length == 0) {
        return YES;
    }
    return [ext isEqualToString:@"gif"] || [ext isEqualToString:@"png"] || [ext isEqualToString:@"apng"];
}

+ (nullable SeafAnimatedImageMetadata *)extractMetadataFromImageSource:(CGImageSourceRef)source
                                                       coverDisplaySize:(CGSize)coverDisplaySize {
    if (!source) {
        return nil;
    }

    CFStringRef sourceType = CGImageSourceGetType(source);
    if (!sourceType) {
        return nil;
    }
    UTType *utType = [UTType typeWithIdentifier:(__bridge NSString *)sourceType];
    BOOL isGIF = [utType conformsToType:UTTypeGIF];
    BOOL isPNG = [utType conformsToType:UTTypePNG];
    if (!isGIF && !isPNG) {
        return nil;
    }

    size_t count = CGImageSourceGetCount(source);
    if (count <= 1) {
        return nil;
    }

    NSDictionary *frameProps = (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
    CGFloat pixelW = [frameProps[(id)kCGImagePropertyPixelWidth] doubleValue];
    CGFloat pixelH = [frameProps[(id)kCGImagePropertyPixelHeight] doubleValue];
    CGSize pixelSize = CGSizeMake(pixelW, pixelH);
    if (![self isPixelSizeWithinBudget:pixelSize]) {
        return nil;
    }

    CGImagePropertyOrientation cgOrientation = (CGImagePropertyOrientation)[frameProps[(id)kCGImagePropertyOrientation] unsignedIntValue];
    UIImageOrientation orientation = [self uiImageOrientationFromCGImagePropertyOrientation:cgOrientation];
    BOOL hasAlpha = [frameProps[(id)kCGImagePropertyHasAlpha] boolValue];

    // Loop count lives in container-level properties rather than frame-0 properties.
    NSDictionary *containerProps = (__bridge_transfer NSDictionary *)CGImageSourceCopyProperties(source, NULL);
    NSUInteger loopCount = isGIF ? 1 : 0;
    if (isGIF) {
        NSDictionary *gifDict = containerProps[(id)kCGImagePropertyGIFDictionary];
        NSNumber *loopNum = gifDict[(id)kCGImagePropertyGIFLoopCount];
        if (loopNum != nil) {
            loopCount = loopNum.unsignedIntegerValue;
        }
    } else if (isPNG) {
        NSDictionary *pngDict = containerProps[(id)kCGImagePropertyPNGDictionary];
        NSNumber *loopNum = pngDict[(id)kCGImagePropertyAPNGLoopCount];
        if (loopNum != nil) {
            loopCount = loopNum.unsignedIntegerValue;
        }
    }

    UIImage *alphaCoverImage = nil;
    if (hasAlpha) {
        CGFloat maxRawDim = MAX(pixelSize.width, pixelSize.height);
        CGFloat maxCoverDim = MAX(coverDisplaySize.width, coverDisplaySize.height);
        CGFloat targetMaxPixel = (maxCoverDim > 0.0) ? MIN(ceil(maxCoverDim), maxRawDim) : maxRawDim;
        NSDictionary *thumbOptions = @{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(MAX(1.0, targetMaxPixel))
        };
        CGImageRef frame0 = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)thumbOptions);
        UIImageOrientation coverOrientation = UIImageOrientationUp;
        if (!frame0) {
            frame0 = CGImageSourceCreateImageAtIndex(source, 0, NULL);
            coverOrientation = orientation;
        }
        if (frame0) {
            alphaCoverImage = [self frameImageFromCGImage:frame0
                                              orientation:coverOrientation
                                         coverDisplaySize:coverDisplaySize];
            CGImageRelease(frame0);
        }
    }

    SeafAnimatedImageMetadata *metadata = [[SeafAnimatedImageMetadata alloc] init];
    metadata.frameCount = count;
    metadata.loopCount = loopCount;
    metadata.pixelSize = pixelSize;
    metadata.orientation = orientation;
    metadata.hasAlpha = hasAlpha;
    metadata.alphaCoverImage = alphaCoverImage;
    return metadata;
}

+ (void)probeAnimatableAtURL:(NSURL *)fileURL
                    fileName:(nullable NSString *)fileName
            coverDisplaySize:(CGSize)coverDisplaySize
                  completion:(void (^)(SeafAnimatedImageMetadata * _Nullable metadata))completion {
    if (!fileURL || !fileURL.isFileURL || ![self isSupportedFileNameForProbing:fileName]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(nil);
        });
        return;
    }

    dispatch_async([self workQueue], ^{
        SeafAnimatedImageMetadata *metadata = nil;
        if ([[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
            NSDictionary *options = @{ (id)kCGImageSourceShouldCache: @NO };
            CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)fileURL, (__bridge CFDictionaryRef)options);
            if (source) {
                metadata = [self extractMetadataFromImageSource:source coverDisplaySize:coverDisplaySize];
                CFRelease(source);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(metadata);
        });
    });
}

+ (void)probeAnimatableWithData:(NSData *)data
                       fileName:(nullable NSString *)fileName
               coverDisplaySize:(CGSize)coverDisplaySize
                     completion:(void (^)(SeafAnimatedImageMetadata * _Nullable metadata))completion {
    if (data.length == 0 || ![self isSupportedFileNameForProbing:fileName]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(nil);
        });
        return;
    }

    dispatch_async([self workQueue], ^{
        NSDictionary *options = @{ (id)kCGImageSourceShouldCache: @NO };
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, (__bridge CFDictionaryRef)options);
        SeafAnimatedImageMetadata *metadata = nil;
        if (source) {
            metadata = [self extractMetadataFromImageSource:source coverDisplaySize:coverDisplaySize];
            CFRelease(source);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(metadata);
        });
    });
}

- (instancetype)initWithFileURL:(NSURL *)fileURL
                       metadata:(SeafAnimatedImageMetadata *)metadata
               coverDisplaySize:(CGSize)coverDisplaySize
                   frameHandler:(void (^)(UIImage *frame))frameHandler {
    self = [super init];
    if (self) {
        _fileURL = fileURL;
        _metadata = metadata;
        _coverDisplaySize = coverDisplaySize;
        _frameHandler = [frameHandler copy];
    }
    return self;
}

- (instancetype)initWithData:(NSData *)data
                    metadata:(SeafAnimatedImageMetadata *)metadata
            coverDisplaySize:(CGSize)coverDisplaySize
                frameHandler:(void (^)(UIImage *frame))frameHandler {
    self = [super init];
    if (self) {
        _imageData = data;
        _metadata = metadata;
        _coverDisplaySize = coverDisplaySize;
        _frameHandler = [frameHandler copy];
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
}

- (void)start {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self start];
        });
        return;
    }

    if (self.isPlaying || self.isInvalidated || self.hasFinished) {
        return;
    }
    if (![SeafAnimatedImagePlayer isSystemAutoPlayEnabled]) {
        return;
    }
    if (!self.fileURL && self.imageData.length == 0) {
        return;
    }

    self.isPlaying = YES;
    self.generation++;
    NSUInteger expectedGen = self.generation;

    size_t startIndex = 0;
    if (self.hasEmittedFrame && self.metadata.frameCount > 0) {
        startIndex = (self.currentFrameIndex + 1) % self.metadata.frameCount;
    }

    NSMutableDictionary *options = [NSMutableDictionary dictionary];
    options[(id)kCGImageAnimationStartIndex] = @(startIndex);
    // Omit kCGImageAnimationLoopCount for infinite loops so ImageIO honors the file's infinite playback.
    if (self.metadata.loopCount > 0) {
        NSUInteger remaining = (self.completedLoops < self.metadata.loopCount)
            ? (self.metadata.loopCount - self.completedLoops)
            : 1;
        options[(id)kCGImageAnimationLoopCount] = @(remaining);
    }

    NSURL *fileURL = self.fileURL;
    NSData *imageData = self.imageData;
    NSDictionary *animOptions = [options copy];
    __weak typeof(self) weakSelf = self;

    CGImageSourceAnimationBlock animBlock = ^(size_t index, CGImageRef image, bool *stop) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.isInvalidated || strongSelf.generation != expectedGen) {
            *stop = true;
            return;
        }

        strongSelf.currentFrameIndex = index;
        strongSelf.hasEmittedFrame = YES;

        UIImage *frame = [SeafAnimatedImagePlayer frameImageFromCGImage:image
                                                            orientation:strongSelf.metadata.orientation
                                                       coverDisplaySize:strongSelf.coverDisplaySize];
        void (^handler)(UIImage *frame) = strongSelf.frameHandler;
        if (frame && handler) {
            handler(frame);
        }

        if (strongSelf.metadata.loopCount > 0 && index + 1 >= strongSelf.metadata.frameCount) {
            strongSelf.completedLoops++;
            if (strongSelf.completedLoops >= strongSelf.metadata.loopCount) {
                strongSelf.hasFinished = YES;
                strongSelf.isPlaying = NO;
                *stop = true;
            }
        }
    };

    dispatch_async([SeafAnimatedImagePlayer workQueue], ^{
        __strong typeof(weakSelf) precheckSelf = weakSelf;
        if (!precheckSelf || precheckSelf.isInvalidated || precheckSelf.generation != expectedGen) {
            return;
        }

        OSStatus status = noErr;
        if (fileURL) {
            status = CGAnimateImageAtURLWithBlock((__bridge CFURLRef)fileURL,
                                                  (__bridge CFDictionaryRef)animOptions,
                                                  animBlock);
        } else if (imageData) {
            status = CGAnimateImageDataWithBlock((__bridge CFDataRef)imageData,
                                                   (__bridge CFDictionaryRef)animOptions,
                                                   animBlock);
        }

        if (status != noErr) {
            Warning("CGAnimateImage failed with status %d", (int)status);
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf && strongSelf.generation == expectedGen) {
                    strongSelf.isPlaying = NO;
                }
            });
        }
    });
}

- (void)pause {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self pause];
        });
        return;
    }

    if (!self.isPlaying) {
        return;
    }
    self.isPlaying = NO;
    self.generation++;
}

- (void)invalidate {
    self.isInvalidated = YES;
    self.isPlaying = NO;
    self.generation++;
    self.frameHandler = nil;
    self.imageData = nil;
}

@end
