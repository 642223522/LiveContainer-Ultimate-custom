// LCOwnRefresh.swift — 缝合怪 V79
// 自己的刷新 + 已装清单 + 长效票据存取，删 AutoSign
// 整块后接管：
// - 清单读旧 gnoix_sideloaded_apps_v1 迁移（字段同
//   口径解码），新写 LCOwnInstalledApps；Gnoix 残留
//   条目直接清掉，不再刷它。
// - 票据读/清照旧键名与 Vault purpose，host.session
//   丢失仍能恢复；另存 SRP 派生钥匙材料，恢复后静默
//   重登不断。
// - 刷新走咱们门户（apptokens 换票含 V78 静默重登）
//   拉描述文件、misagent 注入，全刷在管应用+宿主，
//   扩展近到期才续。蜂窝两段式预下载/注入同旧口径。

import Foundation
import UserNotifications
import GnoixPluginKit

// MARK: - 长效票据

enum LCOwnTicketStore {
    private struct Ticket: Codable {
        let appleID: String
        let dsid: String
        let authToken: String
        let idmsToken: String
        let sessionKeyB64: String
        let identityCookieB64: String
        let updatedAt: TimeInterval
        let boundMachineID: String?
        let boundAnisetteMode: String?
        let boundAnisetteNodeURL: String?
        let boundAnisetteIdentifier: String?
        // V79 新增（旧票据没有，解码为 nil）。
        var srpDerivedKeyB64: String? = nil
        var srpSaltB64: String? = nil
        var srpIterations: Int? = nil
        var srpProtocol: String? = nil
        var loginAccount: String? = nil
    }

    private static let vaultPurpose = "apple.grandslam.ticket"
    private static let keys = [
        "gnoix_apple_session_token", "gnoix_apple_dsid",
        "gnoix_apple_id", "gnoix_apple_account_id",
        "gnoix_apple_account_name",
        "gnoix_apple_session_anisette_data",
        "gnoix_apple_idms_token", "gnoix_apple_session_sk",
        "gnoix_apple_session_c",
        "wftv_apple_session_token", "wftv_apple_dsid",
        "wftv_apple_id", "wftv_apple_account_id",
        "wftv_apple_account_name",
        "wftv_apple_session_anisette_data",
    ]

    private static func loadTicket() -> Ticket? {
        if let data = LCVault.shared.read(purpose: vaultPurpose),
           let ticket = try? JSONDecoder().decode(Ticket.self, from: data) {
            return ticket
        }
        // 旧明文轨兜底读一次并迁入 Vault。
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let url = base.appendingPathComponent("GnoixAuth", isDirectory: true)
            .appendingPathComponent("grandslam_ticket.json")
        guard let data = try? Data(contentsOf: url),
              let ticket = try? JSONDecoder().decode(Ticket.self, from: data)
        else { return nil }
        try? LCVault.shared.store(purpose: vaultPurpose, data: data)
        try? FileManager.default.removeItem(at: url)
        return ticket
    }

    /// 登录/静默重登后同步票据（密码永不落盘，只存票据
    /// 与 SRP 派生钥匙材料）。
    static func save(session: LCHostSession) {
        SecureStore.set(session.authToken, for: "gnoix_apple_session_token")
        SecureStore.set(session.authToken, for: "gnoix_apple_idms_token")
        SecureStore.set(session.dsid, for: "gnoix_apple_dsid")
        SecureStore.set(session.email, for: "gnoix_apple_id")
        if let sk = session.sessionKey {
            SecureStore.set(sk.base64EncodedString(), for: "gnoix_apple_session_sk")
        }
        if let c = session.sessionCookie {
            SecureStore.set(c.base64EncodedString(), for: "gnoix_apple_session_c")
        }
        guard let sk = session.sessionKey, let c = session.sessionCookie
        else { return }
        let ticket = Ticket(
            appleID: session.email, dsid: session.dsid,
            authToken: session.authToken, idmsToken: session.authToken,
            sessionKeyB64: sk.base64EncodedString(),
            identityCookieB64: c.base64EncodedString(),
            updatedAt: Date().timeIntervalSince1970,
            boundMachineID: nil, boundAnisetteMode: nil,
            boundAnisetteNodeURL: session.anisetteNodeURL,
            boundAnisetteIdentifier: session.anisetteIdentifier,
            srpDerivedKeyB64: session.srpDerivedKey?.base64EncodedString(),
            srpSaltB64: session.srpSalt?.base64EncodedString(),
            srpIterations: session.srpIterations,
            srpProtocol: session.srpProtocol,
            loginAccount: session.loginAccount)
        if let data = try? JSONEncoder().encode(ticket) {
            try? LCVault.shared.store(purpose: vaultPurpose, data: data)
        }
    }

