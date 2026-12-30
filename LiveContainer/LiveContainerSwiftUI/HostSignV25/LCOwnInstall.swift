// LCOwnInstall.swift — 缝合怪 V79
// 自己的签名安装流水线（删 AutoSign 整块后接管）：
// - ID 签名安装：咱们门户（团队/设备/App ID/证书复用
//   /描述文件）+ ZSign 签名 + 配对通道装机。装自己
//   时 finalBundleID 恒为当前宿主 ID，覆盖安装进程
//   退出属正常（退出安装）。
// - p12 一键：证书 tab 同源证书 + ZSign + OTA 直装，
//   不碰配对/隧道/流量流程。
// 红线：不生成第二张证书、不吊销、客人 App Group 不
// 注入（V87 装自己多带一个空组是另一回事）、密码不落
// 日志、界面无 Gnoix 字样。

import Foundation
import UIKit
import ZIPFoundation

@MainActor
enum LCOwnInstall {
    struct IPAMeta {
        var appName: String
        var bundleID: String
        var version: String
        var extensions: [(name: String, bundleID: String, pointIdentifier: String)]
    }

    // MARK: IPA 解析（轻量读 Info.plist）

    static func inspectIPA(at url: URL) -> IPAMeta? {
        guard let archive = Archive(url: url, accessMode: .read) else { return nil }
        var meta: IPAMeta?
        var extensions: [(name: String, bundleID: String, pointIdentifier: String)] = []
        for entry in archive {
            let path = entry.path
            if path.hasPrefix("Payload/"), path.hasSuffix(".appex/Info.plist"),
               path.components(separatedBy: "/").count == 5 {
                var data = Data()
                _ = try? archive.extract(entry) { chunk in data.append(chunk) }
                let plist = (try? PropertyListSerialization.propertyList(
                    from: data, format: nil)) as? [String: Any]
                let point = ((plist?["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String) ?? ""
                extensions.append((
                    name: path.components(separatedBy: "/")[3],
                    bundleID: (plist?["CFBundleIdentifier"] as? String) ?? "",
                    pointIdentifier: point))
            }
            guard meta == nil,
                  path.hasPrefix("Payload/"),
                  path.hasSuffix(".app/Info.plist"),
                  path.components(separatedBy: "/").count == 3 else { continue }
            var data = Data()
            _ = try? archive.extract(entry) { chunk in data.append(chunk) }
            guard let plist = try? PropertyListSerialization.propertyList(
                from: data, format: nil) as? [String: Any],
                  let bundleID = plist["CFBundleIdentifier"] as? String
            else { continue }
            let name = (plist["CFBundleDisplayName"] as? String)
                ?? (plist["CFBundleName"] as? String)
                ?? url.deletingPathExtension().lastPathComponent
            meta = IPAMeta(
                appName: name, bundleID: bundleID,
                version: (plist["CFBundleShortVersionString"] as? String) ?? "1.0",
                extensions: [])
        }
        meta?.extensions = extensions.sorted { $0.name < $1.name }
        return meta
    }

    private static func stripTeamSuffix(_ bundleID: String) -> String {
        // com.foo.bar.TEAMID10 -> com.foo.bar（末段 10 位大写字母数字）
        let parts = bundleID.split(separator: ".").map(String.init)
        guard parts.count > 2, let last = parts.last,
              last.count == 10,
              last.allSatisfy({ $0.isUppercase || $0.isNumber }) else {
            return bundleID
        }
        return parts.dropLast().joined(separator: ".")
    }

    static func isHostIPA(meta: IPAMeta) -> Bool {
        let hostID = Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
        if meta.bundleID.caseInsensitiveCompare(hostID) == .orderedSame {
            return true
        }
        return stripTeamSuffix(meta.bundleID)
            .caseInsensitiveCompare(stripTeamSuffix(hostID)) == .orderedSame
            && stripTeamSuffix(hostID).lowercased().contains("livecontainer")
    }

    // MARK: 入口

    /// 控制台流水线：签名 + 装机全程填控制台状态。
    /// keepExtensionsOverride nil = ID 通道弹窗选；
    /// p12 一键传 true 不弹窗。
    static func install(
        ipaURL: URL,
        route: LCSigningRoute,
        keepExtensionsOverride: Bool?
    ) async -> (success: Bool, message: String) {
        let console = LCOwnConsole.shared
        guard !console.isProcessing else {
            return (false, "当前有任务正在执行，请稍候...")
        }
        guard let meta = inspectIPA(at: ipaURL) else {
            console.begin(appName: ipaURL.lastPathComponent)
            console.fail(message: "IPA 解析失败，文件可能损坏")
            return (false, "IPA 解析失败，文件可能损坏")
        }
        console.begin(appName: meta.appName)
        console.log(">>> 本次签名通道: \(route.title)")
        console.log(">>> 读取成功: 《\(meta.appName)》 (BundleID: \(meta.bundleID), 版本: \(meta.version))")
        let task = Task { @MainActor in
            await runPipeline(ipaURL: ipaURL, meta: meta, route: route,
                              keepExtensionsOverride: keepExtensionsOverride)
        }
        console.setPipelineTask(task)
        await task.value
        return (console.signingCompletedSuccessfully, console.statusMessage)
    }

    private static func runPipeline(
        ipaURL: URL, meta: IPAMeta, route: LCSigningRoute,
        keepExtensionsOverride: Bool?
    ) async {
        let console = LCOwnConsole.shared
        do {
            let isHost = isHostIPA(meta: meta)
            if isHost {
                console.log(">>> 识别为缝合怪自己，覆盖安装，装到一半进程退出属正常")
            }
            // 扩展选择（ID 通道照旧弹窗；p12 一键全保留）。
            var keepExtensions = keepExtensionsOverride ?? true
            if keepExtensionsOverride == nil, !meta.extensions.isEmpty {
                guard let choice = await promptExtensions(
                    appName: meta.appName, extensions: meta.extensions.map(\.name))
                else {
                    console.fail(message: "已取消安装")
                    return
                }
                keepExtensions = choice
                console.log(choice ? ">>> 保留全部扩展" : ">>> 移除全部扩展")
            }

            let signed: (url: URL, bundleID: String, expiry: Date?)
            switch route {
            case .appleID:
                signed = try await signWithAppleID(
                    ipaURL: ipaURL, meta: meta, isHost: isHost,
                    keepExtensions: keepExtensions)
            case .customCertificate:
                signed = try await signWithP12(
                    ipaURL: ipaURL, meta: meta, isHost: isHost,
                    keepExtensions: keepExtensions)
            }
            console.lastSignedPackageURL = signed.url
            console.lastSignedApp = LCLastSignedApp(
                bundleID: signed.bundleID, appName: meta.appName,
                version: meta.version)
            LCOwnInstalledRegistry.upsert(LCOwnInstalledApp(
                bundleID: signed.bundleID, originalBundleID: meta.bundleID,
                appName: meta.appName, version: meta.version,
                isHostApp: isHost,
                expirationDate: signed.expiry
                    ?? Date().addingTimeInterval(7 * 86400),
                localIPAPath: signed.url.path))
            LCOwnInstalledRegistry.recordRoute(route, bundleID: signed.bundleID)
            // V84: 本机已签只记 ID 签的；p12 签的不进
            // ID 页列表（旧版 p12 也记，299 天的 Gnoix
            // 混进来了），同 ID 旧记录一并清掉。
            if route == .appleID {
                LCDesktopSignRegistry.record(
                    name: meta.appName, bundleID: signed.bundleID,
                    originalBundleID: meta.bundleID,
                    appIDIdentifier: signed.bundleID, expiry: signed.expiry)
            } else {
                LCDesktopSignRegistry.remove(bundleID: signed.bundleID)
            }

            // 装机：p12 OTA 直装；ID 配对通道（装自己退出）。
            console.stage("正在安装到桌面…", progress: 0.85)
            switch route {
            case .customCertificate:
                LCOtaInstaller.shared.startInstall(
                    ipaURL: signed.url, bundleID: signed.bundleID,
                    appName: meta.appName, version: meta.version)
                console.succeed(message: "已发起 OTA 安装，系统弹窗点安装")
            case .appleID:
                guard let pairing = LCGnoixJITBridge.currentPairingFile(),
                      pairing.hasValidCredentials else {
                    throw LCHostSignError.server(
                        "还没有配对文件。先到 ID 页完成配对，再回来装桌面。")
                }
                if isHost {
                    console.log(">>> 正在覆盖安装缝合怪，进程即将退出，装完重新打开即可")
                    console.stage("正在覆盖安装，进程即将退出…", progress: 0.9)
                }
                try await SideRemoteInstallerService.shared.installIPA(
                    packageURL: signed.url, bundleID: signed.bundleID,
                    pairingFile: pairing
                ) { status, progress in
                    Task { @MainActor in
                        console.statusMessage = status
                        console.progress = 0.85 + progress * 0.15
                    }
                }
                console.succeed(message: "已安装到桌面")
            }
        } catch is CancellationError {
            console.fail(message: "已取消")
        } catch LCHostSignError.certificateLimitReached {
            console.certLimitReached = true
            console.fail(message: LCHostSignError.certificateLimitReached
                .errorDescription ?? "证书已满")
        } catch {
            console.fail(message: error.localizedDescription)
        }
    }

    // MARK: ID 通道签名

    private static func signWithAppleID(
        ipaURL: URL, meta: IPAMeta, isHost: Bool, keepExtensions: Bool
    ) async throws -> (url: URL, bundleID: String, expiry: Date?) {
        let console = LCOwnConsole.shared
        guard let session = LCHostSignManager.shared.session else {
            throw LCHostSignError.server(
                "先登录 Apple ID：点搜索栏右边的「登录」胶囊，登录后再用 ID 签名安装。")
        }
        console.stage("正在连接开发者门户…", progress: 0.2)
        let anisette = try await LCAnisetteV3.shared.fetchHeaders(
            sessionNodeURL: session.anisetteNodeURL)
        let portal = LCDeveloperPortal(session: session)
        let teams = try await portal.listTeams(anisette: anisette)
        guard let team = teams.first(where: { $0.id == session.teamID })
            ?? teams.first else {
            throw LCHostSignError.server("门户里没有团队，没法签名。")
        }
        // 证书：复用宿主签名证书，绝不生成第二张、不吊销。
        console.stage("正在检查签名证书…", progress: 0.3)
        let identity = try await LCCertProvisioner.ensureIdentity(
            session: session, portal: portal, team: team, anisette: anisette,
            progress: { stage in
                console.statusMessage = stage
            })
        // 设备注册（真 UDID）。
        let udid = LCGnoixJITBridge.currentPairingFile()?.udid
            ?? LCHostSignManager.hostProvisionUDID()
        if let udid, PairingFile.isValidUDIDFormat(udid) {
            let devices = try await portal.listDevices(
                teamID: team.id, anisette: anisette)
            if !devices.contains(where: {
                $0.udid.caseInsensitiveCompare(udid) == .orderedSame
            }) {
                console.stage("正在注册本机设备…", progress: 0.4)
                _ = try await portal.addDevice(
                    teamID: team.id, name: "iPhone", udid: udid,
                    anisette: anisette)
            }
        }
        let hostID = Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
        // 第三方口径照旧：基础 ID 小写 + .TEAMID，复用
        // 已注册 App ID 不烧配额；装自己恒当前宿主 ID。
        let finalBundleID = isHost ? hostID
            : Self.stripTeamSuffix(meta.bundleID).lowercased()
                + "." + team.id.uppercased()
        if !isHost,
           finalBundleID.caseInsensitiveCompare(hostID) == .orderedSame {
            throw LCHostSignError.server("Bundle ID 与缝合怪冲突，已停止防覆盖")
        }
        // 免费账号桌面活跃上限 3：新占槽位且已满时先停，
        // 不申请 App ID/profile 烧配额；覆盖已在管应用不拦。
        if !isHost {
            let installed = LCOwnInstalledRegistry.load()
            let alreadyManaged = installed.contains {
                !$0.isInactive
                    && $0.bundleID.caseInsensitiveCompare(finalBundleID) == .orderedSame
            }
            let activeIDApps = installed.filter {
                !$0.isInactive
                    && LCOwnInstalledRegistry.route(for: $0) == .appleID
            }.count
            if !alreadyManaged && activeIDApps >= 3 {
                throw LCHostSignError.server(
                    "免费 Apple ID 桌面活跃应用已满 3 个。先删掉一个不用的 ID 签名应用，再装这个；本次没有申请新的 App ID。")
            }
        }
        // App ID + 描述文件（只主应用；保留扩展共用主
        // profile，不逐个注册 App ID 烧配额）。
        console.stage("正在申请描述文件…", progress: 0.5)
        var appIDs = try await portal.listAppIDs(teamID: team.id, anisette: anisette)
        func ensureProfile(bundleID: String, name: String,
                           memoryCaps: Bool) async throws
            -> (profile: LCDevDownloadedProfile, appID: LCDevAppID) {
            var appID = appIDs.first {
                $0.identifier.caseInsensitiveCompare(bundleID) == .orderedSame
            }
            if appID == nil {
                appID = try await portal.addAppID(
                    teamID: team.id, name: name, identifier: bundleID,
                    anisette: anisette)
                appIDs.append(appID!)
            }
            if memoryCaps {
                for capability in [LCDevCapability.increasedMemoryLimit,
                                   .extendedVirtualAddressing,
                                   .increasedDebuggingMemoryLimit]
                where appID!.features[capability.key] != true {
                    try? await portal.updateAppID(
                        teamID: team.id, appIDID: appID!.id,
                        extra: [capability.key: true], anisette: anisette)
                }
            }
            let profile = try await portal.downloadProfile(
                teamID: team.id, appIDID: appID!.id, anisette: anisette)
            return (profile, appID!)
        }
        let ensured = try await ensureProfile(
            bundleID: finalBundleID, name: meta.appName, memoryCaps: isHost)
        var mainProfile = ensured.profile
        console.log(">>> 描述文件已获取（到期 \(mainProfile.expiry?.formatted(date: .abbreviated, time: .shortened) ?? "未知")）")

        // V87: 装自己时多带一个空 App Group。GestaltX 在
        // iOS 27.3+ 容器里要用一个非活跃的空组，只有一个
        // 主组时它直接拦。空组只分配、不写任何数据，容器
        // 软件不用选文件夹。分配端点整组替换，所以旧组
        // 必须一并传回；任何一步失败都只打日志照常安装，
        // 绝不因为空组把已验通的 ID 安装链搞挂。
        if isHost {
            mainProfile = await ensureExtraAppGroup(
                portal: portal, team: team, appID: ensured.appID,
                profile: mainProfile, anisette: anisette)
        }

        // 解包改 ID 嵌 profile 签名打包。
        console.stage("正在解包并签名…", progress: 0.65)
        let signedURL = try await Task.detached(priority: .userInitiated) {
            try Self.signPackage(
                ipaURL: ipaURL, finalBundleID: finalBundleID,
                originalBundleID: meta.bundleID,
                keepExtensions: keepExtensions,
                stripPacketTunnelExtensions: true,
                p12Data: identity.p12Data, password: identity.password,
                mainProfileData: mainProfile.data,
                extensionProfiles: [:])
        }.value
        return (signedURL, finalBundleID, mainProfile.expiry)
    }

    /// V87: 给宿主 App ID 确保多一个空 App Group，返回带
    /// 空组的新描述文件；加不上就原样返回旧描述文件。
    private static func ensureExtraAppGroup(
        portal: LCDeveloperPortal, team: LCDevTeam,
        appID: LCDevAppID, profile: LCDevDownloadedProfile,
        anisette: LCAnisetteHeaders
    ) async -> LCDevDownloadedProfile {
        let console = LCOwnConsole.shared
        let extraIdentifier =
            "group.com.kdt.livecontainer.extra.\(team.id.uppercased())"
        func groups(of profile: LCDevDownloadedProfile) -> [String] {
            profile.entitlements["com.apple.security.application-groups"]
                as? [String] ?? []
        }
        let current = groups(of: profile)
        if current.contains(where: {
            $0.caseInsensitiveCompare(extraIdentifier) == .orderedSame
        }) {
            console.log(">>> 空 App Group 已在描述文件里")
            return profile
        }
        do {
            // App Groups 权限开关没开先开（开了重复开无害）。
            if appID.features[LCDevCapability.appGroups.key] != true {
                try? await portal.updateAppID(
                    teamID: team.id, appIDID: appID.id,
                    extra: [LCDevCapability.appGroups.key: true],
                    anisette: anisette)
            }
            var allGroups = try await portal.listGroups(
                teamID: team.id, anisette: anisette)
            if !allGroups.contains(where: {
                $0.identifier.caseInsensitiveCompare(extraIdentifier)
                    == .orderedSame
            }) {
                console.stage("正在注册空 App Group…", progress: 0.55)
                try await portal.addGroup(
                    teamID: team.id, name: "LiveContainer Extra",
                    identifier: extraIdentifier, anisette: anisette)
                allGroups = try await portal.listGroups(
                    teamID: team.id, anisette: anisette)
            }
            // 旧组一个都不能丢：描述文件里的组在门户列表里
            // 对不上就停手，不拿主组冒险。
            var groupIDs: [String] = []
            for identifier in current {
                guard let match = allGroups.first(where: {
                    $0.identifier.caseInsensitiveCompare(identifier)
                        == .orderedSame
                }), !match.id.isEmpty else {
                    console.log(">>> 空 App Group 没加上：旧组 \(identifier) 在门户里对不上，照常安装")
                    return profile
                }
                groupIDs.append(match.id)
            }
            guard let extra = allGroups.first(where: {
                $0.identifier.caseInsensitiveCompare(extraIdentifier)
                    == .orderedSame
            }), !extra.id.isEmpty else {
                console.log(">>> 空 App Group 没加上：注册后回查不到，照常安装")
                return profile
            }
            groupIDs.append(extra.id)
            try await portal.assignGroups(
                teamID: team.id, appIDID: appID.id,
                groupIDs: groupIDs, anisette: anisette)
            let updated = try await portal.downloadProfile(
                teamID: team.id, appIDID: appID.id, anisette: anisette)
            let updatedGroups = groups(of: updated)
            let keptAll = current.allSatisfy { old in
                updatedGroups.contains {
                    $0.caseInsensitiveCompare(old) == .orderedSame
                }
            }
            guard keptAll, updatedGroups.contains(where: {
                $0.caseInsensitiveCompare(extraIdentifier) == .orderedSame
            }) else {
                console.log(">>> 空 App Group 没进描述文件（现有组 \(updatedGroups.count) 个），照常安装")
                return profile
            }
            console.log(">>> 空 App Group 已加上（共 \(updatedGroups.count) 个组）")
            return updated
        } catch {
            console.log(">>> 空 App Group 没加上（\(error.localizedDescription)），照常安装")
            return profile
        }
    }

    // MARK: p12 通道签名

    private static func signWithP12(
        ipaURL: URL, meta: IPAMeta, isHost: Bool, keepExtensions: Bool
    ) async throws -> (url: URL, bundleID: String, expiry: Date?) {
        let console = LCOwnConsole.shared
        let certs = LCCertSignKeychain.loadAll()
        guard let cert = certs.first(where: {
            $0.isWildcard
                || $0.provisionBundleID.caseInsensitiveCompare(meta.bundleID) == .orderedSame
        }) ?? certs.first else {
            throw LCHostSignError.server(
                "还没导入 p12 证书。先到「证书」页导入 p12 与描述文件，再用 p12 一键签名安装。")
        }
        console.stage("正在用 p12 证书签名…", progress: 0.5)
        // V83: 一键保持应用原 Bundle ID，不再默认改成
        // 证书描述文件的 ID（与证书 tab 项目默认一致，
        // 那边要改需手动点「使用证书的 Bundle ID」）。
        let finalBundleID = meta.bundleID
        if !cert.isWildcard,
           cert.provisionBundleID.caseInsensitiveCompare(meta.bundleID) != .orderedSame {
            console.log(">>> 保持原 Bundle ID \(meta.bundleID)（证书描述文件 ID 为 \(cert.provisionBundleID)，不自动改）")
        }
        let signedURL = try await Task.detached(priority: .userInitiated) {
            try Self.signPackage(
                ipaURL: ipaURL, finalBundleID: finalBundleID,
                originalBundleID: meta.bundleID,
                keepExtensions: keepExtensions,
                stripPacketTunnelExtensions: !Self.profileAllowsPacketTunnel(cert.provisionData),
                p12Data: cert.p12Data, password: cert.password,
                mainProfileData: cert.provisionData,
                extensionProfiles: [:])
        }.value
        return (signedURL, finalBundleID, cert.provisionExpiry)
    }

    nonisolated private static func profileAllowsPacketTunnel(_ data: Data) -> Bool {
        guard let plist = LCOwnRefresh.profilePlist(data: data),
              let entitlements = plist["Entitlements"] as? [String: Any]
        else { return false }
        let values = entitlements["com.apple.developer.networking.networkextension"]
        if let list = values as? [String] {
            return list.contains { $0.contains("packet-tunnel") }
        }
        if let value = values as? String {
            return value.contains("packet-tunnel")
        }
        return false
    }

    // MARK: 打包签名（后台线程）

    nonisolated private static func signPackage(
        ipaURL: URL, finalBundleID: String, originalBundleID: String,
        keepExtensions: Bool, stripPacketTunnelExtensions: Bool = false,
        p12Data: Data, password: String,
        mainProfileData: Data, extensionProfiles: [String: Data]
    ) throws -> URL {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("LCOwnSign-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let extractDir = work.appendingPathComponent("extract", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        try fm.unzipItem(at: ipaURL, to: extractDir)
        let payload = extractDir.appendingPathComponent("Payload", isDirectory: true)
        guard let appName = (try? fm.contentsOfDirectory(atPath: payload.path))?
            .first(where: { $0.hasSuffix(".app") }) else {
            throw LCHostSignError.server("IPA 里找不到 Payload/*.app")
        }
        let appURL = payload.appendingPathComponent(appName, isDirectory: true)

        // 主 Info.plist 改 Bundle ID。
        try rewriteBundleID(appURL: appURL, from: originalBundleID, to: finalBundleID)

        // 扩展：保留则改 ID 前缀+嵌 profile（有专属用专属，
        // 没有共用主 profile）；不保留整目录删。Watch 删。
        let plugInsURL = appURL.appendingPathComponent("PlugIns")
        if fm.fileExists(atPath: plugInsURL.path) {
            if keepExtensions {
                let exts = (try? fm.contentsOfDirectory(
                    atPath: plugInsURL.path))?.filter { $0.hasSuffix(".appex") } ?? []
                for ext in exts {
                    let extURL = plugInsURL.appendingPathComponent(ext)
                    let extPlist = readPlist(extURL.appendingPathComponent("Info.plist"))
                    let point = ((extPlist?["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String) ?? ""
                    if stripPacketTunnelExtensions,
                       point == "com.apple.networkextension.packet-tunnel" {
                        try? fm.removeItem(at: extURL)
                        continue
                    }
                    if let plist = extPlist,
                       let extID = plist["CFBundleIdentifier"] as? String {
                        let suffix: String
                        if extID.lowercased().hasPrefix(originalBundleID.lowercased() + ".") {
                            suffix = String(extID.dropFirst(originalBundleID.count + 1))
                        } else {
                            suffix = ext.replacingOccurrences(of: ".appex", with: "")
                                .lowercased()
                        }
                        try rewriteBundleID(
                            appURL: extURL, from: extID,
                            to: "\(finalBundleID).\(suffix)")
                    }
                    if let executable = extPlist?["CFBundleExecutable"] as? String {
                        try? fm.setAttributes(
                            [.posixPermissions: 0o755],
                            ofItemAtPath: extURL.appendingPathComponent(executable).path)
                    }
                    let profile = extensionProfiles[ext] ?? mainProfileData
                    try profile.write(
                        to: extURL.appendingPathComponent("embedded.mobileprovision"),
                        options: .atomic)
                }
            } else {
                try? fm.removeItem(at: plugInsURL)
            }
        }
        try? fm.removeItem(at: appURL.appendingPathComponent("Watch"))
        try? fm.removeItem(at: appURL.appendingPathComponent("Extensions"))

        try mainProfileData.write(
            to: appURL.appendingPathComponent("embedded.mobileprovision"),
            options: .atomic)
        // 清旧签名。
        if let enumerator = fm.enumerator(
            at: appURL, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]) {
            var sigURLs: [URL] = []
            for case let itemURL as URL in enumerator
            where itemURL.lastPathComponent == "_CodeSignature"
                || itemURL.lastPathComponent == "SC_Info" {
                sigURLs.append(itemURL)
            }
            for sigURL in sigURLs { try? fm.removeItem(at: sigURL) }
        }
        let credsDir = work.appendingPathComponent("creds", isDirectory: true)
        try fm.createDirectory(at: credsDir, withIntermediateDirectories: true)
        let p12URL = credsDir.appendingPathComponent("cert.p12")
        let provisionURL = credsDir.appendingPathComponent("cert.mobileprovision")
        try p12Data.write(to: p12URL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try mainProfileData.write(to: provisionURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try ZSignBridge.signAppFolder(
            appURL.path, p12Path: p12URL.path, password: password,
            provisionPath: provisionURL.path, bundleId: finalBundleID)

        let outputDir = fm.urls(for: .applicationSupportDirectory,
                                in: .userDomainMask).first!
            .appendingPathComponent("OwnSignedIPAs", isDirectory: true)
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let outputURL = outputDir.appendingPathComponent(
            "\(finalBundleID)-signed.ipa")
        try? fm.removeItem(at: outputURL)
        try fm.zipItem(at: extractDir, to: outputURL, shouldKeepParent: false,
                       compressionMethod: .none)
        return outputURL
    }

    nonisolated private static func readPlist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(
            from: data, format: nil)) as? [String: Any]
    }

    nonisolated private static func rewriteBundleID(
        appURL: URL, from oldID: String, to newID: String
    ) throws {
        let infoURL = appURL.appendingPathComponent("Info.plist")
        guard var info = readPlist(infoURL) else {
            throw LCHostSignError.server("Info.plist 读取失败")
        }
        info["CFBundleIdentifier"] = newID
        let data = try PropertyListSerialization.data(
            fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: infoURL, options: .atomic)
        _ = oldID
    }

    // MARK: 扩展选择弹窗

    private static func promptExtensions(
        appName: String, extensions: [String]
    ) async -> Bool? {
        // 等前置弹窗收起再弹，免第一次被吞（V69 口径）。
        try? await Task.sleep(nanoseconds: 600_000_000)
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard let top = topViewController() else {
                    continuation.resume(returning: false)
                    return
                }
                let alert = UIAlertController(
                    title: "应用包含扩展组件",
                    message: "《\(appName)》包含 \(extensions.count) 个扩展组件。保留扩展将共用主应用描述文件；VPN packet-tunnel 扩展在 ID 通道会自动移除；移除后小组件、分享等扩展功能将不可用。",
                    preferredStyle: .alert)
                var resumed = false
                let finish: (Bool?) -> Void = { value in
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: value)
                }
                alert.addAction(UIAlertAction(title: "保留全部扩展", style: .default) { _ in
                    finish(true)
                })
                alert.addAction(UIAlertAction(title: "移除全部扩展", style: .destructive) { _ in
                    finish(false)
                })
                alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                    finish(nil)
                })
                top.present(alert, animated: true)
            }
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        var top = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }?
            .rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
