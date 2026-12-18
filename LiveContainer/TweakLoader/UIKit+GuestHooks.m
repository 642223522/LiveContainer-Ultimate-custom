@import UIKit;
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "../LiveContainer/utils.h"
#import <LocalAuthentication/LocalAuthentication.h>
#import <stdarg.h>
#import <unistd.h>
#import "Localization.h"

@interface NSObject (LCBuiltInStikJITSupport)
+ (NSString *)spawnStikJITWithHostURLScheme:(NSString *)lcAppUrlScheme
                                    docPath:(NSString *)docPath
                                     script:(NSString *)script
                                forceScript:(BOOL)forceScript
                                  targetPID:(pid_t)targetPID;
+ (NSString *)autoStikDebugScriptForAppName:(NSString *)appName;
+ (NSDictionary *)inspectHostEntitlementsAndMemory;
+ (NSDictionary *)inspectHostEntitlementsAndMemoryFast;
+ (BOOL)hasActiveInteractiveJITForPID:(pid_t)pid;
+ (BOOL)isTXMDevice;
@end

UIInterfaceOrientation LCOrientationLock = UIInterfaceOrientationUnknown;
NSMutableArray<NSString*>* LCSupportedUrlSchemes = nil;
BOOL launchURLProcessed = NO;

static BOOL gFixWindowSceneBlackScreen = NO;
static BOOL gLegacyWindowHooksInstalled = NO;
static BOOL gWindowSceneFixObserversInstalled = NO;
static NSHashTable<UIWindow *> *gTrackedGuestWindows = nil;
static BOOL gDiagLogInitialized = NO;
static NSUInteger gDiagDumpCount = 0;

@interface UIWindow (LCHookDeclarations)
- (void)hook_makeKeyAndVisible;
- (void)hook_makeKeyWindow;
- (void)hook_setHidden:(BOOL)hidden;
- (void)hook_setRootViewController:(UIViewController *)rootViewController;
- (void)updateWindowScene;
@end

@interface UIApplication (LiveContainerHookDeclarations)
- (BOOL)hook_canOpenURL:(NSURL *)url;
- (BOOL)hook_openURL:(NSURL *)url;
- (void)hook_openURL:(NSURL *)url options:(NSDictionary<NSString *,id> *)options completionHandler:(void (^)(_Bool))completion;
- (void)hook_openURL:(NSURL *)url withCompletionHandler:(void (^)(BOOL))completion;
- (void)hook__openURL:(NSURL *)url originatingView:(id)view completionHandler:(void (^)(BOOL))completion;
@end

@interface LCLSWorkspaceHookShim : NSObject
- (BOOL)hook_ls_openURL:(NSURL *)url withOptions:(NSDictionary *)options;
- (BOOL)hook_ls_openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options;
- (void)hook_ls_openURL:(NSURL *)url configuration:(id)config completionHandler:(void (^)(NSDictionary *result, NSError *error))completion;
- (BOOL)hook_ls_isApplicationAvailableToOpenURL:(NSURL *)url error:(NSError **)error;
- (BOOL)hook_ls_applicationIsInstalled:(NSString *)bundleID;
- (NSArray *)hook_ls_applicationsAvailableForOpeningURL:(NSURL *)url;
- (BOOL)hook_ls_openApplicationWithBundleID:(NSString *)bundleID;
@end

@interface LCUIWindowSceneHookShim : NSObject
- (void)hook_ws_openURL:(NSURL *)url options:(UISceneOpenExternalURLOptions *)options completionHandler:(void (^)(BOOL success))completion;
@end

static void LCSafeSwizzleMethod(Class targetCls, SEL origSel, Class srcCls, SEL hookSel) {
    if (!targetCls || !srcCls) return;
    Method origM = class_getInstanceMethod(targetCls, origSel);
    Method hookM = class_getInstanceMethod(srcCls, hookSel);
    if (!origM || !hookM) return;
    class_addMethod(targetCls, origSel, method_getImplementation(origM), method_getTypeEncoding(origM));
    class_addMethod(targetCls, hookSel, method_getImplementation(hookM), method_getTypeEncoding(hookM));
    Method targetOrig = class_getInstanceMethod(targetCls, origSel);
    Method targetHook = class_getInstanceMethod(targetCls, hookSel);
    if (targetOrig && targetHook && targetOrig != targetHook) {
        method_exchangeImplementations(targetOrig, targetHook);
    }
}

static BOOL LCHandleBuiltInStikDebugOpenURL(NSURL *url, void (^completion)(BOOL success));
static BOOL LCShouldInterceptBuiltInStikDebugURL(NSURL *url, UIApplication *appForFallbackCheck);
static void LCInstallStikDebugReturnButtonHook(void);

static void LCWindowFixLog(NSString *format, ...) {
    if (!gFixWindowSceneBlackScreen) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    static NSObject *logLock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logLock = [NSObject new];
    });

    @synchronized (logLock) {
        const char *home = getenv("HOME");
        if (!home || !home[0]) return;
        NSString *docsDir = [[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents"];
        [[NSFileManager defaultManager] createDirectoryAtPath:docsDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *logPath = [docsDir stringByAppendingPathComponent:@"lc_window_fix.log"];

        NSString *line = [NSString stringWithFormat:@"[%.3f] %@\n", CFAbsoluteTimeGetCurrent(), msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return;

        if (!gDiagLogInitialized) {
            gDiagLogInitialized = YES;
            [data writeToFile:logPath atomically:YES];
            return;
        }

        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (!fh) {
            [data writeToFile:logPath atomically:YES];
            return;
        }
        unsigned long long size = 0;
        if ([fh seekToEndReturningOffset:&size error:nil] && size < 65536) {
            [fh writeData:data error:nil];
        }
        [fh closeAndReturnError:nil];
    }
}

static BOOL LCIsSystemInternalWindow(UIWindow *window) {
    if (!window) return YES;
    NSString *cls = NSStringFromClass(window.class);
    return [cls hasPrefix:@"UITextEffects"] ||
           [cls hasPrefix:@"UIRemoteKeyboard"] ||
           [cls hasPrefix:@"_UI"] ||
           [cls containsString:@"Keyboard"];
}

static void LCTrackGuestWindow(UIWindow *window) {
    if (!gFixWindowSceneBlackScreen || !window || LCIsSystemInternalWindow(window)) return;
    if (!gTrackedGuestWindows) {
        gTrackedGuestWindows = [NSHashTable weakObjectsHashTable];
    }
    if (![gTrackedGuestWindows containsObject:window]) {
        [gTrackedGuestWindows addObject:window];
    }
}

static UIWindowScene *LCPreferredWindowSceneForWindow(UIWindow *window, UIWindowScene *hintScene) {
    UIWindowScene *bestScene = nil;
    NSInteger bestScore = NSIntegerMin;

    NSMutableArray<UIWindowScene *> *candidates = [NSMutableArray array];
    if (hintScene && [hintScene isKindOfClass:UIWindowScene.class]) {
        [candidates addObject:hintScene];
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (![candidates containsObject:ws]) {
                [candidates addObject:ws];
            }
        }
    }

    for (UIWindowScene *ws in candidates) {
        NSInteger score = 0;
        switch (ws.activationState) {
            case UISceneActivationStateForegroundActive:
                score += 100;
                break;
            case UISceneActivationStateForegroundInactive:
                score += 60;
                break;
            case UISceneActivationStateBackground:
                score += 20;
                break;
            case UISceneActivationStateUnattached:
            default:
                score += 5;
                break;
        }
        if (window && window.screen && ws.screen == window.screen) {
            score += 25;
        }
        if (ws == hintScene) {
            score += 15;
        }
        if (score > bestScore) {
            bestScore = score;
            bestScene = ws;
        }
    }
    return bestScene;
}

static void LCRefreshLayerTreeForMetal(CALayer *layer, int depth, BOOL shouldFixEmptyBounds, NSMutableString *metalSummary) {
    if (!layer || depth > 16) return;
    Class metalLayerCls = NSClassFromString(@"CAMetalLayer");
    if (metalLayerCls && [layer isKindOfClass:metalLayerCls]) {
        if (shouldFixEmptyBounds && CGRectIsEmpty(layer.bounds) && layer.superlayer && !CGRectIsEmpty(layer.superlayer.bounds)) {
            layer.frame = layer.superlayer.bounds;
        }
        if (shouldFixEmptyBounds) {
            [layer setNeedsDisplay];
        }
        if (metalSummary) {
            CGSize drawableSize = CGSizeZero;
            @try {
                id val = [layer valueForKey:@"drawableSize"];
                if ([val isKindOfClass:NSValue.class]) {
                    drawableSize = [(NSValue *)val CGSizeValue];
                }
            } @catch (__unused NSException *e) {}
            [metalSummary appendFormat:@"    CAMetalLayer<%p> frame=%@ bounds=%@ drawable=%@ scale=%.1f hidden=%d opacity=%.2f\n",
             layer, NSStringFromCGRect(layer.frame), NSStringFromCGRect(layer.bounds),
             NSStringFromCGSize(drawableSize), layer.contentsScale, layer.hidden, layer.opacity];
        }
    }
    NSArray<CALayer *> *sublayers = [layer.sublayers copy];
    for (CALayer *sub in sublayers) {
        LCRefreshLayerTreeForMetal(sub, depth + 1, shouldFixEmptyBounds, metalSummary);
    }
}

static void LCRefreshWindowLayout(UIWindow *window, UIWindowScene *scene) {
    if (!window) return;
    CGRect targetBounds = scene ? scene.coordinateSpace.bounds : CGRectZero;
    if (!CGRectIsEmpty(targetBounds) && (CGRectIsEmpty(window.frame) || CGRectIsEmpty(window.bounds))) {
        window.frame = targetBounds;
    }
    [window setNeedsLayout];
    [window layoutIfNeeded];
    UIView *rootView = window.rootViewController.view;
    if (rootView) {
        if (CGRectIsEmpty(rootView.frame) && !CGRectIsEmpty(window.bounds)) {
            rootView.frame = window.bounds;
        }
        [rootView setNeedsLayout];
        [rootView layoutIfNeeded];
    }
    LCRefreshLayerTreeForMetal(window.layer, 0, YES, nil);
}

static void LCAttachWindowToSceneIfNeeded(UIWindow *window, UIWindowScene *hintScene, const char *reason, BOOL makeVisibleIfAttached) {
    if (!gFixWindowSceneBlackScreen || !window || LCIsSystemInternalWindow(window)) return;
    static BOOL sInAttach = NO;
    if (sInAttach) return;
    sInAttach = YES;

    if (!window.windowScene) {
        UIWindowScene *targetScene = LCPreferredWindowSceneForWindow(window, hintScene);
        if (targetScene) {
            window.windowScene = targetScene;
            CGRect targetBounds = targetScene.coordinateSpace.bounds;
            if (!CGRectIsEmpty(targetBounds)) {
                window.frame = targetBounds;
            }
            LCWindowFixLog(@"attach(%s): window=%@<%p> -> scene=%@<%p> state=%ld bounds=%@",
                           reason, NSStringFromClass(window.class), window,
                           NSStringFromClass(targetScene.class), targetScene,
                           (long)targetScene.activationState, NSStringFromCGRect(targetBounds));
            LCRefreshWindowLayout(window, targetScene);
            if (makeVisibleIfAttached && !window.isKeyWindow) {
                [window hook_makeKeyAndVisible];
            }
        } else {
            LCWindowFixLog(@"defer(%s): window=%@<%p> has no connected UIWindowScene yet (connected=%lu)",
                           reason, NSStringFromClass(window.class), window,
                           (unsigned long)UIApplication.sharedApplication.connectedScenes.count);
        }
    } else if (makeVisibleIfAttached) {
        LCRefreshWindowLayout(window, window.windowScene);
    }

    sInAttach = NO;
}

static void LCReattachAllTrackedWindows(UIWindowScene *hintScene, const char *reason) {
    if (!gFixWindowSceneBlackScreen) return;
    void (^work)(void) = ^{
        NSMutableArray<UIWindow *> *windowsToCheck = [NSMutableArray array];
        if (gTrackedGuestWindows) {
            for (UIWindow *w in gTrackedGuestWindows.allObjects) {
                if (w && ![windowsToCheck containsObject:w]) {
                    [windowsToCheck addObject:w];
                }
            }
        }
        id<UIApplicationDelegate> appDelegate = UIApplication.sharedApplication.delegate;
        if (appDelegate && [appDelegate respondsToSelector:@selector(window)]) {
            UIWindow *dw = [appDelegate window];
            if (dw && !dw.hidden && ![windowsToCheck containsObject:dw]) {
                [windowsToCheck addObject:dw];
            }
        }
        for (UIWindow *w in windowsToCheck) {
            LCAttachWindowToSceneIfNeeded(w, hintScene, reason, YES);
        }
    };
    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

static void LCDumpWindowDiagnostics(const char *tag) {
    if (!gFixWindowSceneBlackScreen) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gDiagDumpCount >= 4) return;
        gDiagDumpCount++;
        id<UIApplicationDelegate> appDelegate = UIApplication.sharedApplication.delegate;
        BOOL respondsSceneCfg = appDelegate && [appDelegate respondsToSelector:@selector(application:configurationForConnectingSceneSession:options:)];
        UIWindow *delegateWindow = (appDelegate && [appDelegate respondsToSelector:@selector(window)]) ? [appDelegate window] : nil;

        NSMutableString *report = [NSMutableString stringWithFormat:
            @"=== SNAPSHOT(%s #%lu) delegate=%@ respondsSceneCfg=%d delegateWindow=%@<%p> isLiveProcess=%d connectedScenes=%lu ===\n",
            tag, (unsigned long)gDiagDumpCount,
            appDelegate ? NSStringFromClass(appDelegate.class) : @"nil",
            respondsSceneCfg,
            delegateWindow ? NSStringFromClass(delegateWindow.class) : @"nil",
            delegateWindow,
            NSUserDefaults.isLiveProcess,
            (unsigned long)UIApplication.sharedApplication.connectedScenes.count];

        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:UIWindowScene.class]) {
                UIWindowScene *ws = (UIWindowScene *)scene;
                [report appendFormat:@"  Scene %@<%p> state=%ld bounds=%@ screen=%@ windows=%lu\n",
                 NSStringFromClass(ws.class), ws, (long)ws.activationState,
                 NSStringFromCGRect(ws.coordinateSpace.bounds),
                 ws.screen ? NSStringFromCGRect(ws.screen.bounds) : @"nil",
                 (unsigned long)ws.windows.count];
                for (UIWindow *w in ws.windows) {
                    [report appendFormat:@"   Window %@<%p> frame=%@ hidden=%d alpha=%.2f level=%.0f key=%d rootVC=%@\n",
                     NSStringFromClass(w.class), w, NSStringFromCGRect(w.frame),
                     w.hidden, w.alpha, w.windowLevel, w.isKeyWindow,
                     w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"nil"];
                    LCRefreshLayerTreeForMetal(w.layer, 0, NO, report);
                }
            } else {
                [report appendFormat:@"  Scene %@<%p> state=%ld (non-UIWindowScene)\n",
                 NSStringFromClass(scene.class), scene, (long)scene.activationState];
            }
        }
        if (gTrackedGuestWindows.count > 0) {
            for (UIWindow *w in gTrackedGuestWindows.allObjects) {
                if (!w.windowScene) {
                    [report appendFormat:@"  DETACHED tracked window %@<%p> frame=%@ hidden=%d rootVC=%@\n",
                     NSStringFromClass(w.class), w, NSStringFromCGRect(w.frame),
                     w.hidden, w.rootViewController ? NSStringFromClass(w.rootViewController.class) : @"nil"];
                    LCRefreshLayerTreeForMetal(w.layer, 0, NO, report);
                }
            }
        }
        LCWindowFixLog(@"%@", report);
    });
}

