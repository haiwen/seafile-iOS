//
//  SeafDir.m
//  seafile
//
//  Created by Wang Wei on 10/11/12.
//  Copyright (c) 2012 Seafile Ltd. All rights reserved.
//

#import "SeafDir.h"
#import "SeafRepos.h"
#import "SeafConnection.h"
#import "SeafStorage.h"

#import "SeafFile.h"
#import "SeafUploadFile.h"
#import "SeafDataTaskManager.h"
#import "SeafAccountTaskQueue.h"

#import "ExtentedString.h"
#import "Utils.h"
#import "Debug.h"
#import "SeafUploadOperation.h"
#import "SeafRealmManager.h"
#import "SeafDateFormatter.h"
#import "SeafResumableUploadPolicy.h"

typedef NSComparisonResult (^SeafSortableCmp)(id<SeafSortable> obj1, id<SeafSortable> obj2);

typedef NSComparisonResult (^SeafCmpFunc)(id obj1, id obj2, SeafSortableCmp comparator);

#pragma mark - Natural Sort Helpers (matching web frontend logic)

/// Check if the string contains only ASCII letters and digits.
/// Not alphanumericCharacterSet: it includes Chinese characters, which would send them through
/// the fast path against ASCII names but not against other names, making the order inconsistent.
static BOOL seafIsLetterOrNumber(NSString *str) {
    if (str.length == 0) return NO;
    static NSCharacterSet *nonAlnum = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSCharacterSet *alnum = [NSCharacterSet characterSetWithCharactersInString:
                                 @"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"];
        nonAlnum = [alnum invertedSet];
    });
    return [str rangeOfCharacterFromSet:nonAlnum].location == NSNotFound;
}

/// Check if every character falls in the CJK Unified Ideographs range (U+4E00–U+9FA5).
/// NOTE: The upper bound 0x9FA5 intentionally matches the web frontend's isAllChineseStr()
/// regex (/^[\u4E00-\u9FA5]+$/) to keep sorting behaviour consistent across platforms.
static BOOL seafIsAllChinese(NSString *str) {
    if (str.length == 0) return NO;
    static NSCharacterSet *nonChinese = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSCharacterSet *chinese = [NSCharacterSet characterSetWithRange:NSMakeRange(0x4E00, 0x9FA5 - 0x4E00 + 1)];
        nonChinese = [chinese invertedSet];
    });
    return [str rangeOfCharacterFromSet:nonChinese].location == NSNotFound;
}

/// Split a string into an array where consecutive digits are kept as one element
/// and non-digit characters are split into individual characters.
/// e.g. "file10中文" -> @[@"f", @"i", @"l", @"e", @"10", @"中", @"文"]
static NSArray<NSString *> *seafSplitStringByNumber(NSString *str) {
    NSMutableArray *result = [NSMutableArray array];
    static NSRegularExpression *regex = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        regex = [NSRegularExpression regularExpressionWithPattern:@"\\d+|\\D+" options:0 error:nil];
    });
    NSArray *matches = [regex matchesInString:str options:0 range:NSMakeRange(0, str.length)];
    for (NSTextCheckingResult *match in matches) {
        NSString *part = [str substringWithRange:match.range];
        unichar first = [part characterAtIndex:0];
        if (first >= '0' && first <= '9') {
            // Keep numeric segment as a whole for numeric comparison
            [result addObject:part];
        } else {
            // Split non-numeric segment into individual characters
            [part enumerateSubstringsInRange:NSMakeRange(0, part.length)
                                    options:NSStringEnumerationByComposedCharacterSequences
                                 usingBlock:^(NSString *substring, NSRange substringRange, NSRange enclosingRange, BOOL *stop) {
                if (substring) [result addObject:substring];
            }];
        }
    }
    return result;
}

static NSLocale *seafZhLocale(void) {
    static NSLocale *loc = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        loc = [NSLocale localeWithLocaleIdentifier:@"zh-Hans-CN"];
    });
    return loc;
}

