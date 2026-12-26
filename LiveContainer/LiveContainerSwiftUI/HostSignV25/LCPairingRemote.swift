// LCPairingRemote.swift — 缝合怪 V27
// ① 配对双槽：经典配对（lockdownd plist）与远程配对（RemotePairing）
//    自动分类、各存各槽（Keychain pairing.classic / pairing.remote，
//    V25/V26 单槽自动迁移），互不覆盖；界面只显示键名不显示内容，
//    凭证值不进日志。双通道检测：经典免 VPN 直连优先，不通自动
//    回退 VPN 回环 10.7.0.1:62078，结论分开、生效通道标明；
//    ⚡️ 发光唯一依据 isChannelLive（有经典凭证 + 任一口真通）。
// ② 远程服务器（SideStore 式）：这里的「远程拉取」不是拉文件，是从用户填的
//    远程服务器拉 Anisette 服务 / 刷新服务状态。Anisette 拉取成功即加为
//    自加节点并固定（LCAnisetteNodePool.addCustom + pinnedURL）。
// 诚实边界：本文件只存配对凭证、探回环口、拉远程服务状态；不建立 RSD 隧道，
// 不验证配对凭证是否真能装机/续签——那要等通道本体合并后真机验。

import Foundation
import Network
import SwiftUI
import UniformTypeIdentifiers

// MARK: - 配对通道分类

enum LCPairingChannel: String, Codable {
    case classic    // 经典配对：lockdownd plist，走回环 10.7.0.1:62078
    case remote     // 远程配对：RemotePairing 凭证，走 RSD 隧道（不走 62078）

    var label: String {
        switch self {
        case .classic: return "经典配对（lockdownd）"
        case .remote: return "远程配对（RemotePairing）"
        }
    }
    var shortLabel: String {
        switch self {
        case .classic: return "经典"
        case .remote: return "远程"
        }
    }
}

enum LCLoopbackProbeState: Equatable {
    case notChecked
    case checking
    case reachable
    case unreachable
}

/// 一个配对槽的展示状态（只有文件名/大小/时间/键名，永不含凭证值）。
struct LCPairingSlotState: Equatable {
    var fileName: String?
    var byteCount: Int = 0
    var importedAt: Date?
    /// 识别到的键名（只有键名，永不含值——值是凭证本体）
    var detectedKeys: [String] = []
}

/// 一条回环路由的一次探测结果。
struct LCChannelProbe: Equatable {
    var state: LCLoopbackProbeState = .notChecked
    var detail: String?
    var checkedAt: Date?
}

/// 当前真正生效的经典回环路由（优先级：免 VPN 直连 > VPN 回环）。
/// 远程配对走 RSD 隧道，本文件未建隧道，永远不算「生效」——不装通。
enum LCEffectiveChannel: Equatable {
    case classicDirect       // 经典配对 + 免 VPN 直连口通
    case classicVPNLoopback  // 经典配对 + 直连不通、VPN 回环口通
    case none

    var label: String {
        switch self {
        case .classicDirect: return "经典免 VPN 直连"
        case .classicVPNLoopback: return "VPN 回环（\(LCPairingManager.loopbackHost):\(LCPairingManager.loopbackPort)）"
        case .none: return "无（未通）"
        }
    }
}

@MainActor
final class LCPairingManager: ObservableObject {
    static let shared = LCPairingManager()

    /// V27 双槽：经典与远程各存各的，互不覆盖。
    @Published private(set) var slots: [LCPairingChannel: LCPairingSlotState] = [:]
    /// 经典免 VPN 直连探测（本机 lockdownd 直连口）。
    @Published private(set) var directProbe = LCChannelProbe()
    /// VPN 回环探测（10.7.0.1:62078，reflect / LocalDevVPN 类）。
    @Published private(set) var vpnProbe = LCChannelProbe()
    @Published private(set) var isCheckingChannels = false
    @Published var lastError: String?
    /// 非错误提示（如从经典槽导入了一份远程文件，已自动存入远程槽）。
    @Published var lastNotice: String?

    private static let maxBytes = 5 * 1024 * 1024
    static let loopbackHost = "10.7.0.1"
    static let loopbackPort: UInt16 = 62078
    /// 免 VPN 直连候选口：普通回环 + IPv4-mapped IPv6（LDProbe 路线）。
    /// 任一 TCP 连上即算直连口有监听；只证明口通，不证明配对有效。
    static let directHosts = ["127.0.0.1", "::ffff:127.0.0.1"]

