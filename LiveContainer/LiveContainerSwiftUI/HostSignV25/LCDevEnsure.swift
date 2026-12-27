// LCDevEnsure.swift — 缝合怪 V52
// 旧 ensure 编排已删（刷新/ID 签名安装全走 Gnoix AutoSign
// 原链）；本文件只留证书身份类型、已签注册表与刷新记录。

import Foundation
import UIKit

/// 流水线阶段进度回调（主线程更新 UI）。
typealias LCStageProgress = @MainActor @Sendable (String) -> Void

/// 已导入的 p12 签名身份（内存里用完即弃，不落盘、不进日志）。
struct LCDevSigningIdentity {
    let p12Data: Data
    let password: String
    let teamID: String
}

/// 通过 ID 签名安装 / 手动刷新签过的应用登记（defaults 存
/// bundleID + App ID identifier + 到期）。ID 页「已签应用」读
/// 这里，不再写死一行。只记公开信息，不记票据/证书。
struct LCDesktopSignedApp: Codable, Identifiable, Equatable {
    var id: String { bundleID }
    let name: String
    let bundleID: String
    let originalBundleID: String
    let appIDIdentifier: String
    let expiry: Date?
    let signedAt: Date
    var iconData: Data? = nil
}

/// V46: 门户已签应用行（App ID + 描述文件到期，本机注册表合并）。
struct LCPortalSignedApp: Identifiable, Equatable {
    var id: String { identifier }
    let name: String
    let identifier: String
    let expiry: Date?
    let isLocal: Bool
    var iconData: Data? = nil
}

enum LCDesktopSignRegistry {
    private static let key = "LCV43DesktopSign.registry"

    static func load() -> [LCDesktopSignedApp] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let entries = try? JSONDecoder().decode([LCDesktopSignedApp].self, from: data)
        else { return [] }
        return entries.sorted {
            ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture)
        }
    }

    static func record(name: String, bundleID: String, originalBundleID: String,
                       appIDIdentifier: String, expiry: Date?, iconData: Data? = nil) {
        let oldIcon = load().first { $0.bundleID == bundleID }?.iconData
        var entries = load().filter { $0.bundleID != bundleID }
        entries.append(LCDesktopSignedApp(
            name: name, bundleID: bundleID, originalBundleID: originalBundleID,
            appIDIdentifier: appIDIdentifier, expiry: expiry, signedAt: Date(),
            iconData: iconData ?? oldIcon))
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func remove(bundleID: String) {
        let entries = load().filter { $0.bundleID != bundleID }
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// V52 刷新记录：只记真的刷新成功（描述文件原地换成功），
/// 失败不记、覆盖安装不算刷新。时间+应用+新到期，本地存。
struct LCRefreshRecord: Codable, Identifiable {
    var id: String { "\(date.timeIntervalSince1970)-\(bundleID)" }
    let date: Date
    let appName: String
    let bundleID: String
    let newExpiry: Date?
}

enum LCRefreshHistory {
    private static let key = "LCRefreshHistoryV52"
    static func load() -> [LCRefreshRecord] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let records = try? JSONDecoder().decode(
                [LCRefreshRecord].self, from: data) else { return [] }
        return records.sorted { $0.date > $1.date }
    }
    static func record(appName: String, bundleID: String, newExpiry: Date?) {
        var records = load()
        records.insert(LCRefreshRecord(
            date: Date(), appName: appName,
            bundleID: bundleID, newExpiry: newExpiry), at: 0)
        records = Array(records.prefix(100))
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
