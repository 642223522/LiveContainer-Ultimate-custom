//
//  StikJITHeadlessSpawner.m
//  LiveContainerShared
//
//  Event-driven (zero fixed sleep) helper launcher for Built-in StikJIT 2.0.1
//  plus real host entitlement / provisioning-profile / Mach memory / LocalDevVPN
//  diagnostics shared by LiveContainer and LiveContainerSwiftUI.
//

@import Foundation;
@import Security;
#import "../LiveContainer/FoundationPrivate.h"
#import "../LiveContainer/LCSharedUtils.h"
#import "../LiveContainer/utils.h"
#import <mach/mach.h>
#import <os/proc.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <net/if.h>
#import <sys/socket.h>
#import <poll.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>
#import <stdlib.h>
#import <dlfcn.h>

static NSString *const kLastJITDiagKey = @"LCUltimateLastJITDiagnostic";
static NSString *const kDDISourceModeKey = @"LCUltimateDDISourceMode";

static BOOL LCDeviceUsesCryptexDDI(void) {
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    return (v.majorVersion > 26) || (v.majorVersion == 26 && v.minorVersion >= 4);
}

static NSString *LCCurrentDDISuiteName(BOOL usesCryptex) {
    return usesCryptex ? @"Xcode_iOS_DDI_Cryptex" : @"Xcode_iOS_DDI_Personalized";
}

static NSString *LCCurrentDDIMountMethod(BOOL usesCryptex) {
    return usesCryptex ? @"cryptex" : @"personalized";
}

static NSArray<NSString *> *LCRequiredDDIFilenames(BOOL usesCryptex) {
    if (usesCryptex) {
        return @[
            @"BuildManifest.plist",
            @"Image.dmg",
            @"Image.dmg.trustcache",
            @"Image.dmg.cryptex_info",
            @"Image.dmg.root_hash",
        ];
    }
    return @[
        @"BuildManifest.plist",
        @"Image.dmg",
        @"Image.dmg.trustcache",
    ];
}

static NSBundle *LCHostMainAppBundle(void) {
    NSBundle *lcMain = [NSUserDefaults respondsToSelector:@selector(lcMainBundle)] ? NSUserDefaults.lcMainBundle : nil;
    NSBundle *base = lcMain ?: NSBundle.mainBundle;
    if ([base.bundlePath hasSuffix:@".appex"]) {
        NSString *appPath = base.bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        NSBundle *appBundle = [NSBundle bundleWithPath:appPath];
        if (appBundle) return appBundle;
    }
    return base;
}

static NSString *LCResolveBundledDDISuitePath(BOOL usesCryptex) {
    NSString *suite = LCCurrentDDISuiteName(usesCryptex);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *roots = [NSMutableArray array];
    NSString *hostPath = LCHostMainAppBundle().bundlePath;
    if (hostPath.length > 0) {
        [roots addObject:[hostPath stringByAppendingPathComponent:@"BundledDDI"]];
    }
    NSString *mainPath = NSBundle.mainBundle.bundlePath;
    if (mainPath.length > 0 && ![mainPath isEqualToString:hostPath]) {
        [roots addObject:[mainPath stringByAppendingPathComponent:@"BundledDDI"]];
        [roots addObject:[[mainPath stringByAppendingPathComponent:@"../../BundledDDI"] stringByStandardizingPath]];
    }
    Class sharedCls = NSClassFromString(@"LCSharedUtils");
    if (sharedCls) {
        NSString *fwPath = [NSBundle bundleForClass:sharedCls].bundlePath;
        if (fwPath.length > 0) {
            [roots addObject:[[fwPath stringByAppendingPathComponent:@"../../BundledDDI"] stringByStandardizingPath]];
        }
    }
    for (NSString *root in roots) {
        NSString *candidate = [root stringByAppendingPathComponent:suite];
        NSString *img = [candidate stringByAppendingPathComponent:@"Image.dmg"];
        if ([fm fileExistsAtPath:img]) {
            return candidate;
        }
    }
    return nil;
}

static BOOL LCDDIDirectoryIsComplete(NSString *dirPath, BOOL usesCryptex) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *required = LCRequiredDDIFilenames(usesCryptex);
    for (NSString *fname in required) {
        NSString *p = [dirPath stringByAppendingPathComponent:fname];
        NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
        if (!attrs || ![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
            return NO;
        }
        if ([attrs[NSFileSize] unsignedLongLongValue] == 0) {
            return NO;
        }
    }
    if (!usesCryptex) {
        for (NSString *extra in @[@"Image.dmg.cryptex_info", @"Image.dmg.root_hash"]) {
            if ([fm fileExistsAtPath:[dirPath stringByAppendingPathComponent:extra]]) {
                return NO;
            }
        }
    }
    return YES;
}

static void LCWriteStikDebugDDIMountMethod(NSString *homePath, NSString *ddiDir, NSString *mountMethod) {
    if (ddiDir.length > 0 && mountMethod.length > 0) {
        NSString *markerPath = [ddiDir stringByAppendingPathComponent:@"MountMethod"];
        [mountMethod writeToFile:markerPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    if (homePath.length == 0 || mountMethod.length == 0) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *prefsDir = [homePath stringByAppendingPathComponent:@"Library/Preferences"];
    [fm createDirectoryAtPath:prefsDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *plistPath = [prefsDir stringByAppendingPathComponent:@"com.stik.stikdebug.plist"];
    NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:plistPath] ?: [NSMutableDictionary dictionary];
    prefs[@"DDIMountMethod"] = mountMethod;
    [prefs writeToFile:plistPath atomically:YES];
}

static NSUserDefaults *LCSharedUserDefaults(void) {
    // Inside a guest app, NUDGuestHooksInit() redirects newly created NSUserDefaults(suiteName:)
    // instances into the guest container. Always prefer NSUserDefaults.lcSharedDefaults, which was
    // initialized against the real App Group before guest hooks ran.
    if ([NSUserDefaults respondsToSelector:@selector(lcSharedDefaults)]) {
        NSUserDefaults *preInit = NSUserDefaults.lcSharedDefaults;
        if (preInit) return preInit;
    }
    NSString *groupID = [LCSharedUtils appGroupID];
    if (groupID.length > 0 && ![groupID isEqualToString:@"Unknown"]) {
        NSUserDefaults *suite = [[NSUserDefaults alloc] initWithSuiteName:groupID];
        if (suite) return suite;
    }
    return NSUserDefaults.standardUserDefaults;
}

static BOOL LCHostHasEntitlement(CFStringRef key) {
#if TARGET_OS_SIMULATOR
    return YES;
#else
    void *task = SecTaskCreateFromSelf(NULL);
    if (!task) return NO;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, key, NULL);
    BOOL granted = NO;
    if (value) {
        if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
            granted = CFBooleanGetValue((CFBooleanRef)value);
        }
        CFRelease(value);
    }
    CFRelease(task);
    return granted;
#endif
}