static void LCInstallLegacyWindowSceneHooks(void) {
    if (gLegacyWindowHooksInstalled) return;
    gLegacyWindowHooksInstalled = YES;
    // Fix old apps black screen when UIApplicationSupportsMultipleScenes is YES
    swizzle(UIWindow.class, @selector(makeKeyAndVisible), @selector(hook_makeKeyAndVisible));
    swizzle(UIWindow.class, @selector(makeKeyWindow), @selector(hook_makeKeyWindow));
    swizzle(UIWindow.class, @selector(setHidden:), @selector(hook_setHidden:));
    if (gFixWindowSceneBlackScreen) {
        swizzle(UIWindow.class, @selector(setRootViewController:), @selector(hook_setRootViewController:));
    }
    // Fix apps that do not support UISceneDelegate getting 0 status bar frame
    swizzle(UIApplication.class, @selector(statusBarFrame), @selector(hook_statusBarFrame));
}

static void LCInstallWindowSceneFixObservers(void) {
    if (!gFixWindowSceneBlackScreen || gWindowSceneFixObserversInstalled) return;
    gWindowSceneFixObserversInstalled = YES;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:UISceneWillConnectNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        UIWindowScene *ws = [note.object isKindOfClass:UIWindowScene.class] ? (UIWindowScene *)note.object : nil;
        LCWindowFixLog(@"notif: UISceneWillConnect scene=%@<%p>", ws ? NSStringFromClass(ws.class) : @"nil", ws);
        LCReattachAllTrackedWindows(ws, "UISceneWillConnect");
        dispatch_async(dispatch_get_main_queue(), ^{
            LCReattachAllTrackedWindows(ws, "UISceneWillConnect.nextRunLoop");
        });
    }];
    [nc addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        UIWindowScene *ws = [note.object isKindOfClass:UIWindowScene.class] ? (UIWindowScene *)note.object : nil;
        LCWindowFixLog(@"notif: UISceneDidActivate scene=%@<%p>", ws ? NSStringFromClass(ws.class) : @"nil", ws);
        LCReattachAllTrackedWindows(ws, "UISceneDidActivate");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LCReattachAllTrackedWindows(ws, "UISceneDidActivate+1.5s");
            LCDumpWindowDiagnostics("DidActivate+1.5s");
        });
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) {
        LCReattachAllTrackedWindows(nil, "AppDidBecomeActive");
    }];
}

__attribute__((constructor))
static void UIKitGuestHooksInit() {
    if(!NSUserDefaults.lcGuestAppId) return;
    if (!NSUserDefaults.isSideStore && !NSUserDefaults.isStikDebug) {
        NSString *initInfo = [NSString stringWithFormat:@"%@ (mt=%d, pid=%d)",
                              NSUserDefaults.lcGuestAppId ?: @"guest",
                              NSUserDefaults.isLiveProcess ? 1 : 0,
                              getpid()];
        [NSUserDefaults.lcSharedDefaults setObject:initInfo forKey:@"LCGuestLastTweakLoaderInit"];
    }
    gFixWindowSceneBlackScreen = [NSUserDefaults.guestAppInfo[@"fixWindowSceneBlackScreen"] boolValue];
    swizzle(UIApplication.class, @selector(_applicationOpenURLAction:payload:origin:), @selector(hook__applicationOpenURLAction:payload:origin:));
    swizzle(UIApplication.class, @selector(_connectUISceneFromFBSScene:transitionContext:), @selector(hook__connectUISceneFromFBSScene:transitionContext:));
    swizzle(UIApplication.class, @selector(openURL:options:completionHandler:), @selector(hook_openURL:options:completionHandler:));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wundeclared-selector"
    if (class_getInstanceMethod(UIApplication.class, @selector(openURL:))) {
        swizzle(UIApplication.class, @selector(openURL:), @selector(hook_openURL:));
    }
    if (class_getInstanceMethod(UIApplication.class, @selector(openURL:withCompletionHandler:))) {
        swizzle(UIApplication.class, @selector(openURL:withCompletionHandler:), @selector(hook_openURL:withCompletionHandler:));
    }
    if (class_getInstanceMethod(UIApplication.class, @selector(_openURL:originatingView:completionHandler:))) {
        swizzle(UIApplication.class, @selector(_openURL:originatingView:completionHandler:), @selector(hook__openURL:originatingView:completionHandler:));
    }
#pragma clang diagnostic pop
    swizzle(UIApplication.class, @selector(canOpenURL:), @selector(hook_canOpenURL:));
    swizzle(UIApplication.class, @selector(setDelegate:), @selector(hook_setDelegate:));
    swizzle(UIScene.class, @selector(scene:didReceiveActions:fromTransitionContext:), @selector(hook_scene:didReceiveActions:fromTransitionContext:));
    swizzle(UIScene.class, @selector(openURL:options:completionHandler:), @selector(hook_openURL:options:completionHandler:));
    if (UIWindowScene.class) {
        Method sceneOpenM = class_getInstanceMethod(UIScene.class, @selector(openURL:options:completionHandler:));
        Method wsOpenM = class_getInstanceMethod(UIWindowScene.class, @selector(openURL:options:completionHandler:));
        if (wsOpenM && sceneOpenM && method_getImplementation(wsOpenM) != method_getImplementation(sceneOpenM)) {
            LCSafeSwizzleMethod(UIWindowScene.class, @selector(openURL:options:completionHandler:), LCUIWindowSceneHookShim.class, @selector(hook_ws_openURL:options:completionHandler:));
        }
    }
    Class wsClass = objc_lookUpClass("LSApplicationWorkspace");
    if (wsClass) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
        LCSafeSwizzleMethod(wsClass, @selector(openURL:withOptions:), LCLSWorkspaceHookShim.class, @selector(hook_ls_openURL:withOptions:));
        LCSafeSwizzleMethod(wsClass, @selector(openSensitiveURL:withOptions:), LCLSWorkspaceHookShim.class, @selector(hook_ls_openSensitiveURL:withOptions:));
        LCSafeSwizzleMethod(wsClass, @selector(openURL:configuration:completionHandler:), LCLSWorkspaceHookShim.class, @selector(hook_ls_openURL:configuration:completionHandler:));
        LCSafeSwizzleMethod(wsClass, @selector(isApplicationAvailableToOpenURL:error:), LCLSWorkspaceHookShim.class, @selector(hook_ls_isApplicationAvailableToOpenURL:error:));
        LCSafeSwizzleMethod(wsClass, @selector(applicationIsInstalled:), LCLSWorkspaceHookShim.class, @selector(hook_ls_applicationIsInstalled:));
        LCSafeSwizzleMethod(wsClass, @selector(applicationsAvailableForOpeningURL:), LCLSWorkspaceHookShim.class, @selector(hook_ls_applicationsAvailableForOpeningURL:));
        LCSafeSwizzleMethod(wsClass, @selector(openApplicationWithBundleID:), LCLSWorkspaceHookShim.class, @selector(hook_ls_openApplicationWithBundleID:));
#pragma clang diagnostic pop
    }
    if (gFixWindowSceneBlackScreen) {
        LCWindowFixLog(@"init: guestApp=%@ isLiveProcess=%d spoofSDK=0x%x classicMode=%d",
                       NSUserDefaults.lcGuestAppId,
                       NSUserDefaults.isLiveProcess,
                       [NSUserDefaults.guestAppInfo[@"spoofSDKVersion"] unsignedIntValue],
                       [NSUserDefaults.guestAppInfo[@"classicMode"] boolValue]);
        LCInstallLegacyWindowSceneHooks();
        LCInstallWindowSceneFixObservers();
    }
    if (NSUserDefaults.isStikDebug && !NSUserDefaults.isLiveProcess) {
        LCInstallStikDebugReturnButtonHook();
    }
    NSInteger LCOrientationLockDirection = [NSUserDefaults.guestAppInfo[@"LCOrientationLock"] integerValue];
    if(LCOrientationLockDirection != 0 && [UIDevice.currentDevice userInterfaceIdiom] == UIUserInterfaceIdiomPhone) {
        switch (LCOrientationLockDirection) {
            case 1:
                LCOrientationLock = UIInterfaceOrientationLandscapeRight;
                break;
            case 2:
                LCOrientationLock = UIInterfaceOrientationPortrait;
                break;
            default:
                break;
        }
        if(!NSUserDefaults.isLiveProcess && LCOrientationLock != UIInterfaceOrientationUnknown) {
//            swizzle(UIApplication.class, @selector(_handleDelegateCallbacksWithOptions:isSuspended:restoreState:), @selector(hook__handleDelegateCallbacksWithOptions:isSuspended:restoreState:));
            swizzle(FBSSceneParameters.class, @selector(initWithXPCDictionary:), @selector(hook_initWithXPCDictionary:));
            swizzle(UIViewController.class, @selector(__supportedInterfaceOrientations), @selector(hook___supportedInterfaceOrientations));
            swizzle(UIViewController.class, @selector(shouldAutorotateToInterfaceOrientation:), @selector(hook_shouldAutorotateToInterfaceOrientation:));
            swizzle(UIWindow.class, @selector(setAutorotates:forceUpdateInterfaceOrientation:), @selector(hook_setAutorotates:forceUpdateInterfaceOrientation:));
        }

    }
}

