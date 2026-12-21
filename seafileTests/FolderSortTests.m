#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>

// Narrow declarations keep these app-hosted tests independent of Pod headers.
@interface NSObject (FolderSortTestAPI)
+ (id)sharedObject;
- (instancetype)initWithConnection:(id)connection oid:(NSString *)oid repoId:(NSString *)repoId
                              perm:(NSString *)perm name:(NSString *)name path:(NSString *)path mtime:(long long)mtime;
- (instancetype)initWithConnection:(id)connection oid:(NSString *)oid repoId:(NSString *)repoId
                              name:(NSString *)name path:(NSString *)path mtime:(long long)mtime size:(unsigned long long)size;
- (void)sortItems:(NSMutableArray *)items;
- (void)reSortItemsByName;
- (void)reSortItemsByMtime;
- (void)loadedItems:(NSMutableArray *)items;
- (NSArray *)allItems;
- (NSString *)currentSortKey;
+ (NSString *)selectedSortTitle:(id)directory;
+ (id)actionSheetWithTitles:(NSArray *)titles;
- (void)setCheckedTitles:(NSArray<NSString *> *)titles;
@end

@protocol FolderSortStorage <NSObject>
- (id)objectForKey:(NSString *)key;
- (void)setObject:(id)value forKey:(NSString *)key;
- (void)removeObjectForKey:(NSString *)key;
@end

static NSString *const FolderSortKey = @"SORT_KEY_FILE";

@interface FolderSortTests : XCTestCase
@property (nonatomic, strong) id<FolderSortStorage> storage;
@property (nonatomic, strong) id savedSortKey;
@property (nonatomic, strong) id directory;
@end

@implementation FolderSortTests

- (void)setUp {
    [super setUp];
    self.storage = [NSClassFromString(@"SeafStorage") sharedObject];
    XCTAssertNotNil(self.storage);
    self.savedSortKey = [self.storage objectForKey:FolderSortKey];
    self.directory = [self dirNamed:@"root" mtime:0];
}

- (void)tearDown {
    // Leave the simulator's own sort setting as it was.
    if (self.savedSortKey) {
        [self.storage setObject:self.savedSortKey forKey:FolderSortKey];
    } else {
        [self.storage removeObjectForKey:FolderSortKey];
    }
    [super tearDown];
}

- (id)dirNamed:(NSString *)name mtime:(long long)mtime {
    return [[NSClassFromString(@"SeafDir") alloc] initWithConnection:nil oid:nil repoId:@"fixture" perm:@"rw"
                                                                name:name path:[@"/" stringByAppendingString:name] mtime:mtime];
}

- (id)fileNamed:(NSString *)name mtime:(long long)mtime {
    return [[NSClassFromString(@"SeafFile") alloc] initWithConnection:nil oid:nil repoId:@"fixture"
                                                                 name:name path:[@"/" stringByAppendingString:name] mtime:mtime size:0];
}

- (NSArray<NSString *> *)sortedNames:(NSArray *)items {
    NSMutableArray *sorted = [items mutableCopy];
    [self.directory sortItems:sorted];
    return [sorted valueForKey:@"name"];
}

- (NSArray *)mixedItems {
    // Time order differs from name order for both folders and files, and folder and file
    // times are interleaved, so a mixed sort would split the folders up.
    return @[[self fileNamed:@"b.txt" mtime:400],
             [self dirNamed:@"Folder 2" mtime:100],
             [self fileNamed:@"a.txt" mtime:200],
             [self dirNamed:@"Folder 10" mtime:500],
             [self dirNamed:@"folder 3" mtime:300]];
}

- (void)testMtimeSortOrdersFoldersByTimeBeforeFiles {
    [self.directory reSortItemsByMtime];
    XCTAssertEqualObjects([self sortedNames:[self mixedItems]],
                          (@[@"Folder 10", @"folder 3", @"Folder 2", @"b.txt", @"a.txt"]));
}

- (void)testNameSortOrdersFoldersNaturallyBeforeFiles {
    [self.directory reSortItemsByName];
    XCTAssertEqualObjects([self sortedNames:[self mixedItems]],
                          (@[@"Folder 2", @"folder 3", @"Folder 10", @"a.txt", @"b.txt"]));
}

- (void)testSwitchingSortReordersFolders {
    NSArray *items = @[[self dirNamed:@"Alpha" mtime:100], [self dirNamed:@"Beta" mtime:200]];
    [self.directory reSortItemsByName];
    XCTAssertEqualObjects([self sortedNames:items], (@[@"Alpha", @"Beta"]));
    [self.directory reSortItemsByMtime];
    XCTAssertEqualObjects([self sortedNames:items], (@[@"Beta", @"Alpha"]));
}

- (void)testNameSortPutsChineseAfterOtherNamesConsistently {
    // Chinese names used to count as plain letters against ASCII-only names ("DeepSearchDir")
    // but not against names with spaces ("Camera Uploads"), so "项目" landed between them.
    [self.directory reSortItemsByName];
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *name in @[@"1", @"Camera Uploads", @"项目", @"DeepSearchDir", @"images",
                             @"qqq", @"StarTestDir", @"WebSyncDir", @"报告"]) {
        [items addObject:[self dirNamed:name mtime:0]];
    }
    for (NSString *name in @[@"报告.txt", @"Bb (1).txt", @"a.txt"]) {
        [items addObject:[self fileNamed:name mtime:0]];
    }
    NSArray *expected = @[@"1", @"Camera Uploads", @"DeepSearchDir", @"images", @"qqq", @"StarTestDir",
                          @"WebSyncDir", @"报告", @"项目", @"a.txt", @"Bb (1).txt", @"报告.txt"];
    XCTAssertEqualObjects([self sortedNames:items], expected);
    XCTAssertEqualObjects([self sortedNames:[[items reverseObjectEnumerator] allObjects]], expected);
}