    private static func keychainAccount(for channel: LCPairingChannel) -> String {
        switch channel {
        case .classic: return "pairing.classic"
        case .remote: return "pairing.remote"
        }
    }
    private static func metaKey(for channel: LCPairingChannel) -> String {
        switch channel {
        case .classic: return "LCV27Pairing.classic.meta"
        case .remote: return "LCV27Pairing.remote.meta"
        }
    }
    // V25/V26 单槽位旧键，init 时迁移进对应槽后删除。
    private static let legacyKeychainAccount = "pairing.raw"
    private static let legacyMetaKey = "LCV25Pairing.meta"

    private struct Meta: Codable {
        var channel: LCPairingChannel
        var fileName: String
        var byteCount: Int
        var importedAt: Date
        var detectedKeys: [String]
    }

    private init() {
        migrateLegacySlotIfNeeded()
        for channel in [LCPairingChannel.classic, .remote] {
            if let state = Self.loadSlot(channel) {
                slots[channel] = state
            }
        }
    }

    /// 旧单槽 → 按分类迁入经典/远程槽（目标槽已有则不覆盖，旧的删掉）。
    private func migrateLegacySlotIfNeeded() {
        guard let raw = LCKeychain.read(account: Self.legacyKeychainAccount) else {
            UserDefaults.standard.removeObject(forKey: Self.legacyMetaKey)
            return
        }
        if let hit = Self.classify(raw) {
            let account = Self.keychainAccount(for: hit.channel)
            if LCKeychain.read(account: account) == nil {
                LCKeychain.write(raw, account: account)
                if LCKeychain.read(account: account) == raw {
                    var fileName = "（旧版导入）"
                    var importedAt = Date()
                    if let data = UserDefaults.standard.data(forKey: Self.legacyMetaKey),
                       let meta = try? JSONDecoder().decode(Meta.self, from: data) {
                        fileName = meta.fileName
                        importedAt = meta.importedAt
                    }
                    Self.saveMeta(Meta(channel: hit.channel, fileName: fileName,
                                       byteCount: raw.count, importedAt: importedAt,
                                       detectedKeys: hit.keys))
                }
            }
        }
        LCKeychain.delete(account: Self.legacyKeychainAccount)
        UserDefaults.standard.removeObject(forKey: Self.legacyMetaKey)
    }

