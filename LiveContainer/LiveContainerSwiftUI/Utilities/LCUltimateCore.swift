//
//  LCUltimateCore.swift
//  LiveContainerSwiftUI
//
//  Core infrastructure for LiveContainer 3.8.14 Ultimate:
//  - Edition feature flags (Performance / Ultimate / Ultimate-Debug)
//  - Pairing file management & structural validation (zero secret logging)
//  - Real host diagnostics & sanitized report exporter
//  - Safe pre-launch launcher resource cleanup (never alters game quality/FPS)
//  - Event-driven LocalDevVPN detection & instant resume coordinator (zero fixed waits)
//

import AVFoundation
import Darwin
import Foundation
import SwiftUI
import UIKit

// MARK: - Built-in Theme & ModHub Modules Manager (Zero-Flash Frame-0 Native Host)

enum LCBuiltInModulesManager {
    static let hostManagedKey = "LCUltimateBuiltInHostManaged"
    static let animeThemeEnabledKey = "LCUltimateBuiltInAnimeThemeEnabled"
    static let modHubEnabledKey = "LCUltimateBuiltInModHubEnabled"
    static let themeModeDidChangeNotification = Notification.Name("LCUltimateBuiltInThemeModeDidChange")
    static let modHubDidChangeNotification = Notification.Name("LCUltimateBuiltInModHubDidChange")

    static var animeThemeDylibURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Frameworks/LCAnimeTheme.dylib")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static var modHubDylibURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Frameworks/LCModHub.dylib")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static var isAnimeThemeBundled: Bool { animeThemeDylibURL != nil }
    static var isModHubBundled: Bool { modHubDylibURL != nil }
    static var hasAnyBuiltInModule: Bool { isAnimeThemeBundled || isModHubBundled }

    static var isAnimeThemeLoaded: Bool {
        NSClassFromString("LCATLauncherViewController") != nil
    }

    static var isModHubLoaded: Bool {
        NSClassFromString("LCMHHubViewController") != nil
    }

    static var isAnimeThemeEnabled: Bool {
        get {
            guard isAnimeThemeBundled else { return false }
            let ud = UserDefaults.standard
            if ud.object(forKey: animeThemeEnabledKey) == nil { return true }
            return ud.bool(forKey: animeThemeEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: animeThemeEnabledKey)
            if newValue {
                loadAnimeThemeIfNeeded()
            }
            NotificationCenter.default.post(name: Notification.Name("com.lcanimetheme.settingsDidChange"), object: nil)
            NotificationCenter.default.post(name: themeModeDidChangeNotification, object: nil)
            DispatchQueue.main.async {
                Self.resetSecondaryAppearanceAfterThemeToggle(enabled: newValue)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                Self.resetSecondaryAppearanceAfterThemeToggle(enabled: newValue)
            }
        }
    }

    private static let lcatBackdropTag = 0x4C434154

    private static func resetSecondaryAppearanceAfterThemeToggle(enabled: Bool) {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        for window in windows {
            if window.overrideUserInterfaceStyle != .unspecified {
                window.overrideUserInterfaceStyle = .unspecified
            }
            if let root = window.rootViewController {
                walkViewControllerForAppearanceReset(root, enabled: enabled, visited: NSHashTable<UIViewController>.weakObjects())
            }
        }
    }

    private static func walkViewControllerForAppearanceReset(
        _ vc: UIViewController,
        enabled: Bool,
        visited: NSHashTable<UIViewController>
    ) {
        if visited.contains(vc) { return }
        visited.add(vc)

        let clsName = NSStringFromClass(type(of: vc))
        let isLCATLauncher = clsName.hasPrefix("LCAT")
        if !isLCATLauncher && vc.overrideUserInterfaceStyle != .unspecified {
            vc.overrideUserInterfaceStyle = .unspecified
        }
        if !enabled {
            if let nav = vc as? UINavigationController {
                nav.navigationBar.tintColor = nil
            }
            if let view = vc.viewIfLoaded, !isLCATLauncher {
                restoreClearedScrollViews(in: view)
            }
        }
        if let tab = vc as? UITabBarController, let vcs = tab.viewControllers {
            for child in vcs {
                walkViewControllerForAppearanceReset(child, enabled: enabled, visited: visited)
            }
        }
        if let nav = vc as? UINavigationController {
            for child in nav.viewControllers {
                walkViewControllerForAppearanceReset(child, enabled: enabled, visited: visited)
            }
        }
        for child in vc.children {
            walkViewControllerForAppearanceReset(child, enabled: enabled, visited: visited)
        }
        if let presented = vc.presentedViewController {
            walkViewControllerForAppearanceReset(presented, enabled: enabled, visited: visited)
        }
    }

    private static func restoreClearedScrollViews(in view: UIView) {
        for sub in view.subviews {
            if sub.tag == lcatBackdropTag {
                sub.removeFromSuperview()
                continue
            }
            if let cv = sub as? UICollectionView {
                if cv.backgroundView?.tag == lcatBackdropTag {
                    cv.backgroundView = nil
                }
                if cv.backgroundColor == nil || cv.backgroundColor == .clear {
                    cv.backgroundColor = .systemGroupedBackground
                }
            } else if let tv = sub as? UITableView {
                if tv.backgroundView?.tag == lcatBackdropTag {
                    tv.backgroundView = nil
                }
                if tv.backgroundColor == nil || tv.backgroundColor == .clear {
                    tv.backgroundColor = .systemGroupedBackground
                }
            }
            restoreClearedScrollViews(in: sub)
        }
    }

    static var isModHubEnabled: Bool {
        get {
            guard isModHubBundled else { return false }
            let ud = UserDefaults.standard
            if ud.object(forKey: modHubEnabledKey) == nil { return true }
            return ud.bool(forKey: modHubEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: modHubEnabledKey)
            if newValue {
                loadModHubIfNeeded()
            }
            NotificationCenter.default.post(name: modHubDidChangeNotification, object: nil)
        }
    }

    /// Synchronously loads bundled modules inside LiveContainerSwiftUIApp.init() BEFORE Frame 0 is rendered.
    static func bootstrapIfBundled() {
        guard hasAnyBuiltInModule else { return }
        let ud = UserDefaults.standard
        if isAnimeThemeBundled {
            ud.set(true, forKey: hostManagedKey)
            if ud.object(forKey: animeThemeEnabledKey) == nil {
                ud.set(true, forKey: animeThemeEnabledKey)
            }
            if isAnimeThemeEnabled {
                loadAnimeThemeIfNeeded()
            }
        }
        if isModHubBundled {
            if ud.object(forKey: modHubEnabledKey) == nil {
                ud.set(true, forKey: modHubEnabledKey)
            }
            if isModHubEnabled {
                loadModHubIfNeeded()
            }
        }
    }

    @discardableResult
    static func loadAnimeThemeIfNeeded() -> Bool {
        if isAnimeThemeLoaded { return true }
        guard let url = animeThemeDylibURL else { return false }
        let handle = dlopen(url.path, RTLD_NOW | RTLD_GLOBAL)
        if handle == nil, let err = dlerror() {
            NSLog("[LCUltimate] Failed to dlopen LCAnimeTheme.dylib: %s", err)
            return false
        }
        return isAnimeThemeLoaded
    }

    @discardableResult
    static func loadModHubIfNeeded() -> Bool {
        if isModHubLoaded { return true }
        guard let url = modHubDylibURL else { return false }
        let handle = dlopen(url.path, RTLD_NOW | RTLD_GLOBAL)
        if handle == nil, let err = dlerror() {
            NSLog("[LCUltimate] Failed to dlopen LCModHub.dylib: %s", err)
            return false
        }
        return isModHubLoaded
    }
}

enum LCEditionInfo {
#if LC_ENABLE_BUILTIN_STIKJIT
    static let hasBuiltInStikJIT = true
    static let stikJITVersion = "2.0.1"
#else
    static let hasBuiltInStikJIT = false
    static let stikJITVersion = "未包含 (Performance 版)"
#endif

#if LC_ULTIMATE_DEBUG
    static let isDebugEdition = true
    static let editionName = "3.8.15 Ultimate Debug"
#elseif LC_ENABLE_BUILTIN_STIKJIT
    static let isDebugEdition = false
    static let editionName = "3.8.15 Ultimate"
#else
    static let isDebugEdition = false
    static let editionName = "3.8.15 Performance"
#endif

    static var defaultJITEnabler: JITEnablerType {
#if LC_ENABLE_BUILTIN_STIKJIT
        if #available(iOS 17.4, *) {
            return .StikDebugBuiltIn
        }
        return .StikJIT
#else
        return .StikJIT
#endif
    }

    static func ensureDefaultJITEnablerConfigured() {
        let defaults = LCUtils.appGroupUserDefault
        if defaults.object(forKey: "LCJITEnablerType") == nil {
            defaults.set(defaultJITEnabler.rawValue, forKey: "LCJITEnablerType")
        }
#if !LC_ENABLE_BUILTIN_STIKJIT
        let cur = defaults.integer(forKey: "LCJITEnablerType")
        if cur == JITEnablerType.StikJITHeadless.rawValue || cur == JITEnablerType.StikDebugBuiltIn.rawValue {
            defaults.set(JITEnablerType.StikJIT.rawValue, forKey: "LCJITEnablerType")
        }
#endif
    }
}