    /// host.session 丢失时恢复会话（含派生钥匙，静默重登
    /// 材料不断）。
    static func persistedSession() -> LCHostSession? {
        let ticket = loadTicket()
        let appleID = (ticket?.appleID.isEmpty == false ? ticket?.appleID : nil)
            ?? SecureStore.value(for: "gnoix_apple_id") ?? ""
        let dsid = (ticket?.dsid.isEmpty == false ? ticket?.dsid : nil)
            ?? SecureStore.value(for: "gnoix_apple_dsid") ?? ""
        let idms = (ticket?.idmsToken.isEmpty == false ? ticket?.idmsToken : nil)
            ?? SecureStore.value(for: "gnoix_apple_idms_token") ?? ""
        guard !appleID.isEmpty, !dsid.isEmpty, !idms.isEmpty else { return nil }
        let skB64 = (ticket?.sessionKeyB64.isEmpty == false
            ? ticket?.sessionKeyB64 : nil)
            ?? SecureStore.value(for: "gnoix_apple_session_sk") ?? ""
        let cB64 = (ticket?.identityCookieB64.isEmpty == false
            ? ticket?.identityCookieB64 : nil)
            ?? SecureStore.value(for: "gnoix_apple_session_c") ?? ""
        return LCHostSession(
            email: appleID, dsid: dsid, authToken: idms,
            teamID: SecureStore.value(for: "gnoix_apple_team_id"),
            certExpiry: nil,
            sessionKey: Data(base64Encoded: skB64),
            sessionCookie: Data(base64Encoded: cB64),
            anisetteNodeURL: ticket?.boundAnisetteNodeURL,
            anisetteIdentifier: ticket?.boundAnisetteIdentifier,
            srpDerivedKey: ticket?.srpDerivedKeyB64.flatMap { Data(base64Encoded: $0) },
            srpSalt: ticket?.srpSaltB64.flatMap { Data(base64Encoded: $0) },
            srpIterations: ticket?.srpIterations,
            srpProtocol: ticket?.srpProtocol,
            loginAccount: ticket?.loginAccount)
    }

    static func clear() {
        for key in keys {
            SecureStore.removeValue(for: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        LCVault.shared.remove(purpose: vaultPurpose)
        if let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(
                at: base.appendingPathComponent("GnoixAuth", isDirectory: true)
                    .appendingPathComponent("grandslam_ticket.json"))
        }
    }
}

// MARK: - 已装清单

struct LCOwnInstalledApp: Codable, Equatable {
    var bundleID: String
    var originalBundleID: String?
    var appName: String
    var version: String
    var isHostApp: Bool
    var isExternal: Bool
    var iconBase64: String?
    var installedDate: Date
    var expirationDate: Date
    var localIPAPath: String?
    var signedCertSHA1: String?
    var needsReinstall: Bool
    var isInactive: Bool
    var deactivatedDate: Date?
    var teamID: String?

