//
//  HostCertSignEngine.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V20: host-side p12 certificate-signing engine.
//
//  This is the host port of the embedded-SideStore guest facade
//  added by SideStorePatches/sidestore-6c257acf-certsign.patch
//  (LCHeadlessSignIn.certSign). The options JSON contract and the
//  result JSON contract are intentionally identical to the guest
//  facade, and the default inbox/outbox locations are the exact
//  directories LCCertSignView.package() already copies into
//  (Documents/SideStore/Documents/LCCertSignInbox|Outbox), so the
//  UI flow does not change: download dialog options
//  （安装到容器 / 移动到p12签名 / 保存本地）, the 项目 -> 修改并打包
//  flow, and the install prompt （桌面 / 容器） all stay as they are.
//  Only the signing step moves from the guest (SideSign) to the
//  host (SecuritySigner, codesign/CodeSigner.h, already exposed
//  to Swift through LiveContainerSwiftUI-Bridging-Header.h).
//
//  Known limitation, read README.md in this folder before wiring
//  this up as the only signer: SecuritySigner.signWithAppURL
//  currently signs each Mach-O file individually with the host
//  bundle identifier and takes no entitlements / identifier /
//  team parameters, and it does not seal _CodeSignature /
//  CodeResources. That is the LC JIT-less guest-loading signer,
//  not a desktop-install bundle signer. This engine derives and
//  validates the correct entitlements (HostCertSignProvision)
//  and writes embedded.mobileprovision, but until SecuritySigner
//  grows a bundle-level API the derived entitlements cannot be
//  applied and desktop install of the output is UNVERIFIED and
//  expected to fail integrity checks. Container install and
//  config-only packaging do not depend on that seal.
//
//  The certificate password arrives inside the options JSON,
//  is used once for SecuritySigner / LCCertWrapper, and is never
//  logged, stored, or written to disk here.
//

import Foundation

public enum HostCertSignEngine {

    // MARK: - Facade (same shape as the guest facade)

    /// Guest facade shape:
    /// `LCHeadlessSignIn.certSign(optionsJSON:progress:completion:)`
    /// where completion receives the result JSON string.
    /// Progress and completion are called on a background queue;
    /// completion is called exactly once.
    public static func certSign(optionsJSON: String,
                                progress: @escaping (String) -> Void,
                                completion: @escaping (String?) -> Void) {
        Task.detached(priority: .userInitiated) {
            completion(run(optionsJSON: optionsJSON, progress: progress))
        }
    }

    /// Drop-in replacement for
    /// `LCSideStoreAppsClient.certSign(optionsJSON:progress:)`
    /// so LCCertSignView.package() can swap one call site.
    public static func certSign(optionsJSON: String,
                                progress: @escaping (String) -> Void = { _ in }) async throws -> String {
        await withCheckedContinuation { continuation in
            certSign(optionsJSON: optionsJSON, progress: progress) { result in
                continuation.resume(returning: result
                    ?? "{\"ok\":false,\"error\":\"宿主签名引擎没有返回结果\"}")
            }
        }
    }

    // MARK: - Pipeline

    private static let runLock = NSLock()

