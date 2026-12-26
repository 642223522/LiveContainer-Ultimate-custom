// LCRSDJIT.swift — 缝合怪 V29
// 远程配对 RSD 隧道宿主内 JIT：RemotePairing(10.7.0.1:49152) →
// TLS-PSK 隧道 → RSD → DDI 挂载 → debugproxy attach 客人 pid，
// JS 脚本（get_pid/send_command/prepare_memory_region/log）与
// StikDebug 同口径在宿主 JavaScriptCore 执行，不再跳外部 stikjit。
// ⚡️ 发光的远程依据 = 本管理器真连上隧道（status 验过），不是探口。

import Foundation
import JavaScriptCore
import SwiftUI
import StikPairFFI

enum LCRSDState: Equatable {
    case idle
    case connecting
    case connected(version: String)
    case mounting
    case mounted
    case attaching(pid: Int)
    case attached(pid: Int)
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "连接 RSD 隧道中…"
        case .connected(let v): return "隧道已通（iOS \(v)）"
        case .mounting: return "挂载 DDI 中…"
        case .mounted: return "DDI 已挂载"
        case .attaching(let pid): return "attach pid \(pid) 中…"
        case .attached(let pid): return "已 attach pid \(pid)"
        case .failed(let msg): return msg
        }
    }
    var isLive: Bool {
        switch self {
        case .connected, .mounted, .attached: return true
        default: return false
        }
    }
}

@MainActor
final class LCRSDJITManager: ObservableObject {
    static let shared = LCRSDJITManager()

    @Published private(set) var state: LCRSDState = .idle
    @Published private(set) var services: [String] = []
    @Published private(set) var lastLog: String = ""

    /// FFI session 只在 rsdQueue 上碰。
    private var session: OpaquePointer?
    private var mounted = false
    private var lastAttempt: Date?
    private let rsdQueue = DispatchQueue(label: "LCV29.rsd", qos: .userInitiated)

    private init() {}

    var isConnected: Bool { state.isLive }
    var hasRemotePairing: Bool { LCPairingManager.shared.isImported(.remote) }

    // MARK: - 连接 / 挂载 / attach

    /// V29: 照 Gnoix 内置 JIT 口径——只按需连接。V28 在 ⚡️ 图标/页面
    /// appear 时自动连隧道，真机直接崩宿主。发光只读上次真连的状态，
    /// 连接只发生在用户点「连接 RSD 隧道」/挂载/带 JIT 启动时。
    func refreshIfStale() async {}

    @discardableResult
    func connect() async -> Bool {
        if isConnected { return true }
        if state == .connecting || state == .mounting { return false }
        guard let raw = LCPairingManager.shared.rawPairingData(for: .remote) else {
            state = .failed("还没导入远程配对文件")
            return false
        }
        guard let normalized = Self.normalizePairing(raw) else {
            state = .failed("远程配对文件认不出 identifier/publicKey/privateKey，重新导入试试")
            return false
        }
        lastAttempt = Date()
        state = .connecting
        let result: Result<(OpaquePointer, [String], String), String> =
            await withCheckedContinuation { cont in
                rsdQueue.async {
                    var servicesPtr: UnsafeMutablePointer<CChar>?
                    var errorPtr: UnsafeMutablePointer<CChar>?
                    let session = normalized.withUnsafeBytes { buf in
                        stikrsd_connect("10.7.0.1", 49152,
                                        buf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                        normalized.count, "LiveContainer",
                                        &servicesPtr, &errorPtr)
                    }
                    guard let session else {
                        cont.resume(returning: .failure(Self.takeString(&errorPtr) ?? "RSD 连接失败"))
                        _ = Self.takeString(&servicesPtr)
                        return
                    }
                    _ = Self.takeString(&servicesPtr)
                    var svcPtr: UnsafeMutablePointer<CChar>?
                    var verPtr: UnsafeMutablePointer<CChar>?
                    var errPtr: UnsafeMutablePointer<CChar>?
                    let rc = stikrsd_status(session, &svcPtr, &verPtr, &errPtr)
                    let svc = Self.takeString(&svcPtr) ?? ""
                    let ver = Self.takeString(&verPtr) ?? "?"
                    if rc != 0 {
                        let msg = Self.takeString(&errPtr) ?? "RSD status 失败"
                        stikrsd_close(session)
                        cont.resume(returning: .failure(msg))
                        return
                    }
                    cont.resume(returning: .success(
                        (session, svc.split(separator: "\n").map(String.init), ver)))
                }
            }
        switch result {
        case .success(let (session, services, version)):
            self.session = session
            self.services = services
            state = .connected(version: version)
            LCV22LogWrite("RSD 隧道已通 iOS \(version)，服务 \(services.count) 个", category: .core)
            return true
        case .failure(let msg):
            state = .failed("RSD 连接失败：\(msg)（回环/VPN 开着没？远程配对对不对？）")
            LCV22LogWrite("RSD 连接失败：\(msg)", category: .core)
            return false
        }
    }

