#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#import <LocalAuthentication/LocalAuthentication.h>

// App-hosted tests use the real connection preferences and controller actions.
// Narrow declarations avoid importing the app's Pod headers into this target.
@interface SeafConnection : NSObject
@property (nonatomic, copy) NSString *accountIdentifier;
@property (nonatomic) BOOL touchIdEnabled;
@property (nonatomic) BOOL allowFilesAppWithTouchId;
@end

@interface SeafStorage : NSObject
+ (instancetype)sharedObject;
- (void)removeObjectForKey:(NSString *)key;
@end

@interface SeafSettingsViewController : UITableViewController
@property (nonatomic, strong) SeafConnection *connection;
@property (nonatomic, strong) UISwitch *enableTouchIDSwitch;
@property (nonatomic, readonly) NSString *filesSyncFailure;
- (void)requestTouchIdForConnection:(SeafConnection *)conn biometry:(LABiometryType)biometry;
- (void)enableTouchIDSwtichFlip:(UISwitch *)sender;
- (void)filesAccessSwitchFlip:(UISwitch *)sender;
- (UITableViewCell *)filesAccessCell;
- (BOOL)isFilesSyncIndexPath:(NSIndexPath *)path;
- (void)retryFailedFilesSyncIfVisible:(NSNotification *)notification;
- (void)updateSyncInfo;
- (void)uploadTaskStatusChanged:(NSNotification *)notification;
@end

@interface FilesTestAccount : SeafConnection
@end
@implementation FilesTestAccount
- (NSString *)address { return @"https://files.invalid"; }
- (NSString *)username { return self.accountIdentifier; }
@end

@interface FilesTestSettings : SeafSettingsViewController
@property (nonatomic, copy) void (^answer)(BOOL);
@property (nonatomic, copy) void (^finish)(NSError *);
@property (nonatomic) BOOL destructive;
@property (nonatomic) BOOL hidden;
@property (nonatomic) NSUInteger requests;
@end

@implementation FilesTestSettings
- (void)updateAccountInfo {} // No network or storyboard required.
- (UITableView *)tableView { return nil; }
- (BOOL)isVisible { return !self.hidden; }
- (id)filesDomainManager { return self; }
- (void)ensureDomainForConnection:(SeafConnection *)conn completion:(void (^)(NSError *))completion {
    self.requests++;
    self.finish = completion;
}
- (void)confirmWithTitle:(NSString *)title message:(NSString *)message
            confirmTitle:(NSString *)confirmTitle destructive:(BOOL)destructive
              completion:(void (^)(BOOL))completion {
    self.destructive = destructive;
    self.answer = completion;
}
- (void)respond:(BOOL)confirmed {
    void (^answer)(BOOL) = self.answer;
    self.answer = nil;
    if (answer) answer(confirmed);
}
@end

@interface FilesAccessTests : XCTestCase
@property (nonatomic, strong) FilesTestAccount *account;
@property (nonatomic, strong) FilesTestSettings *settings;
@end

@implementation FilesAccessTests
- (void)setUp {
    [super setUp];
    self.account = [FilesTestAccount new];
    self.account.accountIdentifier = NSUUID.UUID.UUIDString;
    self.settings = [FilesTestSettings new];
    self.settings.enableTouchIDSwitch = [UISwitch new];
    self.settings.connection = self.account;
}

- (void)tearDown {
    self.settings.answer = nil;
    for (NSString *suffix in @[@"/settings", @"/touchIdEnabled", @"/allowFilesAppWithTouchId"]) {
        [SeafStorage.sharedObject removeObjectForKey:[self.account.accountIdentifier stringByAppendingString:suffix]];
    }
    [super tearDown];
}

- (void)completeWithFailure:(BOOL)failure {
    void (^finish)(NSError *) = self.settings.finish;
    self.settings.finish = nil;
    XCTAssertNotNil(finish);
    if (!finish) return;
    XCTestExpectation *done = [self expectationWithDescription:@"Files response handled on main queue"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        finish(failure ? [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError userInfo:nil] : nil);
        dispatch_async(dispatch_get_main_queue(), ^{ [done fulfill]; });
    });
    [self waitForExpectations:@[done] timeout:3];
}

- (UISwitch *)toggleFiles {
    UISwitch *toggle = (UISwitch *)self.settings.filesAccessCell.accessoryView;
    toggle.on = !toggle.on;
    [self.settings filesAccessSwitchFlip:toggle];
    return toggle;
}

- (void)testCancelEitherRemovalLeavesSettingsAndDomainUntouched {
    self.settings.enableTouchIDSwitch.on = YES;
    [self.settings requestTouchIdForConnection:self.account biometry:LABiometryTypeFaceID];
    XCTAssertTrue(self.settings.destructive);
    XCTAssertFalse(self.account.touchIdEnabled);
    [self.settings respond:NO];
    XCTAssertFalse(self.settings.enableTouchIDSwitch.on);
    XCTAssertFalse(self.account.touchIdEnabled);

    self.account.touchIdEnabled = YES;
    self.account.allowFilesAppWithTouchId = YES;
    UISwitch *toggle = [self toggleFiles];
    XCTAssertTrue(self.settings.destructive);
    XCTAssertTrue(self.account.allowFilesAppWithTouchId);
    [self.settings respond:NO];
    XCTAssertTrue(toggle.on);
    XCTAssertTrue(self.account.allowFilesAppWithTouchId);
    XCTAssertEqual(self.settings.requests, 0U);
}

