//
//  SeafConnection.m
//  seafile
//
//  Created by Wang Wei on 10/11/12.
//  Copyright (c) 2012 Seafile Ltd. All rights reserved.
//

#import "SeafConnection.h"
#import "SeafRepos.h"
#import "SeafDir.h"
#import "SeafAvatar.h"
#import "SeafUploadFile.h"
#import "SeafFile.h"
#import "SeafStorage.h"
#import "SeafDataTaskManager.h"
#import "ExtentedString.h"
#import "NSData+Encryption.h"
#import "Debug.h"
#import "SeafResumableUploadStore.h"
#import "Utils.h"
#import "Version.h"
#import "SeafPhotoAsset.h"
#import "SeafRealmManager.h"
#import "SeafFile.h"
#import "SeafRealmManager.h"
#import "SeafFileOperationManager.h"
#import "SeafUploadFileModel.h"
#import "SeafConstants.h"
#import "SeafFilesAccess.h"
#import "SeafRetryBackoff.h"
#import "SeafCacheManager.h"
#import "SeafCacheManager+Thumb.h"

enum {
    FLAG_LOCAL_DECRYPT = 0x1,
};

NSNotificationName const SeafServerInfoUpdatedNotification = @"SeafServerInfoUpdated";
NSNotificationName const SeafPhotoBackupPreparationChangedNotification = @"SeafPhotoBackupPreparationChanged";

#define CAMERA_UPLOADS_DIR @"Camera Uploads"

#define KEY_STARREDFILES @"STARREDFILES"
#define TAGDATA @"TagData"

static SecTrustRef AFUTTrustWithCertificate(SecCertificateRef certificate) {
    NSArray *certs  = [NSArray arrayWithObject:(__bridge id)(certificate)];

    SecPolicyRef policy = SecPolicyCreateBasicX509();
    SecTrustRef trust = NULL;
    SecTrustCreateWithCertificates((__bridge CFTypeRef)(certs), policy, &trust);
    CFRelease(policy);

    return trust;
}

static NSArray * AFCertificateTrustChainForServerTrust(SecTrustRef serverTrust) {
    CFIndex certificateCount = SecTrustGetCertificateCount(serverTrust);
    NSMutableArray *trustChain = [NSMutableArray arrayWithCapacity:(NSUInteger)certificateCount];

    for (CFIndex i = 0; i < certificateCount; i++) {
        SecCertificateRef certificate = SecTrustGetCertificateAtIndex(serverTrust, i);
        [trustChain addObject:(__bridge_transfer NSData *)SecCertificateCopyData(certificate)];
    }

    return [NSArray arrayWithArray:trustChain];
}

static AFSecurityPolicy *SeafPolicyFromCert(SecCertificateRef cert)
{
    if (!cert) return nil;
    AFSecurityPolicy *policy = [AFSecurityPolicy policyWithPinningMode:AFSSLPinningModePublicKey];
    policy.allowInvalidCertificates = YES;
    policy.validatesDomainName = NO;
    SecTrustRef clientTrust = AFUTTrustWithCertificate(cert);
    if (!clientTrust) return nil;
    NSArray * certificates = AFCertificateTrustChainForServerTrust(clientTrust);
    CFRelease(clientTrust);
    [policy setPinnedCertificates:[NSSet setWithArray:certificates]];
    return policy;
}
static AFSecurityPolicy *SeafPolicyFromFile(NSString *path)
{
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        Debug("cert file %@ not exist", path);
        return nil;
    } else
        Debug("Load cert file from %@", path);
    NSData *certData = [NSData dataWithContentsOfFile:path];
    if (!certData) {
        Warning("Failed to read cert file %@", path);
        return nil;
    }
    SecCertificateRef cert = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)(certData));
    if (!cert) {
        Warning("Cert file %@ is not a valid DER certificate", path);
        return nil;
    }
    AFSecurityPolicy *policy = SeafPolicyFromCert(cert);
    CFRelease(cert);
    return policy;
}

BOOL SeafServerTrustIsValid(SecTrustRef serverTrust) {
    CFErrorRef error = NULL;
    BOOL isValid = SecTrustEvaluateWithError(serverTrust, &error);
    if (error) {
        CFRelease(error);
    }
    return isValid;
}

static AFHTTPRequestSerializer <AFURLRequestSerialization> * _requestSerializer;
@interface SeafConnection ()

@property NSMutableSet *starredFiles;
@property AFSecurityPolicy *policy;
@property NSDate *avatarLastUpdate;
@property NSMutableDictionary *settings;

@property BOOL inCheckCert;

@property SeafDir *syncDir;
@property (readonly) id<SeafCacheProvider> cacheProvider;

// The camera upload folder could not be resolved (library gone, folder cannot
// be created): the periodic check asks again, each time after a longer wait
// (SeafRetryBackoff). Guarded by the backup tool's scan generation monitor.
@property (nonatomic, assign) NSUInteger syncDirCheckFailures;
@property (nonatomic, strong, nullable) NSDate *syncDirCheckNotBefore;
@property (nonatomic, strong, nullable) NSObject *syncDirCheckToken;
@property (nonatomic, assign) NSUInteger syncDirCheckGeneration;
// The last round of library password refreshes a 400 response started.
@property (nonatomic, strong, nullable) NSDate *lastBadRequestPasswordRefresh;

@property (readonly) NSString *platformVersion;
@property (readonly) NSString *tagDataKey;

@property (nonatomic, assign) NSUInteger authGeneration;
@property (nonatomic, strong) AFHTTPSessionManager *thumbSessionMgr;

@end

@implementation SeafConnection
@synthesize address = _address;
@synthesize info = _info;
@synthesize token = _token;
@synthesize loginDelegate = _loginDelegate;
@synthesize rootFolder = _rootFolder;
@synthesize starredFiles = _starredFiles;
@synthesize policy = _policy;
@synthesize loginMgr = _loginMgr;
@synthesize localUploadDir = _localUploadDir;
@synthesize platformVersion = _platformVersion;
@synthesize accountIdentifier = _accountIdentifier;
@synthesize tagDataKey = _tagDataKey;

- (id)initWithUrl:(NSString *)url cacheProvider:(id<SeafCacheProvider>)cacheProvider
{
    if (self = [super init]) {
        self.address = url;
        _rootFolder = [[SeafRepos alloc] initWithConnection:self];
        _info = [[NSMutableDictionary alloc] init];
        _avatarLastUpdate = [NSDate dateWithTimeIntervalSince1970:0];
        _syncDir = nil;
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration defaultSessionConfiguration];
#ifdef Debug
//        configuration.protocolClasses = @[NSClassFromString(@"SeafURLProtocol")];
#endif
        //configuration.TLSMaximumSupportedProtocol = kTLSProtocol12;
        configuration.TLSMinimumSupportedProtocol = kTLSProtocol1;
        // Inject a Seafile-specific User-Agent so all API requests are identifiable on the server side.
        NSString *_appVer = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"] ?: @"unknown";
        configuration.HTTPAdditionalHeaders = @{ @"User-Agent": [NSString stringWithFormat:@"Seafile iOS/%@", _appVer] };
        _sessionMgr = [[AFHTTPSessionManager alloc] initWithBaseURL:[NSURL URLWithString:self.address] sessionConfiguration:configuration];
        _sessionMgr.responseSerializer = [AFJSONResponseSerializer serializerWithReadingOptions:NSJSONReadingAllowFragments];
        
        //fix "NSLocalizedDescription=Request failed: unacceptable content-type: text/plain} "
        NSMutableSet *newTypes = [NSMutableSet setWithSet:_sessionMgr.responseSerializer.acceptableContentTypes];        //"text/javascript","application/json","text/json"
        [newTypes addObject:@"text/plain"];
        _sessionMgr.responseSerializer.acceptableContentTypes = newTypes;

        // Isolate thumbnail downloads on a dedicated session so slow document/video
        // thumbnail generation cannot starve directory, download, or upload connections.
        NSURLSessionConfiguration *thumbConfiguration = [NSURLSessionConfiguration defaultSessionConfiguration];
        thumbConfiguration.TLSMinimumSupportedProtocol = kTLSProtocol1;
        thumbConfiguration.HTTPAdditionalHeaders = @{ @"User-Agent": [NSString stringWithFormat:@"Seafile iOS/%@", _appVer] };
        thumbConfiguration.HTTPMaximumConnectionsPerHost = 4;
        _thumbSessionMgr = [[AFHTTPSessionManager alloc] initWithBaseURL:[NSURL URLWithString:self.address] sessionConfiguration:thumbConfiguration];
        _thumbSessionMgr.responseSerializer = [AFHTTPResponseSerializer serializer];
        dispatch_queue_attr_t thumbQueueAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _thumbSessionMgr.completionQueue = dispatch_queue_create("com.seafile.thumb.completion", thumbQueueAttr);

        _authGeneration = 1;
        
        self.policy = [self policyForHost:[self host]];
        _settings = [[NSMutableDictionary alloc] init];
        _inAutoSync = false;
        _cacheProvider = cacheProvider;
    }
    return self;
}

- (id)initWithUrl:(NSString *)url cacheProvider:(id<SeafCacheProvider>)cacheProvider username:(NSString *)username
{
    self = [self initWithUrl:url cacheProvider:cacheProvider];
    if (url) {
        NSString *infoKey = [NSString stringWithFormat:@"%@/%@", url, username];
        NSDictionary *ainfo = [SeafStorage.sharedObject objectForKey:infoKey];
        if (ainfo) {
            _info = [ainfo mutableCopy];
            Debug("Loaded account info from %@: %@", infoKey, ainfo);
            _token = [_info objectForKey:@"token"];
        } else {
            ainfo = [SeafStorage.sharedObject objectForKey:url];
            if (ainfo) {
                _info = [ainfo mutableCopy];
                [SeafStorage.sharedObject removeObjectForKey:url];
                [SeafStorage.sharedObject setObject:ainfo forKey:infoKey];
            }
        }

        NSDictionary *settings = [SeafStorage.sharedObject objectForKey:[NSString stringWithFormat:@"%@/%@/settings", url, username]];
        if (settings)
            _settings = [settings mutableCopy];
        else
            _settings = [[NSMutableDictionary alloc] init];
    }
    _clientIdentityKey = [_info objectForKey:@"identity"];
    if (_clientIdentityKey) {
        _clientCred = [SeafStorage.sharedObject getCredentialForKey:_clientIdentityKey];
        Debug("Load client identity: %@, %@", _clientIdentityKey, self.clientCred);
    }
    
    // One-time setting migrations (must be after _settings is loaded)
    [self migrateUploadHeicSettingIfNeeded];
    
    //Get the latest server info 
    [self getServerInfo:^(bool result) {}];
    if (self.autoClearRepoPasswd) {
        Debug("Clear repo apsswords for %@ %@", url, username);
        [self clearRepoPasswords];
    }
    [_rootFolder loadContent:NO];
    self.photoBackup = [[SeafPhotoBackupTool alloc] initWithConnection:self andLocalUploadDir:self.localUploadDir];
    return self;
}


- (NSString *)platformVersion
{
    if (!_platformVersion) {
        NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
        _platformVersion = [infoDictionary objectForKey:@"DTPlatformVersion"];
    }
    return _platformVersion;
}

- (NSString *)localUploadDir
{
    if (!_localUploadDir) {
        _localUploadDir = [self getAttribute:@"UPLOAD_CACHE_DIR"];
        //rootPath changed after system is restored from backup, copy to uploadsdir will permission denied
        if (!_localUploadDir || ![_localUploadDir containsString:SeafStorage.sharedObject.rootPath]) {
            _localUploadDir = [SeafStorage uniqueDirUnder:SeafStorage.sharedObject.uploadsDir];
            [self setAttribute:_localUploadDir forKey:@"UPLOAD_CACHE_DIR"];
        }
        [Utils checkMakeDir:_localUploadDir];
    }

    return _localUploadDir;
}