// MARK: - Pairing File Management (Local Only, Zero Credential Logging)

enum LCPairingFileKind: String {
    case remotePairing = "RemotePairing (iOS 27 原生)"
    case dual = "双格式 (RemotePairing + Lockdown)"
    case lockdown = "Lockdown (旧版格式)"
    case unknown = "未知格式"
}

struct LCPairingFileStatus {
    let exists: Bool
    let isValidPlist: Bool
    let hasExpectedKeys: Bool
    let kind: LCPairingFileKind
    let sourceLabel: String
    let activeURL: URL?
    let sideStorePairingExists: Bool
    let sideStorePreferredURL: URL?

    var isReadyForBuiltInStikJIT: Bool {
        exists && isValidPlist && (kind == .remotePairing || kind == .dual)
    }

    var summaryText: String {
        guard exists else { return "未配置配对文件".loc }
        if !isValidPlist { return "文件已损毁（非有效 Plist）".loc }
        switch kind {
        case .remotePairing:
            return "有效 · RemotePairing（来源：\(sourceLabel)）"
        case .dual:
            return "有效 · 双格式（来源：\(sourceLabel)）"
        case .lockdown:
            return "旧版 Lockdown 格式（StikJIT 2.0.1 需 RemotePairing，请用下方本机自配对）".loc
        case .unknown:
            return "格式异常（缺少 RemotePairing 或配对证书字段）".loc
        }
    }
}

enum LCPairingFileManager {
    static var stikJITDir: URL {
        LCPath.docPath.appendingPathComponent("StikJIT", isDirectory: true)
    }

    static var stikJITPairingURL: URL {
        stikJITDir.appendingPathComponent("pairingFile.plist")
    }

    static var sideStoreDocsDir: URL {
        LCPath.docPath.appendingPathComponent("SideStore/Documents", isDirectory: true)
    }

    static var sideStoreRemoteRPURL: URL {
        sideStoreDocsDir.appendingPathComponent("PairingFile_RemoteRP.plist")
    }

    static var sideStorePairingURL: URL {
        sideStoreDocsDir.appendingPathComponent("ALTPairingFile.mobiledevicepairing")
    }

    static var sideStoreLockdownURL: URL {
        sideStoreDocsDir.appendingPathComponent("PairingFile_Lockdown.plist")
    }

    static var ddiRootDir: URL {
        sideStoreDocsDir.appendingPathComponent("DMG", isDirectory: true)
    }

    static var ddiCacheDir: URL {
        ddiRootDir.appendingPathComponent("DDI", isDirectory: true)
    }

    static var deviceUsesCryptexDDI: Bool {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return v.majorVersion > 26 || (v.majorVersion == 26 && v.minorVersion >= 4)
    }

    static var expectedDDISuiteName: String {
        deviceUsesCryptexDDI ? "Xcode_iOS_DDI_Cryptex" : "Xcode_iOS_DDI_Personalized"
    }

    static var requiredDDIFilenames: [String] {
        if deviceUsesCryptexDDI {
            return ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache", "Image.dmg.cryptex_info", "Image.dmg.root_hash"]
        }
        return ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]
    }

    static var bundledDDISuiteURL: URL? {
        let fm = FileManager.default
        let suite = expectedDDISuiteName
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("BundledDDI/\(suite)", isDirectory: true),
            Bundle.main.bundleURL.appendingPathComponent("../../BundledDDI/\(suite)", isDirectory: true).standardizedFileURL,
        ]
        for dir in candidates {
            if fm.fileExists(atPath: dir.appendingPathComponent("Image.dmg").path) {
                return dir
            }
        }
        return nil
    }

    static var isBundledDDIAvailable: Bool {
        bundledDDISuiteURL != nil
    }

    static func countCachedRequiredDDIFiles() -> Int {
        let fm = FileManager.default
        let dir = ddiCacheDir
        var count = 0
        for name in requiredDDIFilenames {
            let path = dir.appendingPathComponent(name).path
            if let attrs = try? fm.attributesOfItem(atPath: path),
               (attrs[.size] as? NSNumber)?.int64Value ?? 0 > 0 {
                count += 1
            }
        }
        return count
    }

    private static func classify(plistDict dict: [String: Any]) -> (kind: LCPairingFileKind, validKeys: Bool) {
        let keys = Set(dict.keys)
        let isRP = keys.contains("private_key") && keys.contains("public_key") && keys.contains("identifier")
        let hasLockdownCerts = keys.contains("HostCertificate") || keys.contains("DeviceCertificate") || keys.contains("RootCertificate")
        let hasLockdownID = keys.contains("HostID") || keys.contains("UDID") || keys.contains("SystemBUID")
        let isLockdown = hasLockdownCerts && hasLockdownID

        if isRP && isLockdown {
            return (.dual, true)
        }
        if isRP {
            return (.remotePairing, true)
        }
        if isLockdown {
            return (.lockdown, true)
        }
        return (.unknown, false)
    }

    private static func allSideStoreCandidates() -> [(url: URL, label: String)] {
        let fm = FileManager.default
        var list: [(URL, String)] = [
            (sideStoreRemoteRPURL, "内置 SideStore (RemoteRP)"),
            (sideStorePairingURL, "内置 SideStore (ALTPairingFile)"),
            (sideStoreLockdownURL, "内置 SideStore (Lockdown)"),
        ]
        if let items = try? fm.contentsOfDirectory(atPath: sideStoreDocsDir.path) {
            for name in items.sorted() {
                if name.hasSuffix("_RPPairing.plist") || name.hasSuffix(".mobiledevicepairing") {
                    let url = sideStoreDocsDir.appendingPathComponent(name)
                    if !list.contains(where: { $0.0.path == url.path }) {
                        list.append((url, "内置 SideStore (\(name))"))
                    }
                }
            }
        }
        return list.filter { fm.fileExists(atPath: $0.0.path) }
    }

    private static func inspectSingle(url: URL, label: String) -> (isValidPlist: Bool, kind: LCPairingFileKind, validKeys: Bool) {
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
              let plistObj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plistObj as? [String: Any] else {
            return (false, .unknown, false)
        }
        let classified = classify(plistDict: dict)
        return (true, classified.kind, classified.validKeys)
    }

    static func inspectStatus() -> LCPairingFileStatus {
        let fm = FileManager.default
        let ssCandidates = allSideStoreCandidates()

        // Pick best SideStore candidate (preferring RemotePairing over Lockdown)
        var bestSS: (url: URL, label: String, validPlist: Bool, kind: LCPairingFileKind, validKeys: Bool)? = nil
        for item in ssCandidates {
            let res = inspectSingle(url: item.url, label: item.label)
            if res.kind == .remotePairing || res.kind == .dual {
                bestSS = (item.url, item.label, res.isValidPlist, res.kind, res.validKeys)
                break
            }
            if bestSS == nil {
                bestSS = (item.url, item.label, res.isValidPlist, res.kind, res.validKeys)
            }
        }

        var orderedCandidates: [(url: URL, label: String)] = []
        if fm.fileExists(atPath: stikJITPairingURL.path) {
            orderedCandidates.append((stikJITPairingURL, "Documents/StikJIT/pairingFile.plist"))
        }
        orderedCandidates.append(contentsOf: ssCandidates)

        guard !orderedCandidates.isEmpty else {
            return LCPairingFileStatus(
                exists: false,
                isValidPlist: false,
                hasExpectedKeys: false,
                kind: .unknown,
                sourceLabel: "无",
                activeURL: nil,
                sideStorePairingExists: bestSS != nil,
                sideStorePreferredURL: bestSS?.url
            )
        }

        // Strongly prefer any valid RemotePairing / dual file across StikJIT & SideStore locations
        var fallback: (url: URL, label: String, validPlist: Bool, kind: LCPairingFileKind, validKeys: Bool)? = nil
        for item in orderedCandidates {
            let res = inspectSingle(url: item.url, label: item.label)
            if res.isValidPlist && (res.kind == .remotePairing || res.kind == .dual) {
                return LCPairingFileStatus(
                    exists: true,
                    isValidPlist: true,
                    hasExpectedKeys: true,
                    kind: res.kind,
                    sourceLabel: item.label,
                    activeURL: item.url,
                    sideStorePairingExists: bestSS != nil,
                    sideStorePreferredURL: bestSS?.url
                )
            }
            if fallback == nil {
                fallback = (item.url, item.label, res.isValidPlist, res.kind, res.validKeys)
            }
        }

        let chosen = fallback!
        return LCPairingFileStatus(
            exists: true,
            isValidPlist: chosen.validPlist,
            hasExpectedKeys: chosen.validKeys,
            kind: chosen.kind,
            sourceLabel: chosen.label,
            activeURL: chosen.url,
            sideStorePairingExists: bestSS != nil,
            sideStorePreferredURL: bestSS?.url
        )
    }

    @discardableResult
    static func savePairingData(_ data: Data, alsoSyncToSideStore: Bool = false) throws -> LCPairingFileKind {
        guard !data.isEmpty,
              let plistObj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = plistObj as? [String: Any] else {
            throw NSError(
                domain: "LCPairingFileManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "所选文件不是有效的 Plist 配对文件（.plist / .mobiledevicepairing）。".loc]
            )
        }
        let classified = classify(plistDict: dict)
        guard classified.validKeys else {
            throw NSError(
                domain: "LCPairingFileManager",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "配对文件缺少有效字段（需要 RemotePairing 的 private_key/public_key/identifier，或 Lockdown 证书字段）。".loc]
            )
        }
        let fm = FileManager.default
        try fm.createDirectory(at: stikJITDir, withIntermediateDirectories: true)
        try data.write(to: stikJITPairingURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])

        if alsoSyncToSideStore && (classified.kind == .remotePairing || classified.kind == .dual) {
            try fm.createDirectory(at: sideStoreDocsDir, withIntermediateDirectories: true)
            try data.write(to: sideStoreRemoteRPURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        invalidateReadinessCache()
        return classified.kind
    }

    @discardableResult
    static func importPairingFile(from pickedURL: URL) throws -> LCPairingFileKind {
        let accessed = pickedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { pickedURL.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: pickedURL)
        return try savePairingData(data, alsoSyncToSideStore: false)
    }

    @discardableResult
    static func copyFromBuiltInSideStore() throws -> LCPairingFileKind {
        let status = inspectStatus()
        guard let srcURL = status.sideStorePreferredURL,
              FileManager.default.fileExists(atPath: srcURL.path) else {
            throw NSError(
                domain: "LCPairingFileManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "未找到内置 SideStore 配对文件，请先使用「iOS 27 本机无线自配对」或手动导入。".loc]
            )
        }
        let data = try Data(contentsOf: srcURL)
        return try savePairingData(data, alsoSyncToSideStore: false)
    }

    static func removeStikJITPairingFile() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stikJITPairingURL.path) {
            try fm.removeItem(at: stikJITPairingURL)
        }
        invalidateReadinessCache()
    }

    static func invalidateReadinessCache() {
        LCUtils.appGroupUserDefault.removeObject(forKey: "LCUltimateLastJITDiagnostic")
    }
}

