// LCKeychain.swift — 缝合怪 V60
// 登录状态/密钥存储直接搬 SideStore/Gnoix 那一块（归属
// oilycn/Gnoix，AGPL-3.0，界面无该字样）：SecureStore
// （宿主私有 access group 候选组、AfterFirstUnlockThis
// DeviceOnly、旧组懒迁移）+ GnoixVault（AES-256-GCM
// 沙盒密文记录、KEK 存 SecureStore、回读校验、commit
// 标记），与 GrandSlam 长效票据/证书同一套存法。
// V60 紧急修：V59 一次性迁移后删旧镜像是单点故障——
// KEK 随换 Team 读不到/被新生成覆盖时 Vault 密文全废，
// 旧镜像又已删，证书 p12/密码/私钥无处恢复，客人应用
// 与插件签名全失效。V60 恢复沙盒文件存活镜像：每次写
// Vault 的同时写沙盒信封镜像，读任一存活即恢复并回写
// 其余存储，绝不再删存活镜像（只有显式 delete 才删）。
// 密码永不落盘：SecureStore 已在源头拦截密码键（见
// GnoixPluginKit/SecureStore.swift），本层也不存密码。
// account 名单（仅名字、无内容）存 UserDefaults 供
// 按前缀枚举（Vault 记录文件名是哈希、不可枚举）。

import Foundation
import Security
import GnoixPluginKit

enum LCKeychain {
    private static func purpose(_ account: String) -> String {
        "hostsign." + account
    }
    private static func fallbackKey(_ account: String) -> String {
        "hostsign.fallback." + account
    }
    private static let indexKey = "LCVaultAccountIndex"

    // MARK: account 名单
    private static func indexAccounts() -> [String] {
        UserDefaults.standard.stringArray(forKey: indexKey) ?? []
    }
    private static func indexAdd(_ account: String) {
        var list = indexAccounts()
        if !list.contains(account) {
            list.append(account)
            UserDefaults.standard.set(list, forKey: indexKey)
        }
    }
    private static func indexRemove(_ account: String) {
        UserDefaults.standard.set(
            indexAccounts().filter { $0 != account }, forKey: indexKey)
    }

    /// 按 account 前缀枚举（名单 + 旧镜像残留，未迁移的也算）。
    static func accounts(prefix: String) -> [String] {
        var found = Set(indexAccounts().filter { $0.hasPrefix(prefix) })
        for key in LCUtils.appGroupUserDefault.dictionaryRepresentation().keys
        where key.hasPrefix("LCKeychainMirror." + prefix) {
            found.insert(String(key.dropFirst("LCKeychainMirror.".count)))
        }
        if let dir = legacySandboxMirrorDir,
           let files = try? FileManager.default.contentsOfDirectory(
               atPath: dir.path) {
            for file in files where file.hasSuffix(".bin") {
                let account = String(file.dropLast(4))
                    .removingPercentEncoding ?? String(file.dropLast(4))
                if account.hasPrefix(prefix) { found.insert(account) }
            }
        }
        return found.sorted()
    }

    static func write(_ data: Data, account: String) {
        indexAdd(account)
        // V60: 沙盒存活镜像先落盘（覆盖安装必保留、不随
        // Team 变），Vault/钥匙串任一失效都能从这里恢复。
        writeSandboxMirror(data, account: account)
        do {
            try GnoixVault.shared.store(purpose: purpose(account), data: data)
            if GnoixVault.shared.read(purpose: purpose(account)) == data {
                SecureStore.removeValue(for: fallbackKey(account))
                return
            }
            NSLog("[LCKeychain] Vault 回读不一致 account=%@，落 SecureStore 兜底", account)
        } catch {
            NSLog("[LCKeychain] Vault 写入失败 account=%@：%@，落 SecureStore 兜底",
                  account, error.localizedDescription)
        }
        // Vault 不可用（KEK 读不到等）才落 SecureStore，
        // 不静默丢登录/私钥；前缀保空 Data 也能存。
        _ = SecureStore.setVerified(
            "b64:" + data.base64EncodedString(), for: fallbackKey(account))
    }