- (void)testRegistrationFailureKeepsPermissionAndRetryDoesNotAskAgain {
    self.account.touchIdEnabled = YES;
    UISwitch *toggle = [self toggleFiles];
    XCTAssertFalse(self.settings.destructive);
    XCTAssertFalse(self.account.allowFilesAppWithTouchId);
    [self.settings respond:YES];
    XCTAssertTrue(self.account.allowFilesAppWithTouchId);
    XCTAssertFalse(self.settings.enableTouchIDSwitch.enabled);
    XCTAssertFalse(toggle.enabled);
    [self toggleFiles];
    XCTAssertNil(self.settings.answer);
    XCTAssertTrue(self.account.allowFilesAppWithTouchId);
    [self completeWithFailure:YES];
    XCTAssertNotNil(self.settings.filesSyncFailure);
    XCTAssertTrue(self.settings.enableTouchIDSwitch.enabled);
    XCTAssertTrue(toggle.enabled);
    XCTAssertTrue(self.account.allowFilesAppWithTouchId);
    [self.settings respond:YES];
    XCTAssertEqual(self.settings.requests, 2U);
    [self completeWithFailure:NO];
    XCTAssertNil(self.settings.filesSyncFailure);
    XCTAssertTrue(self.account.allowFilesAppWithTouchId);
}

- (void)testRemovalFailureKeepsProtectionAndRetryWorksAfterDismissingAlert {
    [self.settings requestTouchIdForConnection:self.account biometry:LABiometryTypeTouchID];
    [self.settings respond:YES];
    [self completeWithFailure:YES];
    XCTAssertTrue(self.account.touchIdEnabled);
    XCTAssertFalse(self.account.allowFilesAppWithTouchId);
    [self.settings respond:NO];
    NSIndexPath *path = [NSIndexPath indexPathForRow:4 inSection:0];
    XCTAssertTrue([self.settings isFilesSyncIndexPath:path]);
    [self.settings tableView:[UITableView new] didSelectRowAtIndexPath:path];
    [self completeWithFailure:NO];
    XCTAssertFalse([self.settings isFilesSyncIndexPath:path]);
    XCTAssertTrue(self.account.touchIdEnabled);
}

- (void)testRevocationFailureStillDeniesAccessWhenPageIsHidden {
    self.account.touchIdEnabled = YES;
    self.account.allowFilesAppWithTouchId = YES;
    [self toggleFiles];
    [self.settings respond:YES];
    self.settings.hidden = YES;
    [self completeWithFailure:YES];
    XCTAssertFalse(self.account.allowFilesAppWithTouchId);
    XCTAssertNil(self.settings.answer);
    XCTAssertNotNil(self.settings.filesSyncFailure);
    self.settings.hidden = NO;
    [self.settings retryFailedFilesSyncIfVisible:nil];
    [self completeWithFailure:NO];
    XCTAssertNil(self.settings.filesSyncFailure);
}

- (void)testTurningOffProtectionLeavesRetryEvenWithoutFilesSwitch {
    self.account.touchIdEnabled = YES;
    self.settings.enableTouchIDSwitch.on = NO;
    [self.settings enableTouchIDSwtichFlip:self.settings.enableTouchIDSwitch];
    XCTAssertNil(self.settings.answer);
    [self completeWithFailure:YES];
    XCTAssertFalse(self.account.touchIdEnabled);
    XCTAssertTrue([self.settings isFilesSyncIndexPath:[NSIndexPath indexPathForRow:3 inSection:0]]);
}

- (void)testOldFailureIgnoredAfterSwitchingAccountsAndBack {
    self.account.touchIdEnabled = YES;
    [self toggleFiles];
    [self.settings respond:YES];
    self.settings.connection = nil;
    self.settings.connection = self.account;
    [self completeWithFailure:YES];
    XCTAssertNil(self.settings.filesSyncFailure);
    XCTAssertNil(self.settings.answer);
    XCTAssertTrue(self.settings.enableTouchIDSwitch.enabled);
}

- (void)testOldConfirmationIgnoredAfterSwitchingAccountsAndBack {
    [self.settings requestTouchIdForConnection:self.account biometry:LABiometryTypeFaceID];
    XCTAssertNotNil(self.settings.answer);
    self.settings.connection = nil;
    self.settings.connection = self.account;
    [self.settings respond:YES];
    XCTAssertFalse(self.account.touchIdEnabled);
    XCTAssertEqual(self.settings.requests, 0U);
}

- (void)testUploadStatusNotificationWithNilConnectionDoesNotCrash {
    self.settings.connection = nil;
    [self.settings updateSyncInfo];
    [self.settings uploadTaskStatusChanged:[NSNotification notificationWithName:@"SeafUploadTaskStatusChanged" object:nil]];
    XCTestExpectation *drained = [self expectationWithDescription:@"main queue drained"];
    dispatch_async(dispatch_get_main_queue(), ^{
        [drained fulfill];
    });
    [self waitForExpectations:@[drained] timeout:2.0];
    id taskManagerClass = NSClassFromString(@"SeafDataTaskManager");
    id sharedManager = [taskManagerClass performSelector:@selector(sharedObject)];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    XCTAssertNil([sharedManager performSelector:@selector(accountQueueForConnection:) withObject:nil]);
#pragma clang diagnostic pop
}
@end
