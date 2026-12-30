// LCAnisetteNodes.swift — 缝合怪 V39（V25 恢复 + SideInstaller 规则）
// 公共 Anisette 节点池。默认 iLoader（SideInstaller/isideload 默认，
// macOS ADI），其次 jkcoxson；不用 Gnoix 官方节点。

import Foundation

struct LCAnisetteNode: Identifiable, Codable, Equatable {
    var id: String { url }
    let name: String
    let url: String          // 无尾斜杠，如 https://mac-ani.jkcoxson.com
    let isCustom: Bool
    /// ADI 库别（照 SideInstaller ADILibrary）：android 的 Apple 拒
    /// 登录票据（-80046），默认不选、只能手动固定；ani.sidestore.io
    /// 家族即此类（此前 503 根源），标清不当默认。
    var library: String = "mac"
    /// V89: 国内直连（不用开 VPN 就能连上）。直连节点即使
    /// 是 Android ADI 也进自动候选排最后兜底：不开 VPN 时
    /// Mac 节点全超时，自动落到直连节点，不用手动固定。
    var direct: Bool = false
    var autoEligible: Bool { library != "android" || direct }
    enum CodingKeys: String, CodingKey { case name, url, isCustom, library, direct }
    init(name: String, url: String, isCustom: Bool, library: String = "mac",
         direct: Bool = false) {
        self.name = name; self.url = url; self.isCustom = isCustom
        self.library = library; self.direct = direct
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        url = try c.decode(String.self, forKey: .url)
        isCustom = try c.decode(Bool.self, forKey: .isCustom)
        library = try c.decodeIfPresent(String.self, forKey: .library) ?? "custom"
        direct = try c.decodeIfPresent(Bool.self, forKey: .direct) ?? false
    }
    var libraryLabel: String {
        let base: String
        switch library {
        case "mac": base = "Mac ADI"
        case "newerMac": base = "Mac ADI（新）"
        case "windows": base = "Windows ADI"
        case "pool": base = "lillq 池"
        case "android": base = direct ? "Android ADI · 自动兜底" : "Android ADI · 默认不选"
        default: base = "自定义"
        }
        return direct ? "国内直连 · \(base)" : base
    }

    /// 公开清单全收（V40）：servers.sidestore.io/servers.json 22 个
    /// （2026-12-27 拉取）+ SideInstaller extras（iLoader/iLoader 2/
    /// StikStore×2，jkcoxson/lillq 与清单重合去重）= 26 个。
    /// V89 加内置直连：StikStore 原站 ani.stikstore.app（Mac ADI，
    /// 2026-12-30 实测 client_info 活，国内教程推荐）+ SteX
    /// ani.xu30.top 标国内直连进自动兜底（服务器在国内、不用
    /// 开 VPN 直连，公开实测登录成功）= 27 个。
    /// 顺序即自动优先序：iLoader → jkcoxson → 其余 Mac → lillq →
    /// Windows → 国内直连兜底 → Android（默认不选排最后）。
    /// Gnoix 官方节点不在内。
    static let builtIns: [LCAnisetteNode] = [
        .init(name: "iLoader", url: "https://ani.iloader.app", isCustom: false, library: "mac"),
        .init(name: "jkcoxson", url: "https://mac-ani.jkcoxson.com", isCustom: false, library: "newerMac"),
        .init(name: "iLoader 2", url: "https://ani2.iloader.app", isCustom: false, library: "mac"),
        .init(name: "StikStore", url: "https://ani3.stikstore.app", isCustom: false, library: "mac"),
        .init(name: "StikStore 2", url: "https://ani2.stikstore.app", isCustom: false, library: "mac"),
        .init(name: "StikStore 原站", url: "https://ani.stikstore.app", isCustom: false, library: "mac"),
        .init(name: "SideStore (New)", url: "https://new.ani.sidestore.io", isCustom: false, library: "mac"),
        .init(name: "jkcoxson 2", url: "https://ani.jkcoxson.com", isCustom: false, library: "newerMac"),
        .init(name: "Lill q", url: "https://anisette.lillq.me", isCustom: false, library: "pool"),
        .init(name: "SideStore (Windows ADI)", url: "https://win.ani.sidestore.io", isCustom: false, library: "windows"),
        .init(name: "SteX（国内直连）", url: "https://ani.xu30.top", isCustom: false, library: "android", direct: true),
        .init(name: "SideStore", url: "https://ani.sidestore.io", isCustom: false, library: "android"),
        .init(name: "SideStore (.app)", url: "https://ani.sidestore.app", isCustom: false, library: "android"),
        .init(name: "SideStore (.zip)", url: "https://ani.sidestore.zip", isCustom: false, library: "android"),
        .init(name: "SideStore (.xyz)", url: "https://ani.846969.xyz", isCustom: false, library: "android"),
        .init(name: "nythepegasus", url: "https://ani.npeg.us", isCustom: false, library: "android"),
        .init(name: "Macley", url: "http://5.249.163.88:6969", isCustom: false, library: "android"),
        .init(name: "WE. Studio", url: "https://anisette.wedotstud.io", isCustom: false, library: "android"),
        .init(name: "owoellen", url: "https://ani.owoellen.rocks", isCustom: false, library: "android"),
        .init(name: "iDH Server", url: "https://ani.idevicehacked.com", isCustom: false, library: "android"),
        .init(name: "neoarz", url: "https://ani.neoarz.com", isCustom: false, library: "android"),
        .init(name: "pythonplayer123", url: "https://ani3server.fly.dev", isCustom: false, library: "android"),
        .init(name: "Jayden's Server", url: "https://ani.jaydenha.uk", isCustom: false, library: "android"),
        .init(name: "crystall1nedev's server", url: "https://anisette.crystall1ne.dev", isCustom: false, library: "android"),
        .init(name: "ethxn's omnisette server :3", url: "https://omni.ethxn.xyz", isCustom: false, library: "android"),
        .init(name: "koremi", url: "https://ani.sjwon0368.dpdns.org", isCustom: false, library: "android"),
        .init(name: "uwucloud", url: "https://ani.uwucloud.fun", isCustom: false, library: "android"),
    ]
}

