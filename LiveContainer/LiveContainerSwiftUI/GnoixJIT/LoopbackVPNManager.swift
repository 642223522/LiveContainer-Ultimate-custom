// 缝合怪 V30 — Gnoix JIT 块移植
// 来源：Gnoix (oilycn) Gnoix/AutoSign/Services/LoopbackVPNManager.swift，commit 1568aed (v1.3.40)，AGPL-3.0。
// 裁剪：只留通道探针（直连候选/10.7.0.1 可达/utun 信息/端口探测）；删盾牌状态、路径监听、init 自动探测——只在用户点连接时被调用。
// 修改处以「缝合怪 V30 修改」标注；原始注释保留。许可见仓库 LICENSE 与 THIRD_PARTY_NOTICES.md。

import Foundation
import Darwin

/// 本地通道探针（缝合怪 V30 裁剪版：无状态、无自动探测）
public final class LoopbackVPNManager {
    public static let shared = LoopbackVPNManager()
    private init() {}

    /// 检查当前设备是否挂载了活跃的 utun* 虚拟网络接口
    public func isUtunInterfaceActive() -> Bool {
        return getActiveUtunInfo().active
    }

    /// 按优先级探测首个可达的免 VPN 本机直连接口（IPv4-mapped IPv6 ::ffff:<en0/bridge100>:62078）
    public func directLockdownCandidate(timeoutSeconds: Double = 0.2) -> (interfaceName: String, ip: String, mappedHost: String)? {
        for entry in NetworkInterface.directLockdownCandidates() {
            let mapped = "::ffff:\(entry.address)"
            if LoopbackVPNManager.isHostPortReachable(host: mapped, ports: [62078], timeoutSeconds: timeoutSeconds) {
                return (entry.name, entry.address, mapped)
            }
        }
        return nil
    }

    /// 当前是否存在可用的免 VPN 本机直连通道
    public var hasDirectLockdownChannel: Bool {
        directLockdownCandidate() != nil
    }

    /// 仅判断 10.7.0.1 回环端口是否真实可达（不含免 VPN 直连）
    public var has10_7LoopbackOnly: Bool {
        LoopbackVPNManager.isHostPortReachable(host: "10.7.0.1", ports: [62078, 49152], timeoutSeconds: 0.25)
    }

    /// 当前是否存在已实测可达的本机通道（与左上角标志完全同源，避免任何假阳性）
    public var is10_7_LoopbackActive: Bool {
        directLockdownCandidate(timeoutSeconds: 0.2) != nil || has10_7LoopbackOnly
    }

    /// 安装通道评估结果：区分免 VPN 直连 / 10.7.0.1 回环，并按当前配对文件具备的协议判断是否真的可用。
    public struct InstallChannelAssessment {
        public let ready: Bool
        /// 命中的具体通道（用于状态展示）
        public let label: String
        /// 未就绪时给用户的明确兜底指引
        public let message: String
    }

    /// 按配对凭证能力评估安装通道，避免「仅 RemotePairing 凭证却在 Wi‑Fi 直连 62078 上显示就绪」这类假阳性：
    /// - Lockdown 凭证：可走免 VPN 直连 62078（Wi‑Fi/热点）或 10.7.0.1 回环 62078；
    /// - RemotePairing 凭证：可走 10.7.0.1 回环 RSD（49152/动态端口）或局域网已发现的 RSD 端口；
    /// - 双协议凭证：任一协议通道可用即视为就绪，互相兜底。
    private static func firstReachablePort(host: String, ports: [Int], timeoutSeconds: Double = 0.25) -> Int? {
        for port in ports {
            if isHostPortReachable(host: host, ports: [port], timeoutSeconds: timeoutSeconds) {
                return port
            }
        }
        return nil
    }

    /// 毫秒级非阻塞探测关键回环端口是否畅通（同时支持 IPv4 与 ::ffff:<ip> IPv6 映射地址）
    public static func isHostPortReachable(host: String = "10.7.0.1", ports: [Int] = [49152, 62078], timeoutSeconds: Double = 0.25) -> Bool {
        for port in ports {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM

            var servinfo: UnsafeMutablePointer<addrinfo>?
            let portStr = String(port)
            let status = getaddrinfo(host, portStr, &hints, &servinfo)
            guard status == 0, let info = servinfo else { continue }
            defer { freeaddrinfo(servinfo) }

            let sock = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            guard sock >= 0 else { continue }
            defer { Darwin.close(sock) }

            // 设置非阻塞
            let flags = fcntl(sock, F_GETFL, 0)
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

            let res = connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen)
            if res == 0 {
                return true
            }

            if errno == EINPROGRESS {
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                let timeoutMs = Int32(timeoutSeconds * 1000)
                let pollRes = poll(&pfd, 1, timeoutMs)
                if pollRes > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                    var err: Int32 = 0
                    var errLen = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(sock, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 {
                        if err == 0 {
                            return true
                        }
                    }
                }
            }
        }
        return false
    }

    /// 获取当前活跃的 utun 虚拟网卡信息 (微秒级纯内存 getifaddrs 检测，彻底杜绝未开启 VPN 时的 Socket poll 超时卡顿)
    /// 兼容 WireGuard(10.7.*)、小火箭、Loon、Stash 等各类虚拟网卡
    public func getActiveUtunInfo() -> (active: Bool, interfaceName: String?, ipAddress: String?) {
        guard let entry = NetworkInterface.activeUtunIPv4() else { return (false, nil, nil) }
        return (true, entry.name, entry.address)
    }

}
