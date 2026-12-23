//
//  SeafThumbOperation.h
//  Pods
//
//  Created by henry on 2024/11/11.
//

#import <Foundation/Foundation.h>
#import "SeafFile.h"

@class SeafThumb;

NS_ASSUME_NONNULL_BEGIN

@interface SeafThumbOperation : NSOperation

@property (nonatomic, strong) SeafFile *file;

/// Requested pixel size (256/512/1024). Defaults to SEAF_THUMB_PIXEL_SIZE.
@property (nonatomic, assign) int pixelSize;

/// Snapshotted account auth generation when the operation was created.
@property (nonatomic, assign) NSUInteger authGeneration;

/// Snapshotted cache clear generation when the operation was created.
@property (nonatomic, assign) NSUInteger cacheClearGeneration;

/// When YES, skips legacy `[file finishDownloadThumb:forTask:]` callback.
@property (nonatomic, assign) BOOL skipsLegacyFileCallback;

/// Optional completion callback invoked at most once when the operation finishes.
@property (nonatomic, copy, nullable) void (^operationCompletionBlock)(BOOL success, UIImage * _Nullable image, int pixelSize, BOOL fallbackEligible);

/// The queue task this operation was created for, reported back on completion so
/// the file only clears its slot when this task is still the current one.
@property (nonatomic, strong, nullable) SeafThumb *thumb;

- (instancetype)initWithSeafFile:(SeafFile *)file;

@end

NS_ASSUME_NONNULL_END


