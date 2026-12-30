//
//  Utils.m
//  seafile
//
//  Created by Wang Wei on 10/13/12.
//  Copyright (c) 2012 Seafile Ltd. All rights reserved.
//


#include <ImageIO/ImageIO.h>

#import "Utils.h"
#import "Debug.h"
#import "ExtentedString.h"
#import "SeafConstants.h"
#import <sys/stat.h>
#import <dirent.h>
#import <sys/xattr.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <AFNetworking/AFURLResponseSerialization.h>
#import <UniversalDetector/UniversalDetector.h>

// Static variable to hold the presenter block
static CustomInputViewPresenterBlock _sharedCustomInputPresenter = nil;

@implementation Utils

+ (void)setCustomInputViewPresenter:(CustomInputViewPresenterBlock)presenter {
    if (_sharedCustomInputPresenter != presenter) {
        _sharedCustomInputPresenter = [presenter copy];
    }
}

+ (BOOL)addSkipBackupAttributeToItemAtPath:(NSString *)path
{
    NSURL *url = [NSURL fileURLWithPath:path];
    NSError *error = nil;
    [url setResourceValue:[NSNumber numberWithBool:YES] forKey:NSURLIsExcludedFromBackupKey error:&error];
    return error == nil;
}

+ (BOOL)checkMakeDir:(NSString *)path
{
    NSError *error;
    BOOL isDirectory = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path isDirectory:&isDirectory] || !isDirectory) {
        //Does directory already exist?
        if (!isDirectory) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:&error];
        }
        if (![[NSFileManager defaultManager] createDirectoryAtPath:path
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:&error]) {
            Warning("Failed to create directory %@:%@\n", path, error);
            return NO;
        }
    }
    [Utils addSkipBackupAttributeToItemAtPath:path];
    return YES;
}

+ (void)clearAllFiles:(NSString *)path
{
    NSError *error;
    NSArray *dirContents = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:path error:&error];
    if (!dirContents) {
        Warning("unable to get the contents of directory: %@, error: %@", path, error);
        return;
    }

    for (NSString *entry in dirContents) {
        [[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingPathComponent:entry] error:nil];
    }
}

+ (BOOL)removeFile:(NSString *)path
{
    NSError *error = nil;
    if (![[NSFileManager defaultManager] fileExistsAtPath:path])
        return true;
    BOOL ret = [[NSFileManager defaultManager] removeItemAtPath:path error:&error];
    if (!ret)
        Warning("Failed to remove file %@: %@", path, error);
    return ret;
}

+ (void)removeDirIfEmpty:(NSString *)path
{
    NSError *error;
    NSArray *dirContents = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:path error:&error];
    if (!dirContents) {
        Warning("unable to get the contents of directory: %@, error: %@", path, error);
        return;
    }
    if (dirContents.count == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

+ (BOOL)copyFile:(NSURL *)from to:(NSURL *)to
{
    if (!from || !to) {
        Warning(@"Failed to copy file, from or to URL is nil. From: %@, To: %@", from, to);
        return false;
    }
    NSError *error = nil;
    NSFileManager* fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:to.path]
        || ![[NSFileManager defaultManager] copyItemAtURL:from toURL:to error:&error]) {
        Warning("Failed to copy file from %@ to %@: %@\n", from, to, error);
        return false;
    }
    return true;
}

+ (BOOL)linkFileAtURL:(NSURL *)from to:(NSURL *)to error:(NSError **)error
{
    return [Utils linkFileAtPath:from.path to:to.path error:error];
}

+ (BOOL)linkFileAtPath:(NSString *)from to:(NSString *)to error:(NSError **)error
{
    if (!from || !to || [Utils fileExistsAtPath:to]) return false;
    NSError *err = nil;
    NSFileManager* fm = [NSFileManager defaultManager];
    // file import from Files.app,sometime file size is 0
    if ([fm fileExistsAtPath:to]
        || ![[NSFileManager defaultManager] linkItemAtPath:from toPath:to error:&err]) {
        Warning("Failed to link file from %@ to %@: %@\n", from, to, err);
        if (error) *error = err;
        return false;
    }
    return true;
}

+ (long long)fileSizeAtPath1:(NSString*)filePath
{
    NSFileManager* manager = [NSFileManager defaultManager];
    if ([manager fileExistsAtPath:filePath]){
        NSError *error = nil;
        long long ans = [[manager attributesOfItemAtPath:filePath error:&error] fileSize];
        if (error) {
            Warning("Failed to get file %@ size: %@", filePath, error);
        }
        return ans;
    } else {
        Warning("File %@ does not exist", filePath);
    }
    return 0;
}

+ (long long)fileSizeAtPath2:(NSString*)filePath
{
    struct stat st;
    if(lstat([filePath cStringUsingEncoding:NSUTF8StringEncoding], &st) == 0){
        return st.st_size;
    }
    return 0;
}

