//
//  SeafFileProviderDomainManager.m
//  seafile
//

#import "SeafFileProviderDomainManager.h"
#import <UIKit/UIKit.h>
#import "SeafFPIdentifier.h"
#import "SeafConnection.h"
#import "SeafStorage.h"
#import "SeafConstants.h"
#import "Debug.h"
#if defined(SEAFILE_APP)
#import "SeafFPStore.h"
#import "SeafGlobal.h"
#endif

static NSString * const kSeafFPLegacyStorageCleaned = @"com.seafile.seafilePro.fileprovider.legacyStorageCleaned";
static NSString * const kSeafFPLegacyStorageDirectory = @"File Provider Storage";
static const NSTimeInterval kSeafFPSignalCoalesceInterval = 0.5;

@interface SeafFileProviderDomainManager ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSFileProviderDomain *> *pendingSignals;   // domainId -> domain
@property (nonatomic, assign) BOOL observingChanges;
@property (nonatomic, strong) dispatch_queue_t signalQueue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *signalGenerations;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *signalRetries;
// Every domain mutation runs through this queue, one at a time: each one is a
// getDomains round trip followed by a decision, and two of them in flight
// undo each other (a login racing the logout of the same account, a Face ID
// switch flipped twice). Ops are blocks that call their `done` when the
// NSFileProviderManager call they made has answered.
@property (nonatomic, strong) NSMutableArray<void (^)(dispatch_block_t done)> *domainOps;
@property (nonatomic, assign) BOOL domainOpRunning;
@end

@implementation SeafFileProviderDomainManager

+ (instancetype)shared
{
    static SeafFileProviderDomainManager *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[SeafFileProviderDomainManager alloc] init];
    });
    return shared;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _pendingSignals = [NSMutableDictionary dictionary];
        _domainOps = [NSMutableArray array];
        _signalQueue = dispatch_queue_create("com.seafile.fileprovider.signals", DISPATCH_QUEUE_SERIAL);
        _signalGenerations = [NSMutableDictionary dictionary];
        _signalRetries = [NSMutableDictionary dictionary];
    }
    return self;
}

#pragma mark - Identity

+ (NSString *)domainIdentifierForConnection:(SeafConnection *)conn
{
    return [SeafFPIdentifier domainIdentifierForAddress:conn.address username:conn.username];
}

