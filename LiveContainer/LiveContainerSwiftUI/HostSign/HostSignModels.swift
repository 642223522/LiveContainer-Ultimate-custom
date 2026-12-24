//
//  HostSignModels.swift
//  LiveContainerSwiftUI / HostSign
//
//  缝合怪 V20: host-native Apple ID signing (embedded SideStore
//  dropped). This file is pure value types + errors; it has no
//  SideSign dependency so the facade stays compilable/inspectable
//  even before the SPM package is wired into the pbxproj.
//  iOS 15 deployment: no NavigationStack, no iOS 16+ APIs.
//

import Foundation

// MARK: - Errors

/// All host-signing failures surface as this type (or wrap the
/// underlying SideSign error in `.portal`). `localizedDescription`
/// is user-facing Chinese, matching LCIntegratedSigning's strings;
/// callers already special-case "session has expired" / "please
/// log in" substrings, so `.sessionExpired` deliberately contains
/// both.
enum HostSignError: Error, LocalizedError {
    case notLoggedIn
    case sessionExpired(String)
    case verificationCancelled
    case anisetteUnavailable(String)
    case invalidAnisetteURL(String)
    case noTeam
    case deviceUDIDMissing
    case certificateConflict(existingSerials: [String], cause: String)
    case appIDLimitReached(String)
    case invalidApp(String)
    case installFileMissing(String)
    case busy
    case portal(String)

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "尚未登录 Apple ID，请先在宿主内登录"
        case .sessionExpired(let cause):
            // Keep the English markers: LCIntegratedSigningModel
            // .refreshAll() flips to the login form on these.
            return "session has expired, please log in again（会话已过期，请重新登录）：\(cause)"
        case .verificationCancelled:
            return "验证码输入已取消"
        case .anisetteUnavailable(let cause):
            return "Anisette 节点不可用：\(cause)"
        case .invalidAnisetteURL(let url):
            return "Anisette 节点地址无效：\(url)"
        case .noTeam:
            return "该 Apple ID 没有可用的开发者团队"
        case .deviceUDIDMissing:
            return "缺少本机 UDID：请在设置里填 LCDeviceUDID 后重试（宿主签名要把本机注册到团队）"
        case .certificateConflict(let serials, let cause):
            return "团队已有证书但宿主没有其私钥（\(serials.joined(separator: ", "))），"
                + "新建证书失败：\(cause)。不会自动吊销旧证书（会让已签应用失效），"
                + "请确认后手动吊销再重试"
        case .appIDLimitReached(let cause):
            return "App ID 数量已达免费账号上限：\(cause)"
        case .invalidApp(let cause):
            return "应用包无效：\(cause)"
        case .installFileMissing(let name):
            return "安装文件不存在：\(name)"
        case .busy:
            return "已有登录、刷新或安装任务在进行中"
        case .portal(let cause):
            return cause
        }
    }

    /// Heuristic used for silent-refresh fallback + node failover.
    /// SideSign throws DeveloperPortalError / ServerError; we only
    /// ever see their localized text here.
    static func isAuthFailure(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("session has expired")
            || t.contains("please log in")
            || t.contains("incorrectcredentials")
            || t.contains("incorrect credentials")
            || t.contains("authentication failed")
            || t.contains("unauthorized")
            || t.contains("401")
            || t.contains("gs token")
            || t.contains("invalid session")
    }

    static func isAnisetteFailure(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("anisette")
            || t.contains("getheaderserror")
            || t.contains("502")
            || t.contains("503")
            || t.contains("错误的响应")
    }
}

// MARK: - Configuration

struct HostSignConfiguration {
    /// Xcode version string sent to GrandSlam / developer services.
    /// SideSign's CLI uses "26.0"; its GrandSlam user-agent says
    /// Xcode/26.0. Keep them in step.
    var xcodeVersion: String = "26.0"

    /// Machine name baked into the CSR / certificate.
    var machineName: String = "LiveContainer HostSign"

    /// Explicit UDID override. Nil = read LCDeviceUDID from the
    /// app-group defaults (same key Settings writes), then
    /// standard defaults.
    var deviceUDID: String? = nil

    /// Device name used when registering this device.
    var deviceName: String = "iPhone"

    /// Append ".<teamID>" to third-party bundle IDs (SideStore
    /// convention, avoids App ID collisions). The host's own
    /// bundle ID is never rewritten: a self-refresh must land on
    /// the installed bundle ID or iOS installs a second copy.
    var appendTeamSuffixToBundleIDs: Bool = true

    static let shared = HostSignConfiguration()
}

// MARK: - Anisette node

public struct HostAnisetteNode: Codable, Identifiable, Hashable {
    public var name: String
    public var address: String
    public var id: String { address }
    var url: URL? { URL(string: address) }

    /// Seeded V3 nodes, in preference order. jkcoxson first: it is
    /// the node proven on this device (mac-ani, 2026-12-21 flip).
    static let seeded: [HostAnisetteNode] = [
        HostAnisetteNode(name: "jkcoxson (mac-ani)", address: "https://mac-ani.jkcoxson.com"),
        HostAnisetteNode(name: "Lill q", address: "https://anisette.lillq.me"),
        HostAnisetteNode(name: "SideStore (New)", address: "https://new.ani.sidestore.io"),
        HostAnisetteNode(name: "StikStore ani3", address: "https://ani3.stikstore.app"),
    ]
}