    @discardableResult
    func mountDDI() async -> Bool {
        if mounted { return true }
        guard await connect(), let session else { return false }
        let ddi = LCDDIManager.shared
        if !ddi.isDownloaded {
            await ddi.download()
        }
        guard ddi.isDownloaded else {
            state = .failed("DDI 还没拉到本地，先在 ⚡️ 页拉取")
            return false
        }
        state = .mounting
        let dir = ddi.assetsDir
        let image = dir.appendingPathComponent("Image.dmg").path
        let trust = dir.appendingPathComponent("Image.dmg.trustcache").path
        let manifest = dir.appendingPathComponent("BuildManifest.plist").path
        let result: Result<String, String> = await withCheckedContinuation { cont in
            rsdQueue.async {
                var infoPtr: UnsafeMutablePointer<CChar>?
                var errorPtr: UnsafeMutablePointer<CChar>?
                let rc = stikrsd_mount_ddi(session, image, trust, manifest,
                                           &infoPtr, &errorPtr)
                if rc == 0 {
                    cont.resume(returning: .success(Self.takeString(&infoPtr) ?? "mounted"))
                    _ = Self.takeString(&errorPtr)
                } else {
                    cont.resume(returning: .failure(Self.takeString(&errorPtr) ?? "DDI 挂载失败"))
                    _ = Self.takeString(&infoPtr)
                }
            }
        }
        switch result {
        case .success(let info):
            mounted = true
            state = .mounted
            ddi.markMountedExternally()
            LCV22LogWrite("DDI 挂载：\(info)", category: .core)
            return true
        case .failure(let msg):
            state = .failed("DDI 挂载失败：\(msg)")
            LCV22LogWrite("DDI 挂载失败：\(msg)", category: .core)
            return false
        }
    }

    /// 真 attach：连隧道 → 挂 DDI → JS 脚本在宿主执行（同 StikDebug 口径）。
    /// scriptBase64 空 = 只 vAttach 后 detach。
    @discardableResult
    func attach(pid: Int, scriptBase64: String) async -> Bool {
        guard await mountDDI(), let session else { return false }
        state = .attaching(pid: pid)
        let scriptBody = Data(base64Encoded: scriptBase64)
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let result: Result<String, String> = await withCheckedContinuation { cont in
            rsdQueue.async {
                cont.resume(returning: Self.runScript(session: session, pid: pid,
                                                     body: scriptBody))
            }
        }
        switch result {
        case .success(let log):
            lastLog = log
            state = .attached(pid: pid)
            LCV22LogWrite("JIT attach pid \(pid) 成功", category: .core)
            return true
        case .failure(let msg):
            lastLog = msg
            state = .failed("JIT attach 失败：\(msg)")
            LCV22LogWrite("JIT attach pid \(pid) 失败：\(msg)", category: .core)
            return false
        }
    }

    func disconnect() {
        if let session {
            rsdQueue.async { stikrsd_close(session) }
        }
        session = nil
        mounted = false
        services = []
        state = .idle
    }

    // MARK: - JS 脚本执行（rsdQueue 上，阻塞 FFI）

