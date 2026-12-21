//
//  SeafFilesAccess.h
//  Seafile
//

#import <Foundation/Foundation.h>

/// Only an explicit boolean opt-in grants Files access. A malformed preference
/// must neither grant access (e.g. the string "YES") nor crash the extension.
static inline BOOL SeafFilesAccessOptIn(id _Nullable stored)
{
    return [stored isKindOfClass:NSNumber.class]
        && CFGetTypeID((__bridge CFTypeRef)stored) == CFBooleanGetTypeID()
        && [stored boolValue];
}
