//
//  UIImageView+SeafThumb.m
//  Seafile
//

#import "UIImageView+SeafThumb.h"
#import "SeafFile.h"
#import "SeafConnection.h"
#import "SeafCacheManager.h"
#import "SeafCacheManager+Thumb.h"
#import "SeafDataTaskManager.h"
#import "SeafRealmManager.h"
#import <objc/runtime.h>

static const void *kSeafThumbImageViewStateKey = &kSeafThumbImageViewStateKey;

@interface SeafThumbImageViewState : NSObject
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, assign) int displayedPixelSize;
@property (nonatomic, assign) BOOL didFallbackToBaseSize;
@property (nonatomic, weak, nullable) SeafFile *boundFile;
@property (nonatomic, strong, nullable) id subscriptionToken;
@end

@implementation SeafThumbImageViewState

- (BOOL)beginFallbackFromSize:(int)pixelSize {
    if (pixelSize <= SEAF_THUMB_PIXEL_SIZE || self.displayedPixelSize > 0 || self.didFallbackToBaseSize) {
        return NO;
    }
    if (![[SeafCacheManager sharedManager] canFetchRemoteThumbForFile:self.boundFile pixelSize:SEAF_THUMB_PIXEL_SIZE]) {
        return NO;
    }
    self.didFallbackToBaseSize = YES;
    return YES;
}

- (void)cancelSubscription {
    if (self.subscriptionToken) {
        [[SeafDataTaskManager sharedObject] cancelThumbSubscription:self.subscriptionToken];
        self.subscriptionToken = nil;
    }
}

- (void)reset {
    self.generation += 1;
    self.displayedPixelSize = 0;
    self.didFallbackToBaseSize = NO;
    self.boundFile = nil;
    [self cancelSubscription];
}

- (void)dealloc {
    [self cancelSubscription];
}

@end

static int SeafNormalizedRequestedThumbSize(int pixelSize) {
    if (pixelSize == 256 || pixelSize == 512 || pixelSize == 1024) {
        return pixelSize;
    }
    return SEAF_THUMB_PIXEL_SIZE;
}

static BOOL SeafCanDisplayThumbForFile(SeafFile *file) {
    if (!file || file.isDeleted) {
        return NO;
    }
    BOOL encrypted = [file.connection isEncrypted:file.repoId];
    BOOL decrypted = encrypted && [file.connection isDecrypted:file.repoId];
    if (encrypted && !decrypted) {
        return NO;
    }
    return YES;
}

@implementation UIImageView (SeafThumb)

