// LCDevEnsure.swift — 缝合怪 V43
// ID 签名安装 / 手动刷新共用的门户 ensure 编排：
//   ensureTeam → 证书身份校验 → ensureDevice → ensureAppID
//   （主 app + appex）→ downloadProfile。
// 证书身份走已导入 p12 路线（证书页导入 / SideStore 证书导入），
// 不在本模块生成新证书私钥；p12 团队必须与登录团队一致。
// 红线：密码/票据/证书内容/UDID 不进日志；阶段进度只报环节名。

import Foundation
import UIKit

/// 流水线阶段进度回调（主线程更新 UI）。
typealias LCStageProgress = @MainActor @Sendable (String) -> Void

/// 手动刷新结果：新到期 + 实际使用的团队（回填 session.teamID）。
struct LCRefreshOutcome {
    let expiry: Date?
    let teamID: String?
}

/// 已导入的 p12 签名身份（内存里用完即弃，不落盘、不进日志）。
struct LCDevSigningIdentity {
    let p12Data: Data
    let password: String
    let teamID: String
}

struct LCEnsuredExtension {
    let originalBundleID: String
    let bundleID: String          // 注册/签名用的新 identifier
    let appID: LCDevAppID
    let profile: LCDevDownloadedProfile
}

struct LCEnsuredApp {
    let team: LCDevTeam
    let bundleID: String          // 主 app 新 identifier
    let appID: LCDevAppID
    let profile: LCDevDownloadedProfile
    let extensions: [LCEnsuredExtension]
    let identity: LCDevSigningIdentity
}

enum LCDevEnsure {

    /// identifier 策略：
    /// - appendTeamSuffix（ID 签名安装任意 IPA，照 SideStore/
    ///   AltStore 惯例）：新 bundle ID = 原 bundle ID + "." +
    ///   teamID，避免和 App Store 原版 / 别的团队注册的同名
    ///   App ID 撞车；同一 IPA 重签得到同一 ID，覆盖安装。
    ///   appex 保持相对主 app 的后缀：新 appex ID = 新主 ID +
    ///   （原 appex ID 去掉原主 ID 前缀的剩余部分），保证
    ///   appex ID 以主 app ID 为前缀（系统要求）；原 appex ID
    ///   不以主 ID 开头时退化为 appex 原 ID + "." + teamID。
    /// - exact（手动刷新宿主自己）：identifier 必须与当前已装
    ///   宿主的 bundle ID 逐字相同，否则会装成另一个 App、
    ///   数据不继承；appex 同理保持原 ID。
    enum IdentifierStrategy {
        case appendTeamSuffix
        case exact
    }

    struct ExtensionRequest {
        let originalBundleID: String
        let name: String
    }

    static func ensure(session: LCHostSession,
                       anisette: LCAnisetteHeaders,
                       mainOriginalBundleID: String,
                       mainName: String,
                       extensions: [ExtensionRequest],
                       strategy: IdentifierStrategy,
                       progress: @escaping LCStageProgress) async throws -> LCEnsuredApp {
        let portal = LCDeveloperPortal(session: session)

        // 1) 团队：session.teamID 有就认它（找不到如实报错，不
        //    偷偷换团队签），没有取第一个并由调用方回填。
        await progress("正在确认开发者团队…")
        let teams = try await portal.listTeams(anisette: anisette)
        guard !teams.isEmpty else {
            throw LCHostSignError.server("门户里没有团队，这个 Apple ID 还不能签名")
        }
        let team: LCDevTeam
        if let wanted = session.teamID {
            guard let matched = teams.first(where: { $0.id == wanted }) else {
                throw LCHostSignError.server(
                    "登录记录的团队（\(wanted)）不在门户团队列表里，登出重新登录一次再试")
            }
            team = matched
        } else {
            team = teams[0]
        }
        LCV22LogWrite("ID 签名 ensure：团队 \(team.id)（共 \(teams.count) 个）", category: .signing)

        // 2) 证书身份：已导入 p12，团队必须与登录团队一致。
        //    先于设备/App ID 注册校验，免得注册一堆才发现签不了。
        await progress("正在检查签名证书…")
        let identity = try loadIdentity(expectedTeamID: team.id)

        // 3) 设备：UDID 取配对文件（经典/远程双槽合并）。没有
        //    配对就明说需要配对，不编 UDID。
        await progress("正在确认本机设备注册…")
        let udid = await MainActor.run { LCGnoixJITBridge.currentPairingFile()?.udid }
        guard let udid, !udid.isEmpty else {
            throw LCHostSignError.server(
                "还没有配对，拿不到本机 UDID，没法把设备注册到团队。先完成配对（JIT 页的配对入口）再来签名安装/刷新。")
        }
        let devices = try await portal.listDevices(teamID: team.id, anisette: anisette)
        if devices.contains(where: { $0.udid.caseInsensitiveCompare(udid) == .orderedSame }) {
            LCV22LogWrite("ID 签名 ensure：本机设备已注册", category: .signing)
        } else {
            let deviceName = await MainActor.run { UIDevice.current.name }
            let name = deviceName.isEmpty ? "缝合怪" : deviceName
            _ = try await portal.addDevice(teamID: team.id, name: name, udid: udid,
                                           anisette: anisette)
            LCV22LogWrite("ID 签名 ensure：本机设备已新注册到团队", category: .signing)
        }

        // 4) 主 app App ID + 描述文件。
        let mainBundleID = identifier(original: mainOriginalBundleID,
                                      teamID: team.id, strategy: strategy)
        await progress("正在确认 App ID（\(mainBundleID)）…")
        let mainAppID = try await ensureAppID(portal: portal, teamID: team.id,
                                              identifier: mainBundleID, name: mainName,
                                              anisette: anisette)
        await progress("正在拉取描述文件…")
        let mainProfile = try await portal.downloadProfile(
            teamID: team.id, appIDID: mainAppID.id, anisette: anisette)
        try verify(profile: mainProfile, identifier: mainBundleID)

        // 5) appex 逐个 ensure（免费账号 App ID 有数量上限，
        //    注册失败时门户错误会原样抛给用户）。
        var ensuredExtensions: [LCEnsuredExtension] = []
        for ext in extensions {
            let extBundleID = extensionIdentifier(
                original: ext.originalBundleID,
                mainOriginal: mainOriginalBundleID,
                mainNew: mainBundleID, teamID: team.id, strategy: strategy)
            await progress("正在确认扩展 App ID（\(extBundleID)）…")
            let extAppID = try await ensureAppID(portal: portal, teamID: team.id,
                                                 identifier: extBundleID, name: ext.name,
                                                 anisette: anisette)
            let extProfile = try await portal.downloadProfile(
                teamID: team.id, appIDID: extAppID.id, anisette: anisette)
            try verify(profile: extProfile, identifier: extBundleID)
            ensuredExtensions.append(LCEnsuredExtension(
                originalBundleID: ext.originalBundleID, bundleID: extBundleID,
                appID: extAppID, profile: extProfile))
        }

        LCV22LogWrite("ID 签名 ensure 完成：\(mainBundleID)，扩展 \(ensuredExtensions.count) 个，描述文件到期 \(mainProfile.expiry.map { "\($0)" } ?? "未知")",
                      category: .signing)
        return LCEnsuredApp(team: team, bundleID: mainBundleID, appID: mainAppID,
                            profile: mainProfile, extensions: ensuredExtensions,
                            identity: identity)
    }

