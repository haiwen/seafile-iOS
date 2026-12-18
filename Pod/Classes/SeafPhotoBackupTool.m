//
//  SeafPhotoBackupTool.m
//  Seafile
//
//  Created by three on 2024/1/25.
//

#import "SeafPhotoBackupTool.h"
#import "SeafRealmManager.h"
#import "SeafPhotoAsset.h"
#import "Debug.h"
#import "SeafConnection.h"
#import "AFNetworkReachabilityManager.h"
#import "SeafDir.h"
#import "SeafDataTaskManager.h"
#import <FileProvider/NSFileProviderError.h>
#import "SeafUploadFileModel.h"
#import "SeafFileOperationManager.h"
#import "SeafRetryBackoff.h"

#define DEFAULT_UPLOADINGARRAY_INTERVAL 10*60 // 10 min

@interface SeafPhotoBackupTool ()<PHPhotoLibraryChangeObserver>

@property (nonatomic, copy) NSString * _Nonnull accountIdentifier;

@property (nonatomic, copy) NSString * _Nonnull localUploadDir;

@property (nonatomic, strong) NSMutableSet<NSString *> *photosSet;

@property (nonatomic, copy) NSString *stagingRunIdentifier;

@property (nonatomic, strong) dispatch_queue_t photoCheckQueue;

@property (nonatomic, strong) dispatch_queue_t photoPickupQueue;

/// The generation with a directory refresh or batch preparation in flight.
@property (nonatomic, strong) NSNumber *photoBatchPreparationGeneration;

@property (nonatomic, strong) PHFetchResult *fetchResult;
/// Bumped by resetAll and the library reset paths. A scan compares it with the
/// value it started with and stops once it is superseded.
@property (nonatomic, assign) NSUInteger scanGeneration;
/// Generation of the scan that set inCheckPhotos; a newer generation may start
/// even while an older one is still winding down.
@property (nonatomic, assign) NSUInteger inCheckGeneration;
/// Covers the handoff from a resolved folder to the background scan in the UI.
@property (nonatomic, strong) NSNumber *queuedScanGeneration;
/// Held while a scan checks its generation and then resets the candidates and
/// cancels the queued backups, during enqueue, and while the generation is bumped. Without it a
/// superseded scan could pass the check, stall, and then wipe the candidates and
/// tasks of the scan that replaced it. Taken before @synchronized(self), never
/// under it; cancelling takes the account queue's locks, so not self here.
@property (nonatomic, strong) NSObject *scanStartLock;

// Photos whose upload failed, by local identifier, and when each may be tried
// again (SeafRetryBackoff). Without it a photo that keeps failing is queued
// again on every 30 s tick of the account queue.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray *> *photoFailures;

@end

@implementation SeafPhotoBackupTool

- (NSString *)resumableTaskIdForAsset:(PHAsset *)asset dir:(SeafDir *)dir
{
    return [NSString stringWithFormat:@"photo|%@|%@|%@|%@", self.connection.accountIdentifier ?: @"",
            asset.localIdentifier ?: @"", dir.repoId ?: @"", dir.path ?: @""];
}
@synthesize photosArray = _photosArray;
@synthesize inCheckPhotos = _inCheckPhotos;

- (instancetype _Nonnull )initWithConnection:(SeafConnection * _Nonnull)connection andLocalUploadDir:(NSString * _Nonnull)localUploadDir {
    self = [super init];
    if (self) {
        self.connection = connection;
        self.accountIdentifier = connection.accountIdentifier;
        self.localUploadDir = localUploadDir;
        _photoFailures = [NSMutableDictionary dictionary];
        _scanStartLock = [[NSObject alloc] init];
        _stagingRunIdentifier = [[NSUUID UUID].UUIDString substringToIndex:8];
        [[PHPhotoLibrary sharedPhotoLibrary] registerChangeObserver:self];
    }
    return self;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        self.inAutoSync = false;
        self.inCheckPhotos = false;
        _photoFailures = [NSMutableDictionary dictionary];
        _scanStartLock = [[NSObject alloc] init];
        _stagingRunIdentifier = [[NSUUID UUID].UUIDString substringToIndex:8];
    }
    return self;
}

- (NSString *)stagingPathForFilename:(NSString *)filename generation:(NSUInteger)generation {
    NSString *subdir = [NSString stringWithFormat:@"backup-%@-%lu", self.stagingRunIdentifier ?: @"run", (unsigned long)generation];
    return [[self.localUploadDir stringByAppendingPathComponent:subdir] stringByAppendingPathComponent:filename];
}

- (void)prepareForBackup {
    @synchronized(self) {
        _photosArray = [[NSMutableArray alloc] init];
        _photosSet = [[NSMutableSet alloc] init];
    }
}

