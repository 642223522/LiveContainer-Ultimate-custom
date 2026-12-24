//
//  HostPluginLoader.swift
//  LiveContainerSwiftUI
//
//  Discovery + loading for 缝合怪 V20 host plugins.
//
//  Scan locations, in precedence order:
//    1. <App>.app/Frameworks/*.framework   (embedded at build/sign time)
//    2. Documents/Plugins/*.lcplugin      (imported by the user)
//       Documents/Plugins/*.framework     (imported by the user)
//
//  Only bundles containing a valid manifest.json are considered —
//  arbitrary embedded frameworks are never dlopened just for being
//  there. On duplicate plugin ids the embedded copy wins and the
//  Documents copy is listed as a duplicate, not loaded.
//
//  Loading is dlopen(RTLD_NOW | RTLD_LOCAL) + NSClassFromString +
//  register(). Handles are kept for the life of the process and
//  never dlclosed: Swift/ObjC classes, categories and static
//  initialisers cannot be safely unloaded. Disabling therefore
//  means "hide modules now, do not load next launch".
//
//  Code signing reality (also stated in the manager UI): with a
//  distribution / p12 shared certificate the host has no
//  get-task-allow, library validation applies, and a plugin dropped
//  into Documents after install will generally refuse to dlopen.
//  Such plugins must be embedded into the app's Frameworks folder
//  and the whole app re-signed with the same certificate so host
//  and plugin are sealed together. Development-signed builds are
//  more permissive, which is why drop-in works there and not here.
//

import Darwin
import Foundation

/// Persisted set of plugin ids the user has disabled.
/// A disabled plugin is not dlopened at launch.
public final class LCHostPluginDisableStore {
    public static let shared = LCHostPluginDisableStore()

    private static let defaultsKey = "LCHostPluginLoader.disabledPluginIDs.v1"
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var cached: Set<String>

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        cached = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    public var disabledPluginIDs: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return cached
    }

    public func isDisabled(pluginID: String) -> Bool {
        disabledPluginIDs.contains(pluginID)
    }

    public func setDisabled(_ disabled: Bool, pluginID: String) {
        lock.lock()
        if disabled { cached.insert(pluginID) } else { cached.remove(pluginID) }
        let snapshot = Array(cached).sorted()
        lock.unlock()
        defaults.set(snapshot, forKey: Self.defaultsKey)
    }

    /// Replace the whole disable list (backup restore). Ids that
    /// are not installed are kept: the list is also how a plugin
    /// restored later, or re-imported, stays off until the user
    /// turns it on.
    public func replaceDisabledPluginIDs(_ pluginIDs: Set<String>) {
        lock.lock()
        cached = pluginIDs
        let snapshot = Array(cached).sorted()
        lock.unlock()
        defaults.set(snapshot, forKey: Self.defaultsKey)
    }
}

public enum LCHostPluginLocation: String, Equatable {
    case embeddedFrameworks
    case documentsPlugins

    public var displayName: String {
        switch self {
        case .embeddedFrameworks: return "App 内嵌 (Frameworks)"
        case .documentsPlugins: return "Documents/Plugins"
        }
    }
}

public enum LCHostPluginState: Equatable {
    /// Discovered, compatible, enabled, not yet dlopened.
    case ready
    /// dlopened and register() completed in this process.
    case loaded
    /// On the persisted disable list; will not load at launch.
    /// `loadedInProcess` is true when it was disabled after having
    /// already loaded — its code is still resident until relaunch.
    case disabled(loadedInProcess: Bool)
    /// apiVersion / minHostVersion gate refused it. Never dlopened.
    case incompatible(reason: String)
    /// Manifest unreadable/invalid, executable missing, dlopen or
    /// entry-class resolution failed. Message is user-facing.
    case failed(message: String)
    /// Another bundle with the same plugin id took precedence.
    case duplicate(ofBundlePath: String)

    public var displayText: String {
        switch self {
        case .ready: return "待加载"
        case .loaded: return "已加载"
        case .disabled(let loaded):
            return loaded ? "已禁用（重启后彻底停用）" : "已禁用"
        case .incompatible(let reason): return "不兼容：\(reason)"
        case .failed(let message): return "加载失败：\(message)"
        case .duplicate: return "重复 id，已被内嵌版本覆盖"
        }
    }