    private static func saveMeta(_ meta: Meta) {
        if let encoded = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(encoded, forKey: metaKey(for: meta.channel))
        }
    }

    private static func loadSlot(_ channel: LCPairingChannel) -> LCPairingSlotState? {
        let raw = LCKeychain.read(account: keychainAccount(for: channel))
        if let data = UserDefaults.standard.data(forKey: metaKey(for: channel)),
           let meta = try? JSONDecoder().decode(Meta.self, from: data) {
            guard raw != nil else {
                // 元数据在、钥匙串没了（重装等）：清掉假状态，不装有配对
                UserDefaults.standard.removeObject(forKey: metaKey(for: channel))
                return nil
            }
            return LCPairingSlotState(fileName: meta.fileName, byteCount: meta.byteCount,
                                      importedAt: meta.importedAt, detectedKeys: meta.detectedKeys)
        }
        if let raw, let hit = classify(raw), hit.channel == channel {
            // 钥匙串有、元数据丢了：从原始文件重新分类恢复状态
            return LCPairingSlotState(fileName: nil, byteCount: raw.count,
                                      importedAt: nil, detectedKeys: hit.keys)
        }
        return nil
    }

    // MARK: 状态查询

    func slot(_ channel: LCPairingChannel) -> LCPairingSlotState? { slots[channel] }
    func isImported(_ channel: LCPairingChannel) -> Bool { slots[channel] != nil }
    var isImported: Bool { !slots.isEmpty }
    /// 兼容旧调用：有经典优先报经典，否则远程。
    var channel: LCPairingChannel? {
        if slots[.classic] != nil { return .classic }
        if slots[.remote] != nil { return .remote }
        return nil
    }

    /// 原始配对数据（给后续 lockdownd / RSD 通道本体用）。
    /// 只返回 Data 本体，调用方不得把内容写进日志/界面。
    func rawPairingData(for channel: LCPairingChannel) -> Data? {
        LCKeychain.read(account: Self.keychainAccount(for: channel))
    }
    func rawPairingData() -> Data? {
        if let classic = rawPairingData(for: .classic) { return classic }
        return rawPairingData(for: .remote)
    }

    // MARK: 导入 / 删除（按槽，互不覆盖）

    /// expecting = 用户点的那个槽；文件实际分类不同时存入它自己的槽
    /// 并给出提示，绝不覆盖另一槽、也不丢弃。
    func importFile(at url: URL, expecting: LCPairingChannel? = nil) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            importData(data, fileName: url.lastPathComponent, expecting: expecting)
        } catch {
            lastError = "读不了这个文件：\(error.localizedDescription)"
        }
    }

    func importData(_ data: Data, fileName name: String,
                    expecting: LCPairingChannel? = nil) {
        lastError = nil
        lastNotice = nil
        guard !data.isEmpty else {
            lastError = "文件是空的"
            return
        }
        guard data.count <= Self.maxBytes else {
            lastError = "文件太大（\(data.count) 字节），配对文件不该这么大，没导入"
            return
        }
        guard let hit = Self.classify(data) else {
            lastError = "认不出这是哪种配对文件：既没有经典配对的 "
                + "HostID/SystemBUID/HostCertificate/RootCertificate，"
                + "也没有远程配对的 identifier/privateKey/publicKey 或 remotePairing。没导入，原有两份配对未动。"
            return
        }
        let target = hit.channel
        let account = Self.keychainAccount(for: target)
        // 先留旧值：写失败要能把这一槽恢复原样（另一槽全程不动）。
        let previous = LCKeychain.read(account: account)
        LCKeychain.write(data, account: account)
        guard LCKeychain.read(account: account) == data else {
            if let previous {
                LCKeychain.write(previous, account: account)
                lastError = "存钥匙串失败，已恢复\(target.label)原来的那份，另一份未动"
            } else {
                LCKeychain.delete(account: account)
                lastError = "存钥匙串失败，这次导入没存上，另一份未动"
            }
            return
        }
        let meta = Meta(channel: target, fileName: name,
                        byteCount: data.count, importedAt: Date(),
                        detectedKeys: hit.keys)
        Self.saveMeta(meta)
        slots[target] = LCPairingSlotState(fileName: name, byteCount: data.count,
                                           importedAt: meta.importedAt,
                                           detectedKeys: hit.keys)
        if let expecting, expecting != target {
            lastNotice = "这份其实是\(target.label)，已存入\(target.shortLabel)槽，"
                + "\(expecting.shortLabel)槽原有那份未动。"
        }
        // 凭证变了，旧探测结论作废，⚡️ 先灭，等重新检测。
        directProbe = LCChannelProbe()
        vpnProbe = LCChannelProbe()
    }

    func deletePairing(_ channel: LCPairingChannel) {
        LCKeychain.delete(account: Self.keychainAccount(for: channel))
        UserDefaults.standard.removeObject(forKey: Self.metaKey(for: channel))
        slots[channel] = nil
        if channel == .classic {
            directProbe = LCChannelProbe()
            vpnProbe = LCChannelProbe()
        }
        lastError = nil
        lastNotice = nil
    }
    /// 兼容旧调用：两槽全删。
    func deletePairing() {
        deletePairing(.classic)
        deletePairing(.remote)
    }

    /// 分类：解析 plist（XML/二进制）或 JSON，递归收集键名后按特征键判定。
    /// 远程优先看 remotePairing 键；经典要求核心四键至少命中两个，
    /// 远程要求 identifier + (privateKey|publicKey)。只命中零散键 = 认不出。
    /// 只收集键名，值从不读出展示/记录。
    static func classify(_ data: Data) -> (channel: LCPairingChannel, keys: [String])? {
        var root: Any?
        if let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) {
            root = plist
        } else if let json = try? JSONSerialization.jsonObject(with: data) {
            root = json
        }
        guard let root else { return nil }

        var originalKeys: [String] = []
        collectKeys(from: root, into: &originalKeys, depth: 0)
        let normalized = Set(originalKeys.map(normalizeKey))

        let classicCore = ["hostid", "systembuid", "hostcertificate", "rootcertificate"]
            .filter { normalized.contains($0) }.count
        let hasRemotePairingKey = normalized.contains("remotepairing")
        let hasRemoteKeyPair = normalized.contains("identifier")
            && (normalized.contains("privatekey") || normalized.contains("publickey"))

        let channel: LCPairingChannel
        if hasRemotePairingKey {
            channel = .remote
        } else if classicCore >= 2 {
            channel = .classic
        } else if hasRemoteKeyPair {
            channel = .remote
        } else {
            return nil
        }
        // 去重保序，只留前 12 个键名展示
        var seen = Set<String>()
        let shown = originalKeys.filter { seen.insert($0).inserted }
        return (channel, Array(shown.prefix(12)))
    }

    private static func normalizeKey(_ key: String) -> String {
        String(key.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    private static func collectKeys(from value: Any, into keys: inout [String], depth: Int) {
        guard depth <= 4 else { return }
        if let dict = value as? [String: Any] {
            for (key, child) in dict {
                keys.append(key)
                collectKeys(from: child, into: &keys, depth: depth + 1)
            }
        } else if let dict = value as? NSDictionary {
            for (key, child) in dict {
                if let key = key as? String { keys.append(key) }
                collectKeys(from: child, into: &keys, depth: depth + 1)
            }
        } else if let array = value as? [Any] {
            for child in array { collectKeys(from: child, into: &keys, depth: depth + 1) }
        } else if let array = value as? NSArray {
            for child in array { collectKeys(from: child, into: &keys, depth: depth + 1) }
        }
    }

    // MARK: 双通道检测（直连优先，VPN 回环回退，结论分开）

    /// 当前生效通道：必须有经典凭证 + 对应口真通；直连优先于 VPN 回环。
    /// 光口通没凭证、或只有远程凭证（RSD 隧道未建），都不算生效。
    var effectiveChannel: LCEffectiveChannel {
        guard slots[.classic] != nil else { return .none }
        if directProbe.state == .reachable { return .classicDirect }
        if vpnProbe.state == .reachable { return .classicVPNLoopback }
        return .none
    }

    /// ⚡️ 发光的唯一依据：通道真通。没配对/没测/测了不通 = 不亮。
    var isChannelLive: Bool { effectiveChannel != .none }

    /// 两条路由都探，结论分开存；生效判定按直连 > VPN 回环自动选。
    func checkChannels() async {
        guard !isCheckingChannels else { return }
        isCheckingChannels = true
        directProbe.state = .checking
        vpnProbe.state = .checking
        async let direct = Self.probeDirect(timeout: 2)
        async let vpn = Self.probeTCP(host: Self.loopbackHost,
                                      port: Self.loopbackPort, timeout: 3)
        let (directResult, vpnResult) = await (direct, vpn)
        let now = Date()
        directProbe = LCChannelProbe(
            state: directResult.reachable ? .reachable : .unreachable,
            detail: directResult.detail, checkedAt: now)
        vpnProbe = LCChannelProbe(
            state: vpnResult.reachable ? .reachable : .unreachable,
            detail: vpnResult.detail, checkedAt: now)
        isCheckingChannels = false
    }

    /// 图标/页面出现时用：没测过或结论超过 30 秒才重探，避免狂探。
    func refreshChannelsIfStale(maxAge: TimeInterval = 30) async {
        if let checkedAt = vpnProbe.checkedAt,
           Date().timeIntervalSince(checkedAt) < maxAge,
           directProbe.checkedAt != nil {
            return
        }
        await checkChannels()
    }

    /// 兼容旧调用名。
    func checkChannel() async { await checkChannels() }
    var probeState: LCLoopbackProbeState { vpnProbe.state }
    var probeDetail: String? { vpnProbe.detail }

    private static func probeDirect(timeout: TimeInterval) async
        -> (reachable: Bool, detail: String?) {
        var lastDetail: String?
        for host in directHosts {
            let result = await probeTCP(host: host, port: loopbackPort,
                                        timeout: timeout)
            if result.reachable {
                return (true, "\(host):\(loopbackPort) 有监听")
            }
            lastDetail = "\(host):\(loopbackPort) \(result.detail ?? "不通")"
        }
        return (false, lastDetail)
    }

    private static func probeTCP(host: String, port: UInt16,
                                 timeout: TimeInterval) async
        -> (reachable: Bool, detail: String?) {
        final class Box {
            private let lock = NSLock()
            private var resumed = false
            var continuation: CheckedContinuation<(reachable: Bool, detail: String?), Never>?
            func finish(_ value: (reachable: Bool, detail: String?)) {
                lock.lock()
                let shouldResume = !resumed
                resumed = true
                let cont = continuation
                lock.unlock()
                if shouldResume { cont?.resume(returning: value) }
            }
        }
        let box = Box()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            return (false, "端口无效")
        }
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: nwPort,
            using: .tcp)
        let queue = DispatchQueue(label: "LCV27Pairing.channelProbe")
        return await withCheckedContinuation { cont in
            box.continuation = cont
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    box.finish((true, nil))
                    connection.cancel()
                case .failed(let error):
                    box.finish((false, error.localizedDescription))
                    connection.cancel()
                case .cancelled:
                    box.finish((false, "连接已取消"))
                default:
                    break // waiting/preparing：等超时判定，不提前报死
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                box.finish((false, "超时（\(Int(timeout)) 秒无响应）"))
                connection.cancel()
            }
        }
    }

    /// 一句实话结论：分开说两条路由 + 当前生效哪条。
    var channelVerdict: String {
        if isCheckingChannels {
            return "正在检测：先探经典免 VPN 直连，再探 VPN 回环 \(Self.loopbackHost):\(Self.loopbackPort)…"
        }
        switch effectiveChannel {
        case .classicDirect:
            return "当前生效：经典免 VPN 直连（优先级最高）。只证明直连口通 + 有经典凭证，"
                + "不证明这份配对一定能装机/续签。"
        case .classicVPNLoopback:
            return "当前生效：VPN 回环 \(Self.loopbackHost):\(Self.loopbackPort)"
                + "（直连不通，已自动回退）。只证明回环口通 + 有经典凭证，不证明配对一定有效。"
        case .none:
            break
        }
        if slots[.classic] == nil, slots[.remote] != nil {
            return "只有远程配对：它走 RSD 隧道、不走经典回环，本页只存凭证、未建隧道，"
                + "所以通道不算通、⚡️ 不亮。导入经典配对后走直连/VPN 回环检测。"
        }
        if slots[.classic] == nil {
            if directProbe.state == .reachable || vpnProbe.state == .reachable {
                return "口有监听，但还没导入经典配对文件，光有口没凭证用不了，⚡️ 不亮。"
            }
            return "还没导入经典配对文件。通道优先级：经典免 VPN 直连优先，不通自动回退 "
                + "VPN 回环 \(Self.loopbackHost):\(Self.loopbackPort)。"
        }
        if directProbe.state == .notChecked && vpnProbe.state == .notChecked {
            return "有经典凭证，还没检测。点「检测双通道」：直连优先，不通回退 VPN 回环。"
        }
        return "经典凭证在，但直连和 VPN 回环都不通：开回环（reflect / LocalDevVPN 类）"
            + "或换到能直连的网络再测。纯蜂窝无回环时经典通道用不了。"
    }
}


