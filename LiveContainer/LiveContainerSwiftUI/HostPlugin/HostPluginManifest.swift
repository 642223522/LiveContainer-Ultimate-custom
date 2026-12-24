//
//  HostPluginManifest.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V20 host-plugin MVP (own implementation, inspired by the
//  PluginKit MIT contract: a manifest.json + an @objc entry class).
//
//  A host plugin is a directory bundle:
//
//      MyPlugin.lcplugin/          (or MyPlugin.framework/)
//          manifest.json
//          MyPlugin                (Mach-O executable / dylib)
//
//  manifest.json example:
//
//      {
//        "id": "com.example.myplugin",
//        "name": "My Plugin",
//        "version": "1.0.0",
//        "apiVersion": 1,
//        "entryClass": "MyPluginEntry",
//        "executable": "MyPlugin",
//        "author": "Example",
//        "description": "What it does",
//        "iconSystemName": "puzzlepiece.extension",
//        "capabilities": ["tab", "settings"],
//        "minHostVersion": "3.8.15"
//      }
//
//  Only id / name / version / apiVersion / entryClass are required.
//  `entryClass` is the Objective-C runtime class name, so plugin
//  authors should pin it with @objc(MyPluginEntry) instead of relying
//  on the Swift module-qualified name.
//

import Foundation

/// Host plugin API version implemented by this build of the host.
///
/// Bump only on a breaking change to the entry protocol, the module
/// registry, or the descriptor shape. Plugins declaring a newer
/// `apiVersion` than this are refused before any code is loaded.
public enum LCHostPluginAPI {
    public static let currentVersion = 1
    public static let minimumSupportedVersion = 1
}

/// Declarative capability a module claims to use.
///
/// IMPORTANT: capabilities are documentation / UI metadata only. Host
/// plugins run in the host process with the host's full privileges;
/// there is no sandbox and nothing here is enforced. See the warning
/// in `LCHostPluginManagerView` and README.md in this folder.
public enum LCHostModuleCapability: String, Codable, CaseIterable, Hashable {
    case tab
    case settings
    case fileAccess
    case network
    case keychain
    case notifications
    case backgroundAudio

    public var displayName: String {
        switch self {
        case .tab: return "底部标签"
        case .settings: return "设置页"
        case .fileAccess: return "文件访问"
        case .network: return "网络"
        case .keychain: return "钥匙串"
        case .notifications: return "通知"
        case .backgroundAudio: return "后台音频"
        }
    }
}

/// Parsed `manifest.json` of one host plugin.
public struct LCHostPluginManifest: Codable, Equatable {
    /// Reverse-DNS style unique id, e.g. "com.example.myplugin".
    /// Also the key used by the persisted disable list.
    public var id: String
    public var name: String
    public var version: String
    /// Host API version the plugin was built against.
    public var apiVersion: Int
    /// Objective-C runtime name of the entry class. The class must be
    /// an NSObject subclass conforming to `LCHostPluginEntry`.
    public var entryClass: String

    // Optional fields.
    /// Executable file name inside the plugin bundle, relative path.
    /// Defaults to the bundle name without its extension.
    public var executable: String?
    public var author: String?
    public var description: String?
    public var iconSystemName: String?
    /// Raw capability strings; unknown values are kept, not fatal,
    /// so a newer plugin still parses on an older host (the
    /// apiVersion gate is what decides whether it may load).
    public var capabilities: [String]
    /// Minimum host app version (CFBundleShortVersionString), dotted.
    public var minHostVersion: String?

    public init(id: String,
                name: String,
                version: String,
                apiVersion: Int,
                entryClass: String,
                executable: String? = nil,
                author: String? = nil,
                description: String? = nil,
                iconSystemName: String? = nil,
                capabilities: [String] = [],
                minHostVersion: String? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.apiVersion = apiVersion
        self.entryClass = entryClass
        self.executable = executable
        self.author = author
        self.description = description
        self.iconSystemName = iconSystemName
        self.capabilities = capabilities
        self.minHostVersion = minHostVersion
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, version, apiVersion, entryClass
        case executable, author, description, iconSystemName
        case capabilities, minHostVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        version = try c.decode(String.self, forKey: .version)
        apiVersion = try c.decode(Int.self, forKey: .apiVersion)
        entryClass = try c.decode(String.self, forKey: .entryClass)
        executable = try c.decodeIfPresent(String.self, forKey: .executable)
        author = try c.decodeIfPresent(String.self, forKey: .author)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        iconSystemName = try c.decodeIfPresent(String.self, forKey: .iconSystemName)
        capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        minHostVersion = try c.decodeIfPresent(String.self, forKey: .minHostVersion)
    }