NSString* findDefaultContainerWithBundleId(NSString* bundleId) {
    // find app's default container
    NSString *appGroupPath = [NSUserDefaults lcAppGroupPath];
    NSString* appGroupFolder = [appGroupPath stringByAppendingPathComponent:@"LiveContainer"];
    
    NSString* bundleInfoPath = [NSString stringWithFormat:@"%@/Applications/%@/LCAppInfo.plist", appGroupFolder, bundleId];
    NSDictionary* infoDict = [NSDictionary dictionaryWithContentsOfFile:bundleInfoPath];
    if(!infoDict) {
        NSString* lcDocFolder = [[NSString stringWithUTF8String:getenv("LC_HOME_PATH")] stringByAppendingPathComponent:@"Documents"];
        
        bundleInfoPath = [NSString stringWithFormat:@"%@/Applications/%@/LCAppInfo.plist", lcDocFolder, bundleId];
        infoDict = [NSDictionary dictionaryWithContentsOfFile:bundleInfoPath];
    }
    
    return infoDict[@"LCDataUUID"];
}

void forEachInstalledNotCurrentLC(BOOL isFree, void (^block)(NSString* scheme, BOOL* isBreak)) {
    for(NSString* scheme in [NSClassFromString(@"LCSharedUtils") lcUrlSchemes]) {
        if([scheme isEqualToString:NSUserDefaults.lcAppUrlScheme]) {
            continue;
        }
        BOOL isInstalled = [UIApplication.sharedApplication canOpenURL:[NSURL URLWithString: [NSString stringWithFormat: @"%@://", scheme]]];
        if(!isInstalled) {
            continue;
        }
        BOOL isBreak = false;
        if(isFree && [NSClassFromString(@"LCSharedUtils") isLCSchemeInUse:scheme]) {
            continue;
        }
        block(scheme, &isBreak);
        if(isBreak) {
            return;
        }
    }
}

void LCShowSwitchAppConfirmation(NSURL *url, NSString* bundleId, bool isSharedApp) {
    NSURLComponents* newUrlComp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    
    // check if there's any free LiveContainer to run the app
    if(isSharedApp) {
        __block BOOL anotherLCLaunched = false;
        forEachInstalledNotCurrentLC(YES, ^(NSString * scheme, BOOL* isBreak) {
            newUrlComp.scheme = scheme;
            [UIApplication.sharedApplication openURL:newUrlComp.URL options:@{} completionHandler:nil];
            *isBreak = YES;
            anotherLCLaunched = YES;
            return;
        });
        if(anotherLCLaunched) {
            return;
        }
    }
    
    // if LCSwitchAppWithoutAsking is enabled we directly open the app in current lc
    if ([NSUserDefaults.lcUserDefaults boolForKey:@"LCSwitchAppWithoutAsking"]) {
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithURL:url];
        return;
    }

    NSString *message = [@"lc.guestTweak.appSwitchTip %@" localizeWithFormat:bundleId];
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        [NSUserDefaults.lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithURL:url];
        window.windowScene = nil;
    }];
    [alert addAction:okAction];
    
    if(isSharedApp) {
        forEachInstalledNotCurrentLC(NO, ^(NSString * scheme, BOOL* isBreak) {
            UIAlertAction* openlcAction = [UIAlertAction actionWithTitle:[@"lc.guestTweak.openInLc %@" localizeWithFormat:scheme] style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
                newUrlComp.scheme = scheme;
                [UIApplication.sharedApplication openURL:newUrlComp.URL options:@{} completionHandler:nil];
                window.windowScene = nil;
            }];
            [alert addAction:openlcAction];
        });
    }
    
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"lc.common.cancel".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIApplication.sharedApplication.windows.lastObject.windowLevel + 1;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void LCShowAlert(NSString* message) {
    UIWindowScene *activeScene = LCPreferredWindowSceneForWindow(nil, nil);
    UIWindow *window = activeScene
        ? [[UIWindow alloc] initWithWindowScene:activeScene]
        : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        window.hidden = YES;
        window.windowScene = nil;
    }];
    [alert addAction:okAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIWindowLevelAlert + 10;
    if (!window.windowScene) {
        window.windowScene = activeScene ?: (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    }
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void LCShowAppNotFoundAlert(NSString* bundleId) {
    LCShowAlert([@"lc.guestTweak.error.bundleNotFound %@" localizeWithFormat: bundleId]);
}

void openUniversalLink(NSString* decodedUrl) {
    NSURL* urlToOpen = [NSURL URLWithString: decodedUrl];
    if(![urlToOpen.scheme isEqualToString:@"https"] && ![urlToOpen.scheme isEqualToString:@"http"]) {
        NSData *data = [decodedUrl dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        
        NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", NSUserDefaults.lcAppUrlScheme, encodedUrl];
        NSURL* url = [NSURL URLWithString: finalUrl];
        
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        return;
    }
    
    UIActivityContinuationManager* uacm = [[UIApplication sharedApplication] _getActivityContinuationManager];
    NSUserActivity* activity = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
    activity.webpageURL = urlToOpen;
    NSDictionary* dict = @{
        @"UIApplicationLaunchOptionsUserActivityKey": activity,
        @"UICanvasConnectionOptionsUserActivityKey": activity,
        @"UIApplicationLaunchOptionsUserActivityIdentifierKey": NSUUID.UUID.UUIDString,
        @"UINSUserActivitySourceApplicationKey": @"com.apple.mobilesafari",
        @"UIApplicationLaunchOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb,
        @"_UISceneConnectionOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb,
        @"_UISceneConnectionOptionsUserActivityKey": activity,
        @"UICanvasConnectionOptionsUserActivityTypeKey": NSUserActivityTypeBrowsingWeb
    };
    
    [uacm handleActivityContinuation:dict isSuspended:nil];
}

void LCOpenWebPage(NSString* webPageUrlString, NSString* originalUrl) {
    if ([NSUserDefaults.lcUserDefaults boolForKey:@"LCOpenWebPageWithoutAsking"]) {
        openUniversalLink(webPageUrlString);
        return;
    }
    
    NSURLComponents* newUrlComp = [NSURLComponents componentsWithString:originalUrl];
    __block BOOL anotherLCLaunched = false;
    forEachInstalledNotCurrentLC(YES, ^(NSString * scheme, BOOL* isBreak) {
        newUrlComp.scheme = scheme;
        [UIApplication.sharedApplication openURL:newUrlComp.URL options:@{} completionHandler:nil];
        *isBreak = YES;
        anotherLCLaunched = YES;
        return;
    });
    if(anotherLCLaunched) {
        return;
    }
    
    NSString *message = @"lc.guestTweak.openWebPageTip".loc;
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        [NSClassFromString(@"LCSharedUtils") setWebPageUrlForNextLaunch:webPageUrlString];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithClassicMode:0];
    }];
    [alert addAction:okAction];
    UIAlertAction* openNowAction = [UIAlertAction actionWithTitle:@"lc.guestTweak.openInCurrentApp".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        openUniversalLink(webPageUrlString);
        window.windowScene = nil;
    }];

    forEachInstalledNotCurrentLC(NO, ^(NSString * scheme, BOOL* isBreak) {
        UIAlertAction* openlc2Action = [UIAlertAction actionWithTitle:[@"lc.guestTweak.openInLc %@" localizeWithFormat:scheme] style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
            newUrlComp.scheme = scheme;
            [UIApplication.sharedApplication openURL:newUrlComp.URL options:@{} completionHandler:nil];
            window.windowScene = nil;
        }];
        [alert addAction:openlc2Action];
    });
    
    [alert addAction:openNowAction];
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"lc.common.cancel".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIApplication.sharedApplication.windows.lastObject.windowLevel + 1;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    

}

void LCOpenSideStoreURL(NSURL* sidestoreUrl) {
    if ([NSUserDefaults.lcUserDefaults boolForKey:@"LCSwitchAppWithoutAsking"]) {
        [NSUserDefaults.lcUserDefaults setObject:sidestoreUrl.absoluteString forKey:@"launchAppUrlScheme"];
        [NSUserDefaults.lcUserDefaults setObject:@"builtinSideStore" forKey:@"selected"];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithClassicMode:0];
    }
    NSString *message = [@"lc.guestTweak.appSwitchTip %@" localizeWithFormat:@"SideStore"];
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        [NSUserDefaults.lcUserDefaults setObject:sidestoreUrl.absoluteString forKey:@"launchAppUrlScheme"];
        [NSUserDefaults.lcUserDefaults setObject:@"builtinSideStore" forKey:@"selected"];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithClassicMode:0];
    }];
    [alert addAction:okAction];
    
    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"lc.common.cancel".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIApplication.sharedApplication.windows.lastObject.windowLevel + 1;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
}

