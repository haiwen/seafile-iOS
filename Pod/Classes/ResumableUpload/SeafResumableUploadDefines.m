//
//  SeafResumableUploadDefines.m
//  Seafile
//

#import "SeafResumableUploadDefines.h"

BOOL const SeafResumableUploadEnabled = YES;

long long const SeafResumableChunkSize = 8LL * 1024 * 1024;
long long const SeafResumableMinFileSize = 10LL * 1024 * 1024;

NSString * const SeafResumableStagingPrefix = @".seafile-upload-";

NSString * const SeafResumableErrorDomain = @"SeafResumableUpload";
NSString * const SeafResumableRetryAfterKey = @"SeafResumableRetryAfter";

NSInteger const SeafResumableMaxFinalSends = 3;

NSString * const SeafResumableEntryShare = @"share";
NSString * const SeafResumableEntryPhotoBackup = @"photo-backup";

#if DEBUG
static NSString * const kFaultDefaultsKey = @"SeafResumableFault";
static NSString * const kFaultFileName = @"resumable-faults.txt";
static NSString * const kFaultAppGroup = @"group.com.seafile.seafilePro";

@implementation SeafResumableFaults

+ (NSURL *)sharedFileURL
{
    NSURL *group = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:kFaultAppGroup];
    return [group URLByAppendingPathComponent:kFaultFileName];
}

+ (NSArray<NSString *> *)entriesIn:(NSString *)list
{
    NSMutableArray *entries = [NSMutableArray array];
    for (NSString *raw in [list componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@",\n"]]) {
        NSString *entry = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (entry.length > 0) [entries addObject:entry];
    }
    return entries;
}

+ (NSString *)fileList
{
    NSURL *url = [self sharedFileURL];
    return url ? [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil] : nil;
}

/// The entry for `name` ("name" or "name=value"), nil when the fault is off.
+ (NSString *)entryFor:(NSString *)name fromFile:(BOOL *)fromFile
{
    NSString *prefix = [name stringByAppendingString:@"="];
    NSString *defaults = [[NSUserDefaults standardUserDefaults] stringForKey:kFaultDefaultsKey];
    for (NSString *entry in [self entriesIn:defaults]) {
        if ([entry isEqualToString:name] || [entry hasPrefix:prefix]) {
            if (fromFile) *fromFile = NO;
            return entry;
        }
    }
    for (NSString *entry in [self entriesIn:[self fileList]]) {
        if ([entry isEqualToString:name] || [entry hasPrefix:prefix]) {
            if (fromFile) *fromFile = YES;
            return entry;
        }
    }
    return nil;
}

+ (BOOL)isOn:(NSString *)name
{
    return [self entryFor:name fromFile:NULL] != nil;
}

+ (NSInteger)intValue:(NSString *)name fallback:(NSInteger)fallback
{
    NSString *entry = [self entryFor:name fromFile:NULL];
    NSRange eq = [entry rangeOfString:@"="];
    if (eq.location == NSNotFound) return fallback;
    NSString *value = [entry substringFromIndex:eq.location + 1];
    NSScanner *scanner = [NSScanner scannerWithString:value];
    NSInteger number = 0;
    return [scanner scanInteger:&number] && scanner.isAtEnd ? number : fallback;
}

+ (NSMutableSet<NSString *> *)consumed
{
    static NSMutableSet *set;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ set = [NSMutableSet set]; });
    return set;
}

+ (BOOL)consume:(NSString *)name
{
    BOOL fromFile = NO;
    if (![self entryFor:name fromFile:&fromFile]) return NO;
    @synchronized (self) {
        if ([[self consumed] containsObject:name]) return NO;
        [[self consumed] addObject:name];
        if (fromFile) {
            NSString *prefix = [name stringByAppendingString:@"="];
            NSMutableArray *kept = [NSMutableArray array];
            for (NSString *entry in [self entriesIn:[self fileList]]) {
                if (![entry isEqualToString:name] && ![entry hasPrefix:prefix]) [kept addObject:entry];
            }
            [[kept componentsJoinedByString:@","] writeToURL:[self sharedFileURL] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
    NSLog(@"[ResumableUpload] fault %@ fired", name);
    return YES;
}

+ (NSInteger)nextCount:(NSString *)counter
{
    static NSMutableDictionary<NSString *, NSNumber *> *counts;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ counts = [NSMutableDictionary dictionary]; });
    @synchronized (counts) {
        NSInteger next = counts[counter].integerValue + 1;
        counts[counter] = @(next);
        return next;
    }
}

+ (double)timeScale
{
    NSInteger scale = [self intValue:@"time-scale" fallback:1];
    return scale > 1 ? (double)scale : 1;
}

@end
#endif