// Files shows this under the app name when more than one account is
// registered. The server-side display name ("name" from /account/info) reads
// better than the login (usually an e-mail address); the login is the
// fallback until the account info has been fetched.
+ (NSString *)displayNameForConnection:(SeafConnection *)conn
{
    NSString *host = conn.host.length > 0 ? conn.host : [SeafFPIdentifier normalizedAddress:conn.address];
    // The account info is stored as it came from the server: guard against NSNull.
    NSString *name = [conn.name isKindOfClass:[NSString class]]
        ? [conn.name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : nil;
    if (name.length == 0) name = conn.username;
    return [NSString stringWithFormat:@"%@ – %@", name ?: @"", host ?: @""];
}

+ (BOOL)connectionWantsDomain:(SeafConnection *)conn
{
    // The same touchIdEnabled the app's Face ID lock reads (its own key, written
    // only by the main app), so the domain always matches what the app enforces.
    return conn.username.length > 0 && conn.address.length > 0
        && ![SeafFPIdentifier isFilesAccessBlockedWithTouchId:conn.touchIdEnabled
                                                allowFilesApp:conn.allowFilesAppWithTouchId];
}

- (NSFileProviderDomain *)domainForConnection:(SeafConnection *)conn
{
    NSFileProviderDomain *domain = [[NSFileProviderDomain alloc] initWithIdentifier:[self.class domainIdentifierForConnection:conn]
                                                                        displayName:[self.class displayNameForConnection:conn]];
    if (@available(iOS 18.0, *)) {
        // Seafile has no client-side trash: a delete in Files must reach the
        // extension as deleteItem, never as a move under the trash container
        // (which the extension cannot serve and would answer CannotSynchronize).
        domain.supportsSyncingTrash = NO;
    }
    return domain;
}

/// A registered domain whose properties differ from what this build wants
/// (a domain registered by an older build, say).
- (BOOL)domainNeedsUpdate:(NSFileProviderDomain *)registered wanted:(NSFileProviderDomain *)wanted
{
    if (![registered.displayName isEqualToString:wanted.displayName]) return YES;
    if (@available(iOS 18.0, *)) {
        if (registered.supportsSyncingTrash != wanted.supportsSyncingTrash) return YES;
    }
    return NO;
}

#pragma mark - Lifecycle

/// keepStore: the account still exists (Touch ID turned on); its favorites,
/// tags and identifiers come back when the domain is registered again.
- (void)removeDomain:(NSFileProviderDomain *)domain keepStore:(BOOL)keepStore completion:(void (^)(NSError * _Nullable))completion
{
    NSString *identifier = domain.identifier;
    // The main app stops writing the store before the domain goes away.
    [self.domainObserver fileProviderDomainWillDeactivate:identifier];
    [self invalidatePendingSignalsForDomainIdentifier:identifier];
    // RemoveAll is the only mode iOS offers (PreserveDirtyUserData and
    // PreserveDownloadedUserData are macOS-only), so removing a domain always
    // discards the system's replica -- including a file the user edited in
    // Files that has not been uploaded yet. That is why keepStore:YES only
    // keeps this side's store: there is no way to keep the other side's.
    [NSFileProviderManager removeDomain:domain
                                   mode:NSFileProviderDomainRemovalModeRemoveAll
                      completionHandler:^(NSURL * _Nullable preservedLocation, NSError * _Nullable error) {
        if (error) {
            Warning("removeDomain %@ failed: %@", identifier, error);
            // Still registered: writing its store is fine again.
            [self.domainObserver fileProviderDomainDidActivate:identifier];
        } else {
            Debug("removed file provider domain %@ (store %@)", identifier, keepStore ? @"kept" : @"deleted");
            if (!keepStore) {
                // The next domain op (the same account added back, say) must
                // not run before the old store is gone.
                [self removeStoreForDomainIdentifier:identifier completion:^{
                    if (completion) completion(nil);
                }];
                return;
            }
        }
        if (completion) completion(error);
    }];
}

- (void)addDomain:(NSFileProviderDomain *)domain completion:(void (^)(NSError * _Nullable))completion
{
    [NSFileProviderManager addDomain:domain completionHandler:^(NSError * _Nullable error) {
        if (error) {
            Warning("addDomain %@ failed: %@", domain.identifier, error);
        } else {
            Debug("added file provider domain %@ (%@)", domain.identifier, domain.displayName);
            [self.domainObserver fileProviderDomainDidActivate:domain.identifier];
        }
        if (completion) completion(error);
    }];
}

/// Deletes the store files. With an observer (the main app's indexer) the
/// deletion waits until the observer can no longer write the store, so a
/// queued write cannot bring it back as an empty file.
- (void)removeStoreForDomainIdentifier:(NSString *)identifier completion:(nullable dispatch_block_t)completion
{
    dispatch_block_t removeStore = ^{
        NSURL *url = [SeafFPIdentifier storeURLForDomainIdentifier:identifier];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *suffix in @[@"", @"-wal", @"-shm", @"-journal"]) {
            NSString *path = [url.path stringByAppendingString:suffix];
            if ([fm fileExistsAtPath:path]) {
                [fm removeItemAtPath:path error:nil];
            }
        }
        if (completion) completion();
    };
    id<SeafFileProviderDomainObserver> observer = self.domainObserver;
    if (observer) {
        [observer fileProviderDomainWillRemoveStore:identifier removeStore:removeStore];
    } else {
        removeStore();
    }
}

#pragma mark - Serialized mutations

/// Domain mutations run one at a time. Each op is handed a `done` to call when
/// the NSFileProviderManager call it made has answered.
- (void)enqueueDomainOp:(void (^)(dispatch_block_t done))op
{
    @synchronized (self) {
        [self.domainOps addObject:[op copy]];
        if (self.domainOpRunning) return;
        self.domainOpRunning = YES;
    }
    [self runNextDomainOp];
}