// MARK: - Safe Launcher Resource Optimizer (Never Alters Guest Quality / Resolution / FPS)

enum LCPerformanceOptimizer {
    private static let autoReleaseKey = "LCUltimateAutoReleaseBeforeLaunch"

    static var isAutoReleaseBeforeLaunchEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoReleaseKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoReleaseKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoReleaseKey)
        }
    }

    /// Safely releases launcher-only in-memory caches immediately before handing off to a guest app.
    /// Does not modify guest game rendering, resolution, textures, FPS, or user-enabled tweaks.
    @discardableResult
    static func releaseLauncherResources(clearTemporaryFiles: Bool = false) -> (beforeBytes: UInt64, afterBytes: UInt64) {
        let before = currentFootprintBytes()

        // 1. Release shared in-memory URLCache responses (keeps persistent containers intact)
        URLCache.shared.memoryCapacity = 0
        URLCache.shared.removeAllCachedResponses()
        URLCache.shared.memoryCapacity = 4 * 1024 * 1024

        // 2. Release decoded UIImage icon bitmaps cached by launcher app list models
        // Hot pre-launch path only frees RAM bitmaps (zero disk I/O); manual cleanup also purges disk icon caches.
        let model = DataManager.shared.model
        for app in model.apps {
            if clearTemporaryFiles {
                app.appInfo.clearIconCache()
            } else {
                app.appInfo.cachedIcon = nil
                app.appInfo.cachedIconDark = nil
            }
        }
        for app in model.hiddenApps {
            if clearTemporaryFiles {
                app.appInfo.clearIconCache()
            } else {
                app.appInfo.cachedIcon = nil
                app.appInfo.cachedIconDark = nil
            }
        }

        // 3. Optionally clear orphaned files inside launcher tmp/ (never touches Documents/Applications/Data/Tweaks/SideStore/StikJIT)
        if clearTemporaryFiles {
            let fm = FileManager.default
            let tmpDir = fm.temporaryDirectory
            if let items = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
                for url in items {
                    // Preserve Inbox symlinks and active lock files
                    if url.lastPathComponent.hasSuffix("-Inbox") { continue }
                    try? fm.removeItem(at: url)
                }
            }
        }

        let after = currentFootprintBytes()
#if LC_ULTIMATE_DEBUG
        NSLog("[LCUltimate] releaseLauncherResources footprint: %llu -> %llu bytes", before, after)
#endif
        return (before, after)
    }

    static func prepareForGuestLaunchIfEnabled() {
        guard isAutoReleaseBeforeLaunchEnabled else { return }
        releaseLauncherResources(clearTemporaryFiles: false)
    }

    static func currentFootprintBytes() -> UInt64 {
        let dict = NSExtension.inspectHostEntitlementsAndMemoryFast() as? [String: Any]
        return (dict?["footprintBytes"] as? NSNumber)?.uint64Value ?? 0
    }

    /// Normalizes a per-game JIT script setting into Base64 script data suitable for external
    /// StikDebug / StosDebug URL schemes, while letting Built-in StikJIT/StikDebug use native script paths.
    static func externalJITScriptData(from raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty, trimmed != "auto" else {
            return nil
        }
        if trimmed == "/Frameworks/StikJIT.framework/universal.js" || trimmed == "universal.js" || trimmed == "universal" {
            return LCUtils.base64EncodedUniversalJITScript()
        }
        let bundledMap: [String: String] = [
            "/Frameworks/StikJIT.framework/legacy.js": "Frameworks/StikJIT.framework/legacy.js",
            "legacy.js": "Frameworks/StikJIT.framework/legacy.js",
            "legacy": "Frameworks/StikJIT.framework/legacy.js",
            "/Geode.js": "Geode.js",
            "Geode.js": "Geode.js",
            "Geode": "Geode.js",
            "/maciOS.js": "maciOS.js",
            "maciOS.js": "maciOS.js",
            "maciOS": "maciOS.js",
        ]
        if let relPath = bundledMap[trimmed] {
            let fileURL = Bundle.main.bundleURL.appendingPathComponent(relPath)
            if let data = try? Data(contentsOf: fileURL), !data.isEmpty {
                return data.base64EncodedString()
            }
            return nil
        }
        return trimmed
    }
}

// MARK: - Strict RFC 3986 Query Value Encoder & Cellular Auto-Airplane JIT Settings

enum LCURLQueryEncoder {
    private static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// Encodes a URL query parameter value strictly so ':', '/', '?', '&', '=' and CJK characters
    /// are never truncated by proxy apps (Shadowrocket / Surge / Loon / Stash) or Apple Shortcuts.
    static func encodeValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? value
    }
}

enum LCCellularJITSettings {
    static let autoAirplaneKey = "LCUltimateCellularAutoAirplaneJIT"
    static let shortcutNameKey = "LCUltimateCellularShortcutName"
    static let defaultShortcutName = "LC流量开JIT"

    static var isAutoAirplaneEnabled: Bool {
        get { LCUtils.appGroupUserDefault.bool(forKey: autoAirplaneKey) }
        set { LCUtils.appGroupUserDefault.set(newValue, forKey: autoAirplaneKey) }
    }

    static var shortcutName: String {
        get {
            let raw = (LCUtils.appGroupUserDefault.string(forKey: shortcutNameKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? defaultShortcutName : raw
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            LCUtils.appGroupUserDefault.set(trimmed.isEmpty ? defaultShortcutName : trimmed, forKey: shortcutNameKey)
        }
    }

    static var appScheme: String {
        LCUtils.appUrlScheme() ?? "livecontainer"
    }

    static var callbackURLString: String {
        "\(appScheme)://airplane-jit-ready"
    }

    static var localDevEnableCallbackURLString: String {
        "localdevvpn://enable?scheme=\(LCURLQueryEncoder.encodeValue(appScheme))"
    }

    static func runShortcutURL(name: String? = nil) -> URL? {
        let targetName = (name ?? shortcutName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetName.isEmpty else { return nil }
        let encName = LCURLQueryEncoder.encodeValue(targetName)
        let encInput = LCURLQueryEncoder.encodeValue(callbackURLString)
        return URL(string: "shortcuts://run-shortcut?name=\(encName)&input=text&text=\(encInput)")
    }
}

// MARK: - Loopback-First Policy & Event-Driven LocalDevVPN Fallback Coordinator (Zero Fixed Delays)

enum LCLoopbackPolicy: Int, CaseIterable, Identifiable {
    case autoLoopbackFirst = 0
    case proxyLoopbackOnly = 1
    case localDevVPNOnly = 2

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .autoLoopbackFirst:
            return "自动：本地回环优先，LocalDevVPN 兜底（推荐）".loc
        case .proxyLoopbackOnly:
            return "仅代理本地回环（绝不切换 LocalDevVPN）".loc
        case .localDevVPNOnly:
            return "仅 LocalDevVPN（经典模式）".loc
        }
    }

    var shortName: String {
        switch self {
        case .autoLoopbackFirst: return "本地回环优先 + LocalDevVPN 兜底".loc
        case .proxyLoopbackOnly: return "仅代理本地回环（不切 VPN）".loc
        case .localDevVPNOnly: return "仅 LocalDevVPN".loc
        }
    }

    static let storageKey = "LCUltimateLoopbackPolicy"
    static let sideStoreAutoCheckKey = "LCUltimateSideStoreAutoCheckLoopback"

    static var current: LCLoopbackPolicy {
        get {
            let defaults = LCUtils.appGroupUserDefault
            guard defaults.object(forKey: storageKey) != nil else {
                return .autoLoopbackFirst
            }
            return LCLoopbackPolicy(rawValue: defaults.integer(forKey: storageKey)) ?? .autoLoopbackFirst
        }
        set {
            LCUtils.appGroupUserDefault.set(newValue.rawValue, forKey: storageKey)
        }
    }

    static var isSideStoreAutoCheckEnabled: Bool {
        get {
            let defaults = LCUtils.appGroupUserDefault
            if defaults.object(forKey: sideStoreAutoCheckKey) == nil {
                return true
            }
            return defaults.bool(forKey: sideStoreAutoCheckKey)
        }
        set {
            LCUtils.appGroupUserDefault.set(newValue, forKey: sideStoreAutoCheckKey)
        }
    }
}

struct LCLoopbackProbeResult {
    let isReachable: Bool
    let udpOK: Bool
    let tcpSelfEchoOK: Bool
    let tcpLockdownOK: Bool
    let source: String // "localdevvpn" | "proxy_loopback" | "other_vpn_no_loopback" | "none"
    let interfaceName: String
    let localIP: String
    let anyUtunActive: Bool
    let wifiActive: Bool
    let cellularActive: Bool
    let isCellularOnly: Bool
    let isOffline: Bool

