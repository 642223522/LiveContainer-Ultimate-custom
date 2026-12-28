// LCCellularRefreshCoordinator.swift — 缝合怪 V71
// 流量刷新照三合一里内嵌 Side 的蜂窝刷新：不手动开飞行，
// 也不用 Gnoix/SideStore 独立版那套。顺序（真机在三合一
// 内嵌 Side 上验通过的配方，2026-12-05）：
//   ① 蜂窝开着先联网预下载描述文件（调用方做）；
//   ② 自动跳快捷指令「关蜂窝」：设定蜂窝数据→关，
//      第二个动作打开 livecontainer://cellular-return
//      把缝合怪拉回前台；
//   ③ 回来趁蜂窝关着、回环隧道通时注入描述文件；
//   ④ 自动跳快捷指令「开蜂窝」：设定蜂窝数据→开，
//      第二个动作同样回跳；
//   ⑤ 回来报真实结果。注入成败都恢复蜂窝，绝不把
//      蜂窝留在关着。
// 旧指令第二个动作若还是 sidestore://，会跳去独立
// SideStore；本协调器也认回前台+蜂窝状态翻转继续，
// 但 ID 页文案明说改成 livecontainer://cellular-return。
// 状态落盘：跳快捷指令期间缝合怪被系统杀掉，回跳
// URL 进来时按落盘阶段续跑（awaitingOffReturn 续注入、
// awaitingOnReturn 只报已恢复），不丢在半路。

import Combine
import Foundation
import Network
import UIKit

@MainActor
final class LCCellularRefreshCoordinator: ObservableObject {
    static let shared = LCCellularRefreshCoordinator()

    static let returnURLString = "livecontainer://cellular-return"

    private static let enabledKey = "LCV71CellularRefresh.enabled"
    private static let turnOnNameKey = "LCV71CellularRefresh.turnOnName"
    private static let turnOffNameKey = "LCV71CellularRefresh.turnOffName"
    private static let phaseKey = "LCV71CellularRefresh.phase"
    private static let phaseAtKey = "LCV71CellularRefresh.phaseAt"