    public var isLoadedInProcess: Bool {
        switch self {
        case .loaded: return true
        case .disabled(let loaded): return loaded
        default: return false
        }
    }
}

/// One discovered plugin bundle.
public struct LCHostPluginRecord: Identifiable, Equatable {
    /// Bundle path — unique even when plugin ids collide.
    public var id: String { bundleURL.path }
    public var manifest: LCHostPluginManifest
    public var bundleURL: URL
    public var executableURL: URL
    public var location: LCHostPluginLocation
    public var state: LCHostPluginState

    public var pluginID: String { manifest.id }
    public var isEnabled: Bool {
        if case .disabled = state { return false }
        return true
    }
}

public enum LCHostPluginImportError: LocalizedError {
    case unsupportedItem(String)
    case missingManifest(String)
    case alreadyInstalled(String)
    case invalidPackage(String)
    case copyFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedItem(let name):
            return "不支持导入「\(name)」：请导入 .lcplugin / .framework 文件夹，或装着插件包的 .zip（内含 manifest.json 与可执行文件）；单个 .dylib 不支持"
        case .missingManifest(let name):
            return "「\(name)」里没有 manifest.json，不是宿主插件"
        case .alreadyInstalled(let id):
            return "插件 \(id) 已存在，先删除旧的再导入（商店里可用「更新」替换）"
        case .invalidPackage(let message):
            return "插件包无效：\(message)"
        case .copyFailed(let message):
            return "复制失败：\(message)"
        }
    }
}

public final class LCHostPluginLoader: ObservableObject {
    public static let shared = LCHostPluginLoader()

    @Published public private(set) var records: [LCHostPluginRecord] = []
    @Published public private(set) var lastScanDate: Date?

    private let registry: LCHostModuleRegistry
    private let disableStore: LCHostPluginDisableStore
    private let fileManager: FileManager

    /// dlopen handles by plugin id. Intentionally never dlclosed.
    private var handles: [String: UnsafeMutableRawPointer] = [:]
    /// Entry instances are retained: a plugin may keep state on its
    /// entry object for the life of the process.
    private var entryInstances: [String: NSObject] = [:]
    private var loadedPluginIDs: Set<String> = []

    public init(registry: LCHostModuleRegistry = .shared,
                disableStore: LCHostPluginDisableStore = .shared,
                fileManager: FileManager = .default) {
        self.registry = registry
        self.disableStore = disableStore
        self.fileManager = fileManager
    }

    // MARK: - Locations

    /// Documents/Plugins, created on demand.
    public var documentsPluginsURL: URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
        let url = documents.appendingPathComponent("Plugins", isDirectory: true)
        if !fileManager.fileExists(atPath: url.path) {
            try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return url
    }

    /// Persisted disabled plugin ids (backup export reads this).
    public var disabledPluginIDs: Set<String> {
        disableStore.disabledPluginIDs
    }

    public var embeddedFrameworksURL: URL? {
        Bundle.main.privateFrameworksURL
    }

    private var hostVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    // MARK: - Discovery

    /// Rescan both locations. Pure discovery: parses manifests and
    /// applies the compatibility gate, loads no code. Safe to call
    /// from the manager UI's refresh button.
    @discardableResult
    public func scan() -> [LCHostPluginRecord] {
        var found: [LCHostPluginRecord] = []
        var seenPluginIDs: [String: String] = [:] // plugin id -> winning bundle path

        // Embedded first so it wins duplicate ids.
        let locations: [(URL?, LCHostPluginLocation)] = [
            (embeddedFrameworksURL, .embeddedFrameworks),
            (documentsPluginsURL, .documentsPlugins),
        ]

        for (directory, location) in locations {
            guard let directory = directory,
                  let entries = try? fileManager.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]) else { continue }