public struct HostAnisetteHealth {
    public var alive: Bool
    public var latencyMs: Int?
    public var detail: String
}

// MARK: - Signed-app registry record

/// One app the host has ID-signed. Persisted as JSON under
/// Documents/HostSign/ (not Keychain: no secrets here) so
/// fetchSignedApps / refresh survive relaunches without the
/// embedded SideStore CoreData store. The retained signed IPA
/// next to it is what refresh re-signs; without a retained IPA
/// there is nothing to refresh (see README, self-refresh note).
public struct HostSignedAppRecord: Codable, Identifiable {
    public var name: String
    /// Bundle ID as installed (after any team suffix).
    public var bundleIdentifier: String
    /// Bundle ID inside the source IPA.
    public var originalBundleIdentifier: String
    public var version: String
    public var expiration: Date
    public var teamIdentifier: String
    /// File name under Documents/HostSign/Apps/, if retained.
    public var retainedIPAFileName: String?
    public var lastRefreshed: Date?

    public var id: String { bundleIdentifier }
    public var isActive: Bool { expiration > Date() }
}

// MARK: - Extension handling (mirrors host prompt raw values)

/// Raw values are exactly what LCAppListView passes today:
/// "" (guest default), "use-main-profile", "keep-all",
/// "remove-all".
enum HostExtensionChoice: String {
    case guestDefault = ""
    case useMainProfile = "use-main-profile"
    case keepAll = "keep-all"
    case removeAll = "remove-all"

    init(raw: String) {
        self = HostExtensionChoice(rawValue: raw) ?? .guestDefault
    }

    /// Guest default in embedded SideStore keeps extensions with
    /// their own profiles when the account can afford the App
    /// IDs. Host default: keep-all (each extension gets its own
    /// App ID + profile, like SideStore); callers that hit the
    /// free App ID cap can retry with remove-all / main-profile.
    var resolved: HostExtensionChoice {
        self == .guestDefault ? .keepAll : self
    }
}

// MARK: - Capability mapping

/// Entitlement key -> developer-services v1 capability ID.
/// Only capabilities a free (personal) team can actually enable
/// are requested automatically; paid-only ones are skipped and
/// logged rather than failing the whole sign. INCREASED_MEMORY_
/// LIMIT is the load-bearing one for this container.
enum HostCapability {
    static let increasedMemoryLimit = "INCREASED_MEMORY_LIMIT"
    static let appGroups = "APP_GROUPS"

    static let entitlementToCapability: [String: String] = [
        "com.apple.developer.kernel.increased-memory-limit": increasedMemoryLimit,
        "com.apple.security.application-groups": appGroups,
        "com.apple.developer.networking.multipath": "MULTIPATH",
        "com.apple.developer.networking.HotspotConfiguration": "HOTSPOT_CONFIGURATION",
        "com.apple.developer.networking.wifi-info": "ACCESS_WIFI_INFORMATION",
        "com.apple.developer.associated-domains": "ASSOCIATED_DOMAINS",
        "com.apple.developer.default-data-protection": "DATA_PROTECTION",
        "com.apple.developer.siri": "SIRI",
        "com.apple.developer.in-app-payments": "APPLE_PAY",
        "com.apple.developer.networking.vpn.api": "PERSONAL_VPN",
        "com.apple.developer.networking.networkextension": "NETWORK_EXTENSIONS",
        "com.apple.developer.nfc.readersession.formats": "NFC_TAG_READING",
        "com.apple.developer.ClassKit-environment": "CLASSKIT",
        "com.apple.developer.authentication-services.autofill-credential-provider": "AUTOFILL_CREDENTIAL_PROVIDER",
        "com.apple.external-accessory.wireless-configuration": "WIRELESS_ACCESSORY_CONFIGURATION",
        "com.apple.developer.kernel.extended-virtual-addressing": "EXTENDED_VIRTUAL_ADDRESSING",
        "com.apple.developer.kernel.increased-debugging-memory-limit": "INCREASED_DEBUGGING_MEMORY_LIMIT",
        "aps-environment": "PUSH_NOTIFICATIONS",
        "com.apple.developer.game-center": "GAME_CENTER",
        "com.apple.developer.in-app-purchase": "IN_APP_PURCHASE",
        "com.apple.developer.inter-app-audio": "INTER_APP_AUDIO",
        "com.apple.developer.healthkit": "HEALTH_KIT",
    ]

    /// Capabilities known to work on a free personal team.
    /// Everything else is attempted only for paid teams.
    /// TODO(V20-device): verify INCREASED_MEMORY_LIMIT + APP_GROUPS
    /// on the free team on device; SideStore enables both there,
    /// but the v1 PATCH path itself is unverified (see README).
    static let freeTeamCapabilities: Set<String> = [
        increasedMemoryLimit,
        appGroups,
        "INTER_APP_AUDIO",
    ]
}
