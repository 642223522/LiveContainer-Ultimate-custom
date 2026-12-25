#import "DecoratedAppSceneViewController.h"
#import "ResizeHandleView.h"
#import "LiveContainerSwiftUI-Swift.h"
#import "AppSceneViewController.h"
#import "UIKitPrivate+MultitaskSupport.h"
#import "PiPManager.h"
#import "VirtualWindowsHostView.h"
#import "../../LiveContainer/Localization.h"
#import "utils.h"

@interface DecoratedAppSceneViewController() <UIGestureRecognizerDelegate>
@property(nonatomic) NSArray* activatedVerticalConstraints;
@property(nonatomic) NSString* dataUUID;
@property(nonatomic) int pid;
@property(nonatomic) CGRect originalFrame;
@property(nonatomic) UIButton *maximizeButton;
@property(nonatomic) UIButton *pipButton;
@property(nonatomic) UIButton *minimizeButton;
@property(nonatomic) UIButton *closeButton;
@property(nonatomic) UIButton *menuButton;
@property(nonatomic) UILabel *titleLabel;
@property(nonatomic) UIImageView *titleIconView;
@property(nonatomic) UIView *statusDotView;
@property(nonatomic) UIVisualEffectView *titleBlurView;
@property(nonatomic) UIView *titleSeparatorView;
@property(nonatomic, copy) NSString *bundleIdStr;
@property(nonatomic) BOOL isWindowTransitioning;
@property(nonatomic) bool isAppTerminationRequested;
@end

@implementation DecoratedAppSceneViewController
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC {
    self = [super initWithNibName:nil bundle:nil];
    self.view = [[UIStackView alloc] initWithFrame:self.view.frame];
    [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    [rootVC addChildViewController:self];
    
    _dataUUID = dataUUID;
    _bundleIdStr = bundleId;
    _scaleRatio = 1.0;
    _isMaximized = [NSUserDefaults.lcUserDefaults boolForKey:@"LCLaunchMultitaskMaximized"];
    _appSceneVC = [[AppSceneViewController alloc] initWithBundleId:bundleId dataUUID:dataUUID delegate:self];
    self.title = windowName;
    [self setupDecoratedView];
    
    [MultitaskDockManager.shared addRunningApp:windowName appUUID:dataUUID view:self.view];
    
    NSArray *menuItems = @[
        [UIAction actionWithTitle:@"lc.multitask.copyPid".loc image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction * _Nonnull action) {
            UIPasteboard.generalPasteboard.string = @(self.appSceneVC.pid).stringValue;
        }],
        [UIAction actionWithTitle:@"lc.multitask.enablePip".loc image:[UIImage systemImageNamed:@"pip.enter"] identifier:nil handler:^(UIAction * _Nonnull action) {
            if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) {
                [PiPManager.shared stopPiP];
            } else {
                [PiPManager.shared startPiPWithVC:self.appSceneVC];
            }
        }],
        [UICustomViewMenuElement elementWithViewProvider:^UIView *(UICustomViewMenuElement *element) {
            return [self scaleSliderViewWithTitle:@"lc.multitask.scale".loc min:0.5 max:2.0 value:self.scaleRatio stepInterval:0.01];
        }]
    ];
    

    [self setupTitleBarWithMenuItems:menuItems];

    return self;
}