- (void)resetAll {
    @synchronized(self.scanStartLock) { @synchronized(self) {
        // A scan still running on photoCheckQueue belongs to the old generation: it
        // stops at its next asset and never picks photos, so it cannot refill the
        // array or start a second upload batch across a pause / resume.
        _scanGeneration += 1;
        _photosArray = nil;
        _photosSet = nil;
        _inCheckPhotos = false;
        _fetchResult = nil;
        _syncDir = nil;
    } }
    [self forgetPhotoFailures];
}

- (void)invalidateUploadPreparation {
    @synchronized(self.scanStartLock) {
        @synchronized(self) {
            _scanGeneration += 1;
            _inCheckPhotos = false;
        }
    }
}

- (void)restartUploadPreparationAfterSettingsChange:(dispatch_block_t)change {
    @synchronized(self.scanStartLock) {
        [self invalidateUploadPreparation];
        if (change) change();
    }
    if (self.inAutoSync && self.syncDir && !self.connection.photoBackupPaused) {
        [self checkPhotos:YES];
    }
}

- (dispatch_queue_t)photoPickupQueue {
    @synchronized(self) {
        if (!_photoPickupQueue) {
            _photoPickupQueue = dispatch_queue_create("com.seafile.photoPickup", DISPATCH_QUEUE_SERIAL);
        }
        return _photoPickupQueue;
    }
}
- (NSUInteger)currentScanGeneration {
    @synchronized(self) {
        return _scanGeneration;
    }
}

#pragma mark - Failed photos

- (void)forgetPhotoFailures {
    @synchronized (self.photoFailures) {
        [self.photoFailures removeAllObjects];
    }
}

- (BOOL)isPhotoWaitingAfterFailure:(NSString *)localIdentifier at:(NSDate *)now {
    @synchronized (self.photoFailures) {
        return SeafRetryBackoffIsWaiting(self.photoFailures, localIdentifier, now);
    }
}

- (BOOL)hasPhotosDueForUpload {
    NSArray *photos = nil;
    @synchronized(self) {
        if ([_photoBatchPreparationGeneration isEqualToNumber:@(_scanGeneration)]) return NO;
        photos = [self.photosArray copy];
    }
    if (photos.count == 0) return NO;
    NSDate *now = [NSDate date];
    @synchronized (self.photoFailures) {
        if (self.photoFailures.count == 0) return YES;
        for (NSString *localIdentifier in photos) {
            if (!SeafRetryBackoffIsWaiting(self.photoFailures, localIdentifier, now)) return YES;
        }
    }
    return NO;
}

/// Failures of photos that are no longer queued (deleted, or uploaded by a
/// later attempt nobody reported) would otherwise stay for good.
- (void)prunePhotoFailures {
    NSSet *queued = nil;
    @synchronized(self) {
        queued = [_photosSet copy] ?: [NSSet set];
    }
    @synchronized (self.photoFailures) {
        for (NSString *localIdentifier in self.photoFailures.allKeys) {
            if (![queued containsObject:localIdentifier]) [self.photoFailures removeObjectForKey:localIdentifier];
        }
    }
}

- (BOOL)inCheckPhotos {
    @synchronized (self) {
        return _inCheckPhotos || [_queuedScanGeneration isEqualToNumber:@(_scanGeneration)];
    }
}

- (void)checkPhotos:(BOOL)force {
    NSUInteger generation;
    @synchronized (self) {
        if (self.photoCheckQueue == nil) {
            self.photoCheckQueue = dispatch_queue_create("com.seafile.checkPhotos", DISPATCH_QUEUE_CONCURRENT);
        }
        generation = _scanGeneration;
        if (force && !_photosArray.count) _queuedScanGeneration = @(generation);
    }
    dispatch_async(self.photoCheckQueue, ^{
        [self backGroundCheckPhotos:force generation:generation];
        if (force) {
            @synchronized (self) {
                if (self->_scanGeneration != generation) return;
                self->_queuedScanGeneration = nil;
            }
            [[NSNotificationCenter defaultCenter] postNotificationName:SeafPhotoBackupPreparationChangedNotification object:self.connection];
        }
    });
}

