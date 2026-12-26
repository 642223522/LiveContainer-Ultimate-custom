// LCPairingRemote.swift — 缝合怪 V25（待合并）
// ① 配对导入双通道：经典配对（lockdownd plist）与远程配对（RemotePairing）
//    自动分类，原始文件存 Keychain（LCKeychain），界面只显示键名不显示内容。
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
}

enum LCLoopbackProbeState: Equatable {
    case notChecked
    case checking
    case reachable
    case unreachable
}

@MainActor
final class LCPairingManager: ObservableObject {
    static let shared = LCPairingManager()

    @Published private(set) var channel: LCPairingChannel?
    @Published private(set) var fileName: String?
    @Published private(set) var byteCount: Int = 0
    @Published private(set) var importedAt: Date?
    /// 识别到的键名（只有键名，永不含值——值是凭证本体）
    @Published private(set) var detectedKeys: [String] = []
    @Published private(set) var probeState: LCLoopbackProbeState = .notChecked
    @Published private(set) var probeDetail: String?
    @Published var lastError: String?

    private static let keychainAccount = "pairing.raw"
    private static let metaKey = "LCV25Pairing.meta"
    private static let maxBytes = 5 * 1024 * 1024
    static let loopbackHost = "10.7.0.1"
    static let loopbackPort: UInt16 = 62078

    private struct Meta: Codable {
        var channel: LCPairingChannel
        var fileName: String
        var byteCount: Int
        var importedAt: Date
        var detectedKeys: [String]
    }

    private init() {
        let raw = LCKeychain.read(account: Self.keychainAccount)
        if let data = UserDefaults.standard.data(forKey: Self.metaKey),
           let meta = try? JSONDecoder().decode(Meta.self, from: data) {
            if raw != nil {
                channel = meta.channel
                fileName = meta.fileName
                byteCount = meta.byteCount
                importedAt = meta.importedAt
                detectedKeys = meta.detectedKeys
            } else {
                // 元数据在、钥匙串没了（重装等）：清掉假状态，不装有配对
                UserDefaults.standard.removeObject(forKey: Self.metaKey)
            }
        } else if let raw, let hit = Self.classify(raw) {
            // 钥匙串有、元数据丢了：从原始文件重新分类恢复状态
            channel = hit.channel
            byteCount = raw.count
            detectedKeys = hit.keys
        }
    }

    var isImported: Bool { channel != nil }

    /// 原始配对数据（给后续 lockdownd / RSD 通道本体用）。
    func rawPairingData() -> Data? {
        LCKeychain.read(account: Self.keychainAccount)
    }

    // MARK: 导入 / 删除

