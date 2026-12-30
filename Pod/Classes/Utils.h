//
//  Utils.h
//  seafile
//
//  Created by Wang Wei on 10/13/12.
//  Copyright (c) 2012 Seafile Ltd. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
#import <UIKit/UIKit.h>

/// Maximum dimension for image processing.
#define IMAGE_MAX_SIZE 2048

// Forward declare UIViewController to avoid direct import if not already there
@class UIViewController;

// Define a block type for presenting the custom input view
typedef void (^CustomInputViewPresenterBlock)(NSString *title, NSString *placeholder, NSString *initialInput, BOOL secure, UIViewController *presentingController, void (^completionHandler)(NSString *input), void (^cancelHandler)(void));

/**
    Utility class for file and directory management, image processing, JSON encoding/decoding, and user interface alerts in the Seafile app.
 */
@interface Utils : NSObject

/// Set a custom presenter block for the input view.
/// This block will be called by the pod to request the main app to show a custom input UI.
+ (void)setCustomInputViewPresenter:(CustomInputViewPresenterBlock)presenter;

/// Check if a file exists at a given path.
+ (BOOL)fileExistsAtPath:(NSString *)path;

/// Ensure a directory exists at a specified path, creating it if necessary.
+ (BOOL)checkMakeDir:(NSString *)path;

/// Clear all files within a specified directory.
+ (void)clearAllFiles:(NSString *)path;

/// Remove a file at a specified path.
+ (BOOL)removeFile:(NSString *)path;

/// Remove a directory only if it is empty.
+ (void)removeDirIfEmpty:(NSString *)path;

/// Calculate the size of the folder at a given path.
+ (long long)folderSizeAtPath:(NSString*)folderPath;

/// Copy a file from a URL to another URL.
+ (BOOL)copyFile:(NSURL *)from to:(NSURL *)to;

/// Create a hard link from one URL to another.
+ (BOOL)linkFileAtURL:(NSURL *)from to:(NSURL *)to error:(NSError **)error;

/// Create a hard link from one file path to another.
+ (BOOL)linkFileAtPath:(NSString *)from to:(NSString *)to error:(NSError **)error;

/// Write image data with metadata to a specified path.
+ (BOOL)writeDataWithMeta:(NSData *)imageData toPath:(NSString*)filePath;

/// Write a CIImage to a file path.
+ (BOOL)writeCIImage:(CIImage *)ciImage toPath:(NSString*)filePath;

/// Get the size of a file at a specific path.
+ (long long)fileSizeAtPath1:(NSString*)filePath;

/// Attempt to transform encoding of a file content to another file.
+ (BOOL)tryTransformEncoding:(NSString *)outfile fromFile:(NSString *)fromfile;

/// Get string content from a file at a specified path.
+ (NSString *)stringContent:(NSString *)path;

/// Encode an object into JSON data.
+ (NSData *)JSONEncode:(id)obj;

/// Decode JSON data into an object.
+ (id)JSONDecode:(NSData *)data error:(NSError **)error;

/// Encode a dictionary into a JSON string.
+ (NSString *)JSONEncodeDictionary:(NSDictionary *)dict;

/// Check if a filename indicates an image file.
+ (BOOL)isImageFile:(NSString *)name;

/// Explicit .apng extension. Animated .png files still use the PNG thumbnail API.
+ (BOOL)isAPNGFile:(NSString *)name;

/// Check if a filename indicates a video file.
+ (BOOL)isVideoFile:(NSString *)name;

/// Check if a filename indicates a PDF file.
+ (BOOL)isPdfFile:(NSString *)name;

/// Check if a filename indicates an sdoc file.
+ (BOOL)isSdocFile:(NSString *)name;

/// Check if a file extension is that of a video file.
+ (BOOL)isVideoExt:(NSString *)ext;

+ (BOOL)isEpubFile:(NSString *)name;
+ (BOOL)isXmindFile:(NSString *)name;