    private static func run(optionsJSON: String,
                            progress: @escaping (String) -> Void) -> String {
        guard runLock.try() else {
            return json(["ok": false, "error": "已有签名任务在进行，请等它完成"])
        }
        defer { runLock.unlock() }

        let fm = FileManager.default
        guard let optionsData = optionsJSON.data(using: .utf8),
              let options = (try? JSONSerialization.jsonObject(with: optionsData)) as? [String: Any],
              let ipaName = options["ipa"] as? String, !ipaName.isEmpty else {
            return json(["ok": false, "error": "签名参数无效"])
        }
        let action = options["action"] as? String ?? "export"
        let config = options["config"] as? [String: Any] ?? [:]
        // package() puts compression inside config; the guest
        // facade read it at the top level, so 标准 never actually
        // took effect in the guest. Read config first, then the
        // top level, so both contracts work and 标准 now deflates.
        let compressionName = (config["compression"] as? String)
            ?? (options["compression"] as? String)
        let compression: HostCertSignZip.Compression =
            compressionName == "标准" ? .deflate : .stored

        // Default locations mirror package()'s copies exactly.
        // Optional inboxPath/outboxPath overrides let the UI stop
        // copying through the guest directory later without any
        // other contract change.
        let guestDocuments = LCPath.docPath
            .appendingPathComponent("SideStore", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
        let inbox = (options["inboxPath"] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? guestDocuments.appendingPathComponent("LCCertSignInbox", isDirectory: true)
        let outbox = (options["outboxPath"] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? guestDocuments.appendingPathComponent("LCCertSignOutbox", isDirectory: true)
        let work = LCPath.docPath
            .appendingPathComponent("CertSign", isDirectory: true)
            .appendingPathComponent("HostWork", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: work) }

        let ipaURL = inbox.appendingPathComponent((ipaName as NSString).lastPathComponent)
        guard fm.fileExists(atPath: ipaURL.path) else {
            return json(["ok": false, "error": "IPA 文件不存在：\(ipaName)"])
        }

        // Desktop install over the loopback AFC pipeline lives in
        // the guest (minimuxer). The host has no equivalent in
        // this engine; the existing OTA （流量/离线） and direct
        // install buttons already cover host-side desktop
        // install. Fail honestly instead of claiming success:
        // LCCertSignView.installOutputToDesktop must either stay
        // on the guest call or be rewired by the UI to OTA/direct.
        if action == "installDesktop" {
            return json(["ok": false,
                         "error": "宿主签名引擎不支持回环 AFC 安装到桌面，请用 OTA 流量/离线安装、免回环直连，或保留客人 AFC 安装"])
        }
        guard action == "export" else {
            return json(["ok": false, "error": "不支持的 action：\(action)"])
        }

        var warnings: [String] = []
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true)
            try fm.createDirectory(at: outbox, withIntermediateDirectories: true)

            progress("解包 IPA…")
            let appURL = try unzipAppBundle(ipaURL: ipaURL, work: work)

            // alreadySigned mirrors the guest: config edits are
            // skipped. Note the guest quirk kept here: if p12 +
            // provision are also present, signing still runs.
            let alreadySigned = options["alreadySigned"] as? Bool == true
            let p12Name = options["p12"] as? String
            let provisionName = options["provision"] as? String
            let willSign = (p12Name?.isEmpty == false)
                && (provisionName?.isEmpty == false)
            if (p12Name?.isEmpty == false) != (provisionName?.isEmpty == false) {
                throw HostCertSignError.message("证书不完整：p12 和描述文件必须同时提供")
            }

            let finalBundleID: String
            if alreadySigned {
                let info = try HostCertSignConfig.readPlist(
                    appURL.appendingPathComponent("Info.plist"))
                finalBundleID = info?["CFBundleIdentifier"] as? String ?? ""
            } else {
                progress("修改配置…")
                let applied = try HostCertSignConfig.apply(
                    appURL: appURL, options: options, config: config,
                    inbox: inbox,
                    stripSignature: willSign && !alreadySigned)
                finalBundleID = applied.bundleID
                warnings.append(contentsOf: applied.warnings)
            }

            if willSign, let p12Name, let provisionName {
                progress("证书签名中…")
                let signWarnings = try sign(
                    appURL: appURL,
                    finalBundleID: finalBundleID,
                    p12URL: inbox.appendingPathComponent(
                        (p12Name as NSString).lastPathComponent),
                    provisionURL: inbox.appendingPathComponent(
                        (provisionName as NSString).lastPathComponent),
                    password: options["password"] as? String ?? "",
                    entitlementsPlist: options["entitlementsPlist"] as? String)
                warnings.append(contentsOf: signWarnings)
            }

            // 移除 Embedded toggle. Guest order kept: after
            // signing. In config-only mode this deletes whatever
            // embedded.mobileprovision the IPA shipped with.
            if config["removeEmbedded"] as? Bool == true {
                try? fm.removeItem(at: appURL.appendingPathComponent(
                    "embedded.mobileprovision"))
            }

            progress("打包 IPA…")
            let outputName = (options["output"] as? String)
                .flatMap { $0.isEmpty ? nil : ($0 as NSString).lastPathComponent }
                ?? ipaURL.deletingPathExtension().lastPathComponent + "-signed.ipa"
            let outputURL = outbox.appendingPathComponent(outputName)
            try? fm.removeItem(at: outputURL)
            try HostCertSignZip.zipAppBundle(
                appURL: appURL, to: outputURL, compression: compression)

            var result: [String: Any] = [
                "ok": true,
                "output": outputName,
                "bundleID": finalBundleID,
                "engine": "host",
            ]
            if !warnings.isEmpty { result["warnings"] = warnings }
            return json(result)
        } catch {
            return json(["ok": false, "error": error.localizedDescription])
        }
    }

    // MARK: - Signing (SecuritySigner)