    init(bundleID: String, originalBundleID: String? = nil,
         appName: String, version: String = "1.0",
         isHostApp: Bool = false, isExternal: Bool = false,
         iconBase64: String? = nil, installedDate: Date = Date(),
         expirationDate: Date = Date().addingTimeInterval(7 * 86400),
         localIPAPath: String? = nil, signedCertSHA1: String? = nil,
         needsReinstall: Bool = false, isInactive: Bool = false,
         deactivatedDate: Date? = nil, teamID: String? = nil) {
        self.bundleID = bundleID
        self.originalBundleID = originalBundleID
        self.appName = appName
        self.version = version
        self.isHostApp = isHostApp
        self.isExternal = isExternal
        self.iconBase64 = iconBase64
        self.installedDate = installedDate
        self.expirationDate = expirationDate
        self.localIPAPath = localIPAPath
        self.signedCertSHA1 = signedCertSHA1
        self.needsReinstall = needsReinstall
        self.isInactive = isInactive
        self.deactivatedDate = deactivatedDate
        self.teamID = teamID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        originalBundleID = try c.decodeIfPresent(String.self, forKey: .originalBundleID)
        appName = try c.decode(String.self, forKey: .appName)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0"
        isHostApp = try c.decodeIfPresent(Bool.self, forKey: .isHostApp) ?? false
        isExternal = try c.decodeIfPresent(Bool.self, forKey: .isExternal) ?? false
        iconBase64 = try c.decodeIfPresent(String.self, forKey: .iconBase64)
        installedDate = try c.decodeIfPresent(Date.self, forKey: .installedDate) ?? Date()
        expirationDate = try c.decodeIfPresent(Date.self, forKey: .expirationDate) ?? Date()
        localIPAPath = try c.decodeIfPresent(String.self, forKey: .localIPAPath)
        signedCertSHA1 = try c.decodeIfPresent(String.self, forKey: .signedCertSHA1)
        needsReinstall = try c.decodeIfPresent(Bool.self, forKey: .needsReinstall) ?? false
        isInactive = try c.decodeIfPresent(Bool.self, forKey: .isInactive) ?? false
        deactivatedDate = try c.decodeIfPresent(Date.self, forKey: .deactivatedDate)
        teamID = try c.decodeIfPresent(String.self, forKey: .teamID)
    }
}

enum LCOwnInstalledRegistry {
    private static let key = "LCOwnInstalledApps.v1"
    private static let legacyKey = "gnoix_sideloaded_apps_v1"
    private static let routesKey = "LCOwnAppRoutes.v1"

    /// Gnoix 残留判定：名字/bundle 带 gnoix 且不是宿主。
    static func isGnoixResidual(_ app: LCOwnInstalledApp) -> Bool {
        if app.isHostApp { return false }
        let hostID = Bundle.main.bundleIdentifier ?? ""
        if app.bundleID.caseInsensitiveCompare(hostID) == .orderedSame {
            return false
        }
        return app.appName.lowercased().contains("gnoix")
            || app.bundleID.lowercased().contains("gnoix")
            || (app.originalBundleID?.lowercased().contains("gnoix") ?? false)
    }

    static func load() -> [LCOwnInstalledApp] {
        let defaults = UserDefaults.standard
        var apps: [LCOwnInstalledApp] = []
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([LCOwnInstalledApp].self, from: data) {
            apps = decoded
        } else if let data = defaults.data(forKey: legacyKey),
                  let decoded = try? JSONDecoder().decode([LCOwnInstalledApp].self, from: data) {
            apps = decoded
        }
        // Gnoix 残留清掉并落盘，不再刷它、不再占名额。
        let cleaned = apps.filter { !isGnoixResidual($0) }
        if cleaned.count != apps.count || defaults.data(forKey: key) == nil {
            save(cleaned)
            if cleaned.count != apps.count {
                LCV22LogWrite("已清理 Gnoix 残留条目 \(apps.count - cleaned.count) 个",
                              category: .signing)
            }
        }
        return cleaned
    }