    var tcpOK: Bool {
        tcpSelfEchoOK || tcpLockdownOK
    }

    var isProxyLoopback: Bool {
        isReachable && source == "proxy_loopback"
    }

    var isLocalDevVPN: Bool {
        isReachable && source == "localdevvpn"
    }

    var networkSummaryText: String {
        if wifiActive && cellularActive {
            return "Wi-Fi（蜂窝待机）".loc
        }
        if wifiActive {
            return "Wi-Fi"
        }
        if isCellularOnly {
            return "纯蜂窝流量（无 Wi-Fi）".loc
        }
        return "飞行模式 / 无外网".loc
    }

    var protocolSummary: String {
        if udpOK && tcpOK { return "UDP + TCP 回环均已通".loc }
        if tcpLockdownOK { return "TCP 回环已通 (lockdownd)".loc }
        if tcpSelfEchoOK { return "TCP 本地回环实测已通".loc }
        if udpOK { return "UDP 回环已通".loc }
        return "UDP / TCP 均未通".loc
    }

    var summaryText: String {
        let ifacePart = interfaceName.isEmpty ? "" : interfaceName
        let ipPart: String
        if !ifacePart.isEmpty && !localIP.isEmpty {
            ipPart = "\(ifacePart) / \(localIP)"
        } else {
            ipPart = !ifacePart.isEmpty ? ifacePart : localIP
        }

        switch source {
        case "proxy_loopback":
            return ipPart.isEmpty ? "代理本地回环已通（\(protocolSummary)）" : "代理本地回环已通（\(ipPart)，\(protocolSummary)）"
        case "localdevvpn":
            return ipPart.isEmpty ? "LocalDevVPN 已连接（\(protocolSummary)）" : "LocalDevVPN 已连接（\(ipPart)，\(protocolSummary)）"
        case "other_vpn_no_loopback":
            return ipPart.isEmpty ? "检测到代理/VPN，但 10.7.0.1 回环未通".loc : "检测到代理/VPN（\(ipPart)），但 10.7.0.1 回环未通"
        default:
            return "未检测到 10.7.0.1 本地回环".loc
        }
    }

    static func from(vpnDict: [String: Any]) -> LCLoopbackProbeResult {
        let reachable = (vpnDict["loopbackVerified"] as? Bool) ?? (vpnDict["localDevVPNActive"] as? Bool) ?? false
        let udpOK = (vpnDict["udpLoopbackVerified"] as? Bool) ?? false
        let tcpSelfOK = (vpnDict["tcpSelfEchoVerified"] as? Bool) ?? false
        let tcpLockdownOK = (vpnDict["tcpLockdownVerified"] as? Bool) ?? false
        let source = (vpnDict["loopbackSource"] as? String) ?? (reachable ? "localdevvpn" : "none")
        let iface = (vpnDict["interfaceName"] as? String) ?? ""
        let routeIP = (vpnDict["routeLocalIP"] as? String) ?? ""
        let matchedIP = (vpnDict["matchedLocalIP"] as? String) ?? ""
        let anyUtun = (vpnDict["anyUtunActive"] as? Bool) ?? false
        let wifi = (vpnDict["wifiActive"] as? Bool) ?? false
        let cell = (vpnDict["cellularActive"] as? Bool) ?? false
        let cellOnly = (vpnDict["isCellularOnly"] as? Bool) ?? (!wifi && cell)
        let offline = (vpnDict["isOffline"] as? Bool) ?? (!wifi && !cell)
        return LCLoopbackProbeResult(
            isReachable: reachable,
            udpOK: udpOK,
            tcpSelfEchoOK: tcpSelfOK,
            tcpLockdownOK: tcpLockdownOK,
            source: source,
            interfaceName: iface,
            localIP: routeIP.isEmpty ? matchedIP : routeIP,
            anyUtunActive: anyUtun,
            wifiActive: wifi,
            cellularActive: cell,
            isCellularOnly: cellOnly,
            isOffline: offline
        )
    }
}

@MainActor
final class LCLocalDevVPNCoordinator: ObservableObject {
    static let shared = LCLocalDevVPNCoordinator()

    @Published var pendingClassicMode: UInt?
    @Published var pendingSideStoreURL: String?
    @Published var pendingResumeMessage: String?
    @Published var pendingFromShortcut: Bool = false

    private var resumeTask: Task<Void, Never>?

    var isLocalDevVPNInstalled: Bool {
        guard let url = URL(string: "localdevvpn://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    var isShortcutsInstalled: Bool {
        guard let url = URL(string: "shortcuts://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    var isStikDebugInstalled: Bool {
        let candidates = ["stikdebug://", "stikjit://"]
        return candidates.contains { s in
            guard let u = URL(string: s) else { return false }
            return UIApplication.shared.canOpenURL(u)
        }
    }

    nonisolated static func probeLoopbackAsync() async -> LCLoopbackProbeResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let vpn = (NSExtension.detectLocalDevVPNInterface() as? [String: Any]) ?? [:]
                continuation.resume(returning: LCLoopbackProbeResult.from(vpnDict: vpn))
            }
        }
    }

    nonisolated static func checkTunnelActiveAsync() async -> Bool {
        let probe = await probeLoopbackAsync()
        return probe.isReachable
    }

    func isLocalDevVPNTunnelActive() -> Bool {
        let vpn = (NSExtension.detectLocalDevVPNInterface() as? [String: Any]) ?? [:]
        return LCLoopbackProbeResult.from(vpnDict: vpn).isReachable
    }

    func clearPendingLaunch() {
        resumeTask?.cancel()
        resumeTask = nil
        pendingClassicMode = nil
        pendingSideStoreURL = nil
        pendingResumeMessage = nil
        pendingFromShortcut = false
    }

    /// Invokes LocalDevVPN's official URL scheme with callback back to LiveContainer (for JIT game launch).
    /// Does not add any fixed sleep; resumes immediately when iOS returns control to LiveContainer.
    func requestConnectLocalDevVPN(resumeClassicMode: UInt? = nil) -> Bool {
        let scheme = LCURLQueryEncoder.encodeValue(LCUtils.appUrlScheme() ?? "livecontainer")
        guard let url = URL(string: "localdevvpn://enable?scheme=\(scheme)") else {
            return false
        }
        guard UIApplication.shared.canOpenURL(url) else {
            return false
        }
        pendingSideStoreURL = nil
        pendingFromShortcut = false
        if let resumeClassicMode {
            pendingClassicMode = resumeClassicMode
            pendingResumeMessage = "等待 LocalDevVPN 连接完成后立即启动游戏...".loc
        }
        UIApplication.shared.open(url)
        return true
    }

    /// Requests LocalDevVPN to disconnect and return immediately to LiveContainer.
    func requestDisconnectLocalDevVPN() -> Bool {
        let scheme = LCURLQueryEncoder.encodeValue(LCUtils.appUrlScheme() ?? "livecontainer")
        guard let url = URL(string: "localdevvpn://disable?scheme=\(scheme)") else {
            return false
        }
        guard UIApplication.shared.canOpenURL(url) else {
            return false
        }
        UIApplication.shared.open(url)
        return true
    }

