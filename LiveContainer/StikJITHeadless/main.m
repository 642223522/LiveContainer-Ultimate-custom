//
//  main.m
//  StikJITHeadless
//
//  Executed inside LiveProcess.appex as a separate helper process so the host
//  LiveContainer process never attempts to debug itself. Returns structured,
//  sanitized diagnostics back to the host via NSExtensionContext and exits
//  immediately so the helper holds zero CPU/RAM after completion.
//

@import Foundation;
#import "../LiveContainer/FoundationPrivate.h"
#import "../LiveContainer/utils.h"

@interface LiveProcessHandler : NSObject<NSExtensionRequestHandling>
+ (NSExtensionContext *)extensionContext;
+ (NSDictionary *)retrievedAppInfo;
@end

@interface StikJITWrapper : NSObject
+ (NSDictionary *)enableJITWith:(int)pid
                        timeout:(NSTimeInterval)timeout
                    pairingFile:(NSURL *)pairing
                        ddiPath:(NSURL *)ddi
                       scriptJs:(NSString *)script
                    forceScript:(BOOL)forceScript
                     appGroupID:(NSString *)appGroupID;
+ (NSDictionary *)prepareDeviceWithTimeout:(NSTimeInterval)timeout
                               pairingFile:(NSURL *)pairing
                                   ddiPath:(NSURL *)ddi;
+ (NSDictionary *)checkDDIStatusWithTimeout:(NSTimeInterval)timeout
                                pairingFile:(NSURL *)pairing
                                    ddiPath:(NSURL *)ddi;
+ (NSDictionary *)resetCachedDDIWithDdiPath:(NSURL *)ddi;
+ (NSDictionary *)downloadDDIWithDdiPath:(NSURL *)ddi forceRedownload:(BOOL)forceRedownload;
@end

static int StikJITCompleteWithResult(NSDictionary *result, BOOL asCancel, NSString *cancelMessage) {
    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
    if (!context) {
        return asCancel ? 1 : 0;
    }

    if (asCancel) {
        NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
        userInfo[NSLocalizedDescriptionKey] = cancelMessage.length > 0 ? cancelMessage : @"Built-in StikJIT failed.";
        if (result) {
            userInfo[@"stikjitResult"] = result;
        }
        [context cancelRequestWithError:[NSError errorWithDomain:@"StikJIT" code:1 userInfo:userInfo]];
        return 1;
    }

    NSExtensionItem *outItem = [NSExtensionItem new];
    outItem.userInfo = result ?: @{@"success": @YES};
    dispatch_semaphore_t flushed = dispatch_semaphore_create(0);
    [context completeRequestReturningItems:@[outItem] completionHandler:^(BOOL expired) {
        (void)expired;
        dispatch_semaphore_signal(flushed);
    }];
    // Wait strictly for XPC reply flush (event-driven, bounded only as safety net against dead host)
    dispatch_semaphore_wait(flushed, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)));
    return 0;
}

static int StikJITExitWithError(NSString *errorMessage, NSDictionary *partialResult) {
    NSLog(@"[StikJITHeadless] Error: %@", errorMessage);
    NSMutableDictionary *res = partialResult ? [partialResult mutableCopy] : [NSMutableDictionary dictionary];
    res[@"success"] = @NO;
    res[@"error"] = errorMessage ?: @"Unknown StikJIT error";
    return StikJITCompleteWithResult(res, YES, errorMessage);
}