+ (long long)folderSizeAtPath1:(NSString*)folderPath
{
    NSFileManager* manager = [NSFileManager defaultManager];
    if (![manager fileExistsAtPath:folderPath]) return 0;
    NSEnumerator *childFilesEnumerator = [[manager subpathsAtPath:folderPath] objectEnumerator];
    NSString* fileName;
    long long folderSize = 0;
    while ((fileName = [childFilesEnumerator nextObject]) != nil){
        NSString* fileAbsolutePath = [folderPath stringByAppendingPathComponent:fileName];
        folderSize += [self fileSizeAtPath1:fileAbsolutePath];
    }
    return folderSize;
}

+ (long long)folderSizeAtPath2:(NSString*)folderPath
{
    NSFileManager* manager = [NSFileManager defaultManager];
    if (![manager fileExistsAtPath:folderPath]) return 0;
    NSEnumerator *childFilesEnumerator = [[manager subpathsAtPath:folderPath] objectEnumerator];
    NSString* fileName;
    long long folderSize = 0;
    while ((fileName = [childFilesEnumerator nextObject]) != nil){
        NSString* fileAbsolutePath = [folderPath stringByAppendingPathComponent:fileName];
        folderSize += [self fileSizeAtPath2:fileAbsolutePath];
    }
    return folderSize;
}

+ (long long)_folderSizeAtPath:(const char*)folderPath
{
    long long folderSize = 0;
    DIR* dir = opendir(folderPath);
    if (dir == NULL) return 0;
    struct dirent* child;
    while ((child = readdir(dir))!=NULL) {
        if (child->d_type == DT_DIR && (
                                        (child->d_name[0] == '.' && child->d_name[1] == 0) ||
                                        (child->d_name[0] == '.' && child->d_name[1] == '.' && child->d_name[2] == 0)
                                        )) continue;

        long folderPathLength = strlen(folderPath);
        char childPath[1024];
        stpcpy(childPath, folderPath);
        if (folderPath[folderPathLength-1] != '/'){
            childPath[folderPathLength] = '/';
            folderPathLength++;
        }
        stpcpy(childPath+folderPathLength, child->d_name);
        childPath[folderPathLength + child->d_namlen] = 0;
        if (child->d_type == DT_DIR){
            folderSize += [self _folderSizeAtPath:childPath];
            struct stat st;
            if(lstat(childPath, &st) == 0) folderSize += st.st_size;
        }else if (child->d_type == DT_REG || child->d_type == DT_LNK){ // file or link
            struct stat st;
            if(lstat(childPath, &st) == 0) folderSize += st.st_size;
        }
    }
    return folderSize;
}

+ (long long)folderSizeAtPath:(NSString*)folderPath
{
    return [self folderSizeAtPath1:folderPath];
}

+ (id)JSONDecode:(NSData *)data error:(NSError **)error
{
    NSString *rawData = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if ([rawData hasPrefix:@"\""] && [rawData hasSuffix:@"\""]) {
        return [rawData substringWithRange:NSMakeRange(1, [rawData length] - 2)];
    }
    id ret = [NSJSONSerialization JSONObjectWithData:data options:0 error:error];
    if (*error)
        Warning("Parse json error:%@, %@\n", *error, [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
    return ret;
}

+ (NSData *)JSONEncode:(id)obj
{
    if (!obj)
        return nil;
    if ([obj isKindOfClass:[NSString class]]) {
        return [(NSString *)obj dataUsingEncoding:NSUTF8StringEncoding];
    }
    NSError *error = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:obj
                                                       options:(NSJSONWritingOptions)0
                                                         error:&error];
    if (!jsonData) {
        Warning("Failed to encode Dictionary, error: %@", error.localizedDescription);
    }
    return jsonData;
}

+ (NSString *)JSONEncodeDictionary:(NSDictionary *)dict
{
    NSError *error;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict
                                                       options:(NSJSONWritingOptions)0
                                                         error:&error];
    if (!jsonData) {
        Warning("Failed to encode Dictionary, error: %@", error.localizedDescription);
        return @"{}";
    } else {
        return [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    }
}

+ (BOOL)tryTransformEncoding:(NSString *)outfile fromFile:(NSString *)fromfile
{
    NSString *content = [Utils stringContent:fromfile];
    if (!content) return NO;
    [content writeToFile:outfile atomically:YES encoding:NSUTF16StringEncoding error:nil];
    return YES;
}

+ (NSString *)stringContent:(NSString *)path
{
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length > 10 * 1024 * 1024) return nil;

    // New logic: First, try UniversalDetector
    CFStringEncoding enc = [UniversalDetector encodingWithData:data];

    // If UniversalDetector succeeds, use its result
    if (enc != kCFStringEncodingInvalidId) {
        NSStringEncoding nsEnc = CFStringConvertEncodingToNSStringEncoding(enc);
        return [[NSString alloc] initWithData:data encoding:nsEnc];
    }

    // Fallback to old logic if UniversalDetector fails
    Debug("UniversalDetector failed, trying old logic for file: %@", path);
    NSString *encodeContent;
    NSStringEncoding usedEncoding;
    encodeContent = [NSString stringWithContentsOfFile:path usedEncoding:&usedEncoding error:nil];
    if (encodeContent) {
        return encodeContent;
    }

    int i = 0;
    NSStringEncoding encodes[] = {
        NSUTF8StringEncoding,
        CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000),
        CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_2312_80),
        CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGBK_95),
        NSUnicodeStringEncoding,
        NSASCIIStringEncoding,
        0,
    };
    while (encodes[i]) {
        encodeContent = [NSString stringWithContentsOfFile:path encoding:encodes[i] error:nil];
         if (encodeContent) {
            Debug("Fallback success with encoding %d, %ld\n", i, (unsigned long)encodes[i]);
            break;
        }
        ++i;
    }
    return encodeContent;
}