#pragma mark - Server-thumbnail file types
// What the server can render a thumbnail for: seahub itself handles images
// (incl. psd/psb), svg, pdf and epub covers; thumbnail-server adds video, sdoc
// and xmind. These sets are deliberately wider than isImageFile / isVideoFile,
// which also decide what opens in the photo gallery or the video player.

/// Gallery images except .apng, plus webp/avif/jfif/psd/psb/svg.
/// Do not use for the gallery: avif needs iOS 16 and psd/svg cannot be decoded locally.
+ (BOOL)isServerThumbImageFile:(NSString *)name;
/// Videos thumbnail-server can frame: the isVideoFile set plus webm/ogv, which AVPlayer cannot play.
+ (BOOL)isServerThumbVideoFile:(NSString *)name;
/// Page-like documents the server can thumbnail: pdf and ai, epub covers, sdoc, xmind.
+ (BOOL)isServerThumbDocumentFile:(NSString *)name;
/// Any of the three sets above.
+ (BOOL)isServerThumbFile:(NSString *)name;

/// Calculate the display size of text given specific constraints.
+ (CGSize)textSizeForText:(NSString *)txt font:(UIFont *)font width:(float)width;

/// Display an alert with a title, message, and "Yes" "No" options.
+ (void)alertWithTitle:(NSString *)title message:(NSString*)message yes:(void (^)(void))yes no:(void (^)(void))no from:(UIViewController *)c;

/// Display an alert with a title, message, and dismissal handler.
+ (void)alertWithTitle:(NSString *)title message:(NSString*)message handler:(void (^)(void))handler from:(UIViewController *)c;

/// Display a popup to input text with a title and placeholder.
+ (void)popupInputView:(NSString *)title placeholder:(NSString *)tip inputs:(NSString *)inputs secure:(BOOL)secure handler:(void (^)(NSString *input))handler from:(UIViewController *)c;

/// Generate an alert controller with options.
+ (UIAlertController *)generateAlert:(NSArray *)arr withTitle:(NSString *)title handler:(void (^)(UIAlertAction *action))handler cancelHandler:(void (^)(UIAlertAction *action))cancelHandler preferredStyle:(UIAlertControllerStyle)preferredStyle;

/// Resize an image to fit within a specified square dimension.
+ (UIImage *)reSizeImage:(UIImage *)image toSquare:(float)length;

/// Force-decode a UIImage into a bitmap so the first UIImageView composite
/// does not hitch on the main thread. Safe / preferred to call off-main.
+ (UIImage *)decodedImageWithImage:(UIImage *)image;

/// Load an image from a path, optionally using a cache.
+ (UIImage *)imageFromPath:(NSString *)path withMaxSize:(float)length cachePath:(NSString *)cachePath;

/// Load an image asynchronously.
+ (void)imageFromPath:(NSString *)path withMaxSize:(float)length cachePath:(NSString *)cachePath completion:(void (^)(UIImage *image))completion;

/// Convert a query string to a dictionary of parameters.
+ (NSDictionary *)queryToDict:(NSString *)query;

/// Set an object in a dictionary safely.
+ (void)dict:(NSMutableDictionary *)dict setObject:(id)value forKey:(NSString *)defaultName;

/// Encode a path with components.
+ (NSString *)encodePath:(NSString *)server username:(NSString *)username repo:(NSString *)repoId path:(NSString *)path;

/// Decode a path into its components.
+ (void)decodePath:(NSString *)encodedStr server:(NSString **)server username:(NSString **)username repo:(NSString **)repoId path:(NSString **)path;

/// Generate a default error object.
+ (NSError *)defaultError;

/// Whether AFNetworking rejected the server's response (an HTTP error status or an unexpected content type),
/// either as this error or as an error under its NSUnderlyingErrorKey (an error body that is not valid JSON).
/// The description of such an error is English text built by AFNetworking, e.g. "Request failed: forbidden (403)".
+ (BOOL)isHTTPResponseError:(NSError *)error;

/// Text to show the user for a failed request.
/// For an HTTP error status, returns the localized fallback followed by the status code, e.g. "Failed to rename file (403)";
/// for any other response AFNetworking rejected, returns the fallback; otherwise returns the error's
/// localizedDescription, or the fallback when there is no error or no description.
+ (NSString *)userFacingMessageForError:(NSError *)error fallback:(NSString *)fallback;

