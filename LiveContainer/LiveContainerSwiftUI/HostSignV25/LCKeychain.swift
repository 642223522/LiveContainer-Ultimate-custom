// LCKeychain.swift — 缝合怪
// Keychain 薄封装：service = 宿主 bundle id。原在 LCAnisetteClient.swift，
// ID 登录整块删除后搬出，供配对双槽（pairing.classic / pairing.remote）继续用。

import Foundation
import Security

enum LCKeychain {
    private static var service: String { Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer" }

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
    }

    static func read(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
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
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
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