- (void)setupDecoratedView {
    CGFloat navBarHeight = 38;
    BOOL isLandscape = UIInterfaceOrientationIsLandscape(UIApp.statusBarOrientation);
    CGRect frame = CGRectMake(0, 0, isLandscape ? 480 : 320, (isLandscape ? 320 : 480) + navBarHeight);
    CGPoint rootViewCenter = self.view.superview.center;
    frame.origin = CGPointMake(rootViewCenter.x - frame.size.width / 2, rootViewCenter.y - frame.size.height / 2);
    
    if(_isMaximized) {
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        // save origin as normalized coordinates
        frame.origin.x /= maxFrame.size.width;
        frame.origin.y /= maxFrame.size.height;
        self.originalFrame = frame;
    } else {
        self.view.frame = frame;
    }
    
    // V23: V19 integrated title bar, contents in setupTitleBar.
    UIView *titleBar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.frame.size.width, navBarHeight)];
    titleBar.clipsToBounds = YES;
    self.view.axis = UILayoutConstraintAxisVertical;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.view.layer.cornerRadius = 16;
    self.view.layer.masksToBounds = YES;
    self.navigationBar = titleBar;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        [self.view addArrangedSubview:self.navigationBar];
    } else {
        [self.view insertArrangedSubview:self.navigationBar atIndex:0];
    }
    
    CGRect contentFrame = CGRectMake(0, 0, self.view.frame.size.width, self.view.frame.size.height - navBarHeight);
    UIView *fixedPositionContentView = [[UIView alloc] initWithFrame:contentFrame];
    self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    if([NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"]) {
        [self.view insertArrangedSubview:fixedPositionContentView atIndex:0];
    } else {
        [self.view addArrangedSubview:fixedPositionContentView];
    }
    [self.view sendSubviewToBack:fixedPositionContentView];
    
    self.contentView = [[UIView alloc] initWithFrame:contentFrame];
    self.contentView.layer.anchorPoint = self.contentView.layer.position = CGPointMake(0, 0);
    self.contentView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [fixedPositionContentView addSubview:self.contentView];
    
    UIPanGestureRecognizer *moveGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(moveWindow:)];
    moveGesture.minimumNumberOfTouches = 1;
    moveGesture.maximumNumberOfTouches = 1;
    [self.navigationBar addGestureRecognizer:moveGesture];

    // V21: double-tap the title bar to maximize, double-tap again to
    // restore. Works while maximized too (move pan is disabled then,
    // this gesture is not). Touches on the bar buttons are rejected in
    // the gesture delegate so double-tapping a button cannot toggle.
    UITapGestureRecognizer *doubleTapGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(maximizeWindow)];
    doubleTapGesture.numberOfTapsRequired = 2;
    doubleTapGesture.delegate = self;
    [self.navigationBar addGestureRecognizer:doubleTapGesture];

    // Resize handle (idea stolen from Notes debugging window)
    UIPanGestureRecognizer *resizeGesture = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(resizeWindow:)];
    resizeGesture.minimumNumberOfTouches = 1;
    resizeGesture.maximumNumberOfTouches = 1;
    self.resizeHandle = [[ResizeHandleView alloc] initWithFrame:CGRectMake(self.view.frame.size.width - navBarHeight, self.view.frame.size.height - navBarHeight, navBarHeight, navBarHeight)];
    self.resizeHandle.alpha = _isMaximized ? 0.0 : 1.0;
    [self.resizeHandle addGestureRecognizer:resizeGesture];
    [self.view addSubview:self.resizeHandle];
    
    self.view.layer.borderWidth = _isMaximized ? 0.0 : 0.75;
    self.view.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.55].CGColor;
    
    [self addChildViewController:_appSceneVC];
    [self.view insertSubview:_appSceneVC.view atIndex:0];
    _appSceneVC.view.translatesAutoresizingMaskIntoConstraints = NO;
    
    [self updateVerticalConstraints];
    [NSLayoutConstraint activateConstraints:@[
        [_appSceneVC.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_appSceneVC.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
    
    
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;

    [defaults addObserver:self forKeyPath:@"LCMultitaskBottomWindowBar" options:NSKeyValueObservingOptionNew context:NULL];
    [self updateOriginalFrame];
}



// MARK: - V23 V19 title bar

- (UIButton *)titleBarButtonWithSymbol:(NSString *)symbol tint:(UIColor *)tint action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage *image = [UIImage systemImageNamed:symbol];
    image = [image imageWithConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold]];
    [button setImage:image forState:UIControlStateNormal];
    button.tintColor = tint;
    if (action) {
        [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    }
    [self.navigationBar addSubview:button];
    return button;
}

- (UIImage *)guestIconImage {
    // Loose PNG only, never private IconServices on a guest bundle.
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *bundleDir = [[docs stringByAppendingPathComponent:@"Applications"] stringByAppendingPathComponent:self.bundleIdStr ?: @""];
    for (NSString *name in @[@"LCAppIconLight.png", @"LCAppIconDark.png"]) {
        UIImage *icon = [UIImage imageWithContentsOfFile:[bundleDir stringByAppendingPathComponent:name]];
        if (icon) return icon;
    }
    return [UIImage systemImageNamed:@"app.fill"];
}

- (void)setupTitleBarWithMenuItems:(NSArray *)menuItems {
    self.titleBlurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
    [self.navigationBar addSubview:self.titleBlurView];
    self.titleSeparatorView = [[UIView alloc] init];
    self.titleSeparatorView.backgroundColor = [UIColor.separatorColor colorWithAlphaComponent:0.35];
    [self.navigationBar addSubview:self.titleSeparatorView];

    self.titleIconView = [[UIImageView alloc] initWithImage:[self guestIconImage]];
    self.titleIconView.contentMode = UIViewContentModeScaleAspectFit;
    self.titleIconView.clipsToBounds = YES;
    self.titleIconView.layer.cornerRadius = 5;
    [self.navigationBar addSubview:self.titleIconView];

    self.statusDotView = [[UIView alloc] init];
    self.statusDotView.backgroundColor = UIColor.systemGreenColor;
    self.statusDotView.layer.cornerRadius = 3.5;
    [self.navigationBar addSubview:self.statusDotView];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    self.titleLabel.textColor = UIColor.labelColor;
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.titleLabel.text = self.title;
    [self.navigationBar addSubview:self.titleLabel];

    __weak typeof(self) weakSelf = self;
    self.menuButton = [self titleBarButtonWithSymbol:@"ellipsis.circle.fill" tint:UIColor.secondaryLabelColor action:nil];
    self.menuButton.showsMenuAsPrimaryAction = YES;
    self.menuButton.menu = [UIMenu menuWithTitle:@"" children:@[
        [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
            NSString *pidText = weakSelf.appSceneVC.isAppRunning
                ? [NSString stringWithFormat:@"PID: %d", weakSelf.appSceneVC.pid]
                : NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", nil);
            completion(@[[UIMenu menuWithTitle:pidText image:nil identifier:nil options:UIMenuOptionsDisplayInline children:menuItems]]);
        }]
    ]];
    // Manual PiP only: this button (and the menu entry) are the sole
    // PiP triggers. No auto-PiP anywhere.
    self.pipButton = [self titleBarButtonWithSymbol:@"pip.enter" tint:UIColor.systemBlueColor action:@selector(togglePiP)];
    self.minimizeButton = [self titleBarButtonWithSymbol:@"minus.circle.fill" tint:UIColor.systemYellowColor action:@selector(minimizeWindow)];
    NSString *maxSymbol = _isMaximized ? @"arrow.down.right.and.arrow.up.left.circle.fill" : @"arrow.up.left.and.arrow.down.right.circle.fill";
    self.maximizeButton = [self titleBarButtonWithSymbol:maxSymbol tint:UIColor.systemGreenColor action:@selector(maximizeWindow)];
    self.closeButton = [self titleBarButtonWithSymbol:@"xmark.circle.fill" tint:UIColor.systemRedColor action:@selector(closeWindow)];
    [self layoutTitleBar];
}

