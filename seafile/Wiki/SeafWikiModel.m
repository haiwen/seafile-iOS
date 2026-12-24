//
//  SeafWikiModel.m
//  seafile
//
//  Created on 2026/5/12.
//

#import "SeafWikiModel.h"

/// Fallbacks seahub uses when a wiki has no icon/color of its own; kept identical to
/// the Android client's WikiInfoModel defaults so both render the same card.
static NSString * const kSeafWikiDefaultIconName  = @"book-bookmark-fill";
static NSString * const kSeafWikiDefaultIconColor = @"#FF9800";

NSString * const SeafWikiTypeMine   = @"mine";
NSString * const SeafWikiTypeShared = @"shared";
NSString * const SeafWikiTypeOld    = @"old";
NSString * const SeafWikiTypeGroup  = @"group";

#pragma mark - SeafWikiInfo

@implementation SeafWikiInfo

- (instancetype)initWithWiki2JSON:(NSDictionary *)json {
    if (self = [super init]) {
        _wikiId       = [self stringValue:json[@"id"]];
        _name         = [self stringValue:json[@"name"]] ?: @"";
        _owner        = [self stringValue:json[@"owner"]];
        _ownerNickname = [self stringValue:json[@"owner_nickname"]];
        _ownerAvatarUrl = [self stringValue:json[@"owner_avatar_url"]];
        _icon         = [self stringValue:json[@"icon"]];
        _color        = [self stringValue:json[@"color"]];
        _permission   = [self stringValue:json[@"permission"]];
        _publicUrl    = [self stringValue:json[@"public_url"]];
        _publicUrlPrefix = [self.class normalizedPublicUrlPrefix:[self stringValue:json[@"public_url_prefix"]]]
            ?: [self.class normalizedPublicUrlPrefix:[self stringValue:json[@"service_url"]]]
            ?: [self.class extractPublicUrlPrefixFromURL:_publicUrl];
        _publicUrlSuffix = [self stringValue:json[@"public_url_suffix"]];
        // Seahub uses the saved suffix for both the badge and the dialog.
        // Older servers may only return is_published and a full URL.
        _isPublished = _publicUrlSuffix != nil ? _publicUrlSuffix.length > 0 : [[self stringValue:json[@"is_published"]] boolValue];
        id serverRenderVal = json[@"enable_server_render"];
        _supportsServerRender = (serverRenderVal != nil && ![serverRenderVal isKindOfClass:[NSNull class]]);
        _enableServerRender = _supportsServerRender ? [serverRenderVal boolValue] : NO;
        _slug         = [self stringValue:json[@"slug"]];
        _repoId       = [self stringValue:json[@"repo_id"]];
        _type         = [self stringValue:json[@"type"]];
        _updatedAt    = [self stringValue:json[@"updated_at"]];
        _createdAt    = [self stringValue:json[@"created_at"]];
        _groupId      = 0;
    }
    return self;
}

- (instancetype)initWithWiki1JSON:(NSDictionary *)json {
    if (self = [super init]) {
        _wikiId       = [NSString stringWithFormat:@"%@", json[@"id"]];
        _isPublished  = YES; // Old wikis are always published
        _name         = [self stringValue:json[@"name"]] ?: @"";
        _owner        = [self stringValue:json[@"owner"]];
        _ownerNickname = [self stringValue:json[@"owner_nickname"]];
        _ownerAvatarUrl = [self stringValue:json[@"owner_avatar_url"]];
        _permission   = [self stringValue:json[@"permission"]];
        _publicUrl    = [self stringValue:json[@"link"]];
        _slug         = [self stringValue:json[@"slug"]];
        _repoId       = [self stringValue:json[@"repo_id"]];
        _type         = SeafWikiTypeOld;
        _updatedAt    = [self stringValue:json[@"updated_at"]];
        _createdAt    = [self stringValue:json[@"created_at"]];
        _groupId      = -3;
        _groupName    = @"Old";
        _groupOwner   = nil;
    }
    return self;
}

- (NSString *)iconGlyphName
{
    return self.icon.length > 0 ? self.icon : kSeafWikiDefaultIconName;
}

- (NSString *)iconColorHex
{
    return self.color.length > 0 ? self.color : kSeafWikiDefaultIconColor;
}