    private nonisolated static func runScript(session: OpaquePointer, pid: Int,
                                              body: String) -> Result<String, String> {
        func debugSend(_ command: String) -> (String?, String?) {
            var respPtr: UnsafeMutablePointer<CChar>?
            var errorPtr: UnsafeMutablePointer<CChar>?
            let rc = stikrsd_debug_send(session, command, &respPtr, &errorPtr)
            let resp = takeString(&respPtr)
            let err = takeString(&errorPtr)
            return rc == 0 ? (resp ?? "", nil) : (nil, err ?? "debugproxy 失败")
        }
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Gnoix enableJIT 同款标准握手：先 QStartNoAckMode，
            // vAttach 必须确认（OK 或 S/T 信号包），D 必须回 OK，
            // 不回 OK 重试一次——不确认不算 attach 成功。
            _ = debugSend("QStartNoAckMode")
            let (resp, err) = debugSend("vAttach;\(String(pid, radix: 16))")
            if let err { return .failure(err) }
            let attachResp = resp ?? ""
            let confirmed = attachResp == "OK"
                || ((attachResp.hasPrefix("S") || attachResp.hasPrefix("T"))
                    && attachResp.dropFirst().prefix(2).count == 2
                    && UInt8(attachResp.dropFirst().prefix(2), radix: 16) != nil)
            guard confirmed else {
                return .failure("debugserver attach 未确认（resp=\(attachResp.isEmpty ? "<空>" : attachResp)）")
            }
            var (detachResp, detachErr) = debugSend("D")
            if detachResp != "OK" {
                (detachResp, detachErr) = debugSend("D")
            }
            guard detachResp == "OK" else {
                return .failure("debugserver detach 未确认（resp=\(detachResp ?? detachErr ?? "<空>")）")
            }
            return .success("attach_response = \(attachResp)，detach OK")
        }
        guard let context = JSContext() else {
            return .failure("JavaScriptCore 初始化失败")
        }
        var logs: [String] = []
        var failure: String?
        let getPid: @convention(block) () -> Int = { pid }
        let sendCommand: @convention(block) (String) -> String = { command in
            let (resp, err) = debugSend(command)
            if let err {
                failure = err
                return ""
            }
            return resp ?? ""
        }
        let prepare: @convention(block) (NSNumber, NSNumber) -> String = { addr, size in
            var respPtr: UnsafeMutablePointer<CChar>?
            var errorPtr: UnsafeMutablePointer<CChar>?
            let rc = stikrsd_prepare_memory(session, addr.uint64Value,
                                            size.uint64Value, &respPtr, &errorPtr)
            let resp = takeString(&respPtr)
            let err = takeString(&errorPtr)
            if rc != 0 {
                failure = err ?? "prepare_memory_region 失败"
                return ""
            }
            return resp ?? ""
        }
        let logFn: @convention(block) (String) -> Void = { logs.append($0) }
        context.setObject(getPid, forKeyedSubscript: "get_pid" as NSString)
        context.setObject(sendCommand, forKeyedSubscript: "send_command" as NSString)
        context.setObject(prepare, forKeyedSubscript: "prepare_memory_region" as NSString)
        context.setObject(logFn, forKeyedSubscript: "log" as NSString)
        context.exceptionHandler = { _, exception in
            failure = exception?.toString() ?? "JS 异常"
        }
        context.evaluateScript(body)
        if let failure {
            return .failure(failure + (logs.isEmpty ? "" : "\n" + logs.joined(separator: "\n")))
        }
        return .success(logs.joined(separator: "\n"))
    }

    // MARK: - 配对文件归一化

    /// 远程配对文件各家键名不一（camelCase/snake_case、Data/base64/hex），
    /// 统一成 Rust RpPairingFile 要的 plist：identifier(String) +
    /// public_key/private_key(Data 32B) + 可选 alt_irk(Data)。
    nonisolated static func normalizePairing(_ raw: Data) -> Data? {
        var root: Any?
        if let plist = try? PropertyListSerialization.propertyList(
            from: raw, options: [], format: nil) {
            root = plist
        } else if let json = try? JSONSerialization.jsonObject(with: raw) {
            root = json
        }
        guard let root, let dict = findPairingDict(root, depth: 0) else { return nil }
        func value(_ names: [String]) -> Any? {
            for name in names where dict[name] != nil { return dict[name] }
            return nil
        }
        guard let identifier = value(["identifier"]) as? String,
              let pub = dataValue(value(["public_key", "publicKey"])),
              let priv = dataValue(value(["private_key", "privateKey"])) else {
            return nil
        }
        var out: [String: Any] = [
            "identifier": identifier,
            "public_key": pub,
            "private_key": priv,
        ]
        if let alt = dataValue(value(["alt_irk", "altIrk", "altIRK"])) {
            out["alt_irk"] = alt
        }
        return try? PropertyListSerialization.data(
            fromPropertyList: out, format: .binary, options: 0)
    }

    private nonisolated static func findPairingDict(_ value: Any, depth: Int) -> [String: Any]? {
        guard depth <= 4 else { return nil }
        if let dict = value as? [String: Any] {
            let keys = Set(dict.keys)
            if keys.contains("identifier"),
               keys.contains("privateKey") || keys.contains("private_key")
                || keys.contains("publicKey") || keys.contains("public_key") {
                return dict
            }
            for child in dict.values {
                if let hit = findPairingDict(child, depth: depth + 1) { return hit }
            }
        } else if let dict = value as? NSDictionary {
            var converted: [String: Any] = [:]
            for (k, v) in dict { if let k = k as? String { converted[k] = v } }
            return findPairingDict(converted, depth: depth)
        } else if let array = value as? [Any] {
            for child in array {
                if let hit = findPairingDict(child, depth: depth + 1) { return hit }
            }
        }
        return nil
    }

    private nonisolated static func dataValue(_ value: Any?) -> Data? {
        if let data = value as? Data { return data }
        if let string = value as? String {
            if let data = Data(base64Encoded: string) { return data }
            let hex = string.filter { $0.isHexDigit }
            if hex.count % 2 == 0, !hex.isEmpty {
                var data = Data()
                var index = hex.startIndex
                while index < hex.endIndex {
                    let next = hex.index(index, offsetBy: 2)
                    if let byte = UInt8(hex[index..<next], radix: 16) {
                        data.append(byte)
                    } else { return nil }
                    index = next
                }
                return data
            }
        }
        return nil
    }

    private nonisolated static func takeString(
        _ ptr: inout UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptrValue = ptr else { return nil }
        let string = String(cString: ptrValue)
        stikpair_string_free(ptrValue)
        ptr = nil
        return string
    }
}