// V19 metrics: buttons first from the trailing edge (leading in
// bottom-bar mode), name truncates in what remains.
- (void)layoutTitleBar {
    // Nil guard (V19 v17 crash): layout can run before buttons exist.
    if (!self.menuButton || !self.closeButton) return;
    CGFloat width = self.view.bounds.size.width;
    CGFloat headerH = 38;
    if (width <= 0) return;
    self.titleBlurView.frame = CGRectMake(0, 0, width, headerH);
    BOOL bottomBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    self.titleSeparatorView.frame = bottomBar ? CGRectMake(0, 0, width, 0.5) : CGRectMake(0, headerH - 0.5, width, 0.5);
    CGFloat btnSize = 24, spacing = 3;
    BOOL showPiP = width >= 260;
    self.pipButton.alpha = showPiP ? 1.0 : 0.0;
    self.pipButton.userInteractionEnabled = showPiP;
    NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
    for (id btn in @[self.closeButton ?: [NSNull null], self.maximizeButton ?: [NSNull null], self.minimizeButton ?: [NSNull null]]) {
        if ([btn isKindOfClass:UIButton.class]) [buttons addObject:btn];
    }
    if (showPiP && self.pipButton) [buttons addObject:self.pipButton];
    if (self.menuButton) [buttons addObject:self.menuButton];
    if (bottomBar) {
        CGFloat x = 8;
        for (UIButton *btn in buttons) {
            btn.frame = CGRectMake(x, (headerH - btnSize) * 0.5, btnSize, btnSize);
            x += btnSize + spacing;
        }
        self.titleIconView.frame = CGRectMake(x + 4, 9, 20, 20);
        self.statusDotView.frame = CGRectMake(CGRectGetMaxX(self.titleIconView.frame) + 5, 15.5, 7, 7);
        CGFloat titleX = CGRectGetMaxX(self.statusDotView.frame) + 5;
        self.titleLabel.frame = CGRectMake(titleX, 0, MAX(width - titleX - 32, 24), headerH);
    } else {
        self.titleIconView.frame = CGRectMake(10, 9, 20, 20);
        self.statusDotView.frame = CGRectMake(35, 15.5, 7, 7);
        CGFloat rightX = width - 8;
        for (UIButton *btn in buttons) {
            rightX -= btnSize;
            btn.frame = CGRectMake(rightX, (headerH - btnSize) * 0.5, btnSize, btnSize);
            rightX -= spacing;
        }
        self.titleLabel.frame = CGRectMake(47, 0, MAX(rightX - 47 - 4, 24), headerH);
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutTitleBar];
}