- (void)backGroundCheckPhotos:(BOOL)force generation:(NSUInteger)generation {
    if ([self currentScanGeneration] != generation || self.connection.photoBackupPaused) return;
    SeafDir *uploadDir = _syncDir;
    
    Debug("backGroundCheckPhotos: called with force=%d, inAutoSync=%d, firstTimeSync=%d, uploadDir=%@, isUploadLivePhotoEnabled=%d",
          force, _inAutoSync, _connection.firstTimeSync, uploadDir ? uploadDir.name : @"nil",
          _connection.isUploadLivePhotoEnabled);
    
    //check whether is inAutoSync or firstTimeSync or uploadDir not exist
    bool shouldSkip = !_inAutoSync || (_connection.firstTimeSync && !uploadDir);
    if (shouldSkip) {
        Debug("backGroundCheckPhotos: skip - inAutoSync=%d, firstTimeSync=%d, uploadDir=%@", 
              _inAutoSync, _connection.firstTimeSync, uploadDir);
        return;
    }
    
    Debug("backGroundCheckPhotos: proceeding with photo check, force=%d", force);
    
    //If true check phone photo gallery.
    if (force) {
        if (![self filterOutNeedUploadPhotosForGeneration:generation]) {
            // Superseded by a pause / resume, or the same cycle is already scanning
            // and will pick the photos itself when it finishes.
            Debug("backGroundCheckPhotos: scan skipped or superseded, generation %lu", (unsigned long)generation);
            return;
        }

        long num = [[SeafRealmManager shared] numOfCachedPhotosWhithAccount:self.accountIdentifier];
        Debug("Filter out %ld photos, cached : %ld photos", (long)_photosArray.count, num);
    }
    
    @synchronized(self.scanStartLock) {
        if ([self currentScanGeneration] != generation) return;
        if (force) {
            if (_connection.firstTimeSync) {
                _connection.firstTimeSync = false;
            }
            @synchronized(self) {
                if (_inCheckGeneration == generation) {
                    _inCheckPhotos = false;
                }
            }
        }
    }
    [self pickPhotosForUploadForGeneration:generation];
}

- (void)pickPhotosForUploadForGeneration:(NSUInteger)generation {
    SeafDir *dir = _syncDir;
    if (!_inAutoSync || self.connection.photoBackupPaused || !dir || self.photosArray.count == 0) {
        SeafAccountTaskQueue *accountQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:self.connection];
        [accountQueue postUploadTaskStatusChangedNotification];
        return;
    }
    
    if (_connection.wifiOnly && ![[AFNetworkReachabilityManager sharedManager] isReachableViaWiFi]) {
        Debug("wifiOnly=%d, isReachableViaWiFi=%d, for server %@", _connection.wifiOnly, [[AFNetworkReachabilityManager sharedManager] isReachableViaWiFi], _connection.address);
        SeafAccountTaskQueue *accountQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:self.connection];
        [accountQueue postUploadTaskStatusChangedNotification];
        return;
    }
    
    NSNumber *batchGeneration = @(generation);
    @synchronized(self) {
        if (_scanGeneration != generation || [_photoBatchPreparationGeneration isEqualToNumber:batchGeneration]) {
            return;
        }
        _photoBatchPreparationGeneration = batchGeneration;
    }

    // Refresh syncDir to get latest file list for case-insensitive matching.
    @weakify(self);
    void (^prepareBatch)(SeafDir *) = ^(SeafDir *loadedDir) {
        @strongify(self);
        if (!self) return;
        dispatch_async(self.photoPickupQueue, ^{
            [self doPickPhotosForUploadWithDir:loadedDir generation:generation];
            @synchronized(self) {
                if ([self->_photoBatchPreparationGeneration isEqualToNumber:batchGeneration]) {
                    self->_photoBatchPreparationGeneration = nil;
                }
            }
        });
    };
    [dir loadContentSuccess:^(SeafDir *refreshedDir) {
        prepareBatch(refreshedDir);
    } failure:^(SeafDir *failedDir, NSError *error) {
        Debug("Failed to refresh syncDir: %@", error);
        prepareBatch(failedDir);
    } requireListing:NO shouldApplyResponse:^BOOL{
        // This refresh shares the next scan's directory when resuming the same library.
        @strongify(self);
        return self && [self currentScanGeneration] == generation;
    }];
}