/// ⚡️页远程 RSD 区：连接/挂载状态分开报，失败原因分开。
struct LCRSDSection: View {
    @ObservedObject private var rsd = LCRSDJITManager.shared
    @ObservedObject private var pairing = LCPairingManager.shared

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("远程配对 RSD 隧道")
                    Text(pairing.isImported(.remote)
                         ? "10.7.0.1:49152 · 内置 JIT 走这条"
                         : "还没导入远程配对文件（设置里导入）")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text(rsd.state.label)
                    .font(.footnote)
                    .foregroundStyle(rsd.isConnected ? .green : .secondary)
                    .multilineTextAlignment(.trailing)
            }
            if pairing.isImported(.remote) {
                Button(rsd.isConnected ? "重新检测隧道" : "连接 RSD 隧道") {
                    Task {
                        if rsd.isConnected { rsd.disconnect() }
                        _ = await rsd.connect()
                    }
                }
                Button("挂载 DDI（经 RSD）") {
                    Task { _ = await rsd.mountDDI() }
                }
            }
            if !rsd.lastLog.isEmpty {
                Text(rsd.lastLog)
                    .font(.footnote).foregroundStyle(.secondary)
                    .lineLimit(6)
            }
        } header: {
            Text("远程 JIT")
        } footer: {
            Text("V29 起不自动连隧道（V28 自动连崩宿主）：点上面按钮或带 JIT 启动时才连。⚡️ 远程发光只认隧道真连上（验过 iOS 版本），光回环口通不算。"
                + "带 JIT 启动客人时宿主内 attach，不再跳外部 StikDebug。")
        }
    }
}