// Stolen from UIKitester
- (UIView *)scaleSliderViewWithTitle:(NSString *)title min:(CGFloat)minValue max:(CGFloat)maxValue value:(CGFloat)initialValue stepInterval:(CGFloat)step {
    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    containerView.exclusiveTouch = YES;

    UIStackView *stackView = [[UIStackView alloc] init];
    stackView.axis = UILayoutConstraintAxisVertical;
    stackView.spacing = 0.0;
    stackView.translatesAutoresizingMaskIntoConstraints = NO;
    [containerView addSubview:stackView];
    
    [NSLayoutConstraint activateConstraints:@[
        [stackView.topAnchor constraintEqualToAnchor:containerView.topAnchor constant:10.0],
        [stackView.bottomAnchor constraintEqualToAnchor:containerView.bottomAnchor constant:-8.0],
        [stackView.leadingAnchor constraintEqualToAnchor:containerView.leadingAnchor constant:16.0],
        [stackView.trailingAnchor constraintEqualToAnchor:containerView.trailingAnchor constant:-16.0]
    ]];
    
    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont boldSystemFontOfSize:12.0];
    [stackView addArrangedSubview:label];
    
    _UIPrototypingMenuSlider *slider = [[_UIPrototypingMenuSlider alloc] init];
    slider.minimumValue = minValue;
    slider.maximumValue = maxValue;
    slider.value = initialValue;
    slider.stepSize = step;
    
    NSLayoutConstraint *sliderHeight = [slider.heightAnchor constraintEqualToConstant:40.0];
    sliderHeight.active = YES;
    
    [stackView addArrangedSubview:slider];
    
    [slider addTarget:self action:@selector(scaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    
    return containerView;
}

- (void)scaleSliderChanged:(_UIPrototypingMenuSlider *)slider {
    self.scaleRatio = slider.value;
    self.appSceneVC.scaleRatio = _scaleRatio;
    if(self.appSceneVC.usesHostingControllerAPI) {
        self.appSceneVC.contentView.transform = CGAffineTransformMakeScale(_scaleRatio, _scaleRatio);
    } else {
        self.appSceneVC.contentView.layer.sublayerTransform = CATransform3DMakeScale(_scaleRatio, _scaleRatio, 1.0);
    }
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        if(weakSelf.isMaximized) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        } else {
            // it seems some apps don't honor these settings so we don't cover the top of the app
            settings.peripheryInsets = UIEdgeInsetsZero;
            settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
        }
    }];
}

- (void)closeWindow {
    _isAppTerminationRequested = true;
    if([_appSceneVC isAppRunning]) {
        [_appSceneVC terminate];
    } else {
        [self appSceneVCAppDidExit:self.appSceneVC];
    }
}

