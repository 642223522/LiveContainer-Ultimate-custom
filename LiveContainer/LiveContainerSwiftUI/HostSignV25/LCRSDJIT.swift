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
    private var attachedPid: Int?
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

    /// 按需连接：页面/图标出现绝不检测、绝不连（V28 自动连崩宿主的教训）。
    func refreshIfStale() async {}

    // MARK: - 连接 / 挂载 / attach

    @discardableResult
    func connect() async -> Bool {
        if isConnected { return true }
        if state == .connecting || state == .mounting { return false }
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
        switch result {
        case .success(let version):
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
        if mounted { return true }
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
            mounted = true
            state = .mounted
            LCDDIManager.shared.markMountedExternally()
            LCV22LogWrite("DDI 已挂载（\(GnoixDDIImageVariant.forCurrentDevice().displayName)）",
                          category: .jit)
            return true
        } catch {
            state = .failed("DDI 挂载失败：\(error.localizedDescription)")
            LCV22LogWrite("DDI 挂载失败：\(error.localizedDescription)", category: .jit)
            return false
        }
    }

    /// 真 attach：挂 DDI → Gnoix 引擎 attach。
    /// - pid == 自身（经典模式）：enableJIT raw 自附加防死锁 + CS_DEBUGGED 轮询确认；
    /// - 子进程（多任务）：TXM 常驻调试器 attach 后后台守护 brk 协议，
    ///   脚本由客态经 brk #0x68/#0xf00d 注入运行时执行（Gnoix 口径），
    ///   ⚡️ 选的 scriptBase64 不再宿主预执行（旧版预执行只是定义 commands 表）。
    @discardableResult
    func attach(pid: Int, scriptBase64: String) async -> Bool {
        guard await mountDDI() else { return false }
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
        switch result {
        case .success(let log):
            lastLog = log
            attachedPid = pid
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

    func disconnect() {
        guard engineTouched else { state = .idle; return }
        LCV22LogWrite("JIT 隧道已断开", category: .jit, level: .warning)
        if let attachedPid, attachedPid != Int(getpid()) {
            SideRemoteInstallerService.shared.stopTXMDebuggerSession(pid: pid_t(attachedPid))
        }
        attachedPid = nil
        engineQueue.async {
            SideRemoteInstallerService.shared.disconnect()
        }
        mounted = false
        state = .idle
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
                        if rsd.isConnected { rsd.disconnect() }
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
