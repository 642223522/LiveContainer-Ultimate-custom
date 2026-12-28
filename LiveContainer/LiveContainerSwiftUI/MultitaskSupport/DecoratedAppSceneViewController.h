#import "FoundationPrivate.h"
#import "AppSceneViewController.h"

API_AVAILABLE(ios(16.0))
@interface DecoratedAppSceneViewController : UIViewController<AppSceneViewControllerDelegate>
@property(nonatomic) AppSceneViewController* appSceneVC;
@property(nonatomic) UIStackView *view;
// Custom v16: Gnoix-style integrated title bar (plain UIView, 38pt,
// attached to the window top edge — no UINavigationBar floating layer).
@property(nonatomic) UIView *navigationBar;
@property(nonatomic) UIView *resizeHandle;
@property(nonatomic) UIView* contentView;

@property(nonatomic) BOOL isMaximized;
@property(nonatomic) CGFloat scaleRatio;
// Custom V73: extension-plugin windows reuse this exact guest
// window (same chrome, drag/resize/minimize/maximize/close and
// the same MultitaskDockManager dock) with an in-process content
// VC hosted where the guest scene VC normally sits. appSceneVC
// stays nil for those; guest-only actions (PiP/native/scale/
// restart/PID) are not offered.
@property(nonatomic) UIViewController* contentVC;
@property(nonatomic, copy) void (^onCloseHandler)(void);
- (instancetype)initWindowName:(NSString*)windowName iconSystemName:(NSString*)iconSystemName extensionID:(NSString*)extensionID rootVC:(UIViewController*)rootVC contentVC:(UIViewController*)contentVC;
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC;
// Custom v15: wrap an already-running guest scene VC (live native→virtual
// rehost, no restart).
- (instancetype)initWindowName:(NSString*)windowName bundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID rootVC:(UIViewController*)rootVC existingSceneVC:(AppSceneViewController*)existingSceneVC;
// Custom v15: native adoption never happened — put the guest back.
- (void)reattachGuestAfterFailedNativeMigration;
- (void)minimizeWindow;
- (void)minimizeWindowPiP;
- (void)unminimizeWindowPiP;
- (void)updateVerticalConstraints;
@property(nonatomic, copy) void (^pidAvailableHandler)(NSNumber *pid, NSError *error);
@end