void LCOpenBuiltInStikDebugURL(NSURL* stikUrl) {
    if ([NSUserDefaults.lcUserDefaults boolForKey:@"LCSwitchAppWithoutAsking"]) {
        [NSUserDefaults.lcUserDefaults setObject:stikUrl.absoluteString forKey:@"launchAppUrlScheme"];
        [NSUserDefaults.lcUserDefaults setObject:@"builtinStikDebug" forKey:@"selected"];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithClassicMode:0];
        return;
    }
    NSString *message = [@"lc.guestTweak.appSwitchTip %@" localizeWithFormat:@"StikDebug"];
    UIWindow *window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"LiveContainer" message:message preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction* okAction = [UIAlertAction actionWithTitle:@"lc.common.ok".loc style:UIAlertActionStyleDefault handler:^(UIAlertAction * action) {
        [NSUserDefaults.lcUserDefaults setObject:stikUrl.absoluteString forKey:@"launchAppUrlScheme"];
        [NSUserDefaults.lcUserDefaults setObject:@"builtinStikDebug" forKey:@"selected"];
        [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithClassicMode:0];
    }];
    [alert addAction:okAction];

    UIAlertAction* cancelAction = [UIAlertAction actionWithTitle:@"lc.common.cancel".loc style:UIAlertActionStyleCancel handler:^(UIAlertAction * action) {
        window.windowScene = nil;
    }];
    [alert addAction:cancelAction];
    window.rootViewController = [UIViewController new];
    window.windowLevel = UIApplication.sharedApplication.windows.lastObject.windowLevel + 1;
    window.windowScene = (id)UIApplication.sharedApplication.connectedScenes.anyObject;
    [window makeKeyAndVisible];
    [window.rootViewController presentViewController:alert animated:YES completion:nil];
    objc_setAssociatedObject(alert, @"window", window, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void authenticateUser(void (^completion)(BOOL success, NSError *error)) {
    LAContext *context = [[LAContext alloc] init];
    NSError *error = nil;

    if ([context canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication error:&error]) {
        NSString *reason = @"lc.utils.requireAuthentication".loc;

        // Evaluate the policy for both biometric and passcode authentication
        [context evaluatePolicy:LAPolicyDeviceOwnerAuthentication
                localizedReason:reason
                          reply:^(BOOL success, NSError * _Nullable evaluationError) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (success) {
                    completion(YES, nil);
                } else {
                    completion(NO, evaluationError);
                }
            });
        }];
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            if([error code] == LAErrorPasscodeNotSet) {
                completion(YES, nil);
            } else {
                completion(NO, error);
            }
        });
    }
}

void handleLiveContainerLaunch(NSString* bundleName, NSString* containerFolderName, NSURL* url) {
    // check if there are other LCs is running this app
        NSString* runningLC = [NSClassFromString(@"LCSharedUtils") getContainerUsingLCSchemeWithFolderName:containerFolderName];
        // the app is running in an lc, that lc is not me, also is not my avatar
        if(runningLC) {
            if([runningLC hasSuffix:@"liveprocess"]) {
                runningLC = runningLC.stringByDeletingPathExtension;
            }
            NSString* urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, bundleName, containerFolderName];
            [UIApplication.sharedApplication openURL:[NSURL URLWithString:urlStr] options:@{} completionHandler:nil];
            return;
        }
        
        bool isSharedApp = false;
        NSBundle* bundle = [NSClassFromString(@"LCSharedUtils") findBundleWithBundleId: bundleName isSharedAppOut:&isSharedApp];
        NSDictionary* lcAppInfo;
        if(bundle) {
            lcAppInfo = [NSDictionary dictionaryWithContentsOfURL:[bundle URLForResource:@"LCAppInfo" withExtension:@"plist"]];
        }
        
        if(!bundle || ([lcAppInfo[@"isHidden"] boolValue] && [NSUserDefaults.lcSharedDefaults boolForKey:@"LCStrictHiding"])) {
            LCShowAppNotFoundAlert(bundleName);
        } else if ([lcAppInfo[@"isLocked"] boolValue]) {
            // need authentication
            authenticateUser(^(BOOL success, NSError *error) {
                if (success) {
                    LCShowSwitchAppConfirmation(url, bundleName, isSharedApp);
                } else {
                    if ([error.domain isEqualToString:LAErrorDomain]) {
                        if (error.code != LAErrorUserCancel) {
                            NSLog(@"[LC] Authentication Error: %@", error.localizedDescription);
                        }
                    } else {
                        NSLog(@"[LC] Authentication Error: %@", error.localizedDescription);
                    }
                }
            });
        } else {
            LCShowSwitchAppConfirmation(url, bundleName, isSharedApp);
        }
    
}

BOOL shouldRedirectOpenURLToHost(NSURL* url) {
    NSUserDefaults *ud = NSUserDefaults.lcSharedDefaults;
    return NSUserDefaults.isLiveProcess &&
    [ud boolForKey:@"LCRedirectURLToHost"] &&
    [[ud arrayForKey:@"LCGuestURLSchemes"] containsObject:url.scheme];
}
BOOL canAppOpenItself(NSURL* url) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
        NSArray *urlTypes = [infoDictionary objectForKey:@"CFBundleURLTypes"];
        LCSupportedUrlSchemes = [[NSMutableArray alloc] init];
        for (NSDictionary *urlType in urlTypes) {
            NSArray *schemes = [urlType objectForKey:@"CFBundleURLSchemes"];
            for(NSString* scheme in schemes) {
                [LCSupportedUrlSchemes addObject:[scheme lowercaseString]];
            }
        }
    });
    return [LCSupportedUrlSchemes containsObject:[url.scheme lowercaseString]];
}

typedef NS_ENUM(NSInteger, LCControlAppURLHandling) {
    LCControlAppURLHandlingPassThrough,
    LCControlAppURLHandlingReplaceURL,
    LCControlAppURLHandlingStop,
};

static NSString* LCDecodedURLStringFromControlURL(NSURL *url) {
    NSURLComponents* lcUrl = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString* realUrlEncoded = nil;
    for(NSURLQueryItem *queryItem in lcUrl.queryItems) {
        if([queryItem.name isEqualToString:@"url"]) {
            realUrlEncoded = queryItem.value;
            break;
        }
    }
    if(!realUrlEncoded) {
        realUrlEncoded = lcUrl.queryItems.firstObject.value;
    }
    if(!realUrlEncoded) {
        return nil;
    }
    NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:realUrlEncoded options:0];
    if(!decodedData) {
        return nil;
    }
    return [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
}

static void resolveLaunchExtensionFileBookmark(void) {
    NSData* bookmarkData = [NSUserDefaults.lcSharedDefaults dataForKey:@"LCLaunchExtensionFileBookmark"];
    if(!bookmarkData) {
        return;
    }
    BOOL isStale = NO;
    NSError* error = nil;
    NSURL* resolvedURL = [NSURL URLByResolvingBookmarkData:bookmarkData
                                                   options:(1UL << 10)
                                             relativeToURL:nil
                                       bookmarkDataIsStale:&isStale
                                                     error:&error];
    if(!resolvedURL) {
        NSLog(@"[LC] Failed to resolve shared file bookmark: %@", error.localizedDescription);
    }
    [NSUserDefaults.lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionFileBookmark"];
    
}

static LCControlAppURLHandling LCHandleControlAppURL(NSURL *url, NSString** modifiedURLStr) {
    if(!url || url.isFileURL) {
        return LCControlAppURLHandlingPassThrough;
    }

    // pass through sidestore / stikdebug urls
    if((NSUserDefaults.isSideStore || NSUserDefaults.isStikDebug) && ![url.scheme isEqualToString:@"livecontainer"]) {
        return LCControlAppURLHandlingPassThrough;
    }

    if([url.scheme isEqualToString:@"sidestore"]) {
        LCOpenSideStoreURL(url);
        return LCControlAppURLHandlingStop;
    }

    NSString *incomingScheme = url.scheme.lowercaseString ?: @"";
    if(([incomingScheme isEqualToString:@"stikdebug"] || [incomingScheme isEqualToString:@"stikjit"]) && NSUserDefaults.stikDebugExist) {
        LCOpenBuiltInStikDebugURL(url);
        return LCControlAppURLHandlingStop;
    }

    NSString *lcScheme = NSUserDefaults.lcAppUrlScheme;
    // pass through any url that should not be handled by current lc
    if(![url.scheme isEqualToString:lcScheme]) {
        return LCControlAppURLHandlingPassThrough;
    }
    NSString* urlHost = url.host;
    
    if([urlHost isEqualToString:@"livecontainer-relaunch"]) {
        return LCControlAppURLHandlingStop;
    }
    
    if([urlHost isEqualToString:@"livecontainer-launch"]) {
        // If it's not current app, then switch, otherwise check if we need to open the url
        NSString* bundleName = nil;
        NSString* openUrl = nil;
        NSString* containerFolderName = nil;
        NSURLComponents* components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem* queryItem in components.queryItems) {
            if ([queryItem.name isEqualToString:@"bundle-name"]) {
                bundleName = queryItem.value;
            } else if ([queryItem.name isEqualToString:@"open-url"]) {
                NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:queryItem.value options:0];
                openUrl = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
            } else if ([queryItem.name isEqualToString:@"container-folder-name"]) {
                containerFolderName = queryItem.value;
            }
        }
        
        // launch to LiveContainerUI
        if([bundleName isEqualToString:@"ui"]) {
            LCShowSwitchAppConfirmation(url, @"LiveContainer", false);
            return LCControlAppURLHandlingStop;
        }
        
        NSString* containerId = [NSString stringWithUTF8String:getenv("HOME")].lastPathComponent;
        if(!containerFolderName) {
            containerFolderName = findDefaultContainerWithBundleId(bundleName);
        }
        // current bundlename and container folder name matches OR sidestore is running and we are launching builtinSideStore
        if (([bundleName isEqualToString:NSBundle.mainBundle.bundlePath.lastPathComponent] && [containerId isEqualToString:containerFolderName]) ||
            (NSUserDefaults.isSideStore && [bundleName isEqualToString:@"builtinSideStore"])) {
            if(openUrl) {
                if([openUrl hasPrefix:@"file:"]) {
                    resolveLaunchExtensionFileBookmark();
                    *modifiedURLStr = openUrl;
                    return LCControlAppURLHandlingReplaceURL;
                } else {
                    openUniversalLink(openUrl);
                }
            }
        } else {
            if([bundleName isEqualToString:@"builtinSideStore"]) {
                LCShowSwitchAppConfirmation(url, @"SideStore", NO);
                return LCControlAppURLHandlingStop;
            }
            handleLiveContainerLaunch(bundleName, containerFolderName, url);
        }
        
        return LCControlAppURLHandlingStop;
    }

    if([urlHost isEqualToString:@"open-web-page"]) {
        NSString *decodedUrl = LCDecodedURLStringFromControlURL(url);
        if(decodedUrl) {
            LCOpenWebPage(decodedUrl, url.absoluteString);
        }
        return LCControlAppURLHandlingStop;
    }

    if([urlHost isEqualToString:@"open-url"]) {
        NSString *decodedUrl = LCDecodedURLStringFromControlURL(url);
        if(!decodedUrl) {
            return LCControlAppURLHandlingStop;
        }
        // it's a Universal link, let's call -[UIActivityContinuationManager handleActivityContinuation:isSuspended:]
        if([decodedUrl hasPrefix:@"https"]) {
            openUniversalLink(decodedUrl);
            return LCControlAppURLHandlingStop;
        }
        *modifiedURLStr = decodedUrl;
        return LCControlAppURLHandlingReplaceURL;
    }

    if([urlHost isEqualToString:@"install"]) {
        LCShowAlert(@"lc.guestTweak.restartToInstall".loc);
        return LCControlAppURLHandlingStop;
    }

    return LCControlAppURLHandlingStop;
}

@interface LCMultitaskJITReplyObserver : NSObject
@property (nonatomic, copy) void (^onReply)(void);
@property (nonatomic, assign) CFNotificationName darwinName;
@end

