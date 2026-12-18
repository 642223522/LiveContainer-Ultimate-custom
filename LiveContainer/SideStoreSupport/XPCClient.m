//
//  XPCClient.m
//  AltStore
//
//  Created by s s on 2025/7/20.
//  Copyright © 2025 SideStore. All rights reserved.
//
#include "XPCServer.h"
#include "../LiveContainer/utils.h"
#include "../LiveContainer/LCSharedUtils.h"
@import UIKit;

@interface SideStoreClient(Swift)
- (void)performRefreshForRealWithIdentifier:(NSString*)identifier
                            mangledTypeName:(NSString*)mangledTypeName
                                     server:(id <RefreshServer> _Nonnull)server;

@end

// Custom v21: headless sign-in facade added to embedded SideStore
// by SideStorePatches/sidestore-6c257acf-headless-signin.patch.
// Resolved by name so this framework does not link SideStore types.
@interface LCHeadlessSignIn : NSObject
+ (void)signInWithEmail:(NSString*)email
               password:(NSString*)password
       verificationCode:(void (^)(NSString* prompt, void (^reply)(NSString* _Nullable code)))verificationCode
        twoFactorMethod:(void (^)(NSString* optionsJSON, void (^reply)(NSString* _Nullable choice)))twoFactorMethod
               progress:(void (^)(NSString* stage))progress
             completion:(void (^)(NSString* _Nullable error))completion;
// Custom v30: signed-apps snapshot + ID-sign install.
+ (void)signedAppsWithCompletion:(void (^)(NSString* _Nullable json))completion;
+ (void)installIPAWithFileName:(NSString*)fileName
               extensionChoice:(NSString*)extensionChoice
                      progress:(void (^)(double value))progress
                    completion:(void (^)(NSString* _Nullable error))completion;
// Custom v31: Anisette node set via guest UserDefaults.
+ (void)setAnisetteURL:(NSString*)url
            completion:(void (^)(NSString* _Nullable effectiveURL))completion;
// Custom v32: p12 certificate signing facade.
+ (void)certSignWithOptionsJSON:(NSString*)optionsJSON
                       progress:(void (^)(NSString* stage))progress
                     completion:(void (^)(NSString* _Nullable resultJSON))completion;
@end

static LiveProcessSideStoreHandler* handler = nil;
void installSideStoreHooks(void);

@implementation SideStoreClient

+ (SideStoreClient*)shared {
    static SideStoreClient* sharedClient = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedClient = [SideStoreClient new];
    });

    return sharedClient;
}

+ (void)load {
    if(!NSUserDefaults.isSideStore) return;
    
    installSideStoreHooks();
    
    if(!NSUserDefaults.isLiveProcess) return;
    
    handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    installSideStoreNotificationHooks();
    handler.connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RefreshClient)];
    handler.connection.exportedObject = SideStoreClient.shared;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidFinishLaunching:)
                                                 name:UIApplicationDidFinishLaunchingNotification
                                               object:nil];
}

// Implement the callback method
+ (void)appDidFinishLaunching:(NSNotification *)notification {
    NSDictionary *launchOptions = notification.userInfo;
    [handler.server finishedLaunching];
}

- (void) relaunchLC {
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}

- (void)refreshAllAppsWithIdentifier:(NSString*)identifier mangledTypeName:(NSString *)mangledTypeName {
    if(!handler) {
        return;
    }
    [self performRefreshForRealWithIdentifier:identifier mangledTypeName:mangledTypeName server:handler.server];
}