- (void)doPickPhotosForUploadWithDir:(SeafDir *)dir generation:(NSUInteger)generation {
    if (!dir || self.connection.photoBackupPaused) {
        return;
    }
    
    NSArray *photos;
    BOOL uploadLivePhotoEnabled;
    BOOL useJpg;
    @synchronized(self.scanStartLock) {
        // The folder was refreshed asynchronously; after a pause / resume in
        // between, the array belongs to a newer scan that picks for itself.
        if ([self currentScanGeneration] != generation) {
            Debug("doPickPhotosForUpload: superseded, generation %lu", (unsigned long)generation);
            return;
        }
        @synchronized(self) {
            photos = [self.photosArray copy];
        }
        uploadLivePhotoEnabled = self.connection.isUploadLivePhotoEnabled;
        useJpg = self.connection.isUseJpgForStaticPhoto;
    }

    PHFetchResult *result = [PHAsset fetchAssetsWithLocalIdentifiers:photos options:nil];
    
    NSMutableArray *uploadFilesArray = [[NSMutableArray alloc] init];
    NSDate *now = [NSDate date];
    NSUInteger waiting = 0;
    BOOL hasFreshPhoto = NO;
    SeafDirNameLookup lookupName = nil;
    
    for (PHAsset *asset in result) {
        @autoreleasepool {
            if ([self currentScanGeneration] != generation) {
                return;
            }
            // Failed a moment ago: stays queued, and gets its turn when its wait is over.
            if (asset && [self isPhotoWaitingAfterFailure:asset.localIdentifier at:now]) {
                waiting++;
                continue;
            }
            if (asset) {
                if (!hasFreshPhoto) {
                    @synchronized (self.photoFailures) {
                        hasFreshPhoto = SeafRetryBackoffFailures(self.photoFailures, asset.localIdentifier) == 0;
                    }
                }
                SeafPhotoAsset *photoAsset = [[SeafPhotoAsset alloc] initWithAsset:asset isCompress:NO];
                NSString *filename = [photoAsset uploadNameWithLivePhotoEnabled:uploadLivePhotoEnabled useJpgForStaticPhoto:useJpg];
                if (!filename.length) {
                    [self removeUploadPhoto:asset.localIdentifier forGeneration:generation];
                    continue;
                }
                NSString *expectedFilename = filename;

                // Use actual server filename for case-insensitive overwrite on Linux
                if (!lookupName) {
                    lookupName = [dir caseInsensitiveNameLookup];
                }
                NSString *actualFilename = lookupName(filename);
                if (actualFilename) {
                    filename = actualFilename;
                }

                NSString *path = [self stagingPathForFilename:filename generation:generation];
                SeafUploadFile *file = [[SeafUploadFile alloc] initWithPath:path];
                file.lastModified = asset.modificationDate;
                file.retryable = false;
                // Same asset, same backup folder: same task, so an interrupted segmented upload resumes.
                file.model.taskId = [self resumableTaskIdForAsset:asset dir:dir];
                file.model.uploadFileAutoSync = true;
                file.model.overwrite = true;
                file.model.expectedFilename = expectedFilename;
                file.model.backupLivePhotoSetting = @(uploadLivePhotoEnabled);
                file.model.backupJpgSetting = @(useJpg);
                file.model.backupPreparationGeneration = @(generation);
                if (photoAsset.isLivePhoto && uploadLivePhotoEnabled) {
                    file.model.isLivePhoto = YES;
                }

                [file setPHAsset:asset url:photoAsset.ALAssetURL];
                file.udir = dir;
                [file setCompletionBlock:^(SeafUploadFile *file, NSString *oid, NSError *error) {
                    [self autoSyncFileUploadComplete:file error:error];
                }];
                Debug("Add file %@ to upload list: %@ current %u", filename, dir.path, (unsigned)self.photosArray.count);
                [uploadFilesArray addObject:file];
            }
        }
    }
    
    if (waiting > 0) {
        Debug("%lu photos left alone after a failed upload, %lu queued", (unsigned long)waiting, (unsigned long)uploadFilesArray.count);
    }
    @synchronized(self.scanStartLock) {
        if (![self canEnqueuePhotoUploadsForGeneration:generation directory:dir]) return;

        NSSet<NSString *> *pendingIdentifiers;
        @synchronized(self) {
            pendingIdentifiers = [_photosSet copy] ?: [NSSet set];
        }
        NSIndexSet *completed = [uploadFilesArray indexesOfObjectsPassingTest:^BOOL(SeafUploadFile *file, NSUInteger idx, BOOL *stop) {
            return ![pendingIdentifiers containsObject:file.assetIdentifier];
        }];
        [uploadFilesArray removeObjectsAtIndexes:completed];
        [SeafDataTaskManager.sharedObject addUploadTasksInBatch:uploadFilesArray forConnection:self.connection];
        if (hasFreshPhoto && uploadFilesArray.count > 0) {
            // An untried photo can end the account queue's error pause.
            [[SeafDataTaskManager.sharedObject accountQueueForConnection:self.connection] endErrorPauseForFreshBackupUploads];
        }
    }
}

- (BOOL)canEnqueuePhotoUploadsForGeneration:(NSUInteger)generation directory:(SeafDir *)dir {
    // Call while holding scanStartLock so pause cannot invalidate between this check and enqueue.
    return [self currentScanGeneration] == generation && self.inAutoSync &&
        !self.connection.photoBackupPaused && self.syncDir == dir &&
        dir.repoId.length > 0 && [dir.repoId isEqualToString:self.connection.autoSyncRepo];
}