static NSDictionary *LCReadProvisioningProfileEntitlements(NSString **profileStatusOut) {
    NSBundle *hostBundle = LCHostMainAppBundle();
    NSString *profilePath = [hostBundle pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (!profilePath || ![NSFileManager.defaultManager fileExistsAtPath:profilePath]) {
        profilePath = [NSBundle.mainBundle pathForResource:@"embedded" ofType:@"mobileprovision"];
    }
    if (!profilePath || ![NSFileManager.defaultManager fileExistsAtPath:profilePath]) {
        if (profileStatusOut) *profileStatusOut = @"missing";
        return @{};
    }
    NSData *rawData = [NSData dataWithContentsOfFile:profilePath];
    if (!rawData || rawData.length == 0) {
        if (profileStatusOut) *profileStatusOut = @"unreadable";
        return @{};
    }

    NSData *startMarker = [@"<plist" dataUsingEncoding:NSASCIIStringEncoding];
    NSData *endMarker = [@"</plist>" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange startRange = [rawData rangeOfData:startMarker options:0 range:NSMakeRange(0, rawData.length)];
    if (startRange.location == NSNotFound) {
        if (profileStatusOut) *profileStatusOut = @"parse_failed";
        return @{};
    }
    NSRange endRange = [rawData rangeOfData:endMarker options:0 range:NSMakeRange(startRange.location, rawData.length - startRange.location)];
    if (endRange.location == NSNotFound) {
        if (profileStatusOut) *profileStatusOut = @"parse_failed";
        return @{};
    }
    NSUInteger xmlLen = (endRange.location + endRange.length) - startRange.location;
    NSData *xmlData = [rawData subdataWithRange:NSMakeRange(startRange.location, xmlLen)];
    NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:xmlData options:0 format:NULL error:nil];
    if (![plist isKindOfClass:NSDictionary.class]) {
        if (profileStatusOut) *profileStatusOut = @"parse_failed";
        return @{};
    }
    NSDictionary *ents = plist[@"Entitlements"];
    if ([ents isKindOfClass:NSDictionary.class]) {
        if (profileStatusOut) *profileStatusOut = @"present";
        return ents;
    }
    if (profileStatusOut) *profileStatusOut = @"no_entitlements_dict";
    return @{};
}

// Verifies UDP loopback to 10.7.0.1 using an unconnected listener + separate sender.
// Works for BOTH L3 IP-swap TUNs (LocalDevVPN, Surge/Loon/Shadowrocket reflect) AND
// L4 UDP-forwarding proxy loopbacks (Stash / Mihomo / Karing) with zero false positives.
static BOOL LCTestLocalDevVPNLoopback(const uint32_t *utunAddrs, size_t addrCount, int timeoutMs, NSString **routeLocalIPOut) {
    (void)utunAddrs;
    (void)addrCount;

    int recvFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (recvFD < 0) return NO;
    int sendFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (sendFD < 0) {
        close(recvFD);
        return NO;
    }

    BOOL ok = NO;
    do {
        struct sockaddr_in bindAddr = {0};
        bindAddr.sin_len = sizeof(struct sockaddr_in);
        bindAddr.sin_family = AF_INET;
        bindAddr.sin_addr.s_addr = htonl(INADDR_ANY);
        bindAddr.sin_port = 0;
        if (bind(recvFD, (struct sockaddr *)&bindAddr, sizeof(bindAddr)) != 0) break;

        socklen_t len = sizeof(bindAddr);
        if (getsockname(recvFD, (struct sockaddr *)&bindAddr, &len) != 0 || bindAddr.sin_port == 0) break;

        struct sockaddr_in peer = {0};
        peer.sin_len = sizeof(struct sockaddr_in);
        peer.sin_family = AF_INET;
        peer.sin_port = bindAddr.sin_port;
        if (inet_pton(AF_INET, "10.7.0.1", &peer.sin_addr) != 1) break;

        if (connect(sendFD, (struct sockaddr *)&peer, sizeof(peer)) != 0) break;

        struct sockaddr_in local = {0};
        len = sizeof(local);
        if (getsockname(sendFD, (struct sockaddr *)&local, &len) == 0) {
            char routeBuf[INET_ADDRSTRLEN] = {0};
            if (inet_ntop(AF_INET, &local.sin_addr, routeBuf, sizeof(routeBuf)) && routeLocalIPOut) {
                *routeLocalIPOut = [NSString stringWithUTF8String:routeBuf];
            }
        }

        uint8_t nonce[16];
        arc4random_buf(nonce, sizeof(nonce));
        ssize_t sent = send(sendFD, nonce, sizeof(nonce), MSG_DONTWAIT);
        if (sent != (ssize_t)sizeof(nonce)) break;

        struct pollfd pfd = { .fd = recvFD, .events = POLLIN, .revents = 0 };
        int pollRes = poll(&pfd, 1, timeoutMs);
        if (pollRes <= 0 || !(pfd.revents & POLLIN)) break;

        uint8_t buf[64];
        ssize_t recvd = recv(recvFD, buf, sizeof(buf), MSG_DONTWAIT);
        if (recvd == (ssize_t)sizeof(nonce) && memcmp(buf, nonce, sizeof(nonce)) == 0) {
            ok = YES;
        }
    } while (0);

    close(sendFD);
    close(recvFD);
    return ok;
}

// Verifies TCP loopback to 10.7.0.1 directly by binding a local ephemeral TCP listener
// (0.0.0.0:P), connecting a client socket to 10.7.0.1:P, and verifying a cryptographic
// 16-byte nonce arrives on the accepted socket.
// Zero false positives (fake proxy TUNs can never deliver our nonce to our own listener)
// and detects Stash built-in loopback, Surge/Loon/Shadowrocket reflect, ClashMi/Karing,
// and LocalDevVPN even when lockdownd:62078 is cold or unused on iOS 27 RemotePairing.
static BOOL LCTestTCPLoopbackSelfEcho(int timeoutMs, NSString **routeLocalIPOut) {
    int listenFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (listenFD < 0) return NO;
    int clientFD = -1;
    int acceptedFD = -1;
    BOOL ok = NO;

    do {
        int one = 1;
        setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
        int lflags = fcntl(listenFD, F_GETFL, 0);
        if (lflags >= 0) fcntl(listenFD, F_SETFL, lflags | O_NONBLOCK);

        struct sockaddr_in laddr = {0};
        laddr.sin_len = sizeof(struct sockaddr_in);
        laddr.sin_family = AF_INET;
        laddr.sin_addr.s_addr = htonl(INADDR_ANY);
        laddr.sin_port = 0;
        if (bind(listenFD, (struct sockaddr *)&laddr, sizeof(laddr)) != 0) break;
        if (listen(listenFD, 2) != 0) break;

        socklen_t llen = sizeof(laddr);
        if (getsockname(listenFD, (struct sockaddr *)&laddr, &llen) != 0 || laddr.sin_port == 0) break;

        clientFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
        if (clientFD < 0) break;
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        int cflags = fcntl(clientFD, F_GETFL, 0);
        if (cflags >= 0) fcntl(clientFD, F_SETFL, cflags | O_NONBLOCK);

        struct sockaddr_in peer = {0};
        peer.sin_len = sizeof(struct sockaddr_in);
        peer.sin_family = AF_INET;
        peer.sin_port = laddr.sin_port;
        if (inet_pton(AF_INET, "10.7.0.1", &peer.sin_addr) != 1) break;

        int cres = connect(clientFD, (struct sockaddr *)&peer, sizeof(peer));
        if (cres != 0 && errno != EINPROGRESS) break;

        uint8_t nonce[16];
        arc4random_buf(nonce, sizeof(nonce));
        size_t sentBytes = 0;
        uint8_t recvBuf[32];
        size_t recvBytes = 0;
        BOOL clientConnected = (cres == 0);
        if (clientConnected) {
            struct sockaddr_in clocal = {0};
            socklen_t clen = sizeof(clocal);
            if (getsockname(clientFD, (struct sockaddr *)&clocal, &clen) == 0) {
                char routeBuf[INET_ADDRSTRLEN] = {0};
                if (inet_ntop(AF_INET, &clocal.sin_addr, routeBuf, sizeof(routeBuf)) && routeLocalIPOut) {
                    *routeLocalIPOut = [NSString stringWithUTF8String:routeBuf];
                }
            }
        }

        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + ((double)timeoutMs / 1000.0);
        while (CFAbsoluteTimeGetCurrent() < deadline) {
            int remMs = (int)((deadline - CFAbsoluteTimeGetCurrent()) * 1000.0);
            if (remMs <= 0) break;

            struct pollfd pfds[3];
            nfds_t nfds = 0;
            int idxListen = -1, idxClient = -1, idxAccept = -1;

            if (acceptedFD < 0) {
                idxListen = (int)nfds;
                pfds[nfds++] = (struct pollfd){ .fd = listenFD, .events = POLLIN, .revents = 0 };
            }
            if (!clientConnected || sentBytes < sizeof(nonce)) {
                idxClient = (int)nfds;
                pfds[nfds++] = (struct pollfd){ .fd = clientFD, .events = POLLOUT, .revents = 0 };
            }
            if (acceptedFD >= 0 && recvBytes < sizeof(nonce)) {
                idxAccept = (int)nfds;
                pfds[nfds++] = (struct pollfd){ .fd = acceptedFD, .events = POLLIN, .revents = 0 };
            }

            if (nfds == 0) break;
            int pres = poll(pfds, nfds, remMs);
            if (pres <= 0) break;

            if (idxClient >= 0 && (pfds[idxClient].revents & (POLLOUT | POLLERR | POLLHUP))) {
                if (!clientConnected) {
                    int soErr = 0;
                    socklen_t soLen = sizeof(soErr);
                    if (getsockopt(clientFD, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) {
                        break;
                    }
                    clientConnected = YES;
                    struct sockaddr_in clocal = {0};
                    socklen_t clen = sizeof(clocal);
                    if (getsockname(clientFD, (struct sockaddr *)&clocal, &clen) == 0) {
                        char routeBuf[INET_ADDRSTRLEN] = {0};
                        if (inet_ntop(AF_INET, &clocal.sin_addr, routeBuf, sizeof(routeBuf)) && routeLocalIPOut) {
                            *routeLocalIPOut = [NSString stringWithUTF8String:routeBuf];
                        }
                    }
                }
                if (clientConnected && sentBytes < sizeof(nonce)) {
                    ssize_t n = send(clientFD, nonce + sentBytes, sizeof(nonce) - sentBytes, MSG_DONTWAIT);
                    if (n > 0) {
                        sentBytes += (size_t)n;
                    } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                        break;
                    }
                }
            }

            if (idxListen >= 0 && (pfds[idxListen].revents & POLLIN)) {
                struct sockaddr_in fromAddr = {0};
                socklen_t fromLen = sizeof(fromAddr);
                acceptedFD = accept(listenFD, (struct sockaddr *)&fromAddr, &fromLen);
                if (acceptedFD >= 0) {
                    int aflags = fcntl(acceptedFD, F_GETFL, 0);
                    if (aflags >= 0) fcntl(acceptedFD, F_SETFL, aflags | O_NONBLOCK);
                }
            }

            if (idxAccept >= 0 && (pfds[idxAccept].revents & (POLLIN | POLLHUP | POLLERR))) {
                ssize_t n = recv(acceptedFD, recvBuf + recvBytes, sizeof(nonce) - recvBytes, MSG_DONTWAIT);
                if (n > 0) {
                    recvBytes += (size_t)n;
                    if (recvBytes == sizeof(nonce)) {
                        if (memcmp(recvBuf, nonce, sizeof(nonce)) == 0) {
                            ok = YES;
                        }
                        break;
                    }
                } else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK)) {
                    break;
                }
            }
        }
    } while (0);

    if (acceptedFD >= 0) close(acceptedFD);
    if (clientFD >= 0) close(clientFD);
    close(listenFD);
    return ok;
}