@MainActor
final class LCAnisetteNodePool: ObservableObject {
    static let shared = LCAnisetteNodePool()

    @Published private(set) var customNodes: [LCAnisetteNode] = []
    /// nil = 自动（上次成功优先、失败换下一个）；非 nil = 用户固定节点
    @Published var pinnedURL: String? {
        didSet { UserDefaults.standard.set(pinnedURL, forKey: Self.pinnedKey) }
    }
    @Published private(set) var lastGoodURL: String?
    @Published private(set) var probing = false

    private var cooldownUntil: [String: Date] = [:]
    private static let customKey = "LCV25Anisette.customNodes"
    private static let pinnedKey = "LCV25Anisette.pinnedURL"
    private static let lastGoodKey = "LCV25Anisette.lastGoodURL"
    private static let cooldown: TimeInterval = 600

    var allNodes: [LCAnisetteNode] { LCAnisetteNode.builtIns + customNodes }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.customKey),
           let decoded = try? JSONDecoder().decode([LCAnisetteNode].self, from: data) {
            customNodes = decoded
        }
        pinnedURL = UserDefaults.standard.string(forKey: Self.pinnedKey)
        lastGoodURL = UserDefaults.standard.string(forKey: Self.lastGoodKey)
    }

    func addCustom(name: String, rawURL: String) {
        var url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !url.lowercased().hasPrefix("http") { url = "https://" + url }
        while url.hasSuffix("/") { url.removeLast() }
        guard URL(string: url) != nil,
              !allNodes.contains(where: { $0.url == url }) else { return }
        customNodes.append(LCAnisetteNode(
            name: name.isEmpty ? (URL(string: url)?.host ?? url) : name,
            url: url, isCustom: true, library: "custom"))
        persistCustom()
    }

    func removeCustom(_ node: LCAnisetteNode) {
        customNodes.removeAll { $0.url == node.url }
        if pinnedURL == node.url { pinnedURL = nil }
        persistCustom()
    }

    private func persistCustom() {
        if let data = try? JSONEncoder().encode(customNodes) {
            UserDefaults.standard.set(data, forKey: Self.customKey)
        }
    }

    /// 健康检测结果：url → 延迟 ms（nil 值 = 检测过不通；无键 = 未检测）。
    @Published private(set) var health: [String: Int?] = [:]
    @Published private(set) var healthChecking = false

    /// 并发探测全部节点 /v3/client_info（自定义节点一并），活的记延迟。
    func checkHealth() async {
        guard !healthChecking else { return }
        healthChecking = true
        defer { healthChecking = false }
        let nodes = allNodes
        let results = await withTaskGroup(of: (String, Int?).self) { group in
            for node in nodes {
                group.addTask {
                    let start = Date()
                    let ok = await Self.probeAlive(node)
                    return (node.url, ok ? Int(Date().timeIntervalSince(start) * 1000) : nil)
                }
            }
            var out: [String: Int?] = [:]
            for await (url, ms) in group { out[url] = ms }
            return out
        }
        health = results
    }

    private static func probeAlive(_ node: LCAnisetteNode) async -> Bool {
        guard let url = URL(string: node.url + "/v3/client_info") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              ((json["client_info"] as? String) ?? (json["X-MMe-Client-Info"] as? String))?.isEmpty == false
        else { return false }
        return true
    }

    /// 候选顺序：固定节点只试它（手动可选 Android，标清后果）；
    /// 自动 = 上次成功恒第一 → 健康活的优先 → 其余按序，
    /// 跳过冷却，Android ADI 默认不选（Apple 拒票据 -80046）。
    /// V79: 健康重排后 lastGood 仍第一（旧版 lastGood 没被
    /// 健康检测覆盖时会被 alive 挤到后面）；唯一例外是
    /// lastGood 冷却中且还有别的节点——保留现口径跳过它，
    /// 全冷却时它照样第一。
    func candidates(ignoringPin: Bool = false) -> [LCAnisetteNode] {
        if !ignoringPin, let pinnedURL,
           let node = allNodes.first(where: { $0.url == pinnedURL }) {
            return [node]
        }
        let now = Date()
        var ordered = allNodes.filter(\.autoEligible)
        if let lastGoodURL, let idx = ordered.firstIndex(where: { $0.url == lastGoodURL }) {
            ordered.insert(ordered.remove(at: idx), at: 0)
        }
        let notCooling = ordered.filter { (cooldownUntil[$0.url] ?? .distantPast) <= now }
        let base = notCooling.isEmpty ? ordered : notCooling
        // 健康检测过且活的排前（保持原相对序）。
        let alive = base.filter { (health[$0.url] ?? nil) != nil }
        let rest = base.filter { (health[$0.url] ?? nil) == nil }
        var result = alive + rest
        // lastGood 恒第一：只要它在 base 里（没冷却，或
        // 全冷却），健康重排后仍挪回最前。
        if let lastGoodURL,
           let idx = result.firstIndex(where: { $0.url == lastGoodURL }),
           idx != 0 {
            result.insert(result.remove(at: idx), at: 0)
        }
        return result
    }

    func markGood(_ node: LCAnisetteNode) {
        lastGoodURL = node.url
        cooldownUntil[node.url] = nil
        UserDefaults.standard.set(node.url, forKey: Self.lastGoodKey)
    }

    func markBad(_ node: LCAnisetteNode) {
        cooldownUntil[node.url] = Date().addingTimeInterval(Self.cooldown)
    }

    /// 探测单个节点：/v3/client_info 通即活。返回 client_info（顺带给客户端用）。
    func probe(_ node: LCAnisetteNode) async -> (clientInfo: String, userAgent: String)? {
        guard let url = URL(string: node.url + "/v3/client_info") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) == true,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = (json["client_info"] as? String) ?? (json["X-MMe-Client-Info"] as? String),
              !info.isEmpty else { return nil }
        // GSA 对 <macOS;...> 形式回 503，统一成 <Mac OS X;...>（历史验证口径）
        let normalized = info.replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
        let agent = (json["user_agent"] as? String) ?? (json["User-Agent"] as? String)
            ?? "akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"
        return (normalized, agent)
    }

    /// 找第一个活节点；全挂返回 nil（调用方明说，不静默）。
    func firstAlive() async -> (node: LCAnisetteNode, clientInfo: String, userAgent: String)? {
        probing = true
        defer { probing = false }
        for node in candidates() {
            if let hit = await probe(node) {
                markGood(node)
                return (node, hit.clientInfo, hit.userAgent)
            }
            markBad(node)
        }
        return nil
    }
}
