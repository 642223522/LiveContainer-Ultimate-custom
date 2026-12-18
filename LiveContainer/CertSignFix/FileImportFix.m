// FileImportFix.dylib — our own implementation (Custom v34).
//
// Problem: in sideloaded / re-signed apps the document picker
// often does nothing when tapped — the picker is presented from
// a view controller that is not in a window (or is mid-dismissal),
// so UIKit silently drops the presentation.
//
// Fix: when a UIDocumentPickerViewController is about to be
// presented from a presenter without a window, present it from
// the key window's root view controller instead; also force a
// full-screen modal style so it cannot be swallowed by sheet
// presentation quirks in resigned apps.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static IMP originalPresentIMP = NULL;

static UIViewController *LCKeyRootViewController(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow && window.rootViewController) {
                UIViewController *top = window.rootViewController;
                while (top.presentedViewController) {
                    top = top.presentedViewController;
                }
                return top;
            }
        }
    }
    return nil;
}

static void LCPresentViewController(id self, SEL _cmd,
                                    UIViewController *viewController,
                                    BOOL animated,
                                    void (^completion)(void)) {
    if ([viewController isKindOfClass:[UIDocumentPickerViewController class]]) {
        viewController.modalPresentationStyle = UIModalPresentationFullScreen;
        UIViewController *presenter = (UIViewController *)self;
        if (presenter.view.window == nil || presenter.isBeingDismissed) {
            UIViewController *root = LCKeyRootViewController();
            if (root && root != presenter) {
                ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))originalPresentIMP)(
                    root, _cmd, viewController, animated, completion);
                return;
            }
        }
    }
    ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))originalPresentIMP)(
        self, _cmd, viewController, animated, completion);
}

__attribute__((constructor))
static void LCFileImportFixInit(void) {
    Class cls = [UIViewController class];
    SEL sel = @selector(presentViewController:animated:completion:);
    Method method = class_getInstanceMethod(cls, sel);
    if (method) {
        originalPresentIMP = method_getImplementation(method);
        method_setImplementation(method, (IMP)LCPresentViewController);
    }
}