// Verifies TCP-level local loopback (e.g. proxy clients forwarding 10.7.0.1 TCP to the local device)
// by performing an unencrypted lockdownd QueryType handshake on 10.7.0.1:62078.
// Prevents false positives from proxy TUNs that accept TCP locally without actually looping back.
static BOOL LCTestTCPRealLockdownLoopback(int timeoutMs, NSString **routeLocalIPOut) {
    int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) return NO;

    int noSigPipe = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }

    BOOL ok = NO;
    do {
        struct sockaddr_in peer = {0};
        peer.sin_len = sizeof(struct sockaddr_in);
        peer.sin_family = AF_INET;
        peer.sin_port = htons(62078);
        if (inet_pton(AF_INET, "10.7.0.1", &peer.sin_addr) != 1) break;

        int cres = connect(fd, (struct sockaddr *)&peer, sizeof(peer));
        if (cres != 0) {
            if (errno != EINPROGRESS) break;
            struct pollfd wpfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
            if (poll(&wpfd, 1, timeoutMs) <= 0 || !(wpfd.revents & POLLOUT)) break;
            int soErr = 0;
            socklen_t soLen = sizeof(soErr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) break;
        }

        struct sockaddr_in local = {0};
        socklen_t localLen = sizeof(local);
        if (getsockname(fd, (struct sockaddr *)&local, &localLen) == 0) {
            char routeBuf[INET_ADDRSTRLEN] = {0};
            if (inet_ntop(AF_INET, &local.sin_addr, routeBuf, sizeof(routeBuf)) && routeLocalIPOut) {
                *routeLocalIPOut = [NSString stringWithUTF8String:routeBuf];
            }
        }

        static const char kQueryPlist[] =
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
            "<plist version=\"1.0\"><dict><key>Request</key><string>QueryType</string></dict></plist>";
        uint32_t bodyLen = (uint32_t)(sizeof(kQueryPlist) - 1);
        uint32_t beLen = htonl(bodyLen);
        uint8_t packet[4 + sizeof(kQueryPlist)];
        memcpy(packet, &beLen, 4);
        memcpy(packet + 4, kQueryPlist, bodyLen);
        size_t totalToSend = 4 + (size_t)bodyLen;
        size_t totalSent = 0;
        while (totalSent < totalToSend) {
            ssize_t n = send(fd, packet + totalSent, totalToSend - totalSent, MSG_DONTWAIT);
            if (n > 0) {
                totalSent += (size_t)n;
            } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                struct pollfd spfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
                if (poll(&spfd, 1, timeoutMs) <= 0) break;
            } else {
                break;
            }
        }
        if (totalSent != totalToSend) break;

        uint8_t resp[1024];
        size_t totalRead = 0;
        uint32_t expectedTotal = 0;
        int remainingMs = timeoutMs;
        while (totalRead < sizeof(resp) - 1 && remainingMs > 0) {
            struct pollfd rpfd = { .fd = fd, .events = POLLIN, .revents = 0 };
            int pres = poll(&rpfd, 1, remainingMs);
            if (pres <= 0 || !(rpfd.revents & POLLIN)) break;
            ssize_t n = recv(fd, resp + totalRead, sizeof(resp) - 1 - totalRead, MSG_DONTWAIT);
            if (n <= 0) break;
            totalRead += (size_t)n;
            if (expectedTotal == 0 && totalRead >= 4) {
                uint32_t respBeLen = 0;
                memcpy(&respBeLen, resp, 4);
                uint32_t respLen = ntohl(respBeLen);
                if (respLen > 0 && respLen <= 4096) {
                    expectedTotal = 4 + respLen;
                }
            }
            if (expectedTotal > 0 && totalRead >= expectedTotal) break;
            remainingMs -= 40;
        }
        if (totalRead > 4) {
            resp[totalRead] = '\0';
            if (strstr((const char *)(resp + 4), "com.apple.mobile.lockdown") != NULL) {
                ok = YES;
            } else {
                NSData *plistData = [NSData dataWithBytes:(resp + 4) length:(totalRead - 4)];
                id plistObj = [NSPropertyListSerialization propertyListWithData:plistData options:0 format:NULL error:nil];
                if ([plistObj isKindOfClass:NSDictionary.class]) {
                    NSString *typeStr = ((NSDictionary *)plistObj)[@"Type"];
                    if ([typeStr isKindOfClass:NSString.class] && [typeStr containsString:@"lockdown"]) {
                        ok = YES;
                    }
                }
            }
        }
    } while (0);

    close(fd);
    return ok;
}

static NSDictionary *LCDetectLocalDevVPNInterface(void) {
    struct ifaddrs *ifaddr = NULL;
    BOOL hasAnyUtunUp = NO;
    BOOL wifiActive = NO;
    BOOL cellularActive = NO;
    NSString *matchedIfName = @"";
    NSString *matchedLocalIP = @"";
    uint32_t utunAddrs[32];
    size_t utunAddrCount = 0;
    NSMutableDictionary<NSString *, NSString *> *ipToIfName = [NSMutableDictionary dictionary];

    if (getifaddrs(&ifaddr) == 0 && ifaddr != NULL) {
        for (struct ifaddrs *ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || !ifa->ifa_name) continue;
            unsigned int flags = ifa->ifa_flags;
            if ((flags & IFF_UP) == 0) continue;

            NSString *name = [NSString stringWithUTF8String:ifa->ifa_name];
            BOOL isRunning = (flags & IFF_RUNNING) != 0;

            // Detect active Wi-Fi (en0/en1) vs Cellular (pdp_ip*) with real non-link-local addresses.
            if (isRunning && ([name isEqualToString:@"en0"] || [name isEqualToString:@"en1"] || [name hasPrefix:@"pdp_ip"])) {
                BOOL hasValidAddr = NO;
                if (ifa->ifa_addr->sa_family == AF_INET) {
                    struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
                    uint32_t hostIP = ntohl(sin->sin_addr.s_addr);
                    BOOL isZero = (hostIP == 0);
                    BOOL isLoopback = ((hostIP & 0xFF000000u) == 0x7F000000u);
                    BOOL isLinkLocal = ((hostIP & 0xFFFF0000u) == 0xA9FE0000u);
                    if (!isZero && !isLoopback && !isLinkLocal) {
                        hasValidAddr = YES;
                    }
                } else if (ifa->ifa_addr->sa_family == AF_INET6) {
                    struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)ifa->ifa_addr;
                    if (!IN6_IS_ADDR_UNSPECIFIED(&sin6->sin6_addr) &&
                        !IN6_IS_ADDR_LOOPBACK(&sin6->sin6_addr) &&
                        !IN6_IS_ADDR_LINKLOCAL(&sin6->sin6_addr)) {
                        hasValidAddr = YES;
                    }
                }
                if (hasValidAddr) {
                    if ([name hasPrefix:@"pdp_ip"]) {
                        cellularActive = YES;
                    } else {
                        wifiActive = YES;
                    }
                }
            }

            if (![name hasPrefix:@"utun"]) continue;
            hasAnyUtunUp = YES;

            if (ifa->ifa_addr->sa_family == AF_INET) {
                char addrBuf[INET_ADDRSTRLEN] = {0};
                struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
                if (utunAddrCount < (sizeof(utunAddrs) / sizeof(utunAddrs[0]))) {
                    utunAddrs[utunAddrCount++] = sin->sin_addr.s_addr;
                }
                if (inet_ntop(AF_INET, &sin->sin_addr, addrBuf, sizeof(addrBuf))) {
                    NSString *ip = [NSString stringWithUTF8String:addrBuf];
                    if (ip.length > 0) {
                        ipToIfName[ip] = name;
                    }
                    // LocalDevVPN assigns 10.7.1.1 (local) -> 10.7.0.1 (peer); also accept 10.7.0.x variants.
                    if ([ip hasPrefix:@"10.7.1."] || [ip hasPrefix:@"10.7.0."]) {
                        matchedIfName = name;
                        matchedLocalIP = ip;
                    } else if (matchedIfName.length == 0) {
                        matchedIfName = name;
                        matchedLocalIP = ip;
                    }
                }
            }
        }
        freeifaddrs(ifaddr);
    }

    // 1. Fast UDP unconnected nonce echo probe (<2ms on LocalDevVPN, L3 reflect & L4 UDP loopbacks).
    NSString *routeLocalIP = nil;
    BOOL udpOK = LCTestLocalDevVPNLoopback(utunAddrs, utunAddrCount, 200, &routeLocalIP);

    // 2. TCP self-listener cryptographic nonce echo (catches Stash built-in loopback, Surge/Loon/Shadowrocket
    //    reflect, ClashMi/Karing, and LocalDevVPN with zero false positives even when lockdownd:62078 is unused).
    NSString *tcpSelfRouteIP = nil;
    BOOL tcpSelfOK = LCTestTCPLoopbackSelfEcho(700, &tcpSelfRouteIP);
    if (routeLocalIP.length == 0 && tcpSelfRouteIP.length > 0) {
        routeLocalIP = tcpSelfRouteIP;
    }

    // 3. TCP lockdownd QueryType handshake probe (secondary verification for lockdownd-only forwarders).
    NSString *tcpLockdownRouteIP = nil;
    BOOL tcpLockdownOK = LCTestTCPRealLockdownLoopback((udpOK || tcpSelfOK) ? 240 : 650, &tcpLockdownRouteIP);
    if (routeLocalIP.length == 0 && tcpLockdownRouteIP.length > 0) {
        routeLocalIP = tcpLockdownRouteIP;
    }

    BOOL tcpOK = tcpSelfOK || tcpLockdownOK;
    BOOL loopbackOK = udpOK || tcpOK;
    if (routeLocalIP.length > 0 && ipToIfName[routeLocalIP].length > 0) {
        matchedIfName = ipToIfName[routeLocalIP];
        matchedLocalIP = routeLocalIP;
    }

    NSString *source = @"none";
    if (loopbackOK) {
        NSString *checkIP = routeLocalIP.length > 0 ? routeLocalIP : matchedLocalIP;
        if ([checkIP hasPrefix:@"10.7."]) {
            source = @"localdevvpn";
        } else {
            source = @"proxy_loopback";
        }
    } else if (hasAnyUtunUp) {
        source = @"other_vpn_no_loopback";
    }

    BOOL isCellularOnly = (!wifiActive && cellularActive);
    BOOL isOffline = (!wifiActive && !cellularActive);

    return @{
        @"localDevVPNActive": @(loopbackOK),
        @"loopbackVerified": @(loopbackOK),
        @"udpLoopbackVerified": @(udpOK),
        @"tcpSelfEchoVerified": @(tcpSelfOK),
        @"tcpLockdownVerified": @(tcpLockdownOK),
        @"tcpLoopbackVerified": @(tcpOK),
        @"loopbackSource": source,
        @"anyUtunActive": @(hasAnyUtunUp),
        @"interfaceName": matchedIfName ?: @"",
        @"matchedLocalIP": matchedLocalIP ?: @"",
        @"routeLocalIP": routeLocalIP ?: @"",
        @"wifiActive": @(wifiActive),
        @"cellularActive": @(cellularActive),
        @"isCellularOnly": @(isCellularOnly),
        @"isOffline": @(isOffline),
    };
}