    static func save(_ apps: [LCOwnInstalledApp]) {
        if let data = try? JSONEncoder().encode(apps) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func upsert(_ app: LCOwnInstalledApp) {
        var apps = load().filter {
            $0.bundleID.caseInsensitiveCompare(app.bundleID) != .orderedSame
        }
        apps.append(app)
        save(apps)
    }

    static func updateExpiry(bundleID: String, expiry: Date) {
        var apps = load()
        var changed = false
        for i in apps.indices
        where apps[i].bundleID.caseInsensitiveCompare(bundleID) == .orderedSame {
            apps[i].expirationDate = expiry
            changed = true
        }
        if changed { save(apps) }
    }

    /// V101: 只认本机还装着的应用。桌面删掉的应用旧
    /// 记录还在清单里，刷新会卡在给不存在的应用注入
    /// 描述文件上。明确没装的：旧记录清掉，刚登记
    /// 不久（1 小时内，可能正在安装）只跳过不清；
    /// 查不了（nil）保留照常。宿主自己查不到已装
    /// 说明判定不可靠，整批不清、照旧返回。
    /// 返回 (保留清单, 本次跳过的应用名)。
    static func loadPruningUninstalled(
        hostID: String
    ) -> (apps: [LCOwnInstalledApp], skipped: [LCOwnInstalledApp]) {
        let apps = load()
        guard LCHostSignManager.isAppInstalled(bundleID: hostID) == true
        else { return (apps, []) }
        var kept: [LCOwnInstalledApp] = []
        var skipped: [LCOwnInstalledApp] = []
        var removed = 0
        for app in apps {
            if app.isHostApp
                || app.bundleID.caseInsensitiveCompare(hostID) == .orderedSame
                || LCHostSignManager.isAppInstalled(
                    bundleID: app.bundleID) != false {
                kept.append(app)
                continue
            }
            skipped.append(app)
            if Date().timeIntervalSince(app.installedDate) < 3600 {
                kept.append(app) // 刚登记，只跳过不清记录
            } else {
                removed += 1
            }
        }
        if removed > 0 {
            save(kept)
            LCV22LogWrite(
                "已清理本机未安装应用的旧记录 \(removed) 个："
                    + skipped.map { $0.appName }.joined(separator: "、"),
                category: .signing)
        }
        return (kept, skipped)
    }

    static func recordRoute(_ route: LCSigningRoute, bundleID: String) {
        var routes = UserDefaults.standard.dictionary(forKey: routesKey)
            as? [String: String] ?? [:]
        routes[bundleID] = route == .appleID ? "appleID" : "customCertificate"
        UserDefaults.standard.set(routes, forKey: routesKey)
    }

    static func route(for app: LCOwnInstalledApp) -> LCSigningRoute {
        let routes = UserDefaults.standard.dictionary(forKey: routesKey)
            as? [String: String] ?? [:]
        if let recorded = routes[app.bundleID] {
            return recorded == "customCertificate" ? .customCertificate : .appleID
        }
        if app.expirationDate.timeIntervalSinceNow > 10 * 86400 {
            return .customCertificate
        }
        return .appleID
    }
}

// MARK: - 本地通知

enum LCOwnNotify {
    static func send(title: String, body: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "lcown-\(UUID().uuidString)",
                content: content, trigger: nil)
            center.add(request)
        }
    }
}

// MARK: - 自己的刷新

enum LCOwnRefreshPhase {
    case full, preFetchOnly, injectOnly
}

@MainActor
enum LCOwnRefresh {
    private static var isRunning = false

    private struct Target {
        var name: String
        var bundleID: String
        var isHost: Bool
        var isExtension: Bool
    }