+ (BOOL)isImageFile:(NSString *)name
{
    static NSString *imgexts[] = {@"tif", @"tiff", @"jpg", @"jpeg", @"gif", @"png", @"apng", @"bmp", @"ico", @"heic", @"heif", nil};
    NSString *ext = name.pathExtension.lowercaseString;
    return [Utils isExt:ext In:imgexts];
}

+ (BOOL)isVideoFile:(NSString *)name
{
    return [Utils isVideoExt:name.pathExtension.lowercaseString];
}

+ (BOOL)isPdfFile:(NSString *)name
{
    return [name.pathExtension.lowercaseString isEqualToString:@"pdf"];
}

+ (BOOL)isSdocFile:(NSString *)name
{
    return [name.pathExtension.lowercaseString isEqualToString:@"sdoc"];
}

+ (BOOL)isVideoExt:(NSString *)ext
{
    static NSString *videoexts[] = {@"mp4", @"mov", @"m4v", nil};
    return [Utils isExt:ext In:videoexts];
}

+ (BOOL)isEpubFile:(NSString *)name
{
    return [name.pathExtension.lowercaseString isEqualToString:@"epub"];
}

+ (BOOL)isXmindFile:(NSString *)name
{
    return [name.pathExtension.lowercaseString isEqualToString:@"xmind"];
}

#pragma mark - Server-thumbnail file types
// Mirrors thumbnail-server's PREVIEW_FILEEXT (IMAGE/SVG/PDF/EPUB/VIDEO/XMIND/SEADOC)
// and seahub's generate_thumbnail. Explicit .apng files get a local first-frame thumbnail.

+ (BOOL)isAPNGFile:(NSString *)name
{
    return [name.pathExtension.lowercaseString isEqualToString:@"apng"];
}

+ (BOOL)isServerThumbImageFile:(NSString *)name
{
    if ([Utils isImageFile:name]) return ![Utils isAPNGFile:name];
    static NSString *extra[] = {@"webp", @"avif", @"jfif", @"psd", @"psb", @"svg", nil};
    return [Utils isExt:name.pathExtension.lowercaseString In:extra];
}

+ (BOOL)isServerThumbVideoFile:(NSString *)name
{
    if ([Utils isVideoFile:name]) return YES;
    static NSString *extra[] = {@"webm", @"ogv", nil};
    return [Utils isExt:name.pathExtension.lowercaseString In:extra];
}

+ (BOOL)isServerThumbDocumentFile:(NSString *)name
{
    static NSString *exts[] = {@"pdf", @"ai", @"epub", @"sdoc", @"xmind", nil};
    return [Utils isExt:name.pathExtension.lowercaseString In:exts];
}

+ (BOOL)isServerThumbFile:(NSString *)name
{
    return [Utils isServerThumbImageFile:name] || [Utils isServerThumbVideoFile:name] || [Utils isServerThumbDocumentFile:name];
}


+ (BOOL)isExt:(NSString *)ext In:(__strong NSString *[])exts
{
    if (!ext || ext.length == 0)
        return false;

    for (int i = 0; exts[i]; ++i) {
        if ([exts[i] isEqualToString:ext])
            return true;
    }
    return false;
}

+ (BOOL)writeDataWithMeta:(NSData *)imageData toPath:(NSString*)filePath {
    NSDictionary *options = @{(id)kCGImageSourceShouldCache : @(false)};
    // create an imagesourceref
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef) imageData, (__bridge CFDictionaryRef)options);
    
    // this is the type of image (e.g., public.jpeg)
    CFStringRef UTI = CGImageSourceGetType(source);
    
    // create a new data object and write the new image into it
    NSURL *url = [[NSURL alloc] initFileURLWithPath:filePath];
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL((CFURLRef)url, UTI, 1, NULL);
    if (!destination) {
        Debug(@"Error: Could not create image destination");
        CFRelease(source);
        CFRelease(UTI);
        return false;
    }
    
    CFDictionaryRef imageProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    if (imageProperties) {
        //add the image contained in the image source to the destination, overidding the old metadata with our modified metadata
        CGImageDestinationAddImageFromSource(destination, source, 0, imageProperties);
        CFRelease(imageProperties);
    }
    
    BOOL success = NO;
    success = CGImageDestinationFinalize(destination);
    if (!success) {
        Debug(@"Error: Could not create data from image destination");
    }
    CFRelease(destination);
    CFRelease(source);
    CFRelease(UTI);
    return success;
}

