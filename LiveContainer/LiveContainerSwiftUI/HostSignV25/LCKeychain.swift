// LCKeychain.swift — 缝合怪 V62
// 用户定用绑 Team 存法（市面都绑 Team）：SecureStore
// （宿主私有 access group）+ GnoixVault（KEK 存
// SecureStore）为主存。V59 真机废的根因是迁移后删旧
// 镜像、KEK 随换 Team 丢失无处恢复；V62 迁移绝不删旧
// 镜像：写主存回读验证通过才算切换，旧三路镜像
// （钥匙串+App Group+沙盒文件）永久保留同写保活，
// 任一存活恢复回写其余。显式 delete/deleteAll 才全清
// （登出/清私钥，防残留复活）。密码永不落盘（本层存的
// host.certificate.password 是证书 p12 密码，非 Apple ID
// 密码；后者从不存）。

import Foundation
import Security
import GnoixPluginKit

enum LCKeychain {
    /// V49：service 写死不随签名 bundle 后缀变；同时双写
    /// App Group 容器（覆盖安装保留），钥匙串 access group
    /// 随签名 Team 变读不到旧条目时从镜像恢复并回写。
    /// 覆盖安装后登录态/试通身份/证书私钥都保留。
    /// V56：App Group 镜像本身也随 Team 变（group.com.SideStore.
    /// SideStore.<TeamID>），换签名团队时钥匙串默认组与 App
    /// Group 两路同死——这正是覆盖安装丢登录的根因。再加第三路
    /// 沙盒文件镜像（Application Support，同 bundle id 覆盖安装
    /// 必保留，不随 Team 变）：三路同写、任一存活即恢复并回写
    /// 其余两路。沙盒/App Group 镜像带写入时间戳信封，冲突时
    /// 择新（V56 起每次写三路同写，带戳镜像不旧于钥匙串）；
    /// 旧版裸 Data 镜像按 legacy 读。文件保护
    /// completeUntilFirstUserAuthentication + 0600。
    private static let service = "com.kdt.livecontainer.hostsign"
    private static var legacyService: String {
        Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
    }
    private static func mirrorKey(_ account: String) -> String {
        "LCKeychainMirror." + account
    }

    private struct MirrorEnvelope: Codable {
        var t: TimeInterval
        var d: Data
    }

    private static func envelopeData(_ data: Data, at t: TimeInterval) -> Data? {
        try? JSONEncoder().encode(MirrorEnvelope(t: t, d: data))
    }

    /// 解镜像：信封返回 (数据, 时间戳)；旧版裸 Data 返回 (数据, nil)。
    private static func decodeMirror(_ raw: Data) -> (data: Data, t: TimeInterval?)? {
        if let env = try? JSONDecoder().decode(MirrorEnvelope.self, from: raw),
           env.t > 0 {
            return (env.d, env.t)
        }
        return (raw, nil)
    }

