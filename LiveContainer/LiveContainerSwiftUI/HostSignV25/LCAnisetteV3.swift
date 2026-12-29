// LCAnisetteV3.swift — 缝合怪 V27 子任务B（登录换现成实现）
// Anisette V3 客户端，按 proven 开源实现的公开协议口径自写（未复制源码）：
//   协议参照 SideStore/AltStore FetchAnisetteDataOperation（AGPL，仅参照帧格式）
//   与 nab138/isideload（MIT）RemoteV3AnisetteProvider 的流程：
//   GET  <node>/v3/client_info        -> {client_info, user_agent}
//   WSS  <node>/v3/provisioning_session，服务器先说话，文本帧 JSON，result 驱动：
//        GiveIdentifier          -> 回 {"identifier": base64(16B)}
//        GiveStartProvisioningData -> 向 Apple midStartProvisioning 换 spim 回 {"spim"}
//        GiveEndProvisioningData{cpim} -> 向 Apple midFinishProvisioning 换 ptm/tk 回 {"ptm","tk"}
//        ProvisioningSuccess{adi_pb} -> 存 Keychain
//        mid* 地址来自 GET gsa.apple.com/grandslam/GsService2/lookup 的 urls 袋。
//   POST <node>/v3/get_headers {identifier, adi_pb}
//        -> {result, X-Apple-I-MD, X-Apple-I-MD-M, X-Apple-I-MD-RINFO}
//        result=GetHeadersError 且 message 含 -45061 = 未激活，清 adi.pb 重激活一次。
//   X-Apple-I-MD-LU = 大写 hex SHA-256(identifier 字节)，X-Mme-Device-Id =
//   identifier 字节拼的 UUID 大写串，均由客户端派生（服务器不给）。
// V26 根因：旧 LCAnisetteClient.provision() 自创协议——连接后立刻以二进制帧
// 发 identifier、从不做 midStart/midFinish 两趟 Apple 往返、等 adi_pb 直达；
// 服务器按状态机等文本帧/直接关连接，客户端 send/receive 抛 ENOTCONN
// （本地化即「Socket 未连接」）。本文件取代其 fetchHeaders 路径；旧文件不在
// 本子任务可改范围内，留作死代码（LCKeychain/LCAnisetteHeaders 类型仍复用）。
// 红线：只公共节点 jkcoxson/lillq+自加（节点池 LCAnisetteNodePool 不变），
// 无 Gnoix 官方节点、无 ani.sidestore.io；adi.pb 只进 Keychain，登出不删。

import CommonCrypto
import Foundation

enum LCAnisetteError: LocalizedError {
    case noAliveNode
    case needsProvisioning
    case server(String)
    var errorDescription: String? {
        switch self {
        case .noAliveNode: return "公共 Anisette 节点全连不上，稍后再试或自加节点"
        case .needsProvisioning: return "该节点尚未激活设备身份"
        case .server(let msg): return msg
        }
    }
}

struct LCAnisetteHeaders {
    let node: LCAnisetteNode
    let clientInfo: String
    let userAgent: String
    let values: [String: String]
}

/// V79: 登录试通的身份记录（identifier + 节点）。
/// 此前成功身份只记在会话里，登出清会话后重登又从当前
/// 随机/漂移身份试起、-29004 轮换几轮才碰上能用的。
/// 独立落盘后重登先恢复它先试；被 -29004 拒掉即清除，
/// 不再恢复被拒身份。只记身份与节点，不含任何票据/密码。
struct LCProvenAnisetteIdentity: Codable, Equatable {
    let identifier: String
    let nodeURL: String
}

final class LCAnisetteV3 {
    static let shared = LCAnisetteV3()