// MARK: - 远程服务器（Anisette / 刷新服务，不是拉文件）

enum LCRemoteServerStatus: Equatable {
    case idle
    case testing
    case ok(String)
    case failed(String)
}

@MainActor
final class LCRemoteServerManager: ObservableObject {
    static let shared = LCRemoteServerManager()

    /// 远程 Anisette 服务器地址（持久化）。拉取成功后固定为当前节点。
    @Published var anisetteServerURL: String {
        didSet { UserDefaults.standard.set(anisetteServerURL, forKey: Self.anisetteKey) }
    }
    /// 远程刷新服务器地址（持久化）。只存配置 + 健康检查，刷新本体不在本文件。
    @Published var refreshServerURL: String {
        didSet { UserDefaults.standard.set(refreshServerURL, forKey: Self.refreshKey) }
    }
    @Published private(set) var anisetteStatus: LCRemoteServerStatus = .idle
    @Published private(set) var refreshStatus: LCRemoteServerStatus = .idle

    private static let anisetteKey = "LCV25RemoteServer.anisetteURL"
    private static let refreshKey = "LCV25RemoteServer.refreshURL"

    private init() {
        anisetteServerURL = UserDefaults.standard.string(forKey: Self.anisetteKey) ?? ""
        refreshServerURL = UserDefaults.standard.string(forKey: Self.refreshKey) ?? ""
    }