    private static var sandboxMirrorDir: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        return base.appendingPathComponent("LCKeychainMirror", isDirectory: true)
    }

    private static func sandboxMirrorURL(_ account: String) -> URL? {
        guard let dir = sandboxMirrorDir else { return nil }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: ".-_")
        let name = account.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? account
        return dir.appendingPathComponent(name + ".bin")
    }

    private static func writeSandboxMirror(_ data: Data, account: String,
                                           at t: TimeInterval) {
        guard let dir = sandboxMirrorDir,
              let url = sandboxMirrorURL(account),
              let raw = envelopeData(data, at: t) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: dir.path)
        do {
            try raw.write(to: url, options: [.atomic])
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication,
                 .posixPermissions: 0o600],
                ofItemAtPath: url.path)
        } catch {
            NSLog("[LCKeychain] 沙盒镜像写入失败 account=%@：%@",
                  account, error.localizedDescription)
        }
    }

    private static func readSandboxMirror(
        _ account: String) -> (data: Data, t: TimeInterval?)? {
        guard let url = sandboxMirrorURL(account),
              let raw = try? Data(contentsOf: url) else { return nil }
        return decodeMirror(raw)
    }

    private static func keychainRead(service svc: String,
                                     account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: svc,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess { return item as? Data }
        if status != errSecItemNotFound {
            // -34018 = 当前签名 access group 未授权（换 Team 常见），
            // 不当作条目不存在删任何东西，走镜像恢复。
            NSLog("[LCKeychain] 钥匙串读取 status=%d account=%@，走镜像恢复",
                  Int(status), account)
        }
        return nil
    }

    private static func keychainWrite(_ data: Data, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] =
            kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        if status != errSecSuccess {
            NSLog("[LCKeychain] 钥匙串写入 status=%d account=%@，靠镜像保活",
                  Int(status), account)
        }
    }

    /// 三路同写（钥匙串裸值保旧版兼容，镜像带戳信封）。
    private static func writeAll(_ data: Data, account: String,
                                 at t: TimeInterval) {
        keychainWrite(data, account: account)
        if let raw = envelopeData(data, at: t) {
            LCUtils.appGroupUserDefault.set(raw, forKey: mirrorKey(account))
        }
        writeSandboxMirror(data, account: account, at: t)
    }

    private static func purpose(_ account: String) -> String {
        "hostsign." + account
    }
    private static func fallbackKey(_ account: String) -> String {
        "hostsign.fallback." + account
    }
    private static let indexKey = "LCVaultAccountIndex"
    private static func indexAdd(_ account: String) {
        var list = UserDefaults.standard.stringArray(forKey: indexKey) ?? []
        if !list.contains(account) {
            list.append(account)
            UserDefaults.standard.set(list, forKey: indexKey)
        }
    }

    /// V62 写绑 Team 主存：Vault 存带戳信封，回读验证
    /// 通过才算切换成功；失败落 SecureStore 兜底。
    /// 无论主存成败，旧三路镜像同写保留，绝不删除。
    @discardableResult
    private static func writeBound(_ data: Data, account: String,
                                   at t: TimeInterval) -> Bool {
        indexAdd(account)
        guard let raw = envelopeData(data, at: t) else { return false }
        do {
            try GnoixVault.shared.store(purpose: purpose(account), data: raw)
            if GnoixVault.shared.read(purpose: purpose(account)) == raw {
                return true
            }
            NSLog("[LCKeychain] Vault 回读不一致 account=%@，落 SecureStore 兜底", account)
        } catch {
            NSLog("[LCKeychain] Vault 写入失败 account=%@：%@，落 SecureStore 兜底",
                  account, error.localizedDescription)
        }
        let ok = SecureStore.setVerified(
            "b64:" + raw.base64EncodedString(), for: fallbackKey(account))
        if ok,
           let back = SecureStore.value(for: fallbackKey(account)),
           back.hasPrefix("b64:"),
           Data(base64Encoded: String(back.dropFirst(4))) == raw {
            return true
        }
        NSLog("[LCKeychain] 绑 Team 主存写入未验证 account=%@，靠旧镜像保活", account)
        return false
    }

    /// 读绑 Team 主存：Vault 优先，SecureStore 兜底；
    /// V59/V60 裸值记录按 t=0 读（旧镜像带戳更新时择新）。
    private static func readBound(
        _ account: String) -> (data: Data, t: TimeInterval)? {
        if let raw = GnoixVault.shared.read(purpose: purpose(account)),
           let decoded = decodeMirror(raw) {
            return (decoded.data, decoded.t ?? 0)
        }
        if let raw = SecureStore.value(for: fallbackKey(account)),
           raw.hasPrefix("b64:"),
           let data = Data(base64Encoded: String(raw.dropFirst(4))),
           let decoded = decodeMirror(data) {
            return (decoded.data, decoded.t ?? 0)
        }
        return nil
    }

    static func write(_ data: Data, account: String) {
        let t = Date().timeIntervalSince1970
        _ = writeBound(data, account: account, at: t)
        // 旧镜像永久保留同写，迁移/切换绝不删。
        writeAll(data, account: account, at: t)
    }

    static func read(account: String) -> Data? {
        let kc = keychainRead(service: service, account: account)
            ?? keychainRead(service: legacyService, account: account)
        let ag = LCUtils.appGroupUserDefault.data(forKey: mirrorKey(account))
            .flatMap(decodeMirror)
        let sb = readSandboxMirror(account)

        // 带戳镜像择新（沙盒/App Group 谁新用谁）。
        let stamped: (data: Data, t: TimeInterval)? = {
            let candidates = [ag, sb].compactMap { m -> (Data, TimeInterval)? in
                guard let m, let t = m.t else { return nil }
                return (m.data, t)
            }
            return candidates.max(by: { $0.1 < $1.1 })
                .map { (data: $0.0, t: $0.1) }
        }()

        let chosen: Data?
        var chosenT = Date().timeIntervalSince1970
        if let kc {
            if let stamped, stamped.data != kc {
                // 旧版（无信封）写过：App Group 裸镜像与钥匙串一致
                // 说明降级期间写过新值，信封是更旧的，信钥匙串。
                if let ag, ag.t == nil, ag.data == kc {
                    chosen = kc
                } else {
                    // V56 起三路同写，带戳镜像与钥匙串不一致只可能
                    // 是钥匙串停在旧 Team 的旧值，择新恢复。
                    chosen = stamped.data
                    chosenT = stamped.t
                    NSLog("[LCKeychain] account=%@ 钥匙串为旧值，镜像择新恢复",
                          account)
                }
            } else {
                chosen = kc
            }
        } else if let stamped {
            chosen = stamped.data
            chosenT = stamped.t
            NSLog("[LCKeychain] account=%@ 钥匙串读不到，镜像恢复", account)
        } else {
            // 只剩旧版裸镜像（App Group 或沙盒）。
            chosen = ag?.data ?? sb?.data
            if chosen != nil {
                NSLog("[LCKeychain] account=%@ 旧版镜像恢复", account)
            }
        }
        // V63: 配对槽（pairing.*）读纯读，回到 V58 形态：
        // 隧道建连时读配对绝不触发绑 Team 主存迁移/回写
        // （Vault/SecureStore 写），只按钥匙串+三路镜像
        // 择新返回；绑 Team 存法保留给证书/会话，配对
        // 写入仍同写全部存储。
        if account.hasPrefix("pairing.") {
            return chosen
        }
        // V62: 绑 Team 主存与旧镜像择新。主存更新用主存
        // 并回写镜像；镜像更新（迁移/主存随换 Team 读不到）
        // 用镜像并回写主存验证切换，旧镜像绝不删除。
        let bound = readBound(account)
        if let bound, chosen == nil || bound.t >= chosenT {
            if kc != bound.data || ag?.data != bound.data
                || sb?.data != bound.data {
                writeAll(bound.data, account: account,
                         at: bound.t > 0 ? bound.t
                             : Date().timeIntervalSince1970)
            }
            indexAdd(account)
            return bound.data
        }
        guard let chosen else { return nil }
        if kc != chosen || ag?.data != chosen || sb?.data != chosen {
            writeAll(chosen, account: account, at: chosenT)
        }
        // 镜像择新：迁移进绑 Team 主存，回读验证才算切换，
        // 验证不过也保留镜像原样，下次再试。
        if bound?.data != chosen {
            if writeBound(chosen, account: account, at: chosenT) {
                NSLog("[LCKeychain] account=%@ 已迁移绑 Team 主存并回读验证，旧镜像保留",
                      account)
            }
        }
        return chosen
    }

    /// 按 account 前缀枚举：钥匙串（本 service + 旧 bundle
    /// service）/ App Group 镜像键 / 沙盒镜像文件三处，
    /// 再加 V59 account 名单残留（只有名字，供救援读定位
    /// 只剩 Vault 残留的条目，如各团队私钥）。
    static func accounts(prefix: String) -> [String] {
        var found = Set<String>()
        for svc in [service, legacyService] {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: svc,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var items: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &items)
                == errSecSuccess,
               let entries = items as? [[String: Any]] {
                for entry in entries {
                    if let account = entry[kSecAttrAccount as String]
                        as? String, account.hasPrefix(prefix) {
                        found.insert(account)
                    }
                }
            }
        }
        for key in LCUtils.appGroupUserDefault
            .dictionaryRepresentation().keys
        where key.hasPrefix(mirrorKey(prefix)) {
            found.insert(String(key.dropFirst(mirrorKey("").count)))
        }
        if let dir = sandboxMirrorDir,
           let files = try? FileManager.default.contentsOfDirectory(
               atPath: dir.path) {
            for file in files where file.hasSuffix(".bin") {
                let name = String(file.dropLast(4))
                let account = name.removingPercentEncoding ?? name
                if account.hasPrefix(prefix) { found.insert(account) }
            }
        }
        for account in UserDefaults.standard
            .stringArray(forKey: "LCVaultAccountIndex") ?? []
        where account.hasPrefix(prefix) {
            found.insert(account)
        }
        return found.sorted()
    }

    /// 显式删除时一并清 V59/V60 残留与名单，否则救援读
    /// 会把已删条目（登出会话/清掉的私钥/死证书）复活。
    /// 迁移/救援路径绝不调用本函数。
    private static func deleteV59Residue(account: String) {
        GnoixVault.shared.remove(purpose: "hostsign." + account)
        SecureStore.removeValue(for: "hostsign.fallback." + account)
        var index = UserDefaults.standard
            .stringArray(forKey: "LCVaultAccountIndex") ?? []
        if index.contains(account) {
            index.removeAll { $0 == account }
            UserDefaults.standard.set(index, forKey: "LCVaultAccountIndex")
        }
    }

    /// 按 account 前缀枚举删除（V44 登出清生成的证书私钥）。
    static func deleteAll(accountPrefix: String) {
        // V62: 先按全来源枚举清主存（只剩 Vault 的条目
        // 钥匙串/镜像枚举不到），再走原三路清理。
        for account in accounts(prefix: accountPrefix) {
            deleteV59Residue(account: account)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        // V56: 钥匙串枚举失败（换 Team 读不到）也不能早退，
        // 镜像两路照样要清，否则已删条目会被镜像复活。
        let entries = (SecItemCopyMatching(query as CFDictionary, &items)
            == errSecSuccess) ? (items as? [[String: Any]] ?? []) : []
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
        // V56: 沙盒镜像按文件名解回 account 前缀一并清（登出/清
        // 私钥不残留，否则下次读会把已删条目复活）。
        if let dir = sandboxMirrorDir,
           let files = try? FileManager.default.contentsOfDirectory(
               atPath: dir.path) {
            for file in files where file.hasSuffix(".bin") {
                let name = String(file.dropLast(4))
                let account = name.removingPercentEncoding ?? name
                if account.hasPrefix(accountPrefix) {
                    try? FileManager.default.removeItem(
                        at: dir.appendingPathComponent(file))
                }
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
        deleteV59Residue(account: account)
        LCUtils.appGroupUserDefault.removeObject(forKey: mirrorKey(account))
        if let url = sandboxMirrorURL(account) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// ID 登录已整块删除（用户定：先删，JIT 修好再弄）。升级后首次启动
    /// 清掉旧登录残留：会话票据、每节点 adi.pb 及相关 UserDefaults，
    /// 不留可被自动登录的票据。配对凭证（pairing.*）不在清理范围。
    static func purgeRemovedIDLoginResidueOnce() {
        let flagKey = "LCIDLoginRemoved.purgedV1"
        guard !UserDefaults.standard.bool(forKey: flagKey) else { return }

        delete(account: "host.session")
        deleteAll(accountPrefix: "adi_pb.")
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