- (NSString *)settingsStorageKey
{
    return [self.accountIdentifier stringByAppendingString:@"/settings"];
}

- (void)saveSettings
{
    [SeafStorage.sharedObject setObject:_settings forKey:[self settingsStorageKey]];
}

- (void)clearSettings {
    self.settings = [NSMutableDictionary dictionary];
    [self saveSettings];
}

/// Serializes the read-merge-write below within this process.
+ (NSObject *)settingsWriteLock
{
    static NSObject *lock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [NSObject new];
    });
    return lock;
}

- (void)setAttribute:(id)anObject forKey:(NSString *)aKey
{
    if (!aKey) return;
    [Utils dict:_settings setObject:anObject forKey:aKey];
    // Merge this one key into what is stored now instead of writing back this
    // process's whole snapshot. The extensions keep the settings they loaded at
    // launch, and a late server-info or thumbnail-probe reply there would
    // otherwise put back stale values over the app's changes, touchIdEnabled
    // included (issue #562).
    @synchronized([SeafConnection settingsWriteLock]) {
        NSString *key = [self settingsStorageKey];
        id stored = [SeafStorage.sharedObject objectForKey:key];
        NSMutableDictionary *latest = [stored isKindOfClass:[NSDictionary class]] ? [stored mutableCopy] : [NSMutableDictionary dictionary];
        [Utils dict:latest setObject:anObject forKey:aKey];
        [SeafStorage.sharedObject setObject:latest forKey:key];
    }
}

/// Called once the account is known at sign-in. A connection made by Add Account
/// or Edit starts with empty settings, and setAttribute: no longer overwrites what
/// is stored, so signing in again to an account that is already saved would keep
/// its old settings on disk while this connection showed the defaults: Face ID off
/// in Settings yet the Files app still blocked, and photo backup off until the next
/// launch turned it back on (issue #562). Take the stored settings, keep any key set
/// only in memory, and save those keys too.
- (void)adoptStoredSettings
{
    @synchronized([SeafConnection settingsWriteLock]) {
        NSString *key = [self settingsStorageKey];
        id stored = [SeafStorage.sharedObject objectForKey:key];
        NSMutableDictionary *merged = [stored isKindOfClass:[NSDictionary class]] ? [stored mutableCopy] : [NSMutableDictionary dictionary];
        BOOL addedKeys = NO;
        // Same lock as Utils dict:setObject:forKey:, which setAttribute: uses.
        @synchronized(_settings) {
            for (id aKey in _settings) {
                if ([merged objectForKey:aKey]) continue;
                [merged setObject:[_settings objectForKey:aKey] forKey:aKey];
                addedKeys = YES;
            }
            [_settings setDictionary:merged];
        }
        if (addedKeys) [SeafStorage.sharedObject setObject:merged forKey:key];
    }
}

- (id)getAttribute:(NSString *)aKey
{
    if (!aKey) return nil;
    return [_settings objectForKey:aKey];
}

- (void)setAddress:(NSString *)address
{
    if ([address hasSuffix:@"/"]) {
        _address = [address substringToIndex:address.length-1];
    } else
        _address = address;
}

- (BOOL)authorized
{
    return self.token != nil;
}

- (BOOL)isFeatureEnabled:(NSString *)feature
{
    NSDictionary *serverInfo = [self serverInfo];
    if (!serverInfo)
        return true;
    NSArray *features = [serverInfo objectForKey:@"features"];
    if ([features containsObject:feature])
        return true;
    return false;
}

- (BOOL)isSearchEnabled
{
    return [self isFeatureEnabled:@"file-search"] && [self isFeatureEnabled:@"seafile-pro"];
}

- (NSString *)serverVersion
{
    NSDictionary *serverInfo = self.serverInfo;
    if (!serverInfo)
        return nil;

    return [serverInfo objectForKey:@"version"];
}

- (BOOL)isActivityEnabled
{
    return [self isFeatureEnabled:@"seafile-pro"];
}

- (BOOL)isServerWikiSupported
{
    if (![self serverInfo])
        return false;
    return [self isFeatureEnabled:@"wiki"];
}

- (BOOL)isWikiEnabled
{
    return self.isServerWikiSupported && self.wikiSwitchEnabled;
}

- (BOOL)wikiSwitchEnabled
{
    return [[self getAttribute:@"wikiSwitchEnabled"] booleanValue:false];
}

- (void)setWikiSwitchEnabled:(BOOL)wikiSwitchEnabled
{
    if (self.wikiSwitchEnabled == wikiSwitchEnabled) return;
    [self setAttribute:[NSNumber numberWithBool:wikiSwitchEnabled] forKey:@"wikiSwitchEnabled"];
}

// Compare dotted server versions segment by segment. Each segment keeps only its
// digits and a missing segment counts as 0, so "14.0" and "14.0-dev" both equal
// "14.0.0". NSNumericSearch alone sorts the shorter string first and would send
// such servers to the legacy APIs; the Android client pads the same way.
static NSComparisonResult SeafCompareVersion(NSString *lhs, NSString *rhs)
{
    NSArray<NSString *> *l = [lhs componentsSeparatedByString:@"."];
    NSArray<NSString *> *r = [rhs componentsSeparatedByString:@"."];
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    NSUInteger count = MAX(l.count, r.count);
    for (NSUInteger i = 0; i < count; i++) {
        NSString *ls = i < l.count ? [[l[i] componentsSeparatedByCharactersInSet:nonDigits] componentsJoinedByString:@""] : @"";
        NSString *rs = i < r.count ? [[r[i] componentsSeparatedByCharactersInSet:nonDigits] componentsJoinedByString:@""] : @"";
        long long lv = ls.length ? ls.longLongValue : 0;
        long long rv = rs.length ? rs.longLongValue : 0;
        if (lv < rv) return NSOrderedAscending;
        if (lv > rv) return NSOrderedDescending;
    }
    return NSOrderedSame;
}

static BOOL SeafServerVersionAtLeast(NSString *version, NSString *minVersion)
{
    return version.length > 0 && SeafCompareVersion(version, minVersion) != NSOrderedAscending;
}

- (BOOL)isNewActivitiesApiSupported {
    return SeafServerVersionAtLeast(self.serverVersion, @"7.0.0");
}

- (BOOL)isServerVersionAtLeast:(NSString *)version {
    return SeafServerVersionAtLeast(self.serverVersion, version);
}

static NSString *const kSeafThumbnailServerAvailableKey = @"thumbnailServerAvailable";

- (BOOL)isThumbnailServerAvailable {
    return [[_settings objectForKey:kSeafThumbnailServerAvailableKey] boolValue];
}

- (BOOL)isNewThumbnailApiSupported {
    // 14.0+ serves /thumbnail/{repo}/{size}/{path} itself. Older servers, and dev
    // servers whose reported version is stale, may still route that path to a
    // thumbnail-server, and that is the only component that generates video and
    // sdoc thumbs. Seahub's own legacy api2 endpoint rejects both types, so when
    // the ping probe found a thumbnail-server, prefer its path regardless of version.
    return SeafServerVersionAtLeast(self.serverVersion, @"14.0.0") || self.isThumbnailServerAvailable;
}

// thumbnail-server answers GET /thumbnail/ping with a text body "pong". Seahub has
// no such route (404 or a login page), so only a 200 whose body is exactly "pong"
// counts. A transport failure leaves the stored value alone, so an offline launch
// does not flip a working configuration. Runs whenever server-info is refreshed.
- (void)probeThumbnailServer
{
    NSMutableURLRequest *request = [[self buildRequest:@"/thumbnail/ping" method:@"GET" form:nil] mutableCopy];
    request.timeoutInterval = 10.0;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    __weak typeof(self) weakSelf = self;
    // A plain data task on the manager's session: the manager's JSON response
    // serializer would reject the text body, while the session itself still applies
    // the account's certificate policy through its challenge handler.
    NSURLSessionDataTask *task = [self.sessionMgr.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (error || ![response isKindOfClass:[NSHTTPURLResponse class]]) {
            Debug("thumbnail-server probe got no answer: %@", error);
            return;
        }
        NSString *body = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        body = [body stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL available = ((NSHTTPURLResponse *)response).statusCode == 200 && [body isEqualToString:@"pong"];
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL previous = strongSelf.isThumbnailServerAvailable;
            [strongSelf setAttribute:@(available) forKey:kSeafThumbnailServerAvailableKey];
            if (previous != available) {
                Debug("thumbnail-server %@ at %@", available ? @"detected" : @"not found", strongSelf.address);
            }
        });
    }];
    [task resume];
}

- (NSDictionary *)serverInfo
{
    return [_settings objectForKey:@"serverInfo"];
}

- (void)setServerInfo:(NSDictionary *)info
{
    [self setAttribute:info forKey:@"serverInfo"];
    [[NSNotificationCenter defaultCenter] postNotificationName:SeafServerInfoUpdatedNotification object:self];
}

- (BOOL)isWifiOnly
{
    return [[self getAttribute:@"wifiOnly"] booleanValue:true];
}

- (BOOL)isAutoSync
{
    return [[self getAttribute:@"autoSync"] booleanValue:true];
}

- (BOOL)isVideoSync
{
    return [[self getAttribute:@"videoSync"] booleanValue:true];
}

- (BOOL)isBackgroundSync
{
    return [[self getAttribute:@"backgroundSync"] booleanValue:true];
}

- (BOOL)isFirstTimeSync
{
    return [[self getAttribute:@"firstTimeSync"] booleanValue:false];
}

- (BOOL)autoClearRepoPasswd
{
    return [[self getAttribute:@"autoClearRepoPasswd"] booleanValue:false];
}

- (BOOL)localDecryptionEnabled
{
    return false;
}

- (void)setLocalDecryptionEnabled:(BOOL)localDecryptionEnabled
{
    if (self.localDecryptionEnabled == localDecryptionEnabled) return;
    [self setAttribute:[NSNumber numberWithBool:localDecryptionEnabled] forKey:@"localDecryption"];
}

// Kept under its own key, which only the main app writes (issue #562). Inside
// the settings dictionary an extension's read-merge-write of another key can
// interleave with the app's write and put the old value back: Files then stays
// blocked after Face ID is turned off, or Face ID is silently lost after it is
// turned on. The File Provider extension reads this key too (SeafFPExtension
// isBlockedByTouchId).
- (NSString *)touchIdEnabledKey
{
    return [self.accountIdentifier stringByAppendingString:@"/touchIdEnabled"];
}

- (BOOL)touchIdEnabled
{
    id stored = [SeafStorage.sharedObject objectForKey:[self touchIdEnabledKey]];
    if ([stored respondsToSelector:@selector(boolValue)]) return [stored boolValue];
    // Not changed since this key was introduced: the copy in settings.
    return [[self getAttribute:@"touchIdEnabled"] booleanValue:false];
}

- (void)setTouchIdEnabled:(BOOL)touchIdEnabled
{
    if (self.touchIdEnabled == touchIdEnabled) return;
    // Files access is a sub-option of Face ID and always restarts at NO. The order
    // keeps what another process may read between the two writes no looser than
    // the state before or after: clear first when turning on, last when turning off.
    if (touchIdEnabled) self.allowFilesAppWithTouchId = NO;
    [SeafStorage.sharedObject setObject:@(touchIdEnabled) forKey:[self touchIdEnabledKey]];
    // Versions before the separate key read only this copy: keep it current so
    // the choice survives a downgrade. Nothing in this version reads it once the
    // separate key exists.
    [self setAttribute:@(touchIdEnabled) forKey:@"touchIdEnabled"];
    if (!touchIdEnabled) self.allowFilesAppWithTouchId = NO;
}

