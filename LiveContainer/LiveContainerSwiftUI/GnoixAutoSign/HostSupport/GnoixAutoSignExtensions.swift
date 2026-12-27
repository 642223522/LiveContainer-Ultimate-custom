// GnoixAutoSignExtensions.swift — 缝合怪 V52
// Gnoix AutoSign 整搬的宿主接口补齐（AGPL-3.0）：通道评估照
// Gnoix LoopbackVPNManager.assessInstallChannel 原文；代理 VPN /
// 迁移备份 / Widget 快照在缝合怪无对应宿主，做无操作桩，
// 签名安装主链不依赖它们。
import Foundation
import SwiftUI
import Combine

extension LoopbackVPNManager {
    public var isConnected: Bool { is10_7_LoopbackActive }
    public func refreshStatus(forceProbe: Bool = false) {}

    public func assessInstallChannel(for pairing: PairingFile?) -> InstallChannelAssessment {
        let hasLockdown = pairing?.hasLockdownCredentials ?? false
        let hasRemote = pairing?.hasRemotePairingCredentials ?? false
        let genericMode = pairing == nil

        let directEntry = directLockdownCandidate(timeoutSeconds: 0.18)
        let directLockdownReady = directEntry != nil
        let loopbackLockdownReady = Self.isHostPortReachable(host: "10.7.0.1", ports: [62078], timeoutSeconds: 0.2)

        var rsdPorts: [Int] = [49152]
        for port in RemotePairingPortDiscoverer.shared.allDiscoveredPorts where port > 0 && !rsdPorts.contains(Int(port)) {
            rsdPorts.append(Int(port))
        }
        let loopbackRSDReady = Self.isHostPortReachable(host: "10.7.0.1", ports: rsdPorts, timeoutSeconds: 0.2)

        let lockdownReady = directLockdownReady || loopbackLockdownReady
        let remoteReady = loopbackRSDReady

        let ready: Bool
        let label: String
        if genericMode {
            ready = lockdownReady || remoteReady
            if directLockdownReady {
                label = "免 VPN 直连（Lockdown 62078）"
            } else if loopbackLockdownReady || loopbackRSDReady {
                label = "10.7.0.1 回环 VPN"
            } else {
                label = "未就绪"
            }
        } else if hasLockdown && lockdownReady {
            ready = true
            label = directLockdownReady ? "免 VPN 直连（Lockdown 62078）" : "10.7.0.1 回环（Lockdown 62078）"
        } else if hasRemote && remoteReady {
            ready = true
            label = "10.7.0.1 回环（RemotePairing RSD）"
        } else {
            ready = false
            label = "未就绪"
        }

        if ready {
            return InstallChannelAssessment(ready: true, label: label, message: "本机通道已就绪：\(label)")
        }

        let message: String
        if hasRemote && !hasLockdown {
            message = "RemotePairing 模式必须开启本地回环 VPN（LocalDevVPN / WireGuard / 软路由 / 内置回环）；也可以在 Wi‑Fi 下导入 Lockdown 配对文件，自动合并后走免 VPN 直连。"
        } else {
            message = "连接 Wi‑Fi/个人热点可免 VPN 直连；纯蜂窝请开启 10.7.0.1 回环 VPN（LocalDevVPN / WireGuard / 软路由 / 内置回环）。"
        }
        return InstallChannelAssessment(ready: false, label: label, message: message)
    }
}

extension CellularNetworkChecker {
    public func cancelWait() {}
}

