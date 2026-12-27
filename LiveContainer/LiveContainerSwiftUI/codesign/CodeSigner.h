//
//  CodeSigner.h
//  codesign
//
//  Created by s s on 1/15/26.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SecuritySigner : NSObject
+ (NSProgress *)signWithAppURL:(NSURL *)appURL key:(nullable NSData *)key pass:(nullable NSString *)pass completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler;
+ (NSProgress *)signWithFileURLs:(NSArray<NSURL *> *)fileURLs key:(nullable NSData *)key pass:(nullable NSString *)pass completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler;
+ (BOOL)adhocSignMachOAtPath:(NSURL *)fileURL bundleId:(nullable NSString *)bundleId entitlementData:(NSData *)entitlementData;

/// 缝合怪 V43 desktop (home-screen) signing: sign every Mach-O in
/// the .app bundle with the p12 identity, per-executable
/// identifier + entitlements. `identifiers` / `entitlements` are
/// keyed by absolute file path: main app / appex / framework
/// executables get their own bundle identifier, main + appex get
/// their provisioning-profile entitlements (plist XML data; the
/// FADE7171 blob header is added here unless already present).
/// Mach-Os absent from `identifiers` (loose dylibs) are signed
/// with their file name as identifier and no entitlements.
/// Unlike signWithAppURL (guest re-sign: host bundle ID, no
/// entitlements — unchanged), this is for OTA desktop installs.
+ (NSProgress *)signBundleForDesktopAtURL:(NSURL *)appURL
                                      key:(nullable NSData *)key
                                     pass:(nullable NSString *)pass
                              identifiers:(NSDictionary<NSString *, NSString *> *)identifiers
                             entitlements:(NSDictionary<NSString *, NSData *> *)entitlements
                        completionHandler:(void (^)(BOOL success, NSError * _Nullable error))completionHandler;
@end

/// C bridge for the Swift pipeline: CodeSigner.h is not in the
/// Swift bridging header, so HostSignV25 declares this symbol
/// with @_silgen_name instead of widening the bridging header.
NSProgress *LCSignBundleForDesktop(NSURL *appURL,
                                   NSData * _Nullable key,
                                   NSString * _Nullable pass,
                                   NSDictionary<NSString *, NSString *> *identifiers,
                                   NSDictionary<NSString *, NSData *> *entitlements,
                                   void (^completionHandler)(BOOL success, NSError * _Nullable error));

@interface LCCertWrapper : NSObject
@property(nonatomic, readonly, nullable) NSString *organizationalUnit;
@property(nonatomic, readonly) NSDate *notValidAfter;
- (instancetype)init NS_UNAVAILABLE;
+ (nullable instancetype)certificateWithPKCS12Data:(nullable NSData *)data password:(nullable NSString *)password error:(NSError **)error;
- (BOOL)checkValidityWithError:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