    /// Invokes LocalDevVPN as fallback before launching Built-in SideStore (e.g. one-tap refreshAll).
    /// Immediately opens Built-in SideStore once LocalDevVPN redirects back to LiveContainer.
    func requestConnectLocalDevVPN(resumeSideStoreURL: String) -> Bool {
        let scheme = LCURLQueryEncoder.encodeValue(LCUtils.appUrlScheme() ?? "livecontainer")
        guard let url = URL(string: "localdevvpn://enable?scheme=\(scheme)") else {
            return false
        }
        guard UIApplication.shared.canOpenURL(url) else {
            return false
        }
        pendingClassicMode = nil
        pendingFromShortcut = false
        pendingSideStoreURL = resumeSideStoreURL
        pendingResumeMessage = resumeSideStoreURL.isEmpty
            ? "等待 LocalDevVPN 连接完成后立即打开内置 SideStore..."
            : "等待 LocalDevVPN 连接完成后自动进入 SideStore 并一键刷新...".loc
        UIApplication.shared.open(url)
        return true
    }

    /// Invokes the user's iOS Shortcut for Cellular -> Airplane Mode -> LocalDevVPN -> callback back to LiveContainer.
    func requestRunCellularAirplaneShortcut(resumeClassicMode: UInt? = nil, customName: String? = nil) -> Bool {
        guard let url = LCCellularJITSettings.runShortcutURL(name: customName) else {
            return false
        }
        guard UIApplication.shared.canOpenURL(url) else {
            return false
        }
        pendingSideStoreURL = nil
        if let resumeClassicMode {
            pendingClassicMode = resumeClassicMode
            pendingFromShortcut = true
            pendingResumeMessage = "已触发快捷指令「\(customName ?? LCCellularJITSettings.shortcutName)」，等待飞行模式 + LocalDevVPN 回调启动游戏..."
        }
        UIApplication.shared.open(url)
        return true
    }

    /// Invokes the user's iOS Shortcut before opening Built-in SideStore when on cellular data.
    func requestRunCellularAirplaneShortcut(resumeSideStoreURL: String, customName: String? = nil) -> Bool {
        guard let url = LCCellularJITSettings.runShortcutURL(name: customName) else {
            return false
        }
        guard UIApplication.shared.canOpenURL(url) else {
            return false
        }
        pendingClassicMode = nil
        pendingSideStoreURL = resumeSideStoreURL
        pendingFromShortcut = true
        pendingResumeMessage = "已触发快捷指令「\(customName ?? LCCellularJITSettings.shortcutName)」，等待飞行模式回环就绪后进入 SideStore..."
        UIApplication.shared.open(url)
        return true
    }

    /// Called immediately on scene activation / callback URL.
    /// Uses event-driven bounded probing (0ms when already up, max ~2.4s settle window after Airplane Mode / VPN switch).
    func resumePendingLaunchIfReady(requireActiveTunnel: Bool = false, waitForSettle: Bool = false) {
        guard pendingSideStoreURL != nil || pendingClassicMode != nil else { return }

        let shouldWait = waitForSettle || pendingFromShortcut
        if !requireActiveTunnel && !shouldWait {
            executePendingLaunchNow()
            return
        }

        resumeTask?.cancel()
        resumeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let maxAttempts = shouldWait ? 16 : 1
            var reachable = false
            for attempt in 0..<maxAttempts {
                if Task.isCancelled { return }
                let probe = await Self.probeLoopbackAsync()
                if probe.isReachable {
                    reachable = true
                    break
                }
                if attempt + 1 < maxAttempts {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
            }
            if Task.isCancelled { return }
            if reachable {
                self.executePendingLaunchNow()
            } else if !requireActiveTunnel && !self.pendingFromShortcut {
                // Explicit LocalDevVPN URL callback fallback
                self.executePendingLaunchNow()
            } else if self.pendingFromShortcut {
                let targetName = LCCellularJITSettings.shortcutName
                self.pendingResumeMessage = "快捷指令「\(targetName)」已返回，但 10.7.0.1 本地回环暂未连通，请确认快捷指令已开启飞行模式并连接 LocalDevVPN。"
            }
        }
    }

    private func executePendingLaunchNow() {
        if let sideStoreURL = pendingSideStoreURL {
            clearPendingLaunch()
            LCUtils.openSideStore(urlStr: sideStoreURL.isEmpty ? nil : sideStoreURL)
            return
        }
        if let mode = pendingClassicMode {
            clearPendingLaunch()
            UserDefaults.standard.set(true, forKey: "LCUseBuiltInStikJITForNextLaunch")
            LCPerformanceOptimizer.prepareForGuestLaunchIfEnabled()
            LCSharedUtils.launchToGuestApp(withClassicMode: mode)
        }
    }
}

// MARK: - Host-Side Multitask Built-In StikJIT Darwin IPC Listener

/// Listens for built-in StikDebug/StikJIT activation requests posted over Darwin notifications
/// by guest emulators running inside Multitask LiveProcess.appex extensions (where iOS blocks
/// both nested NSExtension spawning and UIApplication.openURL:).
final class LCBuiltInJITMultitaskIPC {
    static let shared = LCBuiltInJITMultitaskIPC()

    private let queue = DispatchQueue(label: "com.kdt.livecontainer.stikjit.ipc", qos: .userInitiated)
    private var isListening = false
    private var lastHandledNonce: String = ""

    private init() {}

    static func startListening() {
        shared.start()
    }

    private func start() {
        guard !isListening else { return }
        isListening = true
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observer,
            { _, obs, _, _, _ in
                guard let obs else { return }
                let ipc = Unmanaged<LCBuiltInJITMultitaskIPC>.fromOpaque(obs).takeUnretainedValue()
                ipc.handleIncomingRequest()
            },
            "com.kdt.livecontainer.stikjit.request" as CFString,
            nil,
            .deliverImmediately
        )
    }

    private func handleIncomingRequest() {
        queue.async { [weak self] in
            guard let self else { return }
            let sharedDefaults = LCUtils.appGroupUserDefault
            sharedDefaults.synchronize()
            guard let req = sharedDefaults.dictionary(forKey: "LCBuiltInJITMultitaskRequest") else { return }
            let nonce = (req["nonce"] as? String) ?? ""
            guard !nonce.isEmpty, nonce != self.lastHandledNonce else { return }
            let ts = (req["timestamp"] as? Double) ?? 0
            if ts > 0 && abs(CFAbsoluteTimeGetCurrent() - ts) > 30.0 {
                return
            }
            self.lastHandledNonce = nonce

            let pid = (req["pid"] as? Int) ?? 0
            guard pid > 0 else {
                self.postReply(nonce: nonce, success: false, error: "Invalid target PID.")
                return
            }

            var script = ((req["script"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let appName = (req["appName"] as? String) ?? ""
            let bundleId = (req["bundleId"] as? String) ?? ""
            var forceScript = (req["forceScript"] as? Bool) ?? false

            if script.isEmpty {
                for cand in [appName, bundleId] where !cand.isEmpty {
                    if let auto = NSExtension.autoStikDebugScript(forAppName: cand), !auto.isEmpty {
                        script = auto
                        break
                    }
                }
            }
            if script.isEmpty && NSExtension.isTXMDevice() {
                script = "/Frameworks/StikJIT.framework/universal.js"
            }
            if !script.isEmpty {
                forceScript = true
            }

            let hostScheme = LCUtils.appUrlScheme() ?? "livecontainer"
            let docPath = LCPath.docPath.path
            let errText = NSExtension.spawnStikJIT(
                withHostURLScheme: hostScheme,
                docPath: docPath,
                script: script,
                forceScript: forceScript,
                targetPID: pid_t(pid)
            )
            let ok = (errText == nil || errText?.isEmpty == true)
            self.postReply(nonce: nonce, success: ok, error: errText ?? "")
        }
    }

    private func postReply(nonce: String, success: Bool, error: String) {
        let sharedDefaults = LCUtils.appGroupUserDefault
        sharedDefaults.set([
            "nonce": nonce,
            "success": success,
            "error": error,
            "timestamp": CFAbsoluteTimeGetCurrent(),
        ], forKey: "LCBuiltInJITMultitaskReply")
        sharedDefaults.synchronize()
        let replyName = "com.kdt.livecontainer.stikjit.reply.\(nonce)" as CFString
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(replyName),
            nil,
            nil,
            true
        )
    }
}

// MARK: - Real Host Diagnostics & Sanitized Report Builder

enum LCDDISourceMode: String, CaseIterable, Identifiable {
    case bundled = "bundled"
    case online = "online"

    static let storageKey = "LCUltimateDDISourceMode"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .bundled:
            return "内置离线 DDI（默认，免下载）".loc
        case .online:
            return "在线从 GitHub 下载 DDI".loc
        }
    }

    var shortName: String {
        switch self {
        case .bundled:
            return "内置离线（免下载）".loc
        case .online:
            return "在线下载（GitHub）".loc
        }
    }

    static var current: LCDDISourceMode {
        let raw = LCUtils.appGroupUserDefault.string(forKey: storageKey) ?? LCDDISourceMode.bundled.rawValue
        return LCDDISourceMode(rawValue: raw) ?? .bundled
    }
}

struct LCUltimateDiagnosticSnapshot {
    let editionName: String
    let appVersion: String
    let bundleID: String
    let iosVersion: String
    let physicalMemoryBytes: UInt64
    let footprintBytes: UInt64
    let peakFootprintBytes: UInt64
    let availableMemoryBytes: UInt64
    let estimatedJetsamLimitBytes: UInt64
    let thermalState: ProcessInfo.ThermalState

