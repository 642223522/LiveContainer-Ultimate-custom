//
//  PiPManager.m
//  LiveContainer
//
//  Created by s s on 2025/6/3.
//
#include "PiPManager.h"
#include "AppSceneViewController.h"
#include "DecoratedAppSceneViewController.h"
#include "../../LiveContainer/utils.h"

API_AVAILABLE(ios(16.0))
@interface PiPManager()
@property(nonatomic, strong) UIView *pipVideoCallContentView;
@property(nonatomic, strong) AVPictureInPictureVideoCallViewController *pipVideoCallViewController;
@property(nonatomic, strong) AVPictureInPictureController *pipController;
@property(nonatomic) AppSceneViewController* displayingVC;
@property(nonatomic) BOOL observingPiPBounds;
@end


@implementation PiPManager
API_AVAILABLE(ios(16.0))
static PiPManager* sharedInstance = nil;

+ (instancetype)shared {
    if(!sharedInstance)
        sharedInstance = [[self alloc] init];
    return sharedInstance;
}

- (DecoratedAppSceneViewController *)displayingDecoratedVC {
    // Custom v13: in native-window mode the delegate is not a decorated
    // VC; messaging it as one would crash. Return nil there.
    id delegate = self.displayingVC.delegate;
    return [delegate isKindOfClass:[DecoratedAppSceneViewController class]] ? delegate : nil;
}

- (BOOL)isPiP {
    return self.pipController.isPictureInPictureActive;
}

- (BOOL)isPiPWithVC:(AppSceneViewController*)vc {
    return self.pipController.isPictureInPictureActive && self.displayingVC == vc;
}

- (BOOL)isPiPWithDecoratedVC:(UIViewController*)vc {
    return self.pipController.isPictureInPictureActive && self.displayingDecoratedVC == vc;
}

- (instancetype)init {
    self = [super init];
    if(self) {
        NSError* error = nil;
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&error];
        [[AVAudioSession sharedInstance] setActive:YES withOptions:1 error:&error];
        // Custom v10/v11: no auto-PiP of our own (duplicated LC built-in,
        // device-verified). PiP is manual via the title-bar button.
        // Custom v12 root-cause fix: built-in 自动结束画中画模式
        // (LCAutoEndPiP) only nils the controller in DidStop — nothing
        // ever stopped PiP when returning to LC, so PiP stayed floating
        // (device finding 2026-12-15). Stop it on foreground return,
        // governed by that same built-in setting; no duplicate toggle.
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(hostDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
    }
    return self;
}

- (void)startPiPWithVC:(AppSceneViewController*)vc {
    [self.pipController stopPictureInPicture];
    if(self.displayingVC) {
        [self.displayingDecoratedVC unminimizeWindowPiP];
        [self pictureInPictureControllerDidStopPictureInPicture:self.pipController];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([self.pipController isPictureInPictureActive] * 0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.displayingVC = vc;
        self.pipVideoCallViewController = [AVPictureInPictureVideoCallViewController new];
        self.pipVideoCallViewController.preferredContentSize = vc.view.bounds.size;
        if(vc.usesHostingControllerAPI) {
            self.pipVideoCallContentView = [[UIView alloc] initWithFrame:self.pipVideoCallViewController.view.bounds];
            //self.pipVideoCallContentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            self.pipVideoCallContentView.layer.anchorPoint = CGPointMake(0, 0);
            self.pipVideoCallContentView.layer.position = CGPointMake(0, 0);
            [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
        } else {
            self.pipVideoCallContentView = vc.contentView;
        }
        AVPictureInPictureControllerContentSource* contentSource =  [[AVPictureInPictureControllerContentSource alloc] initWithActiveVideoCallSourceView:vc.view contentViewController:self.pipVideoCallViewController];
        self.pipController = [[AVPictureInPictureController alloc] initWithContentSource:contentSource];
        // V31: manual PiP only (standing rule) — title-bar button/menu are
        // the sole triggers, never auto-start on background.
        self.pipController.canStartPictureInPictureAutomaticallyFromInline = NO;
        self.pipController.delegate = self;
        [self.pipController setValue:@1 forKey:@"controlsStyle"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.pipController startPictureInPicture];
        });
    });

}

- (void)stopPiP {
    [self.pipController stopPictureInPicture];
}

- (void)hostDidBecomeActive {
    if ([NSUserDefaults.lcSharedDefaults boolForKey:@"LCAutoEndPiP"] && self.pipController.isPictureInPictureActive) {
        [self stopPiP];
    }
}