- (SeafThumbImageViewState *)seaf_thumbStateCreateIfNeeded:(BOOL)create {
    SeafThumbImageViewState *state = objc_getAssociatedObject(self, kSeafThumbImageViewStateKey);
    if (!state && create) {
        state = [SeafThumbImageViewState new];
        objc_setAssociatedObject(self, kSeafThumbImageViewStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return state;
}

- (int)seaf_displayedThumbPixelSize {
    SeafThumbImageViewState *state = [self seaf_thumbStateCreateIfNeeded:NO];
    return state ? state.displayedPixelSize : 0;
}

- (void)seaf_setDisplayedThumbPixelSize:(int)pixelSize {
    SeafThumbImageViewState *state = [self seaf_thumbStateCreateIfNeeded:YES];
    state.displayedPixelSize = pixelSize > 0 ? pixelSize : 0;
}

- (void)seaf_cancelThumbLoad {
    SeafThumbImageViewState *state = [self seaf_thumbStateCreateIfNeeded:NO];
    if (state) {
        [state reset];
    }
}

- (void)seaf_setThumbForFile:(nullable SeafFile *)file
                  targetSize:(int)pixelSize
                 placeholder:(nullable UIImage *)placeholder
                   completed:(void (^ _Nullable)(UIImage * _Nullable image, int resolvedSize))completed {
    __weak typeof(self) weakSelf = self;
    [self seaf_setThumbForFile:file
                    targetSize:pixelSize
                   placeholder:placeholder
            progressiveUpgrade:NO
                allowsFallback:NO
                    applyBlock:^(UIImage * _Nullable image, int resolvedSize, SeafThumbPreviewStyle style, BOOL animated) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [Utils setThumbImage:image onImageView:strongSelf style:style];
    } completed:completed];
}

- (void)seaf_subscribeThumbForFile:(SeafFile *)file
                         pixelSize:(int)pixelSize
                       placeholder:(nullable UIImage *)placeholder
                    loadGeneration:(NSUInteger)loadGen
                progressiveUpgrade:(BOOL)progressiveUpgrade
                    allowsFallback:(BOOL)allowsFallback
                        applyBlock:(SeafThumbLoadCompletion)applyBlock
                         completed:(void (^ _Nullable)(UIImage * _Nullable image, int resolvedSize))completed {
    SeafThumbImageViewState *state = [self seaf_thumbStateCreateIfNeeded:YES];
    NSInteger priority = (state.displayedPixelSize == 0) ? 200 : 100;
    __weak typeof(self) weakSelf = self;
    id token = [[SeafDataTaskManager sharedObject] subscribeThumbForFile:file
                                                               pixelSize:pixelSize
                                                                priority:priority
                                                              completion:^(BOOL success, UIImage * _Nullable image, int resolvedPixelSize, BOOL fallbackEligible) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        SeafThumbImageViewState *st = [strongSelf seaf_thumbStateCreateIfNeeded:NO];
        if (!st || st.generation != loadGen || st.boundFile != file) {
            return;
        }
        st.subscriptionToken = nil;
        if (!SeafCanDisplayThumbForFile(file)) {
            st.displayedPixelSize = 0;
            applyBlock(placeholder, 0, SeafThumbPreviewStyleIcon, NO);
            if (completed) completed(placeholder, 0);
            return;
        }
        if (success && image && resolvedPixelSize >= st.displayedPixelSize) {
            BOOL animate = (progressiveUpgrade && st.displayedPixelSize > 0 && resolvedPixelSize > st.displayedPixelSize);
            st.displayedPixelSize = resolvedPixelSize;
            SeafThumbPreviewStyle style = [Utils thumbPreviewStyleForFileName:file.name hasThumb:YES];
            applyBlock(image, resolvedPixelSize, style, animate);
            if (completed) completed(image, resolvedPixelSize);
        } else if (!success && fallbackEligible && allowsFallback && [st beginFallbackFromSize:pixelSize]) {
            [strongSelf seaf_subscribeThumbForFile:file
                                         pixelSize:SEAF_THUMB_PIXEL_SIZE
                                       placeholder:placeholder
                                    loadGeneration:loadGen
                                progressiveUpgrade:progressiveUpgrade
                                    allowsFallback:NO
                                        applyBlock:applyBlock
                                         completed:completed];
        } else if (completed) {
            completed(nil, st.displayedPixelSize);
        }
    }];
    if (state.generation == loadGen && state.boundFile == file) {
        state.subscriptionToken = token;
    } else if (token) {
        [[SeafDataTaskManager sharedObject] cancelThumbSubscription:token];
    }
}

- (void)seaf_setThumbForFile:(nullable SeafFile *)file
                  targetSize:(int)pixelSize
                 placeholder:(nullable UIImage *)placeholder
          progressiveUpgrade:(BOOL)progressiveUpgrade
              allowsFallback:(BOOL)allowsFallback
                  applyBlock:(nullable SeafThumbLoadCompletion)applyBlock {
    [self seaf_setThumbForFile:file
                    targetSize:pixelSize
                   placeholder:placeholder
            progressiveUpgrade:progressiveUpgrade
                allowsFallback:allowsFallback
                    applyBlock:applyBlock
                     completed:nil];
}

