#import <XCTest/XCTest.h>

// These declarations let the app-hosted test use the real models without Pod headers.
@interface NSObject (DirectoryPathTestAPI)
+ (id)sharedObject;
- (instancetype)initWithUrl:(NSString *)url cacheProvider:(id)cacheProvider;
- (instancetype)initWithConnection:(id)connection Info:(NSDictionary *)info;
- (instancetype)initWithConnection:(id)connection oid:(NSString *)oid repoId:(NSString *)repoId
                              perm:(NSString *)perm name:(NSString *)name path:(NSString *)path
                             mtime:(long long)mtime;
- (void)handleResponse:(NSHTTPURLResponse *)response json:(id)json;
- (NSArray *)items;
- (NSString *)path;
- (void)removeAccountQueue:(id)connection;
@end

static NSString *const TestRepoID = @"00000000-0000-4000-8000-000000000001";

@interface DirectoryPathTests : XCTestCase
@property (nonatomic, strong) id connection;
@end

@implementation DirectoryPathTests

- (void)setUp {
    [super setUp];
    NSString *url = [NSString stringWithFormat:@"https://%@.example.invalid", NSUUID.UUID.UUIDString];
    self.connection = [[NSClassFromString(@"SeafConnection") alloc] initWithUrl:url cacheProvider:nil];
    XCTAssertNotNil(self.connection);
}

- (void)tearDown {
    [[NSClassFromString(@"SeafDataTaskManager") sharedObject] removeAccountQueue:self.connection];
    [super tearDown];
}

- (id)childNamed:(NSString *)name inDirectory:(id)directory {
    // The v2.1 directory response carries an entry name and no absolute child path.
    NSDictionary *listing = @{
        @"dir_id": @"0123456789abcdef0123456789abcdef01234567",
        @"user_perm": @"rw",
        @"dirent_list": @[@{
            @"type": @"dir",
            @"name": name,
            @"id": @"89abcdef0123456789abcdef0123456789abcdef",
            @"permission": @"rw",
            @"mtime": @1700000000,
        }],
    };
    NSURL *url = [NSURL URLWithString:@"https://example.invalid/api/v2.1/repos/test/dir/"];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:200
                                                             HTTPVersion:@"HTTP/1.1" headerFields:nil];
    [directory handleResponse:response json:listing];
    XCTAssertEqual([directory items].count, 1u);
    return [directory items].firstObject;
}

- (void)testChildOfStarredFolderHasCanonicalUploadPath {
    // The starred-items API returns a trailing slash on a directory.
    id starred = [[NSClassFromString(@"SeafStarredDir") alloc]
        initWithConnection:self.connection Info:@{
            @"repo_id": TestRepoID, @"obj_name": @"Parent", @"repo_name": @"Test Library",
            @"is_dir": @YES, @"repo_encrypted": @NO, @"deleted": @NO,
            @"mtime": @"2024-01-01T00:00:00Z", @"path": @"/Parent/",
        }];
    id child = [self childNamed:@"Child" inDirectory:starred];

    XCTAssertEqualObjects([child path], @"/Parent/Child");
}

- (void)testChildReachedFromLibraryRootHasCanonicalUploadPath {
    id root = [[NSClassFromString(@"SeafDir") alloc] initWithConnection:self.connection oid:nil
                                                              repoId:TestRepoID perm:@"rw"
                                                                name:@"Test Library" path:@"/" mtime:0];
    id parent = [self childNamed:@"Parent" inDirectory:root];
    XCTAssertEqualObjects([parent path], @"/Parent");

    id child = [self childNamed:@"Child" inDirectory:parent];
    XCTAssertEqualObjects([child path], @"/Parent/Child");
}

@end