    private static var cacheDir: URL {
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("OwnRefreshProfiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func cacheURL(bundleID: String) -> URL {
        let safe = bundleID.replacingOccurrences(of: "/", with: "_")
        return cacheDir.appendingPathComponent("\(safe).mobileprovision")
    }

    /// 宿主扩展（PlugIns/*.appex）：与宿主共享主描述文件
    /// 的跳过；其余近到期（剩 ≤2 天或已过期）才续，
    /// 注入步有缓存就注入。
    private static func hostExtensionTargets(phase: LCOwnRefreshPhase) -> [Target] {
        guard let pluginsURL = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(
                at: pluginsURL, includingPropertiesForKeys: nil,
                options: .skipsHiddenFiles) else { return [] }
        let hostAppID = profileAppID(
            data: (try? Data(contentsOf: Bundle.main.bundleURL
                .appendingPathComponent("embedded.mobileprovision"))) ?? Data())
        var targets: [Target] = []
        for item in items where item.pathExtension.lowercased() == "appex" {
            let plistURL = item.appendingPathComponent("Info.plist")
            guard let plistData = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(
                    from: plistData, format: nil) as? [String: Any],
                  let extID = plist["CFBundleIdentifier"] as? String,
                  !extID.isEmpty, !extID.hasPrefix("$(") else { continue }
            let extProfile = try? Data(contentsOf: item
                .appendingPathComponent("embedded.mobileprovision"))
            if let extProfile, let hostAppID,
               profileAppID(data: extProfile) == hostAppID {
                continue // 与宿主共享主描述文件
            }
            if phase != .injectOnly {
                var expiry = extProfile.flatMap { profileExpiry(data: $0) }
                if let cached = try? Data(contentsOf: cacheURL(bundleID: extID)),
                   let cachedExpiry = profileExpiry(data: cached) {
                    expiry = max(expiry ?? .distantPast, cachedExpiry)
                }
                if let expiry, expiry.timeIntervalSinceNow > 2 * 86400 {
                    continue // 未近到期不申请（V72 口径）
                }
            } else if !FileManager.default.fileExists(
                atPath: cacheURL(bundleID: extID).path) {
                continue
            }
            targets.append(Target(
                name: item.deletingPathExtension().lastPathComponent,
                bundleID: extID, isHost: false, isExtension: true))
        }
        return targets
    }

    nonisolated static func profilePlist(data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)),
              let object = try? PropertyListSerialization.propertyList(
                from: data[start.lowerBound..<end.upperBound],
                options: [], format: nil) else { return nil }
        return object as? [String: Any]
    }

    nonisolated static func profileAppID(data: Data) -> String? {
        guard let plist = profilePlist(data: data),
              let ent = plist["Entitlements"] as? [String: Any] else { return nil }
        return ent["application-identifier"] as? String
    }

    nonisolated static func profileExpiry(data: Data) -> Date? {
        profilePlist(data: data)?["ExpirationDate"] as? Date
    }

    /// 全刷：宿主 + 在管 Apple ID 应用 + 宿主扩展（近
    /// 到期）。stage 回调报真实阶段。返回口径同旧刷新。
    static func renewAll(
        phase: LCOwnRefreshPhase,
        stage: @escaping (String) -> Void
    ) async -> (success: Bool, message: String, renewedCount: Int) {
        guard !isRunning else {
            return (false, "已有刷新/签名任务在跑，等它跑完再试。", 0)
        }
        isRunning = true
        defer { isRunning = false }

        let hostID = Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
        var targets: [Target] = []
        var seen = Set<String>()
        // V101: 只刷新本机还装着的 ID 签名应用；已删
        // 应用跳过并清旧记录，不再卡在它身上。
        let pruned = LCOwnInstalledRegistry.loadPruningUninstalled(
            hostID: hostID)
        let skippedIDs = Set(pruned.skipped.map { $0.bundleID.lowercased() })
        for app in pruned.apps
        where !app.isHostApp && !app.isInactive
            && app.bundleID.caseInsensitiveCompare(hostID) != .orderedSame
            && !skippedIDs.contains(app.bundleID.lowercased())
            && LCOwnInstalledRegistry.route(for: app) == .appleID {
            let lower = app.bundleID.lowercased()
            guard !seen.contains(lower) else { continue }
            seen.insert(lower)
            targets.append(Target(name: app.appName, bundleID: app.bundleID,
                                  isHost: false, isExtension: false))
        }
        let extensions = hostExtensionTargets(phase: phase)
        let total = targets.count + 1
        if !pruned.skipped.isEmpty {
            stage("已跳过本机未安装的应用："
                  + pruned.skipped.map { "《\($0.appName)》" }
                      .joined(separator: "、"))
        }
        stage("本次刷新共 \(total) 个应用："
              + (targets.map { "《\($0.name)》" } + ["《缝合怪》"]).joined(separator: "、")
              + "，逐个刷新…")

        // 联网步先备门户（换票含静默重登）；注入步离线。
        var portal: LCDeveloperPortal?
        var teamID: String?
        var anisette: LCAnisetteHeaders?
        var appIDs: [LCDevAppID] = []
        if phase != .injectOnly {
            guard let session = LCHostSignManager.shared.session else {
                return (false, "还没登录 Apple ID，登录后再试。", 0)
            }
            do {
                stage("正在同步登录会话…")
                let headers = try await LCAnisetteV3.shared.fetchHeaders(
                    sessionNodeURL: session.anisetteNodeURL)
                let devPortal = LCDeveloperPortal(session: session)
                let teams = try await devPortal.listTeams(anisette: headers)
                guard let team = teams.first(where: { $0.id == session.teamID })
                    ?? teams.first else {
                    return (false, "门户里没有团队，没法刷新。", 0)
                }
                portal = devPortal
                teamID = team.id
                anisette = headers
                appIDs = try await devPortal.listAppIDs(
                    teamID: team.id, anisette: headers)
            } catch {
                return (false, "刷新失败：\(error.localizedDescription)", 0)
            }
        }

        let pairing = LCGnoixJITBridge.currentPairingFile()
        if phase != .preFetchOnly {
            guard let pairing, pairing.hasValidCredentials else {
                return (false, "未导入设备配对文件，请先完成配对再刷新。", 0)
            }
        }

        var renewed = 0
        var errors: [String] = []
        let allTargets = targets
            + [Target(name: "缝合怪", bundleID: hostID,
                      isHost: true, isExtension: false)]
            + extensions
        var appIndex = 0
        for target in allTargets {
            if !target.isExtension { appIndex += 1 }
            let label = target.isExtension
                ? "正在刷新扩展《\(target.name)》…"
                : "第 \(appIndex)/\(total) 个：正在刷新《\(target.name)》…"
            stage(label)
            do {
                let profileData: Data
                var expiry: Date?
                if phase == .injectOnly {
                    guard let cached = try? Data(
                        contentsOf: cacheURL(bundleID: target.bundleID)),
                        !cached.isEmpty else {
                        throw LCHostSignError.server(
                            "未找到预存描述文件，先联网预下载")
                    }
                    profileData = cached
                    expiry = profileExpiry(data: cached)
                } else {
                    guard let portal, let teamID, let anisette else {
                        throw LCHostSignError.server("门户未就绪")
                    }
                    guard let appID = appIDs.first(where: {
                        $0.identifier.caseInsensitiveCompare(target.bundleID) == .orderedSame
                    }) else {
                        throw LCHostSignError.server(
                            "门户里没有这个 App ID（\(target.bundleID)），先 ID 签名安装一次")
                    }
                    let downloaded = try await portal.downloadProfile(
                        teamID: teamID, appIDID: appID.id, anisette: anisette)
                    profileData = downloaded.data
                    expiry = downloaded.expiry
                    try? profileData.write(to: cacheURL(bundleID: target.bundleID))
                }
                if phase == .preFetchOnly {
                    if !target.isExtension { renewed += 1 }
                    continue
                }
                guard let pairing else {
                    throw LCHostSignError.server("没有配对文件")
                }
                try await SideRemoteInstallerService.shared
                    .installProvisioningProfile(
                        profileData: profileData, pairing: pairing,
                        skipWaitForNetworkRestore: phase == .injectOnly)
                if let expiry {
                    if target.isHost {
                        UserDefaults.standard.set(
                            expiry, forKey: "LCRefreshedProfileExpiry")
                    }
                    LCOwnInstalledRegistry.updateExpiry(
                        bundleID: target.bundleID, expiry: expiry)
                }
                if !target.isExtension { renewed += 1 }
                LCV22LogWrite("刷新成功《\(target.name)》", category: .signing)
            } catch {
                if target.isExtension {
                    LCV22LogWrite("扩展刷新失败《\(target.name)》：\(error.localizedDescription)",
                                  category: .signing, level: .warning)
                } else {
                    errors.append("《\(target.name)》: \(error.localizedDescription)")
                }
            }
        }

        if errors.isEmpty {
            let message: String
            switch phase {
            case .full:
                message = renewed > 1
                    ? "全部续签成功，共 \(renewed) 个应用已延长 7 天有效期。"
                    : "《缝合怪》续签成功，有效期已延长 7 天。"
            case .preFetchOnly:
                message = "已预下载 \(renewed) 个应用的 7 天描述文件。"
            case .injectOnly:
                message = "已将 7 天描述文件注入 \(renewed) 个应用。"
            }
            return (true, message, renewed)
        }
        return (false,
                "已处理 \(renewed) 个应用，部分应用失败:\n"
                    + errors.joined(separator: "\n"),
                renewed)
    }
}
