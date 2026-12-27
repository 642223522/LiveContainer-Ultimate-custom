// LCDesktopSignPipeline.swift — 缝合怪 V43（装机通道 V48 改）
// ID 签名安装 + 手动刷新共用流水线：
//   解包 IPA（或复制宿主 .app）→ 门户 ensure（LCDevEnsure）→
//   改 bundleID / 写 embedded.mobileprovision → 桌面签名
//   （codesign signBundleForDesktop，逐 executable identifier +
//   描述文件 entitlements）→ ZIPFoundation 打包 IPA → 装机：
//   优先 AFC 上传 + installation_proxy（SideRemoteInstallerService
//   .installIPA，走已建立的隧道/Lockdown 通道，宿主被杀安装仍能
//   完成）；无配对或 AFC 失败（明说错误码）回退 OTA 本地安装
//   （LCOtaInstaller，流量版 semiLocal，带后台保活）。
// 临时目录独立（tmp/LCDesktopSign-<uuid>），不撞容器安装的
// tmp/Payload。带阶段进度与日志；不记密码/票据/证书内容/UDID。
// 未真机验证：整链按历史 OTA（V19 真机通）+ 门户（V42）+
// codesign 现有签名核拼装，首测须真机验（见交付报告）。

import Foundation
import Security
import ZIPFoundation

/// codesign/CodeSigner.h 不在 Swift bridging header 里，用
/// @_silgen_name 声明 C 桥（实现见 CodeSigner.m
/// LCSignBundleForDesktop），不扩大 bridging header。
@_silgen_name("LCSignBundleForDesktop")
private func LCSignBundleForDesktop(
    _ appURL: NSURL,
    _ key: NSData?,
    _ pass: NSString?,
    _ identifiers: NSDictionary,
    _ entitlements: NSDictionary,
    _ completionHandler: @convention(block) (Bool, NSError?) -> Void
) -> Progress

struct LCDesktopSignResult {
    let expiry: Date?
    let teamID: String
    let bundleID: String
    let appName: String
}

enum LCDesktopSignPipeline {

    // MARK: 入口

    /// ID 签名安装：选中的 IPA 用当前 ID 团队签名装到桌面。
    struct IPAInspection {
        let name: String
        let bundleID: String
        let extensions: [(name: String, bundleID: String)]
    }

