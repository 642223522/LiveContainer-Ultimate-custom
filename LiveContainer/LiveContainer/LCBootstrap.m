#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "utils.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <objc/runtime.h>
#include <objc/message.h>

#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <stdlib.h>
#include "../litehook/src/litehook.h"
#import "Tweaks/Tweaks.h"
#include <mach-o/ldsyms.h>

extern char **environ;
static int (*appMain)(int, char**, char**);
NSUserDefaults *lcUserDefaults;
NSUserDefaults *lcSharedDefaults;
NSString *lcAppGroupPath;
NSString* lcAppUrlScheme;
NSBundle* lcMainBundle;
NSDictionary* guestAppInfo;
NSDictionary* guestContainerInfo;
NSString* lcGuestAppId;
NSString* lcLaunchURL;
bool isLiveProcess = false;
bool isSharedBundle = false;
bool isSideStore = false;
bool sideStoreExist = false;

// V103: 单开全屏手势。单开客人是杀宿主进程后在主
// 进程里 invokeAppMain 跑客人 main，宿主 SwiftUI 和
// 内置 LCSwitcher 都没加载，V102 宿主边缘条够不着
// 客人全屏窗口。客人进程里补装 LCSwitcher + 左右
// 边缘条，运行中就能唤出任务管理。
static void LCFHGSeedSwitcherEdgeSwipe(void);
static void LCFHGInstallSwitcherSettingsTrim(void);
static void LCFHGInstallGuestEdgeSummoner(void);

@implementation NSUserDefaults(LiveContainer)
+ (instancetype)lcUserDefaults {
    return lcUserDefaults;
}
+ (instancetype)lcSharedDefaults {
    if(!lcSharedDefaults) {
        lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    }
    return lcSharedDefaults;
}
+ (NSString *)lcAppGroupPath {
    return lcAppGroupPath;
}
+ (NSString *)lcAppUrlScheme {
    return lcAppUrlScheme;
}
+ (NSBundle *)lcMainBundle {
    return lcMainBundle;
}
+ (NSDictionary *)guestAppInfo {
    return guestAppInfo;
}

+ (NSDictionary *)guestContainerInfo {
    return guestContainerInfo;
}

+ (bool)isLiveProcess {
    return isLiveProcess;
}
+ (bool)isSharedApp {
    return isSharedBundle;
}
+ (bool)isSideStore {
    return isSideStore;
}
+ (bool)sideStoreExist {
    return sideStoreExist;
}

+ (NSString*)lcGuestAppId {
    return lcGuestAppId;
}
+ (NSString*)lcLaunchURL {
    return lcLaunchURL;
}
@end

static BOOL checkJITEnabled() {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    // check if jailbroken
    if (access("/usr/lib/systemhook.dylib", R_OK) == 0) {
        return YES;
    }
    
    // check csflags
    int flags;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

static uint64_t rnd64(uint64_t v, uint64_t r) {
    r--;
    return (v + r) & ~r;
}

void overwriteMainCFBundle(void) {
    // Overwrite CFBundleGetMainBundle
    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = 0;
    
#if !TARGET_OS_SIMULATOR
    if(@available(iOS 27.0, *)) {
        // at least in iOS 27.0 db1, the logic is inversed and the __mainBundle is right after the first tbz instruction
        while (true) {
            bool isTbz = ((*pc) & 0x7F000000) == 0x36000000;
            if (isTbz) {
                // adrp <- pc-1
                // tbz <- pc
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)(pc+1), (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
    } else {
#endif
        while (true) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                // adrp <- pc-1
                // tbnz <- pc
                // ...
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)addr, (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
#if !TARGET_OS_SIMULATOR
    }
#endif
    assert(mainBundleAddr != NULL);
    *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    for (int i = 0; i < 20; i++) {
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        // In iOS 17, adrp+add gives _MergedGlobals+4, so it uses ldur instruction instead of ldr
        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[2];                  // 0x00, 0x08
    char *mainExecutablePath_old;      // 0x10
    void *gap_0x18;                    // 0x18
    char *mainExecutablePath_18_4;     // 0x20
    size_t mainExecutablePathLen_27_0; // 0x28
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        assert(mainExecutablePathPtr != 0);
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(dyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize);
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint32_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}

NSString *LCRunGuestExtension(NSDictionary *request, int argc, char *argv[], char *envp[], char *apple[]) {
    lcMainBundle = NSBundle.mainBundle;
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    [LCSharedUtils certificatePassword];
    isLiveProcess = true;
    lcAppUrlScheme = @"liveprocess";
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName:LCSharedUtils.appGroupID];
    lcAppGroupPath = [request[@"appGroupPath"] length] ? request[@"appGroupPath"] : nil;
    guestAppInfo = request[@"guestAppInfo"];
    guestContainerInfo = request[@"guestContainerInfo"];

    static NSMutableArray<NSURL *> *accessedURLs;
    accessedURLs = [NSMutableArray array];
    for (NSData *bookmark in request[@"bookmarks"]) {
        NSError *error = nil;
        BOOL stale = NO;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:&error];
        if (!url || ![url startAccessingSecurityScopedResource]) {
            return error.localizedDescription ?: @"Unable to access the guest extension or its container";
        }
        [accessedURLs addObject:url];
    }
    NSString *bundlePath = request[@"bundlePath"];
    NSString *homePath = request[@"containerPath"];
    NSString *lcHomePath = request[@"lcHomePath"];

    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];

    lcGuestAppId = bundle.bundleIdentifier;
    NSString *originalHome = NSHomeDirectory();
    setenv("LP_HOME_PATH", originalHome.fileSystemRepresentation, 1);
    setenv("LC_HOME_PATH", lcHomePath.fileSystemRepresentation, 1);
    setenv("HOME", homePath.fileSystemRepresentation, 1);
    setenv("CFFIXED_USER_HOME", homePath.fileSystemRepresentation, 1);
    setenv("TMPDIR", [[homePath stringByAppendingPathComponent:@"tmp"] stringByAppendingString:@"/"].fileSystemRepresentation, 1);
    overwriteMainNSBundle(bundle);
    overwriteMainCFBundle();
    const char *executablePath = strdup(bundle.executablePath.fileSystemRepresentation);
    *_CFGetProcessPath() = executablePath;
    overwriteExecPath(executablePath);
    NUDGuestHooksInit();
    NSFMGuestExtensionHooksInit(request[@"parentContainerPath"]);
    NSURLSCGuestHooksInit();
    GuestExtensionHooksInit();

    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
        }
#endif
        if (checkJITEnabled()) init_bypassDyldLibValidation();
    }
    DyldHooksInit(false, true, 0);
    appMainImageIndex = _dyld_image_count();
    __block void *handle = NULL;
    void (^load)(void) = ^{
        handle = dlopen_nolock(bundle.executablePath.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL | RTLD_FIRST);
    };
    NSDictionary *patchInfo = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"LCAppExtension.plist"]];
    if (@available(iOS 27.0, *)) {
        if ([patchInfo[@"segCountMismatch"] boolValue]) bypass_linkedit_checks(load);
        else load();
    } else {
        load();
    }
    if (!handle) {
        const char *error = dlerror();
        return error ? @(error) : @"Unable to load the guest extension";
    }
    appExecutableHandle = handle;
    
    appMain = getAppEntryPoint(handle);
    if (!appMain) {
        return @"Could not find the main entry point";
    }
    appMain(argc, argv, envp);
    
    return nil;
}