+ (BOOL)writeCIImage:(CIImage *)ciImage toPath:(NSString*)filePath {
    NSError *error = nil;
    CIContext *context = [[CIContext alloc] init];
    NSURL *url = [[NSURL alloc] initFileURLWithPath:filePath isDirectory:NO];
    return [context writeJPEGRepresentationOfImage:ciImage toURL:url colorSpace:ciImage.colorSpace options:@{(CIImageRepresentationOption)kCGImageDestinationLossyCompressionQuality : @(0.8)} error:&error];
}

+ (BOOL)fileExistsAtPath:(NSString *)path
{
    return [[NSFileManager defaultManager] fileExistsAtPath:path];
}

+ (CGSize)textSizeForText:(NSString *)txt font:(UIFont *)font width:(float)width
{
    CGFloat maxWidth = width;
    CGFloat maxHeight = 1000;

    CGRect stringRect = [txt boundingRectWithSize:CGSizeMake(maxWidth, maxHeight)
                                          options:NSStringDrawingUsesLineFragmentOrigin
                                       attributes:@{ NSFontAttributeName : font }
                                          context:nil];

    CGSize stringSize = CGRectIntegral(stringRect).size;

    return CGSizeMake(roundf(stringSize.width), roundf(stringSize.height));
}

+ (void)alertWithTitle:(NSString *)title message:(NSString*)message yes:(void (^)(void))yes no:(void (^)(void))no from:(UIViewController *)c
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *yesAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"YES", @"Seafile") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        if (yes) yes();
    }];
    UIAlertAction *noAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"NO", @"Seafile") style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        if (no) no();
    }];

    [alert addAction:noAction];
    [alert addAction:yesAction];
    dispatch_async(dispatch_get_main_queue(), ^{
        [c presentViewController:alert animated:true completion:nil];
    });
}

+ (void)alertWithTitle:(NSString *)title message:(NSString*)message handler:(void (^)(void))handler from:(UIViewController *)c
{
    // 1. Declare and initialize UIAlertController
    UIAlertController *alertController = [UIAlertController alertControllerWithTitle:title
                                                                             message:message
                                                                      preferredStyle:UIAlertControllerStyleAlert];

    // 2. Declare and initialize UIAlertAction
    UIAlertAction *okAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"OK", @"Seafile")
                                                       style:UIAlertActionStyleDefault // Use Default for an OK button
                                                     handler:^(UIAlertAction *action) {
        if (handler) {
            handler();
        }
    }];

    // 3. Add action to the controller
    [alertController addAction:okAction];

    // 4. Present the controller
    dispatch_async(dispatch_get_main_queue(), ^{
        if (c) {
            [c presentViewController:alertController animated:YES completion:nil];
        } else {
            Debug(@"[Utils] Error: Presenting view controller (from:) is nil in alertWithTitle. Cannot display alert.");
            // If the handler should be called even if presentation fails, you might call it here:
            // if (handler) { handler(); }
        }
    });
}

+ (void)popupInputView:(NSString *)title placeholder:(NSString *)tip inputs:(NSString *)inputs secure:(BOOL)secure handler:(void (^)(NSString *input))handler from:(UIViewController *)c
{
    if (_sharedCustomInputPresenter) {
        // Call the presenter block provided by the main application
        _sharedCustomInputPresenter(title, tip, inputs, secure, c, handler, nil);
    } else {
        // Fallback to system alert if no presenter is set
        Debug(@"[Utils] Warning: CustomInputViewPresenter not set. Using system default input alert.");
        
        UIAlertController *alertController = [UIAlertController alertControllerWithTitle:title
                                                                                   message:nil // System alerts with text fields usually don't have a separate message body
                                                                            preferredStyle:UIAlertControllerStyleAlert];

        [alertController addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
            textField.placeholder = tip;
            textField.text = inputs;
            textField.secureTextEntry = secure;
        }];

        UIAlertAction *okAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"OK", @"Default OK action")
                                                           style:UIAlertActionStyleDefault
                                                         handler:^(UIAlertAction * _Nonnull action) {
                                                             UITextField *textField = alertController.textFields.firstObject;
                                                             if (handler) {
                                                                 handler(textField.text);
                                                             }
                                                         }];

        UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", @"Default Cancel action")
                                                               style:UIAlertActionStyleCancel
                                                             handler:^(UIAlertAction * _Nonnull action) {
                                                                 if (handler) {
                                                                     handler(nil); // Indicate cancellation
                                                                 }
                                                             }];
        
        [alertController addAction:cancelAction]; // Typically Cancel is on the left (or standard system position)
        [alertController addAction:okAction];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (c) {
                [c presentViewController:alertController animated:YES completion:nil];
            } else {
                Debug(@"[Utils] Error: Presenting view controller (from:) is nil for system default input alert. Cannot display.");
                if (handler) {
                    handler(nil); // Indicate failure to present
                }
            }
        });
    }
}