- (void)runNextDomainOp
{
    void (^op)(dispatch_block_t) = nil;
    @synchronized (self) {
        if (self.domainOps.count == 0) {
            self.domainOpRunning = NO;
            return;
        }
        op = self.domainOps.firstObject;
        [self.domainOps removeObjectAtIndex:0];
    }
    __weak typeof(self) weakSelf = self;
    op(^{
        [weakSelf runNextDomainOp];
    });
}

- (void)ensureDomainForConnection:(SeafConnection *)conn completion:(void (^)(NSError * _Nullable))completion
{
    // What the account looks like now decides what this op does; ops then run
    // in the order they were asked for.
    NSFileProviderDomain *domain = [self domainForConnection:conn];
    BOOL wants = [self.class connectionWantsDomain:conn];
    if (!wants) {
        [self.domainObserver fileProviderDomainWillDeactivate:domain.identifier];
        [self invalidatePendingSignalsForDomainIdentifier:domain.identifier];
    }
    [self enqueueDomainOp:^(dispatch_block_t done) {
        [NSFileProviderManager getDomainsWithCompletionHandler:^(NSArray<NSFileProviderDomain *> *domains, NSError *error) {
            void (^finish)(NSError *) = ^(NSError *finishError) {
                if (completion) completion(finishError);
                done();
            };
            if (error) {
                Warning("getDomains failed: %@", error);
                finish(error);
                return;
            }
            NSFileProviderDomain *existing = nil;
            for (NSFileProviderDomain *d in domains) {
                if ([d.identifier isEqualToString:domain.identifier]) {
                    existing = d;
                    break;
                }
            }
            if (wants && !existing) {
                [self addDomain:domain completion:finish];
            } else if (wants && [self domainNeedsUpdate:existing wanted:domain]) {
                // Display name changed (account info fetched after login, or the
                // user renamed the account on the server): update in place.
                [self addDomain:domain completion:finish];
            } else if (!wants && existing) {
                [self removeDomain:existing keepStore:YES completion:finish];
            } else {
                if (wants && existing) {
                    [self.domainObserver fileProviderDomainDidActivate:domain.identifier];
                } else if (!wants) {
                    [self.domainObserver fileProviderDomainWillDeactivate:domain.identifier];
                    [self invalidatePendingSignalsForDomainIdentifier:domain.identifier];
                }
                finish(nil);
            }
        }];
    }];
}

- (void)removeDomainForConnection:(SeafConnection *)conn completion:(void (^)(NSError * _Nullable))completion
{
    NSFileProviderDomain *domain = [self domainForConnection:conn];
    [self.domainObserver fileProviderDomainWillDeactivate:domain.identifier];
    [self invalidatePendingSignalsForDomainIdentifier:domain.identifier];
    [self enqueueDomainOp:^(dispatch_block_t done) {
        [NSFileProviderManager getDomainsWithCompletionHandler:^(NSArray<NSFileProviderDomain *> *domains, NSError *error) {
            void (^finish)(NSError *) = ^(NSError *finishError) {
                if (completion) completion(finishError);
                done();
            };
            if (error) {
                // Unknown state: leave the store alone, the next reconcile retries.
                Warning("getDomains failed: %@", error);
                finish(error);
                return;
            }
            NSFileProviderDomain *existing = nil;
            for (NSFileProviderDomain *d in domains) {
                if ([d.identifier isEqualToString:domain.identifier]) {
                    existing = d;
                    break;
                }
            }
            if (existing) {
                [self removeDomain:existing keepStore:NO completion:finish];
            } else {
                [self removeStoreForDomainIdentifier:domain.identifier completion:^{
                    finish(nil);
                }];
            }
        }];
    }];
}

