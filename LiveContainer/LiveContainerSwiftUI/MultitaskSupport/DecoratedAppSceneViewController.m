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
@property(nonatomic) UIButton *menuButton;
@property(nonatomic) UIButton *pipButton;
@property(nonatomic) UIButton *minimizeButton;
@property(nonatomic) UIButton *maximizeButton;
@property(nonatomic) UIButton *closeButton;
@property(nonatomic) UIVisualEffectView *titleBlurView;
@property(nonatomic) UIView *titleSeparatorView;
@property(nonatomic) bool isAppTerminationRequested;
// Custom v12: Gnoix-style title bar (icon + status dot + name + scale%).
@property(nonatomic) NSString* bundleId;
@property(nonatomic) UILabel* titleLabel;
@property(nonatomic) UIView* statusDotView;
@property(nonatomic) UIImageView* titleIconView;
@property(nonatomic) BOOL isMigratingToNative;
// Custom V73: extension content window (contentVC hosted, no guest).
@property(nonatomic) BOOL isExtensionWindow;
@property(nonatomic) NSString* iconSystemName;
@property(nonatomic) BOOL didNotifyClose;
@property(nonatomic, weak) UIViewController* rootVC;
@property(nonatomic) BOOL titleBarWasNarrow;
@end

@implementation DecoratedAppSceneViewController
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC {
    return [self initWindowName:windowName bundleId:bundleId dataUUID:dataUUID rootVC:rootVC existingSceneVC:nil];
}

- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC existingSceneVC:(AppSceneViewController*)existingSceneVC {
    self = [super initWithNibName:nil bundle:nil];
    self.view = [[UIStackView alloc] initWithFrame:self.view.frame];
    // Custom v18: parent MUST be the root VC of the scene that owns
    // windowHostingView (main LCTabView scene). Callers derived rootVC
    // from an arbitrary connected scene; with a native guest window
    // alive (e.g. during/after return-to-virtual) that could be the
    // MultitaskAppWindow hosting controller, and addChild then threw
    // "child should have parent <LCTabView> but requested parent is
    // <MultitaskAppWindow>" because self.view was already added under
    // the main scene. Resolve the real host, addChild BEFORE the view
    // enters the hierarchy.
    UIView *hostingView = MultitaskDockManager.shared.windowHostingView;
    UIViewController *hostRootVC = hostingView.window.rootViewController;
    if (hostRootVC) {
        rootVC = hostRootVC;
    }
    if (self.parentViewController && self.parentViewController != rootVC) {
        [self willMoveToParentViewController:nil];
        [self.view removeFromSuperview];
        [self removeFromParentViewController];
    }
    if (!self.parentViewController) {
        [rootVC addChildViewController:self];
    }
    [hostingView addSubview:self.view];
    [self didMoveToParentViewController:rootVC];
    _rootVC = rootVC;

    _dataUUID = dataUUID;
    _bundleId = bundleId;
    _scaleRatio = 1.0;
    _isMaximized = existingSceneVC ? NO : [NSUserDefaults.lcUserDefaults boolForKey:@"LCLaunchMultitaskMaximized"];
    if (existingSceneVC) {
        // Custom v15: live rehost back into a virtual window — same
        // guest process, just a new decorated shell around it.
        _appSceneVC = existingSceneVC;
        _appSceneVC.delegate = self;
        [_appSceneVC prepareForRehostToNative:NO];
        _pid = _appSceneVC.pid;
    } else {
        _appSceneVC = [[AppSceneViewController alloc] initWithBundleId:bundleId dataUUID:dataUUID delegate:self];
    }
    self.title = windowName;
    [self setupDecoratedView];
    
    [MultitaskDockManager.shared addRunningApp:windowName appUUID:dataUUID view:self.view];
    
    // Custom v16: Gnoix-style integrated title bar. Gnoix's card
    // (GnoixFloatingWindowCardView) is a plain UIView: 38pt title bar
    // inside the card's top edge with blur, manual frame layout,
    // 24pt round buttons at 3pt spacing right-aligned, name truncates.
    // Ours used UINavigationBar + UIBarButtonItems — a floating upper
    // layer with system spacing that clips/hides in narrow windows.
    [self setupTitleBar];
    [self updateTitleLabel];
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(maximizeWindow)];
    doubleTap.numberOfTapsRequired = 2;
    doubleTap.delegate = self;
    doubleTap.cancelsTouchesInView = NO;
    [self.navigationBar addGestureRecognizer:doubleTap];
    // Custom v12: running registry (virtual mode); pid filled in on init.
    [LCRunningGuestRegistry.shared registerGuestWithDataUUID:dataUUID pid:existingSceneVC ? _appSceneVC.pid : 0];
    if (existingSceneVC) {
        [_appSceneVC finishRehost];
    }
    // Custom v12: restore frame handed off by an explicit restart.
    CGRect savedFrame = [LCWindowMenuFacade consumeWindowFrameWithDataUUID:dataUUID];
    if (!CGRectIsEmpty(savedFrame) && !_isMaximized) {
        self.view.frame = savedFrame;
        [self updateOriginalFrame];
    }
    return self;
}