    /// 规范化：无协议头补 https://（用户明写 http:// 的保留，局域网自建常用；
    /// 明文 http 可能被 ATS 拦，失败会如实报），去尾斜杠，要求有 host。
    static func normalizedURL(_ raw: String) -> String? {
        var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return nil }
        if !url.contains("://") { url = "https://" + url }
        while url.hasSuffix("/") { url.removeLast() }
        guard let parsed = URL(string: url),
              let host = parsed.host, !host.isEmpty,
              parsed.scheme == "https" || parsed.scheme == "http" else { return nil }
        return url
    }

    private func httpGet(_ urlString: String) async throws -> (status: Int, data: Data) {
        guard let url = URL(string: urlString) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (http.statusCode, data)
    }

    /// 拉取/测试远程 Anisette：GET {url}/v3/client_info，
    /// 成功（2xx 且带 client_info）即加为自加节点并固定为当前节点。
    /// 只证明 client_info 通；provisioning / get_headers 未在此验。
    func pullAnisetteServer() async {
        guard anisetteStatus != .testing else { return }
        guard let base = Self.normalizedURL(anisetteServerURL) else {
            anisetteStatus = .failed("地址无效，填如 https://anisette.example.com")
            return
        }
        anisetteStatus = .testing
        do {
            let (code, data) = try await httpGet(base + "/v3/client_info")
            guard (200...299).contains(code) else {
                anisetteStatus = .failed("服务器回 HTTP \(code)，没拉到 Anisette 服务，未改当前节点")
                return
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let info = (json?["client_info"] as? String)
                ?? (json?["X-MMe-Client-Info"] as? String)
            guard let info, !info.isEmpty else {
                anisetteStatus = .failed("有响应但不带 client_info，不像 Anisette V3 服务器，未改当前节点")
                return
            }
            anisetteServerURL = base
            let pool = LCAnisetteNodePool.shared
            pool.addCustom(name: "远程 Anisette 服务器", rawURL: base)
            pool.pinnedURL = base
            anisetteStatus = .ok("已从远程服务器拉到 Anisette 服务并固定为当前节点（\(base)）。"
                + "只验了 client_info，激活/取头登录时再验。")
        } catch {
            anisetteStatus = .failed("连不上：\(error.localizedDescription)。未改当前节点")
        }
    }

    /// 刷新服务器健康检查：先 GET {url}/health，404 再 GET 根路径。
    /// 有 HTTP 响应只证明服务器在线，不证明刷新接口可用。
    func checkRefreshServer() async {
        guard refreshStatus != .testing else { return }
        guard let base = Self.normalizedURL(refreshServerURL) else {
            refreshStatus = .failed("地址无效，填如 https://refresh.example.com")
            return
        }
        refreshStatus = .testing
        do {
            var (code, _) = try await httpGet(base + "/health")
            var path = "/health"
            if code == 404 {
                (code, _) = try await httpGet(base + "/")
                path = "/（/health 为 404，已回退根路径）"
            }
            refreshServerURL = base
            if (200...299).contains(code) {
                refreshStatus = .ok("刷新服务器在线：GET \(path) 回 HTTP \(code)。"
                    + "只证明在线，刷新接口本身未在此验。")
            } else {
                refreshStatus = .failed("服务器有响应但 GET \(path) 回 HTTP \(code)，"
                    + "只证明在线，刷新接口是否可用未确认。")
            }
        } catch {
            refreshStatus = .failed("连不上：\(error.localizedDescription)")
        }
    }
}