- (void)minimizeWindow {
    if (self.view.hidden) return;
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
        self.view.transform = CGAffineTransformMakeScale(0.1, 0.1);
    } completion:^(BOOL finished) {
        if (!finished) return;
        self.view.hidden = YES;
        self.view.transform = CGAffineTransformIdentity;
        [self.view.superview sendSubviewToBack:self.view];
    }];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    // Only the double-tap recognizer has a delegate; keep button taps
    // (close/maximize/minimize/PiP) from also counting as title-bar taps.
    for (UIView *view = touch.view; view && view != self.navigationBar; view = view.superview) {
        if ([view isKindOfClass:[UIControl class]]) return NO;
    }
    return YES;
}

- (void)updatePiPButton {
    BOOL inPiP = [PiPManager.shared isPiPWithVC:self.appSceneVC];
    UIImage *image = [UIImage systemImageNamed:inPiP ? @"pip.exit" : @"pip.enter"];
    UIImageConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold];
    [self.pipButton setImage:[image imageWithConfiguration:config] forState:UIControlStateNormal];
}

- (void)togglePiP {
    // Manual only: reached solely from the title-bar button / title menu.
    if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) {
        [PiPManager.shared stopPiP];
    } else {
        [PiPManager.shared startPiPWithVC:self.appSceneVC];
    }
    // Icon is also refreshed from minimize/unminimizeWindowPiP once PiP
    // actually starts/stops, so a failed start cannot leave a wrong icon.
    [self updatePiPButton];
}

- (void)minimizeWindowPiP {
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
    } completion:^(BOOL finished) {
        self.view.hidden = YES;
    }];
    [self updatePiPButton];
}

- (void)unminimizeWindowPiP {
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.hidden = NO;
        self.view.alpha = 1;
    } completion:nil];
    [self updatePiPButton];
}

// Windowed frame to restore to: the saved originalFrame, or a centered
// default when there is none (e.g. launched maximized, never windowed).
- (CGRect)restoredWindowedFrameInMaxFrame:(CGRect)maxFrame {
    CGRect frame;
    if (self.originalFrame.size.width >= 50 && self.originalFrame.size.height >= 50) {
        frame = CGRectMake(maxFrame.origin.x + self.originalFrame.origin.x * maxFrame.size.width,
                           maxFrame.origin.y + self.originalFrame.origin.y * maxFrame.size.height,
                           self.originalFrame.size.width,
                           self.originalFrame.size.height);
    } else {
        BOOL isLandscape = UIInterfaceOrientationIsLandscape(UIApp.statusBarOrientation);
        CGSize size = CGSizeMake(isLandscape ? 480 : 320,
                                 (isLandscape ? 320 : 480) + self.navigationBar.frame.size.height);
        frame = CGRectMake(CGRectGetMidX(maxFrame) - size.width / 2,
                           CGRectGetMidY(maxFrame) - size.height / 2,
                           size.width, size.height);
    }
    frame.size.width = MIN(frame.size.width, maxFrame.size.width);
    frame.size.height = MIN(frame.size.height, maxFrame.size.height);
    frame.origin.x = MAX(maxFrame.origin.x, MIN(frame.origin.x, CGRectGetMaxX(maxFrame) - frame.size.width));
    frame.origin.y = MAX(maxFrame.origin.y, MIN(frame.origin.y, CGRectGetMaxY(maxFrame) - frame.size.height));
    return frame;
}

