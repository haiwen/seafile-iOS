//
//  SeafFile.h
//  seafile
//
//  Created by Wang Wei on 10/11/12.
//  Copyright (c) 2012 Seafile Ltd. All rights reserved.
//

#import <QuickLook/QuickLook.h>
#import "SeafConnection.h"
#import "SeafUploadFile.h"
#import "SeafBase.h"
#import "Utils.h"
#import "SeafFileModel.h"
#import "SeafFileStatus.h"
#import "SeafCacheManager.h"
#import "SeafFilePreviewHandler.h"


// Local upload previews only (SeafUploadFile), scaled by the screen scale.
#define THUMB_SIZE 256

// Pixel size of every server-fetched or locally generated file thumbnail, and the
// suffix of its on-disk cache name (see SeafCacheManager+Thumb). One size serves
// both list and grid cells: thumbnail-server only serves 256/512/1024 and
// generates each size separately, which for video/sdoc means another ffmpeg or
// browser run. 256 is the web list size, so it usually already exists on the
// server. 512 looked better in the grid (165-220pt cells) but forced a full
// regeneration of every folder, and 20 concurrent requests overran
// thumbnail-server's 12-slot queue; revisit once the client paces requests.
// Must stay one of 256/512/1024. Changing it retires every cached thumb, by design.
#define SEAF_THUMB_PIXEL_SIZE 256

@class SeafFile;
@class SeafThumb;
/**
 * Completion block for download operations.
 * @param file The file being downloaded.
 * @param error Error information if the download failed, otherwise nil.
 */
typedef void (^SeafDownloadCompletionBlock)(SeafFile* _Nonnull file, NSError * _Nullable error);

/**
 * Completion block for thumbnail download operations.
 * @param ret Indicates whether the thumbnail was successfully downloaded.
 */
typedef void (^SeafThumbCompleteBlock)(BOOL ret);

/**
 * Delegate protocol to handle file upload updates.
 */
@protocol SeafFileUpdateDelegate <NSObject>
- (void)updateProgress:(nonnull SeafFile * )file progress:(float)progress;
- (void)updateComplete:(nonnull SeafFile * )file result:(BOOL)res;

@end

/**
 * Represents a file in Seafile.
 */
@interface SeafFile : SeafBase<QLPreviewItem, SeafPreView, SeafUploadDelegate, SeafTask>

/**
 * Initializes a new SeafFile with the specified parameters.
 * @param aConnection The SeafConnection instance associated with this file.
 * @param anId The object identifier.
 * @param aRepoId Repository identifier where the file is stored.
 * @param aName Name of the file.
 * @param aPath Path to the file in the repository.
 * @param mtime Last modification time.
 * @param size Size of the file in bytes.
 * @return An instance of SeafFile.
 */
- (nonnull id)initWithConnection:(nonnull SeafConnection *)aConnection
                     oid:(nullable NSString *)anId
                  repoId:(nonnull NSString *)aRepoId
                    name:(nonnull NSString *)aName
                    path:(nonnull NSString *)aPath
                   mtime:(long long)mtime
                    size:(unsigned long long)size;

- (instancetype _Nullable )initWithModel:(SeafFileModel *_Nullable)model 
                              connection:(SeafConnection *_Nullable)connection;

@property (strong, nonatomic, nullable) NSString *mpath;// For modified files
@property (readonly, nullable) NSString *detailText;///< A string providing detailed information about the file.
@property (nonatomic, assign) long long filesize;      ///< File size in bytes
@property (nonatomic, assign) long long mtime;         ///< Modification time
@property (nonatomic, copy) NSString * _Nullable shareLink;       ///< Share link of the file
@property (strong, nullable) id <SeafFileUpdateDelegate> udelegate;///< The delegate for upload updates.
@property (nonatomic, readonly, getter=isUploaded) BOOL uploaded;///< Whether the file is uploaded.
@property (nonatomic, readonly, getter=isUploading) BOOL uploading;///< Whether the file is currently uploading.
/// Thumbnail source reported by the server (`encoded_thumbnail_src` from the
/// directory listing or the starred list). nil: unknown, the entry was not built
/// from such a listing. "": the server listed no thumbnail for this file.
/// Non-empty: a server-side thumbnail path. Used only as a capability signal for
/// video/sdoc (see SeafCacheManager+Thumb), never as the request URL.
@property (copy, nonatomic) NSString * _Nullable thumbnailURLStr;
@property (strong, nonatomic) SeafUploadFile * _Nullable ufile;
/// Stable id for the next upload of this file (resumable uploads), e.g. the Files app item identifier.
/// Whoever sets it drops the upload's resumable receipt itself once it has recorded the
/// result (-[SeafResumableUploadStore acknowledgeTaskId:]); the upload keeps it on success.
@property (copy, nonatomic, nullable) NSString *uploadTaskId;
@property (assign, nonatomic) BOOL isDownloading;// Checks if the file is currently being downloaded.
@property (assign, nonatomic) BOOL downloaded;// Checks if the file is downloaded.
@property (strong, atomic) SeafThumb * _Nullable thumbTaskForQueue;

