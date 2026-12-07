//
//  DocumentActionViewController.m
//  SeafFileProviderActionsUI
//
//  Created by three on 2020/7/19.
//  Copyright © 2020 Seafile. All rights reserved.
//

#import "DocumentActionViewController.h"
#import "SeafTheme.h"
#import <FileProvider/FileProvider.h>

// Mirrors SeafFPErrors in the File Provider extension.
static NSString * const kSeafFPErrorReasonKey = @"reason";
static NSString * const kSeafFPErrorReasonNotAuthenticated = @"notAuthenticated";
static NSString * const kSeafFPErrorReasonNoAccount = @"noAccount";
static NSString * const kSeafFPErrorReasonTouchIdEnabled = @"touchIdEnabled";
static NSString * const kSeafFPErrorReasonMoveNeedsResolution = @"moveNeedsResolution";
// Mirrors kSeafFPDomainPrefix in SeafFPIdentifier.m: every account domain starts with it.
static NSString * const kSeafFPAccountDomainPrefix = @"acct-";

@interface DocumentActionViewController()
@property (weak) IBOutlet UILabel *identifierLabel;
@property (weak) IBOutlet UILabel *actionTypeLabel;
@end

@implementation DocumentActionViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    [SeafTheme applyPreferenceToViewController:self];
}

- (void)prepareForActionWithIdentifier:(NSString *)actionIdentifier itemIdentifiers:(NSArray <NSFileProviderItemIdentifier> *)itemIdentifiers {
}

- (void)prepareForError:(NSError *)error {
    NSString *reason = error.userInfo[kSeafFPErrorReasonKey];
    BOOL providerError = [error.domain isEqualToString:NSFileProviderErrorDomain];
    BOOL notAuthenticated = providerError && error.code == NSFileProviderErrorNotAuthenticated;
    // nil for the system's default domain (measured on iOS 27.2), "acct-..." for ours.
    NSString *domainId = self.extensionContext.domainIdentifier;
    BOOL accountDomain = [domainId hasPrefix:kSeafFPAccountDomainPrefix];
    // Errors from our extension carry a reason and are handled by it first; only
    // a reason-less NotAuthenticated outside an account domain is the default domain.
    if ([reason isEqualToString:kSeafFPErrorReasonMoveNeedsResolution]) {
        self.identifierLabel.text = error.localizedDescription;
        self.actionTypeLabel.text = error.localizedRecoverySuggestion;
    } else if ([reason isEqualToString:kSeafFPErrorReasonNoAccount]) {
        self.identifierLabel.text = NSLocalizedString(@"There is no account available", @"Seafile");
        self.actionTypeLabel.text = NSLocalizedString(@"Please open Seafile and add an account to start", @"Seafile");
    } else if ([reason isEqualToString:kSeafFPErrorReasonTouchIdEnabled]) {
        // Normally such accounts have no domain; this is the window before the
        // app managed to remove it.
        self.identifierLabel.text = NSLocalizedString(@"Face ID / Touch ID is enabled", @"Seafile");
        self.actionTypeLabel.text = NSLocalizedString(@"Files cannot show this account while Face ID / Touch ID protection is on. Turn it off in Seafile to use the account here.", @"Seafile");
    } else if ([reason isEqualToString:kSeafFPErrorReasonNotAuthenticated] || (notAuthenticated && accountDomain)) {
        // Our extension: the session expired or an encrypted library is locked.
        self.identifierLabel.text = NSLocalizedString(@"Sign in to Seafile", @"Seafile");
        self.actionTypeLabel.text = NSLocalizedString(@"Your Seafile session has expired. Open Seafile, sign in again, then come back to Files.", @"Seafile");
    } else if (notAuthenticated) {
        // The system's default domain (issue #562): iOS shows it when no account has
        // a domain, and fails it before our extension runs, so there is no reason.
        self.identifierLabel.text = NSLocalizedString(@"Seafile isn't available here", @"Seafile");
        self.actionTypeLabel.text = NSLocalizedString(@"If Face ID / Touch ID is on in Seafile, your account won't appear here. To use it here, turn on \"Allow Access in Files App\" in Seafile settings, or turn off Face ID / Touch ID. If you haven't signed in yet, open Seafile and add an account.", @"Seafile");
    } else if (providerError && error.code == NSFileProviderErrorServerUnreachable) {
        self.identifierLabel.text = NSLocalizedString(@"Seafile server unreachable", @"Seafile");
        self.actionTypeLabel.text = NSLocalizedString(@"Check the network connection and try again.", @"Seafile");
    } else {
        self.identifierLabel.text = NSLocalizedString(@"Seafile is unavailable", @"Seafile");
        self.actionTypeLabel.text = error.localizedDescription ?: @"";
    }
}

- (IBAction)cancelButtonTapped:(id)sender {
    [self.extensionContext cancelRequestWithError:[NSError errorWithDomain:FPUIErrorDomain code:FPUIExtensionErrorCodeUserCancelled userInfo:nil]];
}

@end
