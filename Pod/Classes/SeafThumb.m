//
//  SeafThumb.m
//  seafilePro
//
//  Created by Wang Wei on 9/9/16.
//  Copyright © 2016 Seafile. All rights reserved.
//

#import "SeafThumb.h"
#import "SeafFile.h"
#import "Debug.h"
#import "SeafDataTaskManager.h"

@implementation SeafThumb
- (id)initWithSeafFile:(SeafFile *)file
{
    return [self initWithSeafFile:file pixelSize:SEAF_THUMB_PIXEL_SIZE];
}

- (instancetype)initWithSeafFile:(SeafFile *)file pixelSize:(int)pixelSize
{
    if ((self = [super init])) {
        _file = file;
        _pixelSize = (pixelSize == 256 || pixelSize == 512 || pixelSize == 1024) ? pixelSize : SEAF_THUMB_PIXEL_SIZE;
    }
    return self;
}

- (NSString *)accountIdentifier
{
    return self.file.connection.accountIdentifier;
}

- (NSString *)name
{
    return [_file.name stringByAppendingString:@"(-thumb)"];
}

- (void)cancel
{
    // Remove this thumb task from the account queue
    [[SeafDataTaskManager sharedObject] removeThumbTaskFromAccountQueue:self];
}

@end