- (void)reconcileDomainsWithConnections:(NSArray<SeafConnection *> *)conns completion:(void (^)(void))completion
{
    // Snapshot on the caller's thread: conns is the live array SeafGlobal adds
    // to and removes from on the main thread, and copying it from a getDomains
    // callback on another thread is a crash. Anything saved after this point is
    // picked up by the ensureDomain op that saving it queues.
    NSArray<SeafConnection *> *accounts = [conns copy];
    [self enqueueDomainOp:^(dispatch_block_t done) {
        NSMutableDictionary<NSString *, NSFileProviderDomain *> *wanted = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *known = [NSMutableSet set];   // every account, domain or not
        for (SeafConnection *conn in accounts) {
            NSFileProviderDomain *domain = [self domainForConnection:conn];
            [known addObject:domain.identifier];
            if ([self.class connectionWantsDomain:conn]) {
                wanted[domain.identifier] = domain;
            }
        }
        [NSFileProviderManager getDomainsWithCompletionHandler:^(NSArray<NSFileProviderDomain *> *domains, NSError *error) {
            void (^finish)(void) = ^{
                if (completion) completion();
                done();
            };
            if (error) {
                Warning("getDomains failed: %@", error);
                dispatch_async(dispatch_get_main_queue(), finish);
                return;
            }
            dispatch_group_t group = dispatch_group_create();
            NSMutableSet<NSString *> *present = [NSMutableSet set];
            for (NSFileProviderDomain *d in domains) {
                if ([SeafFPIdentifier isSeafileDomainIdentifier:d.identifier] && wanted[d.identifier]) {
                    [present addObject:d.identifier];
                    if ([self domainNeedsUpdate:d wanted:wanted[d.identifier]]) {
                        // addDomain with an existing identifier updates the
                        // domain in place (display name, trash handling).
                        dispatch_group_enter(group);
                        [self addDomain:wanted[d.identifier] completion:^(NSError *addError) {
                            dispatch_group_leave(group);
                        }];
                    } else {
                        [self.domainObserver fileProviderDomainDidActivate:d.identifier];
                    }
                    continue;
                }
                // Foreign identifiers (old experiments) lose their store; an account
                // that merely turned Touch ID on keeps it.
                BOOL keepStore = [known containsObject:d.identifier];
                dispatch_group_enter(group);
                [self removeDomain:d keepStore:keepStore completion:^(NSError *removeError) {
                    dispatch_group_leave(group);
                }];
            }
            for (NSString *identifier in wanted) {
                if ([present containsObject:identifier]) continue;
                dispatch_group_enter(group);
                [self addDomain:wanted[identifier] completion:^(NSError *addError) {
                    dispatch_group_leave(group);
                }];
            }
            dispatch_group_notify(group, dispatch_get_main_queue(), finish);
        }];
    }];
}

#pragma mark - Signals

- (void)startObservingChangeNotifications
{
    if (self.observingChanges) return;
    self.observingChanges = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(retryPendingSignals:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [self retryPendingSignals:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleChangeNotification:)
                                                 name:SeafFileProviderShouldSignalNotification
                                               object:nil];
}

- (void)handleChangeNotification:(NSNotification *)note
{
    SeafConnection *conn = [note.object isKindOfClass:[SeafConnection class]] ? note.object : nil;
    if (!conn) return;
    NSString *type = note.userInfo[SeafFileProviderSignalTypeKey];
    if ([type isEqualToString:SeafFileProviderSignalTypeAccount]) {
        // Account info (display name) arrived or changed: only the domain's
        // display name may need updating, the contents did not change.
        [self ensureDomainForConnection:conn completion:nil];
        return;
    }
    if ([type isEqualToString:SeafFileProviderSignalTypeRoot]) {
        [self signalRootForConnection:conn];
    } else {
        [self signalWorkingSetForConnection:conn];
    }
}

// Only the working set can be signalled for a replicated extension (other
// container identifiers are ignored by the system), so every signal ends up
// there; the extension re-lists the library list and member directories.
- (void)invalidatePendingSignalsForDomainIdentifier:(NSString *)identifier
{
    @synchronized (self.pendingSignals) {
        self.signalGenerations[identifier] = @([self.signalGenerations[identifier] unsignedLongLongValue] + 1);
        [self.pendingSignals removeObjectForKey:identifier];
        [self.signalRetries removeObjectForKey:identifier];
    }
}

- (BOOL)signalGeneration:(uint64_t)generation isActiveFor:(NSString *)identifier
{
    @synchronized (self.pendingSignals) { return [self.signalGenerations[identifier] unsignedLongLongValue] == generation; }
}