- (void)setAutoClearRepoPasswd:(BOOL)autoClearRepoPasswd
{
    if (self.autoClearRepoPasswd == autoClearRepoPasswd) return;
    [self setAttribute:[NSNumber numberWithBool:autoClearRepoPasswd] forKey:@"autoClearRepoPasswd"];

}
- (void)setAutoSync:(BOOL)autoSync
{
    if (self.isAutoSync == autoSync) return;
    [self setAttribute:[NSNumber numberWithBool:autoSync] forKey:@"autoSync"];
    [self setFirstTimeSync:true];
    if (!autoSync) {
        // Turning auto upload off while paused is no state change for checkAutoSync
        // (the stop path already ran for the pause and skipped the cache cleanup),
        // so clear the staged backup files here.
        BOOL wasPaused = self.photoBackupPaused;
        [SeafStorage.sharedObject removeObjectForKey:[self photoBackupPausedKey]];
        if (wasPaused && !_inAutoSync) {
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                [self clearUploadCache];
            });
        }
    }
}

// Kept outside the settings dictionary: extensions save their own stale copy of
// that dictionary, which would silently undo a pause made in the main app.
- (NSString *)photoBackupPausedKey
{
    return [self.accountIdentifier stringByAppendingString:@"/photoBackupPaused"];
}

- (BOOL)photoBackupPaused
{
    return [[SeafStorage.sharedObject objectForKey:[self photoBackupPausedKey]] boolValue];
}

- (void)setPhotoBackupPaused:(BOOL)photoBackupPaused
{
    if (self.photoBackupPaused == photoBackupPaused) return;
    @synchronized (self.photoBackup) {
        [SeafStorage.sharedObject setObject:@(photoBackupPaused) forKey:[self photoBackupPausedKey]];
        // Invalidate immediately, even when resume is tapped before the queued pause runs.
        if (photoBackupPaused) _syncDirCheckToken = nil;
    }
    // Apply each transition off the main thread so scanStartLock never stalls UI switches.
    dispatch_async([SeafConnection autoSyncQueue], ^{
        if (photoBackupPaused) {
            [self.photoBackup invalidateUploadPreparation];
        }
        [self checkAutoSyncWithPausedState:photoBackupPaused];
    });
}

// Kept outside the settings dictionary for the same reason as photoBackupPaused:
// extensions save their own stale copy of that dictionary.
- (NSString *)allowFilesAppWithTouchIdKey
{
    return [self.accountIdentifier stringByAppendingString:@"/allowFilesAppWithTouchId"];
}

- (BOOL)allowFilesAppWithTouchId
{
    return SeafFilesAccessOptIn([SeafStorage.sharedObject objectForKey:[self allowFilesAppWithTouchIdKey]]);
}

- (void)setAllowFilesAppWithTouchId:(BOOL)allow
{
    if (self.allowFilesAppWithTouchId == allow) return;
    if (allow) {
        [SeafStorage.sharedObject setObject:@YES forKey:[self allowFilesAppWithTouchIdKey]];
    } else {
        [SeafStorage.sharedObject removeObjectForKey:[self allowFilesAppWithTouchIdKey]];
    }
}

// One serial queue for every account: a quick pause / resume pair finishes in
// order, and a settings change cannot run checkAutoSync concurrently with them.
+ (dispatch_queue_t)autoSyncQueue
{
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.seafile.photoBackupPause", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

- (void)scheduleCheckAutoSync
{
    dispatch_async([SeafConnection autoSyncQueue], ^{
        [self checkAutoSync];
    });
}

- (void)setVideoSync:(BOOL)videoSync
{
    if (self.isVideoSync == videoSync) return;
    [self updatePhotoBackupSetting:@(videoSync) forKey:@"videoSync"];
}

- (void)updatePhotoBackupSetting:(NSNumber *)value forKey:(NSString *)key
{
    [self setAttribute:value forKey:key];
    SeafPhotoBackupTool *backup = self.photoBackup;
    if (!backup) {
        return;
    }
    dispatch_async([SeafConnection autoSyncQueue], ^{
        [backup restartUploadPreparationAfterSettingsChange:^{}];
    });
}

- (void)setWifiOnly:(BOOL)wifiOnly
{
    if (self.wifiOnly == wifiOnly) return;
    [self setAttribute:[NSNumber numberWithBool:wifiOnly] forKey:@"wifiOnly"];
}

- (void)setBackgroundSync:(BOOL)backgroundSync
{
    if (self.backgroundSync == backgroundSync) return;
    [self setAttribute:[NSNumber numberWithBool:backgroundSync] forKey:@"backgroundSync"];
}

- (void)setFirstTimeSync:(BOOL)firstTimeSync
{
    if (self.firstTimeSync == firstTimeSync) return;
    [self setAttribute:[NSNumber numberWithBool:firstTimeSync] forKey:@"firstTimeSync"];
}

// ============ Restored old uploadHeicEnabled property ============
- (BOOL)isUploadHeicEnabled {
    return [[self getAttribute:@"uploadHeicEnabled"] booleanValue:false];
}

- (void)setUploadHeicEnabled:(BOOL)uploadHeicEnabled {
    if (self.uploadHeicEnabled == uploadHeicEnabled) return;
    [self setAttribute:[NSNumber numberWithBool:uploadHeicEnabled] forKey:@"uploadHeicEnabled"];
}

// ============ Live Photo / Motion Photo upload setting ============
- (BOOL)isUploadLivePhotoEnabled {
    return [[self getAttribute:@"uploadLivePhotoEnabled"] booleanValue:false];
}

- (void)setUploadLivePhotoEnabled:(BOOL)uploadLivePhotoEnabled {
    if (self.uploadLivePhotoEnabled == uploadLivePhotoEnabled) return;
    [self updatePhotoBackupSetting:@(uploadLivePhotoEnabled) forKey:@"uploadLivePhotoEnabled"];
}
// ============ Static photo JPG format setting ============
// Migration from old "uploadHeicEnabled" key (3.0.9):
// Old semantics: uploadHeicEnabled=YES → keep HEIC, uploadHeicEnabled=NO → convert to JPG
// New semantics: useJpgForStaticPhoto=YES → convert to JPG, NO → keep original format

/// One-time migration: convert old uploadHeicEnabled to new useJpgForStaticPhoto.
/// Call this once during connection initialization after settings are loaded.
- (void)migrateUploadHeicSettingIfNeeded {
    NSObject *newValue = [self getAttribute:@"useJpgForStaticPhoto"];
    if (newValue) {
        return; // Already migrated or explicitly set
    }
    
    NSObject *oldValue = [self getAttribute:@"uploadHeicEnabled"];
    if (oldValue) {
        // Invert: old YES(keep HEIC) → new NO, old NO(convert JPG) → new YES
        BOOL migratedValue = ![oldValue booleanValue:NO];
        [self setAttribute:@(migratedValue) forKey:@"useJpgForStaticPhoto"];
        Debug("Migrated uploadHeicEnabled=%d → useJpgForStaticPhoto=%d", [oldValue booleanValue:NO], migratedValue);
    }
}

- (BOOL)isUseJpgForStaticPhoto {
    NSObject *value = [self getAttribute:@"useJpgForStaticPhoto"];
    if (value) {
        return [value booleanValue:NO];
    }
    // Default: NO (keep original format)
    return NO;
}

- (void)setUseJpgForStaticPhoto:(BOOL)useJpgForStaticPhoto {
    if (self.useJpgForStaticPhoto == useJpgForStaticPhoto) return;
    [self updatePhotoBackupSetting:@(useJpgForStaticPhoto) forKey:@"useJpgForStaticPhoto"];
}
// ============ End of Static photo JPG format setting ============

- (NSString *)autoSyncRepo
{
    return [[self getAttribute:@"autoSyncRepo"] stringValue];
}

- (void)setAutoSyncRepo:(NSString *)repoId
{
    NSString *current = self.autoSyncRepo;
    if (repoId == current || [repoId isEqualToString:current]) {
        return;
    }
    [_photoBackup resetUploadingArray];
    @synchronized (_photoBackup) {
        _syncDir = nil;
        _syncDirCheckToken = nil;
        _syncDirCheckNotBefore = nil;
        _syncDirCheckFailures = 0;
        [self setAttribute:repoId forKey:@"autoSyncRepo"];
        if (repoId) {
            [self setFirstTimeSync:true];
        }
    }
}

- (NSString *)username
{
    return [_info objectForKey:@"username"];
}

- (NSString *)name
{
    return [_info objectForKey:@"name"];
}

- (NSString *)email
{
    return [_info objectForKey:@"email"];
}

- (NSString *)password
{
    return [_info objectForKey:@"password"];
}

- (NSString *)hostForUrl:(NSString *)urlStr
{
    NSURL *url = [NSURL URLWithString:urlStr];
    return url.host;
}
- (NSString *)accountIdentifier {
    if (!_accountIdentifier)  {
        _accountIdentifier = [NSString stringWithFormat:@"%@/%@", self.address, self.username];
    }
    return _accountIdentifier;
}

- (NSString *)host
{
    return [self hostForUrl:self.address];
}

- (NSString *)certPathForHost:(NSString *)host
{
    NSString *filename = [NSString stringWithFormat:@"%@.cer", host];
    NSString *path = [SeafStorage.sharedObject.certsDir stringByAppendingPathComponent:filename];
    return path;
}

- (BOOL)isShibboleth
{
    return [[_info objectForKey:@"isshibboleth"] boolValue];
}

- (long long)quota
{
    return [[_info objectForKey:@"total"] integerValue:0];
}

- (long long)usage
{
    return [[_info objectForKey:@"usage"] integerValue:-1];
}

- (NSString *)uniqueUploadDir
{
    return [SeafStorage uniqueDirUnder:self.localUploadDir];
}

- (NSString *)tagDataKey {
    if (!_tagDataKey) {
        _tagDataKey = [NSString stringWithFormat:@"%@/%@",TAGDATA,self.accountIdentifier];
    }
    return _tagDataKey;
}

- (void)saveRepo:(NSString *)repoId password:(NSString *)password {
    Debug("save repo %@ password %@", repoId, password);
    NSMutableDictionary *repopasswds = [NSMutableDictionary dictionaryWithDictionary:(NSDictionary*)[_info objectForKey:@"repopassword"]];
    if (!repopasswds) {
        repopasswds = [[NSMutableDictionary alloc] init];
    }
    [Utils dict:repopasswds setObject:password forKey:repoId];
    [Utils dict:_info setObject:repopasswds forKey:@"repopassword"];
    
    NSMutableDictionary *repoLastUpdateTsMap = [NSMutableDictionary dictionaryWithDictionary:(NSDictionary*)[_info objectForKey:REPO_LAST_UPDATE_PASSWORD_TIME]];
    if (!repoLastUpdateTsMap) {
        repoLastUpdateTsMap = [[NSMutableDictionary alloc] init];
    }
    [Utils dict:repoLastUpdateTsMap setObject:@([[NSDate date] timeIntervalSince1970]) forKey:repoId];
    [Utils dict:_info setObject:repoLastUpdateTsMap forKey:REPO_LAST_UPDATE_PASSWORD_TIME];
    [self saveAccountInfo];
    // The library appears in (or leaves) the Files app root once its password is known.
    [self notifyFileProviderChange:SeafFileProviderSignalTypeRoot repoId:repoId];
}
- (void)saveRepo:(NSString *_Nonnull)repoId encInfo:(NSDictionary *_Nonnull)encInfo
{
    Debug("save repo %@ enc info %@", repoId, encInfo);
    NSMutableDictionary *repoInfos = [NSMutableDictionary dictionaryWithDictionary:(NSDictionary*)[_info objectForKey:@"repoInfo"]];
    if (!repoInfos) {
        repoInfos = [[NSMutableDictionary alloc] init];
    }

    [Utils dict:repoInfos setObject:encInfo forKey:repoId];
    [Utils dict:_info setObject:repoInfos forKey:@"repoInfo"];
    [self saveAccountInfo];
    [self notifyFileProviderChange:SeafFileProviderSignalTypeRoot repoId:repoId];
}

- (void)notifyFileProviderChange:(NSString *)type repoId:(NSString *)repoId
{
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:(type ?: SeafFileProviderSignalTypeWorkingSet)
                                                                   forKey:SeafFileProviderSignalTypeKey];
    if (repoId.length > 0) {
        info[SeafFileProviderSignalRepoIdKey] = repoId;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:SeafFileProviderShouldSignalNotification object:self userInfo:info];
}