@property (strong, nonatomic) NSURL * _Nullable preViewURL;
@property (strong, nonatomic) NSURL * _Nullable exportURL;

@property (nonatomic, strong) SeafFileModel * _Nullable model;
@property (nonatomic, weak) id<SeafFileDelegate> delegate;

// Dependency injection
@property (nonatomic, strong) SeafFilePreviewHandler * _Nullable previewHandler;

@property (nonatomic) NSInteger retryCount;
@property (nonatomic) BOOL retryable;

/**
 * Checks if the file is an image file.
 * @return YES if the file is an image, otherwise NO.
 */
- (BOOL)isImageFile;

/**
 * Checks if the file is a video file.
 * @return YES if the file is a video, otherwise NO.
 */
- (BOOL)isVideoFile;

/**
 * Checks if the file is a PDF file.
 * @return YES if the file is a PDF, otherwise NO.
 */
- (BOOL)isPdfFile;

/**
 * Checks if the file is an sdoc file.
 * @return YES if the file is an sdoc, otherwise NO.
 */
- (BOOL)isSdocFile;

/**
 * Checks if the file is starred.
 * @return YES if the file is starred, otherwise NO.
 */
- (BOOL)isStarred;

/**
 * Deletes the local cache of the file.
 */
- (void)deleteCache;

/**
 * Initiates an update of the file with a delegate.
 * @param dg The delegate to handle file update events.
 */
- (void)update:(nullable id<SeafFileUpdateDelegate>)dg;

/**
 * Converts file data to a dictionary.
 * @return NSDictionary containing file information.
 */
- (nonnull NSDictionary *)toDict;

/**
 * Returns the cache path of the file.
 * @return The local cache path.
 */
- (nullable NSString *)cachePath;

/**
 * Sets a completion block to be executed when thumbnail download finishes.
 * @param block The completion block.
 */
- (void)setThumbCompleteBlock:(nullable SeafThumbCompleteBlock)block;

/**
 * Sets a completion block to be executed when file download is complete.
 * @param block The completion block.
 */
- (void)setFileDownloadedBlock:(nullable SeafDownloadCompletionBlock)block;

/**
 * Sets a completion block to be executed when file upload is complete.
 * @param block The completion block.
 */
- (void)setFileUploadedBlock:(nullable SeafUploadCompletionBlock)block;


/**
 * Cancels the thumb which has not completed downloading.
 */
- (void)cancelNotDisplayThumb;

/**
 * Uploads the file from a specified URL.
 * @param url The URL of the file to upload.
 * @return YES if the upload was initiated successfully, otherwise NO.
 */
- (BOOL)uploadFromFile:(NSURL *_Nonnull)url;

/**
 * Saves the modified version of a file from a temporary preview URL to the local cache.
 * @param url The URL of the modified file.
 * @return YES if the file was successfully saved to the local cache, otherwise NO.
 */
- (BOOL)saveEditedPreviewFile:(NSURL *_Nullable)url;

/**
 * Uploads the edited copy saved by -saveEditedPreviewFile: back to the server.
 */
- (void)autoupload;

/**
 * Gets the path for the thumbnail of the file.
 * @param objId The object identifier for which the thumbnail is requested.
 * @return The path to the thumbnail.
 */
- (NSString *_Nullable)thumbPath:(NSString *_Nullable)objId;

- (NSString *_Nullable)starredDetailText;

- (void)getImageWithCompletion:(void (^_Nullable)(UIImage * _Nullable image))completion;

- (void)downloadProgress:(float)progress;

- (void)finishDownload:(NSString *_Nullable)ooid;

- (void)failedDownload:(NSError *_Nullable)error;

/// For callers that own no queue slot: notifies delegates without touching
/// `thumbTaskForQueue`. Anything enqueued through the thumb queue must use
/// `finishDownloadThumb:forTask:` so its slot is released.
- (void)finishDownloadThumb:(BOOL)success;

/// `task` identifies the thumb task reporting completion. Only the task that is
/// still the file's current one is allowed to clear `thumbTaskForQueue`, so a
/// completion racing with cancel + re-enqueue cannot drop the newer task.
/// Pass nil only for paths that complete without going through the thumb queue.
- (void)finishDownloadThumb:(BOOL)success forTask:(SeafThumb *_Nullable)task;

// Public interfaces
- (void)unload;
- (BOOL)hasCache;
- (void)clearCache;

// Download related
- (void)cancelDownload;

// Upload related
- (void)uploadWithPath:(NSString *_Nullable)path
            completion:(void(^_Nullable)(BOOL success, NSError * _Nullable error))completion;
- (void)cancelUpload;

// Preview related
- (NSURL * _Nullable)previewURL;
- (NSURL * _Nullable)exportURL;

- (BOOL)isWebOpenFile;
- (NSString *_Nullable)getWebViewURLString;

- (BOOL)waitUpload;

@end