@implementation LCMultitaskJITReplyObserver
- (void)dealloc {
    if (_darwinName) {
        CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self, _darwinName, NULL);
        CFRelease(_darwinName);
        _darwinName = NULL;
    }
}
@end

static void LCMultitaskJITReplyCallback(CFNotificationCenterRef center,
                                        void *observer,
                                        CFNotificationName name,
                                        const void *object,
                                        CFDictionaryRef userInfo) {
    (void)center; (void)name; (void)object; (void)userInfo;
    LCMultitaskJITReplyObserver *obs = (__bridge LCMultitaskJITReplyObserver *)observer;
    if (obs.onReply) {
        obs.onReply();
    }
}

// Handler for AppDelegate
@implementation UIApplication(LiveContainerHook)
- (void)hook__applicationOpenURLAction:(id)action payload:(NSDictionary *)payload origin:(id)origin {
    NSURL *url = [NSURL URLWithString:payload[UIApplicationLaunchOptionsURLKey]];
    NSString* replacementURLString = nil;
    LCControlAppURLHandling decision = LCHandleControlAppURL(url, &replacementURLString);
    if(decision == LCControlAppURLHandlingStop) {
        return;
    }
    if(decision == LCControlAppURLHandlingReplaceURL) {
        NSMutableDictionary* newPayload = [payload mutableCopy];
        newPayload[UIApplicationLaunchOptionsURLKey] = replacementURLString;
        [self hook__applicationOpenURLAction:action payload:newPayload origin:origin];
        return;
    }
    [self hook__applicationOpenURLAction:action payload:payload origin:origin];
}

- (void)hook__connectUISceneFromFBSScene:(id)scene transitionContext:(UIApplicationSceneTransitionContext*)context {
#if !TARGET_OS_MACCATALYST
    NSString* decodedUrlStr = launchURLProcessed ? nil : NSUserDefaults.lcLaunchURL;
    launchURLProcessed = YES;
    NSString* urlStr;
        
    if(!decodedUrlStr && context.payload && (urlStr = context.payload[UIApplicationLaunchOptionsURLKey])) {
        do {
            if([urlStr hasPrefix:[NSString stringWithFormat: @"%@://open-url", NSUserDefaults.lcAppUrlScheme]]) {
                NSURLComponents* lcUrl = [NSURLComponents componentsWithString:urlStr];
                NSString* realUrlEncoded = lcUrl.queryItems[0].value;
                if(!realUrlEncoded) break;
                // Convert the base64 encoded url into String
                NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:realUrlEncoded options:0];
                decodedUrlStr = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
            } else if([urlStr hasPrefix:NSUserDefaults.lcAppUrlScheme]) {
                context.payload = nil;
                context.actions = nil;
            }
        } while (0);
    }
    
    do {
        if(!decodedUrlStr) break;
        NSURL* decodedUrl = [NSURL URLWithString:decodedUrlStr];
        if(decodedUrl.isFileURL) {
            resolveLaunchExtensionFileBookmark();
        }
        
        NSMutableDictionary* newDict = [context.payload mutableCopy];
        if(!newDict) newDict = [NSMutableDictionary new];
        newDict[UIApplicationLaunchOptionsURLKey] = decodedUrlStr;
        context.payload = newDict;
        
        
        UIOpenURLAction *urlAction = nil;
        for (id obj in context.actions.allObjects) {
            if ([obj isKindOfClass:UIOpenURLAction.class]) {
                urlAction = obj;
                break;
            }
        }
        
        NSMutableSet *newActions = context.actions.mutableCopy;
        if(newActions && urlAction) {
            [newActions removeObject:urlAction];
        }
        if(!newActions) newActions = [NSMutableSet new];
        
        UIOpenURLAction *newUrlAction = [[UIOpenURLAction alloc] initWithURL:decodedUrl];
        [newActions addObject:newUrlAction];
        context.actions = newActions;
        
    } while(0);
    
#endif
    [self hook__connectUISceneFromFBSScene:scene transitionContext:context];
}

-(BOOL)hook__handleDelegateCallbacksWithOptions:(id)arg1 isSuspended:(BOOL)arg2 restoreState:(BOOL)arg3 {
    BOOL ans = [self hook__handleDelegateCallbacksWithOptions:arg1 isSuspended:arg2 restoreState:arg3];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
//        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            LSApplicationWorkspace* workspace = [objc_lookUpClass("LSApplicationWorkspace") defaultWorkspace];
            [workspace openApplicationWithBundleID:@"com.apple.springboard"];
            [workspace openApplicationWithBundleID:NSUserDefaults.lcMainBundle.bundleIdentifier];
        });

    });


    return ans;
}

static BOOL LCBuiltInStikJITIsCompiled(void) {
    static BOOL compiled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class extCls = NSClassFromString(@"NSExtension");
        if (![extCls respondsToSelector:@selector(spawnStikJITWithHostURLScheme:docPath:script:forceScript:targetPID:)]) {
            compiled = NO;
            return;
        }
        NSDictionary *info = nil;
        if ([extCls respondsToSelector:@selector(inspectHostEntitlementsAndMemoryFast)]) {
            info = [extCls inspectHostEntitlementsAndMemoryFast];
        } else if ([extCls respondsToSelector:@selector(inspectHostEntitlementsAndMemory)]) {
            info = [extCls inspectHostEntitlementsAndMemory];
        }
        compiled = [info[@"builtInStikJITCompiled"] boolValue];
    });
    return compiled;
}

static void LCRecordGuestURLTrace(NSString *entry) {
    if (entry.length == 0 || NSUserDefaults.isSideStore || NSUserDefaults.isStikDebug) return;
    NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
    if (!shared) return;
    NSArray *existing = [shared arrayForKey:@"LCGuestRecentURLCalls"];
    NSMutableArray *list = [existing isKindOfClass:NSArray.class] ? [existing mutableCopy] : [NSMutableArray array];
    if (![list.lastObject isEqualToString:entry]) {
        [list addObject:entry];
        while (list.count > 12) {
            [list removeObjectAtIndex:0];
        }
        [shared setObject:list forKey:@"LCGuestRecentURLCalls"];
    }
}

static NSString *LCSanitizedURLSummary(NSURL *url) {
    if (!url) return @"nil";
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    NSString *host = url.host ?: @"";
    NSURLComponents *comp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSURLQueryItem *q in comp.queryItems) {
        if (q.name.length > 0) [keys addObject:q.name];
    }
    if (keys.count > 0) {
        return [NSString stringWithFormat:@"%@://%@?[%@]", scheme, host, [keys componentsJoinedByString:@","]];
    }
    return [NSString stringWithFormat:@"%@://%@", scheme, host];
}

static BOOL LCShouldTraceScheme(NSString *scheme) {
    if (scheme.length == 0) return NO;
    NSString *s = scheme.lowercaseString;
    if ([s isEqualToString:@"http"] || [s isEqualToString:@"https"] || [s isEqualToString:@"file"] || [s isEqualToString:@"data"] || [s isEqualToString:@"about"]) {
        return NO;
    }
    return YES;
}

static BOOL LCIsStikDebugBundleIDStr(NSString *bundleID) {
    if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0) return NO;
    NSString *bid = bundleID.lowercaseString;
    return [bid isEqualToString:@"com.stik.sj"]
        || [bid hasPrefix:@"com.stik.sj."]
        || [bid containsString:@"stikdebug"]
        || [bid containsString:@"stikjit"];
}

static void LCRecordGuestStikDebugEvent(NSString *eventText) {
    if (eventText.length == 0) return;
    NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
    if (!shared) return;
    NSString *appId = NSUserDefaults.lcGuestAppId ?: NSBundle.mainBundle.bundleIdentifier ?: @"guest";
    NSString *entry = [NSString stringWithFormat:@"[%@] t=%.0f (mt=%d): %@",
                       appId,
                       CFAbsoluteTimeGetCurrent(),
                       NSUserDefaults.isLiveProcess ? 1 : 0,
                       eventText];
    [shared setObject:entry forKey:@"LCGuestLastStikDebugIntercept"];
    LCRecordGuestURLTrace(entry);
}

static NSString *LCNormalizeBase64URLString(NSString *raw) {
    if (raw.length == 0) return @"";
    NSString *decoded = raw;
    if ([decoded containsString:@"%"]) {
        NSString *un = [decoded stringByRemovingPercentEncoding];
        if (un.length > 0) decoded = un;
    }
    NSString *s = [[[[decoded stringByReplacingOccurrencesOfString:@" " withString:@"+"]
                              stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
                              stringByReplacingOccurrencesOfString:@"_" withString:@"/"]
                              stringByReplacingOccurrencesOfString:@"\r" withString:@""];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@""];
    NSUInteger rem = s.length % 4;
    if (rem > 0) {
        s = [s stringByPaddingToLength:s.length + (4 - rem) withString:@"=" startingAtIndex:0];
    }
    return s;
}

