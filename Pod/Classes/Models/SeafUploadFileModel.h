#import "SeafBaseModel.h"
#import <Photos/Photos.h>

@interface SeafUploadFileModel : SeafBaseModel

// Upload status related
@property (nonatomic) BOOL uploading;
@property (nonatomic) BOOL uploaded;
@property (nonatomic) BOOL overwrite;
@property (nonatomic) long long lastFinishTimestamp;
@property (nonatomic) BOOL retryable;
@property (nonatomic) NSInteger retryCount;

// File attributes
@property (nonatomic, copy) NSString *lpath;      // Local path
@property (nonatomic) long long filesize;
@property (nonatomic) BOOL uploadFileAutoSync;
@property (nonatomic) BOOL starred;
@property (nonatomic) BOOL shouldShowUploadFailure;

// Resource related
@property (nonatomic, strong) PHAsset *asset;
@property (nonatomic, strong) NSURL *assetURL;
@property (nonatomic, copy) NSString *assetIdentifier;

// Live Photo / Motion Photo support
@property (nonatomic, assign) BOOL isLivePhoto;

// Expected filename for post-upload rename.
@property (nonatomic, copy) NSString *expectedFilename;
/// Format settings used to choose the filename for an automatic backup.
@property (nonatomic, strong, nullable) NSNumber *backupLivePhotoSetting;
@property (nonatomic, strong, nullable) NSNumber *backupJpgSetting;
@property (nonatomic, strong, nullable) NSNumber *backupPreparationGeneration;

// Resumable upload: persistent id of this upload task (a UUID unless the
// creator sets a stable one, e.g. photo backup or the Files app).
@property (nonatomic, copy) NSString *taskId;
// The creator of the task drops the resumable receipt itself once it has
// recorded the result (the Files app: after the item is handed to the system).
// The upload then keeps it on success; unacknowledged receipts age out (plan §9).
@property (nonatomic) BOOL creatorAcknowledgesReceipt;
// Set when the user removed the task, so its resumable attempt is dropped
// instead of kept for later (pause and system cancels keep it).
@property (atomic) BOOL userCancelled;

// File editing related
@property (nonatomic, copy) NSString *editedFileRepoId;
@property (nonatomic, copy) NSString *editedFilePath;
@property (nonatomic, copy) NSString *editedFileOid;
@property (nonatomic) BOOL isEditedFile;

// Initialization methods
- (instancetype)initWithPath:(NSString *)path;
- (void)setAsset:(PHAsset *)asset url:(NSURL *)url identifier:(NSString *)identifier;

@end 