- (void)signalContainer:(NSFileProviderItemIdentifier)container forConnection:(SeafConnection *)conn
{
    if (![self.class connectionWantsDomain:conn]) return;
#if defined(SEAFILE_APP)
    if (![SeafGlobal.sharedObject.conns containsObject:conn]) return;
#endif
    NSFileProviderDomain *domain = [self domainForConnection:conn];
    uint64_t generation;
    @synchronized (self.pendingSignals) { generation = [self.signalGenerations[domain.identifier] unsignedLongLongValue]; }
    dispatch_async(self.signalQueue, ^{
        if (![self signalGeneration:generation isActiveFor:domain.identifier]) return;
#if defined(SEAFILE_APP)
        SeafFPStore *store = [SeafFPStore openExistingStoreForDomainIdentifier:domain.identifier];
        [store requestWorkingSetSignal];
        [store close];
#endif
        [self queueSignalForDomain:domain generation:generation delay:kSeafFPSignalCoalesceInterval];
    });
}

/// Called on signalQueue. Persistence has completed before a background flush
/// crosses the same queue, so the background task covers both commit and send.
- (void)queueSignalForDomain:(NSFileProviderDomain *)domain generation:(uint64_t)generation delay:(NSTimeInterval)delay
{
    @synchronized (self.pendingSignals) {
        if (![self signalGeneration:generation isActiveFor:domain.identifier] || self.pendingSignals[domain.identifier]) return;
        self.pendingSignals[domain.identifier] = domain;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.signalQueue, ^{
        if ([self signalGeneration:generation isActiveFor:domain.identifier]) [self sendQueuedSignalForDomainIdentifier:domain.identifier completion:nil];
    });
}

- (void)sendPendingSignalForDomainIdentifier:(NSString *)identifier completion:(nullable dispatch_block_t)completion
{
    dispatch_async(self.signalQueue, ^{ [self sendQueuedSignalForDomainIdentifier:identifier completion:completion]; });
}

- (void)sendQueuedSignalForDomainIdentifier:(NSString *)identifier completion:(nullable dispatch_block_t)completion
{
    NSFileProviderDomain *domain;
    uint64_t generation;
    @synchronized (self.pendingSignals) {
        domain = self.pendingSignals[identifier];
        generation = [self.signalGenerations[identifier] unsignedLongLongValue];
        [self.pendingSignals removeObjectForKey:identifier];
    }
    if (!domain) { if (completion) completion(); return; }
    long long ticket = 0;
#if defined(SEAFILE_APP)
    SeafFPStore *store = [SeafFPStore openExistingStoreForDomainIdentifier:identifier];
    ticket = [store pendingWorkingSetSignalTicket];
    [store close];
#else
    (void)ticket;
#endif
    void (^finished)(NSError *) = ^(NSError *error) {
        dispatch_async(self.signalQueue, ^{
            if (![self signalGeneration:generation isActiveFor:identifier]) { if (completion) completion(); return; }
            BOOL completed = error == nil;
#if defined(SEAFILE_APP)
            SeafFPStore *current = [SeafFPStore openExistingStoreForDomainIdentifier:identifier];
            if (completed && ticket > 0) completed = [current completeWorkingSetSignalTicket:ticket];
            [current close];
#endif
            if (!completed) {
                NSUInteger retry;
                @synchronized (self.pendingSignals) {
                    retry = [self.signalRetries[identifier] unsignedIntegerValue] + 1;
                    self.signalRetries[identifier] = @(retry);
                }
                Debug("signal working set for domain %@ failed: %@", identifier, error);
                [self queueSignalForDomain:domain generation:generation delay:MIN(60.0, (double)(1ULL << MIN(retry - 1, (NSUInteger)6)))];
            } else {
                @synchronized (self.pendingSignals) { [self.signalRetries removeObjectForKey:identifier]; }
            }
            if (completion) completion();
        });
    };
    NSFileProviderManager *manager = [NSFileProviderManager managerForDomain:domain];
    if (!manager) { finished([NSError errorWithDomain:NSFileProviderErrorDomain code:NSFileProviderErrorCannotSynchronize userInfo:nil]); return; }
    [manager signalEnumeratorForContainerItemIdentifier:NSFileProviderWorkingSetContainerItemIdentifier completionHandler:finished];
}