// MARK: - SwiftUI 区（合并时放进设置页 Form/List）

/// 双通道检测区（⚡️ 页与配对区共用）：直连 / VPN 回环结论分开，
/// 当前生效通道标明。优先级固定：经典免 VPN 直连 > VPN 回环，
/// 直连不通自动回退，生效判定在 LCPairingManager.effectiveChannel。
struct LCChannelCheckSection: View {
    @ObservedObject private var pairing = LCPairingManager.shared

    var body: some View {
        Section {
            probeRow(title: "① 经典免 VPN 直连",
                     subtitle: "本机 lockdownd 直连口 \(LCPairingManager.directHosts.joined(separator: " / ")):\(LCPairingManager.loopbackPort)，优先",
                     probe: pairing.directProbe,
                     isEffective: pairing.effectiveChannel == .classicDirect)
            probeRow(title: "② VPN 回环",
                     subtitle: "\(LCPairingManager.loopbackHost):\(LCPairingManager.loopbackPort)（reflect / LocalDevVPN 类），直连不通时自动回退",
                     probe: pairing.vpnProbe,
                     isEffective: pairing.effectiveChannel == .classicVPNLoopback)
            HStack {
                Text("当前生效通道")
                Spacer()
                Text(pairing.effectiveChannel.label)
                    .font(.footnote)
                    .foregroundStyle(pairing.isChannelLive ? .green : .secondary)
            }
            Button {
                Task { await pairing.checkChannels() }
            } label: {
                HStack {
                    Text("检测双通道")
                    Spacer()
                    if pairing.isCheckingChannels { ProgressView() }
                }
            }
            .disabled(pairing.isCheckingChannels)
            Text(pairing.channelVerdict)
                .font(.footnote).foregroundStyle(.secondary)
        } header: {
            Text("回环双通道检测")
        } footer: {
            Text("⚡️ 只在通道真通时发光：有经典配对凭证 + 直连或 VPN 回环任一口通。"
                + "没配对、没检测、只有远程配对（RSD 隧道未建）都不亮。"
                + "探测只证明口有监听，不证明配对一定能装机/续签。")
        }
        .onAppear {
            Task { await pairing.refreshChannelsIfStale() }
        }
    }