    /// 选 IPA 后先看一眼（名字/扩展），给安装选项窗用。
    static func inspectIPA(at sourceURL: URL) async throws -> IPAInspection {
        let fm = FileManager.default
        let workDir = try makeWorkDir()
        defer { try? fm.removeItem(at: workDir) }
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
        let ipaCopy = workDir.appendingPathComponent("input.ipa")
        try fm.copyItem(at: sourceURL, to: ipaCopy)
        let extractDir = workDir.appendingPathComponent("extract", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let rc = await Task.detached(priority: .userInitiated) {
            extract(ipaCopy.path, extractDir.path,
                    Progress.discreteProgress(totalUnitCount: 100))
        }.value
        guard rc == 0,
              let appURL = try findApp(
                in: extractDir.appendingPathComponent("Payload", isDirectory: true))
        else { throw LCHostSignError.server("IPA 读不了，换个文件再试") }
        let main = try readBundleInfo(at: appURL)
        let exts = try readExtensions(of: appURL)
        return IPAInspection(name: main.name, bundleID: main.bundleID,
                             extensions: exts.map { ($0.name, $0.bundleID) })
    }

    static func installIPA(at sourceURL: URL,
                           session: LCHostSession,
                           anisette: LCAnisetteHeaders,
                           options: LCIDSignOptions = LCIDSignOptions(),
                           progress: @escaping LCStageProgress) async throws -> LCDesktopSignResult {
        let fm = FileManager.default
        let workDir = try makeWorkDir()
        do {
            await progress("正在解包 IPA…")
            LCV22LogWrite("ID 签名安装：开始 \(sourceURL.lastPathComponent)", category: .signing)
            // 文件选择器 asCopy 已拷贝；仍做 security-scope 兜底。
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
            let ipaCopy = workDir.appendingPathComponent("input.ipa")
            try fm.copyItem(at: sourceURL, to: ipaCopy)

            let extractDir = workDir.appendingPathComponent("extract", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            let ipaPath = ipaCopy.path
            let extractPath = extractDir.path
            let rc = await Task.detached(priority: .userInitiated) {
                extract(ipaPath, extractPath, Progress.discreteProgress(totalUnitCount: 100))
            }.value
            guard rc == 0 else {
                throw LCHostSignError.server("IPA 解包失败（\(rc)），文件可能不是有效的 IPA")
            }
            let payloadDir = extractDir.appendingPathComponent("Payload", isDirectory: true)
            guard let appURL = try findApp(in: payloadDir) else {
                throw LCHostSignError.server("IPA 里找不到 Payload/*.app，不是有效的 IPA")
            }
            try checkCancellation()
            return try await signAndInstall(
                appURL: appURL, payloadDir: payloadDir, workDir: workDir,
                session: session, anisette: anisette,
                strategy: .appendTeamSuffix, owner: .appList,
                options: options, progress: progress)
        } catch {
            try? fm.removeItem(at: workDir)
            throw error
        }
    }

    /// 手动刷新（V50 照 Gnoix）：证书/App ID 没变时只向门户拉
    /// 新描述文件、misagent 原地换，不重签不重装不退进程，
    /// 天数立即更新。证书变了/无配对/misagent 失败才走旧的
    /// 重签覆盖安装。
    static func refreshHost(session: LCHostSession,
                            anisette: LCAnisetteHeaders,
                            progress: @escaping LCStageProgress) async throws -> LCRefreshOutcome {
        if let outcome = try await refreshProfileOnly(
            session: session, anisette: anisette, progress: progress) {
            return outcome
        }
        let fm = FileManager.default
        let workDir = try makeWorkDir()
        do {
            await progress("正在复制当前应用…")
            LCV22LogWrite("ID 手动刷新：复制宿主 bundle 重签", category: .signing)
            let payloadDir = workDir.appendingPathComponent("Payload", isDirectory: true)
            try fm.createDirectory(at: payloadDir, withIntermediateDirectories: true)
            let hostURL = Bundle.main.bundleURL
            let appURL = payloadDir.appendingPathComponent(hostURL.lastPathComponent, isDirectory: true)
            try fm.copyItem(at: hostURL, to: appURL)
            try checkCancellation()
            let result = try await signAndInstall(
                appURL: appURL, payloadDir: payloadDir, workDir: workDir,
                session: session, anisette: anisette,
                strategy: .exact, owner: .hostSign, progress: progress)
            // 描述文件没带到期时 expiry 为 nil：已交给系统安装，
            // 管理器保留旧 certExpiry，剩余天数以胶囊读到的
            // embedded.mobileprovision 为准，不编数。
            return LCRefreshOutcome(expiry: result.expiry, teamID: result.teamID)
        } catch {
            // signAndInstall 成功时 workDir 已清理或交给 OTA 清理；
            // 失败路径在这里清（重复删无害）。
            try? fm.removeItem(at: workDir)
            throw error
        }
    }

    /// 只换描述文件刷新（V52 精简）：证书/App ID 没变就不查
    /// ensure（设备/App ID/扩展逐个确认全跳过），直接拉新
    /// 描述文件安装，步骤拉取→安装→完成。返回 nil = 条件
    /// 不满足（无团队/门户找不到 App ID/证书变了/无配对），
    /// 调用方走重装；misagent 真失败抛真实错误。
    private static func refreshProfileOnly(session: LCHostSession,
                                           anisette: LCAnisetteHeaders,
                                           progress: @escaping LCStageProgress) async throws -> LCRefreshOutcome? {
        let hostURL = Bundle.main.bundleURL
        let main = try readBundleInfo(at: hostURL)
        let extensions = try readExtensions(of: hostURL)
        guard let teamID = session.teamID
                ?? LCHostSignManager.hostProvisionTeamID() else {
            return nil
        }
        guard let pairing = await MainActor.run(body: { LCGnoixJITBridge.currentPairingFile() }),
              SideFFI.isIDeviceLoaded else {
            LCV22LogWrite("描述文件刷新：无可用配对，走重签覆盖安装", category: .signing, level: .warning)
            return nil
        }
        // 拉取：一次列 App ID 映射 identifier→id，主+扩展
        // 描述文件直接下载，不逐个 ensure。
        await progress("正在拉取新描述文件…")
        let portal = LCDeveloperPortal(session: session)
        let appIDs = try await portal.listAppIDs(teamID: teamID, anisette: anisette)
        func profile(for bundleID: String) async throws -> LCDevDownloadedProfile? {
            guard let appID = appIDs.first(where: { $0.identifier == bundleID })
            else { return nil }
            return try await portal.downloadProfile(
                teamID: teamID, appIDID: appID.id, anisette: anisette)
        }
        guard let mainProfile = try await profile(for: main.bundleID) else {
            LCV22LogWrite("描述文件刷新：门户找不到主 App ID，走重签覆盖安装", category: .signing, level: .warning)
            return nil
        }
        var profiles = [mainProfile.data]
        for ext in extensions {
            if let extProfile = try await profile(for: ext.bundleID) {
                profiles.append(extProfile.data)
            }
        }
        // 证书没变才只换描述文件：新旧描述文件
        // DeveloperCertificates 序列号一致才原地换。
        func serial(ofPlist plist: [String: Any]?) -> String? {
            (plist?["DeveloperCertificates"] as? [Data])?.first
                .flatMap { SecCertificateCreateWithData(nil, $0 as CFData) }
                .flatMap { SecCertificateCopySerialNumberData($0, nil) as Data? }
                .map { $0.map { String(format: "%02X", $0) }.joined() }
        }
        let currentSerial = serial(ofPlist: LCHostSignManager.hostProvisionPlist())
        let newSerial = serial(ofPlist: Self.profilePlist(mainProfile.data))
        guard LCCertProvisioner.normalizedSerial(currentSerial) != nil,
              LCCertProvisioner.normalizedSerial(currentSerial)
                == LCCertProvisioner.normalizedSerial(newSerial) else {
            LCV22LogWrite("描述文件刷新：证书已变（或读不到当前证书），走重签覆盖安装", category: .signing, level: .warning)
            return nil
        }
        await progress("正在安装新描述文件…")
        try await Task.detached(priority: .userInitiated) {
            try SideRemoteInstallerService.shared.installProfiles(profiles, pairing: pairing)
        }.value
        LCDesktopSignRegistry.record(
            name: main.name, bundleID: main.bundleID,
            originalBundleID: main.bundleID,
            appIDIdentifier: appIDs.first { $0.identifier == main.bundleID }?.id ?? "",
            expiry: mainProfile.expiry,
            iconData: Self.appIconData(at: hostURL))
        if let expiry = mainProfile.expiry {
            UserDefaults.standard.set(expiry, forKey: "LCRefreshedProfileExpiry")
        }
        LCRefreshHistory.record(
            appName: main.name, bundleID: main.bundleID,
            newExpiry: mainProfile.expiry)
        LCV22LogWrite("描述文件刷新完成：\(profiles.count) 张原地换好，新到期 \(mainProfile.expiry.map { "\($0)" } ?? "未知")，未重装未退出", category: .signing)
        await progress("刷新完成")
        return LCRefreshOutcome(expiry: mainProfile.expiry, teamID: teamID)
    }

    private static func profilePlist(_ data: Data) -> [String: Any]? {
        guard let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else { return nil }
        let plistText = String(text[start.lowerBound..<end.upperBound])
        return (try? PropertyListSerialization.propertyList(
            from: Data(plistText.utf8), format: nil)) as? [String: Any]
    }

    // MARK: 共用后半链

    private struct BundleInfo {
        let url: URL
        let bundleID: String
        let name: String
        let version: String
        let executableName: String
    }

    private static func signAndInstall(appURL: URL, payloadDir: URL, workDir: URL,
                                       session: LCHostSession,
                                       anisette: LCAnisetteHeaders,
                                       strategy: LCDevEnsure.IdentifierStrategy,
                                       owner: LCOtaOwner,
                                       options: LCIDSignOptions = LCIDSignOptions(),
                                       progress: @escaping LCStageProgress) async throws -> LCDesktopSignResult {
        let fm = FileManager.default
        await progress("正在读取应用信息…")
        let main = try readBundleInfo(at: appURL)
        var extensions = try readExtensions(of: appURL)
        // V52 扩展保留选项真生效：移除全部/只留选中的，
        // 被移除的 appex 目录直接删掉。
        if strategy == .appendTeamSuffix {
            let kept: [BundleInfo]
            switch options.extensionMode {
            case .keepShared: kept = extensions
            case .keepSelected:
                kept = extensions.filter { options.keptExtensionIDs.contains($0.bundleID) }
            case .removeAll: kept = []
            }
            for ext in extensions where !kept.contains(where: { $0.bundleID == ext.bundleID }) {
                try? fm.removeItem(at: ext.url)
                LCV22LogWrite("ID 签名：按选项移除扩展 \(ext.bundleID)", category: .signing)
            }
            extensions = kept
        }
        LCV22LogWrite("ID 签名：\(main.name)（\(main.bundleID) v\(main.version)），扩展 \(extensions.count) 个",
                      category: .signing)

        // FairPlay 加密包（App Store 原包）重签也跑不起来，明说。
        if fm.fileExists(atPath: appURL.appendingPathComponent("SC_Info").path) {
            throw LCHostSignError.server("这个包带 FairPlay 加密（App Store 原包），ID 签名装了也打不开，换解密包再试")
        }

        let ensured = try await LCDevEnsure.ensure(
            session: session, anisette: anisette,
            mainOriginalBundleID: main.bundleID, mainName: main.name,
            extensions: extensions.map {
                LCDevEnsure.ExtensionRequest(originalBundleID: $0.bundleID, name: $0.name)
            },
            strategy: strategy,
            sharedExtensionProfile: options.extensionMode == .keepShared,
            progress: progress)
        try checkCancellation()

        await progress("正在改包（bundle ID / 描述文件）…")
        try prepareBundle(appURL: appURL, main: main, extensions: extensions,
                          ensured: ensured, options: options)

        await progress("正在签名…")
        let (identifiers, entitlements) = try signingMaps(
            appURL: appURL, main: main, extensions: extensions, ensured: ensured)
        try await sign(appURL: appURL, identity: ensured.identity,
                       identifiers: identifiers, entitlements: entitlements,
                       progress: progress)
        try checkCancellation()

        await progress("正在打包 IPA…")
        let signedIPA = workDir.appendingPathComponent("signed.ipa")
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.zipItem(
                at: payloadDir, to: signedIPA, shouldKeepParent: true,
                compressionMethod: .deflate)
        }.value
        let sizeMB = ((try? fm.attributesOfItem(atPath: signedIPA.path)[.size] as? NSNumber)?
            .int64Value ?? 0) / 1_048_576
        LCV22LogWrite("ID 签名：打包完成 \(sizeMB) MB，开始装机（\(ensured.bundleID)）",
                      category: .signing)

        // 已签登记提前到装机前：宿主自刷新走 AFC 时旧进程会被
        // 系统退出（Gnoix 自更新口径，正常交接），装机后代码
        // 可能根本跑不到。OTA 本就是交出去就不管，语义不变。
        LCDesktopSignRegistry.record(
            name: main.name, bundleID: ensured.bundleID,
            originalBundleID: main.bundleID,
            appIDIdentifier: ensured.appID.identifier,
            expiry: ensured.profile.expiry,
            iconData: Self.appIconData(at: appURL))

        // 装机通道（V48）：优先 AFC + installation_proxy。
        // exact = 装自己（手动刷新）：installIPA 内按宿主自更新
        // 口径退后台/退进程等系统覆盖，回调可能等不到就被杀，
        // 属预期；appendTeamSuffix = 装别的 IPA，正常等回调。
        let isHostApp = strategy == .exact
        let pairing = await MainActor.run { LCGnoixJITBridge.currentPairingFile() }
        var installedViaTunnel = false
        if let pairing, SideFFI.isIDeviceLoaded {
            do {
                LCV22LogWrite("AFC 装机：优先隧道通道（\(isHostApp ? "宿主自刷新" : "桌面安装")，\(ensured.bundleID)，\(sizeMB) MB）",
                              category: .signing)
                await progress(isHostApp
                    ? "正在通过隧道覆盖安装，应用会自动退后台，装完从桌面重开…"
                    : "正在通过隧道安装到桌面…")
                try await SideRemoteInstallerService.shared.installIPA(
                    packageURL: signedIPA, bundleID: ensured.bundleID,
                    pairingFile: pairing
                ) { stage, _ in
                    Task { await progress(stage) }
                }
                installedViaTunnel = true
                LCV22LogWrite("AFC 装机完成：\(main.name)（\(ensured.bundleID)）",
                              category: .signing)
                try? fm.removeItem(at: workDir)
            } catch {
                // 失败明说真实错误码，再回退 OTA（不记 UDID/票据/证书）。
                let detail: String
                if let ffi = error as? SideRemoteInstallerService.FFIError {
                    detail = "code=\(ffi.code) sub=\(ffi.subCode)：\(ffi.message)"
                } else {
                    detail = error.localizedDescription
                }
                LCV22LogWrite("AFC 装机失败（\(detail)）\(isHostApp ? "，回退 OTA semiLocal" : "，不回退 OTA（装别的 IPA 不退本体），停窗报错可重试")",
                              category: .signing, level: .warning)
                if !isHostApp {
                    try? fm.removeItem(at: workDir)
                    throw LCHostSignError.server("隧道装机失败：\(detail)。没装上，本体没退出；确认隧道/配对后点重试。")
                }
                await progress("隧道装机失败，回退 OTA 安装…")
            }
        } else if !isHostApp {
            try? fm.removeItem(at: workDir)
            throw LCHostSignError.server("装到桌面需要隧道配对（\(pairing == nil ? "还没导入配对文件" : "IDevice.framework 未加载")），已停止，没走 OTA 退出本体。导入配对后重试。")
        } else {
            LCV22LogWrite("AFC 装机跳过：\(pairing == nil ? "无可用配对" : "IDevice.framework 未加载")，走 OTA semiLocal",
                          category: .signing, level: .warning)
        }

        if !installedViaTunnel {
            await progress("正在交给系统安装…")
            await MainActor.run {
                LCOtaInstaller.shared.startInstall(
                    ipaURL: signedIPA, bundleID: ensured.bundleID,
                    appName: main.name, version: main.version,
                    mode: .semiLocal, owner: owner, cleanupDirectory: workDir)
            }
        }
        return LCDesktopSignResult(expiry: ensured.profile.expiry,
                                   teamID: ensured.team.id,
                                   bundleID: ensured.bundleID,
                                   appName: main.name)
    }

    /// 应用图标数据（Info.plist CFBundleIcons 主图标，取最大
    /// 的一个文件；Assets.car 里的拿不到返回 nil 用占位）。
    static func appIconData(at appURL: URL) -> Data? {
        let fm = FileManager.default
        var names: [String] = []
        if let data = try? Data(contentsOf: appURL.appendingPathComponent("Info.plist")),
           let dict = try? PropertyListSerialization.propertyList(
               from: data, options: [], format: nil) as? [String: Any] {
            let icons = (dict["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
            names = icons?["CFBundleIconFiles"] as? [String] ?? []
            if let single = dict["CFBundleIconFile"] as? String { names.append(single) }
        }
        var best: Data?
        for name in names {
            for candidate in [name, name + ".png", name + "@2x.png", name + "@3x.png"] {
                if let data = try? Data(contentsOf: appURL.appendingPathComponent(candidate)),
                   data.count > (best?.count ?? 0), data.count < 2_000_000 {
                    best = data
                }
            }
        }
        if best == nil,
           let files = try? fm.contentsOfDirectory(atPath: appURL.path) {
            for file in files where file.lowercased().hasPrefix("appicon") && file.hasSuffix(".png") {
                if let data = try? Data(contentsOf: appURL.appendingPathComponent(file)),
                   data.count > (best?.count ?? 0), data.count < 2_000_000 {
                    best = data
                }
            }
        }
        return best
    }

    // MARK: 改包

    /// 改主 app + appex 的 CFBundleIdentifier、写各自的
    /// embedded.mobileprovision、删旧 _CodeSignature（资源封印
    /// 与新 Info.plist/描述文件必然对不上，留着必挂；桌面签名
    /// 只签 Mach-O 不重封资源，与 AltStore 类重签同口径）、
    /// 删 Watch app（需独立 App ID，本链未接，留着会整包装不上）。
    private static func prepareBundle(appURL: URL, main: BundleInfo,
                                      extensions: [BundleInfo],
                                      ensured: LCEnsuredApp,
                                      options: LCIDSignOptions = LCIDSignOptions()) throws {
        let fm = FileManager.default
        try rewriteBundleID(at: appURL, to: ensured.bundleID,
                            customName: options.customName)
        try ensured.profile.data.write(
            to: appURL.appendingPathComponent("embedded.mobileprovision"))
        for ext in extensions {
            guard let ensuredExt = ensured.extensions.first(where: {
                $0.originalBundleID == ext.bundleID
            }) else { continue }
            try rewriteBundleID(at: ext.url, to: ensuredExt.bundleID)
            try ensuredExt.profile.data.write(
                to: ext.url.appendingPathComponent("embedded.mobileprovision"))
        }
        let watchDir = appURL.appendingPathComponent("Watch", isDirectory: true)
        if options.removeWatchApp, fm.fileExists(atPath: watchDir.path) {
            try? fm.removeItem(at: watchDir)
            LCV22LogWrite("ID 签名：已移除 Watch app（本链未接手表 App ID）",
                          category: .signing, level: .warning)
        }
        if let enumerator = fm.enumerator(at: appURL, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "_CodeSignature" {
                try? fm.removeItem(at: url)
                enumerator.skipDescendants()
            }
        }
    }

    private static func rewriteBundleID(at bundleURL: URL, to newID: String,
                                        customName: String = "") throws {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: plistURL)
        guard var dict = try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any] else {
            throw LCHostSignError.server("\(bundleURL.lastPathComponent) 的 Info.plist 读不了")
        }
        dict["CFBundleIdentifier"] = newID
        if !customName.isEmpty {
            dict["CFBundleDisplayName"] = customName
            dict["CFBundleName"] = customName
        }
        let out = try PropertyListSerialization.data(
            fromPropertyList: dict, format: .binary, options: 0)
        try out.write(to: plistURL)
    }

    /// 逐 executable 的 identifier / entitlements 映射（键为
    /// 文件绝对路径，codesign 侧按符号链接归一后查）：
    /// 主 app / appex 用新 bundle ID + 各自描述文件
    /// entitlements（逐字，不自造权限）；framework 用其
    /// Info.plist 的 CFBundleIdentifier、无 entitlements；
    /// 其余 Mach-O（散装 dylib）由 codesign 用文件名作
    /// identifier。App Groups 分配未接（assignApplicationGroup
    /// 端点不可考证），描述文件带什么权限就签什么。
    private static func signingMaps(appURL: URL, main: BundleInfo,
                                    extensions: [BundleInfo],
                                    ensured: LCEnsuredApp) throws
        -> (identifiers: [String: String], entitlements: [String: Data]) {
        var identifiers: [String: String] = [:]
        var entitlements: [String: Data] = [:]

        func add(bundle: BundleInfo, identifier: String,
                 profile: LCDevDownloadedProfile?) throws {
            let exe = bundle.url.appendingPathComponent(bundle.executableName)
            identifiers[exe.path] = identifier
            if let profile {
                entitlements[exe.path] = try PropertyListSerialization.data(
                    fromPropertyList: profile.entitlements, format: .xml, options: 0)
            }
        }
        try add(bundle: main, identifier: ensured.bundleID, profile: ensured.profile)
        for ext in extensions {
            guard let ensuredExt = ensured.extensions.first(where: {
                $0.originalBundleID == ext.bundleID
            }) else { continue }
            try add(bundle: ext, identifier: ensuredExt.bundleID, profile: ensuredExt.profile)
        }

        // 递归找 .framework（含 appex 内嵌套的）。
        let fm = FileManager.default
        if let enumerator = fm.enumerator(at: appURL, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "framework" {
                if let info = try? readBundleInfo(at: url) {
                    let exe = url.appendingPathComponent(info.executableName)
                    if identifiers[exe.path] == nil {
                        identifiers[exe.path] = info.bundleID
                    }
                }
            }
        }
        return (identifiers, entitlements)
    }

    private static func sign(appURL: URL, identity: LCDevSigningIdentity,
                             identifiers: [String: String],
                             entitlements: [String: Data],
                             progress: @escaping LCStageProgress) async throws {
        let percentBox = PercentBox()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let signProgress = LCSignBundleForDesktop(
                appURL as NSURL,
                identity.p12Data as NSData,
                identity.password as NSString,
                identifiers as NSDictionary,
                entitlements as NSDictionary
            ) { success, error in
                percentBox.observation?.invalidate()
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: LCHostSignError.server(
                        "签名失败：\(error?.localizedDescription ?? "未知错误")"))
                }
            }
            percentBox.observation = signProgress.observe(\.fractionCompleted) { p, _ in
                let percent = Int(p.fractionCompleted * 100)
                if percentBox.lastPercent != percent {
                    percentBox.lastPercent = percent
                    Task { await progress("正在签名… \(percent)%") }
                }
            }
        }
    }

    private final class PercentBox: @unchecked Sendable {
        var observation: NSKeyValueObservation?
        var lastPercent = -1
    }

    // MARK: 读取

    private static func readBundleInfo(at bundleURL: URL) throws -> BundleInfo {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? [String: Any],
              let bundleID = dict["CFBundleIdentifier"] as? String, !bundleID.isEmpty,
              let executable = dict["CFBundleExecutable"] as? String, !executable.isEmpty
        else {
            throw LCHostSignError.server("\(bundleURL.lastPathComponent) 的 Info.plist 不完整（缺 bundle ID 或可执行文件）")
        }
        let name = (dict["CFBundleDisplayName"] as? String)
            ?? (dict["CFBundleName"] as? String)
            ?? bundleURL.deletingPathExtension().lastPathComponent
        let version = (dict["CFBundleShortVersionString"] as? String)
            ?? (dict["CFBundleVersion"] as? String) ?? "1.0"
        return BundleInfo(url: bundleURL, bundleID: bundleID, name: name,
                          version: version, executableName: executable)
    }

    private static func readExtensions(of appURL: URL) throws -> [BundleInfo] {
        let plugIns = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: plugIns.path) else { return [] }
        let contents = try fm.contentsOfDirectory(
            at: plugIns, includingPropertiesForKeys: nil)
        return try contents
            .filter { $0.pathExtension == "appex" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { try readBundleInfo(at: $0) }
    }

    private static func findApp(in payloadDir: URL) throws -> URL? {
        let contents = try FileManager.default.contentsOfDirectory(
            at: payloadDir, includingPropertiesForKeys: nil)
        return contents.first { $0.pathExtension == "app" }
    }

    private static func makeWorkDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LCDesktopSign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func checkCancellation() throws {
        if Task.isCancelled { throw LCHostSignError.cancelled }
    }
}