/// Compare two strings using the same logic as the web frontend's compareTwoString().
/// Sort order: non-Chinese before Chinese; numbers compared by numeric value; Chinese by pinyin.
static NSComparisonResult seafNaturalCompare(NSString *a, NSString *b) {
    // A nil name (e.g. an upload with no local path) would make the regex split throw,
    // and checkSorted: calls this outside any @try. Treat it as empty so it sorts first.
    a = a ?: @"";
    b = b ?: @"";

    // Fast path: both are pure letters/numbers
    if (seafIsLetterOrNumber(a) && seafIsLetterOrNumber(b)) {
        return [a compare:b options:NSCaseInsensitiveSearch | NSNumericSearch
                    range:NSMakeRange(0, a.length) locale:seafZhLocale()];
    }

    // Fast path: both are pure Chinese
    if (seafIsAllChinese(a) && seafIsAllChinese(b)) {
        return [a compare:b options:NSCaseInsensitiveSearch
                    range:NSMakeRange(0, a.length) locale:seafZhLocale()];
    }

    // Mixed content: split and compare element by element
    NSArray *arrA = seafSplitStringByNumber(a);
    NSArray *arrB = seafSplitStringByNumber(b);
    NSUInteger len = MIN(arrA.count, arrB.count);

    for (NSUInteger i = 0; i < len; i++) {
        NSString *ca = arrA[i];
        NSString *cb = arrB[i];

        // Non-Chinese sorts before Chinese
        BOOL caIsChinese = seafIsAllChinese(ca);
        BOOL cbIsChinese = seafIsAllChinese(cb);
        if (!caIsChinese && cbIsChinese) return NSOrderedAscending;
        if (caIsChinese && !cbIsChinese) return NSOrderedDescending;

        NSComparisonResult r;
        if (caIsChinese && cbIsChinese) {
            r = [ca compare:cb options:NSCaseInsensitiveSearch
                      range:NSMakeRange(0, ca.length) locale:seafZhLocale()];
        } else {
            r = [ca compare:cb options:NSCaseInsensitiveSearch | NSNumericSearch
                      range:NSMakeRange(0, ca.length) locale:seafZhLocale()];
        }
        if (r != NSOrderedSame) return r;
    }

    // All compared elements are equal; shorter string comes first
    if (arrA.count > arrB.count) return NSOrderedDescending;
    if (arrA.count < arrB.count) return NSOrderedAscending;
    return NSOrderedSame;
}

#pragma mark - Sort Comparators

static SeafCmpFunc seafCmpFunc = ^(id obj1, id obj2, SeafSortableCmp comparator) {
    // Folders always come before files; the selected order applies within each group.
    BOOL isDir1 = [obj1 isKindOfClass:[SeafDir class]];
    BOOL isDir2 = [obj2 isKindOfClass:[SeafDir class]];
    if (isDir1 != isDir2) {
        return isDir1 ? NSOrderedAscending : NSOrderedDescending;
    }
    if ([obj1 conformsToProtocol:@protocol(SeafSortable)] && [obj2 conformsToProtocol:@protocol(SeafSortable)]) {
        return comparator((id<SeafSortable>)obj1, (id<SeafSortable>)obj2);
    }
    return NSOrderedSame;
};


static NSComparator seafSortByName = ^(id a, id b) {
    return seafCmpFunc(a, b, ^(id<SeafSortable> obj1, id<SeafSortable> obj2) {
        return seafNaturalCompare(obj1.name, obj2.name);
    });
};

static NSComparator seafSortByMtime = ^(id a, id b) {
    return seafCmpFunc(a, b, ^(id<SeafSortable> obj1, id<SeafSortable> obj2) {
        // Newest first; equal times fall back to name so the order stays stable across reloads.
        long long t1 = obj1.mtime, t2 = obj2.mtime;
        if (t1 != t2) {
            return t1 > t2 ? NSOrderedAscending : NSOrderedDescending;
        }
        return seafNaturalCompare(obj1.name, obj2.name);
    });
};


@interface SeafDir ()
@property NSObject *uploadLock;
@property (readonly, nonatomic) NSMutableArray *uploadItems;//Files being uploaded in the current directory.
@property (nonatomic, copy) NSString *allItemsSortKey;// Sort order _allItems was sorted by.

// File size index for Live Photo detection
@property (nonatomic, strong, readwrite) NSDictionary<NSString *, NSNumber *> *serverFileIndex;
@property (nonatomic, strong, readwrite) NSDictionary<NSString *, NSString *> *serverFileLowercaseIndex;
@property (nonatomic, strong, readwrite) NSDictionary<NSString *, NSString *> *serverFileBaseNameIndex;

@end

@implementation SeafDir
@synthesize items = _items;
@synthesize uploadItems = _uploadItems;
@synthesize allItems = _allItems;


- (id)initWithConnection:(SeafConnection *)aConnection
                     oid:(NSString *)anId
                  repoId:(NSString *)aRepoId
                    perm:(NSString *)aPerm
                    name:(NSString *)aName
                    path:(NSString *)aPath
{
    NSString *aMime = @"text/directory";
    if ([aPerm.lowercaseString isEqualToString:@"r"]) {
        aMime = @"text/directory-readonly";
    }
    return [self initWithConnection:aConnection oid:anId repoId:aRepoId perm:aPerm name:aName path:aPath mime:aMime mtime:0];
}