- (void)maximizeWindow {
    // V21 rewrite: state flips synchronously (the old restore path only
    // cleared isMaximized in the animation completion, so a quick second
    // double-tap read stale state and restore appeared broken), both
    // directions refresh constraints and push settings to the guest, and
    // re-entry during the animation / in PiP is rejected.
    if (_isWindowTransitioning) return;
    if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) return;
    _isWindowTransitioning = YES;
    [self.view.superview bringSubviewToFront:self.view];
    [self.view layoutIfNeeded];

    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
    BOOL willMaximize = !self.isMaximized;
    if (willMaximize) {
        [self updateOriginalFrame];
    }
    self.isMaximized = willMaximize;

    NSString *imageName = willMaximize ? @"arrow.down.right.and.arrow.up.left.circle.fill"
                                       : @"arrow.up.left.and.arrow.down.right.circle.fill";
    UIImage *image = [UIImage systemImageNamed:imageName];
    UIImageConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold];
    [self.maximizeButton setImage:[image imageWithConfiguration:config] forState:UIControlStateNormal];

    CGRect targetFrame = willMaximize ? maxFrame
                                      : [self restoredWindowedFrameInMaxFrame:maxFrame];
    __weak typeof(self) weakSelf = self;
    [self updateVerticalConstraints];
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.frame = targetFrame;
        self.view.layer.borderWidth = willMaximize ? 0 : 0.75;
        self.resizeHandle.alpha = willMaximize ? 0 : 1;
        // Safe area only here: the frame animation drives layout, and
        // AppSceneVC pushes the guest frame from layout (debounced).
        // Calling updateMaximized/WindowedFrameWithSettings: here would
        // fight the animation by resetting view.frame a second time.
        [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            if (willMaximize) {
                [weakSelf updateMaximizedSafeAreaWithSettings:settings];
            } else {
                settings.peripheryInsets = UIEdgeInsetsZero;
                settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
            }
        }];
        [self.view layoutIfNeeded];
    } completion:^(BOOL finished) {
        // Always clear, finished or interrupted, or the window wedges.
        weakSelf.isWindowTransitioning = NO;
        if (!willMaximize) {
            [weakSelf updateOriginalFrame];
        }
    }];
}

- (BOOL)migrateToHostView:(UIView *)hostView
                   rootVC:(UIViewController *)rootVC
                    frame:(CGRect)frame {
    if (!hostView || !rootVC || !self.appSceneVC) return NO;
    // contentView is lent to PiP right now; moving would steal it.
    // Manual-only rule: do not auto-stop PiP to make migration succeed.
    if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) return NO;
    if (self.view.superview == hostView && self.parentViewController == rootVC) return YES;

    // Same AppSceneVC, pid, FBScene and contentView throughout: no
    // initWithBundleId:, no setUpAppPresenter, no terminate, no
    // unregisterMultitaskContainer, no dock removeRunningApp.
    [self.appSceneVC beginLiveMigration];

    [self willMoveToParentViewController:nil];
    [self.view removeFromSuperview];
    [self removeFromParentViewController];

    [rootVC addChildViewController:self];
    if (frame.size.width < 50 || frame.size.height < 50) {
        frame.size = self.view.frame.size;
    }
    self.view.frame = frame;
    // A minimized window must arrive visible in its new host.
    self.view.hidden = NO;
    self.view.alpha = 1;
    self.view.transform = CGAffineTransformIdentity;
    [hostView addSubview:self.view];
    [hostView bringSubviewToFront:self.view];
    [self didMoveToParentViewController:rootVC];

    if (!self.isMaximized) {
        [self updateOriginalFrame];
    }
    [self.appSceneVC endLiveMigration];

    // One final push of destination frame/safe area to the guest.
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        if (weakSelf.isMaximized) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        } else {
            settings.peripheryInsets = UIEdgeInsetsZero;
            settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
        }
    }];
    [self.view layoutIfNeeded];
    return YES;
}

- (void)appSceneVCAppDidExit:(AppSceneViewController*)vc {
    BOOL skipTerminationScreen = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCSkipTerminatedScreen"];
    BOOL isManual = _isAppTerminationRequested;
    if(isManual || skipTerminationScreen) {
        
        MultitaskDockManager *dock = [MultitaskDockManager shared];
        [dock removeRunningApp:self.dataUUID];
        
        self.view.layer.masksToBounds = NO;
        [UIView transitionWithView:self.view duration:0.4 options:UIViewAnimationOptionTransitionCurlUp animations:^{
            self.view.hidden = YES;
        } completion:^(BOOL b){
            [self.view removeFromSuperview];
        }];
        
        if(skipTerminationScreen) {
            [MultitaskRelaunchManager scheduleRelaunchIfNeededWithBundleId:self.appSceneVC.bundleId dataUUID:self.dataUUID isManualTermination:isManual];
        }
    } else {
        UILabel *label = [[UILabel alloc] initWithFrame:self.view.bounds];
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        label.lineBreakMode = NSLineBreakByWordWrapping;
        label.numberOfLines = 0;
        label.text = NSLocalizedString(@"lc.multitaskAppWindow.appTerminated", @"");
        label.textAlignment = NSTextAlignmentCenter;
        [self.view insertSubview:label atIndex:0];
    }
}