// V100: 多开真隔离补 WebKit/Cookie 通道。钥匙串和
// App Group 分开后分身仍串、删了重装也串，剩下的是
// 沙盒 Library 里按宿主容器走的目录：WebKit
// （localStorage/IndexedDB）、Cookies
// （NSHTTPCookieStorage + WebKit cookie）、
// HTTPStorages、Caches/<bundleId>（URLCache）。
// 这些路径由 sandbox 容器决定，不跟客人 HOME 走，
// 所有分身共用宿主那一份，登录态存这里就全串。
// 以前只靠 WebKit 建目录钩子临时把 Cookies 软链到
// 当前客人，WebKit/HTTPStorages 从没分过，Cookies
// 软链也可能还指着上一个分身。客人启动前（客人
// 代码跑之前）把这几个目录软链到本容器
// HOME/Library 下，宿主自己的挪到 <名>2 备份，
// 宿主启动时再还原（见 main 里 restore）。
static void LCRedirectSandboxLibraryDir(NSString *sandboxHome,
                                        NSString *guestHome,
                                        NSString *relativePath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *guestDir = [guestHome stringByAppendingPathComponent:
        [@"Library" stringByAppendingPathComponent:relativePath]];
    [fm createDirectoryAtPath:guestDir
  withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *sandboxDir = [sandboxHome stringByAppendingPathComponent:
        [@"Library" stringByAppendingPathComponent:relativePath]];
    NSString *backupDir = [sandboxDir stringByAppendingString:@"2"];
    [fm createDirectoryAtPath:sandboxDir.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES attributes:nil error:nil];
    struct stat st;
    if(lstat(sandboxDir.fileSystemRepresentation, &st) == 0) {
        if(S_ISLNK(st.st_mode)) {
            char target[PATH_MAX];
            ssize_t len = readlink(sandboxDir.fileSystemRepresentation,
                                   target, sizeof(target) - 1);
            if(len > 0) {
                target[len] = '\0';
                if([@(target) isEqualToString:guestDir]) {
                    return;
                }
            }
            remove(sandboxDir.fileSystemRepresentation);
        } else {
            // 宿主自己的真实目录：挪到 <名>2 保住，
            // 备份已存在就把不冲突的子项并进去，
            // 其余删掉，不让共用旧数据漏给客人。
            struct stat bst;
            if(lstat(backupDir.fileSystemRepresentation, &bst) != 0) {
                [fm moveItemAtPath:sandboxDir toPath:backupDir error:nil];
            } else {
                for(NSString *child in
                    [fm contentsOfDirectoryAtPath:sandboxDir error:nil]) {
                    NSString *dst = [backupDir
                        stringByAppendingPathComponent:child];
                    if(![fm fileExistsAtPath:dst]) {
                        [fm moveItemAtPath:[sandboxDir
                            stringByAppendingPathComponent:child]
                                    toPath:dst error:nil];
                    }
                }
                [fm removeItemAtPath:sandboxDir error:nil];
            }
        }
    }
    if(symlink(guestDir.fileSystemRepresentation,
               sandboxDir.fileSystemRepresentation) != 0) {
        NSLog(@"[LC] isolation redirect %@ failed", relativePath);
    } else {
        NSLog(@"[LC] isolation redirect %@ -> %@", relativePath, guestDir);
    }
}

static void LCRestoreSandboxLibraryDir(NSString *libraryPath,
                                       NSString *name) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *dir = [libraryPath stringByAppendingPathComponent:name];
    NSString *backup = [dir stringByAppendingString:@"2"];
    struct stat st;
    if(lstat(backup.fileSystemRepresentation, &st) != 0 ||
       !S_ISDIR(st.st_mode)) {
        return;
    }
    // 客人软链（或客人期间宿主新建的目录）先清掉，
    // 再把宿主备份挪回来。lstat 查悬空软链也算在。
    if(lstat(dir.fileSystemRepresentation, &st) == 0) {
        [fm removeItemAtPath:dir error:nil];
    }
    [fm moveItemAtPath:backup toPath:dir error:nil];
}

// V110: 经典模式内置 JIT。宿主 attach 的 CS_DEBUGGED
// 带不过进程重启（宿主被杀、新进程跑客人 main），客人
// 进程必须在 guest main 前自 attach。宿主启动前种
// LCFHGClassicJITPending 时间戳，这里认领：dlopen 宿主
// 框架调 LCRenewIntentBridge attachSelfJIT，泵 runloop
// 等完成（MainActor 任务要主 runloop），超时放行客人
// 无 JIT 启动并留结果给宿主看。
static void LCFHGAttachClassicJITIfPending(void) {
    if (isLiveProcess || isSideStore) return;
    NSTimeInterval pending = [lcUserDefaults doubleForKey:@"LCFHGClassicJITPending"];
    if (pending <= 0) return;
    [lcUserDefaults removeObjectForKey:@"LCFHGClassicJITPending"];
    if (NSDate.date.timeIntervalSince1970 - pending > 180) return;
    if (checkJITEnabled()) return;
    void *handle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    if (!handle) {
        [lcUserDefaults setObject:@"客人进程 JIT attach 失败：宿主框架加载不了" forKey:@"LCFHGClassicJITResult"];
        return;
    }
    Class bridge = NSClassFromString(@"LCRenewIntentBridge");
    if (!bridge) {
        [lcUserDefaults setObject:@"客人进程 JIT attach 失败：桥接类不存在" forKey:@"LCFHGClassicJITResult"];
        return;
    }
    __block BOOL done = NO;
    __block BOOL ok = NO;
    __block NSString *message = nil;
    void (^completion)(BOOL, NSString *) = ^(BOOL success, NSString *msg) {
        ok = success;
        message = msg;
        done = YES;
    };
    [bridge performSelector:@selector(attachSelfJITWithCompletion:) withObject:completion];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:25];
    while (!done && deadline.timeIntervalSinceNow > 0) {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, false);
    }
    NSString *result = done
        ? (message ?: (ok ? @"客人进程 JIT 已 attach" : @"客人进程 JIT attach 失败"))
        : @"客人进程 JIT attach 超时（25 秒），无 JIT 启动";
    NSLog(@"[缝合怪] %@", result);
    [lcUserDefaults setObject:result forKey:@"LCFHGClassicJITResult"];
    [lcUserDefaults synchronize];
}