- (id)initWithConnection:(SeafConnection *)aConnection
                     oid:(NSString *)anId
                  repoId:(NSString *)aRepoId
                    perm:(NSString *)aPerm
                    name:(NSString *)aName
                    path:(NSString *)aPath
                    mime:(NSString *)aMime
{
    return [self initWithConnection:aConnection oid:anId repoId:aRepoId perm:aPerm name:aName path:aPath mime:aMime mtime:0];
}

- (id)initWithConnection:(SeafConnection *)aConnection
                     oid:(NSString *)anId
                  repoId:(NSString *)aRepoId
                    perm:(NSString *)aPerm
                    name:(NSString *)aName
                    path:(NSString *)aPath
                   mtime:(long long)mtime
{
    NSString *theMime = @"text/directory";
    if ([aPerm.lowercaseString isEqualToString:@"r"]) {
        theMime = @"text/directory-readonly";
    }
    return [self initWithConnection:aConnection oid:anId repoId:aRepoId perm:aPerm name:aName path:aPath mime:theMime mtime:mtime];
}

- (id)initWithConnection:(SeafConnection *)aConnection
                     oid:(NSString *)anId
                  repoId:(NSString *)aRepoId
                    perm:(NSString *)aPerm
                    name:(NSString *)aName
                    path:(NSString *)aPath
                    mime:(NSString *)aMime
                   mtime:(long long)theMtime
{
    self = [super initWithConnection:aConnection oid:anId repoId:aRepoId name:aName path:aPath mime:aMime];
    if (self) {
        _uploadLock = [[NSObject alloc] init];
        _perm = aPerm;
        _mtime = theMtime;
    }
    return self;
}

- (BOOL)editable
{
    if (self.perm && [self.perm isKindOfClass:[NSString class]])
        return [self.perm.lowercaseString isEqualToString:@"rw"];
    return NO;
}

- (void)unload
{
    @synchronized(self) {
        self.ooid = nil;
        _items = nil;
        _allItems = nil;
        _uploadItems = nil;
        self.state = SEAF_DENTRY_INIT;
    }
}

static BOOL SeafFPResponseHasListing(id JSON);