+ (NSString *)normalizedServerAddress:(nullable NSString *)address
{
    if (address.length == 0) return @"";
    NSString *trimmed = [address stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([trimmed hasSuffix:@"/"]) {
        trimmed = [trimmed substringToIndex:trimmed.length - 1];
    }
    return trimmed;
}

+ (nullable NSString *)extractPublicUrlPrefixFromURL:(nullable NSString *)url
{
    static NSString * const kWikiPublishMarker = @"/wiki/publish/";
    if (url.length == 0) return nil;
    NSString *trimmed = [url stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange range = [trimmed rangeOfString:kWikiPublishMarker];
    if (range.location == NSNotFound) return nil;
    return [trimmed substringToIndex:NSMaxRange(range)];
}

+ (nullable NSString *)normalizedPublicUrlPrefix:(nullable NSString *)prefixOrBaseURL
{
    static NSString * const kWikiPublishMarker = @"/wiki/publish/";
    if (prefixOrBaseURL.length == 0) return nil;
    NSString *trimmed = [prefixOrBaseURL stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return nil;
    NSString *extracted = [self extractPublicUrlPrefixFromURL:trimmed];
    if (extracted.length > 0) return extracted;
    NSString *normalized = [self normalizedServerAddress:trimmed];
    if (normalized.length == 0) return nil;
    return [normalized stringByAppendingString:kWikiPublishMarker];
}

- (NSString *)publicUrlPrefixWithServerAddress:(nullable NSString *)address
{
    static NSString * const kWikiPublishMarker = @"/wiki/publish/";
    NSString *fromPublicUrl = [self.class extractPublicUrlPrefixFromURL:self.publicUrl];
    if (fromPublicUrl.length > 0) {
        return fromPublicUrl;
    }
    NSString *fromStoredPrefix = [self.class normalizedPublicUrlPrefix:self.publicUrlPrefix];
    if (fromStoredPrefix.length > 0) {
        return fromStoredPrefix;
    }
    NSString *normalized = [self.class normalizedServerAddress:address];
    if (normalized.length > 0) {
        return [normalized stringByAppendingString:kWikiPublishMarker];
    }
    return kWikiPublishMarker;
}

- (nullable NSString *)effectivePublicUrlSuffixWithServerAddress:(nullable NSString *)address
{
    NSString *suffix = [self.publicUrlSuffix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (self.publicUrlSuffix != nil) {
        return suffix.length > 0 ? suffix : nil;
    }
    static NSString * const kWikiPublishMarker = @"/wiki/publish/";
    if (self.publicUrl.length > 0) {
        NSRange range = [self.publicUrl rangeOfString:kWikiPublishMarker];
        if (range.location != NSNotFound) {
            NSString *tail = [self.publicUrl substringFromIndex:NSMaxRange(range)];
            while ([tail hasSuffix:@"/"]) {
                tail = [tail substringToIndex:tail.length - 1];
            }
            if (tail.length > 0) return tail;
        }
    }
    return nil;
}

- (nullable NSString *)resolvedPublicUrlWithServerAddress:(nullable NSString *)address
{
    if (!self.isPublished) return nil;
    if ([self.type isEqualToString:SeafWikiTypeOld]) {
        if (self.publicUrl.length > 0) return self.publicUrl;
        NSString *normalized = [self.class normalizedServerAddress:address];
        if (self.slug.length > 0 && normalized.length > 0) {
            return [NSString stringWithFormat:@"%@/published/%@", normalized, self.slug];
        }
        return nil;
    }
    if (self.publicUrl.length > 0) {
        return self.publicUrl;
    }
    NSString *suffix = [self effectivePublicUrlSuffixWithServerAddress:address];
    if (suffix.length == 0) return nil;
    return [[self publicUrlPrefixWithServerAddress:address] stringByAppendingString:suffix];
}

- (void)updatePublishStateWithSuffix:(nullable NSString *)suffix
                  enableServerRender:(BOOL)enableServerRender
                       serverAddress:(nullable NSString *)address
{
    // Preserve any known public URL prefix (e.g. a custom SERVICE_URL host) across updates and unpublish.
    NSString *existingPrefix = [self.class extractPublicUrlPrefixFromURL:self.publicUrl];
    if (existingPrefix.length > 0) {
        self.publicUrlPrefix = existingPrefix;
    }
    NSString *prefix = [self publicUrlPrefixWithServerAddress:address];
    NSString *trimmed = [suffix stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length > 0) {
        self.isPublished = YES;
        self.publicUrlSuffix = trimmed;
        self.publicUrl = [prefix stringByAppendingString:trimmed];
        self.enableServerRender = enableServerRender;
    } else {
        self.isPublished = NO;
        self.publicUrlSuffix = nil;
        self.publicUrl = nil;
        self.enableServerRender = NO;
    }
}

/// Safely extract a string value from a JSON value (handles NSNull and numeric types)
- (nullable NSString *)stringValue:(id)value {
    if (!value || [value isKindOfClass:[NSNull class]]) return nil;
    if ([value isKindOfClass:[NSString class]]) return value;
    if ([value isKindOfClass:[NSNumber class]]) return [value stringValue];
    return [value description];
}

@end

#pragma mark - SeafWikiGroup

@implementation SeafWikiGroup

- (instancetype)initWithTitle:(NSString *)title iconName:(nullable NSString *)iconName {
    if (self = [super init]) {
        _title = title;
        _iconName = iconName;
    }
    return self;
}

@end
