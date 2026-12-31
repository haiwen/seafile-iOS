//
//  SeafShareDestinationViewController.m
//  SeafShare
//
//  Share & Action Extension upload flow built on top of SeafUploadDestinationViewController.
//

#import "SeafShareDestinationViewController.h"
#import "SeafUploadProgressViewController.h"
#import "SeafUploadFile.h"
#import "SeafDataTaskManager.h"
#import "SeafInputItemsProvider.h"
#import "SeafUploadFileModel.h"
#import "SeafResumableUploadStore.h"
#import "SeafConnection.h"
#import "SeafDir.h"
#import "UIViewController+Extend.h"

@interface SeafShareDestinationViewController () <SeafUploadDelegate>

@property (nonatomic, strong) SeafUploadProgressViewController *uploadProgressVC;
@property (nonatomic, strong) NSArray *ufiles;
@property (nonatomic, assign) NSInteger uploadFileCount;
@property (nonatomic, assign) NSInteger completedCount;
@property (nonatomic, assign) BOOL hasUploadError;
@property (nonatomic, copy) NSString *partialLoadWarning;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *fileProgressMap;
@property (nonatomic, strong) SeafDir *uploadDirectory;
@property (nonatomic, assign) BOOL isSubmitting;

@end

@implementation SeafShareDestinationViewController

- (instancetype)initWithConnection:(SeafConnection *)connection repoId:(NSString *)repoId path:(NSString *)path {
    self = [super initWithConnection:connection repoId:repoId path:path];
    if (self) {
        self.leftButtonStyle = SeafUploadDestinationLeftButtonStyleBack;
    }
    return self;
}

#pragma mark - SeafUploadDestinationViewController Override

- (void)handleConfirmedDirectory:(SeafDir *)dir {
    if (self.isSubmitting) return;
    self.isSubmitting = YES;

    self.uploadDirectory = dir;
    self.completedCount = 0;
    self.hasUploadError = NO;
    self.partialLoadWarning = nil;
    self.fileProgressMap = [NSMutableDictionary dictionary];

    __weak typeof(self) weakSelf = self;
    [SeafInputItemsProvider loadInputs:self.extensionContext complete:^(BOOL result, NSArray *array, NSString *errorDisplayMessage) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (result && array.count > 0) {
                strongSelf.ufiles = array;
                strongSelf.uploadFileCount = array.count;
                if (errorDisplayMessage.length > 0) {
                    strongSelf.partialLoadWarning = errorDisplayMessage;
                }
                [strongSelf checkOverwriteAndUploadToDir:dir withFiles:array];
            } else {
                strongSelf.isSubmitting = NO;
                NSString *msg = errorDisplayMessage ?: @"Failed to load files";
                [strongSelf alertWithTitle:NSLocalizedString(msg, @"Seafile") handler:^{
                    [strongSelf done];
                }];
            }
        });
    }];
}

#pragma mark - Overwrite Check & Upload

- (void)checkOverwriteAndUploadToDir:(SeafDir *)dir withFiles:(NSArray *)files {
    __weak typeof(self) weakSelf = self;
    [dir loadContentSuccess:^(SeafDir *loadedDir) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf performOverwriteCheckForDir:dir withFiles:files];
        });
    } failure:^(SeafDir *failedDir, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf performOverwriteCheckForDir:dir withFiles:files];
        });
    }];
}

- (void)performOverwriteCheckForDir:(SeafDir *)dir withFiles:(NSArray *)files {
    NSMutableArray *existingNames = [NSMutableArray array];
    for (SeafUploadFile *ufile in files) {
        if ([dir nameExist:ufile.name]) {
            [existingNames addObject:ufile.name];
        }
    }

    if (existingNames.count > 0) {
        NSString *fileList = [existingNames componentsJoinedByString:@", "];
        NSString *message = NSLocalizedString(@"A file with the same name already exists, do you want to overwrite?", @"Seafile");

        UIAlertController *alert = [UIAlertController alertControllerWithTitle:message
                                                                       message:fileList
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Overwrite", @"Seafile")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
            [self doStartUploadToDir:dir withFiles:files overwrite:YES];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", @"Seafile")
                                                  style:UIAlertActionStyleCancel
                                                handler:^(UIAlertAction *action) {
            [self cleanupLoadedFiles];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    } else {
        [self doStartUploadToDir:dir withFiles:files overwrite:YES];
    }
}

- (void)doStartUploadToDir:(SeafDir *)dir withFiles:(NSArray *)files overwrite:(BOOL)overwrite {
    if (files.count == 0) {
        [self done];
        return;
    }

    SeafUploadFile *firstFile = files[0];
    [self showUploadProgressForFile:firstFile totalCount:files.count];

    __weak typeof(self) weakSelf = self;
    for (SeafUploadFile *ufile in files) {
        ufile.model.overwrite = overwrite;
        ufile.udir = dir;
        ufile.delegate = self;
        [ufile setCompletionBlock:^(SeafUploadFile *file, NSString *oid, NSError *error) {
            [weakSelf fileUploadComplete:file error:error];
        }];
        [SeafDataTaskManager.sharedObject addUploadTask:ufile];
    }
}

- (void)showUploadProgressForFile:(SeafUploadFile *)file totalCount:(NSInteger)total {
    self.uploadProgressVC = [[SeafUploadProgressViewController alloc] initWithFileName:file.name
                                                                            totalCount:total];
    __weak typeof(self) weakSelf = self;
    self.uploadProgressVC.onCancel = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf.uploadProgressVC dismissViewControllerAnimated:YES completion:^{
            strongSelf.uploadProgressVC = nil;
            NSMutableArray<NSString *> *cancelledTaskIds = [NSMutableArray array];
            for (SeafUploadFile *ufile in strongSelf.ufiles) {
                ufile.model.userCancelled = YES;
                if (ufile.model.taskId.length > 0) {
                    [cancelledTaskIds addObject:ufile.model.taskId];
                }
            }
            if (cancelledTaskIds.count > 0) {
                [[SeafResumableUploadStore sharedStore] abandonTaskIds:cancelledTaskIds reason:@"user-cancelled-share"];
            }
            for (SeafUploadFile *ufile in strongSelf.ufiles) {
                SeafConnection *conn = ufile.udir.connection ?: strongSelf.uploadDirectory.connection;
                if (conn) {
                    [SeafDataTaskManager.sharedObject removeUploadTask:ufile forAccount:conn];
                }
                [SeafDataTaskManager.sharedObject removeUploadFileTaskInStorage:ufile];
                [ufile cleanup];
            }
            [strongSelf done];
        }];
    };

    [self presentViewController:self.uploadProgressVC animated:YES completion:nil];
}