// PIP delegate
- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    [self.displayingDecoratedVC minimizeWindowPiP];
    if(self.displayingVC.usesHostingControllerAPI) {
        self.pipVideoCallContentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
        self.pipVideoCallViewController.additionalSafeAreaInsets = self.displayingVC.view.safeAreaInsets;
        [self.pipVideoCallContentView addSubview:self.displayingVC.contentView];
    } else {
        self.displayingVC.contentView.frame = CGRectMake(0, 0, self.displayingVC.view.bounds.size.width, self.displayingVC.view.bounds.size.height);
    }
    [self.pipVideoCallViewController.view addSubview:self.pipVideoCallContentView];
    if (!self.observingPiPBounds) {
        self.observingPiPBounds = YES;
        [self.pipVideoCallViewController.view.layer addObserver:self
                                    forKeyPath:@"bounds"
                                       options:NSKeyValueObservingOptionNew
                                       context:NULL];
    }
    self.pipVideoCallViewController.preferredContentSize = self.displayingVC.view.bounds.size;
    [self.displayingVC setBackgroundNotificationEnabled:false];
    self.displayingVC.shouldIgnoreSceneUpdates = YES;
}



- (void)pictureInPictureControllerWillStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    self.displayingVC.shouldIgnoreSceneUpdates = NO;
    [self.displayingDecoratedVC unminimizeWindowPiP];
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    [self.displayingVC.view insertSubview:self.displayingVC.contentView atIndex:0];
    // Custom v10: restore guest window geometry/visibility so it does not
    // come back black or hidden after PiP ends.
    self.displayingVC.contentView.frame = self.displayingVC.view.bounds;
    self.displayingVC.contentView.alpha = 1;
    self.displayingVC.contentView.hidden = NO;
    [self.displayingDecoratedVC unminimizeWindowPiP];
    [self.displayingVC setBackgroundNotificationEnabled:true];
    // resize if needed (eg orientation differs)
    [self.displayingDecoratedVC updateVerticalConstraints];
    
    self.pipVideoCallContentView.transform = CGAffineTransformIdentity;
    [self removePiPBoundsObserver];
    self.displayingVC = nil;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCAutoEndPiP"]) {
        self.pipController = nil;
        self.pipVideoCallViewController = nil;
    }
    // FIXME: HostingController path causes a tiny flicker during transition to and from PiP.
}

- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController failedToStartPictureInPictureWithError:(NSError *)error {
    NSLog(@"%@", error.description);
    // V31: a failed start must not leave the guest window hidden.
    [self removePiPBoundsObserver];
    if (self.displayingVC) {
        [self.displayingVC.view insertSubview:self.displayingVC.contentView atIndex:0];
        self.displayingVC.contentView.frame = self.displayingVC.view.bounds;
        self.displayingVC.shouldIgnoreSceneUpdates = NO;
        [self.displayingVC setBackgroundNotificationEnabled:true];
    }
    [self.displayingDecoratedVC unminimizeWindowPiP];
    self.displayingVC = nil;
}

// V31: PiP return — tapping the PiP window / restore button brings the
// host forward and un-minimizes the guest window (was missing, so
// return did nothing).
- (void)pictureInPictureController:(AVPictureInPictureController *)pictureInPictureController
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL restored))completionHandler {
    [self.displayingDecoratedVC unminimizeWindowPiP];
    UIView *windowView = self.displayingDecoratedVC.view;
    [windowView.superview bringSubviewToFront:windowView];
    if (completionHandler) completionHandler(YES);
}

- (void)removePiPBoundsObserver {
    if (self.observingPiPBounds && self.pipVideoCallViewController) {
        @try {
            [self.pipVideoCallViewController.view.layer removeObserver:self forKeyPath:@"bounds"];
        } @catch (__unused NSException *e) {}
    }
    self.observingPiPBounds = NO;
}

- (void)observeValueForKeyPath:(NSString*)keyPath ofObject:(NSObject*)object change:(NSDictionary<NSString *,id> *) change context:(void *) context {
    CGRect rect = [change[@"new"] CGRectValue];
    CGFloat scale = self.displayingVC.usesHostingControllerAPI ? self.displayingVC.scaleRatio : 1;
    CGAffineTransform transform1 = CGAffineTransformScale(CGAffineTransformIdentity, rect.size.width / self.displayingVC.contentView.bounds.size.width/scale,rect.size.height /self.displayingVC.contentView.bounds.size.height/scale);
    self.pipVideoCallContentView.transform = transform1;
}

@end