    // Layer 1: Binary/runtime code-signature entitlements via SecTask
    let signedGetTaskAllow: Bool
    let signedIncreasedMemory: Bool
    let signedExtendedVA: Bool
    let signedIncreasedDebugMemory: Bool

    // Layer 2: Provisioning profile (embedded.mobileprovision) actual portal authorizations
    let profileStatus: String
    let profileGetTaskAllow: Bool
    let profileIncreasedMemory: Bool
    let profileExtendedVA: Bool
    let profileIncreasedDebugMemory: Bool

    // Game Mode & ProMotion
    let lsSupportsGameMode: Bool
    let gcSupportsGameMode: Bool
    let appCategoryType: String
    let caDisableMinFrameDuration: Bool
    let maxScreenFPS: Int

    // JIT & Helper
    let currentJITEnabler: JITEnablerType
    let stikJITVersion: String
    let builtInStikJITCompiled: Bool
    let csDebugged: Bool
    let helperAvailable: Bool
    let helperBundleID: String
    let vpnTunnelActive: Bool
    let vpnAnyUtunActive: Bool
    let vpnInterfaceName: String
    let vpnProbeCompleted: Bool
    let loopbackProbe: LCLoopbackProbeResult
    let loopbackPolicy: LCLoopbackPolicy
    let localDevVPNInstalled: Bool
    let stikDebugInstalled: Bool
    let pairingStatus: LCPairingFileStatus
    let ddiSourceMode: LCDDISourceMode
    let ddiBundledAvailable: Bool
    let ddiUsesCryptex: Bool
    let ddiCachedFilesCount: Int
    let ddiRequiredFilesCount: Int
    let txmState: String
    let lastJITSuccess: Bool?
    let lastJITStage: String
    let lastJITError: String
    let lastJITDDIMounted: Bool?
    let lastJITTimestamp: Date?
    let lastJITLogs: [String]
    let guestTweakLoaderInit: String
    let guestLastStikDebugIntercept: String
    let guestRecentURLCalls: [String]
    let interactiveTraceSummary: String
    let interactiveTraceLogs: [String]

    static func capture(includeVPNProbe: Bool = false) -> LCUltimateDiagnosticSnapshot {
        let localDevInstalled = URL(string: "localdevvpn://").map { UIApplication.shared.canOpenURL($0) } ?? false
        let stikDebugInstalled = ["stikdebug://", "stikjit://"].contains { s in
            URL(string: s).map { UIApplication.shared.canOpenURL($0) } ?? false
        }
        let iosVer = "\(UIDevice.current.systemVersion) (\(UIDevice.current.buildVersion ?? "unknown"))"
        let maxFPS = UIScreen.main.maximumFramesPerSecond
        return buildSnapshot(
            includeVPNProbe: includeVPNProbe,
            iosVersion: iosVer,
            maxScreenFPS: maxFPS,
            localDevVPNInstalled: localDevInstalled,
            stikDebugInstalled: stikDebugInstalled
        )
    }