    @ViewBuilder
    private func probeRow(title: String, subtitle: String,
                          probe: LCChannelProbe, isEffective: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                if isEffective {
                    Text("生效中")
                        .font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.green.opacity(0.18))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                }
                Spacer()
                stateText(probe.state)
            }
            Text(subtitle)
                .font(.footnote).foregroundStyle(.secondary)
            if let detail = probe.detail, probe.state == .unreachable {
                Text("细节：\(detail)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let checkedAt = probe.checkedAt {
                Text("检测于 \(checkedAt.formatted(date: .omitted, time: .standard))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func stateText(_ state: LCLoopbackProbeState) -> some View {
        switch state {
        case .notChecked:
            Text("未检测").font(.footnote).foregroundStyle(.secondary)
        case .checking:
            ProgressView()
        case .reachable:
            Text("口通").font(.footnote).foregroundStyle(.green)
        case .unreachable:
            Text("不通").font(.footnote).foregroundStyle(.red)
        }
    }
}

/// 配对区：经典/远程双槽各自状态 / 导入 / 删除 + 双通道检测。
/// 两份同时存、互不覆盖；从哪个槽导入都按文件实际分类落槽。
struct LCPairingSection: View {
    @ObservedObject private var pairing = LCPairingManager.shared
    @State private var importTarget: LCPairingChannel?
    @State private var deleteTarget: LCPairingChannel?

    var body: some View {
        Section {
            slotRow(.classic)
            slotRow(.remote)
            if let notice = pairing.lastNotice {
                Text(notice).font(.footnote).foregroundStyle(.orange)
            }
            if let error = pairing.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("设备配对（双槽：经典 + 远程）")
        } footer: {
            Text("经典与远程两份同时保存、互不覆盖，各自导入/删除。"
                + "经典走回环（直连优先、VPN 回环回退）；远程走 RSD 隧道（本页只存凭证、未建隧道）。"
                + "原始文件只存钥匙串，界面只显示键名，凭证内容不进日志。")
        }
        .fileImporter(
            isPresented: Binding(get: { importTarget != nil },
                                 set: { if !$0 { importTarget = nil } }),
            allowedContentTypes: [
                UTType(filenameExtension: "plist") ?? .data,
                .json, .data,
            ]
        ) { result in
            let expecting = importTarget
            importTarget = nil
            switch result {
            case .success(let urls):
                pairing.importFile(at: urls, expecting: expecting)
            case .failure(let error):
                pairing.lastError = "导入取消/失败：\(error.localizedDescription)"
            }
        }
        .confirmationDialog("删除这份配对凭证？",
                            isPresented: Binding(get: { deleteTarget != nil },
                                                 set: { if !$0 { deleteTarget = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let target = deleteTarget { pairing.deletePairing(target) }
                deleteTarget = nil
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("只删这一槽，另一份不受影响。原始文件会从钥匙串删掉，之后要用需重新导入。")
        }
        LCChannelCheckSection()
    }

    @ViewBuilder
    private func slotRow(_ channel: LCPairingChannel) -> some View {
        let state = pairing.slot(channel)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(channel.label)
                    Text(statusLine(state))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text(state != nil ? "已保存" : "未导入")
                    .font(.footnote)
                    .foregroundStyle(state != nil ? .green : .secondary)
            }
            if let keys = state?.detectedKeys, !keys.isEmpty {
                Text("识别到的键：\(keys.joined(separator: "、"))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                Button(state != nil ? "导入新文件（只换这一槽）" : "导入\(channel.shortLabel)配对文件") {
                    importTarget = channel
                }
                .buttonStyle(.borderless)
                Spacer()
                if state != nil {
                    Button("删除", role: .destructive) { deleteTarget = channel }
                        .buttonStyle(.borderless)
                }
            }
            .font(.footnote)
        }
    }

    private func statusLine(_ state: LCPairingSlotState?) -> String {
        guard let state else { return "端内直装、同步与内置 JIT 必需" }
        var parts: [String] = []
        if let name = state.fileName { parts.append(name) }
        if state.byteCount > 0 {
            parts.append(ByteCountFormatter.string(
                fromByteCount: Int64(state.byteCount), countStyle: .file))
        }
        if let date = state.importedAt {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            parts.append(formatter.string(from: date))
        }
        return parts.isEmpty ? "已导入（存钥匙串）" : parts.joined(separator: " · ")
    }
}

/// 远程服务器区：远程 Anisette 拉取固定 + 远程刷新服务器健康检查。
struct LCRemoteServerSection: View {
    @ObservedObject private var remote = LCRemoteServerManager.shared
    @ObservedObject private var pool = LCAnisetteNodePool.shared

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                Text("远程 Anisette 服务器")
                Text("当前节点：\(pool.pinnedURL ?? "自动换活节点（公共节点）")")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            TextField("地址，如 https://anisette.example.com",
                      text: $remote.anisetteServerURL)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .keyboardType(.URL)
            Button {
                Task { await remote.pullAnisetteServer() }
            } label: {
                HStack {
                    Text("从远程服务器拉取并固定为当前节点")
                    Spacer()
                    if remote.anisetteStatus == .testing { ProgressView() }
                }
            }
            .disabled(remote.anisetteServerURL.isEmpty
                      || remote.anisetteStatus == .testing)
            statusText(remote.anisetteStatus)

            VStack(alignment: .leading, spacing: 2) {
                Text("远程刷新服务器")
                Text("填了先存配置，这里只做健康检查")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            TextField("地址，如 https://refresh.example.com",
                      text: $remote.refreshServerURL)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .keyboardType(.URL)
            Button {
                Task { await remote.checkRefreshServer() }
            } label: {
                HStack {
                    Text("检测刷新服务器")
                    Spacer()
                    if remote.refreshStatus == .testing { ProgressView() }
                }
            }
            .disabled(remote.refreshServerURL.isEmpty
                      || remote.refreshStatus == .testing)
            statusText(remote.refreshStatus)
        } header: {
            Text("远程服务器")
        } footer: {
            Text("这里的「远程拉取」不是拉文件：是从你填的远程服务器拉 Anisette 服务"
                + "（GET /v3/client_info，成功后固定为当前节点）和刷新服务状态。"
                + "配对文件仍在本机导入、存钥匙串，不经过远程服务器。")
        }
    }

    @ViewBuilder
    private func statusText(_ status: LCRemoteServerStatus) -> some View {
        if case .ok(let message) = status {
            Text(message).font(.footnote).foregroundStyle(.green)
        } else if case .failed(let message) = status {
            Text(message).font(.footnote).foregroundStyle(.red)
        } else {
            EmptyView()
        }
    }
}

/// 一行接入用：配对区 + 远程服务器区（放进 Form/List 即可）。
struct LCPairingRemoteSection: View {
    var body: some View {
        LCPairingSection()
        LCRemoteServerSection()
    }
}
