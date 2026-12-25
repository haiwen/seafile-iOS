//
//  SeafShareNavigatioController.m
//  SeafShare
//
//  Created by three on 2018/7/29.
//  Copyright © 2018年 Seafile. All rights reserved.
//

#import "SeafShareNavigatioController.h"
#import "SeafUploadDestinationViewController.h"

@interface SeafShareNavigatioController ()

@end

@implementation SeafShareNavigatioController

- (void)viewDidLoad {
    [super viewDidLoad];

    // Share Extension modal needs a solid opaque navigation bar.
    [SeafUploadDestinationViewController applyOpaqueNavigationBarAppearanceToNavigationController:self];
}




- (void)didReceiveMemoryWarning {
    [super didReceiveMemoryWarning];
    // Dispose of any resources that can be recreated.
}

/*
#pragma mark - Navigation

// In a storyboard-based application, you will often want to do a little preparation before navigation
- (void)prepareForSegue:(UIStoryboardSegue *)segue sender:(id)sender {
    // Get the new view controller using [segue destinationViewController].
    // Pass the selected object to the new view controller.
}
*/

@end