static BOOL LCFileIsRPPairingPlist(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length == 0) return NO;
    id obj = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *dict = (NSDictionary *)obj;
    return dict[@"private_key"] != nil && dict[@"public_key"] != nil && dict[@"identifier"] != nil;
}

static NSString *LCResolvePairingFilePath(NSString *docPath, NSString **sourceOut) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *ssDocs = [docPath stringByAppendingPathComponent:@"SideStore/Documents"];

    NSMutableArray<NSArray<NSString *> *> *candidates = [NSMutableArray arrayWithArray:@[
        @[[docPath stringByAppendingPathComponent:@"StikJIT/pairingFile.plist"], @"Documents/StikJIT/pairingFile.plist"],
        @[[ssDocs stringByAppendingPathComponent:@"PairingFile_RemoteRP.plist"], @"SideStore/Documents/PairingFile_RemoteRP.plist"],
        @[[ssDocs stringByAppendingPathComponent:@"ALTPairingFile.mobiledevicepairing"], @"SideStore/Documents/ALTPairingFile.mobiledevicepairing"],
        @[[ssDocs stringByAppendingPathComponent:@"PairingFile_Lockdown.plist"], @"SideStore/Documents/PairingFile_Lockdown.plist"],
    ]];

    // Also inspect any *_RPPairing.plist / *.mobiledevicepairing created by SideStore WirelessPair
    NSArray<NSString *> *ssItems = [fm contentsOfDirectoryAtPath:ssDocs error:nil];
    for (NSString *name in ssItems) {
        if ([name hasSuffix:@"_RPPairing.plist"] || [name hasSuffix:@".mobiledevicepairing"]) {
            NSString *fullPath = [ssDocs stringByAppendingPathComponent:name];
            BOOL alreadyListed = NO;
            for (NSArray<NSString *> *entry in candidates) {
                if ([entry[0] isEqualToString:fullPath]) {
                    alreadyListed = YES;
                    break;
                }
            }
            if (!alreadyListed) {
                [candidates addObject:@[fullPath, [@"SideStore/Documents/" stringByAppendingString:name]]];
            }
        }
    }

    NSString *fallbackPath = nil;
    NSString *fallbackSource = nil;

    for (NSArray<NSString *> *entry in candidates) {
        NSString *path = entry[0];
        NSString *label = entry[1];
        if (![fm fileExistsAtPath:path]) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] == 0) continue;

        // Strongly prefer RemotePairing (RPPairing) format required by StikJIT 2.0.1
        if (LCFileIsRPPairingPlist(path)) {
            if (sourceOut) *sourceOut = label;
            return path;
        }
        if (!fallbackPath) {
            fallbackPath = path;
            fallbackSource = label;
        }
    }

    if (fallbackPath) {
        if (sourceOut) *sourceOut = fallbackSource;
        return fallbackPath;
    }
    if (sourceOut) *sourceOut = @"none";
    return nil;
}

static void LCRecordJITDiagnostic(NSDictionary *info) {
    NSUserDefaults *defaults = LCSharedUserDefaults();
    if (!defaults || !info) return;
    NSMutableDictionary *sanitized = [NSMutableDictionary dictionary];
    for (NSString *k in info) {
        id v = info[k];
        if ([v isKindOfClass:NSString.class] || [v isKindOfClass:NSNumber.class] || [v isKindOfClass:NSArray.class] || [v isKindOfClass:NSDictionary.class]) {
            sanitized[k] = v;
        }
    }
    sanitized[@"timestamp"] = @((long long)[[NSDate date] timeIntervalSince1970]);
    [defaults setObject:sanitized forKey:kLastJITDiagKey];
    [defaults synchronize];
}

static NSMutableSet<NSExtension *> *LCActiveInteractiveExtensions(void) {
    static NSMutableSet<NSExtension *> *activeSet = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        activeSet = [NSMutableSet set];
    });
    return activeSet;
}

static NSMutableSet<NSNumber *> *LCActiveInteractivePIDs(void) {
    static NSMutableSet<NSNumber *> *activePIDs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        activePIDs = [NSMutableSet set];
    });
    return activePIDs;
}

@interface LCStikJITAttachObserver : NSObject
@property (nonatomic, copy) void (^onAttached)(void);
@property (nonatomic, assign) CFNotificationName darwinName;
@end

@implementation LCStikJITAttachObserver
- (void)dealloc {
    if (_darwinName) {
        CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self, _darwinName, NULL);
        CFRelease(_darwinName);
        _darwinName = NULL;
    }
}
@end

static void LCStikJITDarwinAttachCallback(CFNotificationCenterRef center,
                                          void *observer,
                                          CFNotificationName name,
                                          const void *object,
                                          CFDictionaryRef userInfo) {
    (void)center;
    (void)name;
    (void)object;
    (void)userInfo;
    LCStikJITAttachObserver *obs = (__bridge LCStikJITAttachObserver *)observer;
    if (obs.onAttached) {
        obs.onAttached();
    }
}

@implementation NSExtension(StikJITHeadlessPayload)

+ (BOOL)hasGetTaskAllowEntitlement {
    return LCHostHasEntitlement(CFSTR("get-task-allow"));
}

+ (BOOL)isCurrentProcessDebugged {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    int flags = 0;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

+ (BOOL)isTXMDevice {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return NO;
#else
    static BOOL isTXM = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
        if (v.majorVersion < 19) {
            isTXM = NO;
            return;
        }
        void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (iokit) {
            typedef uint32_t (*IORegistryEntryFromPathFn)(uint32_t, const char *);
            typedef CFTypeRef (*IORegistryEntryCreateCFPropertyFn)(uint32_t, CFStringRef, CFAllocatorRef, uint32_t);
            typedef int (*IOObjectReleaseFn)(uint32_t);
            IORegistryEntryFromPathFn entryFromPath = (IORegistryEntryFromPathFn)dlsym(iokit, "IORegistryEntryFromPath");
            IORegistryEntryCreateCFPropertyFn createProp = (IORegistryEntryCreateCFPropertyFn)dlsym(iokit, "IORegistryEntryCreateCFProperty");
            IOObjectReleaseFn releaseObj = (IOObjectReleaseFn)dlsym(iokit, "IOObjectRelease");
            if (entryFromPath && createProp && releaseObj) {
                uint32_t memMap = entryFromPath(0, "IODeviceTree:/chosen/memory-map");
                if (memMap != 0) {
                    CFTypeRef keysRef = createProp(memMap, CFSTR("IORegistryEntryPropertyKeys"), kCFAllocatorDefault, 0);
                    releaseObj(memMap);
                    if (keysRef) {
                        if (CFGetTypeID(keysRef) == CFArrayGetTypeID()) {
                            NSArray *keys = (__bridge NSArray *)keysRef;
                            isTXM = [keys containsObject:@"TXM"];
                        }
                        CFRelease(keysRef);
                        return;
                    }
                }
            }
        }
        // Fallback: iOS 26/27+ modern Apple Silicon devices enforce TXM
        isTXM = (v.majorVersion >= 26);
    });
    return isTXM;
#endif
}

+ (BOOL)hasActiveInteractiveJITForPID:(pid_t)pid {
    if (pid <= 0) return NO;
    NSMutableSet<NSNumber *> *activePIDs = LCActiveInteractivePIDs();
    @synchronized (activePIDs) {
        return [activePIDs containsObject:@(pid)];
    }
}

+ (NSDictionary *)detectLocalDevVPNInterface {
    return LCDetectLocalDevVPNInterface();
}

+ (NSDictionary *)inspectHostEntitlementsAndMemoryFast {
    return [self lc_inspectHostEntitlementsAndMemoryWithVPNProbe:NO];
}

+ (NSDictionary *)inspectHostEntitlementsAndMemory {
    return [self lc_inspectHostEntitlementsAndMemoryWithVPNProbe:YES];
}

+ (NSDictionary *)lc_inspectHostEntitlementsAndMemoryWithVPNProbe:(BOOL)includeVPNProbe {
    // 1. Live Mach memory metrics (phys_footprint, peak, Jetsam available headroom)
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    uint64_t footprint = 0;
    uint64_t peakFootprint = 0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
        footprint = (uint64_t)vmInfo.phys_footprint;
        peakFootprint = (uint64_t)vmInfo.ledger_phys_footprint_peak;
    }
    size_t availableBytes = 0;