/// Convert a file URL and identifier to an ALAsset URL.
+ (NSString *)convertToALAssetUrl:(NSString *)fileURL andIdentifier:(NSString *)identifier;

/// Generate a temporary file path for a given filename.
+ (NSURL *)generateFileTempPath:(NSString *)name;

/// Get the current bundle identifier.
+ (NSString *)currentBundleIdentifier;

/// Create a new filename by appending a sequence number.
+ (NSString *)creatNewFileName:(NSString *)fileName;

/// Check if is new version.
+ (BOOL)needsUpdateCurrentVersion:(NSString *)currentVersion newVersion:(NSString *)newVersion;

//convert dateString to UTC int
+ (int)convertTimeStringToUTC:(NSString *)timeStr;

//Timestamp of the current time
+ (long long)currentTimestampAsLongLong;

//cell detailText color
+ (UIColor *)cellDetailTextTextColor;

// Immediately checks the current network reachability status.
// Returns a dictionary containing the keys:
// - @"isReachable": A BOOL indicating whether the network is reachable.
// - @"isWiFiReachable": A BOOL indicating whether the network is reachable via Wi-Fi.
+ (NSDictionary *)checkNetworkReachability;

//modified from 2.9.34 use uniKey + name
+ (NSString *)uniquePathWithUniKey:(NSString *)uniKey fileName:(NSString *)fileName;

/// Check if the app is running in the main app.
+ (BOOL)isMainApp;

#pragma mark - Photo asset resources

/// Filename of a photo library resource, or nil if it has none.
/// Reads `filename` on iOS 27+, where `originalFilename` is deprecated.
+ (NSString *)filenameForAssetResource:(PHAssetResource *)resource;

#pragma mark - Photo library authorization

/// Current photo library authorization status for read-write access.
+ (PHAuthorizationStatus)photoLibraryAuthorizationStatus;

/// Request read-write access to the photo library.
+ (void)requestPhotoLibraryAuthorization:(void (^)(PHAuthorizationStatus status))handler;

/// Whether the status permits reading the photo library.
/// Limited access counts as usable: the user granted a subset of their photos.
+ (BOOL)isPhotoLibraryAccessible:(PHAuthorizationStatus)status;

/// Present the system limited-library picker so the user can add/remove selected photos.
/// No-op unless the current authorization status is Limited.
+ (void)presentLimitedLibraryPickerFromViewController:(UIViewController *)viewController;

#pragma mark - Thumbnail presentation

/// How a cell presents the image it got for a file.
typedef NS_ENUM(NSInteger, SeafThumbPreviewStyle) {
    SeafThumbPreviewStyleIcon = 0,   ///< File-type icon: small, centered, aspect fit.
    SeafThumbPreviewStyleMedia,      ///< Photo/video thumb: fills the frame, aspect fill, centered crop.
    SeafThumbPreviewStyleDocument,   ///< PDF/sdoc page thumb: fills the frame, aspect fill, cropped from the top.
};

/// Style for the image shown for `fileName`: Document for pdf/sdoc and Media for
/// image/video, but only when `hasThumb` says the image is a real thumbnail and not
/// the type icon. Everything else is Icon.
+ (SeafThumbPreviewStyle)thumbPreviewStyleForFileName:(NSString *)fileName hasThumb:(BOOL)hasThumb;

/// Sets `image` on `imageView` and, for the Document style, limits the layer's
/// contentsRect to the top square of a portrait image so a page thumb shows its
/// header instead of its middle band. Every other style restores the full
/// contentsRect, so route all cell images through here and a reused cell never
/// keeps an earlier crop. The frames this serves are square: the list cell's 35pt
/// image view and the grid cell's 1:1 container.
+ (void)setThumbImage:(UIImage *_Nullable)image onImageView:(UIImageView *_Nonnull)imageView style:(SeafThumbPreviewStyle)style;

@end