// Custom V73: extension window — same decorated guest window and
// same dock, hosting an in-process content VC instead of a guest
// scene. No guest registry / saved-frame / pid machinery.
- (instancetype)initWindowName:(NSString*)windowName iconSystemName:(NSString*)iconSystemName extensionID:(NSString*)extensionID rootVC:(UIViewController*)rootVC contentVC:(UIViewController*)contentVC {
    self = [super initWithNibName:nil bundle:nil];
    self.view = [[UIStackView alloc] initWithFrame:self.view.frame];
    UIView *hostingView = MultitaskDockManager.shared.windowHostingView;
    UIViewController *hostRootVC = hostingView.window.rootViewController;
    if (hostRootVC) {
        rootVC = hostRootVC;
    }
    if (!self.parentViewController && rootVC) {
        [rootVC addChildViewController:self];
    }
    [hostingView addSubview:self.view];
    [self didMoveToParentViewController:rootVC];
    _rootVC = rootVC;
    _isExtensionWindow = YES;
    _iconSystemName = iconSystemName;
    _contentVC = contentVC;
    _dataUUID = [@"extension:" stringByAppendingString:extensionID ?: @""];
    _bundleId = extensionID;
    _scaleRatio = 1.0;
    _isMaximized = NO;
    self.title = windowName;
    [self setupDecoratedView];
    // Cascade slightly like guest windows stack, so a second plugin
    // window is not exactly under the first.
    NSUInteger existing = hostingView.subviews.count > 0 ? hostingView.subviews.count - 1 : 0;
    CGFloat step = (existing % 5) * 24;
    if (step > 0) {
        CGRect frame = self.view.frame;
        frame.origin.x += step;
        frame.origin.y += step;
        self.view.frame = frame;
        [self updateOriginalFrame];
    }
    [MultitaskDockManager.shared addRunningExtensionApp:windowName appUUID:_dataUUID iconSystemName:iconSystemName view:self.view];
    [self setupTitleBar];
    [self updateTitleLabel];
    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(maximizeWindow)];
    doubleTap.numberOfTapsRequired = 2;
    doubleTap.delegate = self;
    doubleTap.cancelsTouchesInView = NO;
    [self.navigationBar addGestureRecognizer:doubleTap];
    return self;
}

// The VC whose view fills the window: guest scene or extension content.
- (UIViewController *)hostedVC {
    return _contentVC ?: _appSceneVC;
}

// V74: title-bar drag/double-tap must never swallow the three
// window buttons (fullscreen extension window buttons were dead).
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    UIView *view = touch.view;
    while (view && view != self.navigationBar) {
        if ([view isKindOfClass:UIButton.class]) return NO;
        view = view.superview;
    }
    return YES;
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
    
    // Custom v16: integrated title bar (contents built in setupTitleBar).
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
    moveGesture.delegate = self;
    moveGesture.cancelsTouchesInView = NO;
    moveGesture.minimumNumberOfTouches = 1;
    moveGesture.maximumNumberOfTouches = 1;
    [self.navigationBar addGestureRecognizer:moveGesture];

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
    
    [self attachGuestView];
    
    
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;

    [defaults addObserver:self forKeyPath:@"LCMultitaskBottomWindowBar" options:NSKeyValueObservingOptionNew context:NULL];
    [self updateOriginalFrame];
}



