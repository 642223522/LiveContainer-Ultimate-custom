//
//  HostPluginSettings.swift
//  LiveContainerSwiftUI
//
//  Host-level settings that sit next to the plugin manager,
//  Gnoix-style: 备份与恢复 (plugin list + disabled state as JSON),
//  存储与缓存 (plugin storage usage, cache clearing), and the
//  外观主题 / 桌面图标 / 底部导航 rows.
//
//  Honesty notes, because these rows are easy to oversell:
//  - Backup contains the plugin LIST and enable/disable state,
//    sources, and host settings — not plugin binaries. Restoring
//    on a fresh install tells you which plugins are missing; it
//    does not re-download them, and it never dlopens anything.
//  - 主题 / 底部导航 rows persist to the UserDefaults keys below.
//    They take effect where the host root view / tab bar reads
//    those keys (preferredColorScheme, tint, tab labels, default
//    tab) — that wiring is host integration, listed in README.md.
//    The settings UI itself does not pretend otherwise.
//  - 桌面图标 is real where iOS allows it: it drives
//    UIApplication.setAlternateIconName, which only works for
//    icon names declared under CFBundleAlternateIcons in the
//    app's Info.plist. No declared alternates = the row says so
//    and stays disabled; there is no way around that from here.
//

import Foundation
import SwiftUI
import UIKit

// MARK: - UserDefaults keys

/// Single source of truth for the host-setting keys the settings
/// sections write and the host root view / tab bar read.
public enum LCHostSettingsKeys {
    public static let themeMode = "LCHostSettings.themeMode.v1"
    public static let accentColor = "LCHostSettings.accentColor.v1"
    public static let showTabLabels = "LCHostSettings.showTabLabels.v1"
    public static let tabBarStyle = "LCHostSettings.tabBarStyle.v1"
    public static let defaultTabID = "LCHostSettings.defaultTabID.v1"
    public static let rememberLastTab = "LCHostSettings.rememberLastTab.v1"
    /// Written by the host tab bar when rememberLastTab is on.
    public static let lastTabID = "LCHostSettings.lastTabID.v1"
}

public enum LCHostThemeMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    /// For the host root view: `.preferredColorScheme(mode.colorScheme)`.
    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    public static func current(defaults: UserDefaults = .standard) -> LCHostThemeMode {
        LCHostThemeMode(rawValue: defaults.string(forKey: LCHostSettingsKeys.themeMode) ?? "")
            ?? .system
    }
}

public enum LCHostAccentColor: String, CaseIterable, Identifiable {
    case blue
    case green
    case orange
    case purple
    case pink
    case red
    case teal

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .blue: return "蓝色"
        case .green: return "绿色"
        case .orange: return "橙色"
        case .purple: return "紫色"
        case .pink: return "粉色"
        case .red: return "红色"
        case .teal: return "青色"
        }
    }

    /// For the host root view: `.accentColor(accent.color)`
    /// (iOS 15-safe spelling of tint).
    public var color: Color {
        switch self {
        case .blue: return .blue
        case .green: return .green
        case .orange: return .orange
        case .purple: return .purple
        case .pink: return .pink
        case .red: return .red
        case .teal: return .teal
        }
    }

    public static func current(defaults: UserDefaults = .standard) -> LCHostAccentColor {
        LCHostAccentColor(rawValue: defaults.string(forKey: LCHostSettingsKeys.accentColor) ?? "")
            ?? .blue
    }
}

public enum LCHostTabBarStyle: String, CaseIterable, Identifiable {
    case standard
    case compact

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .standard: return "标准"
        case .compact: return "紧凑"
        }
    }
}

/// Tabs the 默认启动标签 row can point at. Ids match the module
/// registry ordering convention (容器 10 / 证书签名 20 / 插件 30 /
/// LC设置 90); the host tab bar maps them to its selection.
public enum LCHostDefaultTab: String, CaseIterable, Identifiable {
    case container = "com.livecontainer.builtin.container"
    case certSign = "com.livecontainer.builtin.cert-sign"
    case plugins = "com.livecontainer.builtin.plugins"
    case settings = "com.livecontainer.builtin.settings"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .container: return "容器"
        case .certSign: return "证书签名"
        case .plugins: return "插件"
        case .settings: return "LC设置"
        }
    }
}