- (void)seaf_setThumbForFile:(nullable SeafFile *)file
                  targetSize:(int)pixelSize
                 placeholder:(nullable UIImage *)placeholder
          progressiveUpgrade:(BOOL)progressiveUpgrade
              allowsFallback:(BOOL)allowsFallback
                  applyBlock:(nullable SeafThumbLoadCompletion)applyBlock
                   completed:(void (^ _Nullable)(UIImage * _Nullable image, int resolvedSize))completed {
    [self seaf_cancelThumbLoad];

    __weak typeof(self) weakSelf = self;
    SeafThumbLoadCompletion effectiveApply = applyBlock ?: ^(UIImage * _Nullable image, int resolvedSize, SeafThumbPreviewStyle style, BOOL animated) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [Utils setThumbImage:image onImageView:strongSelf style:style];
    };

    UIImage *effectivePlaceholder = placeholder ?: file.fileTypeIcon;
    // Check encryption/decryption BEFORE reading any memory or disk thumbnail cache.
    if (!file || file.isDeleted || ![Utils isServerThumbFile:file.name] || !SeafCanDisplayThumbForFile(file)) {
        effectiveApply(effectivePlaceholder, 0, SeafThumbPreviewStyleIcon, NO);
        if (completed) completed(effectivePlaceholder, 0);
        return;
    }

    if (file.oid.length == 0 && [Utils isMainApp]) {
        NSString *cacheOid = [[SeafRealmManager shared] getOidForUniKey:file.uniqueKey serverMtime:file.mtime];
        if (cacheOid.length > 0) {
            file.oid = cacheOid;
        }
    }

    SeafThumbImageViewState *state = [self seaf_thumbStateCreateIfNeeded:YES];
    state.boundFile = file;
    NSUInteger loadGen = state.generation;
    BOOL encrypted = [file.connection isEncrypted:file.repoId];
    int normalizedTarget = SeafNormalizedRequestedThumbSize(pixelSize);

    SeafCacheManager *cache = [SeafCacheManager sharedManager];
    int memSize = 0;
    UIImage *memImg = [cache memoryThumbForFile:file preferredSize:normalizedTarget resolvedSize:&memSize];
    if (memImg) {
        state.displayedPixelSize = memSize;
        SeafThumbPreviewStyle style = [Utils thumbPreviewStyleForFileName:file.name hasThumb:YES];
        effectiveApply(memImg, memSize, style, NO);
        if (!progressiveUpgrade || memSize >= normalizedTarget) {
            if (completed) completed(memImg, memSize);
            return;
        }
    } else {
        state.displayedPixelSize = 0;
        effectiveApply(effectivePlaceholder, 0, SeafThumbPreviewStyleIcon, NO);
    }

    [cache loadCachedThumbForFile:file preferredSize:normalizedTarget completion:^(UIImage * _Nullable diskImg, int resolvedSize) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        SeafThumbImageViewState *st = [strongSelf seaf_thumbStateCreateIfNeeded:NO];
        if (!st || st.generation != loadGen || st.boundFile != file) {
            return;
        }
        // Re-check encryption state before updating UI in case repo passwords were cleared mid-flight.
        if (!SeafCanDisplayThumbForFile(file)) {
            st.displayedPixelSize = 0;
            effectiveApply(effectivePlaceholder, 0, SeafThumbPreviewStyleIcon, NO);
            if (completed) completed(effectivePlaceholder, 0);
            return;
        }
        if (diskImg && (!progressiveUpgrade || resolvedSize > st.displayedPixelSize)) {
            BOOL animate = (progressiveUpgrade && st.displayedPixelSize > 0 && resolvedSize > st.displayedPixelSize);
            st.displayedPixelSize = resolvedSize;
            SeafThumbPreviewStyle style = [Utils thumbPreviewStyleForFileName:file.name hasThumb:YES];
            effectiveApply(diskImg, resolvedSize, style, animate);
        }
        if ((diskImg && !progressiveUpgrade) || resolvedSize >= normalizedTarget) {
            if (completed) completed(diskImg, resolvedSize);
            return;
        }
        if (encrypted || st.subscriptionToken) {
            if (completed) completed(diskImg, st.displayedPixelSize);
            return;
        }
        int requestSize = normalizedTarget;
        if (![cache canFetchRemoteThumbForFile:file pixelSize:requestSize]) {
            if (!allowsFallback || ![st beginFallbackFromSize:requestSize]) {
                if (completed) completed(diskImg, st.displayedPixelSize);
                return;
            }
            requestSize = SEAF_THUMB_PIXEL_SIZE;
        }
        [strongSelf seaf_subscribeThumbForFile:file
                                     pixelSize:requestSize
                                   placeholder:effectivePlaceholder
                                loadGeneration:loadGen
                            progressiveUpgrade:progressiveUpgrade
                                allowsFallback:allowsFallback && requestSize > SEAF_THUMB_PIXEL_SIZE
                                    applyBlock:effectiveApply
                                     completed:completed];
    }];
}

@end