static int StikJITRunPayload(NSDictionary *appInfo) {
    // Consume all sandbox extension tokens issued by the host (SideStore/Documents and/or Documents/StikJIT)
    NSArray<NSString *> *tokens = appInfo[@"sandboxExtensions"];
    if ([tokens isKindOfClass:NSArray.class]) {
        for (NSString *tok in tokens) {
            if ([tok isKindOfClass:NSString.class] && tok.length > 0) {
                sandbox_extension_consume(tok.UTF8String);
            }
        }
    } else {
        NSString *singleTok = appInfo[@"sandboxExtension"];
        if ([singleTok isKindOfClass:NSString.class] && singleTok.length > 0) {
            if (sandbox_extension_consume(singleTok.UTF8String) < 1) {
                return StikJITExitWithError(@"Failed to consume sandbox extension for pairing/DDI storage.", nil);
            }
        }
    }

    NSString *ddiPathStr = appInfo[@"ddiPath"];
    if (![ddiPathStr isKindOfClass:NSString.class] || ddiPathStr.length == 0) {
        NSString *singleTok = appInfo[@"sandboxExtension"];
        NSString *fallbackBase = [singleTok componentsSeparatedByString:@";"].lastObject;
        ddiPathStr = [fallbackBase stringByAppendingPathComponent:@"DMG"];
    }
    NSURL *ddiURL = [NSURL fileURLWithPath:ddiPathStr isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:ddiURL withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *operation = appInfo[@"operation"] ?: @"enableJIT";
    Class wrapperClass = NSClassFromString(@"StikJITWrapper");
    if (!wrapperClass) {
        return StikJITExitWithError(@"StikJITWrapper class could not be loaded.", nil);
    }

    if ([operation isEqualToString:@"resetDDI"]) {
        NSDictionary *res = [wrapperClass resetCachedDDIWithDdiPath:ddiURL];
        BOOL ok = [res[@"success"] boolValue];
        return StikJITCompleteWithResult(res, !ok, res[@"error"]);
    }

    if ([operation isEqualToString:@"downloadDDI"]) {
        BOOL forceRedownload = (appInfo[@"forceRedownload"] == nil) ? YES : [appInfo[@"forceRedownload"] boolValue];
        NSDictionary *res = [wrapperClass downloadDDIWithDdiPath:ddiURL forceRedownload:forceRedownload];
        return StikJITCompleteWithResult(res, NO, nil);
    }

    NSString *pairingPathStr = appInfo[@"pairingFilePath"];
    if (![pairingPathStr isKindOfClass:NSString.class] || pairingPathStr.length == 0) {
        NSString *singleTok = appInfo[@"sandboxExtension"];
        NSString *fallbackBase = [singleTok componentsSeparatedByString:@";"].lastObject;
        pairingPathStr = [fallbackBase stringByAppendingPathComponent:@"ALTPairingFile.mobiledevicepairing"];
    }
    NSURL *pairingURL = [NSURL fileURLWithPath:pairingPathStr];
    if (![NSFileManager.defaultManager fileExistsAtPath:pairingURL.path]) {
        return StikJITExitWithError(@"Pairing file not found. Import a pairing file in Performance & JIT Center or pair via built-in SideStore.", @{
            @"stage": @"pairing_missing"
        });
    }

    NSTimeInterval timeout = [appInfo[@"timeout"] doubleValue];
    if (timeout <= 0) {
        timeout = 5.0;
    }

    if ([operation isEqualToString:@"prepareDevice"]) {
        NSDictionary *res = [wrapperClass prepareDeviceWithTimeout:timeout pairingFile:pairingURL ddiPath:ddiURL];
        // Return structured readiness via completion even when unreachable/failed so UI gets full details cleanly.
        return StikJITCompleteWithResult(res, NO, nil);
    }

    if ([operation isEqualToString:@"checkDDI"]) {
        NSDictionary *res = [wrapperClass checkDDIStatusWithTimeout:timeout pairingFile:pairingURL ddiPath:ddiURL];
        return StikJITCompleteWithResult(res, NO, nil);
    }

    // Default operation: enableJIT
    pid_t pid = (pid_t)[appInfo[@"pid"] intValue];
    if (pid <= 0) {
        return StikJITExitWithError(@"Invalid target PID for built-in StikJIT.", nil);
    }
    NSString *scriptJs = appInfo[@"script"];
    BOOL forceScript = [appInfo[@"forceScript"] boolValue];
    NSString *appGroupID = [appInfo[@"appGroupID"] isKindOfClass:NSString.class] ? appInfo[@"appGroupID"] : @"";

    NSDictionary *res = [wrapperClass enableJITWith:pid
                                            timeout:timeout
                                        pairingFile:pairingURL
                                            ddiPath:ddiURL
                                           scriptJs:scriptJs
                                        forceScript:forceScript
                                         appGroupID:appGroupID];
    if ([res[@"success"] boolValue]) {
        return StikJITCompleteWithResult(res, NO, nil);
    }

    NSString *error = res[@"error"] ?: @"Unknown StikJIT error";
    if ([error containsString:@"Timed out"] || [error containsString:@"Connection refused"] || [error containsString:@"unreachable"] || [error containsString:@"10.7.0.1"]) {
        error = [error stringByAppendingString:@"\n\nPlease verify LocalDevVPN is connected (10.7.0.1 tunnel active) and Developer Mode is enabled."];
    }
    return StikJITExitWithError(error, res);
}

int StikJITHeadlessMain(int argc, char *argv[], char *envp[], char *apple[]) {
    (void)argc;
    (void)argv;
    (void)envp;
    (void)apple;
    if (@available(iOS 17.4, *)) {
        // Supported
    } else {
        return StikJITExitWithError(@"Built-in StikJIT requires iOS 17.4 or later.", nil);
    }

    NSDictionary *appInfo = [NSClassFromString(@"LiveProcessHandler") retrievedAppInfo];
    if (!appInfo) {
        return StikJITExitWithError(@"Missing LiveProcess payload dictionary.", nil);
    }

    // Run blocking StikJIT/debugserver work off the main thread so LiveProcess.appex's
    // main CFRunLoop stays alive and responsive to ExtensionFoundation / pkd XPC messages
    // throughout long-lived interactive TXM universal.js sessions.
    __block int exitCode = 0;
    __block BOOL payloadFinished = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            exitCode = StikJITRunPayload(appInfo);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            payloadFinished = YES;
            CFRunLoopStop(CFRunLoopGetMain());
        });
    });
    while (!payloadFinished) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 30.0, false);
    }
    return exitCode;
}