// MARK: - Alternate app icon

public enum LCHostAlternateIcon {
    /// Whether this build can switch icons at all.
    public static var isSupported: Bool {
        UIApplication.shared.supportsAlternateIcons
    }

    /// Current alternate icon name, nil = primary icon.
    public static var currentName: String? {
        UIApplication.shared.alternateIconName
    }

    /// Alternate icon names declared in Info.plist
    /// (CFBundleIcons → CFBundleAlternateIcons). iOS only lets
    /// the app switch to one of these; an undeclared name fails.
    public static var declaredNames: [String] {
        guard let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons")
                as? [String: Any],
              let alternates = icons["CFBundleAlternateIcons"] as? [String: Any]
        else { return [] }
        return alternates.keys.sorted()
    }

    /// Switch icon (nil restores the primary). iOS shows its own
    /// confirmation alert on success; that is system behaviour and
    /// cannot be suppressed. Completion on the main queue.
    public static func setIcon(named name: String?,
                               completion: @escaping (Error?) -> Void) {
        UIApplication.shared.setAlternateIconName(name) { error in
            DispatchQueue.main.async { completion(error) }
        }
    }
}

// MARK: - Backup / restore

/// Exportable snapshot: plugin list + disabled state, module
/// disabled state, plugin sources, and host settings. Deliberately
/// no binaries and no credentials of any kind.
public struct LCHostPluginBackup: Codable, Equatable {
    public var formatVersion: Int
    public var exportedAt: Date
    public var hostAPIversion: Int
    public var plugins: [PluginState]
    /// Authoritative disable list, including ids not installed.
    public var disabledPluginIDs: [String]
    public var disabledModuleIDs: [String]
    /// Plugin source index URLs.
    public var sourceURLs: [String]
    public var hostSettings: HostSettings

    public struct PluginState: Codable, Equatable {
        public var id: String
        public var name: String
        public var version: String
        /// "embeddedFrameworks" / "documentsPlugins".
        public var location: String
        public var isEnabled: Bool
    }

    public struct HostSettings: Codable, Equatable {
        public var themeMode: String?
        public var accentColor: String?
        public var showTabLabels: Bool?
        public var tabBarStyle: String?
        public var defaultTabID: String?
        public var rememberLastTab: Bool?
        /// Alternate icon name at export time (nil = primary).
        /// Restoring attempts the switch only if this build
        /// declares that icon; failure is reported, not hidden.
        public var alternateIconName: String?
    }

    public static let currentFormatVersion = 1
}

public enum LCHostPluginBackupError: LocalizedError {
    case unsupportedFormatVersion(Int)
    case invalidFile(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormatVersion(let version):
            return "备份格式版本 \(version) 高于当前支持的 \(LCHostPluginBackup.currentFormatVersion)，请升级缝合怪后再恢复"
        case .invalidFile(let detail):
            return "备份文件无效：\(detail)"
        }
    }
}

public struct LCHostPluginBackupRestoreSummary {
    /// Plugins named in the backup that are not installed here.
    /// Their disabled state is still recorded, so importing them
    /// later does not silently enable them.
    public var missingPluginIDs: [String] = []
    public var restoredSourceCount: Int = 0
    public var skippedSourceCount: Int = 0
    /// nil = backup had no icon to restore / already current.
    public var iconRestored: Bool?

    public var displayText: String {
        var lines = ["备份已恢复：插件启停状态、插件源与宿主设置已应用。",
                     "新启用的插件将在下次启动时加载（恢复过程不直接运行插件代码）。"]
        if !missingPluginIDs.isEmpty {
            lines.append("备份里有 \(missingPluginIDs.count) 个插件当前未安装（\(missingPluginIDs.joined(separator: "、"))），其禁用状态已记录，装回后不会自动启用。")
        }
        if skippedSourceCount > 0 {
            lines.append("\(skippedSourceCount) 个插件源地址不是 HTTPS，已跳过。")
        }
        if iconRestored == false {
            lines.append("桌面图标未能恢复（当前构建未声明该图标），其余设置不受影响。")
        }
        return lines.joined(separator: "\n")
    }
}