- (void)uploadPhotoByIdentifier:(NSString *)localIdentifier generation:(NSUInteger)generation {
    if (!localIdentifier) {
        return;
    }
    
    SeafDir *dir = _syncDir;
    if (!_inAutoSync || !dir || !self.photosArray || self.photosArray.count == 0) return;
    if (_connection.wifiOnly && ![[AFNetworkReachabilityManager sharedManager] isReachableViaWiFi]) {
        Debug("wifiOnly=%d, isReachableViaWiFi=%d, for server %@", _connection.wifiOnly, [[AFNetworkReachabilityManager sharedManager] isReachableViaWiFi], _connection.address);
        return;
    }
    
    @weakify(self);
    dispatch_async(self.photoPickupQueue, ^{
        @strongify(self);
        if (!self || [self currentScanGeneration] != generation) return;
        PHFetchResult *result = [PHAsset fetchAssetsWithLocalIdentifiers:@[localIdentifier] options:nil];
        PHAsset *asset = [result firstObject];
        if (asset) {
            BOOL uploadLivePhotoEnabled;
            BOOL useJpg;
            @synchronized(self.scanStartLock) {
                if (![self canEnqueuePhotoUploadsForGeneration:generation directory:dir]) return;
                if (asset.mediaType == PHAssetMediaTypeVideo && !self.connection.isVideoSync) {
                    // Not uploaded, so it must not stay counted as waiting.
                    [self removeUploadPhoto:localIdentifier forGeneration:generation];
                    return;
                }
                uploadLivePhotoEnabled = self.connection.isUploadLivePhotoEnabled;
                useJpg = self.connection.isUseJpgForStaticPhoto;
            }
            SeafPhotoAsset *photoAsset = [[SeafPhotoAsset alloc] initWithAsset:asset isCompress:NO];
            NSString *filename = [photoAsset uploadNameWithLivePhotoEnabled:uploadLivePhotoEnabled useJpgForStaticPhoto:useJpg];
            if (!filename.length) {
                [self removeUploadPhoto:localIdentifier forGeneration:generation];
                return;
            }
            NSString *expectedFilename = filename;
            
            // Use actual server filename for case-insensitive overwrite on Linux
            NSString *actualFilename = [dir actualNameForCaseInsensitiveMatch:filename];
            if (actualFilename) {
                filename = actualFilename;
            }
            
            NSString *path = [self stagingPathForFilename:filename generation:generation];
            SeafUploadFile *file = [[SeafUploadFile alloc] initWithPath:path];
            file.lastModified = asset.modificationDate;
            file.retryable = false;
            // Same asset, same backup folder: same task, so an interrupted segmented upload resumes.
            file.model.taskId = [self resumableTaskIdForAsset:asset dir:dir];
            file.model.uploadFileAutoSync = true;
            file.model.overwrite = true;
            file.model.expectedFilename = expectedFilename;
            file.model.backupLivePhotoSetting = @(uploadLivePhotoEnabled);
            file.model.backupJpgSetting = @(useJpg);
            file.model.backupPreparationGeneration = @(generation);
            if (photoAsset.isLivePhoto && uploadLivePhotoEnabled) {
                file.model.isLivePhoto = YES;
            }
            
            [file setPHAsset:asset url:photoAsset.ALAssetURL];
            file.udir = dir;
            [file setCompletionBlock:^(SeafUploadFile *file, NSString *oid, NSError *error) {
                [self autoSyncFileUploadComplete:file error:error];
            }];
            Debug("Add file %@ to upload list: %@ current %u", filename, dir.path, (unsigned)self.photosArray.count);
            @synchronized(self.scanStartLock) {
                if ([self canEnqueuePhotoUploadsForGeneration:generation directory:dir] &&
                    [self isPhotoUploadingWithIdentifier:localIdentifier]) {
                    [SeafDataTaskManager.sharedObject addUploadTask:file];
                }
            }
        } else {
            [self removeUploadPhoto:localIdentifier forGeneration:generation];
        }
    });
}

- (NSString *)popUploadPhotoIdentifier {
    @synchronized(self) {
        if (!self.photosArray || self.photosArray.count == 0) return nil;
        NSString *localIdentifier = self.photosArray.firstObject;
        [self.photosSet removeObject:localIdentifier];
        [self.photosArray removeObject:localIdentifier];
        Debug("Picked photo identifier: %@ remain: %u", localIdentifier, (unsigned)_photosArray.count);
        return localIdentifier;
    }
}

- (void)autoSyncFileUploadComplete:(SeafUploadFile *)ufile error:(NSError *)error {
    if (!error) {
        // Rename file to normalize case if needed
        NSString *currentName = ufile.name;
        NSString *expectedName = ufile.model.expectedFilename;
        if (expectedName && ![currentName isEqualToString:expectedName]) {
            [[SeafFileOperationManager sharedManager] renameEntry:currentName
                                                          newName:expectedName
                                                            inDir:ufile.udir
                                                       completion:^(BOOL success, SeafBase *renamedFile, NSError *renameError) {
                if (!success) {
                    Warning(@"Failed to rename %@ to %@: %@", currentName, expectedName, renameError);
                }
            }];
        }
        
        [self setPhotoUploadedIdentifier:ufile.assetIdentifier];
        [self removeNeedUploadPhoto:ufile.assetIdentifier];
        @synchronized (self.photoFailures) {
            SeafRetryBackoffNoteSuccess(self.photoFailures, ufile.assetIdentifier);
        }
    } else if (SeafRetryErrorCountsAgainstFile(error)) {
        // The photo stays queued and the account queue's 30 s timer picks it
        // up again, but not before the wait is over: the server refused it
        // (or it could not be exported), and the next attempt would end the
        // same way.
        NSDate *until = nil;
        @synchronized (self.photoFailures) {
            until = SeafRetryBackoffNoteFailure(self.photoFailures, ufile.assetIdentifier, [NSDate date]);
        }
        Warning("Failed to upload photo %@, left alone until %@: %@", ufile.name, until, error);
    } else {
        // Cancelled, or the network did not answer: nothing about this photo.
        // It goes again with the next check.
        Warning("Failed to upload photo %@: %@", ufile.name, error);
    }
}

