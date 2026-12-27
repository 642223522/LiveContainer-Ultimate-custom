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
import UIKit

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
        guard await LCCellularGuide.shared.prepareIfNeeded(action: "JIT 启用") else {
            state = .failed("已取消（蜂窝模式引导未完成）")
            return false
        }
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
        // 蜂窝引导飞行时建立并持有的连接在这里直接复用：
        // ensureConnected 认已建立连接/心跳存活，不新建探测
        // 连接复核（蜂窝下新探必失败，见 LCCellularGuide 根因
        // 注释）；真断了同一通道自动重连（最多 3 轮、间隔
        // 2 秒），不回蜂窝引导循环。
        var result: Result<String, String> = .failure("隧道连接未完成")
        for attempt in 1...3 {
            result = await withCheckedContinuation { cont in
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
            if case .success = result { break }
            if attempt < 3 {
                LCV22LogWrite("JIT 隧道第 \(attempt) 轮没连上，2 秒后同通道重连",
                              category: .jit, level: .warning)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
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
        if !mounted {
            guard await LCCellularGuide.shared.prepareIfNeeded(action: "JIT 启用") else {
                state = .failed("已取消（蜂窝模式引导未完成）")
                return false
            }
        }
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
        .cellularGuideSheet()
    }
}

// MARK: - 蜂窝模式引导（照 SideInstaller 形态：小窗弹窗+
// 一步一停+手动飞行模式；隧道确认对齐 SideInstaller 蜂窝口径）
//
// 根因（真机 V47 三处蜂窝引导全卡「正在确认隧道」30 秒后回
// 第 2 步循环）：蜂窝下 iOS 不接受回环 VPN 新连接，飞行模式
// 技巧的本质是飞行时建立连接、关飞行后保住已建立连接；V47
// 的 tunnelHold 步却在关飞行后用 isHostPortReachable 新建 TCP
// 探测 10.7.0.1，新连接必然探不到，必卡必循环。
// SideInstaller 口径：飞行时建立 lockdown/RSD 连接并持有，
// 关飞行后确认的是已建立连接还活着，不新探。本轮照此改：
// ① tunnelUp（飞行中）探测候选 10.7.0.1 + 当前 utun 接口
//    IPv4（Surge reflect / LocalDevVPN 都认，不认软件名），
//    探通后立即建立并持有真实连接——优先现有配对走
//    SideRemoteInstallerService.ensureConnected（RSD 隧道+
//    心跳持有，后续 JIT/装机直接复用），无配对或 ensure
//    失败时持有裸 TCP socket 不关闭；建立成功才进下一步。
// ② tunnelHold（关飞行后）只验已持有连接存活（服务心跳/
//    隧道状态，或裸 socket SO_ERROR+POLLHUP+MSG_PEEK 非
//    阻塞检查），绝不新建探测连接；活着立即继续原任务；
//    服务连接死了等其自动重连（节流重试 ensure，最多
//    30 秒），裸 socket 死了不会自活、立即停步；等不到停
//    当前步明说真实原因，用户手动点「重新引导」才回
//    tunnelUp 重新建连接，不假循环。
// ③ 入口：隧道已持有连接（服务已连/裸 socket 活着）直接
//    放行不弹窗；Wi-Fi 直接放行；蜂窝先提示确认才开始。
// 网络识别：Wi-Fi 看 en0 真实地址+路径 .wifi，蜂窝看路径
// .cellular，无网（飞行）不误判成蜂窝。弹窗走 UIKit
// UIAlertController 小窗、触发即弹，回前台立即重显。
// 每步探测/建连/保活结果落盘 LCV22LogWrite（host 打码，
// 不记 UDID/票据），失败带真实错误（errno/服务错误文案）。
//
// V51（真机 V50：Surge 已连持有→开飞行→持有连接死→自动
// 回退「飞行里建连接」探全 errno 51 死循环）：状态机只前进
// 或停当前步等用户重试/取消，绝不自动回退。持有连接飞行中
// 死了前进到 airplaneWiFi 步：保持飞行、把 Wi-Fi 重新打开
// （飞行+Wi-Fi 开，Surge 这类回环才可能重新建立）再探一次；
// 仍不行停步明说这类回环软件飞行下建不了，切 LocalDevVPN
// 或连 Wi-Fi，不假装都能通。LocalDevVPN 飞行里建连接的旧
// 顺序保留为用户手动选择（tunnelUp），探不到停步等重试或
// 前进 Wi-Fi 步，不再每秒死探。

import Network
import Darwin

@MainActor
final class LCCellularGuide: ObservableObject {
    static let shared = LCCellularGuide()

    enum Step: Equatable {
        case confirm     // 先提示，用户确认才开始
        case tunnelFirst // V50: 有网时先连隧道并持有（Surge reflect 飞行中建不了）
        case airplaneOn
        case tunnelUp    // 飞行中探测+建立并持有真实连接（用户手动选旧顺序）
        case airplaneWiFi // V51: 持有连接飞行中死了，保持飞行打开 Wi-Fi 再探
        case airplaneOff
        case tunnelHold  // 关飞行后只验已持有连接存活，不新探
    }

    /// 飞行时建立、关飞行后保住的已建立连接。
    private enum HeldConnection {
        /// SideRemoteInstallerService 隧道（心跳持有，后续复用）。
        case service
        /// 无配对/ensure 失败时的裸 TCP socket，持有不关闭。
        case rawSocket(fd: Int32, host: String, port: Int)
    }

    @Published private(set) var presenting = false
    @Published private(set) var step: Step = .confirm
    @Published private(set) var actionName = ""

    private var continuation: CheckedContinuation<Bool, Never>?
    private var pollTask: Task<Void, Never>?
    private var holdDeadline: Date?
    /// tunnelHold 等不到存活时停当前步的真实原因（非空 =
    /// 停步等用户手动重新引导/取消，不自动回第 2 步）。
    private var holdFailure: String?
    private var lastHoldError = ""
    private var lastHoldRetryAt: Date?
    private var held: HeldConnection?
    /// 飞行中探通的 host，服务重连时同一通道带回去。
    private var heldTargetHost: String?
    /// 引导器自己建过服务连接（入口查服务状态前先确认引擎
    /// 已被触碰过，没连过绝不为查状态去碰服务单例启 Bonjour）。
    private var serviceEstablishedByGuide = false
    /// 建连/重连进行中防 poll 与手动重检重入。
    private var establishing = false
    /// 用户手动重新引导后强制新建：旧服务 disconnect 在
    /// establishQueue 上异步执行，建连前不认旧持有连接
    /// 存活，免得 disconnect 还没跑就误判活着跳过重建。
    private var forceFreshEstablish = false
    /// 相同失败只落盘一次（poll 每秒一轮，不刷日志）。
    private var lastFailureSignature: String?
    /// 第 2 步最近一轮探测明细（弹窗明说探了哪些、隧道接口
    /// 在不在，给可操作提示，不干等；V49 Surge reflect 卡
    /// 第 2 步真机反馈后加）。
    private var lastProbeReport = ""
    /// V51: 用户手动选了旧顺序（飞行里建连接，LocalDevVPN）。
    /// 没选时持有连接死了只前进 Wi-Fi 步，绝不自动回退旧顺序。
    private var oldOrderChosen = false
    /// V51: 当前步探测失败已停步（非空=停步文案），poll 不再
    /// 自动重探，用户点重试才清。防 errno 51 死探循环。
    private var stoppedFailure: String?
    private weak var alert: UIAlertController?
    /// 当前弹窗的按钮组签名，变了才拆掉重弹（同组只更新文案）。
    private var presentedButtonKind: String?
    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "LCV47.cellular.guide")
    /// ensureConnected 是同步阻塞调用，放后台队列（照
    /// LCRSDJITManager.connect 的 engineQueue 调法）。
    private let establishQueue = DispatchQueue(
        label: "LCV47.cellular.establish", qos: .userInitiated)

    private init() {
        monitor.start(queue: monitorQueue)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.presentAlertIfNeeded() }
        }
    }

    private var path: NWPath { monitor.currentPath }
    private var onWiFi: Bool {
        CellularNetworkChecker.isWiFiInterfaceActive()
            || path.usesInterfaceType(.wifi)
    }
    private var onCellular: Bool {
        !onWiFi && path.status == .satisfied
            && path.usesInterfaceType(.cellular)
    }

    // MARK: 入口

    /// Wi-Fi/隧道已持有连接直接放行不弹窗；蜂窝且没持有
    /// 连接才引导，且先弹窗提示、用户确认才开始。返回
    /// false = 用户取消/持有连接没保住且用户不重试。
    /// 入口绝不新建探测连接判隧道（蜂窝下新连接必探不到，
    /// 那是 V47 必卡的根因），只认已持有连接存活。
    func prepareIfNeeded(action: String) async -> Bool {
        if onWiFi { return true }
        if heldConnectionAlive().alive {
            forceFreshEstablish = false
            LCV22LogWrite("蜂窝模式：隧道已持有连接活着，\(action)直接放行",
                          category: .jit)
            return true
        }
        guard onCellular else { return true }
        guard continuation == nil else { return false }
        actionName = action
        step = .confirm
        holdFailure = nil
        lastFailureSignature = nil
        lastProbeReport = ""
        oldOrderChosen = false
        stoppedFailure = nil
        presenting = true
        LCV22LogWrite("蜂窝模式提示：\(action)（蜂窝且未持有隧道连接，等用户确认）",
                      category: .jit)
        return await withCheckedContinuation { cont in
            continuation = cont
            presentAlertIfNeeded()
            pollTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard let self else { return }
                    await self.advance()
                }
            }
        }
    }

    // MARK: 已持有连接存活（只验已建立连接，绝不新探）

    private func heldConnectionAlive() -> (alive: Bool, reason: String) {
        switch held {
        case .service:
            let alive = SideRemoteInstallerService.shared.hasHeldConnection
            return (alive, alive ? "服务隧道/心跳活着" : "服务隧道已断（心跳/句柄没了）")
        case .rawSocket(let fd, let host, let port):
            let check = Self.rawSocketLiveness(fd: fd)
            return (check.alive,
                    "裸 socket \(Self.maskedHost(host)):\(port) \(check.reason)")
        case nil:
            // 引导外建的服务连接（JIT 已连）同样算持有；只在
            // 引擎确已被触碰过时才查服务，免得查状态启 Bonjour。
            guard LCRSDJITManager.shared.isConnected
                    || serviceEstablishedByGuide else {
                return (false, "未持有连接")
            }
            let alive = SideRemoteInstallerService.shared.hasHeldConnection
            if alive { held = .service }
            return (alive, alive ? "服务隧道/心跳活着" : "服务隧道已断（心跳/句柄没了）")
        }
    }

    /// 裸 socket 存活：SO_ERROR + POLLHUP/POLLERR + MSG_PEEK
    /// 非阻塞检查，全程不新建连接、不消费数据。POLLHUP 先于
    /// MSG_PEEK 判：对端发完 greeting 就关时缓冲里还有数据，
    /// 只 peek 会把已关连接误报活着。
    nonisolated private static func rawSocketLiveness(
        fd: Int32) -> (alive: Bool, reason: String) {
        var err: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &errLen) != 0 {
            return (false, "getsockopt 失败 \(errnoText(errno))")
        }
        if err != 0 {
            return (false, "SO_ERROR \(errnoText(err))")
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&pfd, 1, 0) > 0,
           pfd.revents & (Int16(POLLHUP) | Int16(POLLERR)) != 0 {
            return (false, "对端已关闭（POLLHUP/POLLERR）")
        }
        var byte: UInt8 = 0
        let received = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if received > 0 { return (true, "活着（有数据）") }
        if received == 0 { return (false, "对端已关闭（EOF）") }
        let code = errno
        if code == EAGAIN || code == EWOULDBLOCK {
            return (true, "活着（无数据）")
        }
        return (false, "recv 失败 \(errnoText(code))")
    }

    nonisolated private static func errnoText(_ code: Int32) -> String {
        let text = NSError(domain: NSPOSIXErrorDomain,
                           code: Int(code)).localizedDescription
        return "errno \(code) \(text)"
    }

    /// host 打码落盘：只留前两段（10.7.*.*），不记完整地址。
    nonisolated private static func maskedHost(_ host: String) -> String {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return "***" }
        return "\(parts[0]).\(parts[1]).*.*"
    }

    // MARK: 状态机

    private func advance() async {
        guard presenting else { return }
        // V51: 停步失败等用户手动重试/前进/取消，poll 不重探。
        if stoppedFailure != nil { return }
        switch step {
        case .confirm:
            break // 等用户点确认，不自动开始
        case .tunnelFirst:
            // V50 顺序：蜂窝还在时先开隧道软件连上、建立并
            // 持有连接，再开飞行。Surge reflect 飞行中显示
            // 「等待网络」，新建连接探 reflect 地址全 errno 51，
            // 必须有网时先建好持有。探不到可点按钮走旧顺序
            // （飞行里建，LocalDevVPN 那条，用户手动选）。
            if onWiFi {
                finishOverWiFi()
            } else if path.status != .satisfied {
                // V51: 提前开了飞行。持有活着前进等关飞行；
                // 没持有/已死前进 Wi-Fi 步，绝不自动回退旧顺序
                // 在飞行里死探（V50 死循环根因）。
                if heldConnectionAlive().alive {
                    setStep(.airplaneOff)
                } else if oldOrderChosen {
                    setStep(.tunnelUp)
                } else {
                    enterAirplaneWiFi(reason: "还没持有连接就开了飞行模式")
                }
            } else {
                _ = await establishHeldConnection(successStep: .airplaneOn)
            }
        case .airplaneOn:
            if onWiFi {
                finishOverWiFi()
            } else if path.status != .satisfied {
                if heldConnectionAlive().alive {
                    setStep(.airplaneOff)
                } else if oldOrderChosen {
                    setStep(.tunnelUp)
                } else {
                    // V51: 持有连接飞行中死了（Surge 真机）：
                    // 前进 Wi-Fi 步，不回退飞行里死探。
                    enterAirplaneWiFi(reason: "持有连接在飞行模式下已断")
                }
            }
        case .tunnelUp:
            if onWiFi {
                finishOverWiFi()
            } else if onCellular {
                // 蜂窝还在/已恢复（没开飞行或提前关了）：停当前
                // 步等用户开飞行，不回退上一步、不假探。
                logFailureOnce(
                    signature: "tunnelUp-cellular",
                    message: "蜂窝模式引导：蜂窝还在，停当前步等打开飞行模式再建连接")
                presentAlertIfNeeded()
            } else if !(await establishHeldConnection()) {
                // LocalDevVPN 旧顺序探不到：停步等重试或前进
                // Wi-Fi 步，不每秒死探。
                enterStoppedFailure(
                    "飞行中没探到隧道。确认 LocalDevVPN 已打开连上，点「重新检测」再探；"
                    + "Surge 这类回环飞行下建不了，点「打开 Wi-Fi 再试」，或取消切 LocalDevVPN / 连 Wi-Fi。")
            }
        case .airplaneWiFi:
            // V51: 保持飞行、Wi-Fi 重新打开后才探。Wi-Fi 接口
            // 没起来就停步等用户操作，不探、不循环。
            if CellularNetworkChecker.isWiFiInterfaceActive() {
                if await establishHeldConnection(successStep: .airplaneOff) {
                    // Wi-Fi 已开且隧道持有建立：直接继续原任务，
                    // 用户之后关飞行恢复蜂窝不影响已持有连接复用
                    // （入口会再验存活）。
                    LCV22LogWrite(
                        "蜂窝模式引导：飞行+Wi-Fi 下隧道已建立并持有，继续\(actionName)",
                        category: .jit)
                    finish(true)
                } else {
                    enterStoppedFailure(
                        "飞行模式下打开 Wi-Fi 后仍探不到隧道：这类回环软件（Surge 等）飞行下建不了连接。"
                        + "切 LocalDevVPN（飞行里能建）或连上 Wi-Fi 再来，或点「重新检测」重试。")
                }
            } else if onCellular {
                // 用户关了飞行恢复蜂窝：停步明说，不回退重走。
                logFailureOnce(
                    signature: "airplaneWiFi-cellular",
                    message: "蜂窝模式引导：飞行已关蜂窝恢复，停当前步等用户决定")
                enterStoppedFailure(
                    "飞行模式已关闭、蜂窝恢复了，隧道还没连上。重新打开飞行模式后点「重新检测」，或取消后连 Wi-Fi / 切 LocalDevVPN。")
            }
        case .airplaneOff:
            if onCellular || onWiFi {
                // 蜂窝回来了：确认的是已持有连接还活着，
                // 不新建探测连接（V47 根因）。
                holdDeadline = Date().addingTimeInterval(30)
                lastHoldRetryAt = nil
                lastHoldError = ""
                LCV22LogWrite("蜂窝模式引导：蜂窝已恢复，确认已持有连接存活",
                              category: .jit)
                setStep(.tunnelHold)
                await checkHold()
            }
        case .tunnelHold:
            await checkHold()
        }
    }

    /// V51: 前进到飞行+Wi-Fi 步（只前进，不回退）。
    private func enterAirplaneWiFi(reason: String) {
        lastProbeReport = ""
        LCV22LogWrite(
            "蜂窝模式引导：\(reason)，前进到保持飞行打开 Wi-Fi 再探",
            category: .jit, level: .warning)
        setStep(.airplaneWiFi)
    }

    /// V51: 停当前步等用户重试/前进/取消，poll 不再自动重探。
    private func enterStoppedFailure(_ message: String) {
        stoppedFailure = message
        LCV22LogWrite("蜂窝模式引导：停当前步。\(message)",
                      category: .jit, level: .warning)
        presentAlertIfNeeded()
    }

    private func finishOverWiFi() {
        LCV22LogWrite("蜂窝模式引导：Wi-Fi 已恢复，直接继续\(actionName)",
                      category: .jit)
        finish(true)
    }

    // MARK: tunnelUp：飞行中探测+建立并持有真实连接

    private enum SocketConnectResult: Sendable {
        case success(Int32)
        case failure(String)
    }

    /// 非阻塞 connect 带超时，成功返回持有中的 fd（不关闭），
    /// 失败带真实 errno。只在飞行中（tunnelUp）调用建新连接。
    nonisolated private static func connectSocket(
        host: String, port: Int,
        timeoutSeconds: Double) -> SocketConnectResult {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var servinfo: UnsafeMutablePointer<addrinfo>?
        let gaiStatus = getaddrinfo(host, String(port), &hints, &servinfo)
        guard gaiStatus == 0, let info = servinfo else {
            return .failure("getaddrinfo 失败（code \(gaiStatus)）")
        }
        defer { freeaddrinfo(servinfo) }
        let sock = socket(info.pointee.ai_family,
                          info.pointee.ai_socktype,
                          info.pointee.ai_protocol)
        guard sock >= 0 else {
            return .failure("socket 失败 \(errnoText(errno))")
        }
        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        if connect(sock, info.pointee.ai_addr,
                   info.pointee.ai_addrlen) == 0 {
            return .success(sock)
        }
        let connectErrno = errno
        guard connectErrno == EINPROGRESS else {
            Darwin.close(sock)
            return .failure("connect 失败 \(errnoText(connectErrno))")
        }
        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        let pollResult = poll(&pfd, 1, Int32(timeoutSeconds * 1000))
        if pollResult == 0 {
            Darwin.close(sock)
            return .failure("connect 超时（\(timeoutSeconds) 秒）")
        }
        if pollResult < 0 {
            let pollErrno = errno
            Darwin.close(sock)
            return .failure("poll 失败 \(errnoText(pollErrno))")
        }
        var err: Int32 = 0
        var errLen = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &errLen) != 0 {
            let optErrno = errno
            Darwin.close(sock)
            return .failure("getsockopt 失败 \(errnoText(optErrno))")
        }
        if err != 0 {
            Darwin.close(sock)
            return .failure("connect 失败 \(errnoText(err))")
        }
        return .success(sock)
    }

    /// 探测候选：10.7.0.1 + 当前 utun 接口 IPv4，认隧道真
    /// 连通不认软件名（Surge reflect / LocalDevVPN 都行）。
    private static func candidateHosts() -> [String] {
        // 通用识别，不认软件名不写死某一家（V49 用户定）：
        // 常见回环地址 + 全部 utun/ipsec 接口的对端（网关）、
        // 本机地址、同 /24 网关 .1，逐个探 lockdownd/RSD
        // 真连通为准。Surge reflect / LocalDevVPN /
        // WireGuard / 其它回环隧道都走这一套。
        var hosts: [String] = []
        func add(_ host: String?) {
            guard let host, !host.isEmpty, host != "0.0.0.0",
                  !hosts.contains(host) else { return }
            hosts.append(host)
        }
        add("10.7.0.1")
        let tunnels = NetworkInterface.ipv4Entries().filter {
            ($0.name.hasPrefix("utun") || $0.name.hasPrefix("ipsec"))
                && ($0.isUp || $0.isRunning) && !$0.address.isEmpty
        }
        for entry in tunnels { add(entry.peerAddress) }
        for entry in tunnels { add(entry.address) }
        for entry in tunnels {
            let parts = entry.address.split(separator: ".")
            if parts.count == 4 {
                add("\(parts[0]).\(parts[1]).\(parts[2]).1")
            }
        }
        // 其它常见回环/隧道网关段
        for host in ["10.7.0.2", "10.8.0.1", "172.16.0.1",
                     "192.168.7.1", "198.18.0.1"] {
            add(host)
        }
        return Array(hosts.prefix(14))
    }

    /// 接口快照（弹窗/日志诊断）：utun 在不在直接决定
    /// Surge 是否还运行——飞行模式下 Surge 常被系统断开，
    /// utun 消失时探什么都不通，必须明说让用户去 Surge
    /// 重新打开，而不是干等（V49）。
    private static func interfaceSnapshot() -> String {
        let entries = NetworkInterface.ipv4Entries()
        let utuns = entries.filter {
            $0.name.hasPrefix("utun") && ($0.isUp || $0.isRunning)
        }
        let utunText = utuns.isEmpty
            ? "无 utun 接口（隧道软件没在运行）"
            : "utun 接口 \(utuns.count) 个（"
                + utuns.map { "\($0.name) \(maskedHost($0.address))" }
                    .joined(separator: "、") + "）"
        return utunText
    }

    private func establishHeldConnection(successStep: Step = .airplaneOff) async -> Bool {
        guard !establishing else { return false }
        // forceFreshEstablish 在 finish/入口放行时清：本轮引导
        // 内多次探测重试都不认旧持有连接，免得异步 disconnect
        // 还没跑完就误判活着跳过重建。
        if !forceFreshEstablish, heldConnectionAlive().alive {
            // 已有持有连接（手动重试时旧连接其实还活着等）：
            // 直接进关飞行步，不重复建。
            lastFailureSignature = nil
            LCV22LogWrite("蜂窝模式引导：已持有连接活着，进下一步",
                          category: .jit)
            setStep(successStep)
            return true
        }
        clearDeadHeld()
        establishing = true
        defer { establishing = false }

        // 1) 飞行中探测候选 host:port（62078 lockdownd /
        //    49152 RSD），探通的 socket 先留着。
        var probed: (host: String, port: Int, fd: Int32)?
        var failures: [String] = []
        for host in Self.candidateHosts() {
            for port in [62078, 49152] {
                let result = await Task.detached(priority: .userInitiated) {
                    Self.connectSocket(host: host, port: port,
                                       timeoutSeconds: 1.0)
                }.value
                switch result {
                case .success(let fd):
                    probed = (host, port, fd)
                case .failure(let reason):
                    failures.append(
                        "\(Self.maskedHost(host)):\(port) \(reason)")
                }
                if probed != nil { break }
            }
            if probed != nil { break }
        }
        guard let probed else {
            lastProbeReport = "已探：" + failures.joined(separator: "；")
                + "。\n" + Self.interfaceSnapshot() + "。"
                + (step == .tunnelFirst
                    ? "\n先别开飞行模式：打开隧道软件（Surge / LocalDevVPN）连上再回来等自动检测；Surge 另确认回环规则 10.7.0.1 = reflect 还在。一直探不到可点「改飞行里建连接」走旧顺序。"
                    : "\n隧道软件在飞行模式下常被系统断开：去隧道软件重新打开开关（保持飞行模式；Surge 另确认回环规则 10.7.0.1 = reflect 还在），再点「重新检测」。Surge 这类回环飞行下建不了，可点「打开 Wi-Fi 再试」。")
            logFailureOnce(
                signature: "probe-\(failures.joined(separator: ";"))",
                message: "蜂窝模式引导：飞行中探测隧道未通（"
                    + failures.joined(separator: "；") + "；"
                    + Self.interfaceSnapshot()
                    + "），保持飞行等隧道连上")
            presentAlertIfNeeded()
            return false
        }
        heldTargetHost = probed.host
        LCV22LogWrite(
            "蜂窝模式引导：飞行中探通隧道 \(Self.maskedHost(probed.host)):\(probed.port)，建立持有连接",
            category: .jit)

        // 2) 优先现有配对走服务 ensureConnected：RSD 隧道+
        //    心跳持有，后续 JIT/装机直接复用这条已建立连接。
        //    配对取法照现有 JIT 路径（双槽合并）。
        if let pairing = LCGnoixJITBridge.currentPairingFile(),
           SideFFI.isIDeviceLoaded {
            // 探测 socket 释放，服务在飞行中建自己的持有隧道。
            Darwin.close(probed.fd)
            let result: Result<Bool, String> =
                await withCheckedContinuation { cont in
                    establishQueue.async {
                        do {
                            try SideRemoteInstallerService.shared
                                .ensureConnected(pairing: pairing,
                                                 targetIP: probed.host)
                            cont.resume(returning: .success(true))
                        } catch {
                            cont.resume(returning:
                                .failure(error.localizedDescription))
                        }
                    }
                }
            serviceEstablishedByGuide = true
            switch result {
            case .success where SideRemoteInstallerService.shared
                    .hasHeldConnection:
                held = .service
                lastFailureSignature = nil
                LCV22LogWrite(
                    "蜂窝模式引导：服务隧道连接已建立并持有（心跳保活），等关飞行模式",
                    category: .jit)
                if presenting { setStep(successStep) }
                return true
            case .success:
                lastHoldError = "ensureConnected 返回成功但服务无持有连接"
            case .failure(let message):
                lastHoldError = message
            }
            LCV22LogWrite(
                "蜂窝模式引导：服务建连失败（\(lastHoldError)），改持有裸 socket",
                category: .jit, level: .warning)
            // ensure 失败：仍在飞行中，裸 socket 持有兜底。
            let retry = await Task.detached(priority: .userInitiated) {
                Self.connectSocket(host: probed.host, port: probed.port,
                                   timeoutSeconds: 1.0)
            }.value
            switch retry {
            case .success(let fd):
                held = .rawSocket(fd: fd, host: probed.host,
                                  port: probed.port)
                lastFailureSignature = nil
                LCV22LogWrite(
                    "蜂窝模式引导：裸 socket 已建立并持有 \(Self.maskedHost(probed.host)):\(probed.port)，等关飞行模式",
                    category: .jit)
                if presenting { setStep(successStep) }
                return true
            case .failure(let reason):
                lastProbeReport = "探通了 \(Self.maskedHost(probed.host)):\(probed.port)，"
                    + "但建持有连接失败：\(lastHoldError)；裸 socket "
                    + "重试也失败：\(reason)。保持飞行模式，确认隧道"
                    + "软件还连着，等自动重试。"
                presentAlertIfNeeded()
                logFailureOnce(
                    signature: "raw-hold-\(reason)",
                    message: "蜂窝模式引导：裸 socket 持有也失败（\(reason)），保持飞行重试")
                return false
            }
        }

        // 3) 无配对（或 IDevice.framework 未加载）：探通的
        //    socket 本身就是已建立连接，持有不关闭。
        let noPairingReason = SideFFI.isIDeviceLoaded
            ? "还没导入配对文件" : "IDevice.framework 未加载"
        held = .rawSocket(fd: probed.fd, host: probed.host,
                          port: probed.port)
        lastFailureSignature = nil
        LCV22LogWrite(
            "蜂窝模式引导：\(noPairingReason)，裸 socket 已建立并持有 \(Self.maskedHost(probed.host)):\(probed.port)，等关飞行模式",
            category: .jit, level: .warning)
        if presenting { setStep(successStep) }
        return true
    }

    /// 清掉已确认死亡的持有标记（裸 socket 关 fd；服务连接
    /// 交给 ensureConnected 内部 stale 清理重建，不在这里断）。
    private func clearDeadHeld() {
        if case .rawSocket(let fd, _, _) = held {
            Darwin.close(fd)
        }
        held = nil
    }

    // MARK: tunnelHold：关飞行后只验已持有连接存活

    private func checkHold() async {
        guard presenting, holdFailure == nil else { return }
        let check = heldConnectionAlive()
        if check.alive {
            LCV22LogWrite(
                "蜂窝模式引导：关飞行后持有连接存活（\(check.reason)），继续\(actionName)",
                category: .jit)
            finish(true)
            return
        }
        if lastHoldError.isEmpty { lastHoldError = check.reason }
        if case .rawSocket = held {
            // 裸 socket 死了不会自己活，等满 30 秒是假等：
            // 立即停当前步明说，用户手动重新引导才重建。
            enterHoldFailure(
                "关飞行后持有连接已断：\(check.reason)。点「重新引导」回第 1 步先连隧道重新建连接，或取消。")
            return
        }
        if let deadline = holdDeadline, Date() > deadline {
            enterHoldFailure(
                "关飞行后持有连接 30 秒内没恢复：\(check.reason)；最近错误：\(lastHoldError)。点「重新引导」回第 1 步先连隧道重新建连接，或取消。")
            return
        }
        // 服务连接：等服务自动重连——节流重试 ensureConnected
        // （同一通道重建，最多等到 30 秒截止），不回第 2 步。
        await retryServiceReconnectIfDue()
    }

    private func retryServiceReconnectIfDue() async {
        guard !establishing else { return false }
        if let last = lastHoldRetryAt,
           Date().timeIntervalSince(last) < 5 {
            return
        }
        guard let pairing = LCGnoixJITBridge.currentPairingFile(),
              SideFFI.isIDeviceLoaded else {
            logFailureOnce(
                signature: "hold-no-pairing",
                message: "蜂窝模式引导：持有连接已断且无配对可重连，等截止后停步明说")
            return
        }
        establishing = true
        lastHoldRetryAt = Date()
        defer { establishing = false }
        let targetHost = heldTargetHost ?? "10.7.0.1"
        LCV22LogWrite("蜂窝模式引导：持有连接已断，等服务同通道重连",
                      category: .jit, level: .warning)
        let result: Result<Bool, String> =
            await withCheckedContinuation { cont in
                establishQueue.async {
                    do {
                        try SideRemoteInstallerService.shared
                            .ensureConnected(
                                pairing: pairing,
                                targetIP: targetHost)
                        cont.resume(returning: .success(true))
                    } catch {
                        cont.resume(returning:
                            .failure(error.localizedDescription))
                    }
                }
            }
        serviceEstablishedByGuide = true
        guard presenting, step == .tunnelHold, holdFailure == nil else {
            return
        }
        switch result {
        case .success where SideRemoteInstallerService.shared
                .hasHeldConnection:
            held = .service
            LCV22LogWrite(
                "蜂窝模式引导：服务同通道重连成功，持有连接恢复，继续\(actionName)",
                category: .jit)
            finish(true)
        case .success:
            lastHoldError = "ensureConnected 返回成功但服务无持有连接"
            LCV22LogWrite("蜂窝模式引导：服务重连未恢复持有连接（\(lastHoldError)）",
                          category: .jit, level: .warning)
        case .failure(let message):
            lastHoldError = message
            LCV22LogWrite("蜂窝模式引导：服务重连失败（\(message)），继续等截止",
                          category: .jit, level: .warning)
        }
    }

    private func enterHoldFailure(_ message: String) {
        holdFailure = message
        holdDeadline = nil
        LCV22LogWrite("蜂窝模式引导：\(message)",
                      category: .jit, level: .warning)
        presentAlertIfNeeded()
    }

    /// 用户手动重新引导：回 tunnelUp 重新建连接（蜂窝还在时
    /// 状态机会明说先开飞行）。服务旧隧道先断干净，免得
    /// ensure 复用僵死句柄假成功。
    func retryFromHoldFailure() {
        guard presenting, holdFailure != nil else { return }
        holdFailure = nil
        holdDeadline = nil
        lastFailureSignature = nil
        lastProbeReport = ""
        stoppedFailure = nil
        oldOrderChosen = false
        let wasService: Bool
        if case .service = held { wasService = true } else {
            wasService = false
        }
        clearDeadHeld()
        forceFreshEstablish = true
        if wasService {
            establishQueue.async {
                SideRemoteInstallerService.shared.disconnect()
            }
        }
        LCV22LogWrite("蜂窝模式引导：用户手动重新引导，回第 1 步先连隧道重新建连接",
                      category: .jit)
        setStep(.tunnelFirst)
    }

    func recheck() {
        stoppedFailure = nil
        lastFailureSignature = nil
        Task { await advance() }
    }
    func cancel() { finish(false) }

    private func logFailureOnce(signature: String, message: String) {
        guard lastFailureSignature != signature else { return }
        lastFailureSignature = signature
        LCV22LogWrite(message, category: .jit, level: .warning)
    }

    private func setStep(_ newStep: Step) {
        step = newStep
        presentAlertIfNeeded()
    }

    private func finish(_ ok: Bool) {
        guard continuation != nil else { return }
        pollTask?.cancel()
        pollTask = nil
        presenting = false
        holdDeadline = nil
        holdFailure = nil
        stoppedFailure = nil
        forceFreshEstablish = false
        presentedButtonKind = nil
        alert?.dismiss(animated: true)
        alert = nil
        // 持有连接不关：后续原任务直接复用，下次入口先验存活。
        LCV22LogWrite("蜂窝模式引导\(ok ? "完成，继续" : "被用户取消")：\(actionName)",
                      category: .jit)
        continuation?.resume(returning: ok)
        continuation = nil
    }

    // MARK: 小窗弹窗（UIAlertController，触发即弹）

    private var stepTitle: String {
        switch step {
        case .confirm: return "蜂窝模式：\(actionName)"
        case .tunnelFirst: return "第 1 步：先连上隧道"
        case .airplaneOn: return "第 2 步：打开飞行模式"
        case .tunnelUp: return "第 2 步：连上隧道（飞行中）"
        case .airplaneWiFi: return "第 3 步：保持飞行，打开 Wi-Fi"
        case .airplaneOff: return "第 3 步：关闭飞行模式"
        case .tunnelHold:
            return holdFailure == nil ? "正在确认隧道" : "隧道没保住"
        }
    }

    private var stepMessage: String {
        switch step {
        case .confirm:
            return "现在用的是蜂窝流量，隧道还没连上。\(actionName)需要先连上隧道并持有连接、再开飞行模式、最后关飞行恢复蜂窝（连接保住就能继续）。点「开始」才引导，不会自动开始。"
        case .tunnelFirst:
            let base = "先别开飞行模式。打开隧道软件（Surge 回环 / LocalDevVPN 都行）连上，正在建立并持有隧道连接…"
            return lastProbeReport.isEmpty
                ? base : base + "\n\n" + lastProbeReport
        case .airplaneOn:
            return heldConnectionAlive().alive
                ? "隧道连接已建立并持有。在控制中心手动打开飞行模式，检测到断开自动下一步。"
                : "在控制中心手动打开飞行模式。检测到断开自动下一步。"
        case .tunnelUp:
            if let stoppedFailure { return stoppedFailure + (lastProbeReport.isEmpty ? "" : "\n\n" + lastProbeReport) }
            if onCellular {
                return "蜂窝还在。先在控制中心打开飞行模式，再打开 LocalDevVPN 连上，检测到飞行自动建连接。"
            }
            let base = "保持飞行模式，打开 LocalDevVPN 连上，正在建立并持有隧道连接…"
            return lastProbeReport.isEmpty
                ? base : base + "\n\n" + lastProbeReport
        case .airplaneWiFi:
            if let stoppedFailure { return stoppedFailure + (lastProbeReport.isEmpty ? "" : "\n\n" + lastProbeReport) }
            return "隧道连接在飞行模式下断了，这类回环软件（Surge 等）飞行下建不了新连接。保持飞行模式，在控制中心把 Wi-Fi 重新打开（飞行+Wi-Fi 同时开），检测到 Wi-Fi 自动再探隧道；探通就继续。探不通就切 LocalDevVPN 或连 Wi-Fi，不硬等。"
        case .airplaneOff:
            return "隧道连接已建立并持有。手动关闭飞行模式恢复蜂窝，确认持有连接还活着就自动继续。"
        case .tunnelHold:
            if let holdFailure { return holdFailure }
            return "蜂窝已恢复，正在确认已持有连接还活着…（最多等 30 秒，不用再开飞行模式）"
        }
    }

    private var buttonKind: String {
        if step == .confirm { return "confirm" }
        if step == .tunnelFirst { return "tunnelFirst" }
        if holdFailure != nil { return "holdFailure" }
        if stoppedFailure != nil { return "stopped-\(step)" }
        return "normal"
    }

    private func presentAlertIfNeeded() {
        guard presenting,
              UIApplication.shared.applicationState == .active else {
            return
        }
        if let alert, alert.presentingViewController != nil {
            if presentedButtonKind == buttonKind {
                alert.title = stepTitle
                alert.message = stepMessage
                return
            }
            // 按钮组变了（进失败停步）：拆掉重弹，不留旧按钮。
            self.alert = nil
            presentedButtonKind = nil
            alert.dismiss(animated: false) { [weak self] in
                self?.presentAlertIfNeeded()
            }
            return
        }
        guard let top = Self.topViewController() else { return }
        let controller = UIAlertController(
            title: stepTitle, message: stepMessage, preferredStyle: .alert)
        if step == .confirm {
            controller.addAction(UIAlertAction(
                title: "开始", style: .default) { [weak self] _ in
                self?.alert = nil
                self?.presentedButtonKind = nil
                self?.setStep(.tunnelFirst)
            })
        } else if holdFailure != nil {
            controller.addAction(UIAlertAction(
                title: "重新引导（回第 1 步）",
                style: .default) { [weak self] _ in
                self?.alert = nil
                self?.presentedButtonKind = nil
                self?.retryFromHoldFailure()
            })
        } else {
            if step == .tunnelFirst {
                // 旧顺序兜底：LocalDevVPN 飞行里能建连接。
                controller.addAction(UIAlertAction(
                    title: "改飞行里建连接",
                    style: .default) { [weak self] _ in
                    self?.alert = nil
                    self?.presentedButtonKind = nil
                    self?.lastProbeReport = ""
                    self?.oldOrderChosen = true
                    self?.setStep(.airplaneOn)
                })
            }
            if step == .tunnelUp, stoppedFailure != nil {
                controller.addAction(UIAlertAction(
                    title: "打开 Wi-Fi 再试",
                    style: .default) { [weak self] _ in
                    self?.alert = nil
                    self?.presentedButtonKind = nil
                    self?.stoppedFailure = nil
                    self?.enterAirplaneWiFi(reason: "飞行里建连接探不到，用户选择打开 Wi-Fi 再试")
                })
            }
            controller.addAction(UIAlertAction(
                title: "我已操作，重新检测",
                style: .default) { [weak self] _ in
                self?.alert = nil
                self?.presentedButtonKind = nil
                self?.recheck()
                self?.presentAlertIfNeeded()
            })
        }
        controller.addAction(UIAlertAction(
            title: "取消", style: .cancel) { [weak self] _ in
            self?.cancel()
        })
        alert = controller
        presentedButtonKind = buttonKind
        top.present(controller, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// 旧挂载点保留为空修饰器：弹窗改由引导器自己小窗呈现，
/// 三处 SwiftUI sheet 冲突（要滑后台才出来）就此消除。
struct LCCellularGuidePresenter: ViewModifier {
    func body(content: Content) -> some View { content }
}

extension View {
    func cellularGuideSheet() -> some View { modifier(LCCellularGuidePresenter()) }
}

/// V49：提示类弹窗小窗口（部署目标 iOS 15，detents 需
/// availability 包一层；低版本保持原 sheet）。
struct LCSmallWindowSheet: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.presentationDetents([.height(240)])
                .presentationDragIndicator(.visible)
        } else {
            content
        }
    }
}
extension View {
    func smallWindowSheet() -> some View { modifier(LCSmallWindowSheet()) }
}
