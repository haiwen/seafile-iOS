//
//  SeafPhotoAsset.m
//  Seafile
//
//  Created by three on 2018/10/20.
//

#import "SeafPhotoAsset.h"
#import "Utils.h"
#import <objc/runtime.h>
#import "Debug.h"

@interface SeafPhotoAsset ()

@property (nonatomic, assign, readwrite) BOOL isLivePhoto;
@property (nonatomic, assign, readwrite) BOOL isModified;
@property (nonatomic, strong, readwrite, nullable) PHAssetResource *pairedVideoResource;
@property (nonatomic, strong, readwrite, nullable) PHAssetResource *photoResource;

@end

@implementation SeafPhotoAsset

- (instancetype)initWithAsset:(PHAsset *)asset isCompress:(BOOL)isCompress {
    self = [super init];
    if (self) {
        _isCompress = isCompress;
        _localIdentifier = asset.localIdentifier;
        _ALAssetURL = [self assetURL:asset];
        
        // Detect Live Photo and extract resources
        [self detectLivePhotoFromAsset:asset];
        
        _name = [SeafPhotoAsset nameForAsset:asset];
    }
    return self;
}

#pragma mark - Live Photo Detection

- (void)detectLivePhotoFromAsset:(PHAsset *)asset {
    _isLivePhoto = (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) != 0;
    _isModified = NO;
    
    NSArray<PHAssetResource *> *resources = [PHAssetResource assetResourcesForAsset:asset];
    
    for (PHAssetResource *resource in resources) {
        if (resource.type == PHAssetResourceTypeAdjustmentData) {
            _isModified = YES;
        }
        
        if (_isLivePhoto) {
            switch (resource.type) {
                case PHAssetResourceTypePhoto:
                case PHAssetResourceTypeFullSizePhoto:
                    if (!_photoResource) {
                        _photoResource = resource;
                    }
                    break;
                    
                case PHAssetResourceTypePairedVideo:
                case PHAssetResourceTypeFullSizePairedVideo:
                    if (!_pairedVideoResource) {
                        _pairedVideoResource = resource;
                    }
                    break;
                    
                default:
                    break;
            }
        }
    }
    
    if (_isLivePhoto && !_pairedVideoResource) {
        _isLivePhoto = NO;
    }
}

+ (NSString *)nameForAsset:(PHAsset *)asset {
    // Private KVC key; same value as the resource filename on supported OS versions.
    NSString *name = [asset valueForKey:@"filename"];
    if (!name) {
        //it's very slow to get the resource filename
        NSArray *resources = [PHAssetResource assetResourcesForAsset:asset];
        PHAssetResource *resource = resources.firstObject;
        name = resource ? [Utils filenameForAssetResource:resource] : nil;
    }
    if ([name hasPrefix:@"IMG_"]) {
        name = [self nameFormat:[name substringFromIndex:4] creationDate:asset.creationDate];
    } else if ([asset respondsToSelector:NSSelectorFromString(@"cloudAssetGUID")] && [asset valueForKey:@"cloudAssetGUID"] && [name containsString:[asset valueForKey:@"cloudAssetGUID"]]) {
        //name of image from icloud: E5DBF99D-E62F-4E29-BCF9-EBC253E3A1C8.PNG
        NSRange range = [name rangeOfString:@"." options:NSBackwardsSearch];
        if (range.location != NSNotFound && range.location > 4) {
            name = [self nameFormat:[name substringFromIndex:range.location-4] creationDate:asset.creationDate];
        }
    }
    
    // Normalize file extension to lowercase
    NSString *ext = name.pathExtension;
    if (ext.length > 0) {
        NSString *lowercaseExt = [ext lowercaseString];
        if (![ext isEqualToString:lowercaseExt]) {
            name = [[name stringByDeletingPathExtension] stringByAppendingPathExtension:lowercaseExt];
        }
    }
    return name;
}

+ (NSString *)nameFormat:(NSString *)name creationDate:(NSDate *)date {
    NSMutableDictionary *threadDict = [NSThread currentThread].threadDictionary;
    NSDateFormatter *dateFormatter = threadDict[@"SeafPhotoAsset.nameDateFormatter"];
    if (!dateFormatter) {
        dateFormatter = [[NSDateFormatter alloc] init];
        [dateFormatter setDateFormat:@"yyyyMMdd_HHmmss"];
        threadDict[@"SeafPhotoAsset.nameDateFormatter"] = dateFormatter;
    }
    if (date == nil) {
        date = [NSDate date];
    }
    NSString *dateStr = [dateFormatter stringFromDate:date];
    name = [NSString stringWithFormat:@"IMG_%@_%@", dateStr, name];
    return name;
}

- (NSURL *)assetURL:(PHAsset *)asset {
    NSURL *URL;
    unsigned int count;
    objc_property_t *propertyList = class_copyPropertyList([asset class], &count);
    for (unsigned int i = 0; i < count; i++) {
        const char *propertyName = property_getName(propertyList[i]);
        if ([[NSString stringWithUTF8String:propertyName] isEqualToString:@"ALAssetURL"]) {
            if ([[asset valueForKey:@"ALAssetURL"] isKindOfClass:[NSURL class]]) {//may be not NSURL
                URL = [asset valueForKey:@"ALAssetURL"];
            }
            break;
        }
    }
    free(propertyList);
    return URL;
}

- (NSString *)uploadNameWithLivePhotoEnabled:(BOOL)livePhotoEnabled
                        useJpgForStaticPhoto:(BOOL)useJpg {
    NSString *baseName = [_name stringByDeletingPathExtension];
    NSString *ext = [_name.pathExtension lowercaseString];
    
    // Case 1: Live Photo + Live Photo switch ON → always use .heic (Motion Photo)
    if (_isLivePhoto && livePhotoEnabled) {
        if (![ext isEqualToString:@"heic"]) {
            return [baseName stringByAppendingPathExtension:@"heic"];
        }
        return _name;
    }
    
    // Case 2: Static photo (or Live Photo with switch OFF)
    // JPG switch only applies to HEIC/HEIF images — PNG, GIF, etc. keep their original format
    if (useJpg) {
        if ([ext isEqualToString:@"heic"] || [ext isEqualToString:@"heif"]) {
            return [baseName stringByAppendingPathExtension:@"jpg"];
        }
    }
    // JPG switch OFF or non-HEIC format → keep original
    return _name;
}

- (NSString *)uploadNameWithLivePhotoEnabled:(BOOL)livePhotoEnabled {
    return [self uploadNameWithLivePhotoEnabled:livePhotoEnabled useJpgForStaticPhoto:NO];
}

#pragma mark - Resource Size for Live Photo Detection

- (unsigned long long)photoResourceSize {
    if (!_photoResource) {
        return 0;
    }
    NSNumber *size = [_photoResource valueForKey:@"fileSize"];
    return size ? [size unsignedLongLongValue] : 0;
}

- (unsigned long long)pairedVideoResourceSize {
    if (!_pairedVideoResource) {
        return 0;
    }
    NSNumber *size = [_pairedVideoResource valueForKey:@"fileSize"];
    return size ? [size unsignedLongLongValue] : 0;
}

@end
