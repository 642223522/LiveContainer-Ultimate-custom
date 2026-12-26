// LCAnisetteClient.swift — 缝合怪 V25（待合并）
// Anisette V3 客户端（anisette-v3-server 公开协议，自写实现）：
// 首次 provisioning 生成本机 adi.pb，之后 get_headers 换 60 秒 OTP，
// MachineID 恒定。adi.pb 按节点存 Keychain，登出不删（设备身份）。

import Foundation
import Security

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
    let values: [String: String]   // X-Apple-I-MD / -MD-M / -MD-RINFO / -MD-LU 等
}

final class LCAnisetteClient {
    static let shared = LCAnisetteClient()
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config)
    }

    /// 本机 identifier：生成一次、永久复用（存 UserDefaults，非秘密）。
    var identifier: UUID {
        let key = "LCV25Anisette.identifier"
        if let raw = UserDefaults.standard.string(forKey: key), let uuid = UUID(uuidString: raw) {
            return uuid
        }
        let uuid = UUID()
        UserDefaults.standard.set(uuid.uuidString, forKey: key)
        return uuid
    }

    /// 主入口：自动选活节点 → 有 adi.pb 直接 get_headers，
    /// 没有先 provisioning 再 get_headers；节点中途挂掉换下一个重试一轮。
    func fetchHeaders() async throws -> LCAnisetteHeaders {
        let pool = await LCAnisetteNodePool.shared
        var lastError: Error = LCAnisetteError.noAliveNode
        for node in await pool.candidates() {
            guard let info = await pool.probe(node) else {
                await pool.markBad(node)
                continue
            }
            do {
                if adiPb(for: node) == nil {
                    try await provision(node: node)
                }
                let values = try await getHeaders(node: node)
                await pool.markGood(node)
                return LCAnisetteHeaders(node: node, clientInfo: info.clientInfo,
                                         userAgent: info.userAgent, values: values)
            } catch LCAnisetteError.needsProvisioning {
                // adi.pb 失效：清掉重新激活一次
                deleteAdiPb(for: node)
                do {
                    try await provision(node: node)
                    let values = try await getHeaders(node: node)
                    await pool.markGood(node)
                    return LCAnisetteHeaders(node: node, clientInfo: info.clientInfo,
                                             userAgent: info.userAgent, values: values)
                } catch { lastError = error; await pool.markBad(node) }
            } catch {
                lastError = error
                await pool.markBad(node)
            }
        }
        throw lastError
    }

    // MARK: - V3 get_headers

    private func getHeaders(node: LCAnisetteNode) async throws -> [String: String] {
        guard let adi = adiPb(for: node) else { throw LCAnisetteError.needsProvisioning }
        guard let url = URL(string: node.url + "/v3/get_headers") else {
            throw LCAnisetteError.server("节点地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "identifier": Data(uuidBytes(identifier)).base64EncodedString(),
            "adi_pb": adi.base64EncodedString(),
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LCAnisetteError.server("节点无响应")
        }
        if http.statusCode == 412 { throw LCAnisetteError.needsProvisioning }
        guard (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LCAnisetteError.server("节点返回 HTTP \(http.statusCode)")
        }
        var headers: [String: String] = [:]
        for (key, value) in json {
            if let string = value as? String, key.hasPrefix("X-Apple") {
                headers[key] = string
            }
        }
        guard headers["X-Apple-I-MD"] != nil, headers["X-Apple-I-MD-M"] != nil else {
            throw LCAnisetteError.server("节点返回的 Anisette 头不完整")
        }
        return headers
    }

    // MARK: - V3 provisioning（WebSocket）

    /// 协议：连 wss://<host>/v3/provisioning_session，发 {"identifier": base64}，
    /// 服务器回 {"adi_pb": base64}。帧格式按公开协议写，合并首测对真节点验。
    private func provision(node: LCAnisetteNode) async throws {
        let wsBase = node.url
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        guard let url = URL(string: wsBase + "/v3/provisioning_session") else {
            throw LCAnisetteError.server("节点地址无效")
        }
        let task = session.webSocketTask(with: url)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }
        let payload = try JSONSerialization.data(withJSONObject: [
            "identifier": Data(uuidBytes(identifier)).base64EncodedString(),
        ])
        try await task.send(.data(payload))
        // 服务器可能先发一帧状态，循环读到带 adi_pb 的帧为止（最多 8 帧）
        for _ in 0..<8 {
            let message = try await task.receive()
            let data: Data?
            switch message {
            case .data(let d): data = d
            case .string(let s): data = s.data(using: .utf8)
            @unknown default: data = nil
            }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            if let adiB64 = json["adi_pb"] as? String,
               let adi = Data(base64Encoded: adiB64), !adi.isEmpty {
                saveAdiPb(adi, for: node)
                return
            }
            if let err = json["error"] as? String {
                throw LCAnisetteError.server("节点激活失败：\(err)")
            }
        }
        throw LCAnisetteError.server("节点激活无返回")
    }

    // MARK: - adi.pb Keychain（按节点隔离）

    private func adiKey(for node: LCAnisetteNode) -> String { "adi_pb.\(node.url)" }

    private func adiPb(for node: LCAnisetteNode) -> Data? {
        LCKeychain.read(account: adiKey(for: node))
    }
    private func saveAdiPb(_ data: Data, for node: LCAnisetteNode) {
        LCKeychain.write(data, account: adiKey(for: node))
    }
    private func deleteAdiPb(for node: LCAnisetteNode) {
        LCKeychain.delete(account: adiKey(for: node))
    }

    private func uuidBytes(_ uuid: UUID) -> [UInt8] {
        let t = uuid.uuid
        return [t.0, t.1, t.2, t.3, t.4, t.5, t.6, t.7,
                t.8, t.9, t.10, t.11, t.12, t.13, t.14, t.15]
    }
}

/// Keychain 薄封装：service = 宿主 bundle id。会话票据与 adi.pb 共用。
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

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