static NSString* invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    NSString *appError = nil;
    LCFHGAttachClassicJITIfPending();
    if([[lcUserDefaults objectForKey:@"LCWaitForDebugger"] boolValue]) {
        sleep(100);
    }
    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
        }
#endif
        // First of all, let's check if we have JIT
        for (int i = 0; i < 10 && !checkJITEnabled(); i++) {
            usleep(1000*100);
        }
        if (!checkJITEnabled()) {
            appError = @"JIT was not enabled. If you want to use LiveContainer without JIT, setup JITLess mode in settings.";
            return appError;
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath = 0;
    if(!isSideStore) {
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    }
    

    guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];

    // not found locally, let's look for the app in shared folder
    if(!guestAppInfo) {
        NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
        appGroupFolder = [appGroupPath URLByAppendingPathComponent:@"LiveContainer"];
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selectedApp];
        guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        isSharedBundle = true;
    }
    
    if(!guestAppInfo) {
        return @"App bundle not found! Unable to read LCAppInfo.plist.";
    }
    
    if([guestAppInfo[@"doUseLCBundleId"] boolValue] ) {
        NSMutableDictionary* infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
        CFRelease(taskSelf);
        if (value) {
            NSString *entStr = (__bridge NSString *)value;
            CFRelease(value);
            NSRange dotRange = [entStr rangeOfString:@"."];
            if (dotRange.location != NSNotFound) {
                NSString *expectedBundleId = [entStr substringFromIndex:dotRange.location + 1];
                if(![infoPlist[@"CFBundleIdentifier"] isEqualToString:expectedBundleId]) {
                    infoPlist[@"CFBundleIdentifier"] = expectedBundleId;
                    [infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
                }
            }
        }
    }
    
    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    
    if(!appBundle) {
        return @"App not found";
    }
    
    // find container in Info.plist
    NSString* dataUUID = selectedContainer;
    if(!dataUUID) {
        dataUUID = guestAppInfo[@"LCDataUUID"];
    }

    if(dataUUID == nil) {
        return @"Container not found!";
    }
    
    if(isLiveProcess && !isSideStore) {
        lcAppUrlScheme = [lcUserDefaults stringForKey:@"hostUrlScheme"];
        [lcUserDefaults removeObjectForKey:@"hostUrlScheme"];
    }
    
    NSError *error;

    // Setup tweak loader
    NSString *tweakFolder = nil;
    if (isSharedBundle) {
        tweakFolder = [appGroupFolder.path  stringByAppendingPathComponent:@"Tweaks"];
    } else {
        tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
    }
    setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);

    // Update TweakLoader symlink
    NSString *tweakLoaderPath = [tweakFolder stringByAppendingPathComponent:@"TweakLoader.dylib"];
    if (![fm fileExistsAtPath:tweakLoaderPath]) {
        remove(tweakLoaderPath.UTF8String);
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if([bundlePath hasSuffix:@"PlugIns/LiveProcess.appex"]) {
            // traverse back to LiveContainer.app
            bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        }
        NSString *target = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
        symlink(target.UTF8String, tweakLoaderPath.UTF8String);
    }

    // If JIT is enabled, bypass library validation so we can load arbitrary binaries
    bool isJitEnabled = checkJITEnabled();
    if (isJitEnabled) {
        init_bypassDyldLibValidation();
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;
    
    // Overwrite @executable_path
    const char *appExecPath = appBundle.executablePath.fileSystemRepresentation;
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    
    // Overwrite NSUserDefaults
    if([guestAppInfo[@"doUseLCBundleId"] boolValue]) {
        lcGuestAppId = guestAppInfo[@"LCOrignalBundleIdentifier"];
    } else {
        lcGuestAppId = appBundle.bundleIdentifier;
        
    }

    // Overwrite home and tmp path
    NSString *newHomePath = nil;
    NSArray<NSDictionary*>* containers = guestAppInfo[@"LCContainers"];
    NSURL* bookmarkURL = nil;

    // see if the container contains a bookmark. if so, resolve it and report error upon failure.
    if(containers && [containers isKindOfClass:NSArray.class]) {
        for(NSDictionary* container in containers){
            if(![container isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if([container[@"folderName"] isEqualToString:dataUUID]) {
                NSData* bookmarkData = container[@"bookmarkData"];
                if(bookmarkData && [bookmarkData isKindOfClass:NSData.class]) {
                    // we will be killed by watchdog before timedout, so we set this error beforehand.
                    [lcUserDefaults setObject:@"Bookmark resolution timed out. Is the data storage offline?" forKey:@"error"];
                    NSError* err = nil;
                    BOOL isStale = false;
                    bookmarkURL = [NSURL URLByResolvingBookmarkData:bookmarkData options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&err];
                    bool access = [bookmarkURL startAccessingSecurityScopedResource];
                    if(!bookmarkURL || !access) {
                        return [@"Bookmark resolution failed or unable to access the container. You might need to readd the data storage. %@" stringByAppendingString:err.localizedDescription];
                    }
                    [lcUserDefaults removeObjectForKey:@"error"];
                }
                break;
            }
        }
    }
    
    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
    } else if (bookmarkURL) {
        newHomePath = bookmarkURL.path;
    } else if(isSharedBundle) {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", appGroupFolder.path, dataUUID];
        
    } else {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", docPath, dataUUID];
    }
    
    
    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    remove(newTmpPath.UTF8String);
    symlink(getenv("TMPDIR"), newTmpPath.UTF8String);
    
    if([guestAppInfo[@"doSymlinkInbox"] boolValue]) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSString* inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString* fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if(fileType == NSFileTypeDirectory) {
                NSArray* contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for(NSString* content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content] toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        

        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSDictionary* targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if(targetAttribute) {
            if(targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }

    }
    
    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    // we don't change TMP's env in case some apps clear cache by directly deleting the tmp folder,
    // which if symlinked, the new tmp cannot be recreated (#1040, #1125) or the app may camplain about the tmp folder being a symlimk (#884)

    // Setup directories
    NSArray *dirList = @[@"Library/Caches", @"Library/Cookies", @"Documents", @"SystemData"];
    for (NSString *dir in dirList) {
        NSString *dirPath = [newHomePath stringByAppendingPathComponent:dir];
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    
    NSString* containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];

    // V100: WebKit/Cookies/HTTPStorages/URLCache 按容器
    // 隔离（见 LCRedirectSandboxLibraryDir）。经典模式
    // 沙盒是宿主家目录，多任务是 LiveProcess 家目录。
    if(!isSideStore) {
        const char *sandboxHomeC = getenv(isLiveProcess ? "LP_HOME_PATH" : "LC_HOME_PATH");
        if(sandboxHomeC && sandboxHomeC[0]) {
            NSString *sandboxHome = @(sandboxHomeC);
            for(NSString *name in @[@"Cookies", @"WebKit", @"HTTPStorages"]) {
                LCRedirectSandboxLibraryDir(sandboxHome, newHomePath, name);
            }
            if(lcGuestAppId.length &&
               ![lcGuestAppId isEqualToString:@"com.kdt.livecontainer"]) {
                LCRedirectSandboxLibraryDir(sandboxHome, newHomePath,
                    [@"Caches" stringByAppendingPathComponent:lcGuestAppId]);
            }
        }
    }
    
    [LCSharedUtils setContainerUsingByLC:lcAppUrlScheme folderName:dataUUID auditToken:0];

    // Overwrite NSBundle
    overwriteMainNSBundle(appBundle);

    // Overwrite CFBundle
    overwriteMainCFBundle();

    // Overwrite executable info
    if(!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy;
    objcArgv[0] = appBundle.executablePath;
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    NSProcessInfo.processInfo.processName = appBundle.infoDictionary[@"CFBundleExecutable"];
    *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if(swiftNSProcessInfo) {
        // Swizzle the arguments method to return the ObjC arguments
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }
    
    // hook NSUserDefault before running libraries' initializers
    NUDGuestHooksInit();
    if ([guestAppInfo[@"helperProcessesSupport"] boolValue]) {
        NSExtensionGuestHooksInit(appBundle.bundleURL, [NSURL fileURLWithPath:newHomePath isDirectory:YES]);
    }
    if(!isSideStore) {
        SecItemGuestHooksInit();
        NSFMGuestHooksInit();
        initDead10ccFix();
    }
    if(isLiveProcess) {
        NSURLSCGuestHooksInit();
    }
    // ignore setting handler from guest app
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler, hook_do_nothing, nil);
    
    BOOL hookDlopen = !isSideStore && !isSharedBundle && LCSharedUtils.certificatePassword && isLiveProcess;
    DyldHooksInit([guestAppInfo[@"hideLiveContainer"] boolValue], hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    
    if([guestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
        NSString* idForVendorStr = guestContainerInfo[@"spoofedIdentifierForVendor"];
        if([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID* idForVendorUUID = [[NSUUID UUID] initWithUUIDString:idForVendorStr];
            if(idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }
    
    bool is32bit = [guestAppInfo[@"is32bit"] boolValue];
    if(is32bit) {
        [lcUserDefaults removeObjectForKey:@"LC32BitTranslationLayerLogFile"];
        if (!isJitEnabled) {
            return @"JIT is required to run 32-bit apps.";
        }
        
        NSString *selected32BitLayer = guestAppInfo[@"selected32BitEmulator"] ?: [lcSharedDefaults stringForKey:@"LCSelected32BitEmulator"];
        if(selected32BitLayer.length == 0) {
            appError = @"No 32-bit emulator selected";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        NSBundle *selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", docPath, selected32BitLayer]];
        if(!selected32bitLayerBundle) {
            selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selected32BitLayer]];
        }
        if(!selected32bitLayerBundle) {
            appError = @"The specified 32-bit emulator app is not found";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        // maybe need to save selected32bitLayerBundle to static variable?
        appExecPath = strdup(selected32bitLayerBundle.executablePath.UTF8String);
        overwriteExecPath(appExecPath);
    }
    if(![guestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
    }
    // V103: 单开客人进程补装内置 LCSwitcher。先置
    // env，TweakLoader 跳过 Tweaks 文件夹里的副本防
    // 双加载；builtin 本体在客人 dlopen 后、main 前
    // 装（见下）。多任务客人（LiveProcess）不装，
    // 宿主抽屉照旧；关了注入的客人尊重设置不装。
    BOOL lcfhgGuestSwitcher = !isLiveProcess && !isSideStore
        && ![guestAppInfo[@"dontInjectTweakLoader"] boolValue];
    if(lcfhgGuestSwitcher) {
        setenv("LC_BUILTIN_LCSWITCHER", "1", 1);
    }
    
    // Preload executable to bypass RT_NOLOAD
    appMainImageIndex = _dyld_image_count();
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY|RTLD_GLOBAL|RTLD_FIRST);
    };
    
    BOOL is27up = false;
    if(@available(iOS 27, *)) { is27up = true; }
    if(is27up && [guestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_linkedit_checks(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();
    
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        if (dlerr) {
            appError = @(dlerr);
        } else {
            appError = @"dlopen: an unknown error occurred";
        }
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }
    
    if([guestAppInfo[@"dontInjectTweakLoader"] boolValue] && ![guestAppInfo[@"dontLoadTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
        if([guestAppInfo[@"hideLiveContainer"] boolValue]) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        } else {
            dlopen("@loader_path/../TweakLoader.dylib", RTLD_LAZY|RTLD_GLOBAL);
        }
    }
    
    if(isSideStore) {
        tweakLoaderLoaded = true;
        dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
    }
    
    if(sideStoreExist) {
        if (!isLiveProcess && (isSideStore || ![guestAppInfo[@"dontInjectTweakLoader"] boolValue])) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        } else if (isLiveProcess && isSideStore) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        }
    }
    
    // V103: 单开全屏手势——客人进程装内置
    // LCSwitcher（它本来就是客人进程用的，
    // SingleTaskQuickSwitcher）+ 咱们左右边缘条，
    // 游戏运行中左右滑唤出任务管理。装失败只打
    // 日志，不挡客人启动。
    if(lcfhgGuestSwitcher) {
        LCFHGSeedSwitcherEdgeSwipe();
        NSString *switcherPath = [lcMainBundle.bundlePath
            stringByAppendingPathComponent:@"Frameworks/LCSwitcher.dylib"];
        void *switcherHandle = dlopen(switcherPath.UTF8String,
                                      RTLD_LAZY | RTLD_GLOBAL);
        if(switcherHandle) {
            LCFHGInstallSwitcherSettingsTrim();
            LCFHGInstallGuestEdgeSummoner();
            NSLog(@"[缝合怪] 单开客人已装 LCSwitcher + 左右边缘手势（V103）");
        } else {
            NSLog(@"[缝合怪] 单开客人 LCSwitcher 加载失败: %s", dlerror());
        }
    }

    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    // Attempt to load the bundle. 32-bit bundle will always fail because of 32-bit main executable, so ignore it
    if (!is32bit && ![appBundle loadAndReturnError:&error]) {
        appError = error.localizedDescription;
        NSLog(@"[LCBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return appError;
    }
    NSLog(@"[LCBootstrap] loaded bundle");

    // Find main()
    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        appError = @"Could not find the main entry point";
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    // Go!
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);
    int ret;
    if(!is32bit) {
        argv[0] = (char *)appExecPath;
        ret = appMain(argc, argv, environ);
    } else {
        char *argv32[] = {(char*)appExecPath, (char*)*path, NULL};
        ret = appMain(sizeof(argv32)/sizeof(*argv32) - 1, argv32, environ);
    }
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

static void exceptionHandler(NSException *exception) {
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    if(isLiveProcess) {
        NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
        [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: error}]];
    } else {
        [lcUserDefaults setObject:error forKey:@"error"];
    }
}

// V81: LCSwitcher 只留边缘手势。真开关是共享配置
// sidebarStyle（floatingBead=液态边框 / edgeSwipe=边缘
// 手势），V79 强制 applyBeadStyle: 改的是边框质感，改错
// 了，所以默认还是液态边框。宿主启动、dlopen 前把
// sidebarStyle=edgeSwipe 种进它读的全部存储（共享配置
// plist + 各 defaults 的 LCSwitcher_SharedConfigDict_v1），
// 覆盖旧存值；客人进程读同一份共享配置。
static void LCFHGSeedSwitcherEdgeSwipe(void) {
    NSString *const key = @"LCSwitcher_SharedConfigDict_v1";
    NSMutableArray<NSUserDefaults *> *stores = [NSMutableArray array];
    if (lcSharedDefaults) [stores addObject:lcSharedDefaults];
    if (lcUserDefaults && ![stores containsObject:lcUserDefaults]) [stores addObject:lcUserDefaults];
    NSUserDefaults *std = NSUserDefaults.standardUserDefaults;
    if (std && ![stores containsObject:std]) [stores addObject:std];
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    for (NSUserDefaults *ud in stores) {
        id stored = [ud objectForKey:key];
        if ([stored isKindOfClass:[NSDictionary class]]) {
            [merged addEntriesFromDictionary:stored];
            break;
        }
    }
    // V103: 客人进程 HOME 已换成客人容器，配置 plist
    // 必须写宿主 Documents（LC_HOME_PATH），和宿主
    // 种子同一份，客人 LCSwitcher 读的也是这份。
    const char *lcHome = getenv("LC_HOME_PATH");
    NSString *docs = (lcHome && lcHome[0])
        ? [@(lcHome) stringByAppendingPathComponent:@"Documents"]
        : NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [docs stringByAppendingPathComponent:@"MultitaskControl"];
    NSString *path = [dir stringByAppendingPathComponent:@"lcswitcher_config.plist"];
    NSData *raw = [NSData dataWithContentsOfFile:path];
    if (raw.length) {
        id plist = [NSPropertyListSerialization propertyListWithData:raw options:0 format:NULL error:nil];
        if ([plist isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *fromFile = [plist mutableCopy];
            [fromFile addEntriesFromDictionary:merged];
            merged = fromFile;
        }
    }
    merged[@"sidebarStyle"] = @"edgeSwipe";
    for (NSUserDefaults *ud in stores) {
        [ud setObject:merged forKey:key];
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:merged
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0 error:nil];
    [data writeToFile:path atomically:YES];
    NSLog(@"[缝合怪] LCSwitcher sidebarStyle 已种 edgeSwipe");
}

// V81: 删液态边框设置——LCSwitcher 设置页 section 0
// （唤出方式/液态边框质感/透明度）整段去掉，section
// 整体前移（抽屉网格/单开保留）；标题改「抽屉与网格
// 设置」，多任务页右上角入口改名「网格设置」；
// persistConfig 前把 _sidebarStyle 钉死 edgeSwipe，
// 设置页任何保存都写不回 floatingBead。
static void LCFHGInstallSwitcherSettingsTrim(void) {
    Class cls = NSClassFromString(@"LCSwitcherSettingsViewController");
    if (!cls) return;
    SEL sel;
    Method m;
    IMP orig;

    sel = NSSelectorFromString(@"numberOfSectionsInTableView:");
    m = class_getInstanceMethod(cls, sel);
    if (m) {
        orig = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^NSInteger(id selfObj, id tv) {
            NSInteger n = ((NSInteger (*)(id, SEL, id))orig)(selfObj, sel, tv);
            return n > 0 ? n - 1 : 0;
        }));
    }
    sel = NSSelectorFromString(@"tableView:numberOfRowsInSection:");
    m = class_getInstanceMethod(cls, sel);
    if (m) {
        orig = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^NSInteger(id selfObj, id tv, NSInteger section) {
            return ((NSInteger (*)(id, SEL, id, NSInteger))orig)(selfObj, sel, tv, section + 1);
        }));
    }
    for (NSString *name in @[@"tableView:titleForHeaderInSection:", @"tableView:titleForFooterInSection:"]) {
        SEL s = NSSelectorFromString(name);
        Method mm = class_getInstanceMethod(cls, s);
        if (!mm) continue;
        IMP o = method_getImplementation(mm);
        method_setImplementation(mm, imp_implementationWithBlock(^id(id selfObj, id tv, NSInteger section) {
            return ((id (*)(id, SEL, id, NSInteger))o)(selfObj, s, tv, section + 1);
        }));
    }
    sel = NSSelectorFromString(@"tableView:cellForRowAtIndexPath:");
    m = class_getInstanceMethod(cls, sel);
    if (m) {
        orig = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^id(id selfObj, id tv, NSIndexPath *ip) {
            NSIndexPath *shifted = [NSIndexPath indexPathForRow:ip.row inSection:ip.section + 1];
            return ((id (*)(id, SEL, id, NSIndexPath *))orig)(selfObj, sel, tv, shifted);
        }));
    }
    sel = NSSelectorFromString(@"viewDidLoad");
    m = class_getInstanceMethod(cls, sel);
    if (m) {
        orig = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(UIViewController *selfObj) {
            ((void (*)(id, SEL))orig)(selfObj, sel);
            selfObj.title = @"抽屉与网格设置";
            @try { [selfObj setValue:@"edgeSwipe" forKey:@"_sidebarStyle"]; } @catch (__unused NSException *e) {}
        }));
    }
    sel = NSSelectorFromString(@"persistConfig");
    m = class_getInstanceMethod(cls, sel);
    if (m) {
        orig = method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(id selfObj) {
            @try { [selfObj setValue:@"edgeSwipe" forKey:@"_sidebarStyle"]; } @catch (__unused NSException *e) {}
            ((void (*)(id, SEL))orig)(selfObj, sel);
        }));
    }
    // 入口按钮改名：只认 LCSwitcher 自己的 identifier
    Class navCls = [UINavigationItem class];
    SEL navSel = @selector(setRightBarButtonItems:);
    Method navM = class_getInstanceMethod(navCls, navSel);
    if (navM) {
        IMP navOrig = method_getImplementation(navM);
        method_setImplementation(navM, imp_implementationWithBlock(^(id selfObj, NSArray<UIBarButtonItem *> *items) {
            for (UIBarButtonItem *item in items) {
                if ([item.accessibilityIdentifier isEqualToString:@"LCSwitcherSettingsBarButton"]) {
                    item.title = @"网格设置";
                }
            }
            ((void (*)(id, SEL, id))navOrig)(selfObj, navSel, items);
        }));
    }
    NSLog(@"[缝合怪] LCSwitcher 液态边框设置已删（只留网格/单开）");
}