    // MARK: identifier 策略

    static func identifier(original: String, teamID: String,
                           strategy: IdentifierStrategy) -> String {
        switch strategy {
        case .exact:
            return original
        case .appendTeamSuffix:
            // 已带本团队后缀（比如之前 ID 签过又拿来重签）不重复加。
            if original.hasSuffix("." + teamID) { return original }
            return original + "." + teamID
        }
    }

    static func extensionIdentifier(original: String, mainOriginal: String,
                                    mainNew: String, teamID: String,
                                    strategy: IdentifierStrategy) -> String {
        switch strategy {
        case .exact:
            return original
        case .appendTeamSuffix:
            if original.hasPrefix(mainOriginal + ".") {
                return mainNew + String(original.dropFirst(mainOriginal.count))
            }
            if original.hasSuffix("." + teamID) { return original }
            return original + "." + teamID
        }
    }

    // MARK: 内部

    private static func ensureAppID(portal: LCDeveloperPortal, teamID: String,
                                    identifier: String, name: String,
                                    anisette: LCAnisetteHeaders) async throws -> LCDevAppID {
        let existing = try await portal.listAppIDs(teamID: teamID, anisette: anisette)
        if let found = existing.first(where: { $0.identifier == identifier }) {
            return found
        }
        let displayName = name.isEmpty
            ? (identifier.split(separator: ".").last.map(String.init) ?? identifier)
            : name
        return try await portal.addAppID(teamID: teamID, name: displayName,
                                         identifier: identifier, anisette: anisette)
    }

    private static func verify(profile: LCDevDownloadedProfile, identifier: String) throws {
        if let profileBundleID = profile.bundleID, profileBundleID != identifier {
            throw LCHostSignError.server(
                "描述文件的 bundle ID（\(profileBundleID)）与要签的（\(identifier)）对不上，已停止，避免装不上")
        }
    }

    /// p12 来源与证书页一致：钥匙串 host.certificate.* 优先，
    /// 其次 app group 的 LCCertificateData/Password（设置页导入
    /// 也写那里）。无 p12 / 团队不一致都明说，不猜。
    private static func loadIdentity(expectedTeamID: String) throws -> LCDevSigningIdentity {
        let data = LCKeychain.read(account: "host.certificate.p12")
            ?? LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData")
        guard let data, !data.isEmpty else {
            throw LCHostSignError.server(
                "还没有签名证书。先去「证书」页导入 .p12，或使用 SideStore 的证书（在 SideStore 里导出后到证书页导入），再来签名安装/刷新。")
        }
        let password = LCKeychain.read(account: "host.certificate.password")
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword")
            ?? ""
        guard let certTeamID = LCUtils.getCertTeamId(withKeyData: data, password: password) else {
            throw LCHostSignError.server(
                "已导入的证书打不开（密码不对或文件损坏），去「证书」页重新导入一次")
        }
        guard certTeamID == expectedTeamID else {
            throw LCHostSignError.server(
                "证书属于团队 \(certTeamID)，与当前登录团队 \(expectedTeamID) 不一致，签了也装不上。换同团队的证书，或换对应账号登录。")
        }
        return LCDevSigningIdentity(p12Data: data, password: password, teamID: certTeamID)
    }
}

// MARK: - 已签注册表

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
                       appIDIdentifier: String, expiry: Date?) {
        var entries = load().filter { $0.bundleID != bundleID }
        entries.append(LCDesktopSignedApp(
            name: name, bundleID: bundleID, originalBundleID: originalBundleID,
            appIDIdentifier: appIDIdentifier, expiry: expiry, signedAt: Date()))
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