- (void)testCachedListFollowsSortChangedInAnotherFolder {
    // The setting is shared: changing it in a subfolder must re-sort the parent's cached
    // list too, which the parent page shows again when the user goes back.
    [self.directory reSortItemsByName];
    id parent = [self dirNamed:@"parent" mtime:0];
    // allItems also lists pending uploads, which are looked up per account; this
    // connectionless fixture has none.
    [parent setValue:[NSMutableArray array] forKey:@"uploadItems"];
    [parent loadedItems:[@[[self dirNamed:@"Alpha" mtime:100], [self dirNamed:@"Beta" mtime:200],
                           [self fileNamed:@"a.txt" mtime:100], [self fileNamed:@"b.txt" mtime:200]] mutableCopy]];
    XCTAssertEqualObjects([[parent allItems] valueForKey:@"name"], (@[@"Alpha", @"Beta", @"a.txt", @"b.txt"]));

    id child = [self dirNamed:@"child" mtime:0];
    [child reSortItemsByMtime];
    XCTAssertEqualObjects([parent currentSortKey], @"MTIME");
    XCTAssertEqualObjects([[parent allItems] valueForKey:@"name"], (@[@"Beta", @"Alpha", @"b.txt", @"a.txt"]));

    [child reSortItemsByName];
    XCTAssertEqualObjects([[parent allItems] valueForKey:@"name"], (@[@"Alpha", @"Beta", @"a.txt", @"b.txt"]));
}

- (void)testDirectoryMenuChecksSelectedSort {
    Class manager = NSClassFromString(@"SeafActionsManager");
    NSString *byName = NSLocalizedString(@"Sort by Name", @"Seafile");
    NSString *byTime = NSLocalizedString(@"Sort by Last Modifed Time", @"Seafile");
    [self.directory reSortItemsByMtime];
    XCTAssertEqualObjects([manager selectedSortTitle:self.directory], byTime);
    [self.directory reSortItemsByName];
    XCTAssertEqualObjects([manager selectedSortTitle:self.directory], byName);

    id sheet = [NSClassFromString(@"SeafActionSheet") actionSheetWithTitles:@[byName, byTime]];
    [sheet setCheckedTitles:@[byTime]];
    NSArray *buttons = [[[sheet valueForKey:@"sections"] firstObject] valueForKey:@"buttons"];
    XCTAssertEqualObjects([buttons valueForKey:@"checked"], (@[@NO, @YES]));
}

- (void)testEqualMtimeFallsBackToName {
    [self.directory reSortItemsByMtime];
    NSArray *items = @[[self fileNamed:@"z.txt" mtime:100],
                       [self dirNamed:@"Zeta" mtime:100],
                       [self fileNamed:@"m.txt" mtime:100],
                       [self dirNamed:@"Alpha" mtime:100]];
    XCTAssertEqualObjects([self sortedNames:items], (@[@"Alpha", @"Zeta", @"m.txt", @"z.txt"]));
}

// Clears the name after init, since the fixture paths are built from it.
- (id)withoutName:(id)item {
    [item setValue:nil forKey:@"name"];
    return item;
}

- (void)testNameSortToleratesNilName {
    // A nil name used to throw from the natural compare, uncaught in checkSorted:.
    [self.directory reSortItemsByName];
    NSArray *items = @[[self fileNamed:@"b.txt" mtime:0],
                       [self withoutName:[self dirNamed:@"x" mtime:0]],
                       [self fileNamed:@"a.txt" mtime:0],
                       [self dirNamed:@"Beta" mtime:0],
                       [self withoutName:[self fileNamed:@"x" mtime:0]]];
    NSArray *expected = @[NSNull.null, @"Beta", NSNull.null, @"a.txt", @"b.txt"];
    XCTAssertEqualObjects([self sortedNames:items], expected);
    XCTAssertEqualObjects([self sortedNames:[[items reverseObjectEnumerator] allObjects]], expected);
}

- (void)testMtimeSortToleratesNilNameWithEqualMtime {
    // Equal times fall back to name, so a nil name reaches the natural compare here too.
    [self.directory reSortItemsByMtime];
    NSArray *items = @[[self fileNamed:@"b.txt" mtime:100],
                       [self dirNamed:@"Zeta" mtime:100],
                       [self withoutName:[self fileNamed:@"x" mtime:100]],
                       [self fileNamed:@"a.txt" mtime:200],
                       [self withoutName:[self dirNamed:@"x" mtime:100]]];
    NSArray *expected = @[NSNull.null, @"Zeta", @"a.txt", NSNull.null, @"b.txt"];
    XCTAssertEqualObjects([self sortedNames:items], expected);
    XCTAssertEqualObjects([self sortedNames:[[items reverseObjectEnumerator] allObjects]], expected);
}

@end