            for bundleURL in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let ext = bundleURL.pathExtension.lowercased()
                guard ext == "lcplugin" || ext == "framework" else { continue }
                guard var record = makeRecord(bundleURL: bundleURL, location: location) else {
                    // No manifest.json: not a host plugin (e.g. a
                    // normal embedded framework). Skip silently.
                    continue
                }
                if let winner = seenPluginIDs[record.pluginID] {
                    record.state = .duplicate(ofBundlePath: winner)
                } else {
                    seenPluginIDs[record.pluginID] = record.bundleURL.path
                }
                found.append(record)
            }
        }

        found.sort {
            ($0.manifest.name.lowercased(), $0.bundleURL.path)
                < ($1.manifest.name.lowercased(), $1.bundleURL.path)
        }
        records = found
        lastScanDate = Date()
        return found
    }

    private func makeRecord(bundleURL: URL, location: LCHostPluginLocation) -> LCHostPluginRecord? {
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        guard fileManager.fileExists(atPath: manifestURL.path) else { return nil }

        let manifest: LCHostPluginManifest
        do {
            manifest = try LCHostPluginManifest.load(fromManifestURL: manifestURL)
        } catch {
            // Surface a broken manifest instead of hiding the bundle:
            // the user imported something and deserves to know why
            // it does nothing. Placeholder manifest carries the name.
            let placeholder = LCHostPluginManifest(
                id: "invalid.\(bundleURL.deletingPathExtension().lastPathComponent)",
                name: bundleURL.lastPathComponent,
                version: "-", apiVersion: 0, entryClass: "-")
            return LCHostPluginRecord(
                manifest: placeholder, bundleURL: bundleURL,
                executableURL: bundleURL, location: location,
                state: .failed(message: "manifest.json 无效：\(error.localizedDescription)"))
        }

        let executableName = manifest.executable
            ?? bundleURL.deletingPathExtension().lastPathComponent
        let executableURL = bundleURL.appendingPathComponent(executableName)

        let state: LCHostPluginState
        if let reason = manifest.incompatibilityReason(hostVersion: hostVersion) {
            state = .incompatible(reason: reason)
        } else if !fileManager.fileExists(atPath: executableURL.path) {
            state = .failed(message: "找不到可执行文件 \(executableName)")
        } else if disableStore.isDisabled(pluginID: manifest.id) {
            state = .disabled(loadedInProcess: loadedPluginIDs.contains(manifest.id))
        } else if loadedPluginIDs.contains(manifest.id) {
            state = .loaded
        } else {
            state = .ready
        }

        return LCHostPluginRecord(manifest: manifest, bundleURL: bundleURL,
                                  executableURL: executableURL,
                                  location: location, state: state)
    }

    // MARK: - Loading

    /// Scan, then dlopen every enabled, compatible plugin.
    /// Call once at launch (main thread) after built-in modules are
    /// registered, so plugins see the full registry in register().
    public func loadEnabledPlugins() {
        for record in scan() where record.state == .ready {
            load(record)
        }
    }

    /// dlopen one record and call its entry's register().
    /// No-op (returns false) unless the record is .ready.
    @discardableResult
    public func load(_ record: LCHostPluginRecord) -> Bool {
        guard record.state == .ready else { return false }
        // Re-check the gate at load time; state may be stale.
        if let reason = record.manifest.incompatibilityReason(hostVersion: hostVersion) {
            updateState(.incompatible(reason: reason), forBundlePath: record.bundleURL.path)
            return false
        }
        guard !loadedPluginIDs.contains(record.pluginID) else {
            updateState(.loaded, forBundlePath: record.bundleURL.path)
            return true
        }

        let path = record.executableURL.path
        guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let message = dlerror().map { String(cString: $0) } ?? "dlopen 失败"
            updateState(.failed(message: Self.friendlyDlopenMessage(message)),
                        forBundlePath: record.bundleURL.path)
            return false
        }
        handles[record.pluginID] = handle

        guard let entryClass = NSClassFromString(record.manifest.entryClass) as? NSObject.Type else {
            updateState(.failed(message: "找不到入口类 \(record.manifest.entryClass)（entryClass 需是 @objc 运行时类名）"),
                        forBundlePath: record.bundleURL.path)
            return false
        }
        let entry = entryClass.init()
        entryInstances[record.pluginID] = entry

        if let plugin = entry as? LCHostPluginEntry {
            plugin.register()
        } else if entry.responds(to: Selector("register")) {
            // Built against its own copy of the protocol declaration:
            // same ObjC name/selector, different protocol object.
            _ = entry.perform(Selector("register"))
        } else {
            updateState(.failed(message: "入口类 \(record.manifest.entryClass) 没有实现 register()"),
                        forBundlePath: record.bundleURL.path)
            return false
        }

        loadedPluginIDs.insert(record.pluginID)
        updateState(.loaded, forBundlePath: record.bundleURL.path)
        return true
    }

    private static func friendlyDlopenMessage(_ raw: String) -> String {
        // The common distribution-cert failure. Say what to do, not
        // just what dyld said; keep the raw text for diagnosis.
        if raw.contains("library validation") || raw.contains("code signature")
            || raw.contains("not valid for use in process") {
            return "代码签名校验未通过：发行/p12 证书签名的宿主不能直接加载 Documents 里的插件，需把插件内嵌进 App 的 Frameworks 并用同一证书整体重签。（\(raw)）"
        }
        return raw
    }

    private func updateState(_ state: LCHostPluginState, forBundlePath path: String) {
        if let index = records.firstIndex(where: { $0.bundleURL.path == path }) {
            records[index].state = state
        }
    }

    // MARK: - Enable / disable

    /// Toggle a plugin. Disabling persists, hides its modules at
    /// once, and prevents loading next launch (already-loaded code
    /// stays resident). Enabling clears the persisted flag and loads
    /// immediately — the manager UI confirms with the user first,
    /// because this runs third-party code in-process.
    public func setEnabled(_ enabled: Bool, for record: LCHostPluginRecord) {
        disableStore.setDisabled(!enabled, pluginID: record.pluginID)
        if enabled {
            scan()
            if let fresh = records.first(where: { $0.bundleURL.path == record.bundleURL.path }),
               fresh.state == .ready {
                load(fresh)
            }
        } else {
            registry.unregisterModules(fromPlugin: record.pluginID)
            updateState(.disabled(loadedInProcess: loadedPluginIDs.contains(record.pluginID)),
                        forBundlePath: record.bundleURL.path)
        }
    }

    // MARK: - Import / update / delete

    /// Import a user-picked .lcplugin / .framework directory, or a
    /// .zip containing one (see `stagedBundle`), into
    /// Documents/Plugins. Imported plugins start DISABLED:
    /// importing a file must never silently run its code; the user
    /// enables it explicitly in the manager (with the no-sandbox
    /// warning). Store installs land here too, after the store has
    /// verified the download's SHA256.
    @discardableResult
    public func importPlugin(from sourceURL: URL) throws -> LCHostPluginRecord {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }
        let staged = try stagedBundle(from: sourceURL)
        defer { staged.cleanup() }
        return try installBundle(at: staged.bundleURL,
                                 destinationName: staged.destinationName,
                                 manifest: staged.manifest)
    }

    /// Replace an installed Documents plugin with a newer package
    /// (store 更新）. The new package is fully staged and validated
    /// — including that its manifest id matches — before the old
    /// bundle is touched. The updated plugin ends up DISABLED even
    /// if the old one was enabled: new code gets the same explicit
    /// enable confirmation as a fresh import. A plugin whose code
    /// is loaded in this process cannot be updated in place;
    /// disable it and relaunch first, same as delete.
    @discardableResult
    public func updatePlugin(_ record: LCHostPluginRecord,
                             from sourceURL: URL) throws -> LCHostPluginRecord {
        guard record.location == .documentsPlugins else {
            throw LCHostPluginImportError.invalidPackage(
                "内嵌插件随 App 签名，不能在此更新")
        }
        guard !record.state.isLoadedInProcess else {
            throw LCHostPluginImportError.invalidPackage(
                "插件已在本进程加载：先禁用并重启缝合怪，再更新")
        }
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessing { sourceURL.stopAccessingSecurityScopedResource() } }
        let staged = try stagedBundle(from: sourceURL)
        defer { staged.cleanup() }
        guard staged.manifest.id == record.pluginID else {
            throw LCHostPluginImportError.invalidPackage(
                "更新包 id 是 \(staged.manifest.id)，与已安装的 \(record.pluginID) 不一致")
        }
        try fileManager.removeItem(at: record.bundleURL)
        registry.unregisterModules(fromPlugin: record.pluginID)
        return try installBundle(at: staged.bundleURL,
                                 destinationName: staged.destinationName,
                                 manifest: staged.manifest)
    }

    /// A validated plugin bundle ready to copy into place. For a
    /// directory import the bundle is the picked folder itself; for
    /// a .zip it is a bundle inside a staging directory that
    /// `cleanup` removes after the copy.
    private struct StagedBundle {
        var bundleURL: URL
        var destinationName: String
        var manifest: LCHostPluginManifest
        var cleanup: () -> Void
    }

    private func stagedBundle(from sourceURL: URL) throws -> StagedBundle {
        let ext = sourceURL.pathExtension.lowercased()
        switch ext {
        case "lcplugin", "framework":
            let manifest = try validatedManifest(inBundleAt: sourceURL)
            return StagedBundle(bundleURL: sourceURL,
                                destinationName: sourceURL.lastPathComponent,
                                manifest: manifest, cleanup: {})
        case "zip":
            return try stagedBundleFromZip(sourceURL)
        default:
            throw LCHostPluginImportError.unsupportedItem(sourceURL.lastPathComponent)
        }
    }

    /// Zip layouts accepted, in precedence order:
    ///   1. manifest.json at the zip root (bundle contents zipped
    ///      directly) — installed as "<zip 名>.lcplugin".
    ///   2. One .lcplugin / .framework directory (optionally inside
    ///      a single wrapper folder) containing manifest.json.
    /// Anything else — no manifest, or several plugin bundles in
    /// one zip — is rejected instead of guessed at.
    private func stagedBundleFromZip(_ zipURL: URL) throws -> StagedBundle {
        let staging = fileManager.temporaryDirectory
            .appendingPathComponent("LCHostPluginImport-\(UUID().uuidString)",
                                    isDirectory: true)
        let cleanup: () -> Void = { [fileManager] in try? fileManager.removeItem(at: staging) }
        do {
            let extracted = staging.appendingPathComponent("extracted", isDirectory: true)
            try LCHostPluginZip.extract(zipAt: zipURL, to: extracted,
                                        fileManager: fileManager)

            // Layout 1: bundle contents at the root.
            if fileManager.fileExists(
                atPath: extracted.appendingPathComponent("manifest.json").path) {
                let bundleName = Self.bundleName(forZipNamed: zipURL.lastPathComponent)
                let bundleURL = staging.appendingPathComponent(bundleName, isDirectory: true)
                try fileManager.moveItem(at: extracted, to: bundleURL)
                let manifest = try validatedManifest(inBundleAt: bundleURL)
                return StagedBundle(bundleURL: bundleURL,
                                    destinationName: bundleName,
                                    manifest: manifest, cleanup: cleanup)
            }

            // Layout 2: a bundle directory at depth 1, or inside a
            // single wrapper folder at depth 2.
            var candidates: [URL] = []
            let topLevel = (try? fileManager.contentsOfDirectory(
                at: extracted, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])) ?? []
            for item in topLevel where isDirectory(item) {
                if hasManifest(item) { candidates.append(item) }
                let children = (try? fileManager.contentsOfDirectory(
                    at: item, includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles])) ?? []
                for child in children where isDirectory(child) && hasManifest(child) {
                    candidates.append(child)
                }
            }
            guard candidates.count == 1, let bundleURL = candidates.first else {
                if candidates.isEmpty {
                    throw LCHostPluginImportError.missingManifest(zipURL.lastPathComponent)
                }
                throw LCHostPluginImportError.invalidPackage(
                    "zip 里有 \(candidates.count) 个插件包，一次只能导入一个")
            }
            let manifest = try validatedManifest(inBundleAt: bundleURL)
            let ext = bundleURL.pathExtension.lowercased()
            let destinationName = (ext == "lcplugin" || ext == "framework")
                ? bundleURL.lastPathComponent
                : bundleURL.lastPathComponent + ".lcplugin"
            return StagedBundle(bundleURL: bundleURL,
                                destinationName: destinationName,
                                manifest: manifest, cleanup: cleanup)
        } catch {
            cleanup()
            throw error
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    private func hasManifest(_ bundleURL: URL) -> Bool {
        fileManager.fileExists(
            atPath: bundleURL.appendingPathComponent("manifest.json").path)
    }

    /// Parse + validate the manifest and check the executable is
    /// actually in the bundle, before anything is copied into
    /// Documents/Plugins.
    private func validatedManifest(inBundleAt bundleURL: URL) throws -> LCHostPluginManifest {
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        guard fileManager.fileExists(atPath: manifestURL.path) else {
            throw LCHostPluginImportError.missingManifest(bundleURL.lastPathComponent)
        }
        let manifest = try LCHostPluginManifest.load(fromManifestURL: manifestURL)
        let executableName = manifest.executable
            ?? bundleURL.deletingPathExtension().lastPathComponent
        guard fileManager.fileExists(
            atPath: bundleURL.appendingPathComponent(executableName).path) else {
            throw LCHostPluginImportError.invalidPackage(
                "找不到可执行文件 \(executableName)")
        }
        return manifest
    }

    /// "MyPlugin.zip" / "MyPlugin.lcplugin.zip" -> "MyPlugin.lcplugin".
    private static func bundleName(forZipNamed zipName: String) -> String {
        var base = (zipName as NSString).deletingPathExtension
        for suffix in [".lcplugin", ".framework"] where base.lowercased().hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
        }
        base = base.replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespaces)
        if base.isEmpty { base = "Plugin" }
        return base + ".lcplugin"
    }

    private func installBundle(at bundleURL: URL, destinationName: String,
                               manifest: LCHostPluginManifest) throws -> LCHostPluginRecord {
        scan()
        if records.contains(where: { $0.pluginID == manifest.id }) {
            throw LCHostPluginImportError.alreadyInstalled(manifest.id)
        }
        let destination = documentsPluginsURL.appendingPathComponent(destinationName)
        do {
            if fileManager.fileExists(atPath: destination.path) {
                throw LCHostPluginImportError.alreadyInstalled(manifest.id)
            }
            try fileManager.copyItem(at: bundleURL, to: destination)
        } catch let error as LCHostPluginImportError {
            throw error
        } catch {
            try? fileManager.removeItem(at: destination)
            throw LCHostPluginImportError.copyFailed(error.localizedDescription)
        }

        disableStore.setDisabled(true, pluginID: manifest.id)
        scan()
        guard let record = records.first(where: { $0.bundleURL.path == destination.path }) else {
            throw LCHostPluginImportError.copyFailed("导入后扫描不到插件")
        }
        return record
    }

    // MARK: - Backup restore

    /// Apply a restored disable state (see HostPluginSettings.swift
    /// backup). Newly disabled plugins lose their modules at once;
    /// newly enabled ones are NOT dlopened here — restoring a
    /// backup file must not silently run code, so they load on the
    /// next launch (or when the user toggles them in the manager).
    public func applyRestoredDisabledState(disabledPluginIDs: Set<String>,
                                           disabledModuleIDs: Set<String>) {
        disableStore.replaceDisabledPluginIDs(disabledPluginIDs)
        registry.replaceDisabledModuleIDs(disabledModuleIDs)
        for pluginID in disabledPluginIDs {
            registry.unregisterModules(fromPlugin: pluginID)
        }
        scan()
    }

    /// Delete a Documents plugin. Embedded plugins cannot be
    /// deleted (they are part of the signed app bundle), and a
    /// plugin whose code is loaded in this process must be disabled
    /// and the app relaunched first — deleting files under resident
    /// code invites confusing half-states.
    public func deletePlugin(_ record: LCHostPluginRecord) throws {
        guard record.location == .documentsPlugins else {
            throw LCHostPluginImportError.copyFailed("内嵌插件随 App 签名，不能在此删除")
        }
        guard !record.state.isLoadedInProcess else {
            throw LCHostPluginImportError.copyFailed("插件已在本进程加载：先禁用并重启缝合怪，再删除")
        }
        try fileManager.removeItem(at: record.bundleURL)
        disableStore.setDisabled(false, pluginID: record.pluginID)
        registry.unregisterModules(fromPlugin: record.pluginID)
        scan()
    }
}