    static func read(account: String) -> Data? {
        if let data = GnoixVault.shared.read(purpose: purpose(account)) {
            indexAdd(account)
            // V60 自愈：Vault 存活但沙盒镜像缺失/不一致时回写。
            if readSandboxMirror(account) != data {
                writeSandboxMirror(data, account: account)
            }
            return data
        }
        if let raw = SecureStore.value(for: fallbackKey(account)),
           raw.hasPrefix("b64:"),
           let data = Data(base64Encoded: String(raw.dropFirst(4))) {
            indexAdd(account)
            write(data, account: account)
            return data
        }
        // V60: Vault/兜底都读不到（KEK 换 Team 失效等）时
        // 从沙盒/App Group/旧钥匙串任一存活来源恢复并回写
        // 全部存储；绝不删存活镜像。
        if let legacy = readLegacy(account: account) {
            NSLog("[LCKeychain] account=%@ 存活镜像恢复并回写", account)
            write(legacy, account: account)
            return legacy
        }
        return nil
    }

    // MARK: V60 沙盒存活镜像
    private static func writeSandboxMirror(_ data: Data, account: String) {
        guard let dir = legacySandboxMirrorDir,
              let url = legacySandboxURL(account) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        struct Env: Codable { var t: TimeInterval; var d: Data }
        guard let raw = try? JSONEncoder().encode(
            Env(t: Date().timeIntervalSince1970, d: data)) else { return }
        try? raw.write(to: url, options: [.atomic])
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
             .posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private static func readSandboxMirror(_ account: String) -> Data? {
        guard let url = legacySandboxURL(account),
              let raw = try? Data(contentsOf: url) else { return nil }
        return decodeLegacy(raw)
    }

    static func delete(account: String) {
        GnoixVault.shared.remove(purpose: purpose(account))
        SecureStore.removeValue(for: fallbackKey(account))
        deleteLegacy(account: account)
        indexRemove(account)
    }

    static func deleteAll(accountPrefix: String) {
        for account in accounts(prefix: accountPrefix) {
            delete(account: account)
        }
    }

    // MARK: 旧存法一次性迁移读/删（V59 后不再写入旧路）

    private static let legacyService = "com.kdt.livecontainer.hostsign"
    private static var legacySandboxMirrorDir: URL? {
        FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("LCKeychainMirror", isDirectory: true)
    }
    private static func legacySandboxURL(_ account: String) -> URL? {
        guard let dir = legacySandboxMirrorDir else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: ".-_")
        let name = account.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? account
        return dir.appendingPathComponent(name + ".bin")
    }
    private struct LegacyEnvelope: Codable { var t: TimeInterval; var d: Data }
    private static func decodeLegacy(_ raw: Data) -> Data {
        if let env = try? JSONDecoder().decode(LegacyEnvelope.self, from: raw),
           env.t > 0 { return env.d }
        return raw
    }
    private static func readLegacy(account: String) -> Data? {
        // 沙盒镜像优先（覆盖安装必保留），再 App Group，
        // 最后旧钥匙串条目（含更旧的 bundle id service）。
        if let url = legacySandboxURL(account),
           let raw = try? Data(contentsOf: url) {
            return decodeLegacy(raw)
        }
        if let raw = LCUtils.appGroupUserDefault.data(
            forKey: "LCKeychainMirror." + account) {
            return decodeLegacy(raw)
        }
        for service in [legacyService,
                        Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item)
                == errSecSuccess, let data = item as? Data {
                return data
            }
        }
        return nil
    }
    private static func deleteLegacy(account: String) {
        LCUtils.appGroupUserDefault.removeObject(
            forKey: "LCKeychainMirror." + account)
        if let url = legacySandboxURL(account) {
            try? FileManager.default.removeItem(at: url)
        }
        for service in [legacyService,
                        Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
        }
    }

    /// ID 登录整块删除时期的残留清理（保留原口径）。
    static func purgeRemovedIDLoginResidueOnce() {
        let flagKey = "LCIDLoginRemoved.purgedV1"
        guard !UserDefaults.standard.bool(forKey: flagKey) else { return }
        delete(account: "host.session")
        deleteAll(accountPrefix: "adi_pb.")
        for key in ["LCV25HostSign.seenInstall", "LCV25HostSign.threshold",
                    "LCV25Anisette.identifier", "LCV25Anisette.customNodes",
                    "LCV25Anisette.pinnedURL", "LCV25Anisette.lastGoodURL",
                    "LCV25RemoteServer.anisetteURL", "LCV25RemoteServer.refreshURL"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        UserDefaults.standard.set(true, forKey: flagKey)
    }
}