- (NSTimeInterval)getRepoLastRefreshPasswordTime:(NSString *)repoId {
    NSDictionary *repoLastUpdateTsMap = (NSDictionary*)[_info objectForKey:REPO_LAST_UPDATE_PASSWORD_TIME];
    if (repoLastUpdateTsMap) {
        return [[repoLastUpdateTsMap objectForKey:repoId] doubleValue];
    }
    return 0;
}

- (NSDictionary *)getRepoEncInfo:(NSString *)repoId
{
    NSDictionary *repoInfos = (NSDictionary*)[_info objectForKey:@"repoInfo"];
    if (repoInfos)
        return [repoInfos objectForKey:repoId];
    return nil;
}

- (NSString *)getRepoPassword:(NSString *)repoId
{
    NSDictionary *repopasswds = (NSDictionary*)[_info objectForKey:@"repopassword"];
    if (repopasswds)
        return [repopasswds objectForKey:repoId];
    return nil;
}

- (BOOL)reloadRepoPasswordsFromInfo:(NSDictionary *)persisted
{
    if (![persisted isKindOfClass:[NSDictionary class]]) return NO;
    BOOL changed = NO;
    for (NSString *key in @[@"repopassword", @"repoInfo", REPO_LAST_UPDATE_PASSWORD_TIME]) {
        id stored = [persisted objectForKey:key];
        id current = [_info objectForKey:key];
        if (stored == current || [stored isEqual:current]) continue;
        [Utils dict:_info setObject:stored forKey:key];
        if (![key isEqualToString:REPO_LAST_UPDATE_PASSWORD_TIME]) changed = YES;
    }
    return changed;
}

- (AFSecurityPolicy *)policyForHost:(NSString *)host
{
    NSString *path = [self certPathForHost:host];
    return SeafPolicyFromFile(path);
}

- (AFHTTPSessionManager *)loginMgr
{
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.TLSMinimumSupportedProtocol = kTLSProtocol1;
    // Inject a Seafile-specific User-Agent so login requests are identifiable on the server side.
    NSString *_loginAppVer = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"] ?: @"unknown";
    configuration.HTTPAdditionalHeaders = @{ @"User-Agent": [NSString stringWithFormat:@"Seafile iOS/%@", _loginAppVer] };

    AFHTTPSessionManager *manager = [[AFHTTPSessionManager alloc] initWithSessionConfiguration:configuration];
    [manager setSessionDidReceiveAuthenticationChallengeBlock:^NSURLSessionAuthChallengeDisposition(NSURLSession *session, NSURLAuthenticationChallenge *challenge, NSURLCredential *__autoreleasing *credential) {
        if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust]) {
            if (SeafStorage.sharedObject.allowInvalidCert) return NSURLSessionAuthChallengeUseCredential;

            *credential = [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
            BOOL valid = SeafServerTrustIsValid(challenge.protectionSpace.serverTrust);
            Debug("Server cert is valid: %d, delegate=%@, inCheckCert=%d, credential:%@", valid, self.delegate, self.inCheckCert, *credential);
            if (valid) {
                [[NSFileManager defaultManager] removeItemAtPath:[self certPathForHost:challenge.protectionSpace.host] error:nil];
                if ([challenge.protectionSpace.host isEqualToString:self.host]) {
                    SecCertificateRef cer = SecTrustGetCertificateAtIndex(challenge.protectionSpace.serverTrust, 0);
                    self.policy = SeafPolicyFromCert(cer);
                }
                return NSURLSessionAuthChallengeUseCredential;
            } else {
                if (!self.loginDelegate) return NSURLSessionAuthChallengeCancelAuthenticationChallenge;
                @synchronized(self) {
                    if (self.inCheckCert)
                        return NSURLSessionAuthChallengeCancelAuthenticationChallenge;
                    self.inCheckCert = true;
                }
                BOOL yes = [self.loginDelegate authorizeInvalidCert:challenge.protectionSpace];
                NSURLSessionAuthChallengeDisposition dis = yes ? NSURLSessionAuthChallengeUseCredential: NSURLSessionAuthChallengeCancelAuthenticationChallenge;
                if (yes)
                    [self saveCertificate:challenge.protectionSpace];

                self.inCheckCert = false;
                return dis;
            }
        } else if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodClientCertificate]) {
            Debug("Use NSURLAuthenticationMethodClientCertificate");
            if (!self.loginDelegate) return NSURLSessionAuthChallengeCancelAuthenticationChallenge;
            NSData *key = [self.loginDelegate getClientCertPersistentRef:credential];
            if (key == nil){
                return NSURLSessionAuthChallengeCancelAuthenticationChallenge;
            } else {
                self->_clientIdentityKey = key;
                self->_clientCred = *credential;
                [Utils dict:self->_info setObject:key forKey:@"identity"];
                return NSURLSessionAuthChallengeUseCredential;
            }
        } else {
        }
        return NSURLSessionAuthChallengePerformDefaultHandling;
    }];
    return manager;
}

- (AFSecurityPolicy *)policy
{
    return _policy;
}

-(BOOL)validateServerrust:(SecTrustRef)serverTrust withPolicy:(AFSecurityPolicy *)policy forDomain:(NSString *)domain
{
    if (policy) {
        return [policy evaluateServerTrust:serverTrust forDomain:domain];
    } else {
        return SeafServerTrustIsValid(serverTrust);
    }
}

- (void)applyAuthenticationChallengeBlockToManager:(AFHTTPSessionManager *)manager
{
    if (!manager) return;
    __weak typeof(self) weakSelf = self;
    [manager setSessionDidReceiveAuthenticationChallengeBlock:^NSURLSessionAuthChallengeDisposition(NSURLSession *session, NSURLAuthenticationChallenge *challenge, NSURLCredential *__autoreleasing *credential) {
        if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust]) {
            *credential = [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
            if (SeafStorage.sharedObject.allowInvalidCert) return NSURLSessionAuthChallengeUseCredential;
            if ([weakSelf validateServerrust:challenge.protectionSpace.serverTrust withPolicy:weakSelf.policy forDomain:challenge.protectionSpace.host]) {
                return NSURLSessionAuthChallengeUseCredential;
            } else {
                return NSURLSessionAuthChallengeCancelAuthenticationChallenge;
            }
        } else if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodClientCertificate]) {
            if (weakSelf.clientCred != nil) {
                *credential = weakSelf.clientCred;
                return NSURLSessionAuthChallengeUseCredential;
            } else
                return NSURLSessionAuthChallengePerformDefaultHandling;
        }
        return NSURLSessionAuthChallengePerformDefaultHandling;
    }];
}

- (void)setPolicy:(AFSecurityPolicy *)policy
{
    _policy = policy;
    // Deliberately not assigned to _sessionMgr/_thumbSessionMgr.securityPolicy:
    // AFHTTPSessionManager throws when a pinning policy meets a non-https baseURL,
    // and the address can be http while a certificate is still stored for the host.
    // The challenge block below validates every server trust through _policy.
    [self applyAuthenticationChallengeBlockToManager:_sessionMgr];
    [self applyAuthenticationChallengeBlockToManager:_thumbSessionMgr];
}

- (BOOL)localDecrypt
{
    return self.localDecryptionEnabled;
}

- (BOOL)isEncrypted:(NSString *)repoId
{
    SeafRepo *repo = [self getRepo:repoId];
    return repo.encrypted;
}

- (BOOL)isDecrypted:(NSString *)repoId {
    SeafRepo *repo = [self getRepo:repoId];
    return ![repo passwordRequired];
}

- (BOOL)shouldLocalDecrypt:(NSString * _Nonnull)repoId
{
    SeafRepo *repo = [self getRepo:repoId];
    //Debug("Repo %@ encrypted %d version:%d, magic:%@", repoId, repo.encrypted, repo.encVersion, repo.magic);
    return [self localDecrypt] && repo.encrypted;
}

- (void)clearUploadCache
{
    [Utils clearAllFiles:self.localUploadDir];
}

- (void)logout
{
    @synchronized(self) {
        _token = nil;
        _authGeneration += 1;
    }
    [[SeafCacheManager sharedManager] clearThumbAuthBackoffForAccount:self.accountIdentifier];
    [_info removeObjectForKey:@"token"];
    [_info removeObjectForKey:@"password"];
    [_info removeObjectForKey:@"repopassword"];
    [_info removeObjectForKey:@"repoInfo"];
    
    [SeafStorage.sharedObject setObject:_info forKey:self.accountIdentifier];

    [self saveSettings];
    
    // Remove the default account settings
    [SeafStorage.sharedObject removeObjectForKey:@"DEAULT-SERVER"];
    [SeafStorage.sharedObject removeObjectForKey:@"DEAULT-USER"];

    // Files keeps the domain but must learn that the session is gone.
    [self notifyFileProviderChange:SeafFileProviderSignalTypeRoot repoId:nil];
}

- (void)clearAccount
{
    [SeafDataTaskManager.sharedObject removeAccountQueue:self];
    [SeafStorage.sharedObject removeObjectForKey:[self photoBackupPausedKey]];
    [SeafStorage.sharedObject removeObjectForKey:[self allowFilesAppWithTouchIdKey]];
    [SeafStorage.sharedObject removeObjectForKey:[self touchIdEnabledKey]];
    [SeafStorage.sharedObject removeObjectForKey:_address];
    [SeafStorage.sharedObject removeObjectForKey:self.accountIdentifier];
    [SeafStorage.sharedObject removeObjectForKey:[NSString stringWithFormat:@"%@/settings", self.accountIdentifier]];
    [SeafStorage.sharedObject removeObjectForKey:self.tagDataKey];

    NSString *path = [self certPathForHost:[self host]];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    [self clearAccountCache];
    [self clearCache:ENTITY_UPLOAD_PHOTO];
    [[SeafRealmManager shared] clearAllCachedPhotosInAccount:self.accountIdentifier];
}

- (void)saveAccountInfo
{
    Debug("Save account info to %@: %@", self.accountIdentifier, _info);
    [SeafStorage.sharedObject setObject:_info forKey:self.accountIdentifier];
    [SeafStorage.sharedObject synchronize];
}

- (void)getAccountInfo:(void (^)(bool result))handler
{
    [self sendRequest:API_URL"/account/info/"
              success:
     ^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
         NSDictionary *account = JSON;
         Debug("account detail:%@", account);
         [Utils dict:self->_info setObject:[account objectForKey:@"total"] forKey:@"total"];
         [Utils dict:self->_info setObject:[account objectForKey:@"email"] forKey:@"email"];
         [Utils dict:self->_info setObject:[account objectForKey:@"usage"] forKey:@"usage"];
         [Utils dict:self->_info setObject:[account objectForKey:@"name"] forKey:@"name"];
         [Utils dict:self->_info setObject:self.address forKey:@"link"];
         [self saveAccountInfo];
         // The Files app location is named after the display name.
         [self notifyFileProviderChange:SeafFileProviderSignalTypeAccount repoId:nil];
         if (handler) handler(true);
     }
              failure:
     ^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
         if (handler) handler(false);
     }];
}

- (NSMutableURLRequest *)loginRequest:(NSString *)url username:(NSString *)username password:(NSString *)password
{
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[url stringByAppendingString:API_URL"/auth-token/"]]];
    [request setHTTPMethod:@"POST"];
    [request setValue:@"application/x-www-form-urlencoded; charset=UTF-8" forHTTPHeaderField:@"Content-Type"];

    NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
    NSString *version = SEAFILE_VERSION;
    NSString *platform = @"ios";
    NSString *platformName = [infoDictionary objectForKey:@"DTPlatformName"];
    NSString *platformVersion = [infoDictionary objectForKey:@"DTPlatformVersion"];
    NSString *deviceID = [UIDevice currentDevice].identifierForVendor.UUIDString;
    NSString *deviceName = UIDevice.currentDevice.name;

    NSString *formString = [NSString stringWithFormat:@"username=%@&password=%@&platform=%@&platformName=%@&device_id=%@&device_name=%@&client_version=%@&platform_version=%@", username.escapedPostForm, password.escapedPostForm, platform.escapedPostForm, platformName.escapedPostForm, deviceID.escapedPostForm, deviceName.escapedPostForm, version.escapedPostForm, platformVersion.escapedPostForm];
    [request setHTTPBody:[NSData dataWithBytes:formString.UTF8String length:[formString lengthOfBytesUsingEncoding:NSUTF8StringEncoding]]];
    return request;
}