- (BOOL)handleData:(NSString *)oid data:(id)JSON
{
    if (!SeafFPResponseHasListing(JSON)) return NO;
    if ([@"uptodate" isEqual:JSON]) return NO;
    @synchronized(self) {
        if (oid && _items && [oid isEqualToString:self.ooid]) return NO;
    }
    
    // v2.1: the server returns a dictionary { "dirent_list": [...] }
    NSArray *dirArray = nil;
    if ([JSON isKindOfClass:[NSDictionary class]]) {
        dirArray = JSON[@"dirent_list"];
        if (![dirArray isKindOfClass:[NSArray class]]) {
            Warning("Invalid response type: %@, %@", NSStringFromClass([JSON class]), JSON);
            return false;
        }
    } else if ([JSON isKindOfClass:[NSArray class]]) { // backward compatibility
        dirArray = (NSArray *)JSON;
    } else {
        Warning("Invalid response type: %@, %@", NSStringFromClass([JSON class]), JSON);
        return NO;
    }
    
    //check if has edited file not uploaded before.
    SeafAccountTaskQueue *accountQueue = [SeafDataTaskManager.sharedObject accountQueueForConnection:self.connection];
    NSArray *allUpLoadTasks = [accountQueue getNeedUploadTasks];
    
    NSMutableArray *newItems = [NSMutableArray array];
    NSMutableArray<SeafFileStatus *> *statusArray = [NSMutableArray array]; // useFor sync status

    for (NSDictionary *itemInfo in dirArray) {
        if ([itemInfo objectForKey:@"name"] == [NSNull null])
            continue;
        SeafBase *newItem = nil;
        NSString *type = [itemInfo objectForKey:@"type"];
        NSString *name = [itemInfo objectForKey:@"name"];
        // A resumable upload's staging file exists only until it is renamed
        // to its real name; never show it (resumable plan §3.3).
        if ([type isEqual:@"file"] && [SeafResumableUploadPolicy isStagingName:name])
            continue;
        NSString *path = [self.path stringByAppendingPathComponent:name];

        if ([type isEqual:@"file"]) {
            newItem = [[SeafFile alloc] initWithConnection:self.connection oid:[itemInfo objectForKey:@"id"] repoId:self.repoId name:name path:path mtime:[[itemInfo objectForKey:@"mtime"] integerValue:0] size:[[itemInfo objectForKey:@"size"] integerValue:0]];
            // Keep "" rather than nil when the listing carries no thumbnail source, so
            // the thumb gate can tell "server listed none" from "unknown" (search
            // results, entries not built from a listing). See SeafFile.thumbnailURLStr.
            NSString *thumbSrc = [itemInfo objectForKey:@"encoded_thumbnail_src"];
            ((SeafFile *)newItem).thumbnailURLStr = [thumbSrc isKindOfClass:[NSString class]] ? thumbSrc : @"";
            SeafRepo *repo = [self.connection getRepo:self.repoId];
            if ([self.name isEqualToString:repo.name]) {
                newItem.fullPath = [NSString stringWithFormat:@"/%@", self.name];
            } else {
                newItem.fullPath = [NSString stringWithFormat:@"/%@/%@",repo.name,self.name];
            }
            
            NSNumber *mtimeNumber = [itemInfo objectForKey:@"mtime"];

            NSString *fOid = [itemInfo objectForKey:@"id"];
            
            if (allUpLoadTasks.count > 0) {//if have uploadTask
                for (SeafUploadFile *file in allUpLoadTasks) {
                    //check and set uploadFile to SeafFile
                    if ((file.editedFileOid != nil) && [file.editedFileOid isEqualToString:fOid]) {
                        SeafFile *fileItem = (SeafFile *)newItem;
                        fileItem.ufile = file;
                        [fileItem setMpath:file.lpath];
                        fileItem.ufile.delegate = fileItem;
                        newItem = fileItem;
                    }
                }
            }
            
            SeafFileStatus *fStatus = [self parseFileStatus:itemInfo];
            fStatus.dirId = oid;
            if (fStatus) {
                [statusArray addObject:fStatus];
            }
            
        } else if ([type isEqual:@"dir"]) {
            newItem = [[SeafDir alloc] initWithConnection:self.connection oid:[itemInfo objectForKey:@"id"] repoId:self.repoId perm:[itemInfo objectForKey:@"permission"] name:name path:path mtime:[[itemInfo objectForKey:@"mtime"] integerValue:0]];
        }
        [newItems addObject:newItem];
    }
    
    if ([Utils isMainApp]) {
        [[SeafRealmManager shared] updateFileStatuses:statusArray];
    }

    [self buildFileIndexFromItems:newItems];
    [self loadedItems:newItems];
    self.ooid = oid;
    return YES;
}

- (SeafFileStatus *)parseFileStatus:(NSDictionary *)json {
    if (!json || ![json isKindOfClass:[NSDictionary class]]) {
        Debug(@"Invalid JSON data");
        return nil;
    }
    
    SeafFileStatus *fileStatus = [[SeafFileStatus alloc] init];
    NSString *fileName = json[@"name"] ?: @"";
    fileStatus.uniquePath     = [Utils uniquePathWithUniKey:self.uniqueKey fileName:fileName];
    fileStatus.serverOID      = json[@"id"]     ?: @"";
    fileStatus.serverMTime    = [json[@"mtime"] floatValue];
    fileStatus.fileSize       = [json[@"size"]  floatValue];
    fileStatus.isStarred      = [json[@"starred"] boolValue];
    fileStatus.accountIdentifier = self.connection.accountIdentifier;
    
    fileStatus.fileName = [json objectForKey:@"name"] ?: @"";
    fileStatus.dirPath = self.path;

    return fileStatus;
}

- (void)handleResponse:(NSHTTPURLResponse *)response json:(id)JSON
{
    if (!SeafFPResponseHasListing(JSON)) { self.state = SEAF_DENTRY_INIT; return; }
    @synchronized(self) {
        self.state = SEAF_DENTRY_UPTODATE;
        NSString *curId = nil;
        if ([JSON isKindOfClass:[NSDictionary class]]) {
            curId = JSON[@"dir_id"];
        }
        if (!curId) {
            curId = [[response allHeaderFields] objectForKey:@"oid"];
        }
        if (!curId && ![self.oid isEqualToString:self.ooid]) {
            curId = self.oid;
        }
        if ([self handleData:curId data:JSON]) {
            self.ooid = curId;
            NSString *dirPerm = [JSON isKindOfClass:[NSDictionary class]]
                ? JSON[@"user_perm"]
                : [[response allHeaderFields] objectForKey:@"dir_perm"];

            if ([dirPerm isKindOfClass:[NSString class]] && dirPerm.length > 0) {
                self.perm = dirPerm;
            }
            [self savetoCache:JSON cacheOid:curId ?: self.oid perm:self.perm];
            [self.delegate download:self complete:true];
        } else {
            Debug("Already uptodate oid=%@, path=%@\n", self.ooid, self.path);
            self.state = SEAF_DENTRY_UPTODATE;
            [self.delegate download:self complete:false];
        }
        if (curId && ![self.oid isEqualToString:curId]) {
            self.oid = curId;
        }
    }
}

