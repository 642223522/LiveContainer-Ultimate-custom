// 缝合怪 V30 — Gnoix JIT 块移植
// 来源：Gnoix (oilycn) Gnoix/AutoSign/Services/CellularNetworkChecker.swift，commit 1568aed (v1.3.40)，AGPL-3.0。
// 裁剪：只留 isNoWiFi 判定（en0 真实 IP + NWPath wifi），删断网卡点等待/状态发布。
// 修改处以「缝合怪 V30 修改」标注；原始注释保留。许可见仓库 LICENSE 与 THIRD_PARTY_NOTICES.md。

import Foundation
import Network

/// 网络接口状态（缝合怪 V30 裁剪版）
public final class CellularNetworkChecker {
    public static let shared = CellularNetworkChecker()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "cn.oily.Gnoix.network.monitor")

    
    /// 是否处于免 Wi-Fi (未连接 Wi-Fi) 状态 (0 延迟即时感知，结合底层物理网卡 en0 真实局域网 IPv4 状态)
    public var isNoWiFi: Bool {
        // 1. 优先检查物理 Wi-Fi 网卡 en0 是否已分配真实局域网 IPv4 地址 (如 192.168.x.x / 10.x.x.x / 172.x.x.x)。
        // 当用户同时开启 LocalDevVPN / 小火箭 / Clash 等 TUN 虚拟网卡时，NWPathMonitor.currentPath 会变成 .other
        // (usesInterfaceType(.wifi) == false)，若不先看 en0 真实 IP 会把「Wi-Fi + VPN」误判为纯蜂窝网络！
        if Self.isWiFiInterfaceActive() {
            return false
        }

        // 2. 兼容纯 IPv6 无线局域网：若系统路径明确报告正使用 .wifi 接口，同样视为已连 Wi-Fi
        let current = monitor.currentPath
        if current.usesInterfaceType(.wifi) {
            return false
        }

        return true
    }
    
    /// 检查 iOS 物理 Wi-Fi 网卡 en0 是否处于活跃且已分配有效局域网 IPv4 地址
    /// 注意：不能把 AF_INET6 的 fe80:: 链路本地地址算作已连入局域网（iOS 仅打开 Wi-Fi 开关未连路由器时 en0 也会有 fe80::）
    public static func isWiFiInterfaceActive() -> Bool {
        NetworkInterface.isWiFiActive()
    }

    private init() {
        monitor.start(queue: queue)
    }
}
