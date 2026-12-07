//
//  SeafFPIdentifier.h
//  SeafFileProvider
//
//  Item identifier, path, and domain identifier conventions shared by the
//  main app and the replicated File Provider extension. Pure Foundation.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, SeafFPIdentifierKind) {
    SeafFPIdentifierKindUnknown = 0,
    SeafFPIdentifierKindRoot,        // NSFileProviderRootContainerItemIdentifier: library list
    SeafFPIdentifierKindRepo,        // r:<repoId>
    SeafFPIdentifierKindItem,        // i:<uuid>
    SeafFPIdentifierKindWorkingSet,  // NSFileProviderWorkingSetContainerItemIdentifier
    SeafFPIdentifierKindTrash,       // NSFileProviderTrashContainerItemIdentifier
};

@interface SeafFPIdentifier : NSObject

+ (SeafFPIdentifierKind)kindOfIdentifier:(nullable NSString *)identifier;

+ (NSString *)identifierForRepo:(NSString *)repoId;
+ (NSString *)identifierForUUID:(NSString *)uuid;
+ (nullable NSString *)repoIdFromIdentifier:(nullable NSString *)identifier;
+ (nullable NSString *)uuidFromIdentifier:(nullable NSString *)identifier;

/// 32 lowercase hex characters, no dashes.
+ (NSString *)newUUID;

/// Leading slash, no trailing slash (root is "/"), no duplicate slashes, NFC.
+ (NSString *)normalizedPath:(nullable NSString *)path;

/// Same rule as SeafGlobal getConnection:/saveConnection: strip trailing
/// slashes only. Case and scheme are left untouched on purpose.
+ (NSString *)normalizedAddress:(nullable NSString *)address;

/// "acct-" + first 16 hex chars of SHA1(normalizedAddress + "\n" + username).
+ (NSString *)domainIdentifierForAddress:(nullable NSString *)address username:(nullable NSString *)username;
+ (BOOL)isSeafileDomainIdentifier:(nullable NSString *)identifier;

/// Issue #562: whether Face ID / Touch ID keeps an account out of the Files app.
/// It does unless the user allowed Files access for that account. Shared by the
/// main app (domain manager), the File Provider extension and StoreTest.
+ (BOOL)isFilesAccessBlockedWithTouchId:(BOOL)touchIdEnabled allowFilesApp:(BOOL)allowFilesApp;

/// touchIdEnabled from a persisted account settings dictionary, read the way
/// SeafConnection reads it (getAttribute: + booleanValue:false, SeafBase.m).
/// Returns `fallback` when `settings` is not a dictionary (unreadable or missing).
+ (BOOL)touchIdEnabledInSettings:(nullable id)settings fallback:(BOOL)fallback;

/// touchIdEnabled as the File Provider extension must see it: the account's own
/// touchIdEnabled key (`stored`) once the app has written it, otherwise the copy
/// in the persisted settings dictionary (touchIdEnabledInSettings:fallback:).
/// Mirrors SeafConnection touchIdEnabled, which falls back to its in-memory settings.
+ (BOOL)touchIdEnabledWithStoredValue:(nullable id)stored settings:(nullable id)settings fallback:(BOOL)fallback;

+ (NSString *)sha1Hex:(NSString *)string;

/// UTF-8 of `string` as an NSFileProviderItemVersion component. Components
/// are limited to 128 bytes (NSFileProviderItemVersion.h) and the initializer
/// does not check: a longer string is replaced by its SHA1 hex digest, a
/// shorter one keeps its bytes so existing versions stay unchanged.
+ (NSData *)versionComponentData:(NSString *)string;

/// <App Group>/fileprovider
+ (NSURL *)storeDirectoryURL;
/// <App Group>/fileprovider/<domainIdentifier>.sqlite
+ (NSURL *)storeURLForDomainIdentifier:(NSString *)domainIdentifier;

@end

NS_ASSUME_NONNULL_END
