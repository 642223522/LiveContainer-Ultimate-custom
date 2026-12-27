// LCRSDJIT.swift — 缝合怪 V30
// 内置 JIT 引擎换 Gnoix JIT 块（见 GnoixJIT/，AGPL-3.0 移植）：
// SideRemoteInstallerService 隧道（RemotePairing CDTunnel / CoreDeviceProxy
// 双路由、Bonjour 动态端口发现、双心跳、子服务自愈）+ Gnoix DDI 管理器
// （iOS 26.4+/27 Cryptex、之前 Personalized，运行时下载）+ enableJIT
// （子进程同步握手确认 / 自身 raw vAttach+'+'+D 防死锁）+ TXM 常驻调试器
// （brk #0xf00d/#0x68/#0x69 + 脚本运行时，多任务子进程）。
// V28/V29 自研 StikPairFFI stikrsd_* 已整块删除，单 idevice 副本
// （IDevice.framework，dlopen 不链接），不混句柄。
// 按需连接铁律不变：进 ⚡️ 页、⚡️ 图标出现零检测零连接；只在用户点
// 「连接隧道」/「挂载 DDI」或带 JIT 启动客人时才连。⚡️ 发光只认隧道真连上。

import Foundation
import SwiftUI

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
        case .connecting: return "连接隧道中…"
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
    @Published private(set) var lastLog: String = ""

    private var mounted = false
    /// 多任务可同时 attach 多个客人 pid，逐个记、逐个停。
    private var attachedPids: Set<Int> = []
    /// 隧道 iOS 版本（connect/mount 成功时记，DDI 缓存删除退回
    /// connected 时复用，不瞎编）。
    private var tunnelVersion: String?
    /// 失效代次：只在 disconnect/删 DDI 缓存时自增；操作开始时
    /// 捕获，期间被断开/删缓存，完成结果对不上代次就丢弃、不
    /// 覆盖新状态。并发 attach 多个 pid 同代次，互不失效。
    private var generation = 0
    /// 引擎单例 init 会启 Bonjour 发现器——没连过就绝不触碰它。
    private var engineTouched = false
    /// 引擎阻塞调用（ensureConnected/enableJIT/TXM attach）都在这条队列跑。
    private let engineQueue = DispatchQueue(label: "LCV30.gnoixJIT", qos: .userInitiated)

    private init() {}

    /// ⚡️ 发光唯一依据：隧道真连上（引擎 isConnected），探口不算。
    var isConnected: Bool { state.isLive }
    /// 兼容旧调用名：V30 起经典/远程任一槽有配对即可走内置 JIT
    /// （经典走 CoreDeviceProxy 直连，远程走 RemotePairing 回环）。
    var hasRemotePairing: Bool { LCPairingManager.shared.isImported }
    var hasAnyPairing: Bool { hasRemotePairing }

    // MARK: - 连接 / 挂载 / attach

    @discardableResult
    func connect() async -> Bool {
        if isConnected { return true }
        if state == .connecting || state == .mounting { return false }
        if case .attaching = state { return false }
        let gen = generation
        guard SideFFI.isIDeviceLoaded else {
            state = .failed("IDevice.framework 未加载（打包缺失），内置 JIT 不可用")
            LCV22LogWrite("JIT 不可用：IDevice.framework 未加载", category: .jit, level: .error)
            return false
        }
        guard let pairing = LCGnoixJITBridge.currentPairingFile() else {
            state = .failed("还没导入配对文件（经典/远程任一，设置里导入）")
            LCV22LogWrite("JIT 未连接：还没导入配对文件", category: .pairing, level: .warning)
            return false
        }
        engineTouched = true
        state = .connecting
        LCV22LogWrite("JIT 开始连接隧道", category: .jit)
        let result: Result<String, String> = await withCheckedContinuation { cont in
            engineQueue.async {
                do {
                    try SideRemoteInstallerService.shared.ensureConnected(pairing: pairing)
                    let v = ProcessInfo.processInfo.operatingSystemVersion
                    cont.resume(returning: .success("\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"))
                } catch {
                    cont.resume(returning: .failure(error.localizedDescription))
                }
            }
        }
        guard gen == generation else { return false }
        switch result {
        case .success(let version):
            tunnelVersion = version
            state = .connected(version: version)
            LCV22LogWrite("JIT 隧道已通（idevice 引擎，iOS \(version)）", category: .jit)
            return true
        case .failure(let msg):
            state = .failed("隧道连接失败：\(msg)")
            LCV22LogWrite("JIT 隧道连接失败：\(msg)", category: .jit)
            return false
        }
    }

    @discardableResult
    func mountDDI() async -> Bool {
        if mounted {
            // 早退也同步状态：mounted 标记在、state 却停在
            // connected/failed 时 UI 会谎报未挂载。
            state = .mounted
            LCDDIManager.shared.markMountedExternally()
            return true
        }
        let gen = generation
        guard SideFFI.isIDeviceLoaded else {
            state = .failed("IDevice.framework 未加载（打包缺失），内置 JIT 不可用")
            LCV22LogWrite("JIT 不可用：IDevice.framework 未加载", category: .jit, level: .error)
            return false
        }
        guard let pairing = LCGnoixJITBridge.currentPairingFile() else {
            state = .failed("还没导入配对文件（经典/远程任一，设置里导入）")
            LCV22LogWrite("JIT 未连接：还没导入配对文件", category: .pairing, level: .warning)
            return false
        }
        engineTouched = true
        state = .mounting
        do {
            // Gnoix DDI 管理器：先查已挂载，未挂则下载（Cryptex/Personalized
            // 按系统选）再经隧道挂载；与既有 DDI 缓存同目录。
            try await GnoixDeveloperDiskImageManager.shared.ensureMounted(pairing: pairing)
            guard gen == generation else { return false }
            mounted = true
            let v = ProcessInfo.processInfo.operatingSystemVersion
            tunnelVersion = "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
            state = .mounted
            LCDDIManager.shared.markMountedExternally()
            LCV22LogWrite("DDI 已挂载（\(GnoixDDIImageVariant.forCurrentDevice().displayName)）",
                          category: .jit)
            return true
        } catch {
            guard gen == generation else { return false }
            state = .failed("DDI 挂载失败：\(error.localizedDescription)")
            LCV22LogWrite("DDI 挂载失败：\(error.localizedDescription)", category: .jit)
            return false
        }
    }

    /// 真 attach：挂 DDI → Gnoix 引擎 attach。不带脚本：⚡️/每 app
    /// 选的 JIT 脚本内置 attach 不执行，仅 StikDebug/StosDebug 生效
    /// （入口已按启动器禁用，这里也不收脚本参数，免得假报执行）。
    /// - pid == 自身（经典模式）：enableJIT raw 自附加防死锁 + CS_DEBUGGED 轮询确认；
    /// - 子进程（多任务）：TXM 常驻调试器 attach 后后台守护 brk 协议。
    @discardableResult
    func attach(pid: Int) async -> Bool {
        guard await mountDDI() else { return false }
        let gen = generation
        guard let pairing = LCGnoixJITBridge.currentPairingFile() else {
            state = .failed("还没导入配对文件（经典/远程任一，设置里导入）")
            LCV22LogWrite("JIT 未连接：还没导入配对文件", category: .pairing, level: .warning)
            return false
        }
        state = .attaching(pid: pid)
        let isSelf = pid == Int(getpid())
        let result: Result<String, String> = await withCheckedContinuation { cont in
            engineQueue.async {
                let semaphore = DispatchSemaphore(value: 0)
                var outcome: Result<String, String> = .failure("JIT attach 未完成")
                Task.detached(priority: .userInitiated) {
                    do {
                        if isSelf {
                            try await SideRemoteInstallerService.shared.enableJIT(
                                pid: pid_t(pid), pairing: pairing)
                            outcome = .success("自身 JIT 已激活（CS_DEBUGGED）")
                        } else {
                            try await SideRemoteInstallerService.shared.startTXMDebuggerSession(
                                pid: pid_t(pid), pairing: pairing)
                            outcome = .success("TXM 常驻调试器已 attach pid \(pid)")
                        }
                    } catch {
                        outcome = .failure(error.localizedDescription)
                    }
                    semaphore.signal()
                }
                semaphore.wait()
                cont.resume(returning: outcome)
            }
        }
        guard gen == generation else {
            // 已被 disconnect/换代：刚 attach 上的 TXM 会话没人记账，
            // 立刻停掉，不留孤儿调试器。
            if case .success = result, !isSelf {
                SideRemoteInstallerService.shared.stopTXMDebuggerSession(pid: pid_t(pid))
            }
            return false
        }
        switch result {
        case .success(let log):
            lastLog = log
            attachedPids.insert(pid)
            state = .attached(pid: pid)
            LCV22LogWrite("JIT attach pid \(pid) 成功（\(isSelf ? "自身" : "TXM 常驻")）",
                          category: .jit)
            return true
        case .failure(let msg):
            lastLog = msg
            state = .failed("JIT attach 失败：\(msg)")
            LCV22LogWrite("JIT attach pid \(pid) 失败：\(msg)", category: .jit)
            return false
        }
    }

    /// 断开并等引擎真断完才返回：重新检测 await 它之后再 connect，
    /// 两步在同一条 engineQueue 上串行，不会新连接被旧 disconnect 掐掉。
    func disconnect() async {
        generation += 1
        let pids = attachedPids
        attachedPids = []
        mounted = false
        state = .idle
        guard engineTouched else { return }
        LCV22LogWrite("JIT 隧道已断开", category: .jit, level: .warning)
        for pid in pids where pid != Int(getpid()) {
            SideRemoteInstallerService.shared.stopTXMDebuggerSession(pid: pid_t(pid))
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            engineQueue.async {
                SideRemoteInstallerService.shared.disconnect()
                cont.resume()
            }
        }
    }

    /// 本地 DDI 缓存被删：同步清掉已挂载标记，状态退回隧道已通
    /// （attached 的客人不断，隧道不断；下次 attach 重新挂 DDI）。
    func noteDDICacheDeleted() {
        generation += 1
        mounted = false
        switch state {
        case .mounted, .mounting, .connecting, .attaching:
            // 在途操作已被上面的代次自增失效、完成结果会被丢弃，
            // 这里必须给终态，不然 state 永远停在进行中。
            let v = ProcessInfo.processInfo.operatingSystemVersion
            state = .connected(version: tunnelVersion
                ?? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
        default:
            break
        }
    }
}

/// ⚡️页远程 JIT 区：连接/挂载状态分开报，失败原因分开。
struct LCRSDSection: View {
    @ObservedObject private var rsd = LCRSDJITManager.shared
    @ObservedObject private var pairing = LCPairingManager.shared

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("内置 JIT 隧道（idevice 引擎）")
                    Text(pairing.isImported
                         ? "经典直连 / 远程回环自动选 · 内置 JIT 走这条"
                         : "还没导入配对文件（设置里导入，经典/远程任一）")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text(rsd.state.label)
                    .font(.footnote)
                    .foregroundStyle(rsd.isConnected ? .green : .secondary)
                    .multilineTextAlignment(.trailing)
            }
            if pairing.isImported {
                Button(rsd.isConnected ? "重新检测隧道" : "连接隧道") {
                    Task {
                        if rsd.isConnected { await rsd.disconnect() }
                        _ = await rsd.connect()
                    }
                }
                Button("挂载 DDI（经隧道）") {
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
            Text("idevice 引擎（隧道/DDI/attach/TXM 常驻）。"
                + "不自动连：点上面按钮或带 JIT 启动时才连；⚡️ 发光只认隧道真连上。"
                + "带 JIT 启动客人时宿主内 attach。")
        }
    }
}