/// Returns NO when nothing was scanned for this generation: auto sync is off, the
/// same generation is already scanning, or the scan was superseded by resetAll.
- (BOOL)filterOutNeedUploadPhotosForGeneration:(NSUInteger)generation {
    PHFetchResult *result = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeSmartAlbum subtype:PHAssetCollectionSubtypeSmartAlbumUserLibrary options:nil];
    PHAssetCollection *collection = result.firstObject;
    if (!collection) {
        return NO;
    }

    // One step with the generation check: a pause / resume cannot slip in between
    // and have this scan clear the next one's candidates and tasks.
    NSPredicate *predicate;
    BOOL firstTimeSync = NO;
    @synchronized(self.scanStartLock) {
        predicate = [self buildAutoSyncPredicte];
        if (!predicate) return NO;
        @synchronized(self) {
            if (_scanGeneration != generation) {
                return NO;
            }
            if (_inCheckPhotos && _inCheckGeneration == generation) {
                return NO;
            }
            _inCheckPhotos = true;
            _inCheckGeneration = generation;
            _photosArray = [[NSMutableArray alloc] init];
            _photosSet = [[NSMutableSet alloc] init];
        }

        SeafAccountTaskQueue *accountQueue =[SeafDataTaskManager.sharedObject accountQueueForConnection:self.connection];
        [accountQueue cancelAutoSyncTasks];
        firstTimeSync = self.connection.isFirstTimeSync;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:SeafPhotoBackupPreparationChangedNotification object:self.connection];

    if ([self currentScanGeneration] != generation) {
        return NO;
    }
    NSSet<NSString *> *cachedPhotoIdentifiers = nil;
    if (!firstTimeSync) {
        cachedPhotoIdentifiers = [[SeafRealmManager shared] cachedPhotoIdentifiersForAccount:self.accountIdentifier];
    }
    if ([self currentScanGeneration] != generation) {
        return NO;
    }
        
    PHFetchOptions *fetchOptions = [[PHFetchOptions alloc] init];
    fetchOptions.predicate = predicate;

    PHFetchResult *fetch = [PHAsset fetchAssetsInAssetCollection:collection options:fetchOptions];
    if ([self currentScanGeneration] != generation) {
        return NO;
    }
    self.fetchResult = fetch;
    
    Debug("filterOutNeedUploadPhotos: uploadLivePhotoEnabled=%d, isFirstTimeSync=%d",
          self.connection.isUploadLivePhotoEnabled, firstTimeSync);
    return [self filterFetchedPhotos:fetch cachedIdentifiers:cachedPhotoIdentifiers firstTimeSync:firstTimeSync generation:generation];
}

- (BOOL)filterFetchedPhotos:(PHFetchResult<PHAsset *> *)fetch
          cachedIdentifiers:(NSSet<NSString *> *)cachedPhotoIdentifiers
              firstTimeSync:(BOOL)firstTimeSync
                 generation:(NSUInteger)generation {
    NSMutableArray<NSString *> *matched = firstTimeSync ? [NSMutableArray array] : nil;
    [fetch enumerateObjectsUsingBlock:^(PHAsset *asset, NSUInteger idx, BOOL * _Nonnull stop) {
        @autoreleasepool {
            if ([self currentScanGeneration] != generation) {
                *stop = YES;
                return;
            }
            NSString *identifier = asset.localIdentifier;
            NSString *cacheKey = [self.accountIdentifier stringByAppendingString:identifier];
            if (!firstTimeSync && [cachedPhotoIdentifiers containsObject:cacheKey]) {
                return;
            }

            NSString *name = [SeafPhotoAsset nameForAsset:asset];
            if (!name.length) {
                return;
            }
            BOOL isUploading = [self isPhotoUploadingWithIdentifier:identifier];
            if (firstTimeSync && [self isPhotoNameOnServer:name]) {
                [matched addObject:cacheKey];
                return;
            }
            // A photo missing from the snapshot may have finished uploading since it was read.
            if (!firstTimeSync && [[SeafRealmManager shared] isPhotoExistInRealm:cacheKey forAccount:self.accountIdentifier]) {
                return;
            }
            if (!isUploading && ![self addUploadPhoto:identifier forGeneration:generation]) {
                *stop = YES;
            }
        }
    }];
    
    if (matched.count) {
        // resetUploadedPhotos clears the account's records under this same lock.
        // A superseded scan must never repopulate them after a library switch.
        @synchronized (self.scanStartLock) {
            if ([self currentScanGeneration] != generation || !self.inAutoSync ||
                !self.connection.isAutoSync || self.connection.photoBackupPaused) return NO;
            if (![[SeafRealmManager shared] updateCachePhotosWithIdentifiers:matched forAccount:self.accountIdentifier andStatus:@"true"]) {
                // Keep firstTimeSync set. The existing periodic folder check will retry.
                [self resetUploadingArray];
                return NO;
            }
        }
    }
    [self prunePhotoFailures];
    Debug("filterOutNeedUploadPhotos summary: totalToUpload=%lu", (unsigned long)self.photosArray.count);
    return [self currentScanGeneration] == generation;
}