- (NSString *)url
{
    // with_thumbnail=true makes Seahub add encoded_thumbnail_src to every file it
    // can thumbnail on this deployment; video/sdoc only get one when
    // thumbnail-server is enabled. Consumed by SeafFile.thumbnailURLStr.
    NSString *requestStr = [NSString stringWithFormat:API_URL_V21"/repos/%@/dir/?p=%@&with_thumbnail=true", self.repoId, [self.path escapedUrl]];
    return requestStr;
}

/*
 curl -D a.txt -H 'Cookie:sessionid=7eb567868b5df5b22b2ba2440854589c' http://127.0.0.1:8000/api/dir/640fd90d-ef4e-490d-be1c-b34c24040da7/?p=/SSD-FTL

 [{"id": "0d6a4cc4e084fec6cde0f50d628cf4f502ced622", "type": "file", "name": "shin_SSD.pdf", "size": 1092236}, {"id": "2ac5dfb7126bea3a2038069688337bd3f64e80e2", "type": "file", "name": "FTL design exploration in reconfigurable high-performance SSD for server applications.pdf", "size": 675464}, {"id": "eee56009908153baf5cf21615cea00cba657cb0a", "type": "file", "name": "DFTL.pdf", "size": 1232088}, {"id": "97eb7fd4f9ad45c821ed3ddd662c5d2b27ab7e45", "type": "file", "name": "BPLRU a buffer management scheme for improving random writes in flash storage.pdf", "size": 1113100}, {"id": "1578adbc33c143f68c5a79b421f1d9d7f0d52bc8", "type": "file", "name": "Algorithms and Data Structures for Flash Memories.pdf", "size": 689915}, {"id": "8dd0a3be9289aea6795c1203351691fcc1373fbb", "type": "file", "name": "2006-Intel TR-Understanding the flash translation layer (FTL)specification.pdf", "size": 84054}]
 */
- (void)loadContentSuccess:(void (^)(SeafDir *dir)) success failure:(void (^)(SeafDir *dir, NSError *error))failure
{
    [self loadContentSuccess:success failure:failure requireListing:NO];
}

- (void)loadContentSuccess:(void (^)(SeafDir *dir))success failure:(void (^)(SeafDir *dir, NSError *error))failure
           requireListing:(BOOL)requireListing
{
    [self loadContentSuccess:success failure:failure requireListing:requireListing shouldApplyResponse:nil];
}

- (void)loadContentSuccess:(void (^)(SeafDir *dir))success failure:(void (^)(SeafDir *dir, NSError *error))failure
           requireListing:(BOOL)requireListing shouldApplyResponse:(BOOL (^)(void))shouldApply
{
    // Files app index (main app only): the store's seq before the request
    // lets the indexer tell whether the extension changed the directory
    // while the listing was in flight.
    long long indexStartSeq = [self fp_indexStartSeq];
    [self.connection sendRequest:self.url timeout:DIRECTORY_TIMEOUT
                    success:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON) {
                        if (shouldApply && !shouldApply()) return;
                        if (requireListing && (!SeafFPResponseHasListing(JSON)
                            || ([@"uptodate" isEqual:JSON] && !self.items))) {
                            if (failure) failure(self, [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotParseResponse userInfo:nil]);
                            return;
                        }
                        // Force reload uplaodItems from task queue.
                        self->_uploadItems = nil;
                        [self handleResponse:response json:JSON];
                        if (!self.items || !SeafFPResponseHasListing(JSON)) {
                            NSError *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotParseResponse userInfo:nil];
                            if (failure) failure(self, error);
                            else [self.delegate download:self failed:error];
                            return;
                        }
                        // Also after "Already uptodate": the server confirmed
                        // that the cached items are its current listing. Not
                        // after a response that could not be parsed.
                        [self fp_indexListingForResponse:JSON startSeq:indexStartSeq];
                        if (success)  success(self);
                    }
                    failure:^(NSURLRequest *request, NSHTTPURLResponse *response, id JSON, NSError *error) {
                        if (shouldApply && !shouldApply()) return;
                        self.state = SEAF_DENTRY_INIT;
                        [self fp_indexListingForResponse:(self->_items ? @"uptodate" : nil) startSeq:-1];
                        if (failure) failure(self, error);
                        [self.delegate download:self failed:error];
                    }];
}