-(void)setToken:(NSString *)token forUser:(NSString *)username isShib:(BOOL)isshib s2faToken:(NSString*)s2faToken
{
    @synchronized(self) {
        _token = token;
        _authGeneration += 1;
    }
    [Utils dict:_info setObject:username forKey:@"username"];
    [Utils dict:_info setObject:token forKey:@"token"];
    [Utils dict:_info setObject:_address forKey:@"link"];
    [Utils dict:_info setObject:[NSNumber numberWithBool:isshib] forKey:@"isshibboleth"];
    [Utils dict:_info setObject:s2faToken forKey:@"s2faToken"];
    self.accountIdentifier = nil;
    if (token.length > 0) {
        [[SeafCacheManager sharedManager] clearThumbAuthBackoffForAccount:self.accountIdentifier];
    }
    [self adoptStoredSettings];
    [self saveAccountInfo];
    [self.loginDelegate loginSuccess:self];
    
    dispatch_time_t delayTime = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC));
    dispatch_after(delayTime, dispatch_get_main_queue(), ^{
        [self downloadAvatar:true];
    });
}

-(void)showDeserializedError:(NSError *)error
{
    NSData *data = [error.userInfo objectForKey:@"com.alamofire.serialization.response.error.data"];
    if (data && [data isKindOfClass:[NSData class]]) {
        NSString *str __attribute__((unused)) = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        Debug("%@ DeserializedErro: %@", _address, str);
    }
}

/*
 curl -D a.txt --data "username=xx@seafile.com&password=xx" https://seacloud.cc/api2/auth-token/
 */
- (void)loginWithUsername:(NSString *)username password:(NSString *)password otp:(NSString *)otp rememberDevice:(BOOL)remember
{
    NSString *url = _address;
    NSMutableURLRequest *request = [self loginRequest:url username:username password:password];
    if (otp) {
        [request setValue:otp forHTTPHeaderField:@"X-Seafile-OTP"];
    }
    if (remember) {
        [request setValue:@"1" forHTTPHeaderField:@"X-SEAFILE-2FA-TRUST-DEVICE"];
    }
    if ([_info objectForKey:@"s2faToken"]) {
        [request setValue:[_info objectForKey:@"s2faToken"] forHTTPHeaderField:@"X-SEAFILE-S2FA"];
    }
    
    AFHTTPSessionManager *manager = self.loginMgr;
    manager.responseSerializer = [AFJSONResponseSerializer serializer];

    Debug("Login: %@ %@", url, username);
    NSURLSessionDataTask *dataTask = [manager dataTaskWithRequest:request uploadProgress:^(NSProgress * _Nonnull uploadProgress) {
        
    } downloadProgress:^(NSProgress * _Nonnull downloadProgress) {
        
    } completionHandler:^(NSURLResponse * _Nonnull response, id  _Nullable responseObject, NSError * _Nullable error) {
        NSHTTPURLResponse *resp = (NSHTTPURLResponse *)response;
        if (error) {
            Warning("Error: %@, response:%@", error, responseObject);
            [self showDeserializedError:error];
            [self.loginDelegate loginFailed:self response:resp error:error];
        } else {
            [self.loginDelegate clearEditedAccount];//for after edited login account

            NSString *s2faToken = [resp.allHeaderFields objectForKey:@"X-SEAFILE-S2FA"];
            
            [Utils dict:self.info setObject:password forKey:@"password"];
            [self setToken:[responseObject objectForKey:@"token"] forUser:username isShib:false s2faToken:s2faToken];
        }
    }];

    [dataTask resume];
}

- (void)loginWithUsername:(NSString *)username password:(NSString *)password
{
    [self loginWithUsername:username password:password otp:nil rememberDevice:false];
}

// Supported server thumbnail sizes: thumbnail-server (13.0+) only serves
// 256/512/1024 and answers any other size with 400. Never derive from screen scale.
static int SeafNormalizedThumbnailPixelSize(int requested) {
    if (requested == 256 || requested == 512 || requested == 1024) {
        return requested;
    }
    return SEAF_THUMB_PIXEL_SIZE;
}

- (NSString *)buildThumbnailRequestPathForFile:(SeafFile *)sFile {
    return [self buildThumbnailRequestPathForFile:sFile pixelSize:SEAF_THUMB_PIXEL_SIZE];
}

// The two APIs carry the path differently, so the leading slash is stripped for
// one and kept for the other on purpose: 14.0+ puts the path in URL segments,
// where a leading slash would leave an empty segment, while <= 13.0 passes it as
// the `p` query parameter, which Seahub expects to be repo-absolute. `escapedUrl`
// leaves `/` unescaped so both forms stay routable.
- (NSString *)buildThumbnailRequestPathForFile:(SeafFile *)sFile pixelSize:(int)pixelSize {
    int size = SeafNormalizedThumbnailPixelSize(pixelSize);
    NSString *filePath = sFile.path;
    if ([filePath hasPrefix:@"/"]) {
        filePath = [filePath substringFromIndex:1];
    }

    if (self.isNewThumbnailApiSupported) {
        // 14.0+: /thumbnail/{repo_id}/{size}/{path}
        return [NSString stringWithFormat:@"/thumbnail/%@/%d/%@",
                sFile.repoId, size, filePath.escapedUrl];
    }
    // <= 13.0: /api2/repos/{repo_id}/thumbnail/?size={size}&p={path}
    return [NSString stringWithFormat:API_URL"/repos/%@/thumbnail/?size=%d&p=%@",
            sFile.repoId, size, sFile.path.escapedUrl];
}

- (NSURLRequest *)buildRequest:(NSString *)url method:(NSString *)method form:(NSString *)form
{
    NSString *absoluteUrl = [url hasPrefix:@"http"] ? url : [_address stringByAppendingString:url];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:absoluteUrl]];
    [request setValue:SEAFILE_VERSION forHTTPHeaderField:@"X-Seafile-Client-Version"];
    [request setValue:self.platformVersion forHTTPHeaderField:@"X-Seafile-Platform-Version"];

    [request setTimeoutInterval:DEFAULT_TIMEOUT];
    [request setHTTPMethod:method];
    if (form) {
        [request setValue:@"application/x-www-form-urlencoded; charset=UTF-8" forHTTPHeaderField:@"Content-Type"];
        NSData *requestData = [NSData dataWithBytes:form.UTF8String length:[form lengthOfBytesUsingEncoding:NSUTF8StringEncoding]];
        [request setHTTPBody:requestData];
    }

    if (self.token)
        [request setValue:[NSString stringWithFormat:@"Token %@", self.token] forHTTPHeaderField:@"Authorization"];

    return request;
}

// Private helper method to handle 401 Unauthorized errors
- (void)handleUnauthorizedErrorResponse:(NSHTTPURLResponse *)response {
    NSString *wiped = [response.allHeaderFields objectForKey:@"X-Seafile-Wiped"];
    Debug(@"handleUnauthorizedErrorResponse - wiped: %@ for URL: %@", wiped, response.URL.absoluteString);
    @synchronized(self) {
        if (![self authorized]) { // Check if already unauthorized or no token
            Debug(@"handleUnauthorizedErrorResponse - Already unauthorized or no token, returning.");
            return;
        }
        self->_token = nil;
        self->_authGeneration += 1;
        [self.info removeObjectForKey:@"token"];
        [self saveAccountInfo];
        if (wiped) {
            [self clearAccountCache];
            Debug(@"handleUnauthorizedErrorResponse - Cleared account cache due to wiped flag.");
        }
    }
    if (self.delegate) {
        [self.delegate loginRequired:self];
        Debug(@"handleUnauthorizedErrorResponse - Called loginRequired delegate.");
    }
}

- (NSURLSessionDataTask *)sendRequestAsync:(NSString *)url method:(NSString *)method form:(NSString *)form
                 success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
                 failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    return [self sendRequestAsync:url method:method form:form timeout:DEFAULT_TIMEOUT success:success failure:failure];
}

- (NSURLSessionDataTask *)sendRequestAsync:(NSString *)url method:(NSString *)method form:(NSString *)form
                 timeout:(NSTimeInterval)timeout
                 success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
                 failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    NSURLRequest *request = [self buildRequest:url method:method form:form];
    if (timeout != DEFAULT_TIMEOUT) {
        NSMutableURLRequest *customRequest = [request mutableCopy];
        customRequest.timeoutInterval = timeout;
        request = customRequest;
    }
    Debug("Request: %@", request.URL);

    NSURLSessionDataTask *task = [self.sessionMgr dataTaskWithRequest:request uploadProgress:^(NSProgress * _Nonnull uploadProgress) {
        
    } downloadProgress:^(NSProgress * _Nonnull downloadProgress) {
        
    } completionHandler:^(NSURLResponse * _Nonnull response, id  _Nullable responseObject, NSError * _Nullable error) {
        NSHTTPURLResponse *resp = (NSHTTPURLResponse *)response;
        if (error) {
            [self showDeserializedError:error];
            Warning("resp=%ld %@, delegate=%@, url=%@, Error: %@", (long)resp.statusCode, responseObject, self.delegate, url, error);
            if (failure) failure(request, resp, responseObject, error);
            if (resp.statusCode == HTTP_ERR_UNAUTHORIZED) {
                [self handleUnauthorizedErrorResponse:resp];
            } else if (resp.statusCode == HTTP_ERR_OPERATION_FAILED && [responseObject isKindOfClass:[NSDictionary class]]) {
                NSString *err_msg = [((NSDictionary *)responseObject) objectForKey:@"error_msg"];
                if (err_msg && [@"Above quota" isEqualToString:err_msg]) {
                    Warning("Out of quota.");
                    [self.delegate outOfQuota:self];
                }
            } else if (resp.statusCode == HTTP_ERR_REPO_DOWNLOAD_PASSWORD_EXPIRED) {
                [self refreshRepoPasswordsAfterBadRequest];
            }
        } else {
            if (success) success(request, resp, responseObject);
        }
    }];
    [task resume];
    return task;
}

- (NSURLSessionDataTask * _Nullable)sendPreparedRequest:(NSURLRequest * _Nonnull)request
            success:(void (^ _Nullable)(NSURLRequest * _Nonnull request, NSHTTPURLResponse * _Nonnull response, id _Nonnull JSON))success
            failure:(void (^ _Nullable)(NSURLRequest * _Nonnull request, NSHTTPURLResponse * _Nullable response, id _Nullable JSON, NSError * _Nullable error))failure
{
    Debug("PreparedRequest: %@", request.URL);
    NSURLSessionDataTask *task = [self.sessionMgr dataTaskWithRequest:request uploadProgress:^(NSProgress * _Nonnull uploadProgress) {
        
    } downloadProgress:^(NSProgress * _Nonnull downloadProgress) {
        
    } completionHandler:^(NSURLResponse * _Nonnull response, id  _Nullable responseObject, NSError * _Nullable error) {
        NSHTTPURLResponse *resp = (NSHTTPURLResponse *)response;
        if (error) {
            [self showDeserializedError:error];
            Warning("prepared req error: resp=%ld %@, url=%@, Error: %@", (long)resp.statusCode, responseObject, request.URL, error);
            if (failure) failure(request, resp, responseObject, error);
        } else {
            if (success) success(request, resp, responseObject);
        }
    }];
    [task resume];
    return task;
}