#if !TARGET_OS_MACCATALYST && !TARGET_OS_SIMULATOR
    availableBytes = os_proc_available_memory();
#endif
    uint64_t physicalMem = NSProcessInfo.processInfo.physicalMemory;
    NSInteger thermalState = (NSInteger)NSProcessInfo.processInfo.thermalState;

    // 2. Binary/runtime SecTask entitlements (real code-signature entitlements active on this process)
    NSDictionary *signedEnts = @{
        @"getTaskAllow": @(LCHostHasEntitlement(CFSTR("get-task-allow"))),
        @"increasedMemoryLimit": @(LCHostHasEntitlement(CFSTR("com.apple.developer.kernel.increased-memory-limit"))),
        @"extendedVirtualAddressing": @(LCHostHasEntitlement(CFSTR("com.apple.developer.kernel.extended-virtual-addressing"))),
        @"increasedDebuggingMemoryLimit": @(LCHostHasEntitlement(CFSTR("com.apple.developer.kernel.increased-debugging-memory-limit"))),
    };

    // 3. Provisioning profile (embedded.mobileprovision) actual portal authorizations
    NSString *profileStatus = @"unknown";
    NSDictionary *profileDict = LCReadProvisioningProfileEntitlements(&profileStatus);
    NSDictionary *profileEnts = @{
        @"status": profileStatus,
        @"getTaskAllow": @([profileDict[@"get-task-allow"] boolValue]),
        @"increasedMemoryLimit": @([profileDict[@"com.apple.developer.kernel.increased-memory-limit"] boolValue]),
        @"extendedVirtualAddressing": @([profileDict[@"com.apple.developer.kernel.extended-virtual-addressing"] boolValue]),
        @"increasedDebuggingMemoryLimit": @([profileDict[@"com.apple.developer.kernel.increased-debugging-memory-limit"] boolValue]),
    };

    // 4. Info.plist Game Mode & ProMotion checks
    NSBundle *hostBundle = LCHostMainAppBundle();
    NSDictionary *info = hostBundle.infoDictionary ?: @{};
    NSDictionary *infoChecks = @{
        @"LSSupportsGameMode": @([info[@"LSSupportsGameMode"] boolValue]),
        @"GCSupportsGameMode": @([info[@"GCSupportsGameMode"] boolValue]),
        @"LSApplicationCategoryType": info[@"LSApplicationCategoryType"] ?: @"",
        @"CADisableMinimumFrameDurationOnPhone": @([info[@"CADisableMinimumFrameDurationOnPhone"] boolValue]),
        @"CFBundleIdentifier": hostBundle.bundleIdentifier ?: @"",
        @"CFBundleShortVersionString": info[@"CFBundleShortVersionString"] ?: @"",
    };

    // 5. LocalDevVPN interface detection (skipped in fast mode to avoid main-thread socket polling)
    NSDictionary *vpnInfo = includeVPNProbe ? LCDetectLocalDevVPNInterface() : @{};

    // 6. LiveProcess helper availability
    NSString *liveProcessID = [LCSharedUtils liveProcessBundleIdentifier];
    BOOL helperAvailable = (liveProcessID.length > 0 && [NSExtension extensionWithIdentifier:liveProcessID error:nil] != nil);

    // 7. Build edition flags
#if LC_ENABLE_BUILTIN_STIKJIT
    BOOL builtInStikJIT = YES;
#else
    BOOL builtInStikJIT = NO;
#endif
#if LC_ULTIMATE_DEBUG
    BOOL debugEdition = YES;
#else
    BOOL debugEdition = NO;
#endif

    return @{
        @"physicalMemoryBytes": @(physicalMem),
        @"footprintBytes": @(footprint),
        @"peakFootprintBytes": @(peakFootprint),
        @"availableMemoryBytes": @((uint64_t)availableBytes),
        @"estimatedJetsamLimitBytes": @(availableBytes > 0 ? (footprint + (uint64_t)availableBytes) : 0ULL),
        @"thermalState": @(thermalState),
        @"signedEntitlements": signedEnts,
        @"profileEntitlements": profileEnts,
        @"infoPlist": infoChecks,
        @"vpn": vpnInfo,
        @"csDebugged": @([self isCurrentProcessDebugged]),
        @"helperAvailable": @(helperAvailable),
        @"helperBundleID": liveProcessID ?: @"",
        @"builtInStikJITCompiled": @(builtInStikJIT),
        @"stikJITVersion": builtInStikJIT ? @"2.0.1" : @"not_included",
        @"debugEdition": @(debugEdition),
    };
}