// V103: 单开客人左右边缘条（宿主 Swift 版的 ObjC
// 对应物，客人进程没有 SwiftUI 框架）。条宽 24pt、
// 全高、透明，只吃边缘手势；唤出走 LCSwitcher
// overlayController，左滑左边出、右滑右边出，
// 手势设置（左右开关/距离）读 app group 同一份。
// 无全屏悬浮窗：条直接挂客人窗口，overlay 独立窗
// 降到 normal+80 不压状态栏（V79/V91 教训照守）。
@interface LCFHGGuestEdgeSummoner : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
- (void)install;
- (BOOL)isDrawerOpen;
@end

@interface LCFHGGuestEdgeStripView : UIView
@end

@implementation LCFHGGuestEdgeStripView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if ([LCFHGGuestEdgeSummoner.shared isDrawerOpen]) return nil;
    return [super hitTest:point withEvent:event];
}
@end

@implementation LCFHGGuestEdgeSummoner {
    NSMutableDictionary<NSValue *, NSArray<UIView *> *> *_stripsByWindow;
    BOOL _triggered;
    BOOL _installed;
}

+ (instancetype)shared {
    static LCFHGGuestEdgeSummoner *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [LCFHGGuestEdgeSummoner new]; });
    return instance;
}

- (void)install {
    if (_installed) return;
    _installed = YES;
    _stripsByWindow = [NSMutableDictionary dictionary];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[UIApplicationDidBecomeActiveNotification,
                                      UIWindowDidBecomeKeyNotification,
                                      UIWindowDidBecomeVisibleNotification,
                                      UISceneDidActivateNotification]) {
        [nc addObserver:self selector:@selector(ensureAttached)
                   name:name object:nil];
    }
    // 游戏窗口可能晚建/换根视图，低频扫描补挂；
    // common modes 防游戏 runloop tracking 时停摆。
    NSTimer *timer = [NSTimer timerWithTimeInterval:1.5
                                             target:self
                                           selector:@selector(ensureAttached)
                                           userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    for (NSNumber *delay in @[@0.5, @2.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                       (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self ensureAttached];
        });
    }
}