+ (UIAlertController *)generateAlert:(NSArray *)arr withTitle:(NSString *)title handler:(void (^ __nullable)(UIAlertAction *action))handler cancelHandler:(void (^ __nullable)(UIAlertAction *action))cancelHandler preferredStyle:(UIAlertControllerStyle)preferredStyle
{
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:preferredStyle];
    for (NSString *name in arr) {
        UIAlertAction *action = [UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault handler:handler];
        [alert addAction:action];
    }
    if (!IsIpad() || cancelHandler){
        UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:STR_CANCEL style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
            if (cancelHandler) cancelHandler(action);
        }];
        [alert addAction:cancelAction];
    }
    return alert;
}

+ (UIImage *)reSizeImage:(UIImage *)image toSquare:(float)length
{
    @autoreleasepool {
        NSData *imgData = UIImageJPEGRepresentation(image, 1);
        CGImageSourceRef imageSource = CGImageSourceCreateWithData((CFDataRef)imgData, NULL);
        if (!imageSource)
            return nil;

        CFDictionaryRef options = (__bridge CFDictionaryRef)[NSDictionary dictionaryWithObjectsAndKeys:
                                                     (id)kCFBooleanTrue, (id)kCGImageSourceCreateThumbnailWithTransform,
                                                     (id)kCFBooleanTrue, (id)kCGImageSourceCreateThumbnailFromImageIfAbsent,
                                                    (id)[NSNumber numberWithFloat:length], (id)kCGImageSourceThumbnailMaxPixelSize,
                                                     nil];
        CGImageRef imgRef = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options);

        UIImage *reSizeImage = [UIImage imageWithCGImage:imgRef];
         
        CGImageRelease(imgRef);
        CFRelease(imageSource);
        return reSizeImage;
    }
}

+ (NSDictionary *)queryToDict:(NSString *)query
{
    NSArray *components = [query componentsSeparatedByString:@"&"];
    NSMutableDictionary *parameters = [[NSMutableDictionary alloc] init];
    for (NSString *component in components) {
        NSArray *subcomponents = [component componentsSeparatedByString:@"="];
        [parameters setObject:[[subcomponents objectAtIndex:1] stringByRemovingPercentEncoding]
                       forKey:[[subcomponents objectAtIndex:0] stringByRemovingPercentEncoding]];
    }
    return parameters;
}

+ (void)dict:(NSMutableDictionary *)dict setObject:(id)value forKey:(NSString *)defaultName
{
    if (!defaultName || !dict)
        return;
    @synchronized(dict) {
        if (!value)
            [dict removeObjectForKey:defaultName];
        else
            [dict setObject:value forKey:defaultName];
    }
}

+ (void)imageFromPath:(NSString *)path withMaxSize:(float)length cachePath:(NSString *)cachePath completion:(void (^)(UIImage *image))completion {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        UIImage *image = nil;
        if ([[NSFileManager defaultManager] fileExistsAtPath:cachePath]) {
            // Cache hit: `imageWithContentsOfFile:` returns a UIImage whose
            // CGImage is still JPEG-encoded — UIKit defers the decode to the
            // first composit on the main thread. For the photo gallery this
            // shows up as a hitch the first frame an adjacent (±1) image
            // slides into the viewport during a zoom-handoff page-turn.
            // Force the decode here on the background queue so the bitmap
            // returned to the caller can be set straight onto a UIImageView
            // without a main-thread surprise.
            image = [UIImage imageWithContentsOfFile:cachePath];
            image = [Utils decodedImageWithImage:image];
            completion(image);
            return;
        }

        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            // Use Image I/O framework to decode the image
            CGImageSourceRef source = CGImageSourceCreateWithData((CFDataRef)data, NULL);
            if (source) {
                CGSize maxSize = CGSizeMake(length, length);
                NSDictionary *thumbnailOptions = @{
                    (NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                    (NSString *)kCGImageSourceThumbnailMaxPixelSize: @(MAX(maxSize.width, maxSize.height)),
                    (NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES
                };
                // Create a thumbnail of the image with the given options
                CGImageRef cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, (CFDictionaryRef)thumbnailOptions);
                if (cgImage) {
                    image = [UIImage imageWithCGImage:cgImage];
                    CGImageRelease(cgImage);
                }
                CFRelease(source);
            }
            
            // Decode the image
            image = [Utils decodedImageWithImage:image];

            // Save the processed image to the cache path
            if (image) {
                NSData *imageData = UIImageJPEGRepresentation(image, 1.0);
                [imageData writeToFile:cachePath atomically:YES];
            }
            completion(image);
        } else {
            // If neither cache nor original image exists, return nil
            completion(nil);
        }
    });
}