- (void)appSceneVC:(AppSceneViewController*)vc didInitializeWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if(error) {
            [vc appTerminationCleanUp];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"lc.common.error".loc message:error.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"lc.common.copy".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
                UIPasteboard.generalPasteboard.string = error.localizedDescription;
            }]];
            [self presentViewController:alert animated:YES completion:nil];
        } else {
            self.pid = vc.pid;
            [self updateOriginalFrame];
            if (self.pidAvailableHandler) {
                self.pidAvailableHandler(@(self.pid), nil);
            }
        }
    });
}

- (void)appSceneVCWillActivateScene:(AppSceneViewController *)vc {
    // Set up initial settings such as frame, safe area, etc
    [self appSceneVC:vc didUpdateFromSettings:vc.presenter.scene.settings.mutableCopy transitionContext:nil lifecycleActionType:0];
}

- (void)appSceneVC:(AppSceneViewController*)vc didUpdateFromSettings:(UIMutableApplicationSceneSettings *)baseSettings transitionContext:(id)newContext lifecycleActionType:(uint32_t)actionType {
    [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.userInterfaceStyle = baseSettings.userInterfaceStyle;
        settings.interfaceOrientation = baseSettings.interfaceOrientation;
        settings.deviceOrientation = baseSettings.deviceOrientation;
        settings.foreground = YES;
        
        if(self.isMaximized) {
            [self updateMaximizedFrameWithSettings:settings];
        } else {
            [self updateWindowedFrameWithSettings:settings];
        }
        CGRect newFrame = CGRectMake(0, 0, self.view.bounds.size.width, self.view.bounds.size.height - self.navigationBar.frame.size.height/self.scaleRatio);
        
        if(UIInterfaceOrientationIsLandscape(baseSettings.interfaceOrientation)) {
            settings.frame = CGRectMake(0, 0, newFrame.size.height, newFrame.size.width);
        } else {
            settings.frame = CGRectMake(0, 0, newFrame.size.width, newFrame.size.height);
        }
    }];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    [self.view layoutIfNeeded];
    [UIView animateWithDuration:0.3 animations:^{
        BOOL bottomWindowBar = [change[NSKeyValueChangeNewKey] boolValue];
        if(bottomWindowBar) {
            [self.view addArrangedSubview:self.navigationBar];
        } else {
            [self.view insertArrangedSubview:self.navigationBar atIndex:0];
        }
        [self layoutTitleBar];
        [self updateVerticalConstraints];
        
        if(_isMaximized) {
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [self updateMaximizedFrameWithSettings:settings];
            }];
        }
        [self.view layoutIfNeeded];
    }];
}

- (void)moveWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    self.view.center = CGPointMake(self.view.center.x + point.x, self.view.center.y + point.y);
    [self updateOriginalFrame];
}

- (void)resizeWindow:(UIPanGestureRecognizer*)sender {
    if(_isMaximized) return;
    
    CGPoint point = [sender translationInView:self.view];
    [sender setTranslation:CGPointZero inView:self.view];

    CGRect frame = self.view.frame;
    frame.size.width = MAX(50, frame.size.width + point.x);
    frame.size.height = MAX(50, frame.size.height + point.y);
    self.view.frame = frame;
    [self updateOriginalFrame];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    // FIXME: how to bring view to front when touching the passthrough view?
    [self.view.superview bringSubviewToFront:self.view];
}