- (NSArray<UIWindow *> *)guestWindows {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
            if (win.hidden || win.windowLevel >= UIWindowLevelStatusBar) continue;
            NSString *cls = NSStringFromClass(win.class);
            if ([cls isEqualToString:@"LCSwitcherOverlayWindow"] ||
                [cls containsString:@"Keyboard"] ||
                [cls containsString:@"TextEffects"]) continue;
            if (win.bounds.size.width < 100) continue;
            [out addObject:win];
        }
    }
    return out;
}

- (void)ensureAttached {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    [self demoteOverlayWindow];
    NSArray<UIWindow *> *windows = [self guestWindows];
    NSMutableSet<NSValue *> *live = [NSMutableSet set];
    for (UIWindow *win in windows) {
        [live addObject:[NSValue valueWithPointer:(__bridge void *)win]];
    }
    for (NSValue *key in _stripsByWindow.allKeys) {
        if (![live containsObject:key]) {
            for (UIView *strip in _stripsByWindow[key]) {
                [strip removeFromSuperview];
            }
            [_stripsByWindow removeObjectForKey:key];
        }
    }
    for (UIWindow *win in windows) {
        NSValue *key = [NSValue valueWithPointer:(__bridge void *)win];
        NSArray<UIView *> *strips = _stripsByWindow[key];
        if (!strips) {
            NSMutableArray<UIView *> *made = [NSMutableArray array];
            for (NSNumber *rightNum in @[@NO, @YES]) {
                LCFHGGuestEdgeStripView *strip = [LCFHGGuestEdgeStripView new];
                strip.backgroundColor = UIColor.clearColor;
                strip.opaque = NO;
                strip.tag = rightNum.boolValue ? 2 : 1;
                UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
                    initWithTarget:self action:@selector(handleEdgePan:)];
                pan.maximumNumberOfTouches = 1;
                pan.delegate = self;
                pan.cancelsTouchesInView = NO;
                [strip addGestureRecognizer:pan];
                [made addObject:strip];
            }
            strips = made;
            _stripsByWindow[key] = strips;
        }
        CGFloat w = win.bounds.size.width;
        CGFloat h = win.bounds.size.height;
        for (UIView *strip in strips) {
            BOOL isRight = strip.tag == 2;
            if (strip.superview != win) {
                [strip removeFromSuperview];
                [win addSubview:strip];
            }
            strip.frame = CGRectMake(isRight ? w - 24 : 0, 0, 24, h);
            strip.autoresizingMask = UIViewAutoresizingFlexibleHeight |
                (isRight ? UIViewAutoresizingFlexibleLeftMargin
                         : UIViewAutoresizingFlexibleRightMargin);
            [win bringSubviewToFront:strip];
        }
    }
}