extension SideFFI {
    static var isSideInstallerFFIAvailable: Bool { false }
    static func appleSignin(
        _ appleID: String, _ password: String, _ anisette: String,
        _ machineName: String, _ storagePath: String, _ remember: Int32,
        _ callback: (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, Int) -> Int32)?,
        _ ctx: UnsafeMutableRawPointer?,
        _ outSession: UnsafeMutablePointer<OpaquePointer?>?,
        _ outSummary: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
        _ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32 { -1 }
    static func certSignin(
        _ appleID: String, _ password: String, _ anisette: String,
        _ machineName: String, _ storagePath: String,
        _ callback: (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, Int) -> Int32)?,
        _ ctx: UnsafeMutableRawPointer?,
        _ outSession: UnsafeMutablePointer<OpaquePointer?>?,
        _ outSummary: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
        _ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32 { -1 }
    static func signIpa(
        _ session: OpaquePointer, _ ipaPath: String, _ udid: String?,
        _ deviceName: String, _ pairingPath: String?,
        _ outSigned: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
        _ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32 { -1 }
    static func appIdList(
        _ session: OpaquePointer,
        _ outJson: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
        _ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32 { -1 }
    static func accountConfig(
        _ session: OpaquePointer,
        _ outJson: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
        _ outError: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
    ) -> Int32 { -1 }
    static func certSessionFree(_ session: OpaquePointer) {}
    static func forgetAppleSession(_ dir: UnsafePointer<CChar>, _ appleID: UnsafePointer<CChar>) -> Int32 { 0 }
    static func stringFree(_ ptr: UnsafeMutablePointer<CChar>?) {}
    static func signSessionFree(_ session: OpaquePointer) {}
}

public enum MarketInstallDestination: String, Codable, CaseIterable {
    case sandbox = "sandbox"
    case springboard = "springboard"
    public var title: String {
        switch self {
        case .sandbox: return "沙盒容器"
        case .springboard: return "桌面应用"
        }
    }
}

public struct IPAMarketApp: Identifiable, Codable, Equatable, Hashable {
    public let id: Int
    public let title: String
    public let type: String
    public let version: String?
    public var size: Int64
    public let viewCount: Int?
    public let updatedAt: Int?
    public let coverUrl: String?
    public let cover: String?
    public var downloadUrl: String?
    public let detail: String?
    public var sourceID: String
    public var sourceName: String
    public var customDownloadURL: String?
    public var bundleID: String?
    public var versionDateString: String?

    public init(
        id: Int, title: String, type: String = "1", version: String? = nil,
        size: Int64 = 0, viewCount: Int? = nil, updatedAt: Int? = nil,
        coverUrl: String? = nil, cover: String? = nil,
        downloadUrl: String? = nil, detail: String? = nil,
        sourceID: String = "builtin_altstore", sourceName: String = "AltStore 官方源",
        customDownloadURL: String? = nil, bundleID: String? = nil,
        versionDateString: String? = nil
    ) {
        self.id = id; self.title = title; self.type = type
        self.version = version; self.size = size; self.viewCount = viewCount
        self.updatedAt = updatedAt; self.coverUrl = coverUrl; self.cover = cover
        self.downloadUrl = downloadUrl; self.detail = detail
        self.sourceID = sourceID; self.sourceName = sourceName
        self.customDownloadURL = customDownloadURL; self.bundleID = bundleID
        self.versionDateString = versionDateString
    }
    public var isGame: Bool { type == "2" }
    public var categoryName: String { isGame ? "游戏" : "应用" }
}

public struct ContainerAppItem: Identifiable, Equatable {
    public var id: String { bundleID }
    public let bundleID: String
    public let appURL: URL
    public let displayName: String
    public var name: String { displayName }
    public var folderName: String { appURL.lastPathComponent }
    public var bundleId: String { bundleID }
    public var dataUUID: String { bundleID }
    public var iconImage: UIImage? { nil }
    public init(bundleID: String, appURL: URL, displayName: String = "") {
        self.bundleID = bundleID; self.appURL = appURL; self.displayName = displayName
    }
}

extension GnoixContainerManager {
    public var installedApps: [ContainerAppItem] { [] }
    public func getEffectiveContainerProvisionPath() -> String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let path = docs?.appendingPathComponent("embedded.mobileprovision").path ?? ""
        return FileManager.default.fileExists(atPath: path) ? path : ""
    }
}

public final class ProxyVPNManager: ObservableObject {
    public static let shared = ProxyVPNManager()
    private init() {}
    @Published public var isEnabled: Bool = false
    @Published public var isBusy: Bool = false
    @Published public var lastError: String? = nil
    public func refreshVPNStatus() {}
    public func stop() async {}
    public func startLoopbackOnlyIfNeeded() async {}
    @discardableResult
    public func stopAndWaitUntilDisconnected(timeout: TimeInterval = 5) async -> Bool { true }
}

public final class HostMigrationService {
    public static let shared = HostMigrationService()
    private init() {}
    public func generateDefaultBackupFileName() -> String { "FengHeGuai-backup.zip" }
    public func exportBackup(customFileName: String? = nil) throws -> URL {
        throw NSError(domain: "HostMigrationService", code: -1,
                      userInfo: [NSLocalizedDescriptionKey: "缝合怪不支持宿主迁移备份"])
    }
    public func pendingBackup() -> URL? { nil }
    public func dismissBackup(at url: URL) {}
    public func importBackup(at url: URL) throws -> (restored: Int, skipped: Int) {
        throw NSError(domain: "HostMigrationService", code: -1,
                      userInfo: [NSLocalizedDescriptionKey: "缝合怪不支持宿主迁移备份"])
    }
}

public final class GnoixWidgetSnapshotPublisher: ObservableObject {
    public static let shared = GnoixWidgetSnapshotPublisher()
    private init() {}
    public func publish(forceReload: Bool = false) {}
}

public enum LCMultitaskSceneViewController {
    public static func liveProcessBundleIdentifier() -> String? { nil }
}

public struct ActivityView: UIViewControllerRepresentable {
    public let activityItems: [Any]
    public init(activityItems: [Any]) { self.activityItems = activityItems }
    public func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }
    public func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

public enum GnoixWidgetShared {
    public static var accessibleContainerURLs: [URL] { [] }
}

public enum HostUpdatePreparation {
    public static func prepareForHostUpdate(stopVPN: Bool) async {}
}

public enum ProxySharedConstants {
    public static let extensionBundleName = "GnoixProxyTunnel.appex"
}

public final class ProxyVPNExtensionManager {
    public static let shared = ProxyVPNExtensionManager()
    private init() {}
    public var storedExtensionURL: URL? { nil }
    public static func compatibleProvisionData(
        forExtensionBundleID: String, allowedTeamIDs: Set<String>,
        candidates: [Data?]
    ) -> Data? { nil }
    public static func currentEmbeddedExtensionProvisionData() -> Data? { nil }
}

public final class ProxyVPNEligibility: ObservableObject {
    public static let shared = ProxyVPNEligibility()
    private init() {}
    @Published public var isAvailable: Bool = false
    public var extensionPresent: Bool { false }
    public var hostHasVPNEntitlement: Bool { false }
    public var extensionHasVPNEntitlement: Bool { false }
    public var unavailableReason: String? { "缝合怪无内置代理 VPN 扩展" }
    public func refresh() {}
}

extension CellularNetworkChecker {
    public func waitForCellularToTurnOff(timeoutSeconds: Double = 35.0) async -> Bool { true }
    public func waitForNetworkToRestore(timeoutSeconds: Double = 35.0) async -> Bool { true }
}