#pragma mark - SeafUploadDelegate

- (void)uploadProgress:(SeafUploadFile *)file progress:(float)progress {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *key = file.lpath ?: file.name;
        if (key) {
            self.fileProgressMap[key] = @(progress);
        }

        float totalProgress = 0;
        for (NSNumber *p in self.fileProgressMap.allValues) {
            totalProgress += p.floatValue;
        }
        NSInteger totalFiles = self.ufiles.count;
        float aggregateProgress = totalFiles > 0 ? (totalProgress / totalFiles) : 0;
        self.uploadProgressVC.progressView.progress = aggregateProgress;

        if (totalFiles > 1) {
            self.uploadProgressVC.countLabel.text = [NSString stringWithFormat:@"%ld / %ld",
                                                     (long)(self.completedCount + 1),
                                                     (long)totalFiles];
        } else if (file.name.length > 0) {
            self.uploadProgressVC.fileNameLabel.text = file.name;
        }
    });
}

- (void)uploadComplete:(BOOL)success file:(SeafUploadFile *)file oid:(NSString *)oid {
    if (success) {
        self.completedCount++;
        NSString *key = file.lpath ?: file.name;
        if (key) {
            self.fileProgressMap[key] = @(1.0f);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            float totalProgress = 0;
            for (NSNumber *p in self.fileProgressMap.allValues) {
                totalProgress += p.floatValue;
            }
            NSInteger totalFiles = self.ufiles.count;
            float aggregateProgress = totalFiles > 0 ? (totalProgress / totalFiles) : 1.0f;
            self.uploadProgressVC.progressView.progress = aggregateProgress;
            if (totalFiles > 1) {
                self.uploadProgressVC.countLabel.text = [NSString stringWithFormat:@"%ld / %ld",
                                                         (long)self.completedCount,
                                                         (long)totalFiles];
            }
        });
    }
}

- (void)fileUploadComplete:(SeafUploadFile *)ufile error:(NSError *)error {
    if (error) {
        self.hasUploadError = YES;
    }
    self.uploadFileCount--;
    if (self.uploadFileCount <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.hasUploadError) {
                [self.uploadProgressVC dismissViewControllerAnimated:YES completion:^{
                    self.uploadProgressVC = nil;
                    [self alertWithTitle:NSLocalizedString(@"Failed to upload file", @"Seafile") handler:^{
                        [self done];
                    }];
                }];
            } else if (self.partialLoadWarning.length > 0) {
                NSString *warning = self.partialLoadWarning;
                self.partialLoadWarning = nil;
                [self.uploadProgressVC dismissViewControllerAnimated:YES completion:^{
                    self.uploadProgressVC = nil;
                    [self alertWithTitle:warning handler:^{
                        [self done];
                    }];
                }];
            } else {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [self.uploadProgressVC dismissViewControllerAnimated:YES completion:^{
                        self.uploadProgressVC = nil;
                        [self done];
                    }];
                });
            }
        });
    }
}

- (void)cleanupLoadedFiles {
    for (SeafUploadFile *ufile in self.ufiles) {
        [ufile cleanup];
    }
    self.ufiles = nil;
    self.uploadFileCount = 0;
    self.completedCount = 0;
    self.partialLoadWarning = nil;
    self.uploadDirectory = nil;
    self.isSubmitting = NO;
}

- (void)done {
    self.isSubmitting = NO;
    for (SeafUploadFile *ufile in self.ufiles) {
        ufile.delegate = nil;
        ufile.completionBlock = nil;
    }
    self.ufiles = nil;
    self.partialLoadWarning = nil;

    [self.extensionContext completeRequestReturningItems:self.extensionContext.inputItems completionHandler:nil];
}

@end