static NSURL *LCUnwrapLiveContainerWrappedJITURL(NSURL *url) {
    if (!url || url.isFileURL) return url;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    NSString *host = url.host.lowercaseString ?: @"";
    if (![scheme hasPrefix:@"livecontainer"]) {
        return url;
    }
    if (![host isEqualToString:@"open-web-page"] && ![host isEqualToString:@"open-url"]) {
        return url;
    }
    NSURLComponents *comp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *rawInner = nil;
    for (NSURLQueryItem *q in comp.queryItems) {
        if ([q.name.lowercaseString isEqualToString:@"url"] && q.value.length > 0) {
            rawInner = q.value;
            break;
        }
    }
    if (rawInner.length == 0) return url;
    NSString *innerStr = nil;
    if ([rawInner containsString:@"://"]) {
        innerStr = rawInner;
    } else {
        NSString *norm = LCNormalizeBase64URLString(rawInner);
        NSData *data = [[NSData alloc] initWithBase64EncodedString:norm options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (data.length > 0) {
            innerStr = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        }
    }
    if (innerStr.length == 0) return url;
    NSURL *innerURL = [NSURL URLWithString:innerStr];
    if (!innerURL) return url;
    NSString *innerScheme = innerURL.scheme.lowercaseString ?: @"";
    NSString *innerHost = innerURL.host.lowercaseString ?: @"";
    BOOL isInnerJIT = [innerScheme isEqualToString:@"stikdebug"]
        || [innerScheme isEqualToString:@"stikjit"]
        || [innerScheme isEqualToString:@"stosdebug"]
        || (([innerScheme isEqualToString:@"sidestore"] || [innerScheme isEqualToString:@"altstore"])
            && ([innerHost isEqualToString:@"enable-jit"] || [innerHost isEqualToString:@"enablejit"]));
    return isInnerJIT ? innerURL : url;
}

static BOOL LCShouldInterceptBuiltInStikDebugURL(NSURL *url, UIApplication *appForFallbackCheck) {
    if (!url || url.isFileURL) return NO;
    if (NSUserDefaults.isStikDebug || NSUserDefaults.isSideStore) return NO;
    NSURL *effectiveURL = LCUnwrapLiveContainerWrappedJITURL(url);
    NSString *scheme = effectiveURL.scheme.lowercaseString;
    NSString *host = effectiveURL.host.lowercaseString ?: @"";
    BOOL isStikScheme = [scheme isEqualToString:@"stikdebug"] || [scheme isEqualToString:@"stikjit"];
    BOOL isStosScheme = [scheme isEqualToString:@"stosdebug"];
    BOOL isStoreJITScheme = ([scheme isEqualToString:@"sidestore"] || [scheme isEqualToString:@"altstore"])
        && ([host isEqualToString:@"enable-jit"] || [host isEqualToString:@"enablejit"]);
    if (!isStikScheme && !isStosScheme && !isStoreJITScheme) {
        return NO;
    }
    if (!LCBuiltInStikJITIsCompiled()) {
        return NO;
    }
    // Check user selected JIT engine (default nil, 7 = Built-in StikJIT, 8 = Built-in StikDebug)
    NSUserDefaults *sharedDefaults = NSUserDefaults.lcSharedDefaults;
    id rawType = [sharedDefaults objectForKey:@"LCJITEnablerType"];
    NSInteger t = rawType ? [rawType integerValue] : 8;
    if (isStikScheme) {
        if (t == 7 || t == 8) {
            return YES;
        }
        Class sharedCls = NSClassFromString(@"LCSharedUtils");
        if (sharedCls && [sharedCls respondsToSelector:@selector(isExternalAppAvailableForURL:)] &&
            [sharedCls isExternalAppAvailableForURL:effectiveURL]) {
            return NO;
        }
        return YES;
    }
    if (isStosScheme) {
        if (t != 7 && t != 8) return NO;
        Class sharedCls = NSClassFromString(@"LCSharedUtils");
        if (sharedCls && [sharedCls respondsToSelector:@selector(isExternalAppAvailableForURL:)] &&
            [sharedCls isExternalAppAvailableForURL:effectiveURL]) {
            return NO;
        }
        return YES;
    }
    // sidestore://enable-jit or altstore://enable-jit when built-in JIT is active
    return (t == 7 || t == 8);
}

static _Thread_local BOOL gLCInStikDebugIntercept = NO;

static NSString *LCResolveNamedStikDebugScript(NSString *scriptName, NSString *docPath) {
    if (scriptName.length == 0) return @"";
    NSString *lower = scriptName.lowercaseString;
    if ([lower isEqualToString:@"geode"] || [lower isEqualToString:@"geode.js"]) {
        return @"/Geode.js";
    }
    if ([lower isEqualToString:@"macios"] || [lower isEqualToString:@"macios.js"]) {
        return @"/maciOS.js";
    }
    if ([lower isEqualToString:@"legacy"] || [lower isEqualToString:@"legacy.js"]) {
        return @"/Frameworks/StikJIT.framework/legacy.js";
    }
    if ([lower isEqualToString:@"universal"] || [lower isEqualToString:@"universal.js"]) {
        return @"/Frameworks/StikJIT.framework/universal.js";
    }
    if (docPath.length > 0) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *cleanName = scriptName.lastPathComponent;
        NSString *withExt = [cleanName.lowercaseString hasSuffix:@".js"] ? cleanName : [cleanName stringByAppendingString:@".js"];
        NSArray<NSString *> *candidates = @[
            [docPath stringByAppendingPathComponent:[@"StikJIT/" stringByAppendingString:cleanName]],
            [docPath stringByAppendingPathComponent:[@"StikJIT/" stringByAppendingString:withExt]],
            [docPath stringByAppendingPathComponent:[@"StikDebugApp/Documents/Scripts/" stringByAppendingString:cleanName]],
            [docPath stringByAppendingPathComponent:[@"StikDebugApp/Documents/Scripts/" stringByAppendingString:withExt]],
        ];
        for (NSString *path in candidates) {
            if ([fm fileExistsAtPath:path]) {
                return path;
            }
        }
    }
    return @"/Frameworks/StikJIT.framework/universal.js";
}

static void LCNotifyEmulatorJITActivatedOnMain(void) {
    // Many iOS emulators (DolphiniOS, MeloNX, Manic EMU, Folium, Provenance, etc.) re-check csops(CS_DEBUGGED)
    // in UIApplicationDidBecomeActiveNotification / UISceneDidActivateNotification after calling stikdebug://,
    // expecting external StikDebug to background and return to the app. Since built-in StikDebug activates JIT
    // in-process without backgrounding, post foreground-return notifications once JIT is attached.
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication *app = UIApplication.sharedApplication;
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc postNotificationName:UIApplicationWillEnterForegroundNotification object:app];
        [nc postNotificationName:UIApplicationDidBecomeActiveNotification object:app];
        UIWindowScene *scene = LCPreferredWindowSceneForWindow(nil, nil);
        if (scene) {
            [nc postNotificationName:UISceneWillEnterForegroundNotification object:scene];
            [nc postNotificationName:UISceneDidActivateNotification object:scene];
        }
    });
}

static BOOL LCHandleBuiltInStikDebugOpenURL(NSURL *url, void (^completion)(BOOL success)) {
    if (gLCInStikDebugIntercept) {
        return NO;
    }
    if (!LCShouldInterceptBuiltInStikDebugURL(url, nil)) {
        return NO;
    }
    NSURL *effectiveURL = LCUnwrapLiveContainerWrappedJITURL(url);
    BOOL wasLCWrapped = (effectiveURL != url);
    url = effectiveURL;
    NSString *host = url.host.lowercaseString ?: @"";
    NSString *path = url.path.lowercaseString ?: @"";
    BOOL isJITAction = (host.length == 0)
        || [host isEqualToString:@"enable-jit"]
        || [host isEqualToString:@"enablejit"]
        || [host isEqualToString:@"enable"]
        || [host isEqualToString:@"jit"]
        || [host isEqualToString:@"attach"]
        || [host isEqualToString:@"attach-jit"]
        || [host isEqualToString:@"debug"]
        || [host isEqualToString:@"run"]
        || [host isEqualToString:@"launch"]
        || [host isEqualToString:@"launch-app"]
        || [host isEqualToString:@"connect"]
        || [host isEqualToString:@"start"]
        || [path containsString:@"enable-jit"]
        || [path containsString:@"enablejit"];
    if (!isJITAction) {
        return NO;
    }

    NSURLComponents *comp = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *scriptDataB64 = nil;
    NSString *scriptName = nil;
    NSString *queryBundleId = nil;
    BOOL explicitForceScript = NO;
    pid_t targetPID = getpid();

    for (NSURLQueryItem *q in comp.queryItems) {
        NSString *k = q.name.lowercaseString;
        NSString *v = [q.value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (v.length == 0) continue;
        if ([k isEqualToString:@"pid"]) {
            int parsed = [v intValue];
            if (parsed > 0) targetPID = (pid_t)parsed;
        } else if ([k isEqualToString:@"bundle-id"] || [k isEqualToString:@"bundleid"] || [k isEqualToString:@"bundle_id"]) {
            queryBundleId = v;
        } else if ([k isEqualToString:@"script-data"] || [k isEqualToString:@"scriptdata"] || [k isEqualToString:@"script_data"]) {
            scriptDataB64 = LCNormalizeBase64URLString(v);
        } else if ([k isEqualToString:@"script-name"] || [k isEqualToString:@"scriptname"] || [k isEqualToString:@"script_name"]) {
            scriptName = v;
        } else if ([k isEqualToString:@"script"]) {
            NSString *lv = v.lowercaseString;
            if ([lv hasSuffix:@".js"] || [lv isEqualToString:@"universal"] || [lv isEqualToString:@"legacy"] || [lv isEqualToString:@"geode"] || [lv isEqualToString:@"macios"]) {
                scriptName = v;
            } else {
                scriptDataB64 = LCNormalizeBase64URLString(v);
            }
        } else if ([k isEqualToString:@"force-script"] || [k isEqualToString:@"forcescript"] || [k isEqualToString:@"force_script"]) {
            explicitForceScript = ([v isEqualToString:@"1"] || [v.lowercaseString isEqualToString:@"true"]);
        }
    }

    const char *lcHomeC = getenv("LC_HOME_PATH") ?: getenv("HOME");
    NSString *docPath = lcHomeC ? [@(lcHomeC) stringByAppendingPathComponent:@"Documents"] : @"";
    NSString *appDisplayName = NSBundle.mainBundle.infoDictionary[@"CFBundleDisplayName"]
        ?: NSBundle.mainBundle.infoDictionary[@"CFBundleName"]
        ?: NSBundle.mainBundle.infoDictionary[@"CFBundleExecutable"]
        ?: @"";
    NSString *guestBundleId = NSBundle.mainBundle.bundleIdentifier
        ?: NSUserDefaults.lcGuestAppId
        ?: queryBundleId
        ?: @"";

    Class extCls = NSClassFromString(@"NSExtension");
    BOOL isTXM = [extCls respondsToSelector:@selector(isTXMDevice)] ? [extCls isTXMDevice] : NO;
    NSString *scriptArg = @"";
    if (scriptDataB64.length > 0) {
        scriptArg = scriptDataB64;
    } else if (scriptName.length > 0) {
        scriptArg = LCResolveNamedStikDebugScript(scriptName, docPath);
    } else {
        NSString *configuredScript = [NSUserDefaults.guestAppInfo[@"jitLaunchScriptJs"] isKindOfClass:NSString.class]
            ? NSUserDefaults.guestAppInfo[@"jitLaunchScriptJs"]
            : @"";
        if (configuredScript.length > 0 && ![configuredScript isEqualToString:@"auto"]) {
            scriptArg = configuredScript;
        } else if ([extCls respondsToSelector:@selector(autoStikDebugScriptForAppName:)]) {
            NSString *bundleDirName = NSBundle.mainBundle.bundlePath.lastPathComponent.stringByDeletingPathExtension ?: @"";
            NSArray<NSString *> *candidates = @[
                NSBundle.mainBundle.infoDictionary[@"CFBundleDisplayName"] ?: @"",
                NSBundle.mainBundle.infoDictionary[@"CFBundleName"] ?: @"",
                NSBundle.mainBundle.infoDictionary[@"CFBundleExecutable"] ?: @"",
                bundleDirName,
                NSBundle.mainBundle.bundleIdentifier ?: @"",
                NSUserDefaults.lcGuestAppId ?: @"",
                queryBundleId ?: @"",
            ];
            for (NSString *cand in candidates) {
                if (cand.length > 0) {
                    NSString *matched = [extCls autoStikDebugScriptForAppName:cand];
                    if (matched.length > 0) {
                        scriptArg = matched;
                        break;
                    }
                }
            }
        }
    }

    // On iOS 26/27 TXM devices, when an emulator explicitly requests StikDebug without specifying
    // a custom script and wasn't matched by name (e.g. localized Chinese name or new emulator),
    // automatically use universal.js so TXM brk #0xf00d / 0x68 traps are serviced instead of detaching immediately.
    if (isTXM && scriptArg.length == 0) {
        scriptArg = @"/Frameworks/StikJIT.framework/universal.js";
    }

    BOOL forceScript = explicitForceScript
        || (scriptArg.length > 0)
        || [NSUserDefaults.guestAppInfo[@"lcForceJITScript"] boolValue]
        || [NSUserDefaults.lcSharedDefaults boolForKey:@"LCStikJITForceScript"];

    LCRecordGuestStikDebugEvent([NSString stringWithFormat:@"intercept%@ %@ pid=%d txm=%d script=%@",
                                 wasLCWrapped ? @"(lc-unwrapped)" : @"",
                                 LCSanitizedURLSummary(url),
                                 targetPID,
                                 isTXM ? 1 : 0,
                                 scriptArg.length > 64 ? [NSString stringWithFormat:@"b64(%lu)", (unsigned long)scriptArg.length] : (scriptArg.length > 0 ? scriptArg : @"none")]);

    // If our built-in interactive debugger (e.g. universal.js) is already attached to this PID,
    // verify its live trace is still healthy before short-circuiting so a dead/errored session can re-attach.
    if ([extCls respondsToSelector:@selector(hasActiveInteractiveJITForPID:)] && [extCls hasActiveInteractiveJITForPID:targetPID]) {
        NSDictionary *trace = [NSUserDefaults.lcSharedDefaults dictionaryForKey:@"LCUltimateInteractiveJITTrace"];
        NSString *traceStatus = [trace[@"status"] isKindOfClass:NSString.class] ? trace[@"status"] : @"";
        int tracePID = [trace[@"pid"] intValue];
        BOOL traceDead = (tracePID == (int)targetPID)
            && ([traceStatus isEqualToString:@"error"]
                || [traceStatus isEqualToString:@"completed"]
                || [traceStatus isEqualToString:@"cancelled"]
                || [traceStatus isEqualToString:@"interrupted"]);
        if (!traceDead) {
            LCRecordGuestStikDebugEvent([NSString stringWithFormat:@"already-active pid=%d status=%@ brk=%@ sig=%@",
                                         targetPID,
                                         traceStatus.length > 0 ? traceStatus : @"active",
                                         trace[@"brkCount"] ?: @0,
                                         trace[@"signalCount"] ?: @0]);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(YES);
                LCNotifyEmulatorJITActivatedOnMain();
            });
            return YES;
        }
        LCRecordGuestStikDebugEvent([NSString stringWithFormat:@"re-attaching after dead trace status=%@ pid=%d", traceStatus, targetPID]);
    }

    // On non-TXM devices (where no interactive script is needed), sticky CS_DEBUGGED alone means JIT is active.
    // On TXM devices, sticky CS_DEBUGGED without an attached debugger cannot service brk #0xf00d, so still attach.
    if (!isTXM && targetPID == getpid() && scriptArg.length == 0 && !forceScript) {
        int csFlags = 0;
        csops(getpid(), 0, &csFlags, sizeof(csFlags));
        if ((csFlags & CS_DEBUGGED) != 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(YES);
                LCNotifyEmulatorJITActivatedOnMain();
            });
            return YES;
        }
    }

    // In Multitask Mode (LiveProcess.appex), an App Extension cannot host/spawn another NSExtension
    // AND iOS blocks UIApplication.openURL: from extensions. Use App Group + Darwin notification IPC
    // to ask the running host LiveContainer to attach built-in StikJIT to this PID silently in-place!
    if (NSUserDefaults.isLiveProcess) {
        NSString *nonce = NSUUID.UUID.UUIDString;
        NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
        NSDictionary *reqPayload = @{
            @"pid": @(targetPID),
            @"script": scriptArg ?: @"",
            @"appName": appDisplayName ?: @"",
            @"bundleId": guestBundleId ?: @"",
            @"forceScript": @(forceScript),
            @"nonce": nonce,
            @"timestamp": @(CFAbsoluteTimeGetCurrent()),
        };
        [shared setObject:reqPayload forKey:@"LCBuiltInJITMultitaskRequest"];
        [shared synchronize];

        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_semaphore_t replySem = dispatch_semaphore_create(0);
            LCMultitaskJITReplyObserver *obs = [LCMultitaskJITReplyObserver new];
            NSString *replyNameStr = [NSString stringWithFormat:@"com.kdt.livecontainer.stikjit.reply.%@", nonce];
            CFStringRef cfReplyName = (CFStringRef)CFBridgingRetain(replyNameStr);
            obs.darwinName = cfReplyName;
            obs.onReply = ^{
                dispatch_semaphore_signal(replySem);
            };
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                (__bridge const void *)obs,
                LCMultitaskJITReplyCallback,
                cfReplyName,
                NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately
            );

            CFNotificationCenterPostNotification(
                CFNotificationCenterGetDarwinNotifyCenter(),
                CFSTR("com.kdt.livecontainer.stikjit.request"),
                NULL,
                NULL,
                true
            );

            long waited = dispatch_semaphore_wait(replySem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(18 * NSEC_PER_SEC)));
            obs = nil;

            [shared synchronize];
            NSDictionary *replyDict = [shared dictionaryForKey:@"LCBuiltInJITMultitaskReply"];
            BOOL matchedReply = (waited == 0 && [replyDict[@"nonce"] isEqualToString:nonce]);
            BOOL ok = matchedReply && [replyDict[@"success"] boolValue];
            NSString *errText = matchedReply
                ? ([replyDict[@"error"] isKindOfClass:NSString.class] ? replyDict[@"error"] : @"")
                : @"宿主 LiveContainer 未及时响应多任务内置 JIT 请求，请确认配对文件与本地回环已就绪。";

            dispatch_async(dispatch_get_main_queue(), ^{
                LCRecordGuestStikDebugEvent(ok ? @"multitask-ipc OK" : [NSString stringWithFormat:@"multitask-ipc FAIL: %@", errText]);
                if (!ok && errText.length > 0) {
                    LCShowAlert([@"内置 StikDebug 多任务启用 JIT 失败：" stringByAppendingString:errText]);
                }
                if (completion) completion(ok);
                if (ok) {
                    LCNotifyEmulatorJITActivatedOnMain();
                }
            });
        });
        return YES;
    }

    NSString *hostScheme = NSUserDefaults.lcAppUrlScheme ?: @"livecontainer";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *err = [extCls spawnStikJITWithHostURLScheme:hostScheme
                                                     docPath:docPath
                                                      script:scriptArg
                                                 forceScript:forceScript
                                                   targetPID:targetPID];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (err.length > 0) {
                LCRecordGuestStikDebugEvent([NSString stringWithFormat:@"single-task FAIL: %@", err]);
                LCShowAlert([@"内置 StikDebug 启用 JIT 失败：" stringByAppendingString:err]);
                if (completion) completion(NO);
            } else {
                LCRecordGuestStikDebugEvent(@"single-task OK");
                if (completion) completion(YES);
                LCNotifyEmulatorJITActivatedOnMain();
            }
        });
    });
    return YES;
}