+ (UIImage *)imageFromPath:(NSString *)path withMaxSize:(float)length cachePath:(NSString *)cachePath {
    const int MAX_SIZE = length;
    if ([[NSFileManager defaultManager] fileExistsAtPath:cachePath]) {
        return [UIImage imageWithContentsOfFile:cachePath];
    }

    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
        UIImage *image = [UIImage imageWithContentsOfFile:path];
        NSString *imageUTType = (__bridge NSString *)CGImageGetUTType(image.CGImage);
        if ([imageUTType isEqualToString:@"public.heic"]) {
            NSData *imageData = [NSData dataWithContentsOfFile:path];
            [imageData writeToFile:cachePath atomically:YES];
            return image;
        }
        UIImage *resizedImage = image;
        if (image.size.width > MAX_SIZE || image.size.height > MAX_SIZE) {
            resizedImage = [Utils reSizeImage:image toSquare:MAX_SIZE];
        }
        UIImage *decodedImage = [Utils decodedImageWithImage:resizedImage];

        // Save the decoded image to cache asynchronously
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
            NSData *imageData = UIImageJPEGRepresentation(decodedImage, 1.0);
            [imageData writeToFile:cachePath atomically:YES];
        });

        return decodedImage;
    }
    return nil;
}

+ (UIImage *)decodedImageWithImage:(UIImage *)image {
    if (!image) {
        return nil;
    }
    CGImageRef imageRef = image.CGImage;
    CGSize size = CGSizeMake(CGImageGetWidth(imageRef), CGImageGetHeight(imageRef));

    CGContextRef context = CGBitmapContextCreate(NULL,
                                                 size.width,
                                                 size.height,
                                                 CGImageGetBitsPerComponent(imageRef),
                                                 0,
                                                 CGImageGetColorSpace(imageRef),
                                                 CGImageGetBitmapInfo(imageRef));
    if (!context) {
        return image;
    }

    CGContextDrawImage(context, CGRectMake(0, 0, size.width, size.height), imageRef);
    CGImageRef decompressedImageRef = CGBitmapContextCreateImage(context);
    // The bitmap holds raw pixels, so carry over scale and orientation; dropping
    // them would resize and rotate images that carry EXIF orientation.
    UIImage *decompressedImage = [UIImage imageWithCGImage:decompressedImageRef
                                                     scale:image.scale
                                               orientation:image.imageOrientation];

    CGContextRelease(context);
    CGImageRelease(decompressedImageRef);

    return decompressedImage;
}