public enum LCHostPluginBackupService {
    public static func makeBackup(loader: LCHostPluginLoader = .shared,
                                  registry: LCHostModuleRegistry = .shared,
                                  store: LCHostPluginStore = .shared,
                                  defaults: UserDefaults = .standard) -> LCHostPluginBackup {
        loader.scan()
        let plugins = loader.records.map { record in
            LCHostPluginBackup.PluginState(
                id: record.pluginID,
                name: record.manifest.name,
                version: record.manifest.version,
                location: record.location.rawValue,
                isEnabled: record.isEnabled)
        }
        return LCHostPluginBackup(
            formatVersion: LCHostPluginBackup.currentFormatVersion,
            exportedAt: Date(),
            hostAPIversion: LCHostPluginAPI.currentVersion,
            plugins: plugins,
            disabledPluginIDs: loader.disabledPluginIDs.sorted(),
            disabledModuleIDs: registry.disabledModuleIDs.sorted(),
            sourceURLs: store.sources.map { $0.url.absoluteString },
            hostSettings: .init(
                themeMode: defaults.string(forKey: LCHostSettingsKeys.themeMode),
                accentColor: defaults.string(forKey: LCHostSettingsKeys.accentColor),
                showTabLabels: defaults.object(forKey: LCHostSettingsKeys.showTabLabels) as? Bool,
                tabBarStyle: defaults.string(forKey: LCHostSettingsKeys.tabBarStyle),
                defaultTabID: defaults.string(forKey: LCHostSettingsKeys.defaultTabID),
                rememberLastTab: defaults.object(forKey: LCHostSettingsKeys.rememberLastTab) as? Bool,
                alternateIconName: LCHostAlternateIcon.currentName))
    }

    public static func encode(_ backup: LCHostPluginBackup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(backup)
    }

    public static func decode(_ data: Data) throws -> LCHostPluginBackup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup: LCHostPluginBackup
        do {
            backup = try decoder.decode(LCHostPluginBackup.self, from: data)
        } catch {
            throw LCHostPluginBackupError.invalidFile(error.localizedDescription)
        }
        guard backup.formatVersion <= LCHostPluginBackup.currentFormatVersion else {
            throw LCHostPluginBackupError.unsupportedFormatVersion(backup.formatVersion)
        }
        return backup
    }

    /// Apply a backup. Completion on the main queue (icon switch
    /// is async); everything else is applied synchronously first.
    public static func restore(_ backup: LCHostPluginBackup,
                               loader: LCHostPluginLoader = .shared,
                               registry: LCHostModuleRegistry = .shared,
                               store: LCHostPluginStore = .shared,
                               defaults: UserDefaults = .standard,
                               completion: @escaping (LCHostPluginBackupRestoreSummary) -> Void) {
        var summary = LCHostPluginBackupRestoreSummary()

        // Host settings.
        let settings = backup.hostSettings
        if let value = settings.themeMode {
            defaults.set(value, forKey: LCHostSettingsKeys.themeMode)
        }
        if let value = settings.accentColor {
            defaults.set(value, forKey: LCHostSettingsKeys.accentColor)
        }
        if let value = settings.showTabLabels {
            defaults.set(value, forKey: LCHostSettingsKeys.showTabLabels)
        }
        if let value = settings.tabBarStyle {
            defaults.set(value, forKey: LCHostSettingsKeys.tabBarStyle)
        }
        if let value = settings.defaultTabID {
            defaults.set(value, forKey: LCHostSettingsKeys.defaultTabID)
        }
        if let value = settings.rememberLastTab {
            defaults.set(value, forKey: LCHostSettingsKeys.rememberLastTab)
        }

        // Sources (HTTPS only; skipped ones are counted, not
        // silently dropped).
        summary.restoredSourceCount = store.replaceSources(urlStrings: backup.sourceURLs)
        summary.skippedSourceCount = backup.sourceURLs.count - summary.restoredSourceCount

        // Plugin + module disabled state. The exported disable
        // list is authoritative; plugin rows with isEnabled=false
        // are unioned in so a hand-edited backup still behaves.
        var disabledPluginIDs = Set(backup.disabledPluginIDs)
        for plugin in backup.plugins where !plugin.isEnabled {
            disabledPluginIDs.insert(plugin.id)
        }
        loader.applyRestoredDisabledState(
            disabledPluginIDs: disabledPluginIDs,
            disabledModuleIDs: Set(backup.disabledModuleIDs))
        let installedIDs = Set(loader.records.map { $0.pluginID })
        summary.missingPluginIDs = backup.plugins
            .map { $0.id }
            .filter { !installedIDs.contains($0) }

        // Alternate icon, only if this build declares it.
        let wantedIcon = settings.alternateIconName
        if wantedIcon == LCHostAlternateIcon.currentName {
            summary.iconRestored = nil
            completion(summary)
        } else if wantedIcon == nil || LCHostAlternateIcon.declaredNames.contains(wantedIcon!) {
            LCHostAlternateIcon.setIcon(named: wantedIcon) { error in
                summary.iconRestored = (error == nil)
                completion(summary)
            }
        } else {
            summary.iconRestored = false
            completion(summary)
        }
    }
}