- (BOOL)hook_openURL:(NSURL *)url {
    if (NSUserDefaults.isSideStore && ![url.scheme isEqualToString:@"livecontainer"]) {
        return [self hook_openURL:url];
    }
    if (LCHandleBuiltInStikDebugOpenURL(url, nil)) {
        return YES;
    }
    gLCInStikDebugIntercept = YES;
    BOOL res = [self hook_openURL:url];
    gLCInStikDebugIntercept = NO;
    return res;
}

- (void)hook_openURL:(NSURL *)url withCompletionHandler:(void (^)(BOOL))completion {
    if (NSUserDefaults.isSideStore && ![url.scheme isEqualToString:@"livecontainer"]) {
        [self hook_openURL:url withCompletionHandler:completion];
        return;
    }
    if (LCHandleBuiltInStikDebugOpenURL(url, completion)) {
        return;
    }
    gLCInStikDebugIntercept = YES;
    [self hook_openURL:url withCompletionHandler:completion];
    gLCInStikDebugIntercept = NO;
}

- (void)hook__openURL:(NSURL *)url originatingView:(id)view completionHandler:(void (^)(BOOL))completion {
    if (NSUserDefaults.isSideStore && ![url.scheme isEqualToString:@"livecontainer"]) {
        [self hook__openURL:url originatingView:view completionHandler:completion];
        return;
    }
    if (LCHandleBuiltInStikDebugOpenURL(url, completion)) {
        return;
    }
    gLCInStikDebugIntercept = YES;
    [self hook__openURL:url originatingView:view completionHandler:completion];
    gLCInStikDebugIntercept = NO;
}