+ (NSDictionary *)lc_invokeStikJITExtensionWithPayload:(NSDictionary *)payload
                                              docPath:(NSString *)docPath
                                         hostURLScheme:(NSString *)lcAppUrlScheme {
#if !LC_ENABLE_BUILTIN_STIKJIT
    return @{
        @"success": @NO,
        @"error": @"Built-in StikJIT is not included in Performance Edition. Install Ultimate Edition or switch JIT Enabler to external StikDebug.",
        @"stage": @"disabled_in_edition",
    };
#else
    if (@available(iOS 17.4, *)) {
        // Supported
    } else {
        return @{
            @"success": @NO,
            @"error": @"Built-in StikJIT requires iOS 17.4 or later.",
            @"stage": @"unsupported_ios",
        };
    }

    NSString *liveProcessId = [LCSharedUtils liveProcessBundleIdentifier];
    if (!liveProcessId) {
        return @{
            @"success": @NO,
            @"error": @"LiveProcess.appex helper extension was not found. Reinstall LiveContainer with extensions kept.",
            @"stage": @"helper_missing",
        };
    }

    NSError *extInitError = nil;
    NSExtension *ext = [NSExtension extensionWithIdentifier:liveProcessId error:&extInitError];
    if (!ext) {
        return @{
            @"success": @NO,
            @"error": [NSString stringWithFormat:@"Failed to load LiveProcess extension: %@", extInitError.localizedDescription ?: @"unknown"],
            @"stage": @"helper_load_failed",
        };
    }

    // Issue sandbox extension tokens for SideStore/Documents (DDI + SideStore pairing) and Documents/StikJIT
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *ssDocsPath = [docPath stringByAppendingPathComponent:@"SideStore/Documents"];
    NSString *ddiDirPath = [ssDocsPath stringByAppendingPathComponent:@"DMG"];
    NSString *stikDirPath = [docPath stringByAppendingPathComponent:@"StikJIT"];
    [fm createDirectoryAtPath:ddiDirPath withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:stikDirPath withIntermediateDirectories:YES attributes:nil error:nil];

    // Auto-seed bundled offline DDI unless user explicitly chose online mode or triggered reset/download
    NSString *opName = [payload[@"operation"] isKindOfClass:NSString.class] ? payload[@"operation"] : @"enableJIT";
    if (![opName isEqualToString:@"resetDDI"] && ![opName isEqualToString:@"downloadDDI"]) {
        NSString *mode = [LCSharedUserDefaults() stringForKey:kDDISourceModeKey];
        if (![mode isEqualToString:@"online"]) {
            [self seedBundledDDIIfNeededWithDocPath:docPath forceOverwrite:NO];
        }
    }

    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    NSString *cachedKey = @"LCStikJITSandboxExtension";
    NSString *ssToken = nil;

    NSUserDefaults *sharedDefaults = LCSharedUserDefaults();
    BOOL isPrimary = (!lcAppUrlScheme || lcAppUrlScheme.length == 0 || [lcAppUrlScheme isEqualToString:@"livecontainer"]);
    // Always try issuing fresh sandbox tokens from the current process first (works in both primary LC
    // and secondary/custom-scheme LC instances that own their own Documents directory), falling back
    // to cached shared tokens when the path belongs to primary LiveContainer.
    char *rawSS = sandbox_extension_issue_file(APP_SANDBOX_READ_WRITE, ssDocsPath.fileSystemRepresentation, 0);
    if (rawSS) {
        ssToken = [NSString stringWithUTF8String:rawSS];
        free(rawSS);
        if (isPrimary) {
            [sharedDefaults setObject:ssToken forKey:cachedKey];
        }
        [tokens addObject:ssToken];
    } else {
        NSString *savedSS = [sharedDefaults stringForKey:cachedKey];
        if (savedSS.length > 0) {
            ssToken = savedSS;
            [tokens addObject:savedSS];
        }
    }
    char *rawStik = sandbox_extension_issue_file(APP_SANDBOX_READ_WRITE, stikDirPath.fileSystemRepresentation, 0);
    if (rawStik) {
        NSString *stikToken = [NSString stringWithUTF8String:rawStik];
        free(rawStik);
        if (isPrimary) {
            [sharedDefaults setObject:stikToken forKey:@"LCStikJITDirSandboxExtension"];
        }
        [tokens addObject:stikToken];
    } else {
        NSString *savedStik = [sharedDefaults stringForKey:@"LCStikJITDirSandboxExtension"];
        if (savedStik.length > 0) {
            [tokens addObject:savedStik];
        }
    }

    if (tokens.count == 0) {
        return @{
            @"success": @NO,
            @"error": @"Failed to issue sandbox token for pairing file / DDI directory. Launch primary LiveContainer once and retry.",
            @"stage": @"sandbox_token_failed",
        };
    }

    NSMutableDictionary *userInfo = [payload mutableCopy];
    userInfo[@"customPayloadDylib"] = @"@rpath/StikJITHeadless.framework/StikJITHeadless";
    userInfo[@"customPayloadEntry"] = @"StikJITHeadlessMain";
    userInfo[@"sandboxExtensions"] = tokens;
    if (ssToken) {
        userInfo[@"sandboxExtension"] = ssToken;
    }
    userInfo[@"ddiPath"] = ddiDirPath;
    NSString *appGroupID = [LCSharedUtils appGroupID];
    if (appGroupID.length > 0 && ![appGroupID isEqualToString:@"Unknown"]) {
        userInfo[@"appGroupID"] = appGroupID;
    }

    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = userInfo;

    BOOL returnOnAttach = [payload[@"returnOnAttach"] boolValue];
    pid_t targetPID = (pid_t)[payload[@"pid"] intValue];

    void (^recordPostAttachExit)(NSString *, NSString *) = ^(NSString *exitStatus, NSString *exitErr) {
        if (!returnOnAttach) return;
        NSUserDefaults *defs = LCSharedUserDefaults();
        if (!defs) return;
        NSDictionary *existing = [defs dictionaryForKey:@"LCUltimateInteractiveJITTrace"];
        NSMutableDictionary *trace = [existing isKindOfClass:NSDictionary.class] ? [existing mutableCopy] : [NSMutableDictionary dictionary];
        NSString *curStatus = [trace[@"status"] isKindOfClass:NSString.class] ? trace[@"status"] : @"";
        if ([curStatus isEqualToString:@"attached_running"] || [curStatus isEqualToString:@"starting"] || curStatus.length == 0) {
            trace[@"pid"] = @(targetPID);
            trace[@"status"] = exitStatus ?: @"exited";
            trace[@"updatedAt"] = @((long long)[[NSDate date] timeIntervalSince1970]);
            if (exitErr.length > 0) {
                trace[@"lastError"] = exitErr;
            }
            [defs setObject:trace forKey:@"LCUltimateInteractiveJITTrace"];
            [defs synchronize];
        }
    };

    __block NSDictionary *completedResult = nil;
    __block NSError *completedError = nil;
    __block BOOL finished = NO;
    BOOL onMainThread = NSThread.isMainThread;
    dispatch_semaphore_t sem = onMainThread ? nil : dispatch_semaphore_create(0);
    NSLock *doneLock = [NSLock new];

    void (^signalDone)(NSDictionary *, NSError *) = ^(NSDictionary *res, NSError *err) {
        [doneLock lock];
        if (finished) {
            [doneLock unlock];
            return;
        }
        finished = YES;
        completedResult = res;
        completedError = err;
        [doneLock unlock];
        if (onMainThread) {
            CFRunLoopStop(CFRunLoopGetMain());
        } else {
            dispatch_semaphore_signal(sem);
        }
    };

    LCStikJITAttachObserver *attachObserver = nil;
    if (returnOnAttach && targetPID > 0) {
        attachObserver = [LCStikJITAttachObserver new];
        NSString *notifStr = [NSString stringWithFormat:@"com.kdt.livecontainer.stikjit.attached.%d", targetPID];
        CFStringRef cfName = (CFStringRef)CFBridgingRetain(notifStr);
        attachObserver.darwinName = cfName;
        attachObserver.onAttached = ^{
            signalDone(@{
                @"success": @YES,
                @"attached": @YES,
                @"stage": @"attached_async",
                @"scriptMode": @"interactive_script",
            }, nil);
        };
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)attachObserver,
            LCStikJITDarwinAttachCallback,
            cfName,
            NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately
        );
    }

    void (^releaseInteractiveTracking)(void) = ^{
        if (!returnOnAttach) return;
        NSMutableSet *activeSet = LCActiveInteractiveExtensions();
        @synchronized (activeSet) {
            [activeSet removeObject:ext];
        }
        if (targetPID > 0) {
            NSMutableSet *activePIDs = LCActiveInteractivePIDs();
            @synchronized (activePIDs) {
                [activePIDs removeObject:@(targetPID)];
            }
        }
    };

    if (returnOnAttach) {
        NSMutableSet *activeSet = LCActiveInteractiveExtensions();
        @synchronized (activeSet) {
            [activeSet addObject:ext];
        }
        if (targetPID > 0) {
            NSMutableSet *activePIDs = LCActiveInteractivePIDs();
            @synchronized (activePIDs) {
                [activePIDs addObject:@(targetPID)];
            }
        }
    }

    ext.requestCompletionBlock = ^(NSUUID *uuid, NSArray *extensionItems) {
        (void)uuid;
        releaseInteractiveTracking();
        NSExtensionItem *first = [extensionItems.firstObject isKindOfClass:NSExtensionItem.class] ? extensionItems.firstObject : nil;
        NSDictionary *res = [first.userInfo isKindOfClass:NSDictionary.class] ? first.userInfo : @{@"success": @YES};
        recordPostAttachExit(@"completed", [res[@"error"] isKindOfClass:NSString.class] ? res[@"error"] : @"");
        signalDone(res, nil);
    };
    ext.requestCancellationBlock = ^(NSUUID *uuid, NSError *jitError) {
        (void)uuid;
        releaseInteractiveTracking();
        NSDictionary *res = [jitError.userInfo[@"stikjitResult"] isKindOfClass:NSDictionary.class] ? jitError.userInfo[@"stikjitResult"] : nil;
        recordPostAttachExit(@"cancelled", jitError.localizedDescription ?: @"");
        signalDone(res, jitError);
    };
    ext.requestInterruptionBlock = ^(NSUUID *uuid) {
        (void)uuid;
        releaseInteractiveTracking();
        recordPostAttachExit(@"interrupted", @"LiveProcess helper hosting StikJIT exited unexpectedly.");
        NSError *interruptErr = [NSError errorWithDomain:@"StikJIT"
                                                    code:2
                                                userInfo:@{NSLocalizedDescriptionKey: @"LiveProcess helper hosting StikJIT exited unexpectedly."}];
        signalDone(nil, interruptErr);
    };

    // Tell LiveProcess/main.m that the upcoming extension launch from this PID is a
    // Built-in StikJIT helper request (so LivePlugInServer never hijacks it when
    // helperProcessesSupport is enabled on a guest emulator).
    [sharedDefaults setObject:@(getpid()) forKey:@"LCBuiltInStikJITSpawnHostPID"];
    [sharedDefaults setObject:@(CFAbsoluteTimeGetCurrent()) forKey:@"LCBuiltInStikJITSpawnTimestamp"];
    [sharedDefaults synchronize];

    [ext beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        if (!uuid) {
            releaseInteractiveTracking();
            NSError *startErr = [NSError errorWithDomain:@"StikJIT"
                                                    code:3
                                                userInfo:@{NSLocalizedDescriptionKey: @"Failed to start LiveProcess helper request."}];
            signalDone(nil, startErr);
        }
    }];

    // Pure event-driven wait: wakes immediately when Darwin attached notif / Completion / Cancellation fires.
    if (onMainThread) {
        while (!finished) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 30.0, false);
        }
    } else {
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    }

    attachObserver = nil;
    if (!returnOnAttach) {
        ext.requestCompletionBlock = nil;
        ext.requestCancellationBlock = nil;
        ext.requestInterruptionBlock = nil;
    }

    if (completedResult) {
        return completedResult;
    }
    return @{
        @"success": @NO,
        @"error": completedError.localizedDescription ?: @"Built-in StikJIT failed with an unknown error.",
        @"stage": @"helper_error",
    };
#endif
}