- (NSURLSessionDataTask *)sendRequest:(NSString *)url
            success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
            failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    return [self sendRequestAsync:url method:@"GET" form:nil success:success failure:failure];
}

- (NSURLSessionDataTask *)sendRequest:(NSString *)url timeout:(NSTimeInterval)timeout
            success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
            failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    return [self sendRequestAsync:url method:@"GET" form:nil timeout:timeout success:success failure:failure];
}

- (void)sendOptions:(NSString *)url
            success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
            failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    [self sendRequestAsync:url method:@"OPTIONS" form:nil success:success failure:failure];
}

- (void)sendDelete:(NSString *)url
           success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
           failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    [self sendRequestAsync:url method:@"DELETE" form:nil success:success failure:failure];
}

- (void)sendPut:(NSString *)url form:(NSString *)form
        success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
        failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    [self sendRequestAsync:url method:@"PUT" form:form success:success failure:failure];
}

- (NSURLSessionDataTask *)sendPost:(NSString *)url form:(NSString *)form
         success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
         failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    return [self sendRequestAsync:url method:@"POST" form:form success:success failure:failure];
}

- (void)loadRepos:(id<SeafDentryDelegate>)degt
{
    _rootFolder.delegate = degt;
    [_rootFolder loadContent:NO];
}

- (void)handleStarredData:(id)JSON
{
    if (![JSON isKindOfClass:[NSDictionary class]]) {
        Debug(@"Expected a dictionary with a 'starred_item_list' key");
        return;
    }
    
    NSArray *starredItems = [JSON objectForKey:@"starred_item_list"];
    if (![starredItems isKindOfClass:[NSArray class]]) {
        Debug(@"Expected 'starred_item_list' to be an array");
        return;
    }

    NSMutableSet *stars = [NSMutableSet set];
    for (NSDictionary *info in starredItems) {
        [stars addObject:[NSString stringWithFormat:@"%@-%@", [info objectForKey:@"repo_id"], [info objectForKey:@"path"]]];
    }
    _starredFiles = stars;
}

- (void)getStarredFiles:(void (^)(NSHTTPURLResponse *response, id JSON))success
                failure:(void (^)(NSHTTPURLResponse *response, NSError *error))failure
{
    [self sendRequest:API_URL_V21"/starred-items/"
              success:
     ^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
         @synchronized(self) {
             Debug("Succeeded to get starred files ...\n");
             [self handleStarredData:JSON];
             NSData *data = [Utils JSONEncode:JSON];
             [self setValue:[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] forKey:KEY_STARREDFILES entityName:ENTITY_OBJECT];
             // Fresh from the server only: the cached copy read at launch
             // (getCachedStarredFiles) may list items deleted since.
             id<SeafFPIndexingSink> indexer = [SeafConnection activeFileProviderIndexer];
             NSArray *starredItems = [JSON isKindOfClass:[NSDictionary class]] ? JSON[@"starred_item_list"] : nil;
             if (indexer && [starredItems isKindOfClass:[NSArray class]]) {
                 [indexer fp_indexStarredItems:starredItems connection:self];
             }
             if (success)
                 success (response, JSON);
         }
     }
              failure:
     ^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
         if (failure)
             failure (response, error);
     }];
}

- (void)getServerInfo:(void (^)(bool result))handler
{
    [self sendRequest:API_URL"/server-info/"
              success:
     ^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
         @synchronized(self) {
             Debug("Succeeded to get server info: %@\n", JSON);
             [self setServerInfo:JSON];
             if (handler)
                 handler (true);
         }
         [self probeThumbnailServer];
     }
              failure:
     ^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
         if (handler)
             handler (false);
     }];
}


- (BOOL)isStarred:(NSString *)repo path:(NSString *)path
{
    NSString *key = [NSString stringWithFormat:@"%@-%@", repo, path];
    if ([_starredFiles containsObject:key])
        return YES;
    return NO;
}

- (void)setStarred:(BOOL)starred repo:(NSString *)repo path:(NSString *)path completion:(void(^)(BOOL success))block {
    NSString *key = [NSString stringWithFormat:@"%@-%@", repo, path];
    if (starred) {
        [_starredFiles addObject:key];
        NSString *form = [NSString stringWithFormat:@"repo_id=%@&path=%@", repo, [path escapedUrl]];
        NSString *url = [NSString stringWithFormat:API_URL_V21"/starred-items/"];

        [self sendPost:url form:form
               success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
                   Debug("Succeeded to star file %@, %@\n", repo, path);
                   if (block) block(YES);
               }
               failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
                   Warning("Failed to star file %@, %@\n", repo, path);
                   @synchronized(self->_starredFiles) {
                       [self->_starredFiles removeObject:key];
                   }
                   if (block) block(NO);
               }];
    } else {
        [_starredFiles removeObject:key];
        NSString *url = [NSString stringWithFormat:API_URL_V21"/starred-items/?repo_id=%@&path=%@", repo, path.escapedUrl];
        [self sendDelete:url
               success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
                   Debug("Succeeded to unstar file %@, %@\n", repo, path);
                   if (block) block(YES);
               }
               failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
                   Warning("Failed to unstar file %@, %@\n", repo, path);
                   @synchronized(self->_starredFiles) {
                       [self->_starredFiles addObject:key];
                   }
                   if (block) block(NO);
               }];
    }
}

- (SeafRepo *)getRepo:(NSString *)repo
{
    return [self.rootFolder getRepo:repo];
}

- (void)search:(NSString *)keyword repo:(NSString *)repoId
       success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSMutableArray *results))success
       failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    NSString *url = [NSString stringWithFormat:API_URL"/search/?q=%@&per_page=100", [keyword escapedUrl]];
    if (repoId)
        url = [url stringByAppendingFormat:@"&search_repo=%@", repoId];
    [self sendRequest:url success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
        NSMutableArray *results = [[NSMutableArray alloc] init];
        for (NSDictionary *itemInfo in [JSON objectForKey:@"results"]) {
            if ([itemInfo objectForKey:@"name"] == [NSNull null]) continue;
            NSString *oid = nil; // oid is missing in the new API response for search
            NSString *repoId = [itemInfo objectForKey:@"repo_id"];
            NSString *path = [itemInfo objectForKey:@"fullpath"];
            NSString *name = [path lastPathComponent];
            long long mtime = [[itemInfo objectForKey:@"mtime"] longLongValue];
            if ([[itemInfo objectForKey:@"is_dir"] integerValue]) {
                SeafDir *dir = [[SeafDir alloc] initWithConnection:self oid:oid repoId:repoId perm:nil name:name path:path mtime:mtime];
                [results addObject:dir];
            } else {
                SeafFile *file = [[SeafFile alloc] initWithConnection:self oid:oid repoId:repoId name:name path:path mtime:mtime size:[[itemInfo objectForKey:@"size"] longLongValue]];
                [results addObject:file];
            }
        }
        [self fp_indexSearchResults:results];
        success(request, response, JSON, results);
    } failure:failure];
}

- (void)registerDevice:(NSData *)deviceToken
{
#if 0
    NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
    NSString *version = SEAFILE_VERSION;
    NSString *platform = [infoDictionary objectForKey:@"DTPlatformName"];
    NSString *platformVersion = [infoDictionary objectForKey:@"DTPlatformVersion"];

    NSString *form = [NSString stringWithFormat:@"deviceToken=%@&version=%@&platform=%@&pversion=%@", deviceToken.hexString, version, platform, platformVersion ];
    Debug("form=%@, len=%lu", form, (unsigned long)deviceToken.length);
    [self sendPost:API_URL"/regdevice/" form:form success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSData *data) {
        Debug("Register success");
    } failure:^(NSURLRequest *request, NSHTTPURLResponse *response, NSError *error, id JSON) {
        Warning("Failed to register device");
    }];
#endif
}

- (NSString *)realAvatar
{
    NSString *path = [SeafUserAvatar pathForAvatar:self username:self.username];
    if ([[NSFileManager defaultManager] fileExistsAtPath:path])
        return path;
    return nil;
}

- (NSString *)avatar
{
    NSString *path = self.realAvatar;
    if (path) return path;
    [self downloadAvatar:false];
    return [SeafileBundle() pathForResource:@"account" ofType:@"png"];
}

- (UIImage *)avatarForAccount:(NSString *)email
{
    NSString *path = [SeafileBundle() pathForResource:@"account" ofType:@"png"];
    return [UIImage imageWithContentsOfFile:path];
}

- (void)downloadAvatar:(BOOL)force;
{
    if (![self authorized])
        return;
    if (!force && self.realAvatar && [self.avatarLastUpdate timeIntervalSinceNow] > -24*3600)
        return;
    if (!force && [self.avatarLastUpdate timeIntervalSinceNow] > -300.0f)
        return;
    Debug("%@, %d\n", self.address, [self authorized]);
    SeafUserAvatar *avatar = [[SeafUserAvatar alloc] initWithConnection:self username:self.username];
    [self downloadAvatarWithAvatar:avatar];
    self.avatarLastUpdate = [NSDate date];
}

- (void)downloadAvatarWithAvatar:(SeafUserAvatar *)avatar
{
    [self sendRequest:avatar.avatarUrl success:^(NSURLRequest * _Nonnull request, NSHTTPURLResponse * _Nonnull response, id  _Nonnull JSON) {
        if (![JSON isKindOfClass:[NSDictionary class]]) {
            NSError *error = [NSError errorWithDomain:@"com.seafile.error"
                                           code:-1
                                       userInfo:@{ NSLocalizedDescriptionKey: @"JSON format is incorrect" }];
            return;
        }
        NSString *url = [JSON objectForKey:@"url"];
        if (!url) {
            NSError *error = [NSError errorWithDomain:@"com.seafile.error"
                                           code:-1
                                       userInfo:@{ NSLocalizedDescriptionKey: @"JSON format is incorrect" }];
            return;
        }
        if([[JSON objectForKey:@"is_default"] integerValue]) {
            if ([[SeafAvatar avatarAttrs] objectForKey:avatar.path])
                [[SeafAvatar avatarAttrs] removeObjectForKey:avatar.path];
            return;
        }
        if (![avatar modified:[[JSON objectForKey:@"mtime"] integerValue:0]]) {
            Debug("avatar not modified\n");
            return;
        }
        
        url = [[url stringByRemovingPercentEncoding] escapedUrlPath];
        NSURLRequest *downloadRequest = [NSURLRequest requestWithURL:[NSURL URLWithString:url]];
        NSURLSessionDownloadTask *task = [self.sessionMgr downloadTaskWithRequest:downloadRequest progress:nil destination:^NSURL *(NSURL *targetPath, NSURLResponse *response) {
            return [NSURL fileURLWithPath:avatar.path];
        } completionHandler:^(NSURLResponse *response, NSURL *filePath, NSError *error) {
            if (error) {
                Debug("Failed to download avatar url=%@, error=%@",downloadRequest.URL, [error localizedDescription]);
            } else {
                Debug("Successfully downloaded avatar: %@ from %@", filePath, url);
                if (![filePath.path isEqualToString:avatar.path]) {
                    [[NSFileManager defaultManager] removeItemAtPath:avatar.path error:nil];
                    [[NSFileManager defaultManager] moveItemAtPath:filePath.path toPath:avatar.path error:nil];
                }
                NSMutableDictionary *attr = [[SeafAvatar avatarAttrs] objectForKey:avatar.path];
                if (!attr) attr = [[NSMutableDictionary alloc] init];
                [Utils dict:attr setObject:[JSON objectForKey:@"mtime"] forKey:@"mtime"];
                [avatar saveAttrs:attr];
                [SeafAvatar saveAvatarAttrs];
            }
        }];
        [task resume];
    } failure:^(NSURLRequest * _Nonnull request, NSHTTPURLResponse * _Nullable response, id  _Nullable JSON, NSError * _Nullable error) {
        Warning("Failed to download avatar from %@", request.URL);
    }];
}

