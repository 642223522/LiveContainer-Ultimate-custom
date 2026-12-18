@import Foundation;

@class UINavigationItem;

@interface LCSharedUtils : NSObject
+ (NSArray<NSString *> *_Nonnull)supportedAppLanguages NS_SWIFT_NAME(supportedAppLanguages());
+ (NSString *_Nonnull)appLanguage NS_SWIFT_NAME(appLanguage());
+ (NSString *_Nonnull)localizedAppStringForKey:(NSString *_Nonnull)key NS_SWIFT_NAME(localizedAppString(forKey:));
+ (void)addReturnToLiveContainerButtonToNavigationItem:(UINavigationItem *_Nonnull)navigationItem;
+ (NSString*) teamIdentifier;
+ (NSString *)appGroupID;
+ (NSURL*) appGroupPath;
+ (NSString *)certificatePassword;
+ (BOOL)launchToGuestAppWithClassicMode:(NSUInteger)classicMode;
+ (BOOL)launchToGuestAppWithURL:(NSURL *)url;
+ (void)setWebPageUrlForNextLaunch:(NSString*)urlString;
+ (BOOL)isLCSchemeInUse:(NSString*)lc;
+ (NSString*)getContainerUsingLCSchemeWithFolderName:(NSString*)folderName;
+ (void)setContainerUsingByLC:(NSString*)lc folderName:(NSString*)folderName auditToken:(uint64_t)val57;
+ (void)moveSharedAppFolderBack;
+ (NSBundle*)findBundleWithBundleId:(NSString*)bundleId isSharedAppOut:(bool*)isSharedAppOut;
+ (void)dumpPreferenceToPath:(NSString*)plistLocationTo dataUUID:(NSString*)dataUUID;
+ (NSString*)findDefaultContainerWithBundleId:(NSString*)bundleId;
+ (NSArray<NSString*>*)lcUnorderedUrlSchemes;
+ (NSArray<NSString*>*)lcUrlSchemes;
+ (NSString *)liveProcessBundleIdentifier;
+ (BOOL)isExternalAppAvailableForURL:(NSURL *)url;
@end