    /// Signs every Mach-O in the bundle through the existing
    /// host SecuritySigner. Entitlements are derived and
    /// validated first (wildcard substitution, custom merge
    /// filtered by the profile, memory entitlements preserved),
    /// and embedded.mobileprovision is written before signing
    /// so a future bundle-level signer seals it. The current
    /// SecuritySigner API cannot receive the entitlements,
    /// identifier, or team; that gap is reported as a warning
    /// in the result JSON, never silently dropped.
    private static func sign(appURL: URL,
                             finalBundleID: String,
                             p12URL: URL,
                             provisionURL: URL,
                             password: String,
                             entitlementsPlist: String?) throws -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: p12URL.path) else {
            throw HostCertSignError.message("p12 文件不存在：\(p12URL.lastPathComponent)")
        }
        guard fm.fileExists(atPath: provisionURL.path) else {
            throw HostCertSignError.message("描述文件不存在：\(provisionURL.lastPathComponent)")
        }
        let p12Data = try Data(contentsOf: p12URL)
        let provisionData = try Data(contentsOf: provisionURL)
        guard let profile = HostCertSignProvision.parse(provisionData) else {
            throw HostCertSignError.message("描述文件解析失败，确认选的是 .mobileprovision 文件")
        }

        var warnings = HostCertSignProvision.validate(
            profile: profile, bundleID: finalBundleID,
            p12Data: p12Data, password: password)

        // Derive the entitlements a bundle signer must apply.
        // Original entitlements are read from the main
        // executable's existing code signature when present,
        // mirroring SideSign's filter-against-profile behaviour.
        let info = try HostCertSignConfig.readPlist(
            appURL.appendingPathComponent("Info.plist"))
        var original: [String: Any] = [:]
        if let executable = info?["CFBundleExecutable"] as? String,
           !executable.isEmpty {
            original = HostCertSignProvision.originalEntitlements(
                executableURL: appURL.appendingPathComponent(executable)) ?? [:]
        }
        let derived = HostCertSignProvision.derivedEntitlements(
            profile: profile, bundleID: finalBundleID,
            original: original, customPlist: entitlementsPlist)
        if !derived.isEmpty {
            warnings.append(
                "entitlements 已推导（\(derived.keys.sorted().joined(separator: "、"))），"
                + "但当前 SecuritySigner 无 entitlements/identifier/team 参数，未能写入签名；"
                + "桌面安装完整性未验证，见 HostCertSign/README.md")
        }

        // embedded.mobileprovision before signing (the guest
        // signer wrote it as part of signing; removeEmbedded is
        // applied by the caller afterwards, guest order).
        try provisionData.write(
            to: appURL.appendingPathComponent("embedded.mobileprovision"),
            options: .atomic)

        // Strip every stale _CodeSignature (main, extensions,
        // frameworks) so no old seal survives next to the new
        // Mach-O signatures. The guest only stripped main +
        // nested bundles and let SideSign reseal the rest.
        stripCodeSignatures(appURL: appURL)

        let semaphore = DispatchSemaphore(value: 0)
        var signError: Error?
        _ = SecuritySigner.sign(withAppURL: appURL, key: p12Data, pass: password) { success, error in
            if !success {
                signError = error ?? HostCertSignError.message("SecuritySigner 签名失败")
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let signError { throw signError }
        return warnings
    }

    private static func stripCodeSignatures(appURL: URL) {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: appURL, includingPropertiesForKeys: [.isDirectoryKey],
            options: []) else { return }
        var stale: [URL] = []
        for case let url as URL in enumerator
        where url.lastPathComponent == "_CodeSignature" {
            stale.append(url)
            enumerator.skipDescendants()
        }
        for url in stale { try? fm.removeItem(at: url) }
    }

    // MARK: - Unzip

    /// Unzips with the host's existing libarchive extract()
    /// (Utilities/unarchive.h, already in the bridging header
    /// and used by the container IPA install path), then finds
    /// Payload/<App>.app. Only the .app is repacked, mirroring
    /// the guest unzipAppBundle/zipAppBundle pair: top-level
    /// iTunesMetadata.plist / SwiftSupport are dropped, same as
    /// the guest.
    private static func unzipAppBundle(ipaURL: URL, work: URL) throws -> URL {
        let fm = FileManager.default
        let extractDir = work.appendingPathComponent("extract", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let progress = Progress(totalUnitCount: 1)
        guard extract(ipaURL.path, extractDir.path, progress) == 0 else {
            throw HostCertSignError.message("解包 IPA 失败，文件可能损坏或不是 IPA")
        }
        let payload = extractDir.appendingPathComponent("Payload", isDirectory: true)
        let candidates = ((try? fm.contentsOfDirectory(
            at: payload, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "app" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if let app = candidates.first { return app }
        // Tolerate a bare .app at the archive root.
        let rootCandidates = ((try? fm.contentsOfDirectory(
            at: extractDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "app" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if let app = rootCandidates.first { return app }
        throw HostCertSignError.message("IPA 内找不到 Payload/*.app")
    }

    private static func json(_ dict: [String: Any]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: dict),
           let string = String(data: data, encoding: .utf8) {
            return string
        }
        return "{\"ok\":false,\"error\":\"结果序列化失败\"}"
    }
}

enum HostCertSignError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}