- (void)saveCertificate:(NSURLProtectionSpace *)protectionSpace
{
    SecCertificateRef cer = SecTrustGetCertificateAtIndex(protectionSpace.serverTrust, 0);
    if (!cer) {
        Warning("No certificate in the server trust of %@", protectionSpace.host);
        return;
    }
    NSData* data = (__bridge_transfer NSData*) SecCertificateCopyData(cer);
    NSString *path = [self certPathForHost:protectionSpace.host];
    BOOL ret = [data writeToFile:path atomically:YES];
    if (!ret) {
        Warning("Failed to save certificate to %@", path);
    } else {
        Debug("Save cert for %@ to %@", protectionSpace.host, path);
        self.policy = SeafPolicyFromCert(cer);
    }
}

+ (AFHTTPRequestSerializer <AFURLRequestSerialization> *)requestSerializer
{
    if (!_requestSerializer)
        _requestSerializer = [AFHTTPRequestSerializer serializer];
    return _requestSerializer;
}

- (NSUInteger)autoSyncedNum
{
    return [[SeafRealmManager shared] numOfCachedPhotosWhithAccount:self.accountIdentifier];
}

- (void)resetUploadedPhotos
{
    [self clearCache:ENTITY_UPLOAD_PHOTO];
    [self.photoBackup resetUploadedPhotos];
}

- (void)checkPhotos:(BOOL)force
{
    [self.photoBackup checkPhotos:force];
}

- (SeafDir *)getSubdirUnderDir:(SeafDir *)dir withName:(NSString *)name
{
    SeafDir *uploadDir = nil;
    for (SeafBase *obj in dir.items) {
        if ([obj isKindOfClass:[SeafDir class]] && [obj.name isEqualToString:name]) {
            uploadDir = (SeafDir *)obj;
            return uploadDir;
        }
    }
    return nil;
}

- (void)checkSyncDst:(SeafDir *)dir
{
    @synchronized(self.photoBackup) {
        if (_syncDir && [_syncDir.repoId isEqualToString:dir.repoId] && [_syncDir.path isEqualToString:dir.path])
            _syncDir = dir;
    }
}

- (NSUInteger)photosInSyncing
{
    return self.photoBackup.photosInSyncing;
}

- (BOOL)isCheckingPhotoLibrary {
    return self.photoBackup.inCheckPhotos;
}

// The backup tool increments its generation under @synchronized(backup). Use
// the same short critical section to claim a check and to apply its result.
// Never hold it across network calls, queue cancellation, or scanStartLock.
- (void)checkPhotosUploadDirForRetry:(BOOL)retry
{
    SeafPhotoBackupTool *backup = self.photoBackup;
    NSString *repoId;
    NSUInteger generation;
    NSObject *token = [NSObject new];
    BOOL requireListing;
    @synchronized (backup) {
        repoId = self.autoSyncRepo;
        if (!backup || !_inAutoSync || !self.isAutoSync || self.photoBackupPaused || !repoId.length) return;
        generation = backup.currentScanGeneration;
        if (_syncDirCheckToken && _syncDirCheckGeneration == generation) return;
        if (retry && (![self photoBackupNeedsUploadDir] || _syncDirCheckNotBefore.timeIntervalSinceNow > 0)) return;

        _syncDirCheckToken = token;
        _syncDirCheckGeneration = generation;
        requireListing = self.firstTimeSync;
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:SeafPhotoBackupPreparationChangedNotification object:self];

    BOOL (^isCurrent)(void) = ^BOOL{
        @synchronized (backup) {
            return self->_syncDirCheckToken == token && self.photoBackup == backup &&
                backup.currentScanGeneration == generation && self.inAutoSync && self.isAutoSync &&
                !self.photoBackupPaused && [repoId isEqualToString:self.autoSyncRepo];
        }
    };
    void (^finish)(SeafDir *, BOOL, NSError *) = ^(SeafDir *dir, BOOL listed, NSError *error) {
        @synchronized (backup) {
            if (!isCurrent()) return;
            self->_syncDirCheckToken = nil;
            // Only an incremental scan can fall back to the local upload records.
            BOOL ready = [dir.repoId isEqualToString:repoId] &&
                (listed || (!requireListing && !self.firstTimeSync));
            if (!ready) {
                self->_syncDir = nil;
                backup.syncDir = nil;
            }
            if (ready || SeafRetryErrorIsNetworkOnly(error)) {
                self.syncDirCheckFailures = 0;
                self.syncDirCheckNotBefore = nil;
            } else {
                self.syncDirCheckFailures += 1;
                self.syncDirCheckNotBefore = [NSDate dateWithTimeIntervalSinceNow:SeafRetryBackoffDelay(self.syncDirCheckFailures)];
            }
            if (ready) {
                // A fresh first scan must use the object whose server index was loaded.
                if (requireListing || !self->_syncDir || !backup.syncDir ||
                    ![self->_syncDir.repoId isEqualToString:repoId] || ![self->_syncDir.path isEqualToString:dir.path]) {
                    self->_syncDir = dir;
                    backup.syncDir = dir;
                }
                [self checkPhotos:YES];
            }
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:SeafPhotoBackupPreparationChangedNotification object:self];
    };

    [self checkMakeUploadDirectory:repoId subdir:CAMERA_UPLOADS_DIR completion:^(SeafDir *uploaddir, NSError *error) {
        if (!uploaddir) {
            Warning("Failed to create camera sync folder: %@", error);
            finish(nil, NO, error);
            return;
        }
        if (!isCurrent()) return;
        [uploaddir loadContentSuccess:^(SeafDir *dir) {
            finish(dir, YES, nil);
        } failure:^(SeafDir *dir, NSError *error) {
            Warning("Failed to get uploaddir items: %@", error);
            finish(uploaddir, NO, error);
        } requireListing:requireListing shouldApplyResponse:isCurrent];
    }];
}

- (BOOL)photoBackupNeedsUploadDir
{
    @synchronized (self.photoBackup) {
        return _inAutoSync && (!_syncDir || !_photoBackup.syncDir);
    }
}

- (void)photosDidChange:(NSNotification *)note
{
    @synchronized (self.photoBackup) {
        if (!_inAutoSync || self.photoBackupPaused) return;
        if (_syncDirCheckToken && _syncDirCheckGeneration == self.photoBackup.currentScanGeneration) return;
        if (![self photoBackupNeedsUploadDir]) {
            [self checkPhotos:[note.userInfo[@"force"] boolValue]];
            return;
        }
    }
    [self checkPhotosUploadDirForRetry:YES];
}

- (void)checkAutoSync
{
    [self checkAutoSyncWithPausedState:self.photoBackupPaused];
}

- (void)checkAutoSyncWithPausedState:(BOOL)paused
{
    if (!self.authorized) return;

    BOOL effectivePaused = paused || self.photoBackupPaused;
    if (!effectivePaused && self.isAutoSync && ![Utils isPhotoLibraryAccessible:[Utils photoLibraryAuthorizationStatus]]) {
        self.autoSync = false;
        return;
    }

    BOOL value = self.isAutoSync && (self.autoSyncRepo != nil) && !effectivePaused;

    if (_inAutoSync != value) {
        if (value) {
            Debug("Start auto sync for server %@", _address);
            [self.photoBackup prepareForBackup];
        } else {
            Debug("Stop auto Sync for server %@, paused: %d", _address, effectivePaused);
            [self.photoBackup resetAll];
            // Manual uploads stage their files under the same directory; a pause must not touch them.
            if (!effectivePaused || !self.isAutoSync) {
                [self clearUploadCache];
            }
        }
    }
    
    // Only cancel tasks when transitioning states or starting fresh
    // Don't cancel if we're already in sync and just re-checking
    if (_inAutoSync != value) {
        SeafAccountTaskQueue *accountQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:self];
        [accountQueue cancelAutoSyncTasks];
    }
    
    _inAutoSync = value;
    self.photoBackup.inAutoSync = _inAutoSync;
    if (_inAutoSync) {
        Debug("start auto sync, check photos for server %@", _address);
        [self checkPhotosUploadDirForRetry:NO];
    } else {
        SeafAccountTaskQueue *accountTaskQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:self];
        [accountTaskQueue postUploadTaskStatusChangedNotification];
    }
}

- (void)checkMakeUploadDirectoryInRepo:(SeafRepo *)repo subdir:(NSString *)dirName completion:(void(^)(SeafDir *uploaddir, NSError * _Nullable error))completionHandler
{
    SeafDir *uploaddir = [self getSubdirUnderDir:repo withName:dirName];
    if (!uploaddir) {
        [repo loadContentSuccess:^(SeafDir *dir) {
            SeafDir *uploaddir = [self getSubdirUnderDir:repo withName:dirName];
            if (!uploaddir) {
                Debug("mkdir %@ in repo %@", dirName, repo.repoId);
                [[SeafFileOperationManager sharedManager] mkdir:dirName inDir:repo completion:^(BOOL success, NSError * _Nullable error) {
                    if (success) {
                        [repo loadContentSuccess:^(SeafDir *dir) {
                             SeafDir *udir = [self getSubdirUnderDir:repo withName:dirName];
                             completionHandler(udir, nil);
                        } failure:^(SeafDir *dir, NSError *error) {
                             completionHandler(nil, error);
                        }];
                    } else {
                        Warning("Failed to create directory %@", dirName);
                        completionHandler(nil, error);
                    }
                }];
            } else {
                completionHandler(uploaddir, nil);
            }
        } failure:^(SeafDir *dir, NSError *error) {
            completionHandler(nil, error);
        }];
    } else {
        completionHandler(uploaddir, nil);
    }
}

- (void)checkMakeUploadDirectory:(NSString *)repoId subdir:(NSString *)dirName completion:(void(^)(SeafDir *uploaddir, NSError * _Nullable error))completionHandler
{
    SeafRepo *repo = [self getRepo:repoId];

    if (!repo) {
        Warning("No such repo %@, force update cache", repoId);
        [_rootFolder loadContentSuccess:^(SeafDir *dir) {
            // Looked up again: `repo` above is nil, and a message to nil
            // would leave the completion handler uncalled.
            SeafRepo *reloaded = [self getRepo:repoId];
            if (!reloaded) {
                Warning("Repo %@ is not in the library list", repoId);
                completionHandler(nil, [Utils defaultError]);
                return;
            }
            [self checkMakeUploadDirectoryInRepo:reloaded subdir:dirName completion:completionHandler];
        } failure:^(SeafDir *dir, NSError *error) {
            completionHandler(nil, error);
        }];
    } else {
        [self checkMakeUploadDirectoryInRepo:repo subdir:dirName completion:completionHandler];
    }
}

- (void)uploadFile:(NSString *)path toDir:(SeafDir *)dir completion:(void(^)(BOOL success, NSError * _Nullable error))completionHandler
{
    Debug("upload file %@ to %@", path, dir.path);
    SeafUploadFile *ufile = [[SeafUploadFile alloc] initWithPath:path];
    ufile.udir = dir;
    ufile.model.overwrite = true;
    ufile.retryable = false;
    [SeafDataTaskManager.sharedObject addUploadTask:ufile];
}

- (NSDate *)dateFromYear:(int)year month:(int)month day:(int)day
{
    NSCalendar *calendar = [NSCalendar currentCalendar];
    NSDateComponents *components = [[NSDateComponents alloc] init];
    [components setDay:day];
    [components setMonth:month];
    [components setYear:year];
    return [calendar dateFromComponents:components];
}

- (void)removeVideosFromArray:(NSMutableArray *)arr {
    if (arr.count  == 0)
        return;
    @synchronized(arr) {
        NSMutableArray *videos = [[NSMutableArray alloc] init];
        for (NSURL *url in arr) {
            if ([Utils isVideoExt:url.pathExtension])
                [videos addObject:url];
        }
        [arr removeObjectsInArray:videos];
    }
}

