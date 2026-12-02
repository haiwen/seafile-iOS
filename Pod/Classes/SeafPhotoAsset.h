//
//  SeafPhotoAsset.h
//  Seafile
//
//  Created by three on 2018/10/20.
//

#import <Foundation/Foundation.h>
#import <Photos/Photos.h>

NS_ASSUME_NONNULL_BEGIN

@interface SeafPhotoAsset : NSObject

/**
 asset.localIdentifier
 */
@property (nonatomic, copy) NSString *localIdentifier;

/**
 name
 */
@property (nonatomic, copy) NSString *name;

/**
 Stable local URL derived from the PHAsset identifier.
 Name retained for historical reasons; this is not an AssetsLibrary ALAsset URL.
 */
@property (nonatomic, strong) NSURL *ALAssetURL;

/**
 compress
 */
@property (nonatomic, assign) BOOL isCompress;

/**
 Whether the asset is a Live Photo (contains both image and video)
 */
@property (nonatomic, assign, readonly) BOOL isLivePhoto;

/// Whether the asset has been edited (iOS exports edited photos as JPEG).
@property (nonatomic, assign, readonly) BOOL isModified;

/**
 The paired video resource for Live Photo (nil if not a Live Photo)
 */
@property (nonatomic, strong, readonly, nullable) PHAssetResource *pairedVideoResource;

/**
 The photo resource (main image)
 */
@property (nonatomic, strong, readonly, nullable) PHAssetResource *photoResource;

/// Photo resource size in bytes (for Live Photo detection).
@property (nonatomic, readonly) unsigned long long photoResourceSize;

/// Paired video resource size in bytes (for Live Photo detection).
@property (nonatomic, readonly) unsigned long long pairedVideoResourceSize;

- (instancetype)initWithAsset:(PHAsset*)asset isCompress:(BOOL)isCompress;

/// Resolves the backup name without inspecting Live Photo or adjustment metadata.
+ (nullable NSString *)nameForAsset:(PHAsset *)asset;

/**
 Get the final upload filename based on Live Photo and JPG format settings
 @param livePhotoEnabled Whether the "Upload Live Photo" setting is enabled
 @param useJpg Whether the "Use JPG Format for static photo" setting is enabled
 @return The filename that will be used for upload:
         - If this is a Live Photo and livePhotoEnabled = YES → returns .heic extension (Motion Photo)
         - If useJpg = YES and original is HEIC/HEIF → returns .jpg extension (converted to JPG)
         - Otherwise → returns original filename (keep original format, PNG/GIF etc. unchanged)
 */
- (NSString *)uploadNameWithLivePhotoEnabled:(BOOL)livePhotoEnabled
                        useJpgForStaticPhoto:(BOOL)useJpg;

/**
 Legacy method for backward compatibility. Calls new method with useJpg=NO.
 */
- (NSString *)uploadNameWithLivePhotoEnabled:(BOOL)livePhotoEnabled;

@end

NS_ASSUME_NONNULL_END