// MARK: - Storage / cache

public struct LCHostPluginStorageInfo: Equatable {
    /// Documents/Plugins — user-imported / store-installed bundles.
    public var documentsPluginsBytes: Int64 = 0
    /// Embedded plugin bundles inside the app (not deletable here).
    public var embeddedPluginsBytes: Int64 = 0
    /// Caches/HostPlugins — source indexes + download staging.
    public var cacheBytes: Int64 = 0
    public var perPlugin: [PluginUsage] = []

    public struct PluginUsage: Identifiable, Equatable {
        public var id: String
        public var name: String
        public var location: LCHostPluginLocation
        public var bytes: Int64
    }

    public var totalBytes: Int64 {
        documentsPluginsBytes + embeddedPluginsBytes + cacheBytes
    }
}

public enum LCHostPluginStorage {
    /// Walk the plugin directories and sum file sizes. Call off
    /// the main queue for large bundles; the settings view does.
    public static func measure(loader: LCHostPluginLoader = .shared,
                               fileManager: FileManager = .default) -> LCHostPluginStorageInfo {
        var info = LCHostPluginStorageInfo()
        info.documentsPluginsBytes = directorySize(
            at: loader.documentsPluginsURL, fileManager: fileManager)
        info.cacheBytes = directorySize(
            at: LCHostPluginCache.directory, fileManager: fileManager)
        for record in loader.records {
            let bytes = directorySize(at: record.bundleURL, fileManager: fileManager)
            if record.location == .embeddedFrameworks {
                info.embeddedPluginsBytes += bytes
            }
            info.perPlugin.append(.init(id: record.id,
                                        name: record.manifest.name,
                                        location: record.location,
                                        bytes: bytes))
        }
        info.perPlugin.sort { $0.bytes > $1.bytes }
        return info
    }

    /// Delete the plugin cache (source index cache + download
    /// staging). Installed plugins and their state are untouched.
    /// Returns bytes freed. Source listings already in memory stay
    /// until the next refresh; offline they will need a re-fetch.
    @discardableResult
    public static func clearCache(fileManager: FileManager = .default) throws -> Int64 {
        let freed = directorySize(at: LCHostPluginCache.directory,
                                  fileManager: fileManager)
        if fileManager.fileExists(atPath: LCHostPluginCache.directory.path) {
            try fileManager.removeItem(at: LCHostPluginCache.directory)
        }
        LCHostPluginCache.ensureDirectories(fileManager: fileManager)
        return freed
    }

    public static func directorySize(at url: URL,
                                     fileManager: FileManager = .default) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    public static func formatted(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