#pragma mark - Files app index

static BOOL SeafFPResponseHasListing(id JSON)
{
    if ([@"uptodate" isEqual:JSON]) return YES;
    if ([JSON isKindOfClass:[NSDictionary class]] && JSON[@"dir_id"]
        && ![JSON[@"dir_id"] isKindOfClass:[NSString class]]) return NO;
    id entries = [JSON isKindOfClass:[NSDictionary class]] ? JSON[@"dirent_list"] : JSON;
    if (![entries isKindOfClass:[NSArray class]]) return NO;
    for (id entry in entries) {
        if (![entry isKindOfClass:[NSDictionary class]]) return NO;
        NSString *name = entry[@"name"], *type = entry[@"type"];
        if (![name isKindOfClass:[NSString class]] || name.length == 0 || [name containsString:@"/"]
            || (![@"file" isEqual:type] && ![@"dir" isEqual:type])) return NO;
        if (entry[@"id"] && ![entry[@"id"] isKindOfClass:[NSString class]]) return NO;
    }
    return YES;
}

- (long long)fp_indexStartSeq
{
    id<SeafFPIndexingSink> indexer = [SeafConnection activeFileProviderIndexer];
    if (!indexer || !self.connection || self.repoId.length == 0 || [self isKindOfClass:[SeafRepos class]]) return -1;
    return [indexer fp_requestStartSeqForConnection:self.connection];
}

- (NSArray<NSDictionary *> *)fp_listingSnapshotForResponse:(id)JSON
{
    if (!SeafFPResponseHasListing(JSON) || ![SeafConnection activeFileProviderIndexer]
        || self.repoId.length == 0 || self.path.length == 0 || [self isKindOfClass:[SeafRepos class]]) {
        return nil;
    }
    NSArray *items = nil;
    @synchronized (self) {
        items = [_items copy];
    }
    if (!items) return nil;   // never loaded: no listing to report
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray arrayWithCapacity:items.count];
    for (SeafBase *obj in items) {
        NSDictionary *entry = SeafFPIndexEntryForBase(obj);
        if (entry[SeafFPIndexKeyName]) [entries addObject:entry];
    }
    return entries;
}

- (void)fp_indexListingForResponse:(id)JSON startSeq:(long long)startSeq
{
    id<SeafFPIndexingSink> indexer = [SeafConnection activeFileProviderIndexer];
    if (!indexer || !self.connection) return;
    NSArray<NSDictionary *> *entries = [self fp_listingSnapshotForResponse:JSON];
    if (!entries) return;
    [indexer fp_indexListing:entries ofRepo:self.repoId directory:self.path connection:self.connection requestStartSeq:startSeq];
}

- (void)realLoadContent
{
    [self loadContentSuccess:nil failure:nil];
}

- (void)updateItems:(NSMutableArray *)items
{
    @synchronized(self) {
        int i = 0;
        if (!_items)
            _items = items;
        else {
            NSMutableDictionary *dict = [[NSMutableDictionary alloc] init];
            for (SeafBase *obj in _items) {
                [dict setObject:obj forKey:[obj key]];
            }
            for (i = 0; i < [items count]; ++i) {
                SeafBase *obj = (SeafBase*)[items objectAtIndex:i];
                SeafBase *oldObj = [dict objectForKey:[obj key]];
                if (oldObj && [obj class] == [oldObj class]) {
                    [oldObj updateWithEntry:obj];
                    [items replaceObjectAtIndex:i withObject:oldObj];
                }
            }
            _items = items;
        }
        _allItems = nil;
    }
}

- (void)updateWithEntry:(SeafBase *)entry
{
    [super updateWithEntry:entry];
    SeafDir *dir = (SeafDir *)entry;
    self.mtime = dir.mtime;
    self.perm = dir.perm;
}

- (BOOL)checkSorted:(NSArray *)items
{
    NSComparator cmp = [self getCmpFunc];
    int i;
    for (i = 1; i < [items count]; ++i) {
        id obj1 = [items objectAtIndex:i-1];
        id obj2 = [items objectAtIndex:i];
        if (cmp(obj1, obj2) == NSOrderedDescending)
            return NO;
    }
    return YES;
}

- (void)sortItems:(NSMutableArray *)items
{
    if ([self checkSorted:items] == NO) {
        @try {
            [items sortUsingComparator:[self getCmpFunc]];
        }
        @catch (NSException *exception) {
        }
        @finally {
        }
    }
}

- (NSString *)configKeyForSort
{
    return @"SORT_KEY_FILE";
}

