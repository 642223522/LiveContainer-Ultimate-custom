// LCAnisetteNodes.swift — 缝合怪 V39（V25 恢复 + SideInstaller 规则）
// 公共 Anisette 节点池。默认 iLoader（SideInstaller/isideload 默认，
// macOS ADI），其次 jkcoxson；不用 Gnoix 官方节点。

import Foundation

struct LCAnisetteNode: Identifiable, Codable, Equatable {
    var id: String { url }
    let name: String
    let url: String          // 无尾斜杠，如 https://mac-ani.jkcoxson.com
    let isCustom: Bool

    static let builtIns: [LCAnisetteNode] = [
        LCAnisetteNode(name: "iLoader (Mac ADI)", url: "https://ani.iloader.app", isCustom: false),
        LCAnisetteNode(name: "jkcoxson (Mac ADI)", url: "https://mac-ani.jkcoxson.com", isCustom: false),
        LCAnisetteNode(name: "iLoader 2 (Mac ADI)", url: "https://ani2.iloader.app", isCustom: false),
        LCAnisetteNode(name: "lillq", url: "https://anisette.lillq.me", isCustom: false),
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
            url: url, isCustom: true))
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

    /// 候选顺序：固定节点只试它；自动 = 上次成功 → 其余按序，跳过冷却中。
    func candidates() -> [LCAnisetteNode] {
        if let pinnedURL, let node = allNodes.first(where: { $0.url == pinnedURL }) {
            return [node]
        }
        let now = Date()
        var ordered = allNodes
        if let lastGoodURL, let idx = ordered.firstIndex(where: { $0.url == lastGoodURL }) {
            ordered.insert(ordered.remove(at: idx), at: 0)
        }
        let alive = ordered.filter { (cooldownUntil[$0.url] ?? .distantPast) <= now }
        return alive.isEmpty ? ordered : alive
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