// Custom v21: headless sign-in. Password transits local XPC only
// and is handed straight to the facade; never logged here.
- (void)signInWithEmail:(NSString*)email password:(NSString*)password {
    if(!handler) {
        return;
    }
    // Custom v25: v24 diagnostics showed the facade class
    // resolves but the entry call hangs before its first
    // progress line, on both reused and fresh guests, when
    // invoked from a global queue. SideStore's own sign-in UI
    // and the working headless refresh both run through the
    // guest's main runloop / app lifecycle, so invoke the
    // facade on the main queue like the UI path does. The
    // facade lives appended to AuthManager.swift (v25's own
    // file was not resolvable at runtime on device).
    dispatch_async(dispatch_get_main_queue(), ^{
    [handler.server signInProgress:@"客人：收到登录请求，解析无头入口"];
    Class facade = NSClassFromString(@"LCHeadlessSignIn");
    SEL entry = @selector(signInWithEmail:password:verificationCode:twoFactorMethod:progress:completion:);
    if(!facade) {
        [handler.server signInProgress:@"客人：无头入口类未找到（LCHeadlessSignIn）"];
        [handler.server signInFinished:@"内嵌 SideStore 缺少无头登录入口，请打开内嵌 SideStore 登录"];
        return;
    }
    if(![facade respondsToSelector:entry]) {
        [handler.server signInProgress:@"客人：无头入口类在，但登录方法未找到"];
        [handler.server signInFinished:@"内嵌 SideStore 缺少无头登录入口，请打开内嵌 SideStore 登录"];
        return;
    }
    [handler.server signInProgress:@"客人：无头入口类已解析，主线程调用登录入口"];
    [facade signInWithEmail:email
                   password:password
           verificationCode:^(NSString* prompt, void (^reply)(NSString* _Nullable code)) {
               [handler.server requestVerificationCodeWithPrompt:prompt reply:^(NSString* _Nullable code) {
                   reply(code);
               }];
           }
           twoFactorMethod:^(NSString* optionsJSON, void (^reply)(NSString* _Nullable choice)) {
               [handler.server requestTwoFactorMethodWithOptions:optionsJSON reply:^(NSString* _Nullable choice) {
                   reply(choice);
               }];
           }
                 progress:^(NSString* stage) {
                     [handler.server signInProgress:stage];
                 }
                 completion:^(NSString* _Nullable error) {
                     [handler.server signInFinished:error];
                 }];
    [handler.server signInProgress:@"客人：登录入口调用已返回，等待登录核心"];
    });
}

// Custom v30: signed-apps snapshot for the host signing page.
- (void)fetchSignedApps {
    if(!handler) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        Class facade = NSClassFromString(@"LCHeadlessSignIn");
        SEL entry = @selector(signedAppsWithCompletion:);
        if(!facade || ![facade respondsToSelector:entry]) {
            [handler.server signedAppsResult:nil];
            return;
        }
        [facade signedAppsWithCompletion:^(NSString* _Nullable json) {
            [handler.server signedAppsResult:json];
        }];
    });
}

// Custom v30: ID-sign install; file already copied by host into
// guest Documents/LCInstallInbox. Custom v33: extensionChoice
// carries the host keep/remove-extensions prompt result.
- (void)installIPAWithFileName:(NSString*)fileName extensionChoice:(NSString*)extensionChoice {
    if(!handler) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        Class facade = NSClassFromString(@"LCHeadlessSignIn");
        SEL entry = @selector(installIPAWithFileName:extensionChoice:progress:completion:);
        if(!facade || ![facade respondsToSelector:entry]) {
            [handler.server installFinished:@"内嵌 SideStore 缺少 ID 签名安装入口，请打开内嵌 SideStore 安装"];
            return;
        }
        [facade installIPAWithFileName:fileName
                       extensionChoice:extensionChoice ?: @""
                              progress:^(double value) {
                                  [handler.server installProgress:value];
                              }
                            completion:^(NSString* _Nullable error) {
                                [handler.server installFinished:error];
                            }];
    });
}

// Custom v31: set Anisette node through guest UserDefaults so
// cfprefsd does not overwrite the host's plist edit on flush.
- (void)setAnisetteURL:(NSString*)url {
    if(!handler) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        Class facade = NSClassFromString(@"LCHeadlessSignIn");
        SEL entry = @selector(setAnisetteURL:completion:);
        if(!facade || ![facade respondsToSelector:entry]) {
            [handler.server anisetteURLSet:nil];
            return;
        }
        [facade setAnisetteURL:url completion:^(NSString* _Nullable effectiveURL) {
            [handler.server anisetteURLSet:effectiveURL];
        }];
    });
}

// Custom v32: p12 certificate signing through the guest facade.
- (void)certSignWithOptionsJSON:(NSString*)optionsJSON {
    if(!handler) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        Class facade = NSClassFromString(@"LCHeadlessSignIn");
        SEL entry = @selector(certSignWithOptionsJSON:progress:completion:);
        if(!facade || ![facade respondsToSelector:entry]) {
            [handler.server certSignFinished:@"{\"ok\":false,\"error\":\"内嵌 SideStore 缺少证书签名入口\"}"]; 
            return;
        }
        [facade certSignWithOptionsJSON:optionsJSON
                               progress:^(NSString* stage) {
                                   [handler.server certSignProgress:stage];
                               }
                             completion:^(NSString* _Nullable resultJSON) {
                                 [handler.server certSignFinished:resultJSON];
                             }];
    });
}

@end