    @MainActor
    static func captureAsync(includeVPNProbe: Bool = true) async -> LCUltimateDiagnosticSnapshot {
        let localDevInstalled = URL(string: "localdevvpn://").map { UIApplication.shared.canOpenURL($0) } ?? false
        let stikDebugInstalled = ["stikdebug://", "stikjit://"].contains { s in
            URL(string: s).map { UIApplication.shared.canOpenURL($0) } ?? false
        }
        let iosVer = "\(UIDevice.current.systemVersion) (\(UIDevice.current.buildVersion ?? "unknown"))"
        let maxFPS = UIScreen.main.maximumFramesPerSecond
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let snap = buildSnapshot(
                    includeVPNProbe: includeVPNProbe,
                    iosVersion: iosVer,
                    maxScreenFPS: maxFPS,
                    localDevVPNInstalled: localDevInstalled,
                    stikDebugInstalled: stikDebugInstalled
                )
                continuation.resume(returning: snap)
            }
        }
    }

    private static func buildSnapshot(
        includeVPNProbe: Bool,
        iosVersion: String,
        maxScreenFPS: Int,
        localDevVPNInstalled: Bool,
        stikDebugInstalled: Bool
    ) -> LCUltimateDiagnosticSnapshot {
        let rawObj = includeVPNProbe
            ? NSExtension.inspectHostEntitlementsAndMemory()
            : NSExtension.inspectHostEntitlementsAndMemoryFast()
        let raw = (rawObj as? [String: Any]) ?? [:]
        let signed = (raw["signedEntitlements"] as? [String: Any]) ?? [:]
        let profile = (raw["profileEntitlements"] as? [String: Any]) ?? [:]
        let info = (raw["infoPlist"] as? [String: Any]) ?? [:]
        let vpn = (raw["vpn"] as? [String: Any]) ?? [:]

        let defaults = LCUtils.appGroupUserDefault
        let rawEnabler = defaults.object(forKey: "LCJITEnablerType") != nil
            ? defaults.integer(forKey: "LCJITEnablerType")
            : LCEditionInfo.defaultJITEnabler.rawValue
        let enabler = JITEnablerType(rawValue: rawEnabler) ?? LCEditionInfo.defaultJITEnabler

        let lastDiag = (defaults.dictionary(forKey: "LCUltimateLastJITDiagnostic")) ?? [:]
        let lastSuccess: Bool? = (lastDiag["success"] as? NSNumber)?.boolValue
        let lastDDIMounted: Bool? = (lastDiag["ddiMounted"] as? NSNumber)?.boolValue
        let lastStage = (lastDiag["stage"] as? String) ?? "尚无记录"
        let lastError = (lastDiag["error"] as? String) ?? ""
        let txmState = (lastDiag["txmState"] as? String) ?? (LCUtils.isTXMScriptRequired() ? "present" : "unknown")
        let lastLogs = (lastDiag["logs"] as? [String]) ?? []
        let lastTS: Date?
        if let ts = (lastDiag["timestamp"] as? NSNumber)?.doubleValue, ts > 0 {
            lastTS = Date(timeIntervalSince1970: ts)
        } else {
            lastTS = nil
        }
        let guestTLInit = defaults.string(forKey: "LCGuestLastTweakLoaderInit") ?? ""
        let guestLastIntercept = defaults.string(forKey: "LCGuestLastStikDebugIntercept") ?? ""
        let guestRecentCalls = (defaults.array(forKey: "LCGuestRecentURLCalls") as? [String]) ?? []
        let traceDict = defaults.dictionary(forKey: "LCUltimateInteractiveJITTrace") ?? [:]
        let traceSummary: String
        let traceLogs: [String]
        if !traceDict.isEmpty {
            let tPid = (traceDict["pid"] as? NSNumber)?.intValue ?? 0
            let tStatus = (traceDict["status"] as? String) ?? "unknown"
            let tScript = (traceDict["script"] as? String) ?? "unknown"
            let tTXM = (traceDict["hasTXM"] as? NSNumber)?.boolValue ?? false
            let tSig = (traceDict["signalCount"] as? NSNumber)?.intValue ?? 0
            let tBrk = (traceDict["brkCount"] as? NSNumber)?.intValue ?? 0
            let tBlessed = (traceDict["blessedCount"] as? NSNumber)?.intValue ?? 0
            let tErr = (traceDict["lastError"] as? String) ?? ""
            var s = "pid=\(tPid) | status=\(tStatus) | script=\(tScript) | txm=\(tTXM) | signals=\(tSig) | brk=\(tBrk) | blessed=\(tBlessed)"
            if !tErr.isEmpty {
                s += " | err=\(tErr)"
            }
            traceSummary = s
            traceLogs = (traceDict["logs"] as? [String]) ?? []
        } else {
            traceSummary = ""
            traceLogs = []
        }

        // Count cached DDI files matching current iOS requirement in SideStore/Documents/DMG/DDI (pure read-only)
        let ddiSourceMode = LCDDISourceMode.current
        let ddiBundledAvailable = LCPairingFileManager.isBundledDDIAvailable
        let ddiUsesCryptex = LCPairingFileManager.deviceUsesCryptexDDI
        let ddiRequiredCount = LCPairingFileManager.requiredDDIFilenames.count
        let ddiCount = LCPairingFileManager.countCachedRequiredDDIFiles()

        let thermalRaw = (raw["thermalState"] as? Int) ?? ProcessInfo.processInfo.thermalState.rawValue
        let thermal = ProcessInfo.ThermalState(rawValue: thermalRaw) ?? .nominal

        let probe = LCLoopbackProbeResult.from(vpnDict: vpn)
        let loopbackPolicy = LCLoopbackPolicy.current

        return LCUltimateDiagnosticSnapshot(
            editionName: LCEditionInfo.editionName,
            appVersion: (info["CFBundleShortVersionString"] as? String) ?? "3.8.15",
            bundleID: (info["CFBundleIdentifier"] as? String) ?? "",
            iosVersion: iosVersion,
            physicalMemoryBytes: (raw["physicalMemoryBytes"] as? NSNumber)?.uint64Value ?? ProcessInfo.processInfo.physicalMemory,
            footprintBytes: (raw["footprintBytes"] as? NSNumber)?.uint64Value ?? 0,
            peakFootprintBytes: (raw["peakFootprintBytes"] as? NSNumber)?.uint64Value ?? 0,
            availableMemoryBytes: (raw["availableMemoryBytes"] as? NSNumber)?.uint64Value ?? 0,
            estimatedJetsamLimitBytes: (raw["estimatedJetsamLimitBytes"] as? NSNumber)?.uint64Value ?? 0,
            thermalState: thermal,
            signedGetTaskAllow: (signed["getTaskAllow"] as? Bool) ?? false,
            signedIncreasedMemory: (signed["increasedMemoryLimit"] as? Bool) ?? false,
            signedExtendedVA: (signed["extendedVirtualAddressing"] as? Bool) ?? false,
            signedIncreasedDebugMemory: (signed["increasedDebuggingMemoryLimit"] as? Bool) ?? false,
            profileStatus: (profile["status"] as? String) ?? "unknown",
            profileGetTaskAllow: (profile["getTaskAllow"] as? Bool) ?? false,
            profileIncreasedMemory: (profile["increasedMemoryLimit"] as? Bool) ?? false,
            profileExtendedVA: (profile["extendedVirtualAddressing"] as? Bool) ?? false,
            profileIncreasedDebugMemory: (profile["increasedDebuggingMemoryLimit"] as? Bool) ?? false,
            lsSupportsGameMode: (info["LSSupportsGameMode"] as? Bool) ?? false,
            gcSupportsGameMode: (info["GCSupportsGameMode"] as? Bool) ?? false,
            appCategoryType: (info["LSApplicationCategoryType"] as? String) ?? "",
            caDisableMinFrameDuration: (info["CADisableMinimumFrameDurationOnPhone"] as? Bool) ?? false,
            maxScreenFPS: maxScreenFPS,
            currentJITEnabler: enabler,
            stikJITVersion: (raw["stikJITVersion"] as? String) ?? LCEditionInfo.stikJITVersion,
            builtInStikJITCompiled: (raw["builtInStikJITCompiled"] as? Bool) ?? LCEditionInfo.hasBuiltInStikJIT,
            csDebugged: (raw["csDebugged"] as? Bool) ?? false,
            helperAvailable: (raw["helperAvailable"] as? Bool) ?? false,
            helperBundleID: (raw["helperBundleID"] as? String) ?? "",
            vpnTunnelActive: probe.isReachable,
            vpnAnyUtunActive: probe.anyUtunActive,
            vpnInterfaceName: probe.interfaceName,
            vpnProbeCompleted: includeVPNProbe,
            loopbackProbe: probe,
            loopbackPolicy: loopbackPolicy,
            localDevVPNInstalled: localDevVPNInstalled,
            stikDebugInstalled: stikDebugInstalled,
            pairingStatus: LCPairingFileManager.inspectStatus(),
            ddiSourceMode: ddiSourceMode,
            ddiBundledAvailable: ddiBundledAvailable,
            ddiUsesCryptex: ddiUsesCryptex,
            ddiCachedFilesCount: ddiCount,
            ddiRequiredFilesCount: ddiRequiredCount,
            txmState: txmState,
            lastJITSuccess: lastSuccess,
            lastJITStage: lastStage,
            lastJITError: lastError,
            lastJITDDIMounted: lastDDIMounted,
            lastJITTimestamp: lastTS,
            lastJITLogs: lastLogs,
            guestTweakLoaderInit: guestTLInit,
            guestLastStikDebugIntercept: guestLastIntercept,
            guestRecentURLCalls: guestRecentCalls,
            interactiveTraceSummary: traceSummary,
            interactiveTraceLogs: traceLogs
        )
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        if bytes == 0 { return "未知".loc }
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 1.0 {
            return String(format: "%.2f GB", gb)
        }
        let mb = Double(bytes) / 1_048_576.0
        return String(format: "%.1f MB", mb)
    }

    var thermalLabel: String {
        switch thermalState {
        case .nominal: return "正常 (Nominal)".loc
        case .fair: return "轻度升温 (Fair)".loc
        case .serious: return "较热 (Serious)".loc
        case .critical: return "严重过热降频 (Critical)".loc
        @unknown default: return "未知".loc
        }
    }

    var txmLabel: String {
        switch txmState {
        case "present": return "Present (存在 TXM/SPTM，需脚本)".loc
        case "not_present": return "Not Present (无 TXM)".loc
        default: return "Unknown (未知，请执行检测)".loc
        }
    }

    func sanitizedReportText() -> String {
        // Redact Team ID suffix from bundle identifiers if present
        func redactBundleID(_ bid: String) -> String {
            let parts = bid.split(separator: ".")
            if parts.count >= 4 {
                return parts.prefix(3).joined(separator: ".") + ".[TEAM_REDACTED]"
            }
            return bid.isEmpty ? "unknown" : bid
        }

        let fmt = ISO8601DateFormatter()
        let ts = fmt.string(from: Date())
        let lastRunStr = lastJITTimestamp.map { fmt.string(from: $0) } ?? "none"
        let profileNote = profileStatus == "present" ? "已读取 embedded.mobileprovision".loc : "无法读取(\(profileStatus))"

        var lines: [String] = [
            "=== LiveContainer Ultimate 脱敏诊断报告 ===",
            "生成时间: \(ts)",
            "构建版本: \(editionName) (App \(appVersion))",
            "Bundle ID (脱敏): \(redactBundleID(bundleID))",
            "系统版本: iOS \(iosVersion)",
            "",
            "[内存与性能]",
            "设备物理内存: \(Self.formatBytes(physicalMemoryBytes))",
            "当前进程占用 (phys_footprint): \(Self.formatBytes(footprintBytes))",
            "当前进程峰值 (peak): \(Self.formatBytes(peakFootprintBytes))",
            "当前剩余可用内存 (os_proc_available_memory): \(Self.formatBytes(availableMemoryBytes))",
            "实测 Jetsam 可用总额估算: \(Self.formatBytes(estimatedJetsamLimitBytes))",
            "温控状态: \(thermalLabel)",
            "Game Mode (LS/GC/Category): \(lsSupportsGameMode) / \(gcSupportsGameMode) / \(appCategoryType)",
            "ProMotion (CADisableMinFrameDuration / Screen Max FPS): \(caDisableMinFrameDuration) / \(maxScreenFPS) Hz",
            "",
            "[权限三层核对 — 绝不将配置值等同于系统生效]",
            "描述文件状态: \(profileNote)",
            "get-task-allow: 签名=\(signedGetTaskAllow) | 描述文件=\(profileStatus == "present" ? String(profileGetTaskAllow) : "未知".loc)",
            "increased-memory-limit: 签名=\(signedIncreasedMemory) | 描述文件=\(profileStatus == "present" ? String(profileIncreasedMemory) : "未知".loc)",
            "extended-virtual-addressing: 签名=\(signedExtendedVA) | 描述文件=\(profileStatus == "present" ? String(profileExtendedVA) : "未知".loc)",
            "increased-debugging-memory-limit: 签名=\(signedIncreasedDebugMemory) | 描述文件=\(profileStatus == "present" ? String(profileIncreasedDebugMemory) : "未知".loc)",
            "",
            "[JIT 与辅助进程]",
            "当前 JIT 引擎: \(currentJITEnabler.displayName)",
            "内置 StikJIT 支持: \(builtInStikJITCompiled) (版本: \(stikJITVersion))",
            "当前进程 CS_DEBUGGED: \(csDebugged)",
            "TXM/SPTM: \(txmLabel)",
            "本地回环策略: \(loopbackPolicy.shortName) | SideStore 自动检测=\(LCLoopbackPolicy.isSideStoreAutoCheckEnabled)",
            "当前网络环境: \(loopbackProbe.networkSummaryText) | 流量自动飞行模式开JIT=\(LCCellularJITSettings.isAutoAirplaneEnabled) (快捷指令=\(LCCellularJITSettings.shortcutName))",
            "10.7.0.1 本地回环检测: \(loopbackProbe.summaryText) | source=\(loopbackProbe.source) | UDP=\(loopbackProbe.udpOK) | TCP_self=\(loopbackProbe.tcpSelfEchoOK) | TCP_lockdownd=\(loopbackProbe.tcpLockdownOK) | LocalDevVPN已安装=\(localDevVPNInstalled)",
            "外置 StikDebug 已安装: \(stikDebugInstalled)",
            "配对文件状态: \(pairingStatus.summaryText) (内容已脱敏，未导出)",
            "DDI 来源模式: \(ddiSourceMode.shortName) | 内置离线包可用: \(ddiBundledAvailable) | 规格: \(ddiUsesCryptex ? "Cryptex(5)" : "Personalized(3)")",
            "DDI 本地缓存: \(ddiCachedFilesCount)/\(ddiRequiredFilesCount) 个文件 | 最近挂载状态: \(lastJITDDIMounted.map { $0 ? "已挂载".loc : "未挂载/未知" } ?? "未知")",
            "辅助进程 LiveProcess: \(helperAvailable ? "可用".loc : "缺失".loc)",
            "最近一次 JIT 检查/启动时间: \(lastRunStr)",
            "最近一次结果: \(lastJITSuccess.map { $0 ? "成功".loc : "失败" } ?? "尚无记录") | 阶段: \(lastJITStage)",
        ]
        if !lastJITError.isEmpty {
            lines.append("最近一次错误: \(lastJITError)")
        }
        lines.append("最近一次客体 TweakLoader 加载: \(guestTweakLoaderInit.isEmpty ? "尚无记录".loc : guestTweakLoaderInit)")
        lines.append("最近一次客体 App JIT 拦截记录: \(guestLastStikDebugIntercept.isEmpty ? "尚无记录".loc : guestLastStikDebugIntercept)")
        if !interactiveTraceSummary.isEmpty {
            lines.append("交互脚本实时状态: \(interactiveTraceSummary)")
        }
        if !guestRecentURLCalls.isEmpty {
            lines.append("")
            lines.append("[最近客体 App URL/安装探测记录 (已脱敏)]")
            lines.append(contentsOf: guestRecentURLCalls)
        }
        if !interactiveTraceLogs.isEmpty {
            lines.append("")
            lines.append("[内置 JIT 交互脚本实时日志 (已脱敏)]")
            lines.append(contentsOf: interactiveTraceLogs)
        }
        if !lastJITLogs.isEmpty {
            lines.append("")
            lines.append("[最近一次脱敏阶段日志]")
            lines.append(contentsOf: lastJITLogs)
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Persistent Background Keep-Alive Manager (Silent Audio .mixWithOthers)

@MainActor
final class LCBackgroundKeepAliveManager: NSObject, ObservableObject {
    static let shared = LCBackgroundKeepAliveManager()
    static let defaultsKey = "LCBackgroundKeepAliveEnabled"
    // Custom: timed auto-off (minutes in background; 0 = never).
    static let autoOffMinutesKey = "LCBackgroundKeepAliveAutoOffMinutes"
    // Custom v12: per-window keep-alive requests (window menu toggle).
    // Reference-counted: playback runs while the global toggle OR any
    // window request is on. Ids are mirrored to defaults so the ObjC
    // window menu can read state synchronously; cleared on launch since
    // windows do not survive a host restart.
    static let windowKeepAliveIdsKey = "LCWindowKeepAliveIds"
    private var windowKeepAliveIds: Set<String> = []
    var effectiveEnabled: Bool { isEnabled || !windowKeepAliveIds.isEmpty }

    func setWindowKeepAlive(_ on: Bool, windowId: String) {
        if on { windowKeepAliveIds.insert(windowId) } else { windowKeepAliveIds.remove(windowId) }
        LCUtils.appGroupUserDefault.set(Array(windowKeepAliveIds), forKey: Self.windowKeepAliveIdsKey)
        if effectiveEnabled {
            isSuspendedByAutoOff = false
            startPlayback()
        } else {
            stopPlayback(deactivateSessionIfAllowed: true)
        }
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var isActive: Bool = false
    @Published private(set) var autoOffMinutes: Int
    @Published private(set) var autoOffDeadline: Date?
    @Published private(set) var isSuspendedByAutoOff: Bool = false

    private var player: AVAudioPlayer?
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var didRegisterObservers = false
    private var watchdogTimer: Timer?

    private override init() {
        self.isEnabled = LCUtils.appGroupUserDefault.bool(forKey: Self.defaultsKey)
        self.autoOffMinutes = LCUtils.appGroupUserDefault.integer(forKey: Self.autoOffMinutesKey)
        LCUtils.appGroupUserDefault.removeObject(forKey: Self.windowKeepAliveIdsKey)
        super.init()
        registerLifecycleObserversIfNeeded()
    }

    private func registerLifecycleObserversIfNeeded() {
        guard !didRegisterObservers else { return }
        didRegisterObservers = true
        let nc = NotificationCenter.default
        nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDidEnterBackground()
            }
        }
        nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Custom: foreground return resets the timed auto-off.
                self?.autoOffDeadline = nil
                self?.isSuspendedByAutoOff = false
                self?.endSafetyBackgroundTask()
                self?.ensureActiveIfEnabled()
            }
        }
        nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let rawType = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let type = rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            Task { @MainActor in
                guard let self, self.effectiveEnabled else { return }
                if type == .began {
                    self.isActive = false
                } else if type == .ended {
                    self.startPlayback()
                }
            }
        }
        nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.effectiveEnabled else { return }
                self.player = nil
                self.isActive = false
                self.startPlayback()
            }
        }
        // Custom: unplugging headphones or losing a Bluetooth route can pause
        // the silent player; resume so the host stays resident in background.
        nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let rawReason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            Task { @MainActor in
                guard let self, self.effectiveEnabled else { return }
                if reason == .oldDeviceUnavailable || reason == .newDeviceAvailable || reason == .categoryChange {
                    self.startPlayback()
                }
            }
        }
    }

    // Custom: watchdog that restarts silent playback if anything stopped it
    // while keep-alive is enabled (route loss, session deactivation, etc.).
    private func ensureWatchdog() {
        guard watchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.effectiveEnabled else { return }
                // Custom: timed auto-off expiry suspends playback until the
                // host next returns to foreground.
                if let deadline = self.autoOffDeadline, Date.now >= deadline {
                    self.autoOffDeadline = nil
                    self.isSuspendedByAutoOff = true
                    self.player?.stop()
                    self.isActive = false
                    return
                }
                if !self.isSuspendedByAutoOff, self.player?.isPlaying != true {
                    self.startPlayback()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    func syncWithPreference() {
        let saved = LCUtils.appGroupUserDefault.bool(forKey: Self.defaultsKey)
        if saved != isEnabled {
            isEnabled = saved
        }
        if effectiveEnabled {
            startPlayback()
        } else {
            stopPlayback(deactivateSessionIfAllowed: false)
        }
    }

    func setEnabled(_ enabled: Bool) {
        LCUtils.appGroupUserDefault.set(enabled, forKey: Self.defaultsKey)
        isEnabled = enabled
        if enabled {
            isSuspendedByAutoOff = false
            autoOffDeadline = nil
            startPlayback()
        } else {
            autoOffDeadline = nil
            isSuspendedByAutoOff = false
            // Custom v12: a per-window request keeps playback alive even
            // when the global toggle goes off.
            if !effectiveEnabled {
                stopPlayback(deactivateSessionIfAllowed: true)
            }
        }
    }

    // Custom: 0 = never auto-off; otherwise minutes allowed in background.
    func setAutoOffMinutes(_ minutes: Int) {
        LCUtils.appGroupUserDefault.set(minutes, forKey: Self.autoOffMinutesKey)
        autoOffMinutes = minutes
        if minutes == 0 {
            autoOffDeadline = nil
            if isSuspendedByAutoOff {
                isSuspendedByAutoOff = false
                ensureActiveIfEnabled()
            }
        } else if UIApplication.shared.applicationState == .background, isEnabled, !isSuspendedByAutoOff {
            autoOffDeadline = Date.now.addingTimeInterval(TimeInterval(minutes * 60))
        }
    }

    func ensureActiveIfEnabled() {
        guard effectiveEnabled, !isSuspendedByAutoOff else { return }
        if player?.isPlaying != true {
            startPlayback()
        } else if !isActive {
            isActive = true
        }
    }

    private func handleDidEnterBackground() {
        guard effectiveEnabled else { return }
        beginSafetyBackgroundTask()
        ensureActiveIfEnabled()
        // Custom: start the timed auto-off countdown on background entry.
        if autoOffMinutes > 0, !isSuspendedByAutoOff {
            autoOffDeadline = Date.now.addingTimeInterval(TimeInterval(autoOffMinutes * 60))
            ensureWatchdog()
        }
    }

    private func beginSafetyBackgroundTask() {
        guard bgTaskID == .invalid else { return }
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "LiveContainerKeepAliveTransition") { [weak self] in
            Task { @MainActor in
                self?.endSafetyBackgroundTask()
            }
        }
    }

    private func endSafetyBackgroundTask() {
        guard bgTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTaskID)
        bgTaskID = .invalid
    }

    private static func makeSilentWavData() -> Data {
        let sampleRate: UInt32 = 8000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize: UInt32 = 36 + dataSize
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)

        var wav = Data()
        wav.reserveCapacity(44 + Int(dataSize))

        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var little = v.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }

        wav.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        wav.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        wav.append(Data(count: Int(dataSize)))
        return wav
    }

    private func startPlayback() {
        // Custom: timed auto-off suspension wins over resume paths.
        guard !isSuspendedByAutoOff else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            if player == nil {
                let p = try AVAudioPlayer(data: Self.makeSilentWavData(), fileTypeHint: AVFileType.wav.rawValue)
                p.numberOfLoops = -1
                p.volume = 0.0
                p.prepareToPlay()
                player = p
            }
            if player?.isPlaying != true {
                player?.play()
            }
            isActive = (player?.isPlaying == true)
        } catch {
            isActive = false
        }
        if effectiveEnabled {
            ensureWatchdog()
        }
    }

    private func stopPlayback(deactivateSessionIfAllowed: Bool) {
        stopWatchdog()
        player?.stop()
        player = nil
        isActive = false
        endSafetyBackgroundTask()
        if deactivateSessionIfAllowed && !LCOnDevicePairingController.shared.isRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }
}