- (void)attachGuestView {
    // Custom v18: guest VC may still be parented to the native
    // window's hosting controller on return-to-virtual; unparent
    // before re-adding or UIKit throws a parenting exception.
    // Custom V73: same attach for extension contentVC.
    UIViewController *hosted = [self hostedVC];
    if (!hosted) return;
    if (hosted.parentViewController && hosted.parentViewController != self) {
        [hosted willMoveToParentViewController:nil];
        [hosted.view removeFromSuperview];
        [hosted removeFromParentViewController];
    }
    if (!hosted.parentViewController) {
        [self addChildViewController:hosted];
    }
    [self.view insertSubview:hosted.view atIndex:0];
    hosted.view.translatesAutoresizingMaskIntoConstraints = NO;
    [self updateVerticalConstraints];
    [NSLayoutConstraint activateConstraints:@[
        [hosted.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [hosted.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
    [hosted didMoveToParentViewController:self];
}

// Custom v15: native window never adopted the guest (scene request
// failed) — restore the decorated window around the still-running guest.
- (void)reattachGuestAfterFailedNativeMigration {
    self.isMigratingToNative = NO;
    if (!self.view.superview) {
        [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    }
    // Custom v18: re-parent onto the hosting view's scene root VC,
    // unparenting from any stale parent first.
    UIViewController *hostRootVC = MultitaskDockManager.shared.windowHostingView.window.rootViewController ?: self.rootVC;
    if (self.parentViewController && self.parentViewController != hostRootVC) {
        [self willMoveToParentViewController:nil];
        [self.view removeFromSuperview];
        [self removeFromParentViewController];
        [MultitaskDockManager.shared.windowHostingView addSubview:self.view];
    }
    if (!self.parentViewController && hostRootVC) {
        [hostRootVC addChildViewController:self];
        [self didMoveToParentViewController:hostRootVC];
        self.rootVC = hostRootVC;
    }
    [_appSceneVC prepareForRehostToNative:NO];
    [self attachGuestView];
    [_appSceneVC finishRehost];
    [MultitaskDockManager.shared addRunningApp:self.title appUUID:self.dataUUID view:self.view];
}

- (void)dealloc {
    @try {
        [NSUserDefaults.lcSharedDefaults removeObserver:self forKeyPath:@"LCMultitaskBottomWindowBar"];
    } @catch (__unused NSException *e) {}
}

// Custom v16: Gnoix title bar, copied form factor
// (GnoixFloatingWindowCardView.setupUI/layoutSubviews): blur bar
// integrated into the window's top edge, icon 20pt at x=10, status
// dot 7pt, name truncates, five 24pt round filled buttons at 3pt
// spacing pinned to the trailing edge — never a floating layer,
// never clipped away when the window narrows.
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

- (void)setupTitleBar {
    self.titleBlurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial]];
    [self.navigationBar addSubview:self.titleBlurView];
    self.titleSeparatorView = [[UIView alloc] init];
    self.titleSeparatorView.backgroundColor = [UIColor.separatorColor colorWithAlphaComponent:0.35];
    [self.navigationBar addSubview:self.titleSeparatorView];

    UIImage *icon = self.isExtensionWindow
        ? [UIImage systemImageNamed:self.iconSystemName.length ? self.iconSystemName : @"puzzlepiece.extension.fill"]
        : [LCWindowMenuFacade iconForBundlePath:self.bundleId];
    self.titleIconView = [[UIImageView alloc] initWithImage:icon ?: [UIImage systemImageNamed:@"app.fill"]];
    if (self.isExtensionWindow) {
        self.titleIconView.tintColor = UIColor.labelColor;
    }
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
    [self.navigationBar addSubview:self.titleLabel];

    self.menuButton = [self titleBarButtonWithSymbol:@"ellipsis.circle.fill" tint:UIColor.secondaryLabelColor action:nil];
    self.menuButton.showsMenuAsPrimaryAction = YES;
    self.menuButton.menu = [self buildWindowMenu];
    self.pipButton = [self titleBarButtonWithSymbol:@"pip.enter" tint:UIColor.systemBlueColor action:@selector(togglePiP)];
    self.minimizeButton = [self titleBarButtonWithSymbol:@"minus.circle.fill" tint:UIColor.systemYellowColor action:@selector(minimizeWindow)];
    NSString *maxSymbol = _isMaximized ? @"arrow.down.right.and.arrow.up.left.circle.fill" : @"arrow.up.left.and.arrow.down.right.circle.fill";
    self.maximizeButton = [self titleBarButtonWithSymbol:maxSymbol tint:UIColor.systemGreenColor action:@selector(maximizeWindow)];
    self.closeButton = [self titleBarButtonWithSymbol:@"xmark.circle.fill" tint:UIColor.systemRedColor action:@selector(closeWindow)];
    [self layoutTitleBar];
}

// Manual frame layout, Gnoix metrics. Buttons are laid out first
// from the trailing edge (leading edge in bottom-bar mode); the
// name gets whatever remains and truncates — buttons always visible.
- (void)layoutTitleBar {
    // Custom v17 crash fix: init runs setupDecoratedView before
    // setupTitleBar, and its layout pass reaches here via
    // viewDidLayoutSubviews while the buttons are still nil —
    // addObject:nil crashed guest launch. Bail until built;
    // setupTitleBar calls layoutTitleBar again once they exist.
    if (!self.menuButton || !self.closeButton) return;
    // V74: hosted content must never cover the title bar/buttons.
    [self.view bringSubviewToFront:self.navigationBar];
    if (self.resizeHandle) [self.view bringSubviewToFront:self.resizeHandle];
    CGFloat width = self.view.bounds.size.width;
    CGFloat headerH = 38;
    if (width <= 0) return;
    self.titleBlurView.frame = CGRectMake(0, 0, width, headerH);
    BOOL bottomBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    self.titleSeparatorView.frame = bottomBar ? CGRectMake(0, 0, width, 0.5) : CGRectMake(0, headerH - 0.5, width, 0.5);
    CGFloat btnSize = 24, spacing = 3;
    // PiP button drops out under 260pt, exactly like Gnoix.
    BOOL showPiP = width >= 260 && !self.isExtensionWindow;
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
        // V111: 窗口贴右上角（最大化横屏/拖到顶）时，
        // 功能钮左移避开系统状态栏区（Duo 状态栏在右侧）。
        CGFloat trailingReserve = 0;
        if (self.view.window) {
            UIEdgeInsets safe = self.view.window.safeAreaInsets;
            // 时间/信号块在右上角约 130pt 高；标题栏进入这块
            // 高度内时，功能钮按超出安全区右边的量左移，
            // 跟客人内容避安全区一个道理，拖出屏幕也不丢钮。
            BOOL inStatusZone = self.view.frame.origin.y < MAX(safe.top + headerH, 130);
            CGFloat safeRightEdge = self.view.window.bounds.size.width - safe.right;
            if (inStatusZone) {
                trailingReserve = MAX(0, CGRectGetMaxX(self.view.frame) - safeRightEdge);
            }
        }
        CGFloat rightX = width - 8 - trailingReserve;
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
    // V73: maximized extension window has no guest scene settings
    // to reframe it on rotation; keep the guest maximized frame.
    if (self.isExtensionWindow && self.isMaximized && self.view.window) {
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        if (!CGRectEqualToRect(self.view.frame, maxFrame)) {
            self.view.frame = maxFrame;
        }
    }
    [self layoutTitleBar];
    BOOL narrow = self.view.bounds.size.width > 0 && self.view.bounds.size.width < 340;
    if (narrow != self.titleBarWasNarrow) {
        self.titleBarWasNarrow = narrow;
        [self updateTitleLabel];
    }
}

- (void)updateTitleLabel {
    BOOL narrow = self.view.bounds.size.width > 0 && self.view.bounds.size.width < 340;
    if (self.scaleRatio != 1.0 && !narrow) {
        self.titleLabel.text = [NSString stringWithFormat:@"%@ · %d%%", self.title, (int)lround(self.scaleRatio * 100)];
    } else {
        self.titleLabel.text = self.title;
    }
}

// Custom v12: full window menu, built deferred so PID and toggle states
// are computed fresh every time it opens.
- (UIMenu *)buildWindowMenu {
    __weak typeof(self) weakSelf = self;
    UIDeferredMenuElement *deferred = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        completion([weakSelf windowMenuItems]);
    }];
    // V32: menu title is the app name (running adds PID); terminated
    // state must not show the generic terminated sentence.
    NSString *appName = weakSelf.title.length ? weakSelf.title : weakSelf.bundleId;
    NSString *pidText = (!weakSelf.isExtensionWindow && weakSelf.appSceneVC.isAppRunning)
        ? [NSString stringWithFormat:@"%@ · PID: %d", appName, weakSelf.appSceneVC.pid]
        : appName;
    return [UIMenu menuWithTitle:pidText children:@[deferred]];
}

- (NSArray<UIMenuElement *> *)windowMenuItems {
    __weak typeof(self) weakSelf = self;
    if (self.isExtensionWindow) {
        // Guest-only items (PID/native window/PiP/scale/restart)
        // do not exist for in-process extension content.
        NSMutableArray<UIMenuElement *> *extItems = [NSMutableArray array];
        [extItems addObject:[UIAction actionWithTitle:@"最小化" image:[UIImage systemImageNamed:@"minus.circle"] identifier:nil handler:^(UIAction *action) {
            [weakSelf minimizeWindow];
        }]];
        [extItems addObject:[UIAction actionWithTitle:self.isMaximized ? @"还原窗口" : @"最大化" image:[UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right"] identifier:nil handler:^(UIAction *action) {
            [weakSelf maximizeWindow];
        }]];
        UIAction *swapExt = [UIAction actionWithTitle:@"切换横竖屏比例" image:[UIImage systemImageNamed:@"rectangle.2.swap"] identifier:nil handler:^(UIAction *action) {
            [weakSelf swapWindowOrientation];
        }];
        swapExt.attributes = self.isMaximized ? UIMenuElementAttributesDisabled : 0;
        [extItems addObject:swapExt];
        [extItems addObject:[UIAction actionWithTitle:@"关闭窗口" image:[UIImage systemImageNamed:@"xmark.circle"] identifier:nil handler:^(UIAction *action) {
            [weakSelf closeWindow];
        }]];
        return extItems;
    }
    BOOL running = self.appSceneVC.isAppRunning;
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];

    NSString *copyTitle = [NSString stringWithFormat:@"%@ (%d)", @"lc.multitask.copyPid".loc, self.appSceneVC.pid];
    UIAction *copyPid = [UIAction actionWithTitle:copyTitle image:[UIImage systemImageNamed:@"doc.on.doc"] identifier:nil handler:^(UIAction *action) {
        UIPasteboard.generalPasteboard.string = @(weakSelf.appSceneVC.pid).stringValue;
    }];
    copyPid.attributes = running ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:copyPid];

    // Custom v14: switch this guest into a native system window.
    // Live rehost, no restart (v15, Gnoix-style same-VC adoption);
    // label says so honestly.
    UIAction *toNative = [UIAction actionWithTitle:@"在独立系统窗口打开（原生分屏）" image:[UIImage systemImageNamed:@"rectangle.split.2x1"] identifier:nil handler:^(UIAction *action) {
        [weakSelf switchToNativeWindow];
    }];
    toNative.attributes = (running && UIApplication.sharedApplication.supportsMultipleScenes) ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:toNative];

    BOOL pipActive = [PiPManager.shared isPiPWithVC:self.appSceneVC];
    UIAction *pip = [UIAction actionWithTitle:@"lc.multitask.enablePip".loc image:[UIImage systemImageNamed:@"pip.enter"] identifier:nil handler:^(UIAction *action) {
        [weakSelf togglePiP];
    }];
    pip.state = pipActive ? UIMenuElementStateOn : UIMenuElementStateOff;
    pip.attributes = running ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:pip];

    // Discrete scale steps plus the existing fine slider.
    NSMutableArray<UIMenuElement *> *scaleItems = [NSMutableArray array];
    for (NSNumber *step in @[@0.5, @0.75, @1.0, @1.25, @1.5, @2.0]) {
        CGFloat value = step.doubleValue;
        UIAction *scaleAction = [UIAction actionWithTitle:[NSString stringWithFormat:@"%d%%", (int)lround(value * 100)] image:nil identifier:nil handler:^(UIAction *action) {
            [weakSelf applyScale:value];
        }];
        scaleAction.state = fabs(weakSelf.scaleRatio - value) < 0.01 ? UIMenuElementStateOn : UIMenuElementStateOff;
        [scaleItems addObject:scaleAction];
    }
    [scaleItems addObject:[UICustomViewMenuElement elementWithViewProvider:^UIView *(UICustomViewMenuElement *element) {
        return [weakSelf scaleSliderViewWithTitle:@"lc.multitask.scale".loc min:0.5 max:2.0 value:weakSelf.scaleRatio stepInterval:0.01];
    }]];
    [items addObject:[UIMenu menuWithTitle:@"lc.multitask.scale".loc image:[UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right"] identifier:nil options:0 children:scaleItems]];

    UIAction *swap = [UIAction actionWithTitle:@"切换横竖屏比例" image:[UIImage systemImageNamed:@"rectangle.2.swap"] identifier:nil handler:^(UIAction *action) {
        [weakSelf swapWindowOrientation];
    }];
    swap.attributes = self.isMaximized ? UIMenuElementAttributesDisabled : 0;
    [items addObject:swap];

    UIAction *restart = [UIAction actionWithTitle:@"重启进程" image:[UIImage systemImageNamed:@"arrow.clockwise"] identifier:nil handler:^(UIAction *action) {
        [weakSelf restartGuest];
    }];
    restart.attributes = running ? 0 : UIMenuElementAttributesDisabled;
    [items addObject:restart];

    return items;
}

- (void)applyScale:(CGFloat)value {
    if (!_appSceneVC) return;
    self.scaleRatio = value;
    self.appSceneVC.scaleRatio = value;
    if (self.appSceneVC.usesHostingControllerAPI) {
        self.appSceneVC.contentView.transform = CGAffineTransformMakeScale(value, value);
    } else {
        self.appSceneVC.contentView.layer.sublayerTransform = CATransform3DMakeScale(value, value, 1.0);
    }
    [self updateTitleLabel];
    __weak typeof(self) weakSelf = self;
    [self.appSceneVC updateFrameWithSettingsBlock:^(UIMutableApplicationSceneSettings *settings) {
        if (weakSelf.isMaximized) {
            [weakSelf updateMaximizedSafeAreaWithSettings:settings];
        } else {
            settings.peripheryInsets = UIEdgeInsetsZero;
            settings.safeAreaInsetsPortrait = UIEdgeInsetsZero;
        }
    }];
}

// Custom v12: windowed-mode orientation swap (width/height exchange,
// clamped to the host window). Maximized host rotation is out of scope.
- (void)swapWindowOrientation {
    if (self.isMaximized) return;
    CGRect frame = self.view.frame;
    CGPoint center = self.view.center;
    CGSize swapped = CGSizeMake(frame.size.height, frame.size.width);
    CGRect bounds = UIEdgeInsetsInsetRect(self.view.window.bounds, self.view.window.safeAreaInsets);
    swapped.width = MIN(swapped.width, bounds.size.width);
    swapped.height = MIN(swapped.height, bounds.size.height);
    CGRect newFrame = CGRectMake(center.x - swapped.width / 2, center.y - swapped.height / 2, swapped.width, swapped.height);
    newFrame.origin.x = MAX(bounds.origin.x, MIN(newFrame.origin.x, CGRectGetMaxX(bounds) - newFrame.size.width));
    newFrame.origin.y = MAX(bounds.origin.y, MIN(newFrame.origin.y, CGRectGetMaxY(bounds) - newFrame.size.height));
    [UIView animateWithDuration:0.3 animations:^{
        self.view.frame = newFrame;
        [self.view layoutIfNeeded];
    }];
    [self updateOriginalFrame];
    if (_appSceneVC) {
        __weak typeof(self) weakSelf = self;
        [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            [weakSelf updateWindowedFrameWithSettings:settings];
        }];
    }
}

// Custom v12: explicit restart — save frame, terminate as manual close
// (so auto-restart does not also fire), relaunch via the facade which
// waits for the old pid to die. No double-launch, no toggle interference.
- (void)restartGuest {
    if (!self.appSceneVC.isAppRunning) return;
    [LCWindowMenuFacade saveWindowFrame:self.view.frame dataUUID:self.dataUUID];
    int32_t pid = self.appSceneVC.pid;
    NSString *bundleId = self.bundleId;
    NSString *dataUUID = self.dataUUID;
    [self closeWindow];
    [LCWindowMenuFacade restartGuestWithBundleId:bundleId dataUUID:dataUUID pid:pid];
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
    [self applyScale:slider.value];
}

// Custom v15: virtual → native LIVE switch (no restart).
- (void)switchToNativeWindow {
    if (self.isMigratingToNative || !self.appSceneVC.isAppRunning) return;
    if (!UIApplication.sharedApplication.supportsMultipleScenes) return;
    self.isMigratingToNative = YES;
    NSString *dataUUID = self.dataUUID;
    NSString *bundleId = self.bundleId;
    NSString *displayName = self.title;
    if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) {
        [PiPManager.shared stopPiP];
    }
    // Custom v15: LIVE migration — detach the same guest scene VC and
    // hand it to the native SwiftUI window for adoption. Guest process
    // keeps running; registry/keep-alive (keyed by dataUUID) untouched.
    // Facade keeps this shell for fallback if adoption never happens.
    [_appSceneVC prepareForRehostToNative:YES];
    [LCWindowMenuFacade stashSceneVCForNativeAdoption:_appSceneVC dataUUID:dataUUID decorated:self];
    [_appSceneVC willMoveToParentViewController:nil];
    [_appSceneVC.view removeFromSuperview];
    [_appSceneVC removeFromParentViewController];
    [self.view removeFromSuperview];
    [self willMoveToParentViewController:nil];
    [self removeFromParentViewController];
    [MultitaskDockManager.shared removeRunningApp:dataUUID];
    [LCWindowMenuFacade openNativeWindowForAdoptionWithDisplayName:displayName bundleId:bundleId dataUUID:dataUUID];
}