- (void)updateVerticalConstraints {
    [self.view layoutIfNeeded];
    [UIView animateWithDuration:0.3 animations:^{
        BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
        BOOL hideWindowBar = MultitaskDockManager.shared.isCollapsed && self.isMaximized;
        CGFloat navBarHeight = hideWindowBar ? 0 : 38;
        self.navigationBar.alpha = hideWindowBar ? 0 : 1;
        self.navigationBar.hidden = hideWindowBar;
        
        // Update safe area insets
        if(self.isMaximized) {
            self.appSceneVC.shouldSkipDebounceOnce = YES;
            __weak typeof(self) weakSelf = self;
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [weakSelf updateMaximizedFrameWithSettings:settings];
            }];
        }
        
        [NSLayoutConstraint deactivateConstraints:self.activatedVerticalConstraints];
        if(bottomWindowBar) {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-navBarHeight],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        } else {
            self.activatedVerticalConstraints = @[
                [self.appSceneVC.view.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:navBarHeight],
                [self.appSceneVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        }
        [NSLayoutConstraint activateConstraints:self.activatedVerticalConstraints];

        [self.view layoutIfNeeded];
    }];
}

- (UIEdgeInsets)updateMaximizedSafeAreaWithSettings:(UIMutableApplicationSceneSettings *)settings {
    BOOL bottomWindowBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    if(self.navigationBar.hidden) {
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets = UIEdgeInsetsZero;
    } else if(bottomWindowBar) {
        // allow the control bar to overlap the bottom safe area
        safeAreaInsets.bottom = 0;
        settings.peripheryInsets = safeAreaInsets;
        safeAreaInsets.top = safeAreaInsets.left = safeAreaInsets.right = 0;
    } else {
        settings.peripheryInsets = UIEdgeInsetsMake(0, safeAreaInsets.left, safeAreaInsets.bottom, safeAreaInsets.right);
        safeAreaInsets.bottom = safeAreaInsets.left = safeAreaInsets.right = 0;
    }
    
    // scale peripheryInsets to match the scale ratio
    settings.peripheryInsets = UIEdgeInsetsMake(settings.peripheryInsets.top/_scaleRatio, settings.peripheryInsets.left/_scaleRatio, settings.peripheryInsets.bottom/_scaleRatio, settings.peripheryInsets.right/_scaleRatio);
    if(UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) {
        UIInterfaceOrientation currentOrientation = UIApp.statusBarOrientation;
        if(UIInterfaceOrientationIsLandscape(currentOrientation)) {
            safeAreaInsets.top = 0;
        }
        settings.safeAreaInsetsPortrait = LCUIEdgeInsetsRotateToOrientation(settings.peripheryInsets, currentOrientation);

    } else {
        settings.safeAreaInsetsPortrait = UIEdgeInsetsMake(settings.peripheryInsets.top, settings.peripheryInsets.left, settings.peripheryInsets.bottom, settings.peripheryInsets.right);
    }
    
    safeAreaInsets.bottom = 0;
    return safeAreaInsets;
}

- (void)updateMaximizedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, [self updateMaximizedSafeAreaWithSettings:settings]);
    self.view.frame = maxFrame;
}

- (void)updateWindowedFrameWithSettings:(UIMutableApplicationSceneSettings *)settings {
    UIEdgeInsets safeAreaInsets = self.view.window.safeAreaInsets;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, safeAreaInsets);
    settings.peripheryInsets = UIEdgeInsetsZero;
    settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
    
    CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
    CGPoint center = self.view.center;
    CGRect frame = CGRectZero;
    frame.size.width = MIN(newFrame.size.width, maxFrame.size.width);
    frame.size.height = MIN(newFrame.size.height, maxFrame.size.height);
    CGFloat oobOffset = MAX(30, frame.size.width - 30);
    frame.origin.x = MAX(maxFrame.origin.x - oobOffset, MIN(CGRectGetMaxX(maxFrame) - frame.size.width + oobOffset, center.x - frame.size.width / 2));
    frame.origin.y = MAX(maxFrame.origin.y, MIN(center.y - frame.size.height / 2, CGRectGetMaxY(maxFrame) - frame.size.height));
    [UIView animateWithDuration:0.3 animations:^{
        self.view.frame = frame;
    }];
}

- (void)updateOriginalFrame {
    if(_isMaximized) return;
    CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
    // save origin as normalized coordinates
    self.originalFrame = CGRectMake((self.view.frame.origin.x - maxFrame.origin.x) / maxFrame.size.width, (self.view.frame.origin.y - maxFrame.origin.y) / maxFrame.size.height, self.view.frame.size.width, self.view.frame.size.height);
}

@end