+ (NSString *)spawnStikJITWithHostURLScheme:(NSString *)lcAppUrlScheme
                                    docPath:(NSString *)docPath
                                     script:(NSString *)script
                                forceScript:(BOOL)forceScript
                                  targetPID:(pid_t)targetPID {
#if !LC_ENABLE_BUILTIN_STIKJIT
    return @"Built-in StikJIT is not included in Performance Edition.";
#else
    if (![self hasGetTaskAllowEntitlement]) {
        NSString *msg = @"This LiveContainer binary lacks the get-task-allow entitlement. Reinstall via SideStore or a development certificate before using Built-in StikJIT.";
        LCRecordJITDiagnostic(@{@"engine": @"StikJIT (built-in)", @"success": @NO, @"stage": @"entitlement_check", @"error": msg});
        return msg;
    }

    NSString *pairingSource = nil;
    NSString *pairingPath = LCResolvePairingFilePath(docPath, &pairingSource);
    if (!pairingPath) {
        NSString *msg = @"Pairing file is missing. Open Settings -> Performance & JIT Center to import a pairing file, or complete pairing in built-in SideStore.";
        LCRecordJITDiagnostic(@{@"engine": @"StikJIT (built-in)", @"success": @NO, @"stage": @"pairing_missing", @"error": msg});
        return msg;
    }

    pid_t pid = targetPID > 0 ? targetPID : getpid();
    NSString *trimmedScript = [script isKindOfClass:NSString.class]
        ? [script stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    BOOL isInteractiveScript = (trimmedScript.length > 0 || forceScript);

    NSDictionary *vpnInfo = LCDetectLocalDevVPNInterface();
    NSDictionary *res = [self lc_invokeStikJITExtensionWithPayload:@{
        @"operation": @"enableJIT",
        @"pid": @(pid),
        @"timeout": @(5.0),
        @"pairingFilePath": pairingPath,
        @"script": trimmedScript ?: @"",
        @"forceScript": @(forceScript),
        @"returnOnAttach": @(isInteractiveScript),
    } docPath:docPath hostURLScheme:lcAppUrlScheme];

    NSMutableDictionary *diag = [res mutableCopy] ?: [NSMutableDictionary dictionary];
    diag[@"engine"] = @"StikJIT (built-in)";
    diag[@"pairingSource"] = pairingSource ?: @"unknown";
    diag[@"localDevVPNActive"] = vpnInfo[@"localDevVPNActive"] ?: @NO;
    LCRecordJITDiagnostic(diag);

    if ([res[@"success"] boolValue]) {
        return nil;
    }
    NSString *errText = res[@"error"] ?: @"Unknown error";
    return [@"Built-in StikJIT failed: " stringByAppendingString:errText];
#endif
}

+ (NSString *)spawnStikJITWithHostURLScheme:(NSString *)lcAppUrlScheme
                                    docPath:(NSString *)docPath
                                     script:(NSString *)script {
    return [self spawnStikJITWithHostURLScheme:lcAppUrlScheme
                                       docPath:docPath
                                        script:script
                                   forceScript:NO
                                     targetPID:getpid()];
}

+ (NSDictionary *)runStikJITUtilityOperation:(NSString *)operation
                                     docPath:(NSString *)docPath
                                     timeout:(NSTimeInterval)timeout {
    NSString *pairingSource = nil;
    NSString *pairingPath = LCResolvePairingFilePath(docPath, &pairingSource);
    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[@"operation"] = operation ?: @"prepareDevice";
    payload[@"timeout"] = @(timeout > 0 ? timeout : 5.0);
    if (pairingPath) {
        payload[@"pairingFilePath"] = pairingPath;
    }

    NSDictionary *res = [self lc_invokeStikJITExtensionWithPayload:payload
                                                           docPath:docPath
                                                     hostURLScheme:@"livecontainer"];
    NSMutableDictionary *mutable = [res mutableCopy] ?: [NSMutableDictionary dictionary];
    mutable[@"pairingSource"] = pairingSource ?: @"none";
    if ([operation isEqualToString:@"downloadDDI"] && [mutable[@"success"] boolValue]) {
        [LCSharedUserDefaults() setObject:@"online" forKey:kDDISourceModeKey];
    }
    if ([operation isEqualToString:@"prepareDevice"] || [operation isEqualToString:@"checkDDI"]) {
        mutable[@"engine"] = @"StikJIT (built-in)";
        LCRecordJITDiagnostic(mutable);
    }
    return mutable;
}

+ (NSDictionary *)seedBundledDDIIfNeededWithDocPath:(NSString *)docPath
                                     forceOverwrite:(BOOL)forceOverwrite {
    if (docPath.length == 0) {
        return @{@"success": @NO, @"error": @"Invalid docPath"};
    }
    BOOL usesCryptex = LCDeviceUsesCryptexDDI();
    NSString *suite = LCCurrentDDISuiteName(usesCryptex);
    NSString *mountMethod = LCCurrentDDIMountMethod(usesCryptex);
    NSString *bundledDir = LCResolveBundledDDISuitePath(usesCryptex);
    NSString *dmgRoot = [docPath stringByAppendingPathComponent:@"SideStore/Documents/DMG"];
    NSString *dstDDI = [dmgRoot stringByAppendingPathComponent:@"DDI"];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dstDDI withIntermediateDirectories:YES attributes:nil error:nil];

    if (!bundledDir) {
        return @{
            @"success": @NO,
            @"bundledAvailable": @NO,
            @"suite": suite,
            @"error": @"当前安装包未包含内置离线 DDI 资源。"
        };
    }

    NSString *markerPath = [dstDDI stringByAppendingPathComponent:@"MountMethod"];
    NSString *existingMethod = [[NSString stringWithContentsOfFile:markerPath encoding:NSUTF8StringEncoding error:nil]
                                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL alreadyReady = !forceOverwrite
        && LCDDIDirectoryIsComplete(dstDDI, usesCryptex)
        && (existingMethod.length == 0 || [existingMethod isEqualToString:mountMethod]);

    if (alreadyReady) {
        if (existingMethod.length == 0) {
            [mountMethod writeToFile:markerPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        return @{
            @"success": @YES,
            @"seeded": @NO,
            @"bundledAvailable": @YES,
            @"suite": suite,
            @"mountMethod": mountMethod,
            @"fileCount": @(LCRequiredDDIFilenames(usesCryptex).count),
        };
    }

    // Remove legacy/stale files in DMG/DDI and any stray files in DMG root
    NSArray<NSString *> *allKnown = @[
        @"BuildManifest.plist",
        @"Image.dmg",
        @"Image.dmg.trustcache",
        @"Image.dmg.cryptex_info",
        @"Image.dmg.root_hash",
        @"MountMethod",
    ];
    for (NSString *fname in allKnown) {
        NSString *p = [dstDDI stringByAppendingPathComponent:fname];
        if ([fm fileExistsAtPath:p]) {
            [fm removeItemAtPath:p error:nil];
        }
        NSString *legacyRootFile = [dmgRoot stringByAppendingPathComponent:fname];
        if ([fm fileExistsAtPath:legacyRootFile]) {
            [fm removeItemAtPath:legacyRootFile error:nil];
        }
    }

    NSArray<NSString *> *required = LCRequiredDDIFilenames(usesCryptex);
    NSError *copyError = nil;
    for (NSString *fname in required) {
        NSString *srcFile = [bundledDir stringByAppendingPathComponent:fname];
        NSString *dstFile = [dstDDI stringByAppendingPathComponent:fname];
        if (![fm fileExistsAtPath:srcFile]) {
            return @{
                @"success": @NO,
                @"bundledAvailable": @NO,
                @"suite": suite,
                @"error": [NSString stringWithFormat:@"内置 DDI 缺少文件：%@", fname],
            };
        }
        if (![fm copyItemAtPath:srcFile toPath:dstFile error:&copyError]) {
            return @{
                @"success": @NO,
                @"bundledAvailable": @YES,
                @"suite": suite,
                @"error": copyError.localizedDescription ?: @"复制内置 DDI 失败",
            };
        }
    }
    [mountMethod writeToFile:markerPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    if (forceOverwrite) {
        [LCSharedUserDefaults() setObject:@"bundled" forKey:kDDISourceModeKey];
    }

    return @{
        @"success": @YES,
        @"seeded": @YES,
        @"bundledAvailable": @YES,
        @"suite": suite,
        @"mountMethod": mountMethod,
        @"fileCount": @(required.count),
    };
}

+ (void)syncPairingAndDDIForBuiltInStikDebugWithDocPath:(NSString *)docPath
                                              homePath:(NSString *)homePath {
    if (docPath.length == 0 || homePath.length == 0) return;
    NSFileManager *fm = NSFileManager.defaultManager;

    NSString *docsDir = [homePath stringByAppendingPathComponent:@"Documents"];
    NSString *appSupportPairingDir = [homePath stringByAppendingPathComponent:@"Library/Application Support/Pairing"];
    [fm createDirectoryAtPath:docsDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:appSupportPairingDir withIntermediateDirectories:YES attributes:nil error:nil];

    // Sync RemotePairing pairing file into both paths expected by StikDebug PairingFileStore
    NSString *pairingSrc = LCResolvePairingFilePath(docPath, nil);
    if (pairingSrc.length > 0 && LCFileIsRPPairingPlist(pairingSrc)) {
        NSData *data = [NSData dataWithContentsOfFile:pairingSrc];
        if (data.length > 0) {
            NSString *destDocs = [docsDir stringByAppendingPathComponent:@"pairingFile.plist"];
            NSString *destAppSupport = [appSupportPairingDir stringByAppendingPathComponent:@"pairingFile.plist"];
            [data writeToFile:destDocs atomically:YES];
            [data writeToFile:destAppSupport atomically:YES];
        }
    }

    // Ensure bundled offline DDI is seeded when mode is default ("bundled")
    BOOL usesCryptex = LCDeviceUsesCryptexDDI();
    NSString *mountMethod = LCCurrentDDIMountMethod(usesCryptex);
    NSString *mode = [LCSharedUserDefaults() stringForKey:kDDISourceModeKey];
    BOOL preferBundled = ![mode isEqualToString:@"online"];
    if (preferBundled) {
        [self seedBundledDDIIfNeededWithDocPath:docPath forceOverwrite:NO];
    }

    // Share cached DDI files from SideStore/Documents/DMG/DDI (or bundled fallback) into StikDebugApp/Documents/DDI
    NSString *srcDDISub = [docPath stringByAppendingPathComponent:@"SideStore/Documents/DMG/DDI"];
    NSString *srcDDILegacy = [docPath stringByAppendingPathComponent:@"SideStore/Documents/DMG"];
    NSString *srcDDI = LCDDIDirectoryIsComplete(srcDDISub, usesCryptex)
        ? srcDDISub
        : (LCDDIDirectoryIsComplete(srcDDILegacy, usesCryptex)
            ? srcDDILegacy
            : (preferBundled ? LCResolveBundledDDISuitePath(usesCryptex) : nil));

    NSString *dstDDI = [docsDir stringByAppendingPathComponent:@"DDI"];
    if (srcDDI.length > 0) {
        [fm createDirectoryAtPath:dstDDI withIntermediateDirectories:YES attributes:nil error:nil];
        NSArray<NSString *> *required = LCRequiredDDIFilenames(usesCryptex);
        NSString *dstMarker = [dstDDI stringByAppendingPathComponent:@"MountMethod"];
        NSString *dstMethod = [[NSString stringWithContentsOfFile:dstMarker encoding:NSUTF8StringEncoding error:nil]
                               stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL needReplace = !LCDDIDirectoryIsComplete(dstDDI, usesCryptex) || ![dstMethod isEqualToString:mountMethod];

        if (!usesCryptex) {
            for (NSString *extra in @[@"Image.dmg.cryptex_info", @"Image.dmg.root_hash"]) {
                NSString *extraPath = [dstDDI stringByAppendingPathComponent:extra];
                if ([fm fileExistsAtPath:extraPath]) {
                    [fm removeItemAtPath:extraPath error:nil];
                }
            }
        }

        BOOL allCopied = YES;
        for (NSString *fname in required) {
            NSString *srcFile = [srcDDI stringByAppendingPathComponent:fname];
            NSString *dstFile = [dstDDI stringByAppendingPathComponent:fname];
            if (![fm fileExistsAtPath:srcFile]) {
                allCopied = NO;
                continue;
            }
            BOOL fileChanged = NO;
            if (!needReplace && [fm fileExistsAtPath:dstFile]) {
                NSDictionary *srcAttrs = [fm attributesOfItemAtPath:srcFile error:nil];
                NSDictionary *dstAttrs = [fm attributesOfItemAtPath:dstFile error:nil];
                unsigned long long srcSize = [srcAttrs[NSFileSize] unsignedLongLongValue];
                unsigned long long dstSize = [dstAttrs[NSFileSize] unsignedLongLongValue];
                NSDate *srcDate = srcAttrs[NSFileModificationDate];
                NSDate *dstDate = dstAttrs[NSFileModificationDate];
                if (srcSize != dstSize || (srcDate && dstDate && [srcDate compare:dstDate] == NSOrderedDescending)) {
                    fileChanged = YES;
                }
            }
            if (needReplace || fileChanged || ![fm fileExistsAtPath:dstFile]) {
                if ([fm fileExistsAtPath:dstFile]) {
                    [fm removeItemAtPath:dstFile error:nil];
                }
                if (![fm copyItemAtPath:srcFile toPath:dstFile error:nil]) {
                    allCopied = NO;
                }
            }
        }
        if (allCopied) {
            LCWriteStikDebugDDIMountMethod(homePath, dstDDI, mountMethod);
        }
    }
}

+ (NSString *)autoStikDebugScriptForAppName:(NSString *)appName {
    if (appName.length == 0) return @"";
    static NSString *const kUniversal = @"/Frameworks/StikJIT.framework/universal.js";
    static NSString *const kLegacy = @"/Frameworks/StikJIT.framework/legacy.js";
    static NSDictionary<NSString *, NSString *> *exactMap = nil;
    static NSArray<NSArray<NSString *> *> *substringRules = nil;
    static NSArray<NSArray<NSString *> *> *tokenRules = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        exactMap = @{
            @"geode": @"/Geode.js",
            @"macios": @"/maciOS.js",
            @"utm": kLegacy,
            @"utm se": kLegacy,
            @"dolphinios": kLegacy,
            @"dolphin": kLegacy,
            @"flycast": kLegacy,
            @"armsx2": kLegacy,
            @"armsx2 ios": kLegacy,
            @"armsx3": kUniversal,
            @"play!": kUniversal,
            @"amethyst": kUniversal,
            @"pojavlauncher": kUniversal,
            @"andarium": kUniversal,
            @"melonx": kUniversal,
            @"melovertex": kUniversal,
            @"melonjr": kUniversal,
            @"meliora": kUniversal,
            @"kyns": kUniversal,
            @"kuyons": kUniversal,
            @"kenjinx": kUniversal,
            @"kenji-nx": kUniversal,
            @"kenji": kUniversal,
            @"ryubing": kUniversal,
            @"nxemu": kUniversal,
            @"xenios": kUniversal,
            @"melocafe": kUniversal,
            @"manic emu": kUniversal,
            @"manicemu": kUniversal,
            @"manic": kUniversal,
            @"folium": kUniversal,
            @"cytrus": kUniversal,
            @"azahar": kUniversal,
            @"azaharplus": kUniversal,
            @"lime3ds": kUniversal,
            @"limon": kUniversal,
            @"mandarine": kUniversal,
            @"borked3ds": kUniversal,
            @"provenance": kUniversal,
            @"retroarch": kUniversal,
            @"ppsspp": kUniversal,
            @"delta": kUniversal,
            @"ignited": kUniversal,
            @"gamma": kUniversal,
            @"melonds": kUniversal,
            @"drastic": kUniversal,
            @"duckstation": kUniversal,
            @"nethersx2": kUniversal,
            @"aethersx2": kUniversal,
            @"pcsx2": kUniversal,
            @"vita3k": kUniversal,
            @"sudachi": kUniversal,
            @"eden": kUniversal,
            @"suyu": kUniversal,
            @"yuzu": kUniversal,
            @"pomelo": kUniversal,
            @"ryujinx": kUniversal,
            @"dukex": kUniversal,
            @"tachyonu": kUniversal,
            @"touchhle": kUniversal,
            @"hyperhle": kUniversal,
            @"applesauce": kUniversal,
            @"rpcs3": kUniversal,
            @"aetherps4": kUniversal,
            @"husk": kUniversal,
            @"utsuro": kUniversal,
            @"henge": kUniversal,
            @"nxnative": kUniversal,
            @"consolight": kUniversal,
            @"madeira": kUniversal,
            @"scummvm": kUniversal,
            @"dosbox": kUniversal,
        };
        // Unambiguous substrings matched against display name, executable name, or bundle identifier
        substringRules = @[
            @[@"geode", @"/Geode.js"],
            @[@"macios", @"/maciOS.js"],
            @[@"dolphinios", kLegacy],
            @[@"flycast", kLegacy],
            @[@"armsx2", kLegacy],
            @[@"armsx3", kUniversal],
            @[@"utmapp", kLegacy],
            @[@"melonx", kUniversal],
            @[@"melovertex", kUniversal],
            @[@"melonjr", kUniversal],
            @[@"meliora", kUniversal],
            @[@"melocafe", kUniversal],
            @[@"kyns", kUniversal],
            @[@"kuyons", kUniversal],
            @[@"kenjinx", kUniversal],
            @[@"kenji-nx", kUniversal],
            @[@"ryubing", kUniversal],
            @[@"nxemu", kUniversal],
            @[@"manicemu", kUniversal],
            @[@"manic emu", kUniversal],
            @[@"folium", kUniversal],
            @[@"cytrus", kUniversal],
            @[@"azahar", kUniversal],
            @[@"lime3ds", kUniversal],
            @[@"limon", kUniversal],
            @[@"mandarine", kUniversal],
            @[@"borked3ds", kUniversal],
            @[@"pablomk7", kUniversal],
            @[@"provenance", kUniversal],
            @[@"retroarch", kUniversal],
            @[@"ppsspp", kUniversal],
            @[@"melonds", kUniversal],
            @[@"duckstation", kUniversal],
            @[@"nethersx2", kUniversal],
            @[@"aethersx2", kUniversal],
            @[@"pcsx2", kUniversal],
            @[@"vita3k", kUniversal],
            @[@"sudachi", kUniversal],
            @[@"pomelo", kUniversal],
            @[@"ryujinx", kUniversal],
            @[@"amethyst", kUniversal],
            @[@"pojav", kUniversal],
            @[@"andarium", kUniversal],
            @[@"xenios", kUniversal],
            @[@"dukex", kUniversal],
            @[@"tachyonu", kUniversal],
            @[@"touchhle", kUniversal],
            @[@"hyperhle", kUniversal],
            @[@"applesauce", kUniversal],
            @[@"rpcs3", kUniversal],
            @[@"aetherps4", kUniversal],
            @[@"nxnative", kUniversal],
            @[@"consolight", kUniversal],
            @[@"madeira", kUniversal],
            @[@"scummvm", kUniversal],
            @[@"dosbox", kUniversal],
            @[@"virtualapplications.play", kUniversal],
        ];
        // Short tokens matched only on word/dot/hyphen boundaries to avoid false positives
        tokenRules = @[
            @[@"utm", kLegacy],
            @[@"dolphin", kLegacy],
            @[@"manic", kUniversal],
            @[@"delta", kUniversal],
            @[@"ignited", kUniversal],
            @[@"gamma", kUniversal],
            @[@"husk", kUniversal],
            @[@"utsuro", kUniversal],
            @[@"henge", kUniversal],
            @[@"citra", kUniversal],
            @[@"yuzu", kUniversal],
            @[@"suyu", kUniversal],
            @[@"eden", kUniversal],
            @[@"kyns", kUniversal],
            @[@"kenji", kUniversal],
            @[@"idos", kUniversal],
            @[@"mgba", kUniversal],
            @[@"emu", kUniversal],
        ];
    });

    NSString *lower = [appName.lowercaseString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (lower.length == 0) return @"";

    NSString *direct = exactMap[lower];
    if (direct.length > 0) return direct;

    // Strip spaces/underscores/hyphens for compact matching (e.g. "Manic-EMU" / "MeloNX Beta")
    NSString *compact = [[[lower stringByReplacingOccurrencesOfString:@" " withString:@""]
                                 stringByReplacingOccurrencesOfString:@"-" withString:@""]
                                 stringByReplacingOccurrencesOfString:@"_" withString:@""];
    NSString *compactDirect = exactMap[compact];
    if (compactDirect.length > 0) return compactDirect;

    for (NSArray<NSString *> *rule in substringRules) {
        NSString *needle = rule[0];
        if ([lower containsString:needle] || [compact containsString:needle]) {
            return rule[1];
        }
    }

    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@" .-_:/()[]"];
    NSArray<NSString *> *tokens = [lower componentsSeparatedByCharactersInSet:separators];
    for (NSArray<NSString *> *rule in tokenRules) {
        if ([tokens containsObject:rule[0]]) {
            return rule[1];
        }
    }
    return @"";
}

@end