- (void)retryPendingSignals:(NSNotification *)notification
{
#if defined(SEAFILE_APP)
    for (SeafConnection *conn in [SeafGlobal.sharedObject.conns copy]) {
        if (![self.class connectionWantsDomain:conn]) continue;
        NSFileProviderDomain *domain = [self domainForConnection:conn];
        uint64_t generation;
        @synchronized (self.pendingSignals) { generation = [self.signalGenerations[domain.identifier] unsignedLongLongValue]; }
        dispatch_async(self.signalQueue, ^{
            if (![self signalGeneration:generation isActiveFor:domain.identifier]) return;
            SeafFPStore *store = [SeafFPStore openExistingStoreForDomainIdentifier:domain.identifier];
            BOOL pending = [store pendingWorkingSetSignalTicket] > 0;
            [store close];
            if (pending) [self queueSignalForDomain:domain generation:generation delay:0];
        });
    }
#endif
}

- (void)flushPendingSignals
{
    [self flushPendingSignalsWithCompletion:nil];
}

- (void)flushPendingSignalsWithCompletion:(dispatch_block_t)completion
{
    dispatch_async(self.signalQueue, ^{ [self flushQueuedSignalsWithCompletion:completion]; });
}

- (void)flushQueuedSignalsWithCompletion:(dispatch_block_t)completion
{
    NSArray<NSString *> *identifiers = nil;
    @synchronized (self.pendingSignals) {
        identifiers = self.pendingSignals.allKeys;
    }
    if (identifiers.count == 0) {
        if (completion) completion();
        return;
    }
#if defined(SEAFILE_APP)
    UIApplication *app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    NSObject *token = [NSObject new];
    void (^endTask)(void) = ^{
        UIBackgroundTaskIdentifier ending = UIBackgroundTaskInvalid;
        @synchronized (token) {
            ending = bgTask;
            bgTask = UIBackgroundTaskInvalid;
        }
        if (ending != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:ending];
        }
    };
    @synchronized (token) {
        bgTask = [app beginBackgroundTaskWithName:@"SeafFPSignalFlush" expirationHandler:^{
            endTask();
        }];
    }
#else
    void (^endTask)(void) = ^{};
#endif
    dispatch_group_t group = dispatch_group_create();
    for (NSString *identifier in identifiers) {
        dispatch_group_enter(group);
        [self sendQueuedSignalForDomainIdentifier:identifier completion:^{
            dispatch_group_leave(group);
        }];
    }
    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (completion) completion();
        endTask();
    });
}

- (void)signalWorkingSetForConnection:(SeafConnection *)conn
{
    [self signalContainer:NSFileProviderWorkingSetContainerItemIdentifier forConnection:conn];
}

- (void)signalRootForConnection:(SeafConnection *)conn
{
    [self signalContainer:NSFileProviderRootContainerItemIdentifier forConnection:conn];
}

- (void)signalWorkingSetForConnections:(NSArray<SeafConnection *> *)conns
{
    for (SeafConnection *conn in conns) {
        [self signalWorkingSetForConnection:conn];
    }
}

#pragma mark - Legacy cleanup

- (void)cleanupLegacyStorageIfNeeded
{
    if ([[SeafStorage.sharedObject objectForKey:kSeafFPLegacyStorageCleaned] boolValue]) {
        return;
    }
    NSURL *group = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:SEAFILE_SUITE_NAME];
    NSURL *legacy = [group URLByAppendingPathComponent:kSeafFPLegacyStorageDirectory isDirectory:YES];
    NSError *error = nil;
    if ([[NSFileManager defaultManager] fileExistsAtPath:legacy.path]) {
        if (![[NSFileManager defaultManager] removeItemAtURL:legacy error:&error]) {
            Warning("Cannot remove legacy file provider storage: %@", error);
            return;
        }
        Debug("Removed legacy file provider storage at %@", legacy.path);
    }
    [SeafStorage.sharedObject setObject:@YES forKey:kSeafFPLegacyStorageCleaned];
}

@end