#pragma mark - First Time Sync Helper

/// Check if photo exists on server by comparing base name (without extension).
/// This allows detecting previously backed up photos regardless of file format.
- (BOOL)isPhotoNameOnServer:(NSString *)name {
    // Check by base name (without extension) for backward compatibility
    // This handles cases where the same photo was backed up with different extensions
    // (e.g., IMG_1234.jpg vs IMG_1234.heic)
    NSString *baseName = [name stringByDeletingPathExtension];
    return [self.syncDir baseNameExist:baseName];
}

- (NSPredicate *)buildAutoSyncPredicte {
    NSPredicate *predicate = nil;
    NSPredicate *predicateImage = [NSPredicate predicateWithFormat:@"mediaType == %i", PHAssetMediaTypeImage];
    NSPredicate *predicateVideo = [NSPredicate predicateWithFormat:@"mediaType == %i", PHAssetMediaTypeVideo];
    if (_connection.isAutoSync) {
        predicate = predicateImage;
    }
    if (_connection.isAutoSync && _connection.isVideoSync) {
        predicate = [NSCompoundPredicate orPredicateWithSubpredicates:@[predicateImage, predicateVideo]];
    }
    return predicate;
}


- (NSUInteger)photosInSyncing {
    return self.photosArray.count;
}

- (BOOL)IsPhotoUploaded:(SeafPhotoAsset *)asset {
    NSString *realmAssetId = [self.accountIdentifier stringByAppendingString:asset.localIdentifier];
    return [[SeafRealmManager shared] isPhotoExistInRealm:realmAssetId forAccount:self.accountIdentifier];
}

- (BOOL)isPhotoUploadingWithIdentifier:(NSString *)identifier {
    if (!identifier) return NO;
    @synchronized(self) {
        return [self.photosSet containsObject:identifier];
    }
}

/// For a scan: NO, and nothing added, once the scan is superseded, so its last
/// asset cannot land in the array of the scan that replaced it.
- (BOOL)addUploadPhoto:(NSString *)localIdentifier forGeneration:(NSUInteger)generation {
    @synchronized(self) {
        if (_scanGeneration != generation) return NO;
        [self addUploadPhoto:localIdentifier];
        return YES;
    }
}

- (void)addUploadPhoto:(NSString *)localIdentifier {
    if (!localIdentifier) return;
    @synchronized(self) {
        // Two overlapping scans could both pass IsPhotoUploading before either adds.
        if (!_photosArray) _photosArray = [[NSMutableArray alloc] init];
        if (!_photosSet) _photosSet = [[NSMutableSet alloc] init];
        if (![_photosSet containsObject:localIdentifier]) {
            [_photosSet addObject:localIdentifier];
            [_photosArray addObject:localIdentifier];
        }
    }
}

- (void)removeNeedUploadPhoto:(NSString *)localIdentifier {
    if (!localIdentifier) return;
    @synchronized(self) {
        if ([_photosSet containsObject:localIdentifier]) {
            [_photosSet removeObject:localIdentifier];
            [_photosArray removeObject:localIdentifier];
        }
    }
}

- (void)removeUploadPhoto:(NSString *)localIdentifier forGeneration:(NSUInteger)generation {
    if (!localIdentifier) return;
    @synchronized(self) {
        if (_scanGeneration == generation && [_photosSet containsObject:localIdentifier]) {
            [_photosSet removeObject:localIdentifier];
            [_photosArray removeObject:localIdentifier];
        }
    }
}

- (void)resetUploadedPhotos
{
    @synchronized(self.scanStartLock) {
        @synchronized(self) {
            _scanGeneration += 1;
            _photosArray = [[NSMutableArray alloc] init];
            _photosSet = [[NSMutableSet alloc] init];
            _inCheckPhotos = false;
            _syncDir = nil;
        }
        [[SeafRealmManager shared] clearAllCachedPhotosInAccount:self.accountIdentifier];
    }
    [self forgetPhotoFailures];
}

- (void)resetUploadingArray {
    @synchronized(self.scanStartLock) { @synchronized(self) {
        _scanGeneration += 1;
        _photosArray = [[NSMutableArray alloc] init];
        _photosSet = [[NSMutableSet alloc] init];
        _inCheckPhotos = false;
        _syncDir = nil;
    } }
}