    func importFile(at url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            importData(data, fileName: url.lastPathComponent)
        } catch {
            lastError = "读不了这个文件：\(error.localizedDescription)"
        }
    }

    func importData(_ data: Data, fileName name: String) {
        lastError = nil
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
                + "也没有远程配对的 identifier/privateKey/publicKey 或 remotePairing。没导入，原有配对未动。"
            return
        }
        // 单槽位：新导入覆盖旧的。LCKeychain.write 无返回值，写完读回核对。
        LCKeychain.write(data, account: Self.keychainAccount)
        guard LCKeychain.read(account: Self.keychainAccount) == data else {
            LCKeychain.delete(account: Self.keychainAccount)
            channel = nil; fileName = nil; byteCount = 0
            importedAt = nil; detectedKeys = []
            UserDefaults.standard.removeObject(forKey: Self.metaKey)
            lastError = "存钥匙串失败，已清掉这次导入（旧配对也已被覆盖，需要重新导入）"
            return
        }
        let meta = Meta(channel: hit.channel, fileName: name,
                        byteCount: data.count, importedAt: Date(),
                        detectedKeys: hit.keys)
        if let encoded = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(encoded, forKey: Self.metaKey)
        }
        channel = meta.channel
        fileName = meta.fileName
        byteCount = meta.byteCount
        importedAt = meta.importedAt
        detectedKeys = meta.detectedKeys
        probeState = .notChecked
        probeDetail = nil
    }

    func deletePairing() {
        LCKeychain.delete(account: Self.keychainAccount)
        UserDefaults.standard.removeObject(forKey: Self.metaKey)
        channel = nil; fileName = nil; byteCount = 0
        importedAt = nil; detectedKeys = []
        probeState = .notChecked
        probeDetail = nil
        lastError = nil
    }

    /// 分类：解析 plist（XML/二进制）或 JSON，递归收集键名后按特征键判定。
    /// 远程优先看 remotePairing 键；经典要求核心四键至少命中两个，
    /// 远程要求 identifier + (privateKey|publicKey)。只命中零散键 = 认不出。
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

    // MARK: 通道检测（只探经典回环口）

    /// 探 TCP 10.7.0.1:62078。只证明回环口有没有监听，
    /// 不证明配对有效、更不证明能装机；远程配对根本不走这个口。
    func checkChannel() async {
        guard probeState != .checking else { return }
        probeState = .checking
        probeDetail = nil
        let result = await Self.probeLoopback(timeout: 3)
        probeState = result.reachable ? .reachable : .unreachable
        probeDetail = result.detail
    }

    private static func probeLoopback(timeout: TimeInterval) async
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
        let connection = NWConnection(
            host: NWEndpoint.Host(loopbackHost),
            port: NWEndpoint.Port(rawValue: loopbackPort)!,
            using: .tcp)
        let queue = DispatchQueue(label: "LCV25Pairing.loopbackProbe")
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

    /// 按当前通道 + 探测结果给一句实话结论。
    var channelVerdict: String {
        let endpoint = "\(Self.loopbackHost):\(Self.loopbackPort)"
        switch (channel, probeState) {
        case (_, .checking):
            return "正在探回环口 \(endpoint)…"
        case (.remote, .reachable), (.remote, .unreachable):
            return "远程配对不走 \(endpoint)，上面探的是经典回环口，与远程通道无关。"
                + "远程通道需要 RSD 隧道，本页只存凭证、未建隧道，通不通要等通道本体合并后验。"
        case (.remote, .notChecked):
            return "远程配对走 RSD 隧道，不走经典回环口 \(endpoint)；"
                + "本页只存凭证、未建隧道。"
        case (.classic, .reachable):
            return "经典回环口 \(endpoint) 有监听。只证明口通，不证明这份配对有效或能装机。"
        case (.classic, .unreachable):
            return "经典回环口 \(endpoint) 不通：先开回环（reflect / LocalDevVPN 类）再测；"
                + "纯蜂窝无回环时经典通道用不了。"
        case (.classic, .notChecked):
            return "经典配对走回环口 \(endpoint)，点「检测通道」探一下通不通。"
        case (nil, .reachable):
            return "回环口 \(endpoint) 有监听，但还没导入配对文件，光有口没凭证用不了。"
        case (nil, .unreachable):
            return "回环口 \(endpoint) 不通，也还没导入配对文件。"
        case (nil, .notChecked):
            return "导入配对文件后自动分经典/远程；经典走回环口，远程走 RSD 隧道。"
        }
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

/// 配对区：状态 / 导入（fileImporter）/ 删除 / 通道检测。
struct LCPairingSection: View {
    @ObservedObject private var pairing = LCPairingManager.shared
    @State private var showImporter = false
    @State private var confirmDelete = false

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("设备配对凭证")
                    Text(statusLine)
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text(pairing.channel?.label ?? "未导入")
                    .font(.footnote)
                    .foregroundStyle(pairing.isImported ? .green : .secondary)
            }
            if !pairing.detectedKeys.isEmpty {
                Text("识别到的键：\(pairing.detectedKeys.joined(separator: "、"))")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Button(pairing.isImported ? "导入新配对文件（覆盖旧的）" : "导入配对文件") {
                showImporter = true
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [
                    UTType(filenameExtension: "plist") ?? .data,
                    .json, .data,
                ]
            ) { result in
                switch result {
                case .success(let urls):
                    pairing.importFile(at: urls)
                case .failure(let error):
                    pairing.lastError = "导入取消/失败：\(error.localizedDescription)"
                }
            }

            Button {
                Task { await pairing.checkChannel() }
            } label: {
                HStack {
                    Text("检测通道（探 \(LCPairingManager.loopbackHost):\(LCPairingManager.loopbackPort)）")
                    Spacer()
                    if pairing.probeState == .checking {
                        ProgressView()
                    } else if pairing.probeState == .reachable {
                        Text("回环口通").font(.footnote).foregroundStyle(.green)
                    } else if pairing.probeState == .unreachable {
                        Text("回环口不通").font(.footnote).foregroundStyle(.red)
                    }
                }
            }
            .disabled(pairing.probeState == .checking)

            Text(pairing.channelVerdict)
                .font(.footnote).foregroundStyle(.secondary)
            if let detail = pairing.probeDetail,
               pairing.probeState == .unreachable {
                Text("探测细节：\(detail)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error = pairing.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }

            if pairing.isImported {
                Button("删除配对凭证", role: .destructive) {
                    confirmDelete = true
                }
                .confirmationDialog("删除配对凭证？", isPresented: $confirmDelete,
                                    titleVisibility: .visible) {
                    Button("删除", role: .destructive) { pairing.deletePairing() }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("原始文件会从钥匙串删掉，之后直装/JIT 通道要用需重新导入。")
                }
            }
        } header: {
            Text("设备配对（双通道）")
        } footer: {
            Text("经典配对（HostID/SystemBUID/证书键）走回环口；"
                + "远程配对（identifier/privateKey/publicKey 或 remotePairing）走 RSD 隧道。"
                + "原始文件只存钥匙串，界面只显示键名。单槽位，导入新的覆盖旧的。")
        }
    }

    private var statusLine: String {
        guard pairing.isImported else {
            return "端内直装、同步与内置 JIT 必需"
        }
        var parts: [String] = []
        if let name = pairing.fileName { parts.append(name) }
        if pairing.byteCount > 0 {
            parts.append(ByteCountFormatter.string(
                fromByteCount: Int64(pairing.byteCount), countStyle: .file))
        }
        if let date = pairing.importedAt {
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