- (void)downloadDir:(SeafDir *)dir
{
    [dir loadContentSuccess:^(SeafDir *dir) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            Debug("dir %@ items: %lu", dir.path, (unsigned long)dir.items.count);
            for (SeafBase *item in dir.items) {
                if ([item isKindOfClass:[SeafFile class]]) {
                    SeafFile *file = (SeafFile *)item;
                    Debug("download file: %@, %@", item.repoId, item.path);
                    [SeafDataTaskManager.sharedObject addFileDownloadTask:file];
                } else if ([item isKindOfClass:[SeafDir class]]) {
                    Debug("download dir: %@, %@", item.repoId, item.path);
                    [self performSelector:@selector(downloadDir:) withObject:(SeafDir *)item];
                }
            }
        });
    } failure:^(SeafDir *dir, NSError *error) {
        Warning("Failed to download dir %@ %@:  %@", dir.repoId, dir.path, error);
    }];
}

/// A 400 may mean the server no longer holds a library's password. The
/// refresh posts every saved password through sendRequestAsync: again, and
/// only an "Incorrect password" answer drops one: any other 400 to those
/// requests would start the next round at once, and every unrelated 400 (an
/// invalid name, say) costs a full round. One round per interval is enough
/// for the request that needed it to succeed when it is retried.
- (void)refreshRepoPasswordsAfterBadRequest {
    static const NSTimeInterval kMinInterval = 30.0;
    @synchronized (self) {
        NSDate *last = self.lastBadRequestPasswordRefresh;
        if (last && fabs([last timeIntervalSinceNow]) < kMinInterval) return;
        self.lastBadRequestPasswordRefresh = [NSDate date];
    }
    [self refreshRepoPasswords];
}

- (void)refreshRepoPasswords {
    NSDictionary *repopasswds = [_info objectForKey:@"repopassword"];
    if (repopasswds == nil)
        return;
    for (NSString *key in repopasswds) {
        NSString *repoId = key;
        SeafRepo *repo = [self getRepo:repoId];
        if (!repo) continue;
        Debug("refresh server %@ repo %@ password", _address, repoId);
        id block = ^(SeafBase *entry, int ret) {
            Debug("refresh repo %@ password: %d", entry.repoId, ret);
            if (ret == RET_WRONG_PASSWORD) {
                Debug("Repo password incorrect, clear password.");
                [self saveRepo:repoId password:nil];
            }
        };

        NSString *password = [repopasswds objectForKey:repoId];
        [repo checkOrSetRepoPassword:password block:block];
    }
}

- (void)clearRepoPasswords
{
    NSDictionary *repopasswds = [_info objectForKey:@"repopassword"];
    if (repopasswds == nil)
        return;
    [Utils dict:_info setObject:[[NSDictionary alloc] init] forKey:@"repopassword"];
    [Utils dict:_info setObject:[[NSDictionary alloc] init] forKey:@"repoInfo"];
    [self saveAccountInfo];
    [[SeafCacheManager sharedManager] clearThumbMemoryAndFailureCaches];
    // The encrypted libraries are locked again: the Files app must stop
    // serving them now, not after the next library list from the server.
    [self notifyFileProviderChange:SeafFileProviderSignalTypeRoot repoId:nil];
}

#pragma - Cache managerment
- (NSString *)objectForKey:(NSString *)key entityName:(NSString *)entity
{
    return [_cacheProvider objectForKey:key entityName:entity inAccount:self.accountIdentifier];
}

- (BOOL)setValue:(NSString *)value forKey:(NSString *)key entityName:(NSString *)entity
{
    return [_cacheProvider setValue:value forKey:key entityName:entity inAccount:self.accountIdentifier];
}

- (void)removeKey:(NSString *)key entityName:(NSString *)entity
{
    [_cacheProvider removeKey:key entityName:entity inAccount:self.accountIdentifier];
}

- (long)totalCachedNumForEntity:(NSString *)entity
{
    return [_cacheProvider totalCachedNumForEntity:entity inAccount:self.accountIdentifier];
}

- (void)clearCache:(NSString *)entity
{
    [_cacheProvider clearCache:entity inAccount:self.accountIdentifier];
}

- (id)getCachedJson:(NSString *)key entityName:(NSString *)entity
{
    NSString *value = [self objectForKey:key entityName:entity];
    if (!value) {
        return nil;
    }

    NSError *error = nil;
    NSData *data = [NSData dataWithBytes:value.UTF8String length:[value lengthOfBytesUsingEncoding:NSUTF8StringEncoding]];
    id JSON = [Utils JSONDecode:data error:&error];
    if (error) {
        Warning("json error %@", data);
        JSON = nil;
    }
    return JSON;
}

- (id)getCachedStarredFiles
{
    id JSON = [self getCachedJson:KEY_STARREDFILES entityName:ENTITY_OBJECT];
    if (JSON) {
        [self handleStarredData:JSON];
    }
    return JSON;
}

- (void)clearAccountCache
{
    [SeafStorage.sharedObject clearCache];
    [[SeafCacheManager sharedManager] clearThumbMemoryAndFailureCaches];
    [_cacheProvider clearAllCacheInAccount:self.accountIdentifier];
    [SeafAvatar clearCache];
    [self clearUploadCache];
    // CLear old versiond data
    NSString *attrsFile = [[SeafStorage.sharedObject rootPath] stringByAppendingPathComponent:@"uploadfiles.plist"];
    [Utils removeFile:attrsFile];
    [[SeafRealmManager shared] clearAllFileStatuses];
}

// The legacy File Provider tag store (per-account "TagData/<account>"
// dictionary mirrored to iCloud KVS) is read once by
// SeafFileProviderLegacyMigrator; the replicated extension keeps tags in
// its own store, so nothing writes here any more.

- (NSString *)encodeStringToURLFormat:(NSString *)string {
    // Create a character set that includes all characters allowed in a URL query
    NSCharacterSet *allowedCharacters = [NSCharacterSet URLQueryAllowedCharacterSet];
    
    // Encode the string using the specified character set
    NSString *encodedString = [string stringByAddingPercentEncodingWithAllowedCharacters:allowedCharacters];
    
    return encodedString;
}

- (NSSet *)getAllCachedDirectoryOids
{
    NSMutableSet *oids = [NSMutableSet new];
    NSArray *values = [_cacheProvider getAllValuesForEntity:ENTITY_DIRECTORY inAccount:self.accountIdentifier];
    
    for (NSString *value in values) {
        NSError *error = nil;
        NSData *data = [NSData dataWithBytes:value.UTF8String length:[value lengthOfBytesUsingEncoding:NSUTF8StringEncoding]];
        id JSON = [Utils JSONDecode:data error:&error];
        
        if (!error && [JSON isKindOfClass:[NSDictionary class]]) {
            NSString *oid = [JSON objectForKey:@"oid"];
            if (oid) {
                [oids addObject:oid];
            }
        }
    }
    
    return [oids copy];
}

- (void)cleanupOrphanedFileStatuses
{
    // Get last cleanup time
    NSDate *lastCleanupDate = [SeafStorage.sharedObject objectForKey:@"LastOrphanedFileStatusCleanupDate"];
    NSDate *now = [NSDate date];
    
    // If never cleaned up or more than 24 hours since last cleanup
    int cleanTime = 24 * 3600;
    //int cleanTime = 5;

    if (!lastCleanupDate || [now timeIntervalSinceDate:lastCleanupDate] >= cleanTime) {
        NSSet *cachedDirOids = [self getAllCachedDirectoryOids];
        [[SeafRealmManager shared] deleteFileStatusesWithDirIdsNotIn:cachedDirOids forAccount:self.accountIdentifier];
        
        // Save current cleanup time
        [SeafStorage.sharedObject setObject:now forKey:@"LastOrphanedFileStatusCleanupDate"];
        Debug(@"Performed daily cleanup of orphaned file statuses");
    }
}

-(void)logoutAndAccountClear {
    Debug(@"Deleting original account before editing: %@ %@", self.address, self.username);
    [[SeafDataTaskManager sharedObject] cancelAllUploadTasks:self];
    if (self.accountIdentifier.length > 0) {
        // Logging out drops the account's resumable upload records (plan §4.3).
        [[SeafResumableUploadStore sharedStore] deleteAllForAccount:self.accountIdentifier];
    }
    [[SeafDataTaskManager sharedObject] cancelAllDownloadTasks:self];
    [self clearSettings];
    [self checkAutoSync];
    [self clearAccount];
    [self logout];
}

+ (NSString *)generateUrlFromConnection:(SeafConnection *)connection
{
    if (connection && connection.address) {
        NSString *url = connection.address;
        if ([url hasSuffix:@"/"])
            url = [url substringToIndex:url.length-1];
        return url;
    }
    
    return nil;
}

- (void)getFileDownloadLink:(NSString *)repoId
                       path:(NSString *)path
                    success:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON))success
                    failure:(void (^)(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error))failure
{
    NSString *url = [NSString stringWithFormat:@"/api2/repos/%@/file/?p=%@&op=download&reuse=1", repoId, [path escapedUrl]];
    [self sendRequest:url success:success failure:failure];
}

@end

#pragma mark - Files app index bridge

NSString * const SeafFPIndexKeyName = @"name";
NSString * const SeafFPIndexKeyPath = @"path";
NSString * const SeafFPIndexKeyIsDir = @"isDir";
NSString * const SeafFPIndexKeyOid = @"oid";
NSString * const SeafFPIndexKeySize = @"size";
NSString * const SeafFPIndexKeyMtime = @"mtime";
NSString * const SeafFPIndexKeyRepoId = @"repoId";

NSDictionary *SeafFPIndexEntryForBase(SeafBase *obj)
{
    BOOL isDir = [obj isKindOfClass:[SeafDir class]];
    if (!isDir && ![obj isKindOfClass:[SeafFile class]]) return nil;
    NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithCapacity:7];
    if (obj.name.length > 0) entry[SeafFPIndexKeyName] = obj.name;
    if (obj.path.length > 0) entry[SeafFPIndexKeyPath] = obj.path;
    if (obj.repoId.length > 0) entry[SeafFPIndexKeyRepoId] = obj.repoId;
    if (obj.oid.length > 0) entry[SeafFPIndexKeyOid] = obj.oid;
    entry[SeafFPIndexKeyIsDir] = @(isDir);
    if (isDir) {
        entry[SeafFPIndexKeySize] = @(-1);
        entry[SeafFPIndexKeyMtime] = @(((SeafDir *)obj).mtime);
    } else {
        SeafFile *file = (SeafFile *)obj;
        entry[SeafFPIndexKeySize] = @(file.filesize);
        entry[SeafFPIndexKeyMtime] = @(file.mtime);
    }
    return entry;
}

static __weak id<SeafFPIndexingSink> gSeafFPIndexer = nil;

@implementation SeafConnection (FileProviderIndexing)

+ (id<SeafFPIndexingSink>)fileProviderIndexer
{
    @synchronized ([SeafConnection class]) {
        return gSeafFPIndexer;
    }
}

+ (void)setFileProviderIndexer:(id<SeafFPIndexingSink>)indexer
{
    @synchronized ([SeafConnection class]) {
        gSeafFPIndexer = indexer;
    }
}

+ (id<SeafFPIndexingSink>)activeFileProviderIndexer
{
    id<SeafFPIndexingSink> indexer = self.fileProviderIndexer;
    return (indexer && [Utils isMainApp]) ? indexer : nil;
}

- (void)fp_indexSearchResults:(NSArray<SeafBase *> *)results
{
    id<SeafFPIndexingSink> indexer = [SeafConnection activeFileProviderIndexer];
    if (!indexer || results.count == 0) return;
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray arrayWithCapacity:results.count];
    for (SeafBase *obj in results) {
        NSDictionary *entry = SeafFPIndexEntryForBase(obj);
        if (entry[SeafFPIndexKeyPath] && entry[SeafFPIndexKeyRepoId]) [entries addObject:entry];
    }
    if (entries.count > 0) {
        [indexer fp_indexSparseEntries:entries connection:self allowRevive:NO];
    }
}

@end
