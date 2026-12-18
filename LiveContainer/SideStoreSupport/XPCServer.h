//
//  XPCServer.h
//  LiveContainer
//
//  Created by s s on 2025/7/20.
//

#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>

__attribute__((swift_attr("@Sendable")))
@protocol RefreshServer
- (void)updateProgress:(double)value;
- (void)finish:(NSString*)error;
// Custom v21: headless sign-in callbacks (host prompts for 2FA code).
- (void)requestVerificationCodeWithPrompt:(NSString*)prompt reply:(void (^)(NSString* _Nullable code))reply;
// Custom v22: 2FA delivery-method chooser (options JSON -> choice).
- (void)requestTwoFactorMethodWithOptions:(NSString*)optionsJSON reply:(void (^)(NSString* _Nullable choice))reply;
- (void)signInFinished:(NSString*)error;
// Custom v23: headless sign-in stage diagnostics (guest -> host UI log).
- (void)signInProgress:(NSString*)stage;
// Custom v30: signed-apps snapshot + ID-sign install callbacks.
- (void)signedAppsResult:(NSString*)json;
// Custom v31: effective Anisette node after guest-side set.
- (void)anisetteURLSet:(NSString*)url;
- (void)installProgress:(double)value;
- (void)installFinished:(NSString*)error;
// Custom v32: p12 certificate signing stage + result JSON.
- (void)certSignProgress:(NSString*)stage;
- (void)certSignFinished:(NSString*)resultJSON;
- (void)onConnection:(NSXPCConnection*)connection;
- (void)finishedLaunching;
- (void)addNotificationRequest:(UNNotificationRequest*)request;
- (void)removePendingNotificationRequestsWithIdentifiers:(NSArray<NSString*>*)identifiers;
@end

@protocol RefreshClient
- (void)refreshAllAppsWithIdentifier:(NSString*)identifier mangledTypeName:(NSString *)mangledTypeName;
// Custom v21: drive embedded SideStore sign-in core headlessly.
// Password transits local XPC only; never log it.
- (void)signInWithEmail:(NSString*)email password:(NSString*)password;
// Custom v30: read-only signed-apps query + ID-sign install of a
// file the host copied into guest Documents/LCInstallInbox.
- (void)fetchSignedApps;
// Custom v33: extensionChoice = AppExtensionCustomization raw
// value (use-main-profile / keep-all / remove-all) or empty.
- (void)installIPAWithFileName:(NSString*)fileName extensionChoice:(NSString*)extensionChoice;
// Custom v31: set Anisette node via guest UserDefaults (cfprefsd-safe).
- (void)setAnisetteURL:(NSString*)url;
// Custom v32: p12 certificate signing. Options JSON carries file
// names (host copied IPA/p12/provision into guest
// Documents/LCCertSignInbox) + edits + action; the certificate
// password transits local XPC once, never log it.
- (void)certSignWithOptionsJSON:(NSString*)optionsJSON;
@end

@interface LiveProcessSideStoreHandler : NSObject
@property (class, readonly, strong) LiveProcessSideStoreHandler* shared;
@property NSXPCConnection* connection;
@property NSObject<RefreshServer>* server;

@end

NSXPCListener* startAnonymousListener(NSObject<RefreshServer>* reporter);
NSData* bookmarkForURL(NSURL* url);

void installSideStoreHooks(void);
void installSideStoreNotificationHooks(void);

@interface SideStoreClient : NSObject<RefreshClient>
@property (class, readonly) SideStoreClient* shared;
- (void) relaunchLC;
@end