    /// Capabilities this host recognises; unknown strings dropped.
    public var knownCapabilities: Set<LCHostModuleCapability> {
        Set(capabilities.compactMap { LCHostModuleCapability(rawValue: $0) })
    }

    public enum ValidationError: LocalizedError, Equatable {
        case emptyField(String)
        case invalidID(String)
        case invalidAPIversion(Int)
        case invalidEntryClass(String)
        case invalidExecutablePath(String)

        public var errorDescription: String? {
            switch self {
            case .emptyField(let f): return "manifest 缺少必填字段：\(f)"
            case .invalidID(let v): return "manifest id 不合法：\(v)"
            case .invalidAPIversion(let v): return "manifest apiVersion 不合法：\(v)"
            case .invalidEntryClass(let v): return "manifest entryClass 不合法：\(v)"
            case .invalidExecutablePath(let v): return "manifest executable 路径不合法：\(v)"
            }
        }
    }

    /// Structural validation only. Compatibility (apiVersion gate,
    /// minHostVersion) is the loader's job, so the manager UI can
    /// still list an incompatible plugin and explain why.
    public func validate() throws {
        if id.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError.emptyField("id")
        }
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError.emptyField("name")
        }
        if version.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError.emptyField("version")
        }
        if entryClass.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError.emptyField("entryClass")
        }
        // id: dot-separated [A-Za-z0-9_-] components, at least one dot
        // is not required but every component must be non-empty.
        let idAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        if id.unicodeScalars.contains(where: { !idAllowed.contains($0) })
            || id.hasPrefix(".") || id.hasSuffix(".") || id.contains("..") {
            throw ValidationError.invalidID(id)
        }
        if apiVersion < 1 {
            throw ValidationError.invalidAPIversion(apiVersion)
        }
        // Entry class is an ObjC runtime name: no spaces, no path bits.
        // A module-qualified Swift name ("Module.Class") is allowed.
        let entryAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._"))
        if entryClass.unicodeScalars.contains(where: { !entryAllowed.contains($0) }) {
            throw ValidationError.invalidEntryClass(entryClass)
        }
        if let executable = executable {
            // Must stay inside the plugin bundle.
            if executable.isEmpty || executable.hasPrefix("/")
                || executable.split(separator: "/").contains("..") {
                throw ValidationError.invalidExecutablePath(executable)
            }
        }
    }

    /// Why this plugin cannot run on this host, or nil if it can.
    /// Checked before dlopen; never load first and ask later.
    public func incompatibilityReason(hostVersion: String?) -> String? {
        if apiVersion > LCHostPluginAPI.currentVersion {
            return "需要宿主插件 API v\(apiVersion)，当前宿主只支持到 v\(LCHostPluginAPI.currentVersion)，请升级缝合怪"
        }
        if apiVersion < LCHostPluginAPI.minimumSupportedVersion {
            return "插件 API v\(apiVersion) 已不再支持（最低 v\(LCHostPluginAPI.minimumSupportedVersion)）"
        }
        if let minHostVersion = minHostVersion, let hostVersion = hostVersion,
           LCHostPluginManifest.compareVersions(hostVersion, minHostVersion) == .orderedAscending {
            return "需要宿主版本 ≥ \(minHostVersion)，当前 \(hostVersion)"
        }
        return nil
    }

    /// Numeric dotted-version compare ("3.8.15" vs "3.9" etc.).
    /// Non-numeric components compare as 0.
    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let b = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    public static func load(fromManifestURL url: URL) throws -> LCHostPluginManifest {
        let data = try Data(contentsOf: url)
        let manifest = try JSONDecoder().decode(LCHostPluginManifest.self, from: data)
        try manifest.validate()
        return manifest
    }
}