- (void)saveSortKey:(NSString *)keyName
{
    NSString *confKey = [self configKeyForSort];
    [SeafStorage.sharedObject setObject:keyName forKey:confKey];
}

- (void)reSortItemsByName
{
    [self saveSortKey:@"NAME"];
     _allItems = nil;
}

- (void)reSortItemsByMtime
{
    [self saveSortKey:@"MTIME"];
     _allItems = nil;
}

- (NSString *)currentSortKey
{
    id key = [SeafStorage.sharedObject objectForKey:[self configKeyForSort]];
    if ([key isKindOfClass:[NSString class]] && [@"MTIME" caseInsensitiveCompare:key] == NSOrderedSame) {
        return @"MTIME";
    }
    return @"NAME";
}

- (NSComparator)getCmpFunc
{
    return [[self currentSortKey] isEqualToString:@"MTIME"] ? seafSortByMtime : seafSortByName;
}

- (void)loadedItems:(NSMutableArray *)items
{
    [self updateItems:items];
}

- (void)clearCache
{
    @synchronized(self) {
        self.state = SEAF_DENTRY_INIT;
        _items = nil;
        _allItems = nil;
    }
    [self.connection removeKey:self.cacheKey entityName:ENTITY_DIRECTORY];
}

- (BOOL)savetoCache:(id)JSON cacheOid:(NSString *)cacheOid perm:(NSString *)permStr
{
    if (!JSON) return NO;
    NSMutableDictionary *dict = [NSMutableDictionary new];
    [dict setObject:JSON forKey:@"data"];
    if (cacheOid) [dict setObject:cacheOid forKey:@"oid"];
    if (permStr) [dict setObject:permStr forKey:@"perm"];

    NSString *value = [[NSString alloc] initWithData:[Utils JSONEncode:dict] encoding:NSUTF8StringEncoding];
    return [self.connection setValue:value forKey:self.cacheKey entityName:ENTITY_DIRECTORY];
}

- (BOOL)realLoadCache
{
    NSDictionary *dict = [self.connection getCachedJson:self.cacheKey entityName:ENTITY_DIRECTORY];
    if (!dict) {
        return NO;
    }
    NSString *oid = [dict objectForKey:@"oid"];
    NSString *perm = [dict objectForKey:@"perm"];
    self.perm = perm;
    BOOL updated = [self handleData:oid data:[dict objectForKey:@"data"]];
    // Browsing a cached directory must also make its known children available
    // to Files. An unknown request seq only inserts unknown paths; it cannot
    // overwrite newer extension records or delete children from a stale cache.
    [self fp_indexListingForResponse:dict[@"data"] startSeq:-1];
    [self.delegate download:self complete:updated];
    return YES;
}

- (NSArray *)allItems
{
    // The sort order is shared by all folders, so it may have been changed in another
    // folder since this list was cached; re-sort instead of returning the old order.
    NSString *sortKey = [self currentSortKey];
    if (_allItems && [sortKey isEqualToString:self.allItemsSortKey])
        return _allItems;

    NSMutableArray *arr = [[NSMutableArray alloc] init];
    [arr addObjectsFromArray:_items];
     @synchronized(_uploadLock) {
         [arr addObjectsFromArray:self.uploadItems];
     }
    [self sortItems:arr];
    _allItems = arr;
    self.allItemsSortKey = sortKey;
    return _allItems;
}

- (BOOL)nameExist:(NSString *)name
{
    for (SeafBase *entry in _items) {
        if ([[name precomposedStringWithCanonicalMapping] caseInsensitiveCompare:[entry.name precomposedStringWithCanonicalMapping]] == NSOrderedSame)
            return true;
    }
    return false;
}

- (NSString *)actualNameForCaseInsensitiveMatch:(NSString *)name
{
    for (SeafBase *entry in _items) {
        if ([[name precomposedStringWithCanonicalMapping] caseInsensitiveCompare:[entry.name precomposedStringWithCanonicalMapping]] == NSOrderedSame) {
            return entry.name;
        }
    }
    return nil;
}