// Custom: title-bar PiP toggle.
- (void)togglePiP {
    if (!_appSceneVC) return;
    if ([PiPManager.shared isPiPWithVC:self.appSceneVC]) {
        [PiPManager.shared stopPiP];
    } else if (self.appSceneVC.isAppRunning) {
        [PiPManager.shared startPiPWithVC:self.appSceneVC];
    }
}

- (void)closeWindow {
    if (self.isExtensionWindow) {
        [MultitaskDockManager.shared removeRunningApp:self.dataUUID];
        self.view.layer.masksToBounds = NO;
        __weak typeof(self) weakSelf = self;
        [UIView transitionWithView:self.view duration:0.4 options:UIViewAnimationOptionTransitionCurlUp animations:^{
            weakSelf.view.hidden = YES;
        } completion:^(BOOL b){
            [weakSelf.view removeFromSuperview];
            [weakSelf willMoveToParentViewController:nil];
            [weakSelf removeFromParentViewController];
            if (!weakSelf.didNotifyClose) {
                weakSelf.didNotifyClose = YES;
                if (weakSelf.onCloseHandler) weakSelf.onCloseHandler();
            }
        }];
        return;
    }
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

- (void)minimizeWindowPiP {
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.alpha = 0;
    } completion:^(BOOL finished) {
        self.view.hidden = YES;
    }];
}