#pragma mark- cache
- (NSString *)getCachedPhotoStatuWithIdentifier:(NSString *)identifier {
    return [[SeafRealmManager shared] getPhotoStatusWithIdentifier:identifier forAccount:self.accountIdentifier];
}

- (void)setPhotoUploadedIdentifier:(NSString *)localIdentifier {
    NSString *key = [self.accountIdentifier stringByAppendingString:localIdentifier];
    [[SeafRealmManager shared] updateCachePhotoWithIdentifier:key forAccount:self.accountIdentifier andStatus:@"true"];
}

#pragma mark - PHPhotoLibraryChangeObserver
// Observes changes to the photo library and triggers synchronization if necessary.
- (void)photoLibraryDidChange:(PHChange *)changeInstance {
    if (!_inAutoSync) {
        return;
    }
    NSUInteger generation = [self currentScanGeneration];
    Debug("Photos library changed.");
    PHFetchResultChangeDetails *detail = [changeInstance changeDetailsForFetchResult:self.fetchResult];
    if (detail && detail.fetchResultAfterChanges) {
        self.fetchResult = detail.fetchResultAfterChanges;
        //delete photo
        if (detail.removedObjects.count > 0) {
            NSMutableArray *localIdentifiersNeedRemove = [[NSMutableArray alloc] init];
            @synchronized(self.scanStartLock) {
                if ([self currentScanGeneration] != generation) return;
                for (PHAsset *asset in detail.removedObjects) {
                    NSString *localIdentifier = asset.localIdentifier;
                    [self removeNeedUploadPhoto:localIdentifier];
                    [localIdentifiersNeedRemove addObject:localIdentifier];
                }
                SeafAccountTaskQueue *accountQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:self.connection];
                [accountQueue cancelUploadTasksForLocalIdentifier:localIdentifiersNeedRemove];
            }
        }
        // Handle newly inserted photos
        if (detail.insertedObjects.count > 0) {
            Debug("Inserted items : %@", detail.insertedObjects);
            for (PHAsset *asset in detail.insertedObjects) {
                NSString *localIdentifier = asset.localIdentifier;
                
                // Delay processing by 2 seconds to allow Live Photo paired video resource to be ready.
                // This fixes the timing issue where PHPhotoLibraryChangeObserver fires before
                // the paired video resource is fully available for newly captured Live Photos.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), 
                              self.photoPickupQueue, ^{
                    [self processNewlyInsertedAssetWithIdentifier:localIdentifier generation:generation];
                });
            }
        }
    }
}

/// Process a newly inserted photo after delay.
/// This method is called after a 2-second delay to ensure Live Photo paired video resources are ready.
- (void)processNewlyInsertedAssetWithIdentifier:(NSString *)localIdentifier generation:(NSUInteger)generation {
    // Ensure we're still in auto sync mode
    if (!_inAutoSync || self.connection.photoBackupPaused || [self currentScanGeneration] != generation) {
        Debug("Not in auto sync mode, skip processing: %@", localIdentifier);
        return;
    }
    
    // Re-fetch the asset (it may have been deleted during the delay)
    PHFetchResult *result = [PHAsset fetchAssetsWithLocalIdentifiers:@[localIdentifier] options:nil];
    PHAsset *asset = result.firstObject;
    if (!asset) {
        Debug("Asset no longer exists: %@", localIdentifier);
        return;
    }
    if (asset.mediaType == PHAssetMediaTypeVideo && !self.connection.isVideoSync) {
        return;
    }
    
    // Create SeafPhotoAsset with fresh detection (video resource should be ready now)
    SeafPhotoAsset *photoAsset = [[SeafPhotoAsset alloc] initWithAsset:asset isCompress:NO];
    if (photoAsset.name.length > 0) {
        // Check if not already uploaded or uploading
        if (![self IsPhotoUploaded:photoAsset] && ![self isPhotoUploadingWithIdentifier:localIdentifier]) {
            if ([self addUploadPhoto:photoAsset.localIdentifier forGeneration:generation]) {
                [self uploadPhotoByIdentifier:photoAsset.localIdentifier generation:generation];
            }
        }
    }
    
    SeafAccountTaskQueue *accountQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:self.connection];
    [accountQueue postUploadTaskStatusChangedNotification];
}

#pragma mark - getter & setter
// Guarded: resetAll replaces the array from the pause queue while a scan on
// photoCheckQueue reads it; an unguarded nonatomic strong ivar can be released
// under the reader.
- (NSMutableArray *)photosArray {
    @synchronized(self) {
        if (!_photosArray) {
            _photosArray = [[NSMutableArray alloc] init];
        }
        return _photosArray;
    }
}

- (void)setPhotosArray:(NSMutableArray *)photosArray {
    @synchronized(self) {
        if (_photosArray != photosArray) {
            _photosArray = photosArray;
            _photosSet = photosArray ? [NSMutableSet setWithArray:photosArray] : nil;
        }
    }
}

@end
