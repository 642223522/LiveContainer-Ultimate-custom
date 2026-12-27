// LCKeychain.swift — 缝合怪
// Keychain 薄封装：service = 宿主 bundle id。原在 LCAnisetteClient.swift，
// ID 登录整块删除后搬出，供配对双槽（pairing.classic / pairing.remote）继续用。

import Foundation
import Security

enum LCKeychain {
    /// V49：service 写死不随签名 bundle 后缀变；同时双写
    /// App Group 容器（覆盖安装保留），钥匙串 access group
    /// 随签名 Team 变读不到旧条目时从镜像恢复并回写。
    /// 覆盖安装后登录态/试通身份/证书私钥都保留。
    private static let service = "com.kdt.livecontainer.hostsign"
    private static var legacyService: String {
        Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
    }
    private static func mirrorKey(_ account: String) -> String {
        "LCKeychainMirror." + account
    }

    static func write(_ data: Data, account: String) {
        delete(account: account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(query as CFDictionary, nil)
        LCUtils.appGroupUserDefault.set(data, forKey: mirrorKey(account))
    }

    static func read(account: String) -> Data? {
        for svc in [service, legacyService] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: svc,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
               let data = item as? Data {
                if LCUtils.appGroupUserDefault.data(forKey: mirrorKey(account)) != data {
                    LCUtils.appGroupUserDefault.set(data, forKey: mirrorKey(account))
                }
                return data
            }
        }
        // 钥匙串读不到（覆盖安装换签名 Team）：App Group 镜像恢复。
        if let data = LCUtils.appGroupUserDefault.data(forKey: mirrorKey(account)) {
            write(data, account: account)
            return data
        }
        return nil
    }

    /// 按 account 前缀枚举删除（V44 登出清生成的证书私钥）。
    static func deleteAll(accountPrefix: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let entries = items as? [[String: Any]] else { return }
        for entry in entries {
            if let account = entry[kSecAttrAccount as String] as? String,
               account.hasPrefix(accountPrefix) {
                delete(account: account)
            }
        }
        for key in LCUtils.appGroupUserDefault.dictionaryRepresentation().keys
        where key.hasPrefix(mirrorKey(accountPrefix)) {
            LCUtils.appGroupUserDefault.removeObject(forKey: key)
        }
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        LCUtils.appGroupUserDefault.removeObject(forKey: mirrorKey(account))
    }

    /// ID 登录已整块删除（用户定：先删，JIT 修好再弄）。升级后首次启动
    /// 清掉旧登录残留：会话票据、每节点 adi.pb 及相关 UserDefaults，
    /// 不留可被自动登录的票据。配对凭证（pairing.*）不在清理范围。
    static func purgeRemovedIDLoginResidueOnce() {
        let flagKey = "LCIDLoginRemoved.purgedV1"
        guard !UserDefaults.standard.bool(forKey: flagKey) else { return }

        delete(account: "host.session")
        // adi.pb 按节点存，account 形如 adi_pb.<节点URL>，枚举本 service 下全部条目按前缀删。
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
           let entries = items as? [[String: Any]] {
            for entry in entries {
                if let account = entry[kSecAttrAccount as String] as? String,
                   account.hasPrefix("adi_pb.") {
                    delete(account: account)
                }
            }
        }

        for key in ["LCV25HostSign.seenInstall", "LCV25HostSign.threshold",
                    "LCV25Anisette.identifier", "LCV25Anisette.customNodes",
                    "LCV25Anisette.pinnedURL", "LCV25Anisette.lastGoodURL",
                    "LCV25RemoteServer.anisetteURL", "LCV25RemoteServer.refreshURL"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        UserDefaults.standard.set(true, forKey: flagKey)
    }
}