- (void)unminimizeWindowPiP {
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
        self.view.hidden = NO;
        self.view.alpha = 1;
    } completion:nil];
}

- (void)maximizeWindow {
    void (^updateSettingsBlock)(UIMutableApplicationSceneSettings *settings);
    
    [self.view layoutIfNeeded];
    if (self.isMaximized) {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateWindowedFrameWithSettings:settings];
        };
        if (self.isExtensionWindow) {
            // V74 root cause: isMaximized stayed YES until the
            // animation completed, and viewDidLayoutSubviews kept
            // forcing the fullscreen frame back — restore never
            // shrank. Clear it first; bar stays visible on top.
            self.isMaximized = NO;
            self.navigationBar.hidden = NO;
            self.navigationBar.alpha = 1;
            [self.view bringSubviewToFront:self.navigationBar];
        }
        CGRect maxFrame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
        CGRect newFrame = CGRectMake(self.originalFrame.origin.x * maxFrame.size.width, self.originalFrame.origin.y * maxFrame.size.height, self.originalFrame.size.width, self.originalFrame.size.height);
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.view.frame = newFrame;
            self.view.layer.borderWidth = 0.75;
            self.resizeHandle.alpha = 1;

            if (self.appSceneVC) {
                [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            }
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            self.isMaximized = NO;
            UIImage *maximizeImage = [UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right.circle.fill"];
            maximizeImage = [maximizeImage imageWithConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold]];
            [self.maximizeButton setImage:maximizeImage forState:UIControlStateNormal];
        }];
    } else {
        updateSettingsBlock = ^(UIMutableApplicationSceneSettings *settings) {
            [self updateMaximizedFrameWithSettings:settings];
        };
        [self updateOriginalFrame];
        [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            self.isMaximized = YES;
            [self updateVerticalConstraints];
            
            self.view.layer.borderWidth = 0;
            self.resizeHandle.alpha = 0;

            if (self.appSceneVC) {
                [self.appSceneVC updateSettingsWithBlock:updateSettingsBlock];
            } else {
                // No guest scene to drive the frame: maximize the
                // window itself, same safe-area frame guests get.
                self.view.frame = UIEdgeInsetsInsetRect(self.view.window.frame, self.view.window.safeAreaInsets);
            }
            
            [self.view layoutIfNeeded];
        } completion:^(BOOL finished) {
            if (self.isExtensionWindow) {
                self.navigationBar.hidden = NO;
                self.navigationBar.alpha = 1;
                [self.view bringSubviewToFront:self.navigationBar];
                [self layoutTitleBar];
            }
            UIImage *restoreImage = [UIImage systemImageNamed:@"arrow.down.right.and.arrow.up.left.circle.fill"];
            restoreImage = [restoreImage imageWithConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:15.0 weight:UIImageSymbolWeightSemibold]];
            [self.maximizeButton setImage:restoreImage forState:UIControlStateNormal];
        }];
    }
}