- (SeafDirNameLookup)caseInsensitiveNameLookup
{
    NSMutableArray<NSString *> *names;
    @synchronized(self) {
        NSArray *items = _items;
        names = [NSMutableArray arrayWithCapacity:items.count];
        for (SeafBase *entry in items) {
            if (entry.name) [names addObject:entry.name];
        }
    }
    NSMutableArray<NSString *> *keys = [NSMutableArray arrayWithCapacity:names.count];
    NSMutableDictionary<NSString *, NSString *> *originalNames = [NSMutableDictionary dictionaryWithCapacity:names.count];
    for (NSString *originalName in names) {
        NSString *key = originalName.precomposedStringWithCanonicalMapping;
        if (key && !originalNames[key]) {
            [keys addObject:key];
            originalNames[key] = originalName;
        }
    }

    NSComparator compareNames = ^NSComparisonResult(NSString *left, NSString *right) {
        return [left caseInsensitiveCompare:right];
    };
    // Keep the first entry in directory order when multiple names compare equal.
    NSArray<NSString *> *sortedKeys = [keys sortedArrayWithOptions:NSSortStable usingComparator:compareNames];
    return ^NSString *(NSString *name) {
        if (!name) return nil;
        NSString *key = name.precomposedStringWithCanonicalMapping;
        NSUInteger index = [sortedKeys indexOfObject:key
                                        inSortedRange:NSMakeRange(0, sortedKeys.count)
                                              options:NSBinarySearchingFirstEqual
                                      usingComparator:compareNames];
        return index == NSNotFound ? nil : originalNames[sortedKeys[index]];
    };
}

- (void)loadContent:(BOOL)force;
{
    if (force) {
        _uploadItems = nil;
        self.ooid = nil;
    }
    _allItems = nil;
    [super loadContent:force];
    Debug("repoId:%@, %@, path:%@, loading ... cached:%d %@, editable:%d, state:%d\n", self.repoId, self.name, self.path, self.hasCache, self.ooid, self.editable, self.state);
}

- (NSMutableArray *)uploadItems
{
    if (self.path && !_uploadItems)
        _uploadItems = [NSMutableArray arrayWithArray:[[SeafDataTaskManager sharedObject] getUploadTasksInDir:self connection:self.connection]];
    
    return _uploadItems;
}

- (NSArray *)uploadFiles
{
    @synchronized(_uploadLock) {
        return [NSArray arrayWithArray:self.uploadItems];
    }
}

- (void)addUploadFile:(SeafUploadFile *)file
{
    @synchronized(_uploadLock) {
        if ([self.uploadItems containsObject:file]) return;
    }
    file.udir = self;
    @synchronized(_uploadLock) {
        [self.uploadItems addObject:file];
    }
    _allItems = nil;
    if (!file.uploadFileAutoSync) [self.delegate download:self complete:true];
}

- (void)removeUploadItem:(SeafUploadFile *)ufile
{
    @synchronized(_uploadLock) {
        [self.uploadItems removeObject:ufile];
    }
    _allItems = nil;
}

- (NSArray *)subDirs
{
    NSMutableArray *arr = [[NSMutableArray alloc] init];
    for (SeafBase *entry in self.items) {
        if ([entry isKindOfClass:[SeafDir class]])
            [arr addObject:entry];
    }
    return arr;
}

- (NSString *)detailText
{
    if (self.mtime > 0) {
        return [SeafDateFormatter stringFromLongLong:self.mtime];
    }
    return @"";
}

#pragma mark - File Size Index for Live Photo Detection

- (void)buildFileIndexFromItems:(NSArray *)items {
    NSMutableDictionary<NSString *, NSNumber *> *fileIndex = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *lowercaseIndex = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSString *> *baseNameIndex = [NSMutableDictionary dictionary];
    
    for (SeafBase *item in items) {
        if ([item isKindOfClass:[SeafFile class]]) {
            SeafFile *file = (SeafFile *)item;
            NSString *name = file.name;
            if (name) {
                fileIndex[name] = @(file.filesize);
                lowercaseIndex[name.lowercaseString] = name;
                
                // Build base name index (without extension) for backup duplicate detection
                NSString *baseName = [name stringByDeletingPathExtension];
                NSString *lowerBaseName = baseName.lowercaseString;
                if (!baseNameIndex[lowerBaseName]) {
                    baseNameIndex[lowerBaseName] = name;
                }
            }
        }
    }
    
    self.serverFileIndex = [fileIndex copy];
    self.serverFileLowercaseIndex = [lowercaseIndex copy];
    self.serverFileBaseNameIndex = [baseNameIndex copy];
}

- (NSNumber *)fileSizeForName:(NSString *)name {
    if (!name || !self.serverFileLowercaseIndex || !self.serverFileIndex) {
        return nil;
    }
    
    NSString *actualName = self.serverFileLowercaseIndex[name.lowercaseString];
    if (!actualName) {
        return nil;
    }
    
    return self.serverFileIndex[actualName];
}

- (BOOL)baseNameExist:(NSString *)baseName {
    if (!baseName || !self.serverFileBaseNameIndex) {
        return NO;
    }
    return self.serverFileBaseNameIndex[baseName.lowercaseString] != nil;
}

@end