    /// 蜂窝网络刷新开关（照 Side 设置项，默认开）。
    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }
    /// 开启流量快捷指令名（用户现成指令默认「开蜂窝」）。
    @Published var turnOnName: String {
        didSet { UserDefaults.standard.set(turnOnName, forKey: Self.turnOnNameKey) }
    }
    /// 关闭流量快捷指令名（用户现成指令默认「关蜂窝」）。
    @Published var turnOffName: String {
        didSet { UserDefaults.standard.set(turnOffName, forKey: Self.turnOffNameKey) }
    }

    enum Phase: String {
        case awaitingOffReturn = "awaitingOffReturn"
        case awaitingOnReturn = "awaitingOnReturn"
    }

    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "LCV71.cellular.refresh")
    /// 回跳 URL 已到达（等回跳的轮询消费后清）。
    private var claimReceived = false
    /// 跳出去后 App 真的退过后台、又回前台了。
    private var resignedSinceLaunch = false
    private var returnedSinceLaunch = false
    /// 正在等某一腿回跳（回跳 URL 只认领、不另起续跑）。
    private var waiting = false

    private init() {
        let d = UserDefaults.standard
        enabled = d.object(forKey: Self.enabledKey) as? Bool ?? true
        turnOnName = d.string(forKey: Self.turnOnNameKey) ?? "开蜂窝"
        turnOffName = d.string(forKey: Self.turnOffNameKey) ?? "关蜂窝"
        monitor.start(queue: monitorQueue)
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resignedSinceLaunch = true }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.resignedSinceLaunch else { return }
                self.returnedSinceLaunch = true
            }
        }
    }

    // MARK: 网络状态

    /// 蜂窝数据现在开着吗：路径在用蜂窝接口才算开。
    /// 回环 VPN 在时路径可能走 utun，但蜂窝接口仍在
    /// availableInterfaces 里且数据开时路径 satisfied；
    /// 数据关后蜂窝接口消失/路径不再 satisfied。
    var cellularDataOn: Bool {
        let path = monitor.currentPath
        if path.usesInterfaceType(.cellular) { return true }
        // VPN 抢了默认路径时 usesInterfaceType 可能只报
        // .other；蜂窝接口还在且路径通，算数据开着。
        return path.status == .satisfied
            && path.availableInterfaces.contains { $0.type == .cellular }
            && !CellularNetworkChecker.isWiFiInterfaceActive()
            && !path.usesInterfaceType(.wifi)
    }

    /// 现在是不是纯流量（没 Wi-Fi、蜂窝开着）：走自动
    /// 开关蜂窝序列的前提。Wi-Fi 下直接刷不跳指令。
    var shouldUseCellularSequence: Bool {
        enabled
            && CellularNetworkChecker.shared.isNoWiFi
            && monitor.currentPath.usesInterfaceType(.cellular)
    }

    // MARK: 落盘阶段

    private func persistPhase(_ phase: Phase?) {
        let d = UserDefaults.standard
        if let phase {
            d.set(phase.rawValue, forKey: Self.phaseKey)
            d.set(Date(), forKey: Self.phaseAtKey)
        } else {
            d.removeObject(forKey: Self.phaseKey)
            d.removeObject(forKey: Self.phaseAtKey)
        }
    }

    /// 落盘的未完阶段（5 分钟内才认，过期清掉不续跑）。
    var pendingPhase: Phase? {
        let d = UserDefaults.standard
        guard let raw = d.string(forKey: Self.phaseKey),
              let phase = Phase(rawValue: raw),
              let at = d.object(forKey: Self.phaseAtKey) as? Date,
              Date().timeIntervalSince(at) < 300 else {
            if d.string(forKey: Self.phaseKey) != nil { persistPhase(nil) }
            return nil
        }
        return phase
    }

    func clearPendingPhase() { persistPhase(nil) }

    // MARK: 回跳认领

    /// livecontainer://cellular-return（首选）；裸
    /// sidestore:// 只在有未完阶段时认领（旧指令回跳
    /// 若真路由到缝合怪），其余一律不碰。
    func handleIncomingURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""
        let isReturn = (scheme.hasPrefix("livecontainer")
                            && host == "cellular-return")
            || (scheme == "sidestore" && host.isEmpty
                && (url.path.isEmpty || url.path == "/")
                && pendingPhase != nil)
        guard isReturn else { return false }
        claimReceived = true
        returnedSinceLaunch = true
        LCV22LogWrite("流量刷新：收到回跳 \(scheme)://\(host)，继续原任务",
                      category: .signing)
        if !waiting, let phase = pendingPhase {
            // 跳指令期间进程被杀、回跳冷启动：按落盘阶段续跑。
            Task { @MainActor in
                await LCHostSignManager.shared
                    .resumeCellularRefresh(after: phase)
            }
        }
        return true
    }

    // MARK: 跳快捷指令并等回跳

    /// 跳「关蜂窝」并等回来。返回 true = 蜂窝已关、
    /// 缝合怪已回前台，可以注入。
    func turnCellularOff() async -> Bool {
        await toggle(name: turnOffName, phase: .awaitingOffReturn,
                     expectOn: false, timeout: 120)
    }

    /// 跳「开蜂窝」并等回来。返回 true = 蜂窝已恢复。
    func turnCellularOn() async -> Bool {
        await toggle(name: turnOnName, phase: .awaitingOnReturn,
                     expectOn: true, timeout: 90)
    }

    private func toggle(name: String, phase: Phase,
                        expectOn: Bool, timeout: TimeInterval) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            LCV22LogWrite("流量刷新：快捷指令名为空，没法跳",
                          category: .signing, level: .warning)
            return false
        }
        persistPhase(phase)
        claimReceived = false
        resignedSinceLaunch = false
        returnedSinceLaunch = false
        waiting = true
        defer { waiting = false }

        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: Self.returnURLString),
        ]
        guard let url = components.url else { return false }
        LCV22LogWrite("流量刷新：自动跳快捷指令「\(trimmed)」"
                      + "（等回跳 \(Self.returnURLString)）",
                      category: .signing)
        let opened = await UIApplication.shared.open(url)
        if !opened {
            LCV22LogWrite("流量刷新：快捷指令「\(trimmed)」没打开（指令不存在或名字对不上）",
                          category: .signing, level: .warning)
        }

        // 等回跳：认回跳 URL，或退过后台又回前台；且
        // 蜂窝状态真翻到期望值。状态先翻、回跳后到也行。
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let stateMatches = cellularDataOn == expectOn
            // 回跳 URL 到达即证明指令两个动作都跑完了
            // （设定蜂窝数据→打开回跳地址），不依赖状态
            // 探测（VPN 在时路径接口类型会骗人）；只是
            // 手动切回前台的，必须状态真翻了才认。
            let cameBack = claimReceived
                || (returnedSinceLaunch && stateMatches)
            if cameBack {
                // 照 Side 基础等待 1 秒让路由稳下来再动手。
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                LCV22LogWrite("流量刷新：「\(trimmed)」已回跳，蜂窝\(expectOn ? "已开" : "已关")",
                              category: .signing)
                return true
            }
            if Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        // 超时但状态已翻且人在前台：回跳认领丢了也继续，
        // 不把流程卡死（注入/恢复照走）。
        if cellularDataOn == expectOn,
           UIApplication.shared.applicationState == .active {
            LCV22LogWrite("流量刷新：「\(trimmed)」等回跳超时但蜂窝已\(expectOn ? "开" : "关")且已在前台，继续",
                          category: .signing, level: .warning)
            return true
        }
        LCV22LogWrite("流量刷新：「\(trimmed)」等回跳超时，蜂窝仍\(cellularDataOn ? "开着" : "关着")",
                      category: .signing, level: .warning)
        return false
    }
}