+ (NSString *)encodePath:(NSString *)server username:(NSString *)username repo:(NSString *)repoId path:(NSString *)path
{
    NSMutableCharacterSet *allowedSet = [NSMutableCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLKMNOPQRSTUVWXYZ0123456789"];
    [allowedSet addCharactersInString:@"@.- "];
    NSMutableString *ms = [NSMutableString new];
    if (server) {
        [ms appendFormat:@"%@_%@", [server stringByAddingPercentEncodingWithAllowedCharacters:allowedSet], [username stringByAddingPercentEncodingWithAllowedCharacters:allowedSet]];
    }
    if (repoId) {
        [ms appendFormat:@"_%@", [repoId stringByAddingPercentEncodingWithAllowedCharacters:allowedSet]];
    }
    if (path) {
        [ms appendFormat:@"_%@", [path stringByAddingPercentEncodingWithAllowedCharacters:allowedSet]];
    }

    return ms;
}


+ (void)decodePath:(NSString *)encodedStr server:(NSString **)server username:(NSString **)username repo:(NSString **)repoId path:(NSString **)path
{
    NSArray *arr = [encodedStr componentsSeparatedByString:@"_"];
    *server = nil;
    *username = nil;
    *repoId = nil;
    *path = nil;

    if (arr.count >= 2) {
        *server = [[arr objectAtIndex:0] stringByRemovingPercentEncoding];
        *username = [[arr objectAtIndex:1] stringByRemovingPercentEncoding];
    }
    if (arr.count >= 3) {
        *repoId = [[arr objectAtIndex:2] stringByRemovingPercentEncoding];
    }
    if (arr.count >= 4) {
        *path = [[arr objectAtIndex:3] stringByRemovingPercentEncoding];
    }
}

+ (NSError *)defaultError
{
    NSDictionary *userInfo = @{
                               NSLocalizedDescriptionKey: NSLocalizedString(@"Operation was unsuccessful.", nil),
                               NSLocalizedFailureReasonErrorKey: NSLocalizedString(@"The operation failed.", nil),
                               };
    NSError *error = [NSError errorWithDomain:@"Seafile" code:-1 userInfo:userInfo];
    return error;
}

// AFJSONResponseSerializer reports an error body that is not valid JSON (e.g. a text/plain 403)
// as the JSON parsing error, with AFNetworking's HTTP error under NSUnderlyingErrorKey.
static NSError *SeafHTTPResponseError(NSError *error)
{
    while (error) {
        if ([error.domain isEqualToString:AFURLResponseSerializationErrorDomain]) return error;
        id underlying = error.userInfo[NSUnderlyingErrorKey];
        error = [underlying isKindOfClass:[NSError class]] ? underlying : nil;
    }
    return nil;
}

+ (BOOL)isHTTPResponseError:(NSError *)error
{
    return SeafHTTPResponseError(error) != nil;
}

+ (NSString *)userFacingMessageForError:(NSError *)error fallback:(NSString *)fallback
{
    if (!error) return fallback;
    NSError *httpError = SeafHTTPResponseError(error);
    if (httpError) {
        // AFNetworking's description is English in every language, so show the caller's
        // localized message instead, keeping the status code for support.
        NSHTTPURLResponse *response = httpError.userInfo[AFNetworkingOperationFailingURLResponseErrorKey];
        if ([response isKindOfClass:[NSHTTPURLResponse class]] && (response.statusCode < 200 || response.statusCode >= 300)) {
            return [NSString stringWithFormat:NSLocalizedString(@"%1$@ (%2$ld)", @"Seafile"), fallback, (long)response.statusCode];
        }
        return fallback;
    }
    return error.localizedDescription.length > 0 ? error.localizedDescription : fallback;
}

+ (NSString *)convertToALAssetUrl:(NSString *)fileURL andIdentifier:(NSString *)identifier {
    NSString *name = [identifier componentsSeparatedByString:@"/"].firstObject;
    NSString *ext = fileURL.pathExtension.uppercaseString;
    
    if (name && ext) {
        return [NSString stringWithFormat:@"assets-library://asset/asset.%@?id=%@&ext=%@", ext, name, ext];
    } else {
        return nil;
    }
}

+ (NSURL *)generateFileTempPath:(NSString *)name {
    // URLPathAllowedCharacterSet keeps `/`, which would turn a filename into nested directories.
    NSMutableCharacterSet *allowed = [[NSCharacterSet URLPathAllowedCharacterSet] mutableCopy];
    [allowed removeCharactersInString:@"/"];
    NSString *escapedName = [name stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: name;
    NSString *tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:escapedName];
    NSURL *tempURL = [NSURL fileURLWithPath:tempPath isDirectory:NO];
    if ([[NSFileManager defaultManager] fileExistsAtPath:tempPath]) {
        NSError *error;
        [[NSFileManager defaultManager] removeItemAtPath:tempPath error:&error];
        if (error) {
            Warning("Failed to generate temp url, error: %@", error);
        }
    }
    return tempURL;
}

+ (NSString *)currentBundleIdentifier {
    return [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleIdentifier"];
}

+ (NSString *)creatNewFileName:(NSString *)fileName {
    NSString *name = fileName.stringByDeletingPathExtension;
    NSString *ext = fileName.pathExtension;
    
    if (name.length<3) {
        if (ext.length == 0) {
            fileName = [NSString stringWithFormat:@"%@(1)", name];
        } else {
            fileName = [NSString stringWithFormat:@"%@(1).%@", name, ext];
        }
    } else {
        NSInteger len = name.length;
        NSString *numStr = [name substringWithRange:NSMakeRange(len-2, 1)];
        NSInteger num = [numStr integerValue];
        NSString *par = [name substringWithRange:NSMakeRange(len-3, 1)];
        if ([par isEqualToString:@"("] && num > 0) {
            num+=1;
            name = [name substringToIndex:len-3];
            if (ext.length == 0) {
                fileName = [NSString stringWithFormat:@"%@(%ld)", name, (long)num];
            } else {
                fileName = [NSString stringWithFormat:@"%@(%ld).%@", name, (long)num,ext];
            }
        } else {
            if (ext.length == 0) {
                fileName = [NSString stringWithFormat:@"%@(1)", name];
            } else {
                fileName = [NSString stringWithFormat:@"%@(1).%@", name, ext];
            }
        }
    }
    return fileName;
}

+ (BOOL)needsUpdateCurrentVersion:(NSString *)currentVersion newVersion:(NSString *)newVersion {
    NSArray *currentVersionComponents = [currentVersion componentsSeparatedByString:@"."];
    NSArray *newVersionComponents = [newVersion componentsSeparatedByString:@"."];
    
    // Calculate the minimum count of components to compare
    NSUInteger count = MIN([currentVersionComponents count], [newVersionComponents count]);
    
    for (NSUInteger i = 0; i < count; i++) {
        NSInteger currentVersionNumber = [currentVersionComponents[i] integerValue];
        NSInteger newVersionNumber = [newVersionComponents[i] integerValue];
        
        if (newVersionNumber > currentVersionNumber) {
            return YES;  // New version is greater, update is needed
        } else if (newVersionNumber < currentVersionNumber) {
            return NO;   // Current version is greater, no update needed
        }
    }
    
    // If all compared components are equal, check if new version has more components
    if ([newVersionComponents count] > [currentVersionComponents count]) {
        return YES;  // New version might have additional non-zero components
    }
    // If all components are equal or new version is shorter or the same, no update is needed
    return NO;
}

//convert dateString to UTC int
+ (int)convertTimeStringToUTC:(NSString *)timeStr {
    // init NSDateFormatter
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    [formatter setDateFormat:@"yyyy-MM-dd'T'HH:mm:ssXXXXX"];
    [formatter setTimeZone:[NSTimeZone timeZoneWithAbbreviation:@"UTC"]];

    // convert to NSDate
    NSDate *date = [formatter dateFromString:timeStr];
    
    // check if get date successed
    if (date) {
        // get Unix Timestamp from NSDate
        NSTimeInterval timestamp = [date timeIntervalSince1970];

        int intTimestamp = (int)timestamp;

        return intTimestamp;
    } else {
        //failed
        Debug(@"Failed to parse date string. Please check the format.");
        return 0;
    }
}

//Timestamp of the current time
+ (long long)currentTimestampAsLongLong {
    NSTimeInterval timeStamp;
    
    timeStamp = [[NSDate now] timeIntervalSince1970];
    
    long long timeStampLongLong = (long long)timeStamp;
    
    return timeStampLongLong;
}

+ (UIColor *)cellDetailTextTextColor {
    return [UIColor secondaryLabelColor];
}

+ (NSDictionary *)checkNetworkReachability {
    SCNetworkReachabilityFlags flags;
    SCNetworkReachabilityRef reachability = SCNetworkReachabilityCreateWithName(NULL, "www.apple.com");
    BOOL isReachable = NO;
    BOOL isWiFiReachable = NO;

    if (SCNetworkReachabilityGetFlags(reachability, &flags)) {
        isReachable = (flags & kSCNetworkReachabilityFlagsReachable) != 0 &&
                      (flags & kSCNetworkReachabilityFlagsConnectionRequired) == 0;
        
        BOOL isWWAN = (flags & kSCNetworkReachabilityFlagsIsWWAN) != 0;
        isWiFiReachable = isReachable && !isWWAN;
    }
    if (reachability) {
        CFRelease(reachability);
    }

    return @{
        @"isReachable": @(isReachable),
        @"isWiFiReachable": @(isWiFiReachable)
    };
}

+ (NSString *)uniquePathWithUniKey:(NSString *)uniKey fileName:(NSString *)fileName {
    if (!uniKey || !fileName) {
        NSLog(@"Error: Path or email is nil");
        return nil;
    }
    
    // If uniKey does not end with "
    if (![uniKey hasSuffix:@"/"]) {
        uniKey = [uniKey stringByAppendingString:@"/"];
    }
    
    return [NSString stringWithFormat:@"%@%@", uniKey, fileName];
}

+ (BOOL)isMainApp {
    NSString *bundleId = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleIdentifier"];
    return [bundleId isEqualToString:APP_ID];
}

#pragma mark - Photo library authorization

+ (NSString *)filenameForAssetResource:(PHAssetResource *)resource
{
    if (@available(iOS 27.0, *)) {
        return resource.filename;
    }
    return resource.originalFilename;
}

+ (PHAuthorizationStatus)photoLibraryAuthorizationStatus
{
    return [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
}

+ (void)requestPhotoLibraryAuthorization:(void (^)(PHAuthorizationStatus status))handler
{
    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite
                                               handler:^(PHAuthorizationStatus status) {
        if (handler) handler(status);
    }];
}

+ (BOOL)isPhotoLibraryAccessible:(PHAuthorizationStatus)status
{
    return status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited;
}

+ (void)presentLimitedLibraryPickerFromViewController:(UIViewController *)viewController
{
    if (!viewController) {
        return;
    }
    if ([self photoLibraryAuthorizationStatus] != PHAuthorizationStatusLimited) {
        return;
    }
    [[PHPhotoLibrary sharedPhotoLibrary] presentLimitedLibraryPickerFromViewController:viewController];
}

#pragma mark - Thumbnail presentation

+ (SeafThumbPreviewStyle)thumbPreviewStyleForFileName:(NSString *)fileName hasThumb:(BOOL)hasThumb
{
    if (!hasThumb) return SeafThumbPreviewStyleIcon;
    // xmind thumbs are landscape mind-map images, not pages.
    if ([Utils isXmindFile:fileName]) return SeafThumbPreviewStyleMedia;
    if ([Utils isServerThumbDocumentFile:fileName]) return SeafThumbPreviewStyleDocument;
    if ([Utils isImageFile:fileName] || [Utils isServerThumbImageFile:fileName] || [Utils isServerThumbVideoFile:fileName]) return SeafThumbPreviewStyleMedia;
    return SeafThumbPreviewStyleIcon;
}

+ (void)setThumbImage:(UIImage *)image onImageView:(UIImageView *)imageView style:(SeafThumbPreviewStyle)style
{
    imageView.image = image;
    CGRect contentsRect = CGRectMake(0, 0, 1, 1);
    if (style == SeafThumbPreviewStyleDocument && image) {
        CGSize size = image.size;
        if (size.height > size.width && size.width > 0) {
            // Keep the top square of the page; aspect fill then shows exactly that
            // square, so the title area survives instead of a slice from the middle.
            contentsRect.size.height = size.width / size.height;
        }
    }
    if (!CGRectEqualToRect(imageView.layer.contentsRect, contentsRect)) {
        imageView.layer.contentsRect = contentsRect;
    }
}

@end
