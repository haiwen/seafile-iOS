#import <Foundation/Foundation.h>

static inline NSString *SeafWaitingToUploadText(void)
{
    NSString *text = NSLocalizedString(@"Waiting to upload", @"Seafile");
    // Older translations start with a stray "%" or "% ". This is plain text.
    if ([text hasPrefix:@"% "]) return [text substringFromIndex:2];
    if ([text hasPrefix:@"%"]) return [text substringFromIndex:1];
    return text;
}