- (void)hook_openURL:(NSURL *)url options:(NSDictionary<NSString *,id> *)options completionHandler:(void (^)(_Bool))completion {
    if(NSUserDefaults.isSideStore && ![url.scheme isEqualToString:@"livecontainer"]) {
        [self hook_openURL:url options:options completionHandler:completion];
        return;
    }
    if (LCHandleBuiltInStikDebugOpenURL(url, completion)) {
        return;
    }
    if (LCShouldTraceScheme(url.scheme)) {
        LCRecordGuestURLTrace([NSString stringWithFormat:@"openURL(opt) passthrough %@", LCSanitizedURLSummary(url)]);
    }
    
    BOOL openSelf = canAppOpenItself(url);
    BOOL redirectToHost = shouldRedirectOpenURLToHost(url);;
    gLCInStikDebugIntercept = YES;
    if(openSelf || redirectToHost) {
        NSString* schemeToUse = openSelf ? NSUserDefaults.lcAppUrlScheme : @"livecontainer";
        NSData *data = [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        NSString* finalUrlStr = [NSString stringWithFormat:@"%@://open-url?url=%@", schemeToUse, encodedUrl];
        NSURL* finalUrl = [NSURL URLWithString:finalUrlStr];
        [self hook_openURL:finalUrl options:options completionHandler:completion];
    } else {
        [self hook_openURL:url options:options completionHandler:completion];
    }
    gLCInStikDebugIntercept = NO;
}
- (BOOL)hook_canOpenURL:(NSURL *) url {
    BOOL intercept = LCShouldInterceptBuiltInStikDebugURL(url, self);
    BOOL ans = intercept || canAppOpenItself(url) || shouldRedirectOpenURLToHost(url) || [self hook_canOpenURL:url];
    if (LCShouldTraceScheme(url.scheme)) {
        LCRecordGuestURLTrace([NSString stringWithFormat:@"canOpenURL %@ -> %d (ic=%d)", LCSanitizedURLSummary(url), ans ? 1 : 0, intercept ? 1 : 0]);
    }
    return ans;
}

- (void)hook_setDelegate:(id<UIApplicationDelegate>)delegate {
    if (gFixWindowSceneBlackScreen) {
        BOOL respondsSceneCfg = delegate && [delegate respondsToSelector:@selector(application:configurationForConnectingSceneSession:options:)];
        LCWindowFixLog(@"setDelegate: %@ respondsSceneCfg=%d", delegate ? NSStringFromClass(delegate.class) : @"nil", respondsSceneCfg);
        LCInstallLegacyWindowSceneHooks();
    } else if (![delegate respondsToSelector:@selector(application:configurationForConnectingSceneSession:options:)]) {
        LCInstallLegacyWindowSceneHooks();
    }
    [self hook_setDelegate:delegate];
}

+ (BOOL)_wantsApplicationBehaviorAsExtension {
    // Fix LiveProcess: Make _UIApplicationWantsExtensionBehavior return NO so delegate code runs in the run loop
    return YES;
}

- (CGRect)hook_statusBarFrame {
    UIStatusBarManager* manager = [(UIWindowScene*)(UIApplication.sharedApplication.connectedScenes.anyObject) statusBarManager];
    if(manager) {
        return manager.statusBarFrame;
    } else {
        return [self hook_statusBarFrame];
    }
}

@end

// Handler for SceneDelegate
@implementation UIScene(LiveContainerHook)
- (void)hook_scene:(id)scene didReceiveActions:(NSSet *)actions fromTransitionContext:(id)context {
    UIOpenURLAction *urlAction = nil;
    for (id obj in actions.allObjects) {
        if ([obj isKindOfClass:UIOpenURLAction.class]) {
            urlAction = obj;
            break;
        }
    }

    if(!urlAction) {
        [self hook_scene:scene didReceiveActions:actions fromTransitionContext:context];
        return;
    }
    NSString* replacementURLString = nil;
    LCControlAppURLHandling decision = LCHandleControlAppURL(urlAction.url, &replacementURLString);
    if(decision == LCControlAppURLHandlingStop) {
        return;
    }
    if(decision == LCControlAppURLHandlingReplaceURL) {
        NSURL* finalURL = [NSURL URLWithString:replacementURLString];
        if(!finalURL) {
            return;
        }
        NSMutableSet *newActions = actions.mutableCopy;
        [newActions removeObject:urlAction];
        UIOpenURLAction *newUrlAction = [[UIOpenURLAction alloc] initWithURL:finalURL];
        [newActions addObject:newUrlAction];
        [self hook_scene:scene didReceiveActions:newActions fromTransitionContext:context];
        return;
    }
    [self hook_scene:scene didReceiveActions:actions fromTransitionContext:context];
}

- (void)hook_openURL:(NSURL *)url options:(UISceneOpenExternalURLOptions *)options completionHandler:(void (^)(BOOL success))completion {
    if (LCHandleBuiltInStikDebugOpenURL(url, completion)) {
        return;
    }
    BOOL openSelf = canAppOpenItself(url);
    BOOL redirectToHost = shouldRedirectOpenURLToHost(url);
    gLCInStikDebugIntercept = YES;
    if(openSelf || redirectToHost) {
        NSString* schemeToUse = openSelf ? NSUserDefaults.lcAppUrlScheme : @"livecontainer";
        NSData *data = [url.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
        NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
        NSString* finalUrlStr = [NSString stringWithFormat:@"%@://open-url?url=%@", schemeToUse, encodedUrl];
        NSURL* finalUrl = [NSURL URLWithString:finalUrlStr];
        [self hook_openURL:finalUrl options:options completionHandler:completion];
    } else {
        [self hook_openURL:url options:options completionHandler:completion];
    }
    gLCInStikDebugIntercept = NO;
}
@end

@implementation LCUIWindowSceneHookShim
- (void)hook_ws_openURL:(NSURL *)url options:(UISceneOpenExternalURLOptions *)options completionHandler:(void (^)(BOOL success))completion {
    if (LCHandleBuiltInStikDebugOpenURL(url, completion)) {
        return;
    }
    gLCInStikDebugIntercept = YES;
    [self hook_ws_openURL:url options:options completionHandler:completion];
    gLCInStikDebugIntercept = NO;
}
@end

@implementation LCLSWorkspaceHookShim
- (BOOL)hook_ls_openURL:(NSURL *)url withOptions:(NSDictionary *)options {
    if (!gLCInStikDebugIntercept && LCHandleBuiltInStikDebugOpenURL(url, nil)) {
        return YES;
    }
    return [self hook_ls_openURL:url withOptions:options];
}

- (BOOL)hook_ls_openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options {
    if (!gLCInStikDebugIntercept && LCHandleBuiltInStikDebugOpenURL(url, nil)) {
        return YES;
    }
    return [self hook_ls_openSensitiveURL:url withOptions:options];
}

- (void)hook_ls_openURL:(NSURL *)url configuration:(id)config completionHandler:(void (^)(NSDictionary *result, NSError *error))completion {
    if (!gLCInStikDebugIntercept && LCHandleBuiltInStikDebugOpenURL(url, ^(BOOL success) {
        if (completion) {
            if (success) {
                completion(@{}, nil);
            } else {
                completion(nil, [NSError errorWithDomain:@"LCBuiltInStikDebug" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Built-in StikDebug JIT activation failed."}]);
            }
        }
    })) {
        return;
    }
    [self hook_ls_openURL:url configuration:config completionHandler:completion];
}

- (BOOL)hook_ls_isApplicationAvailableToOpenURL:(NSURL *)url error:(NSError **)error {
    if (!gLCInStikDebugIntercept && LCShouldInterceptBuiltInStikDebugURL(url, nil)) {
        LCRecordGuestURLTrace([NSString stringWithFormat:@"LS.isAvailable %@ -> YES", LCSanitizedURLSummary(url)]);
        if (error) *error = nil;
        return YES;
    }
    BOOL ans = [self hook_ls_isApplicationAvailableToOpenURL:url error:error];
    if (LCShouldTraceScheme(url.scheme)) {
        LCRecordGuestURLTrace([NSString stringWithFormat:@"LS.isAvailable %@ -> %d", LCSanitizedURLSummary(url), ans ? 1 : 0]);
    }
    return ans;
}

- (BOOL)hook_ls_applicationIsInstalled:(NSString *)bundleID {
    if (!gLCInStikDebugIntercept && LCBuiltInStikJITIsCompiled() && LCIsStikDebugBundleIDStr(bundleID)) {
        NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
        NSInteger t = [shared objectForKey:@"LCJITEnablerType"] ? [shared integerForKey:@"LCJITEnablerType"] : 8;
        if (t == 7 || t == 8) {
            LCRecordGuestURLTrace([NSString stringWithFormat:@"LS.isInstalled(%@) -> YES (built-in)", bundleID]);
            return YES;
        }
    }
    BOOL ans = [self hook_ls_applicationIsInstalled:bundleID];
    if (LCIsStikDebugBundleIDStr(bundleID)) {
        LCRecordGuestURLTrace([NSString stringWithFormat:@"LS.isInstalled(%@) -> %d", bundleID, ans ? 1 : 0]);
    }
    return ans;
}

- (NSArray *)hook_ls_applicationsAvailableForOpeningURL:(NSURL *)url {
    NSArray *orig = [self hook_ls_applicationsAvailableForOpeningURL:url];
    if (!gLCInStikDebugIntercept && orig.count == 0 && LCShouldInterceptBuiltInStikDebugURL(url, nil)) {
        Class proxyCls = objc_lookUpClass("LSApplicationProxy");
        NSString *hostBid = NSUserDefaults.lcMainBundle.bundleIdentifier;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
        if (proxyCls && hostBid.length > 0 && [proxyCls respondsToSelector:@selector(applicationProxyForIdentifier:)]) {
            id proxy = [proxyCls performSelector:@selector(applicationProxyForIdentifier:) withObject:hostBid];
            if (proxy) {
                LCRecordGuestURLTrace([NSString stringWithFormat:@"LS.appsForURL %@ -> [hostProxy]", LCSanitizedURLSummary(url)]);
                return @[proxy];
            }
        }
#pragma clang diagnostic pop
    }
    return orig;
}

- (BOOL)hook_ls_openApplicationWithBundleID:(NSString *)bundleID {
    if (!gLCInStikDebugIntercept && LCBuiltInStikJITIsCompiled() && LCIsStikDebugBundleIDStr(bundleID)) {
        NSURL *synthetic = [NSURL URLWithString:[NSString stringWithFormat:@"stikdebug://enable-jit?pid=%d", getpid()]];
        if (LCHandleBuiltInStikDebugOpenURL(synthetic, nil)) {
            LCRecordGuestURLTrace([NSString stringWithFormat:@"LS.openApp(%@) -> built-in JIT", bundleID]);
            return YES;
        }
    }
    return [self hook_ls_openApplicationWithBundleID:bundleID];
}
@end

@implementation FBSSceneParameters(LiveContainerHook)
- (instancetype)hook_initWithXPCDictionary:(NSDictionary*)dict {

    FBSSceneParameters* ans = [self hook_initWithXPCDictionary:dict];
    UIMutableApplicationSceneSettings* settings = [ans.settings mutableCopy];
    UIMutableApplicationSceneClientSettings* clientSettings = [ans.clientSettings mutableCopy];
    [settings setInterfaceOrientation:LCOrientationLock];
    [clientSettings setInterfaceOrientation:LCOrientationLock];
    ans.settings = settings;
    ans.clientSettings = clientSettings;
    return ans;
}
@end



@implementation UIViewController(LiveContainerHook)

- (UIInterfaceOrientationMask)hook___supportedInterfaceOrientations {
    if(LCOrientationLock == UIInterfaceOrientationLandscapeRight) {
        return UIInterfaceOrientationMaskLandscape;
    } else {
        return UIInterfaceOrientationMaskPortrait;
    }

}

- (BOOL)hook_shouldAutorotateToInterfaceOrientation:(NSInteger)orientation {
    return YES;
}

@end

@implementation UIWindow(hook)
- (void)hook_setAutorotates:(BOOL)autorotates forceUpdateInterfaceOrientation:(BOOL)force {
    [self hook_setAutorotates:YES forceUpdateInterfaceOrientation:YES];
}

- (void)hook_makeKeyAndVisible {
    if (gFixWindowSceneBlackScreen) {
        LCTrackGuestWindow(self);
        LCAttachWindowToSceneIfNeeded(self, nil, "makeKeyAndVisible", NO);
    } else {
        [self updateWindowScene];
    }
    [self hook_makeKeyAndVisible];
}
- (void)hook_makeKeyWindow {
    if (gFixWindowSceneBlackScreen) {
        LCTrackGuestWindow(self);
        LCAttachWindowToSceneIfNeeded(self, nil, "makeKeyWindow", NO);
    } else {
        [self updateWindowScene];
    }
    [self hook_makeKeyWindow];
}
- (void)hook_resignKeyWindow {
    [self updateWindowScene];
    [self hook_resignKeyWindow];
}
- (void)hook_setHidden:(BOOL)hidden {
    if (gFixWindowSceneBlackScreen) {
        if (!hidden) {
            LCTrackGuestWindow(self);
            LCAttachWindowToSceneIfNeeded(self, nil, "setHidden:NO", NO);
        } else if (gTrackedGuestWindows) {
            [gTrackedGuestWindows removeObject:self];
        }
    } else {
        [self updateWindowScene];
    }
    [self hook_setHidden:hidden];
}
- (void)hook_setRootViewController:(UIViewController *)rootViewController {
    [self hook_setRootViewController:rootViewController];
    if (gFixWindowSceneBlackScreen && rootViewController && !self.hidden) {
        LCTrackGuestWindow(self);
        LCAttachWindowToSceneIfNeeded(self, nil, "setRootVC", NO);
    }
}
- (void)updateWindowScene {
    if (gFixWindowSceneBlackScreen) {
        LCAttachWindowToSceneIfNeeded(self, nil, "updateWindowScene", NO);
        return;
    }
    for(UIWindowScene *windowScene in UIApplication.sharedApplication.connectedScenes) {
        if(!self.windowScene && self.screen == windowScene.screen) {
            self.windowScene = windowScene;
            break;
        }
    }
}
@end

#pragma mark - Built-in foreground StikDebug navigation

@implementation UINavigationBar (LCStikDebugReturnButton)

- (void)lc_stikDebugLayoutSubviews {
    // SwiftUI can rebuild the leading toolbar items when its view state changes.
    // Restore the same escape button used in SideStore while keeping those items.
    UIResponder *owner = self;
    while (owner && ![owner isKindOfClass:UINavigationController.class]) {
        owner = owner.nextResponder;
    }
    UINavigationController *navigation = (UINavigationController *)owner;
    if (navigation && !navigation.presentingViewController && navigation.navigationBar == self
        && navigation.viewControllers.count == 1 && self.topItem && !self.topItem.searchController.isActive) {
        [NSClassFromString(@"LCSharedUtils") addReturnToLiveContainerButtonToNavigationItem:self.topItem];
    }
    [self lc_stikDebugLayoutSubviews];
}

@end

static void LCInstallStikDebugReturnButtonHook(void) {
    LCSafeSwizzleMethod(UINavigationBar.class, @selector(layoutSubviews), UINavigationBar.class,
                        @selector(lc_stikDebugLayoutSubviews));
}