    private let session: URLSession
    private var cachedProvisioningURLs: (start: URL, end: URL)?

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config)
    }

    // MARK: - 设备身份（identifier 恒定，adi.pb 按节点）

    /// 与旧客户端同一 UserDefaults 键，避免换实现后身份漂移。
    var identifier: UUID {
        let key = "LCV25Anisette.identifier"
        // V56: identifier 只存沙盒 defaults 时，沙盒丢失/
        // 换 bundle 会换身份、adi.pb 对不上。同步镜像进
        // LCKeychain 三路，任一存活恢复同一身份并回写。
        // V75: 钥匙串三路镜像（带戳择新）为准，沙盒 defaults
        // 只是副本。旧版 defaults 优先还会反写镜像：覆盖安装
        // 换沙盒后 defaults 里是旧身份、镜像里是登录身份时，
        // 身份被旧值覆盖，apptokens ec=-22411 登录像掉了。
        if let mirrored = LCKeychain.read(account: "anisette.identifier"),
           let raw = String(data: mirrored, encoding: .utf8),
           let uuid = UUID(uuidString: raw) {
            if UserDefaults.standard.string(forKey: key) != raw {
                UserDefaults.standard.set(raw, forKey: key)
            }
            return uuid
        }
        if let raw = UserDefaults.standard.string(forKey: key),
           let uuid = UUID(uuidString: raw) {
            LCKeychain.write(Data(raw.utf8),
                             account: "anisette.identifier")
            return uuid
        }
        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: key)
        LCKeychain.write(Data(uuid.uuidString.utf8),
                         account: "anisette.identifier")
        return uuid
    }

    private var identifierBytes: [UInt8] {
        let t = identifier.uuid
        return [t.0, t.1, t.2, t.3, t.4, t.5, t.6, t.7,
                t.8, t.9, t.10, t.11, t.12, t.13, t.14, t.15]
    }

    private var identifierBase64: String {
        Data(identifierBytes).base64EncodedString()
    }

    /// X-Apple-I-MD-LU：identifier 字节 SHA-256 的大写 hex（proven 口径）。
    var mdLu: String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        let bytes = identifierBytes
        bytes.withUnsafeBufferPointer { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(bytes.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()  // 上游 hex::encode 小写
    }

    var deviceID: String { identifier.uuidString.lowercased() }  // 上游 Uuid::to_string 小写

    private func adiKey(for node: LCAnisetteNode) -> String {
        adiKey(forURL: node.url)
    }

    private func adiKey(forURL url: String) -> String { "adi_pb.\(url)" }

    // MARK: - 试通身份记录（V79）

    /// LCKeychain 落盘即三路镜像同既有（钥匙串+App Group+
    /// 沙盒文件，绑 Team 主存同写），再加 defaults 副本：
    /// 沙盒/镜像任一存活都能恢复记录并回写其余。
    private static let provenAccount = "anisette.provenIdentity"
    private static let provenDefaultsKey = "LCV25Anisette.provenIdentity"

    private static func decodeProven(
        _ data: Data) -> LCProvenAnisetteIdentity? {
        guard let decoded = try? JSONDecoder().decode(
                LCProvenAnisetteIdentity.self, from: data),
              UUID(uuidString: decoded.identifier) != nil,
              !decoded.nodeURL.isEmpty else { return nil }
        return decoded
    }

    /// 试通身份记录；钥匙串镜像为准，defaults 副本兜底
    /// 并回写镜像（同 identifier 的 V75 口径，defaults
    /// 不反写覆盖镜像里的新记录）。
    var provenIdentity: LCProvenAnisetteIdentity? {
        if let data = LCKeychain.read(account: Self.provenAccount),
           let decoded = Self.decodeProven(data) {
            if UserDefaults.standard.data(
                forKey: Self.provenDefaultsKey) != data {
                UserDefaults.standard.set(
                    data, forKey: Self.provenDefaultsKey)
            }
            return decoded
        }
        if let data = UserDefaults.standard.data(
                forKey: Self.provenDefaultsKey),
           let decoded = Self.decodeProven(data) {
            LCKeychain.write(data, account: Self.provenAccount)
            return decoded
        }
        return nil
    }

    /// 登录/换票成功后记录试通身份。日志只记节点名与
    /// identifier 前 8 位，绝不记全文。
    func recordProvenIdentity(identifier: String, nodeURL: String,
                              nodeName: String) {
        let record = LCProvenAnisetteIdentity(
            identifier: identifier, nodeURL: nodeURL)
        guard UUID(uuidString: identifier) != nil,
              !nodeURL.isEmpty,
              provenIdentity != record,
              let data = try? JSONEncoder().encode(record) else { return }
        LCKeychain.write(data, account: Self.provenAccount)
        UserDefaults.standard.set(data, forKey: Self.provenDefaultsKey)
        LCV22LogWrite(
            "已记录试通身份：\(nodeName)（identifier \(identifier.prefix(8))…），重登先用它",
            category: .signing)
    }

    func recordProvenIdentity(node: LCAnisetteNode) {
        recordProvenIdentity(identifier: identifier.uuidString,
                             nodeURL: node.url, nodeName: node.name)
    }

    /// 清除试通记录（被拒轮换/adi 已删/清身份时），
    /// 镜像与 defaults 副本一并清，防残留复活被拒身份。
    func clearProvenIdentity(nodeName: String? = nil) {
        guard provenIdentity != nil else { return }
        LCKeychain.delete(account: Self.provenAccount)
        UserDefaults.standard.removeObject(
            forKey: Self.provenDefaultsKey)
        LCV22LogWrite(
            "试通身份记录已清除\(nodeName.map { "（\($0)）" } ?? "")",
            category: .signing, level: .warning)
    }

    /// 把当前 identifier 恢复到试通身份（不删任何
    /// adi_pb）。试通节点的 adi_pb 不在了就不恢复：
    /// adi 与 provisioning 时的 identifier 绑定，拿
    /// 别的身份的 adi 配试通 identifier 只会撞
    /// -45061/被拒，记录本身也已失效由调用方清除。
    @discardableResult
    func restoreProvenIdentity(
        nodeName: String) -> LCProvenAnisetteIdentity? {
        guard let proven = provenIdentity else { return nil }
        guard hasStoredIdentity(forNodeURL: proven.nodeURL) else {
            LCV22LogWrite(
                "试通身份的 adi_pb 不在了（\(nodeName)），不恢复",
                category: .signing, level: .warning)
            return nil
        }
        restoreIdentifier(proven.identifier)
        LCV22LogWrite(
            "先用试通身份登录：\(nodeName)（identifier \(proven.identifier.prefix(8))…）",
            category: .signing)
        return proven
    }

    // MARK: - 主入口

    /// 自动选活节点 → 无 adi.pb 先 provisioning → get_headers；
    /// -45061（未激活）清 adi.pb 重激活一次；节点失败换下一个。
    func fetchHeaders() async throws -> LCAnisetteHeaders {
        let pool = await LCAnisetteNodePool.shared
        var lastError: Error = LCAnisetteError.noAliveNode
        for node in await pool.candidates() {
            do {
                return try await fetchHeaders(for: node)
            } catch {
                lastError = error
                await pool.markBad(node)
            }
        }
        throw lastError
    }

    /// V53: 按登录会话记录的节点取头（apptokens 同节点同
    /// 身份，防 -22411）；节点不在池里按自定义节点构造；
    /// 无记录才走自动选活。
    /// V76: 登录节点超时/连不上不再直接报错卡死门户
    /// （真机 StikStore 2 client_info 超时、门户列表全空）。
    /// 同 identifier 逐个换其它公共节点取头（最多 6 个，
    /// 忽略手动固定——固定节点死了也要能切）；换通的节点
    /// 由门户换票成功后 adopt 落盘，下次直接走它。换票
    /// 若 -22411 仍有 V75 跨节点恢复兜底。取消不切换。
    func fetchHeaders(sessionNodeURL: String?) async throws -> LCAnisetteHeaders {
        guard let sessionNodeURL, !sessionNodeURL.isEmpty else {
            return try await fetchHeaders()
        }
        let pool = await LCAnisetteNodePool.shared
        let node = await pool.allNodes.first { $0.url == sessionNodeURL }
            ?? LCAnisetteNode(name: sessionNodeURL, url: sessionNodeURL,
                              isCustom: true)
        do {
            return try await fetchHeaders(for: node,
                                          allowProvisioning: false)
        } catch {
            if error is CancellationError { throw error }
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain,
               ns.code == NSURLErrorCancelled { throw error }
            // V76: 本机没网不是节点坏：不标冷却、不逐个
            // 白试其它节点，直接如实报；有网后立刻能重试，
            // 不被 10 分钟冷却拖着一直失败。
            if ns.domain == NSURLErrorDomain,
               ns.code == NSURLErrorNotConnectedToInternet
                || ns.code == NSURLErrorDataNotAllowed {
                throw error
            }
            await pool.markBad(node)
            LCV22LogWrite("登录节点 \(node.name) 取头失败（\(error.localizedDescription)），换其它节点",
                          category: .signing, level: .warning)
            var lastError: Error = error
            var tried = 0
            // V77: 别家（isideload/SideInstaller）按 ADI 库
            // 分槽保存整套身份（identifier+adi_pb），票据只
            // 对发给它的那套身份有效；跨库节点拒该身份
            // （-45061/too large）。旧版网不好一次就跨库
            // 切换、还在新节点重新 provisioning 同一
            // identifier，等于换机器，票据从此 -22411。
            // 门户路径只许切同库且已有 adi_pb 的节点，
            // 绝不 provisioning、绝不删 adi_pb；没有就
            // 如实失败、票据原样保留等原节点恢复。
            // 同库节点共用同一套身份：把登录节点的 adi_pb
            // 原样拿到同库节点取头（isideload 实测同库
            // 头一致），不 provisioning、不换机器。
            let loginAdi = LCKeychain.read(account: adiKey(for: node))
            for fallback in await pool.candidates(ignoringPin: true)
            where fallback.url != node.url && tried < 6
                && fallback.library == node.library {
                tried += 1
                do {
                    let headers = try await fetchHeaders(
                        for: fallback, allowProvisioning: false,
                        adiOverride: loginAdi)
                    LCV22LogWrite("Anisette 已切换到 \(fallback.name) 取头",
                                  category: .signing)
                    return headers
                } catch {
                    if error is CancellationError { throw error }
                    lastError = error
                    await pool.markBad(fallback)
                }
            }
            throw LCAnisetteError.server(
                "登录节点 \(node.name) 取头失败，同库已有身份节点换 \(tried) 个也没拿到头（票据保留，未换身份）：\(lastError.localizedDescription)")
        }
    }

    /// 本机是否存有该节点的 adi_pb（不触发 provisioning）。
    func hasStoredIdentity(for node: LCAnisetteNode) -> Bool {
        hasStoredIdentity(forNodeURL: node.url)
    }

    func hasStoredIdentity(forNodeURL url: String) -> Bool {
        LCKeychain.read(account: adiKey(forURL: url)) != nil
    }

    func storedAdi(for node: LCAnisetteNode) -> Data? {
        LCKeychain.read(account: adiKey(for: node))
    }

    /// 指定节点取头（登录身份重试按服务器逐个走）。
    /// V77: allowProvisioning 只给完整登录流程；
    /// 门户/换票路径传 false——失败只失败，绝不
    /// 重新 provisioning 换机器弄丢已发票据。
    func fetchHeaders(for node: LCAnisetteNode,
                      allowProvisioning: Bool = true,
                      adiOverride: Data? = nil)
        async throws -> LCAnisetteHeaders {
        let info = try await clientInfo(node: node)
        if adiOverride == nil,
           LCKeychain.read(account: adiKey(for: node)) == nil {
            guard allowProvisioning else {
                throw LCAnisetteError.needsProvisioning
            }
            try await provision(node: node, info: info)
        }
        let values: [String: String]
        do {
            values = try await getHeaders(node: node, adiOverride: adiOverride)
        } catch LCAnisetteError.needsProvisioning {
            // V77: -45061/too large 多半是跨 ADI 库拿错
            // 身份，不是身份真失效。非登录路径绝不删
            // adi_pb 重激活（那正是失败一次丢票据）；
            // 只有完整登录才重激活，且旧 adi 先备份
            // 到 .bak，登录失败还能恢复原身份票据。
            guard allowProvisioning else {
                throw LCAnisetteError.needsProvisioning
            }
            LCV22LogWrite("Anisette 节点 \(node.name) 身份未激活，备份后重激活一次",
                          category: .signing, level: .warning)
            if let old = LCKeychain.read(account: adiKey(for: node)) {
                LCKeychain.write(old, account: adiKey(for: node) + ".bak")
            }
            LCKeychain.delete(account: adiKey(for: node))
            try await provision(node: node, info: info)
            values = try await getHeaders(node: node)
        }
        await LCAnisetteNodePool.shared.markGood(node)
        return LCAnisetteHeaders(node: node, clientInfo: info.clientInfo,
                                 userAgent: info.userAgent, values: values)
    }

    /// -29004 身份被拒后换新身份（照 SideInstaller refuse_identity）：
    /// 丢弃该节点 adi.pb 并换 identifier，下次 fetch 重新 provisioning
    /// 出新身份。试通的身份保留复用（不轮换）。
    /// V75: 恢复登录时的 identifier（会话里记的）。当前
    /// 身份与登录身份不一致时门户换票必 -22411；adi.pb
    /// 按节点还在镜像里，恢复 identifier 后同节点取头
    /// 即回到登录身份。不删任何 adi.pb。
    func restoreIdentifier(_ raw: String) {
        guard UUID(uuidString: raw) != nil,
              identifier.uuidString != raw else { return }
        UserDefaults.standard.set(raw, forKey: "LCV25Anisette.identifier")
        LCKeychain.write(Data(raw.utf8), account: "anisette.identifier")
        LCV22LogWrite("Anisette 身份已恢复到登录时身份（防 -22411）",
                      category: .signing, level: .warning)
    }

    func rotateIdentity(for node: LCAnisetteNode) {
        // V79: 轮换掉的若是试通身份，清除记录，免得
        // 下次重登又恢复这个已被 Apple 拒掉的身份；
        // 试通节点就是本节点时 adi_pb 随轮换删除，
        // 记录同样失效一并清（identifier 不同也一样，
        // adi 没了记录再也恢复不了）。
        if let proven = provenIdentity {
            if proven.identifier.uppercased()
                == identifier.uuidString.uppercased() {
                LCV22LogWrite(
                    "试通身份被拒轮换（\(node.name)，identifier \(proven.identifier.prefix(8))…），清除记录",
                    category: .signing, level: .warning)
                clearProvenIdentity(nodeName: node.name)
            } else if proven.nodeURL == node.url {
                LCV22LogWrite(
                    "试通节点的 adi_pb 随轮换删除（\(node.name)），清除记录",
                    category: .signing, level: .warning)
                clearProvenIdentity(nodeName: node.name)
            }
        }
        LCKeychain.delete(account: adiKey(for: node))
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: "LCV25Anisette.identifier")
        LCKeychain.write(Data(fresh.utf8), account: "anisette.identifier")
    }

    /// hsc 434 resync（上游 resync_sim）：把 GrandSlam 给的 sim 交回节点
    /// 应用到当前身份，再取新头重试同一身份，不算换身份。
    func resyncHeaders(for node: LCAnisetteNode, sim: String) async throws -> LCAnisetteHeaders {
        let info = try await clientInfo(node: node)
        guard let adi = LCKeychain.read(account: adiKey(for: node)),
              let url = URL(string: node.url + "/v3/get_headers") else {
            throw LCAnisetteError.needsProvisioning
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "identifier": identifierBase64,
            "adi_pb": adi.base64EncodedString(),
            "sim": sim,
            "device_id": deviceID,
            "md_lu": mdLu,
        ])
        let (data, response) = try await send(request, context: "\(node.name) resync")
        guard (200...299).contains(response.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (json["result"] as? String) != "GetHeadersError" else {
            throw LCAnisetteError.server("\(node.name) resync 失败（HTTP \(response.statusCode)）")
        }
        var headers: [String: String] = [:]
        for (key, value) in json {
            if let string = value as? String, key.hasPrefix("X-Apple") { headers[key] = string }
        }
        guard headers["X-Apple-I-MD"] != nil, headers["X-Apple-I-MD-M"] != nil else {
            throw LCAnisetteError.server("\(node.name) resync 返回头不完整")
        }
        headers["X-Apple-I-MD-LU"] = mdLu
        headers["X-Mme-Device-Id"] = deviceID
        return LCAnisetteHeaders(node: node, clientInfo: info.clientInfo,
                                 userAgent: info.userAgent, values: headers)
    }

    /// 登出清全部身份票据（含钥匙串 adi.pb 与 identifier）。
    func purgeIdentities(nodes: [LCAnisetteNode]) {
        for node in nodes {
            LCKeychain.delete(account: adiKey(for: node))
        }
        UserDefaults.standard.removeObject(forKey: "LCV25Anisette.identifier")
        LCKeychain.delete(account: "anisette.identifier")
        clearProvenIdentity()
    }

    // MARK: - client_info

    private struct ClientInfo {
        let clientInfo: String
        let userAgent: String
    }

    private func clientInfo(node: LCAnisetteNode) async throws -> ClientInfo {
        guard let url = URL(string: node.url + "/v3/client_info") else {
            throw LCAnisetteError.server("节点地址无效：\(node.url)")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await send(request, context: "\(node.name) client_info")
        guard (200...299).contains(response.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawInfo = (json["client_info"] as? String)
                  ?? (json["X-MMe-Client-Info"] as? String), !rawInfo.isEmpty else {
            throw LCAnisetteError.server("\(node.name) client_info 异常（HTTP \(response.statusCode)）")
        }
        let agent = (json["user_agent"] as? String) ?? (json["User-Agent"] as? String) ?? ""
        let used = Self.clientInfoToUse(rawInfo: rawInfo, rawAgent: agent)
        return ClientInfo(clientInfo: used.clientInfo, userAgent: used.userAgent)
    }

    /// 照 SideInstaller/isideload `client_info_to_use`（V39）：
    /// 节点报的 Mac 太旧（<10.13）或 OS 拼 `macOS`（GSA 边缘
    /// 2026-11-20 起回 503）→ 改报当前 Mac：MacBookPro18,3 +
    /// `Mac OS X;26.6;25F84` + akd；stock/Android 客户端 →
    /// Windows 客户端信息；其余用节点原样（Xcode 名改 akd）。
    static func normalizeClientInfo(_ raw: String) -> String {
        clientInfoToUse(rawInfo: raw, rawAgent: "").clientInfo
    }

    static func clientInfoToUse(rawInfo: String, rawAgent: String)
        -> (clientInfo: String, userAgent: String) {
        let info = rawInfo.trimmingCharacters(in: .whitespaces)
        let stock = ["<MacBookPro13,2> <macOS;13.1;22C65>",
                     "<MacBookPro15,1> <Mac OS X;10.15.2;19C57>"]
        if info.isEmpty || stock.contains(where: { info.hasPrefix($0) })
            || info.contains("<Android;") {
            return ("<PC> <Windows;6.2(0,0);9200> <com.apple.AuthKit/1 (com.apple.iTunes/12.12.4.1)>",
                    "akd/1.0 CFNetwork/808.1.4")
        }
        if info.contains("<macOS;") || (macVersion(info).map { $0 < (10, 13) } ?? false) {
            return ("<MacBookPro18,3> <Mac OS X;26.6;25F84> <com.apple.AuthKit/1 (com.apple.akd/1.0)>",
                    "AuthKit/1 (Macintosh; OS X 26.6) (com.apple.akd/1.0)")
        }
        // 上游 client_info_to_use 其余情况原样上报，不改 Xcode 名（V40 对齐）。
        let agent = rawAgent.trimmingCharacters(in: .whitespaces)
        return (info, agent.isEmpty ? "akd/1.0 CFNetwork/808.1.4" : agent)
    }

    private static func macVersion(_ info: String) -> (Int, Int)? {
        for marker in ["<macOS;", "<Mac OS X;"] {
            guard let range = info.range(of: marker) else { continue }
            let rest = info[range.upperBound...]
            let version = rest.split(separator: ";").first?
                .split(separator: ">").first ?? ""
            let parts = version.split(separator: ".").map { Int($0) }
            if let major = parts.first ?? nil {
                return (major, parts.count > 1 ? (parts[1] ?? 0) : 0)
            }
        }
        return nil
    }

    // MARK: - get_headers

    private func getHeaders(node: LCAnisetteNode,
                            adiOverride: Data? = nil)
        async throws -> [String: String] {
        guard let adi = adiOverride
            ?? LCKeychain.read(account: adiKey(for: node)) else {
            throw LCAnisetteError.needsProvisioning
        }
        guard let url = URL(string: node.url + "/v3/get_headers") else {
            throw LCAnisetteError.server("节点地址无效：\(node.url)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "identifier": identifierBase64,
            "adi_pb": adi.base64EncodedString(),
        ])
        var (data, response) = try await send(request, context: "\(node.name) get_headers")
        var asked = 1
        while (500...599).contains(response.statusCode), asked < 3 {
            asked += 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            (data, response) = try await send(request, context: "\(node.name) get_headers")
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw LCAnisetteError.server("\(node.name) get_headers 返回非 JSON（HTTP \(response.statusCode)）")
        }
        if (json["result"] as? String) == "GetHeadersError" {
            let message = (json["message"] as? String) ?? "未知错误"
            if message.contains("-45061") || message.contains("adi_pb too large") { throw LCAnisetteError.needsProvisioning }
            throw LCAnisetteError.server("\(node.name) get_headers 失败：\(message)")
        }
        guard (200...299).contains(response.statusCode) else {
            throw LCAnisetteError.server("\(node.name) get_headers HTTP \(response.statusCode)")
        }
        var headers: [String: String] = [:]
        for (key, value) in json {
            if let string = value as? String, key.hasPrefix("X-Apple") {
                headers[key] = string
            }
        }
        guard headers["X-Apple-I-MD"] != nil, headers["X-Apple-I-MD-M"] != nil else {
            throw LCAnisetteError.server("\(node.name) 返回的 Anisette 头不完整")
        }
        // 客户端派生的两项补齐，cpd 与请求头都要（旧实现漏 MD-LU）。
        headers["X-Apple-I-MD-LU"] = mdLu
        headers["X-Mme-Device-Id"] = deviceID
        return headers
    }

    // MARK: - provisioning（WebSocket 状态机，服务器先说话）

    private func provision(node: LCAnisetteNode, info: ClientInfo) async throws {
        let urls = try await provisioningURLs(info: info)
        let wsBase = node.url
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        guard let url = URL(string: wsBase + "/v3/provisioning_session") else {
            throw LCAnisetteError.server("节点地址无效：\(node.url)")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let task = session.webSocketTask(with: request)
        task.resume()
        // 整趟激活 45 秒封顶：超时直接断开，receive 抛错后报超时，不挂死登录。
        let timedOut = ManagedBuffer<Bool>(false)
        let watchdog = DispatchWorkItem {
            timedOut.value = true
            task.cancel(with: .goingAway, reason: nil)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: watchdog)
        defer {
            watchdog.cancel()
            task.cancel(with: .normalClosure, reason: nil)
        }

        do {
            for _ in 0..<16 {
                let message = try await task.receive()
                let text: String
                switch message {
                case .string(let string):
                    text = string
                case .data:
                    throw LCAnisetteError.server("\(node.name) 激活回了二进制帧（协议应为文本帧）")
                @unknown default:
                    continue
                }
                guard let json = (try? JSONSerialization.jsonObject(
                        with: Data(text.utf8))) as? [String: Any],
                      let result = json["result"] as? String else {
                    throw LCAnisetteError.server("\(node.name) 激活帧无 result")
                }
                switch result {
                case "GiveIdentifier":
                    try await sendJSON(task, ["identifier": identifierBase64])
                case "GiveStartProvisioningData":
                    let spim = try await appleProvisioning(
                        url: urls.start, requestFields: [:], info: info,
                        responseKey: "spim")
                    try await sendJSON(task, ["spim": spim])
                case "GiveEndProvisioningData":
                    guard let cpim = json["cpim"] as? String, !cpim.isEmpty else {
                        throw LCAnisetteError.server("\(node.name) 激活帧缺 cpim")
                    }
                    let end = try await appleProvisioningPair(
                        url: urls.end, cpim: cpim, info: info)
                    try await sendJSON(task, ["ptm": end.ptm, "tk": end.tk])
                case "ProvisioningSuccess":
                    guard let adiB64 = json["adi_pb"] as? String,
                          let adi = Data(base64Encoded: adiB64), !adi.isEmpty else {
                        throw LCAnisetteError.server("\(node.name) 激活成功帧缺 adi_pb")
                    }
                    LCKeychain.write(adi, account: adiKey(for: node))
                    return
                default:
                    let message = (json["message"] as? String) ?? result
                    throw LCAnisetteError.server("\(node.name) 激活失败：\(message)")
                }
            }
            throw LCAnisetteError.server("\(node.name) 激活帧数超限未完成")
        } catch let error as LCAnisetteError {
            throw error
        } catch {
            if timedOut.value {
                throw LCAnisetteError.server("\(node.name) 激活超时（45 秒）")
            }
            throw LCAnisetteError.server(
                "\(node.name) 激活连接失败：\(error.localizedDescription)")
        }
    }

    private func sendJSON(_ task: URLSessionWebSocketTask,
                          _ object: [String: String]) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        // proven 实现发文本帧（Starscream write(string:)）；二进制帧服务器回 TextOnly 关连接。
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    // MARK: - Apple mid*Provisioning 往返

    private func provisioningURLs(info: ClientInfo) async throws -> (start: URL, end: URL) {
        if let cached = cachedProvisioningURLs { return cached }
        guard let lookup = URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup") else {
            throw LCAnisetteError.server("GSA 地址无效")
        }
        var request = appleRequest(url: lookup, info: info)
        request.httpMethod = "GET"
        let (data, response) = try await send(request, context: "GSA lookup")
        guard (200...299).contains(response.statusCode),
              let plist = (try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil)) as? [String: Any],
              let urls = plist["urls"] as? [String: Any],
              let startRaw = urls["midStartProvisioning"] as? String,
              let endRaw = urls["midFinishProvisioning"] as? String,
              let start = URL(string: startRaw), let end = URL(string: endRaw) else {
            throw LCAnisetteError.server("GSA lookup 未给 mid*Provisioning 地址（HTTP \(response.statusCode)）")
        }
        cachedProvisioningURLs = (start, end)
        return (start, end)
    }

    private func appleProvisioning(url: URL, requestFields: [String: Any],
                                   info: ClientInfo, responseKey: String) async throws -> String {
        let response = try await postApplePlist(url: url, requestFields: requestFields, info: info)
        guard let value = response[responseKey] as? String, !value.isEmpty else {
            throw LCAnisetteError.server("Apple 激活返回缺 \(responseKey)")
        }
        return value
    }

    private func appleProvisioningPair(url: URL, cpim: String,
                                       info: ClientInfo) async throws -> (ptm: String, tk: String) {
        let response = try await postApplePlist(
            url: url, requestFields: ["cpim": cpim], info: info)
        guard let ptm = response["ptm"] as? String, !ptm.isEmpty,
              let tk = response["tk"] as? String, !tk.isEmpty else {
            throw LCAnisetteError.server("Apple 激活返回缺 ptm/tk")
        }
        return (ptm, tk)
    }

    private func postApplePlist(url: URL, requestFields: [String: Any],
                                info: ClientInfo) async throws -> [String: Any] {
        var request = appleRequest(url: url, info: info)
        request.httpMethod = "POST"
        let body: [String: Any] = ["Header": [String: Any](), "Request": requestFields]
        request.httpBody = try PropertyListSerialization.data(
            fromPropertyList: body, format: .xml, options: 0)
        let (data, response) = try await send(request, context: "Apple 激活")
        guard (200...299).contains(response.statusCode),
              let plist = (try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil)) as? [String: Any],
              let inner = plist["Response"] as? [String: Any] else {
            throw LCAnisetteError.server("Apple 激活返回异常（HTTP \(response.statusCode)）")
        }
        return inner
    }

    /// 与 proven 实现 buildAppleRequest 同口径的头。
    private func appleRequest(url: URL, info: ClientInfo) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(info.clientInfo, forHTTPHeaderField: "X-Mme-Client-Info")
        request.setValue(info.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(mdLu, forHTTPHeaderField: "X-Apple-I-MD-LU")
        request.setValue(deviceID, forHTTPHeaderField: "X-Mme-Device-Id")
        // V40 照上游 base_headers：不报本机 locale/时区/时间（与上报的 Mac
        // 不一致是 -29004 环境不匹配嫌疑），补 Xcode/App-Info 两头。
        request.setValue("14.2 (14C18)", forHTTPHeaderField: "X-Xcode-Version")
        request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
        return request
    }

    private func send(_ request: URLRequest,
                      context: String) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw LCAnisetteError.server("\(context)：无 HTTP 响应")
            }
            return (data, http)
        } catch let error as LCAnisetteError {
            throw error
        } catch {
            throw LCAnisetteError.server("\(context)：\(error.localizedDescription)")
        }
    }

    private static func iso8601Now() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: Date())
    }
}

/// 跨队列标志位小盒（watchdog 与 receive 竞争时只读一布尔，竞态无害）。
private final class ManagedBuffer<T> {
    var value: T
    init(_ value: T) { self.value = value }
}