- (void)appSceneVCAppDidExit:(AppSceneViewController*)vc {
    // Custom v14: window-mode switch — facade owns dock/registry/
    // keep-alive hand-off to the relaunched native guest; only tear
    // down this decorated shell (avoid racing the facade's dock add).
    if (self.isMigratingToNative) {
        self.view.layer.masksToBounds = NO;
        [UIView transitionWithView:self.view duration:0.4 options:UIViewAnimationOptionTransitionCurlUp animations:^{
            self.view.hidden = YES;
        } completion:^(BOOL b){
            [self.view removeFromSuperview];
        }];
        return;
    }
    // Custom v10 false-exit guard: guest process still alive and nobody
    // asked to close it — keep the window, do not auto-restart.
    if(!_isAppTerminationRequested && vc.isAppRunning) {
        return;
    }
    // V32: stock LC toggles only — skip-terminated-screen here, and
    // MultitaskRelaunchManager additionally requires the stock
    // restart-after-termination toggle. No hidden auto-restart.
    NSUserDefaults *sharedDefaults = NSUserDefaults.lcSharedDefaults;
    BOOL skipTerminationScreen = [sharedDefaults boolForKey:@"LCSkipTerminatedScreen"];
    [LCV22LogBridge write:[NSString stringWithFormat:@"客人退出：%@（%@）", self.title ?: self.bundleId, _isAppTerminationRequested ? @"手动关闭" : @"被终止"]
                 category:@"guest"
                    level:_isAppTerminationRequested ? @"info" : @"warning"];
    BOOL isManual = _isAppTerminationRequested;
    // Custom v12: guest really exited — drop running dot.
    [LCRunningGuestRegistry.shared unregisterGuestWithDataUUID:self.dataUUID];
    self.statusDotView.backgroundColor = UIColor.systemGrayColor;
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
            [MultitaskRelaunchManager scheduleRelaunchIfNeededWithBundleId:self.appSceneVC.bundleId dataUUID:self.dataUUID isManualTermination:isManual pid:self.appSceneVC.pid];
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
            [LCRunningGuestRegistry.shared registerGuestWithDataUUID:self.dataUUID pid:vc.pid];
            self.statusDotView.backgroundColor = UIColor.systemGreenColor;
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
        
        if(_isMaximized && _appSceneVC) {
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
    // V111: 标题栏在顶部时窗口不许拖进系统状态栏区，
    // 不然右上角功能钮被时间/电量挡住点不到。
    BOOL bottomBar = [NSUserDefaults.lcSharedDefaults boolForKey:@"LCMultitaskBottomWindowBar"];
    if (!bottomBar && self.view.window) {
        CGFloat minY = self.view.window.safeAreaInsets.top;
        if (self.view.frame.origin.y < minY) {
            CGRect frame = self.view.frame;
            frame.origin.y = minY;
            self.view.frame = frame;
        }
    }
    [self layoutTitleBar];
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
        BOOL hideWindowBar = !self.isExtensionWindow && MultitaskDockManager.shared.isCollapsed && self.isMaximized;
        CGFloat navBarHeight = hideWindowBar ? 0 : 38;
        self.navigationBar.alpha = hideWindowBar ? 0 : 1;
        self.navigationBar.hidden = hideWindowBar;
        
        // Update safe area insets
        if(self.isMaximized && self.appSceneVC) {
            self.appSceneVC.shouldSkipDebounceOnce = YES;
            __weak typeof(self) weakSelf = self;
            [self.appSceneVC updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
                [weakSelf updateMaximizedFrameWithSettings:settings];
            }];
        }
        
        [NSLayoutConstraint deactivateConstraints:self.activatedVerticalConstraints];
        UIView *hostedView = [self hostedVC].view;
        if (!hostedView) return;
        if(bottomWindowBar) {
            self.activatedVerticalConstraints = @[
                [hostedView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
                [hostedView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-navBarHeight],
                [self.navigationBar.heightAnchor constraintEqualToConstant:navBarHeight]
            ];
        } else {
            self.activatedVerticalConstraints = @[
                [hostedView.topAnchor constraintEqualToAnchor:self.view.topAnchor constant:navBarHeight],
                [hostedView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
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
    self.originalFrame = CGRectMake(self.view.frame.origin.x / maxFrame.size.width, self.view.frame.origin.y / maxFrame.size.height, self.view.frame.size.width, self.view.frame.size.height);
}

@end