- (NSObject *)switcherManager {
    Class cls = NSClassFromString(@"LCSwitcher");
    SEL sel = NSSelectorFromString(@"sharedManager");
    if (!cls || ![cls respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, sel);
}

- (NSObject *)overlayController {
    NSObject *manager = [self switcherManager];
    if (!manager || ![manager respondsToSelector:
            NSSelectorFromString(@"overlayController")]) return nil;
    return [manager valueForKey:@"overlayController"];
}

- (BOOL)isDrawerOpen {
    NSObject *overlay = [self overlayController];
    if (!overlay || ![overlay respondsToSelector:
            NSSelectorFromString(@"isDrawerOpen")]) return NO;
    return [[overlay valueForKey:@"isDrawerOpen"] boolValue];
}

- (void)demoteOverlayWindow {
    NSObject *manager = [self switcherManager];
    if (!manager || ![manager respondsToSelector:
            NSSelectorFromString(@"overlayWindow")]) return;
    UIWindow *win = [manager valueForKey:@"overlayWindow"];
    if (![win isKindOfClass:UIWindow.class]) return;
    UIWindowLevel target = UIWindowLevelNormal + 80;
    if (win.windowLevel != target) {
        win.windowLevel = target;
        win.opaque = NO;
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:
        (UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (void)handleEdgePan:(UIPanGestureRecognizer *)gesture {
    BOOL isRight = gesture.view.tag == 2;
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    NSString *enabledKey = isRight ? @"LCFHGEdgeGestureRight"
                                   : @"LCFHGEdgeGestureLeft";
    if ([defaults objectForKey:enabledKey] &&
        ![defaults boolForKey:enabledKey]) {
        return;
    }
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _triggered = NO;
    } else if (gesture.state == UIGestureRecognizerStateChanged && !_triggered) {
        CGPoint t = [gesture translationInView:gesture.view];
        CGFloat inward = isRight ? -t.x : t.x;
        double stored = [defaults doubleForKey:@"LCFHGEdgeGestureDistance"];
        CGFloat threshold = MIN(stored > 0 ? stored : 28, 40);
        CGPoint v = [gesture velocityInView:gesture.view];
        CGFloat inwardVelocity = isRight ? -v.x : v.x;
        if ((inward > threshold ||
             (inward > 12 && inwardVelocity > 500)) &&
            fabs(t.x) > fabs(t.y)) {
            _triggered = YES;
            [self openDrawerFromRight:isRight];
        }
    }
}

- (void)openDrawerFromRight:(BOOL)fromRight {
    NSObject *overlay = [self overlayController];
    if (!overlay) {
        NSLog(@"[缝合怪] 单开客人 LCSwitcher overlay 未就绪，边缘手势无目标");
        return;
    }
    SEL reloadSel = NSSelectorFromString(@"reloadSharedConfig");
    if ([overlay respondsToSelector:reloadSel]) {
        ((void (*)(id, SEL))objc_msgSend)(overlay, reloadSel);
    }
    [self demoteOverlayWindow];
    // 钉出侧必须在 reload 之后、开抽屉之前（V82）
    [overlay setValue:@(fromRight) forKey:@"isBeadPinnedRight"];
    if ([overlay respondsToSelector:NSSelectorFromString(@"beadView")]) {
        UIView *bead = [overlay valueForKey:@"beadView"];
        if ([bead isKindOfClass:UIView.class]) {
            bead.hidden = YES;
            bead.alpha = 0;
            @try {
                [bead setValue:@(fromRight) forKey:@"isPinnedRight"];
            } @catch (__unused NSException *e) {}
        }
    }
    SEL layoutSel = NSSelectorFromString(@"updateLayoutForCanvasSize:");
    if ([overlay isKindOfClass:UIViewController.class] &&
        [overlay respondsToSelector:layoutSel]) {
        CGSize size = ((UIViewController *)overlay).view.bounds.size;
        if (size.width <= 0) size = UIScreen.mainScreen.bounds.size;
        ((void (*)(id, SEL, CGSize))objc_msgSend)(overlay, layoutSel, size);
    }
    SEL saveSel = NSSelectorFromString(@"saveBeadPosition");
    if ([overlay respondsToSelector:saveSel]) {
        ((void (*)(id, SEL))objc_msgSend)(overlay, saveSel);
    }
    SEL sel = NSSelectorFromString(@"setDrawerOpen:animated:");
    if (![overlay respondsToSelector:sel]) {
        NSLog(@"[缝合怪] 单开客人 LCSwitcher 无 setDrawerOpen:animated:");
        return;
    }
    ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(overlay, sel, YES, YES);
}

@end

static void LCFHGInstallGuestEdgeSummoner(void) {
    [LCFHGGuestEdgeSummoner.shared install];
}

int LiveContainerMain(int argc, char *argv[]) {
    lcMainBundle = [NSBundle mainBundle];
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
    lcAppGroupPath = [[NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[NSClassFromString(@"LCSharedUtils") appGroupID]] path];
    isLiveProcess = [lcAppUrlScheme isEqualToString:@"liveprocess"];
    setenv("LC_HOME_PATH", getenv("HOME"), 0);

    NSString *selectedApp = [lcUserDefaults stringForKey:@"selected"];
    NSString *selectedContainer = [lcUserDefaults stringForKey:@"selectedContainer"];
    NSString *launchUrl = nil;
    do {
        if(selectedApp) {
            launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
            break;
        }
        // check launch task in shared defaults
        NSString* scheemFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"];
        if(![scheemFromLaunchExtension isEqualToString:lcAppUrlScheme]) break;
        NSString* selectedAppFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"];
        if(!selectedAppFromLaunchExtension) break;
        NSDate* launchDate = [lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"];
        NSTimeInterval secondsSinceDate = [launchDate timeIntervalSinceNow];
        if (secondsSinceDate >= 0 || secondsSinceDate < -3.0) break;
        
        selectedApp = selectedAppFromLaunchExtension;
        selectedContainer = [lcSharedDefaults stringForKey:@"LCLaunchExtensionContainerName"];
        launchUrl = [lcSharedDefaults stringForKey:@"LCLaunchExtensionLaunchURL"];
        
        [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionBundleID"];
        if (selectedContainer) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionContainerName"];
        if (launchUrl) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionLaunchURL"];
    } while (0);
    
    NSString* lastLaunchDataUUID;
    if(!isLiveProcess) {
        lastLaunchDataUUID = [lcUserDefaults objectForKey:@"lastLaunchDataUUID"];
    } else {
        lastLaunchDataUUID = selectedContainer;
    }
    
    // we put all files in app group after fixing 0xdead10cc. This call is here in case user upgraded lc with app's data in private Library/SharedDocuments
    [LCSharedUtils moveSharedAppFolderBack];
    
    if(lastLaunchDataUUID) {
        NSString* lastLaunchType = [lcUserDefaults objectForKey:@"lastLaunchType"];
        NSString* preferencesTo;
        if([lastLaunchType isEqualToString:@"Shared"]) {
            preferencesTo = [LCSharedUtils.appGroupPath.path stringByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        } else {
            NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
            preferencesTo = [docPath stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        }
        // recover preferences
        // this is not needed anymore, it's here for backward competability
        [LCSharedUtils dumpPreferenceToPath:preferencesTo dataUUID:lastLaunchDataUUID];
        if(!isLiveProcess) {
            [lcUserDefaults removeObjectForKey:@"lastLaunchDataUUID"];
            [lcUserDefaults removeObjectForKey:@"lastLaunchType"];
        }
    }
    // in case some weird apps remove the tmp folder
    [NSFileManager.defaultManager createDirectoryAtPath:@(getenv("TMPDIR")) withIntermediateDirectories:YES attributes:nil error:nil];
    
    if([selectedApp isEqualToString:@"ui"]) {
        selectedApp = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    }
    
    if(isLiveProcess) {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreApp.framework"]];
    } else {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    }

    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        } else {
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        }
    }
    
    if(selectedApp && !isSideStore && !selectedContainer) {
        selectedContainer = [LCSharedUtils findDefaultContainerWithBundleId:selectedApp];
    }
    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];
    // if another instance is running, we just switch to that one, these should be called after uiapplication initialized
    // however if the running lc is liveprocess and current lc is livecontainer1 we just continue
    if(selectedApp && runningLC) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        
        if([runningLC hasSuffix:@"liveprocess"]) {
            runningLC = runningLC.stringByDeletingPathExtension;
        }
        
        NSString* selectedAppBackUp = selectedApp;
        selectedApp = nil;
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), ^{
            // Base64 encode the data
            NSString* urlStr;
            if(selectedContainer) {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, selectedAppBackUp, selectedContainer];
            } else {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@", runningLC, selectedAppBackUp];
            }
            
            NSURL* url = [NSURL URLWithString:urlStr];
            if([[NSClassFromString(@"UIApplication") sharedApplication] canOpenURL:url]){
                [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];
                
                NSString *launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
                // also pass url scheme to another lc
                if(launchUrl) {
                    [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];

                    // Base64 encode the data
                    NSData *data = [launchUrl dataUsingEncoding:NSUTF8StringEncoding];
                    NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
                    
                    NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", runningLC, encodedUrl];
                    NSURL* url = [NSURL URLWithString: finalUrl];
                    
                    [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];

                }
            }
        });

    }
    NSSetUncaughtExceptionHandler(&exceptionHandler);
    if (selectedApp || isSideStore) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        if(launchUrl) {
            lcLaunchURL = launchUrl;
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        }
        NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
        if (appError) {
            if(isLiveProcess) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
                    [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: appError}]];
                    exit(1);
                });
                // spin and wait for iOS to terminate
                CFRunLoopRun();
            } else {
                [lcUserDefaults setObject:appError forKey:@"error"];
                // potentially unrecovable state, exit now
                return 1;
            }
        }
    }
    
    if(isLiveProcess) {
        NSLog(@"LiveProcess should not launch lcui!");
        return 0;
    }
    
    // V100: 还原宿主自己的 Cookies/WebKit/HTTPStorages
    // （客人期间被软链到客人容器，备份在 <名>2）。
    {
        NSURL *libraryURL = [NSFileManager.defaultManager
            URLsForDirectory:NSLibraryDirectory
                   inDomains:NSUserDomainMask].firstObject;
        for(NSString *name in @[@"Cookies", @"WebKit", @"HTTPStorages"]) {
            LCRestoreSandboxLibraryDir(libraryURL.path, name);
        }
    }
    
    void *LiveContainerSwiftUIHandle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    NSCAssert(LiveContainerSwiftUIHandle, @"%s", dlerror());

    // V79: 内置多任务管理器 LCSwitcher.dylib（宿主进程，
    // SwiftUI 框架加载后、main 前 dlopen；它运行时查
    // MultitaskDockManager 等宿主类）。加载成功置 env，
    // 咱们自己的 dock UI 不再显示（窗口托管/注册表保留），
    // Tweaks 文件夹里同名副本跳过防双加载。失败不崩，
    // 回退咱们 dock。
    // V81: dlopen 前先种 edgeSwipe，首次读配置就是边缘手势
    LCFHGSeedSwitcherEdgeSwipe();
    void *lcSwitcherHandle = dlopen("@executable_path/Frameworks/LCSwitcher.dylib", RTLD_LAZY | RTLD_GLOBAL);
    if (lcSwitcherHandle) {
        setenv("LC_BUILTIN_LCSWITCHER", "1", 1);
        LCFHGInstallSwitcherSettingsTrim();
        NSLog(@"[缝合怪] 内置 LCSwitcher 多任务管理器已加载");
    } else {
        NSLog(@"[缝合怪] LCSwitcher 加载失败，回退内置 dock: %s", dlerror());
    }
    
    if(sideStoreExist) {
        void* sideStoreHandle = dlopen("@executable_path/Frameworks/SideStoreSupport.framework/SideStoreSupport", RTLD_LAZY);
    }

    // V23: load modules into the LC host by default ON
    // (向LiveContainer加载模块). One-time migration forces it on
    // for installs that stored the old default-off value.
    [lcUserDefaults registerDefaults:@{@"LCLoadTweaksToSelf": @YES}];
    if (![lcUserDefaults boolForKey:@"LCV23LoadModulesDefaultOnApplied"]) {
        [lcUserDefaults setBool:YES forKey:@"LCLoadTweaksToSelf"];
        [lcUserDefaults setBool:YES forKey:@"LCV23LoadModulesDefaultOnApplied"];
    }
    if ([lcUserDefaults boolForKey:@"LCLoadTweaksToSelf"]) {
        NSString *tweakFolder = nil;
        if (isSharedBundle) {
            NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
            tweakFolder = [appGroupPath.path stringByAppendingPathComponent:@"LiveContainer/Tweaks"];
        } else {
            NSString *docPath = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
            tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
        }
        setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
        extern void DyldHookLoadableIntoProcess(void);
        DyldHookLoadableIntoProcess();
#endif
        dlopen("@executable_path/Frameworks/TweakLoader.dylib", RTLD_LAZY);
    }

    int (*LiveContainerSwiftUIMain)(void) = dlsym(LiveContainerSwiftUIHandle, "main");
    return LiveContainerSwiftUIMain();

}
