// 缝合怪 V30 — Gnoix JIT 块移植
// 来源：Gnoix (oilycn) Gnoix/AutoSign/Services/SideRemoteInstallerService.swift，commit 1568aed (v1.3.40)，AGPL-3.0。
// 行段抽取：隧道+DDI+ensureConnected(135-1340)、子服务自愈(2019-2065)、enableJIT+TXM 常驻调试器(3009-4232)、端口发现+双心跳+脚本运行时(4234-4909)。安装/AFC/misagent/描述文件段未搬。
// 修改处以「缝合怪 V30 修改」标注；原始注释保留。许可见仓库 LICENSE 与 THIRD_PARTY_NOTICES.md。

import Foundation
import Darwin
import JavaScriptCore
import UIKit // 缝合怪 V30 修改：原文件靠宿主导出，显式 import

/// 基于 iOS 17+ 原生 RemotePairing CDTunnel + RSD 协议栈的端内直装引擎
public final class SideRemoteInstallerService {
    public static let shared = SideRemoteInstallerService()
    
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    /// CoreDeviceProxy 隧道期间必须持续回答 lockdownd 的 Marco/Polo，否则系统会挂断隧道。
    private var heartbeat: LockdownHeartbeat?
    /// RemotePairing RSD 调试通道期间保持轻量 Marco/Polo 心跳，防止长时调试（如模拟器 JIT）被 remoted/lockdownd 挂断。
    private var rsdDebugHeartbeat: RSDDebugHeartbeatKeepAlive?
    private let connectionLock = NSRecursiveLock()
    private let staleCheckQueue = DispatchQueue(label: "cn.oily.Gnoix.tunnel.staleCheck", qos: .utility)
    private var lastConnectFailTime: Date?
    private var lastConnectFailError: Error?
    private var lastConnectedPairingUDID: String?
    private var connectedDeviceIP: String?
    /// 记录宿主进入后台的时间：从后台返回并超过 5 秒时主动丢弃可能僵死的 RSD 持久隧道，避免下次连接卡 8 秒超时。
    private var appBackgroundedAt: Date?
    /// 正在执行的安装操作数。安装期间网络切换 / 心跳退出只能标记失效，
    /// 不能在后台释放仍被 AFC、installation_proxy 或 RSD 使用的原生句柄。
    private var activeInstallOperations: Int = 0
    
    public static let rsdPort: UInt16 = 49152
    public static let lockdownPort: UInt16 = 62078
    
    private init() {
        RemotePairingPortDiscoverer.shared.start()
        
        // 监听应用切回前台与活跃状态：主动清理旧隧道 FFI 缓存，杜绝「先开 Gnoix 后开 VPN」导致的旧 Socket 54 ConnectionReset 错误
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppForegroundOrNetworkChange),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppForegroundOrNetworkChange),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        
        _ = SideFFI.logInit?({ _, msg in
            guard let msg = msg else { return }
            let log = String(cString: msg)
            let trimmed = log.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty ||
               trimmed.hasPrefix("DEBUG") ||
               trimmed.hasPrefix("TRACE") ||
               trimmed.contains("idevice::") ||
               trimmed.contains("hyper_util") ||
               trimmed.contains("jktcp::adapter") ||
               trimmed.contains("recv_rppairing") ||
               trimmed.contains("Read dictionary") ||
               trimmed.contains("DeviceCertificate") ||
               trimmed.contains("attemptPairVerify") ||
               trimmed.contains("Freeing provider") ||
               trimmed.contains("tunnel dial: opening") {
                return
            }
            // 仅输出关键提示与异常
            if trimmed.contains("ERROR") || trimmed.contains("failed") || trimmed.contains("panic") {
                NSLog("[SideRust] ⚠️ %s", msg)
            }
        }, nil)
    }
    
    public var isConnected: Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return adapter != nil && handshake != nil
    }

    /// 蜂窝引导持有连接存活判定（SideInstaller 蜂窝口径）：
    /// 只看已建立连接的状态/心跳，绝不新建探测连接——蜂窝下
    /// iOS 不接受回环 VPN 新连接，新探必然探不到，会把还
    /// 活着的持有连接误判死亡（V47 引导必卡根因）。
    /// - CoreDeviceProxy 路由有 lockdownd 心跳：心跳活着 =
    ///   已建立连接还活着，心跳断开时 onUnexpectedExit 会
    ///   自动清理隧道；
    /// - RemotePairing 路由无心跳信号：句柄在即持有，死了
    ///   在使用时报错走重连，不靠新探测预判。
    public var hasHeldConnection: Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard adapter != nil, handshake != nil else { return false }
        if let heartbeat {
            return heartbeat.isAlive
        }
        return true
    }
    
    public func disconnect() {
        connectionLock.lock()
        self.lastConnectFailTime = nil
        self.lastConnectFailError = nil
        let oldHandshake = self.handshake
        let oldAdapter = self.adapter
        let oldRsdHeartbeat = self.rsdDebugHeartbeat
        self.handshake = nil
        self.adapter = nil
        self.rsdDebugHeartbeat = nil
        self.connectedDeviceIP = nil

        // 若存在活跃的常驻 TXM 调试会话，保留旧隧道句柄与心跳直到最后一个 TXM 会话结束再释放，
        // 避免无关的 AFC/安装重连把正在运行的游戏/模拟器 JIT 调试通道连带踢断。
        let keepAliveForTXM = retainTunnelIfTXMActive(
            adapter: oldAdapter,
            handshake: oldHandshake,
            rsdHeartbeat: oldRsdHeartbeat
        )
        let oldLockdownHeartbeat: LockdownHeartbeat?
        if !keepAliveForTXM {
            oldLockdownHeartbeat = self.heartbeat
            self.heartbeat = nil
        } else {
            oldLockdownHeartbeat = nil
        }
        connectionLock.unlock()

        if !keepAliveForTXM {
            oldLockdownHeartbeat?.stop()
            oldRsdHeartbeat?.stop()
            if let oldHandshake {
                SideFFI.rsdHandshakeFree(oldHandshake)
            }
            if let oldAdapter {
                SideFFI.adapterFree(oldAdapter)
            }
        } else if oldAdapter == nil || oldHandshake == nil {
            oldRsdHeartbeat?.stop()
        }
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        disconnect()
    }

    private func beginInstallOperation() {
        connectionLock.lock()
        activeInstallOperations += 1
        connectionLock.unlock()
    }

    private func endInstallOperation() {
        connectionLock.lock()
        activeInstallOperations = max(0, activeInstallOperations - 1)
        connectionLock.unlock()
    }

    private var hasActiveInstallOperation: Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        return activeInstallOperations > 0
    }

    /// 与 beginInstallOperation 共用 connectionLock 原子判定，避免“刚检查完空闲、安装随即开始”的竞态。
    @discardableResult
    private func disconnectIfNoActiveInstall() -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        guard activeInstallOperations == 0 else { return false }
        disconnect()
        return true
    }
    
    @objc @MainActor private func handleAppDidEnterBackground() {
        connectionLock.lock()
        self.appBackgroundedAt = Date()
        connectionLock.unlock()
    }

    @objc @MainActor private func handleAppForegroundOrNetworkChange() {
        // 清除失败冷却计时，并在后台校验当前持久隧道是否依然健康；
        // 健康隧道保持持久保活，已被飞行模式/切网打断的死隧道则自动清理，避免必须重启 App。
        connectionLock.lock()
        self.lastConnectFailTime = nil
        self.lastConnectFailError = nil
        let bgAt = self.appBackgroundedAt
        self.appBackgroundedAt = nil
        let hadTunnel = (self.adapter != nil || self.handshake != nil)
        self.connectionLock.unlock()
        // Android/iPadOS 18 RSD 常见：应用在后台停留后 RSD 持久隧道表面存活、实际 adapter 已关闭，
        // 下次 afc_client_connect_rsd 会阻塞约 8 秒才报超时。超过 5 秒的后台返回后主动重建，换取后续秒级连接。
        if let bgAt = bgAt, hadTunnel, Date().timeIntervalSince(bgAt) > 5.0 {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isBusy = false // 缝合怪 V30 修改：无 AutoSignManager 安装流程，恒不忙
                if !isBusy, !self.hasActiveInstallOperation {
                    NSLog("[SideRemoteInstaller] 🔄 应用从后台返回，主动重建可能僵死的 RSD 持久隧道")
                    _ = self.disconnectIfNoActiveInstall()
                }
            }
        }
        invalidateIfStaleAfterNetworkChange()
    }

    /// 检查当前连接目标 IP 与心跳是否仍有效（不可在持锁状态下长时间阻塞调用）
    private func isTunnelEndpointStale(ip: String?, heartbeat: LockdownHeartbeat?, timeoutSeconds: Double) -> Bool {
        if let heartbeat {
            // 心跳是已建立连接在回答 Marco/Polo：活着就认隧道
            // 活着，不再新建探测连接复核——蜂窝下新连接必探不
            // 到，探了会误杀飞行时建立、关飞行保住的持有连接，
            // ensureConnected 复用与切前台清理都会中招（V47
            // 蜂窝引导根因，SideInstaller 口径只确认已建立连接）。
            return !heartbeat.isAlive
        }
        guard let ip, !ip.isEmpty else {
            return false
        }
        if CellularNetworkChecker.shared.isNoWiFi {
            // RemotePairing 路由无心跳信号；无 Wi-Fi（蜂窝/
            // 飞行）时新建探测连接不可信（蜂窝不接受回环新
            // 连接），信任已建立句柄，死了在使用时报错重连。
            // Wi-Fi 下保持原探测，照常清僵死隧道。
            return false
        }
        if ip.hasPrefix("::ffff:") {
            let v4 = String(ip.dropFirst("::ffff:".count))
            let activeV4s = Set(NetworkInterface.directLockdownCandidates().map(\.address))
            if !activeV4s.contains(v4) {
                return true
            }
        }
        return !LoopbackVPNManager.isHostPortReachable(host: ip, ports: [Int(Self.lockdownPort), Int(Self.rsdPort)], timeoutSeconds: timeoutSeconds)
    }

    /// 网络变化或切回前台时异步清理已失效的旧隧道/心跳（不打断正在进行中的签名/断网卡点流程，也不误断开健康隧道）
    public func invalidateIfStaleAfterNetworkChange() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let isBusy = false // 缝合怪 V30 修改：无 AutoSignManager 安装流程，恒不忙
            self.staleCheckQueue.async { [weak self] in
                guard let self else { return }
                self.connectionLock.lock()
                self.lastConnectFailTime = nil
                self.lastConnectFailError = nil
                let hasTunnel = (self.adapter != nil || self.handshake != nil || self.heartbeat != nil)
                let currentIP = self.connectedDeviceIP
                let currentHeartbeat = self.heartbeat
                self.connectionLock.unlock()

                // 安装期间不重启 Bonjour 浏览器，也不释放任何正在使用的资源。
                guard !isBusy, !self.hasActiveInstallOperation else { return }
                RemotePairingPortDiscoverer.shared.invalidateAndRefresh()
                guard hasTunnel else { return }

                if self.isTunnelEndpointStale(ip: currentIP, heartbeat: currentHeartbeat, timeoutSeconds: 0.2) {
                    NSLog("[SideRemoteInstaller] 🔄 检测到网络变更后旧隧道/心跳已失效 (%@)，自动清理待重建", currentIP ?? "未知")
                    _ = self.disconnectIfNoActiveInstall()
                }
            }
        }
    }
    
    // MARK: - 错误类型包装
    public struct FFIError: LocalizedError, CustomStringConvertible {
        public let code: Int32
        public let subCode: Int32
        public let message: String
        
        public var isPairVerifyExpiredOrMismatched: Bool {
            let lower = message.lowercased()
            return lower.contains("early eof") ||
                   lower.contains("unexpectedeof") ||
                   lower.contains("pair-verify") ||
                   lower.contains("pair_verify")
        }
        
        /// 设备端已不存在该 HostID 的信任记录。Windows 上最常见的是重新插回数据线时旧版 GnoixPair
        /// 未把新记录写入本机 usbmuxd；重试其它端口必然同样失败。
        public var isInvalidHostID: Bool {
            let lower = message.lowercased()
            return lower.contains("invalidhostid") || lower.contains("invalid host id")
        }
        
        public var isConnectionResetOrVPNInterference: Bool {
            let lower = message.lowercased()
            return lower.contains("connection reset by peer") ||
                   lower.contains("connectionreset") ||
                   lower.contains("code: 54") ||
                   lower.contains("code 54") ||
                   lower.contains("os { code: 54")
        }
        
        public var isConnectionRefused: Bool {
            let lower = message.lowercased()
            return lower.contains("connection refused") ||
                   lower.contains("connectionrefused") ||
                   lower.contains("code: 61") ||
                   lower.contains("code 61") ||
                   lower.contains("os { code: 61")
        }
        
        public var isTimeoutOrUnreachable: Bool {
            let lower = message.lowercased()
            return lower.contains("operation timed out") ||
                   lower.contains("timedout") ||
                   lower.contains("timed out") ||
                   lower.contains("no route to host") ||
                   lower.contains("code: 60") ||
                   lower.contains("code: 65")
        }
        
        public var isBundleIDConflictOrInvalid: Bool {
            let lower = message.lowercased()
            return lower.contains("0xe8008018") ||
                   lower.contains("0xe8008020") ||
                   lower.contains("0xe8008022") ||
                   lower.contains("applicationalreadyinstalled") ||
                   lower.contains("bundleidentifierconflict") ||
                   lower.contains("duplicateidentifier") ||
                   lower.contains("mismatchedapplicationidentifierentitlement")
        }
        
        public var isProvisioningProfileOrEntitlementsError: Bool {
            let lower = message.lowercased()
            return lower.contains("0xe8008015") ||
                   lower.contains("0xe8008016") ||
                   lower.contains("applicationverificationfailed") ||
                   lower.contains("validentitlements") ||
                   lower.contains("provisioning profile")
        }
        
        public var isInvalidService: Bool {
            let lower = message.lowercased()
            return lower.contains("invalidservice") || lower.contains("invalid service")
        }
        
        public var errorDescription: String? {
            if isInvalidHostID {
                return "设备已不再信任当前配对凭证 (InvalidHostID)。这不是 VPN 或 Wi-Fi 故障。\n\n如果在 Windows 上重新插回数据线后出现，通常是旧版 GnoixPair 未把新配对记录写入本机 usbmuxd，电脑重新连接时又套用了旧记录并替换了新的 HostID。请重新创建配对并导出 .mobiledevicepairing，再回到缝合怪设置里重新导入配对文件。\n\n如果并未重新连接电脑，也可能是超过 30 天未使用、重置位置与隐私、解除信任或抹除设备导致。"
            }
            if isConnectionResetOrVPNInterference {
                return "本地连接被重置 (Connection reset by peer)。\n\n排查建议：\n1. 确认已连接 Wi-Fi 或开启个人热点（免 VPN 直连），纯蜂窝时开启 10.7.0.1 回环 VPN（LocalDevVPN / WireGuard），且未同时开启会抢占 VPN 位的代理软件；\n2. 确认设备配对文件有效（系统大版本升级或抹除后需重新生成）。"
            }
            if isPairVerifyExpiredOrMismatched {
                return "设备配对凭证校验未通过 (early eof)。\n\n可能原因：系统大版本升级或抹除后旧配对失效，或导入的配对文件非当前设备生成。请到缝合怪设置里重新导入配对文件。"
            }
            if isConnectionRefused {
                return "本地安装服务连接被拒绝 (Connection refused)。\n\n请保持屏幕解锁，确认已连接 Wi-Fi/热点（免 VPN 直连）或开启 10.7.0.1 回环 VPN 后重试。"
            }
            if isTimeoutOrUnreachable {
                return "连接本地安装服务超时或不可达。\n\n请确认已连接 Wi-Fi/热点（免 VPN 直连）或开启 10.7.0.1 回环 VPN，或检查当前 Wi-Fi 局域网未开启 AP 隔离。"
            }
            if isBundleIDConflictOrInvalid {
                return "Bundle ID 冲突或无效。\n\n若桌面已存在同 Bundle ID 但不同签名的旧版应用，请先在桌面卸载该应用后重试。"
            }
            if isProvisioningProfileOrEntitlementsError {
                return "应用签名或描述文件校验未通过 (0xe8008015 / 0xe8008016)。\n\n原始错误：\(message) (code=\(code), sub=\(subCode))\n\n请检查当前设备 UDID 是否匹配，或该应用是否包含免费个人证书不支持的权限。"
            }
            if isInvalidService {
                return "当前 iOS 系统不支持该远程隧道子服务 (InvalidService)，系统将自动尝试兼容通道。"
            }
            return "系统安装通信异常 (状态码: \(code), 子码: \(subCode))：\(message)。\n\n建议检查本机直连 / 10.7.0.1 回环 VPN 状态或重新导入设备配对文件。"
        }
        public var description: String { errorDescription ?? "" }
    }
    
    private func ffiError(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ fallback: String) -> FFIError? {
        guard let err = err else { return nil }
        let rawAddr = UInt(bitPattern: err)
        // 在 64 位 iOS 上，合法堆对象内存地址位于 0x100000000 以上 (4GB 以上)
        // 任何小于 0x100000000 或者等于 0xffffffff / 0xffffffffffffffff 都是非法的标量错误码，绝不能当指针解引用
        if rawAddr < 0x100000000 || rawAddr == UInt(bitPattern: -1) || (rawAddr & 0xffffffff) == 0xffffffff {
            let intCode = Int32(truncatingIfNeeded: rawAddr)
            if intCode == 0 { return nil }
            return FFIError(code: intCode, subCode: 0, message: "\(fallback) (状态码: \(intCode))")
        }
        let code = err.pointee.code
        let sub = err.pointee.sub_code
        let msg = err.pointee.message.flatMap { String(validatingUTF8: $0) } ?? fallback
        SideFFI.ideviceErrorFree?(err)
        return FFIError(code: code, subCode: sub, message: msg.isEmpty ? fallback : msg)
    }
    
    private func check(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ fallback: String) throws {
        if let error = ffiError(err, fallback) { throw error }
    }
    
    private func fail(_ message: String) -> FFIError {
        return FFIError(code: -1, subCode: 0, message: message)
    }

    private func isInvalidHostIDError(_ error: Error) -> Bool {
        if let ffi = error as? FFIError { return ffi.isInvalidHostID }
        return error.localizedDescription.lowercased().contains("invalidhostid")
    }

    private func flagPairingCredentialRejected() {
        // 缝合怪 V30 修改：无 AutoSignManager，只记日志，错误文案已提示重新导入配对
        NSLog("[SideRemoteInstaller] ⚠️ 设备已拒绝当前配对凭证，请重新导入配对文件")
        LCV22LogWrite("设备已拒绝当前配对凭证，请重新导入配对文件", category: .pairing, level: .error)
    }
    
    // MARK: - 网络接口探测
    private func getTunnelHostCandidates() -> [String] {
        NetworkInterface.lanIPv4Entries().map(\.address)
    }
    
    // MARK: - 建立 iOS 17+ RemotePairing CDTunnel 隧道
    private func connectRemotePairing(deviceIP: String, pairingFilePath: String, hostname: String, port: UInt16 = SideRemoteInstallerService.rsdPort, extraHosts: [String] = []) throws {
        var pf: OpaquePointer?
        try pairingFilePath.withCString { p in
            try check(SideFFI.rpPairingFileRead(p, &pf), "无法读取 RemotePairing 凭证: \(pairingFilePath)")
        }
        guard let pairingFile = pf else { throw fail("配对文件指针为空") }
        defer { SideFFI.rpPairingFileFree?(pairingFile) }
        
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard deviceIP.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            throw fail("非法的设备 IP 地址: \(deviceIP)")
        }
        
        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        var failureKind = TunnelFailureNone
        
        // 将候选本机 IP 列表 (10.7.0.1, Wi-Fi IP, 127.0.0.1 等) 传给 extra_hosts，确保 createListener 第二阶段 CDTunnel 端口在任何虚拟网卡/局域网路由下均能连通
        let cHostDuplicates: [UnsafeMutablePointer<CChar>?] = extraHosts.map { strdup($0) }
        defer {
            for ptr in cHostDuplicates {
                if let ptr { free(ptr) }
            }
        }
        let constHostPointers: [UnsafePointer<CChar>?] = cHostDuplicates.map { $0.map { UnsafePointer($0) } }
        
        let err: UnsafeMutablePointer<IdeviceFfiError>?
        if let multihostFn = SideFFI.tunnelCreateRppairingMultihost {
            err = withUnsafePointer(to: &addr) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    hostname.withCString { host in
                        constHostPointers.withUnsafeBufferPointer { extraBuf in
                            multihostFn(
                                sa, socklen_t(MemoryLayout<sockaddr_in>.stride),
                                host, pairingFile, nil, nil,
                                extraBuf.baseAddress, UInt(extraBuf.count), &failureKind,
                                &newAdapter, &newHandshake
                            )
                        }
                    }
                }
            }
        } else if let rppairingFn = SideFFI.tunnelCreateRppairing {
            err = withUnsafePointer(to: &addr) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    hostname.withCString { host in
                        rppairingFn(
                            sa, socklen_t(MemoryLayout<sockaddr_in>.stride),
                            host, pairingFile, nil, nil,
                            &newAdapter, &newHandshake
                        )
                    }
                }
            }
        } else {
            throw fail("底层 RemotePairing 隧道引擎未就绪")
        }
        
        if let raw = ffiError(err, "tunnel_create_rppairing 握手失败") {
            NSLog("[SideRemoteInstaller] CDTunnel 握手失败 (failureKind=%u): %@", failureKind.rawValue, raw.description)
            throw raw
        }
        
        guard newAdapter != nil, newHandshake != nil else {
            throw fail("创建隧道未返回有效句柄")
        }
        
        disconnect()
        self.adapter = newAdapter
        self.handshake = newHandshake
        self.connectedDeviceIP = deviceIP
        NSLog("[SideRemoteInstaller] 🎉 iOS 17+ RemotePairing CDTunnel 隧道已成功建立 (%@:%d)！", deviceIP, port)
        LCV22LogWrite("RemotePairing 隧道已建立", category: .jit)
    }
    
    // MARK: - 本地回环/虚拟网卡动态高端口 (49152..65535) 极速并发自愈探测器
    /// 当 Bonjour 广播被 VPN 虚拟网卡或路由器 AP 隔离阻断时，直接在本机回环/LocalDevVPN 地址上毫秒级扫描开放的 RPPairing 端口
    private func scanLocalDynamicRemotePairingPorts(on host: String, excluding: Set<UInt16>, maxResults: Int = 4) -> [UInt16] {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            return []
        }
        
        var foundPorts: [UInt16] = []
        let batchSize = 96
        let startPort = 49152
        let endPort = 65535
        var current = startPort
        
        while current <= endPort && foundPorts.count < maxResults {
            let batchEnd = min(current + batchSize - 1, endPort)
            var sockets: [(fd: Int32, port: UInt16)] = []
            sockets.reserveCapacity(batchSize)
            
            for p in current...batchEnd {
                let port = UInt16(p)
                if port == Self.lockdownPort || excluding.contains(port) { continue }
                
                let sock = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
                guard sock >= 0 else { continue }
                
                var noSigPipe: Int32 = 1
                _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                
                let flags = fcntl(sock, F_GETFL, 0)
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                
                var targetAddr = addr
                targetAddr.sin_port = port.bigEndian
                
                let res = withUnsafePointer(to: &targetAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                
                if res == 0 {
                    foundPorts.append(port)
                    Darwin.close(sock)
                } else if errno == EINPROGRESS {
                    sockets.append((sock, port))
                } else {
                    Darwin.close(sock)
                }
            }
            
            if !sockets.isEmpty {
                var pfds: [pollfd] = sockets.map { pollfd(fd: $0.fd, events: Int16(POLLOUT), revents: 0) }
                // 本地 10.7.0.1 / 局域网本机回环延迟 < 1ms，5ms 足以完成内核 SYN-ACK 判定
                let pollRes = Darwin.poll(&pfds, nfds_t(pfds.count), 5)
                if pollRes > 0 {
                    for i in 0..<pfds.count {
                        let rev = pfds[i].revents
                        if (rev & Int16(POLLOUT)) != 0 && (rev & Int16(POLLERR | POLLHUP)) == 0 {
                            var err: Int32 = 0
                            var errLen = socklen_t(MemoryLayout<Int32>.size)
                            if getsockopt(sockets[i].fd, SOL_SOCKET, SO_ERROR, &err, &errLen) == 0 && err == 0 {
                                foundPorts.append(sockets[i].port)
                            }
                        }
                    }
                }
                for item in sockets {
                    Darwin.close(item.fd)
                }
            }
            
            current = batchEnd + 1
        }
        
        if !foundPorts.isEmpty {
            NSLog("[SideRemoteInstaller] ⚡️ 本地高端口自愈扫描在 %@ 上发现开放端口: %@", host, foundPorts.map { String($0) }.joined(separator: ", "))
        }
        return foundPorts
    }
    
    // MARK: - 建立 CoreDeviceProxy (Lockdown 双向证书隧道)
    /// 支持 IPv4 与 IPv4-mapped IPv6（::ffff:<en0/bridge100>）构造 IDevice TCP Provider。
    /// 注意：ideviceTcpProviderNew 返回 nil（成功）时接管 pairingFile 所有权，调用方不得再次 free。
    private func makeTcpProvider(
        deviceIP: String,
        pairingFile: OpaquePointer,
        label: String
    ) throws -> (provider: OpaquePointer?, error: UnsafeMutablePointer<IdeviceFfiError>?) {
        var provider: OpaquePointer?
        if deviceIP.contains(":") {
            var addr6 = sockaddr_in6()
            addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr6.sin6_family = sa_family_t(AF_INET6)
            addr6.sin6_port = 0
            guard deviceIP.withCString({ inet_pton(AF_INET6, $0, &addr6.sin6_addr) }) == 1 else {
                throw fail("非法的设备 IPv6 地址: \(deviceIP)")
            }
            let err = withUnsafePointer(to: &addr6) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    label.withCString { lbl in
                        SideFFI.ideviceTcpProviderNew(sa, pairingFile, lbl, &provider)
                    }
                }
            }
            return (provider, err)
        } else {
            var addr4 = sockaddr_in()
            addr4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr4.sin_family = sa_family_t(AF_INET)
            addr4.sin_port = 0
            guard deviceIP.withCString({ inet_pton(AF_INET, $0, &addr4.sin_addr) }) == 1 else {
                throw fail("非法的设备 IP: \(deviceIP)")
            }
            let err = withUnsafePointer(to: &addr4) { aptr in
                aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    label.withCString { lbl in
                        SideFFI.ideviceTcpProviderNew(sa, pairingFile, lbl, &provider)
                    }
                }
            }
            return (provider, err)
        }
    }

    private func connectCoreDeviceProxy(deviceIP: String, pairingFilePath: String, hostname: String) throws {
        var pf: OpaquePointer?
        try pairingFilePath.withCString { p in
            try check(SideFFI.idevicePairingFileRead(p, &pf), "无法读取 Lockdown 凭证: \(pairingFilePath)")
        }
        guard let pairingFile = pf else { throw fail("Lockdown 凭证句柄为空") }
        var pairingFileOwned = true
        defer { if pairingFileOwned { SideFFI.idevicePairingFileFree(pairingFile) } }

        let (provider, providerError) = try makeTcpProvider(deviceIP: deviceIP, pairingFile: pairingFile, label: hostname)
        if providerError == nil { pairingFileOwned = false }
        try check(providerError, "idevice_tcp_provider_new 失败")
        guard let provider else { throw fail("Lockdown provider 为空") }
        defer { SideFFI.ideviceProviderFree(provider) }
        
        // iOS 只保留一个 pairing heartbeat：先停掉旧的，再用当前 provider 新建并回答 Marco/Polo。
        // 没有 heartbeat 时，CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被 lockdownd 直接挂断。
        // iOS 17.0 ~ 17.3 根本没有 CoreDeviceProxy 服务，跳过 heartbeat 等待，直接快速失败并降级。
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let supportsCoreDeviceProxy = (osVer.majorVersion > 17)
            || (osVer.majorVersion == 17 && osVer.minorVersion >= 4)
        heartbeat?.stop()
        heartbeat = nil
        let newHeartbeat = supportsCoreDeviceProxy ? startHeartbeat(provider, deviceIP: deviceIP) : nil

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        do {
            try check(SideFFI.tunnelCreateUsb(provider, &newAdapter, &newHandshake), "CoreDeviceProxy 隧道连接失败")
            guard newAdapter != nil, newHandshake != nil else {
                throw fail("CoreDeviceProxy 未返回有效句柄")
            }
        } catch {
            newHeartbeat?.stop()
            throw error
        }

        disconnect()
        self.adapter = newAdapter
        self.handshake = newHandshake
        self.heartbeat = newHeartbeat
        self.connectedDeviceIP = deviceIP
        NSLog("[SideRemoteInstaller] 🎉 CoreDeviceProxy Lockdown 隧道已成功建立！")
        LCV22LogWrite("CoreDeviceProxy 隧道已建立", category: .jit)
    }

    /// 启动并等待 lockdownd 的首个 Marco；失败时返回 nil，调用方仍继续尝试隧道（与 SideInstaller 行为一致）。
    private func startHeartbeat(_ provider: OpaquePointer, deviceIP: String) -> LockdownHeartbeat? {
        guard let connect = SideFFI.heartbeatConnect else {
            NSLog("[SideRemoteInstaller] ⚠️ IDevice 未导出 heartbeat_connect，CoreDeviceProxy 可能被系统挂断")
            return nil
        }
        var client: OpaquePointer?
        let errPtr = connect(provider, &client)
        if let err = ffiError(errPtr, "heartbeat_connect failed") {
            NSLog("[SideRemoteInstaller] ⚠️ lockdownd heartbeat 启动失败: %@", err.description)
            return nil
        }
        guard let client else { return nil }
        let hb = LockdownHeartbeat(client: client, deviceIP: deviceIP)
        hb.onUnexpectedExit = { [weak self, weak hb] in
            guard let self, let exitedHB = hb else { return }
            self.connectionLock.lock()
            let isCurrent = (self.heartbeat === exitedHB)
            self.connectionLock.unlock()
            if isCurrent {
                NSLog("[SideRemoteInstaller] 🔄 lockdownd 心跳意外断开 (%@)，自动清理失效隧道待重建", deviceIP)
                LCV22LogWrite("lockdownd 心跳断开，清理失效隧道待重建", category: .jit, level: .warning)
                _ = self.disconnectIfNoActiveInstall()
            }
        }
        if !hb.waitUntilAnswered(timeout: 5.0) {
            NSLog("[SideRemoteInstaller] ⚠️ lockdownd heartbeat 5 秒内未收到首个 Marco，仍继续尝试隧道")
        }
        return hb
    }

    // MARK: - 开发者磁盘镜像 (DDI) 检测与挂载 (iOS 17.4+ RSD)
    /// 查询当前设备是否已挂载目标变体的开发者镜像。
    public func isDeveloperDiskImageMounted(pairing: PairingFile, variant: GnoixDDIImageVariant) throws -> Bool {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        try ensureConnected(pairing: pairing)
        guard let adapter = self.adapter, let handshake = self.handshake else {
            throw fail("RemotePairing / CoreDeviceProxy 隧道未建立，无法查询 DDI 状态")
        }

        switch variant {
        case .cryptex:
            guard let installedFn = SideFFI.cryptexdInstalledDdi,
                  let freeFn = SideFFI.cryptexdFreeInstalledCryptex else {
                throw fail("当前 IDevice 框架缺少 cryptexd_installed_ddi 符号，请更新宿主内置 IDevice.framework")
            }
            var installed: OpaquePointer?
            try check(installedFn(adapter, handshake, &installed), "查询 Cryptex DDI 状态失败")
            if let installed {
                freeFn(installed)
                return true
            }
            return false

        case .personalized:
            guard let connectFn = SideFFI.imageMounterConnectRsd,
                  let freeFn = SideFFI.imageMounterFree,
                  let copyFn = SideFFI.imageMounterCopyDevices else {
                throw fail("当前 IDevice 框架缺少 image_mounter 符号，请更新宿主内置 IDevice.framework")
            }
            var client: OpaquePointer?
            try check(connectFn(adapter, handshake, &client), "连接 image_mounter 服务失败")
            guard let client else { throw fail("image_mounter 客户端句柄为空") }
            defer { freeFn(client) }

            var devices: UnsafeMutablePointer<plist_t?>?
            var count = 0
            if let err = ffiError(copyFn(client, &devices, &count), "查询 image_mounter 已挂载镜像失败") {
                // 14 = GetProhibited / 29 = ImageNotMounted：无镜像挂载
                if err.code == 14 || err.code == 29 {
                    if let devices {
                        SideFFI.ideviceDataFree?(
                            UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                            0
                        )
                    }
                    return false
                }
                throw err
            }
            defer {
                if let devices {
                    if count > 0 {
                        for idx in 0..<count {
                            if let node = devices[idx] {
                                SideFFI.plistFree(node)
                            }
                        }
                    }
                    SideFFI.ideviceDataFree?(
                        UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                        UInt(count * MemoryLayout<plist_t?>.stride)
                    )
                }
            }
            return count > 0
        }
    }

    /// 通过当前 RSD 隧道挂载开发者镜像。
    public func mountDeveloperDiskImage(
        pairing: PairingFile,
        variant: GnoixDDIImageVariant,
        assetDirectory: String
    ) throws {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        try ensureConnected(pairing: pairing)
        guard let adapter = self.adapter, let handshake = self.handshake else {
            throw fail("RemotePairing / CoreDeviceProxy 隧道未建立，无法挂载 DDI")
        }

        let fm = FileManager.default
        switch variant {
        case .cryptex:
            guard let loadFn = SideFFI.cryptex1AssetsLoad,
                  let freeAssetsFn = SideFFI.cryptex1AssetsFree,
                  let installFn = SideFFI.cryptexdInstallDdi,
                  let freeInstalledFn = SideFFI.cryptexdFreeInstalledCryptex else {
                throw fail("当前 IDevice 框架缺少 Cryptex DDI 安装符号，请更新宿主内置 IDevice.framework")
            }
            var assets: OpaquePointer?
            try check(loadFn(assetDirectory, &assets), "读取 Cryptex DDI 资源失败")
            guard let assets else { throw fail("Cryptex DDI 资源句柄为空") }
            defer { freeAssetsFn(assets) }

            var installed: OpaquePointer?
            let installErr = installFn(adapter, handshake, assets, &installed)
            if let installed {
                freeInstalledFn(installed)
            }
            try check(installErr, "安装 Cryptex DDI 失败")
            NSLog("[SideRemoteInstaller] ✅ Cryptex DDI 安装成功 (%@)", assetDirectory)
            LCV22LogWrite("Cryptex DDI 安装成功", category: .jit)

        case .personalized:
            guard let connectFn = SideFFI.imageMounterConnectRsd,
                  let freeFn = SideFFI.imageMounterFree,
                  let mountFn = SideFFI.imageMounterMountPersonalizedRsd else {
                throw fail("当前 IDevice 框架缺少 image_mounter_mount_personalized_rsd 符号，请更新宿主内置 IDevice.framework")
            }
            let base = URL(fileURLWithPath: assetDirectory, isDirectory: true)
            let imageURL = base.appendingPathComponent("Image.dmg")
            let trustURL = base.appendingPathComponent("Image.dmg.trustcache")
            let manifestURL = base.appendingPathComponent("BuildManifest.plist")
            guard fm.fileExists(atPath: imageURL.path),
                  fm.fileExists(atPath: trustURL.path),
                  fm.fileExists(atPath: manifestURL.path) else {
                throw fail("Personalized DDI 资源文件不完整：\(assetDirectory)")
            }
            let imageData = try Data(contentsOf: imageURL, options: .mappedIfSafe)
            let trustData = try Data(contentsOf: trustURL, options: .mappedIfSafe)
            let manifestData = try Data(contentsOf: manifestURL, options: .mappedIfSafe)
            guard !imageData.isEmpty, !trustData.isEmpty, !manifestData.isEmpty else {
                throw fail("Personalized DDI 资源为空")
            }

            let uniqueChipID = try queryUniqueChipIDLocked(adapter: adapter, handshake: handshake)
            var client: OpaquePointer?
            try check(connectFn(adapter, handshake, &client), "连接 image_mounter 服务失败")
            guard let client else { throw fail("image_mounter 客户端句柄为空") }
            defer { freeFn(client) }

            let err = imageData.withUnsafeBytes { imageBuf -> UnsafeMutablePointer<IdeviceFfiError>? in
                trustData.withUnsafeBytes { trustBuf in
                    manifestData.withUnsafeBytes { manifestBuf in
                        mountFn(
                            client,
                            adapter,
                            handshake,
                            imageBuf.bindMemory(to: UInt8.self).baseAddress,
                            imageData.count,
                            trustBuf.bindMemory(to: UInt8.self).baseAddress,
                            trustData.count,
                            manifestBuf.bindMemory(to: UInt8.self).baseAddress,
                            manifestData.count,
                            nil,
                            uniqueChipID
                        )
                    }
                }
            }
            try check(err, "挂载 Personalized DDI 失败")
            NSLog("[SideRemoteInstaller] ✅ Personalized DDI 挂载成功 (UniqueChipID=0x%llx)", uniqueChipID)
            LCV22LogWrite("Personalized DDI 挂载成功", category: .jit)
        }
    }

    private func queryUniqueChipIDLocked(adapter: OpaquePointer, handshake: OpaquePointer) throws -> UInt64 {
        guard let connectFn = SideFFI.lockdowndConnectRsd,
              let getValueFn = SideFFI.lockdowndGetValue,
              let freeFn = SideFFI.lockdowndClientFree,
              let getUintFn = SideFFI.plistGetUintVal else {
            throw fail("当前 IDevice 框架缺少 lockdownd 查询符号")
        }
        var client: OpaquePointer?
        try check(connectFn(adapter, handshake, &client), "连接 lockdownd (RSD) 失败")
        guard let client else { throw fail("lockdownd 客户端句柄为空") }
        defer { freeFn(client) }

        var value: plist_t?
        let getErr = "UniqueChipID".withCString { keyPtr in
            getValueFn(client, keyPtr, nil, &value)
        }
        try check(getErr, "读取设备 UniqueChipID 失败")
        guard let value else { throw fail("设备未返回 UniqueChipID") }
        defer { SideFFI.plistFree(value) }

        var chipID: UInt64 = 0
        getUintFn(value, &chipID)
        guard chipID != 0 else { throw fail("设备 UniqueChipID 无效") }
        return chipID
    }

    // MARK: - 统一连接接口 (带 Single-Flight 并发合并互斥锁与防风暴冷却)
    public func ensureConnected(pairing: PairingFile, targetIP: String = "10.7.0.1") throws {
        var lastErr: Error? = nil
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            do {
                try ensureConnectedInternal(pairing: pairing, targetIP: targetIP)
                return
            } catch {
                lastErr = error
                if self.isInvalidHostIDError(error) {
                    if !pairing.hasRemotePairingCredentials {
                        self.flagPairingCredentialRejected()
                    }
                    throw error
                }
                if let ffi = error as? FFIError, ffi.isPairVerifyExpiredOrMismatched {
                    NSLog("[SideRemoteInstaller] 🛑 系统明确挂断 pair-verify (early eof)，配对凭证在系统端已失效，终止盲目重试")
                    throw ffi
                }
                if let ffi = error as? FFIError, ffi.isInvalidService {
                    NSLog("[SideRemoteInstaller] ⚡️ 系统返回 InvalidService（当前 iOS 版本未开放该隧道服务），立即终止盲目重试并降级至兼容通道")
                    throw ffi
                }
                if attempt < maxAttempts {
                    NSLog("[SideRemoteInstaller] ⚠️ 第 %d/%d 次连接尝试未成功 (%@)，指数退避自愈重试...", attempt, maxAttempts, error.localizedDescription)
                    let sleepNs = UInt64(attempt) * 120_000_000
                    usleep(useconds_t(sleepNs / 1000))
                }
            }
        }
        if let err = lastErr {
            throw err
        }
    }

    private func ensureConnectedInternal(pairing: PairingFile, targetIP: String = "10.7.0.1") throws {
        guard pairing.hasValidCredentials else {
            throw fail("配对凭证缺少有效的 RemotePairing 或 Lockdown 密钥，请重新导入配对文件或重新配对")
        }
        connectionLock.lock()
        defer { connectionLock.unlock() }
        
        if isConnected {
            let matchingPairing = (lastConnectedPairingUDID == nil || lastConnectedPairingUDID == pairing.udid)
            if matchingPairing && !isTunnelEndpointStale(ip: connectedDeviceIP, heartbeat: heartbeat, timeoutSeconds: 0.15) {
                return
            }
            if matchingPairing {
                NSLog("[SideRemoteInstaller] 🔄 复用前检测到旧隧道已失效 (%@)，自动断开重建", connectedDeviceIP ?? "未知")
            }
            disconnect()
        }
        
        // 防并发风暴冷却：若同一配对文件在 1.5 秒内刚刚完整扫描失败过，直接复用错误避免启动双线程重复盲扫
        if let failTime = lastConnectFailTime,
           Date().timeIntervalSince(failTime) < 1.5,
           lastConnectedPairingUDID == pairing.udid,
           let prevErr = lastConnectFailError {
            throw prevErr
        }
        
        // 准备沙盒临时配对文件
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("SideRemoteInstaller")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let pairingPath = tmpDir.appendingPathComponent("pairing_record.plist").path
        
        // 提取或重组 XML Plist
        var plistDict: [String: Any] = [:]
        if let raw = pairing.rawData,
           let parsed = (try? PropertyListSerialization.propertyList(from: raw, options: [], format: nil)) as? [String: Any] {
            plistDict = parsed
        } else {
            if let irk = pairing.altIRKData { plistDict["alt_irk"] = irk }
            if let rIdent = pairing.remoteIdentifier ?? pairing.hostID { plistDict["identifier"] = rIdent }
            if let pub = pairing.ed25519PublicKeyData { plistDict["public_key"] = pub }
            if let priv = pairing.ed25519PrivateKeyData { plistDict["private_key"] = priv }
            if let hc = pairing.hostCertificateData { plistDict["HostCertificate"] = hc }
            if let hk = pairing.hostPrivateKeyData { plistDict["HostPrivateKey"] = hk }
            if let dc = pairing.deviceCertificateData { plistDict["DeviceCertificate"] = dc }
            if let rc = pairing.rootCertificateData { plistDict["RootCertificate"] = rc }
            if let buid = pairing.systemBUID { plistDict["SystemBUID"] = buid }
            if let hid = pairing.hostID { plistDict["HostID"] = hid }
        }
        
        let data = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: pairingPath), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // 第 0 批 hotd0g：临时配对 plist 用后即删
        defer { try? FileManager.default.removeItem(atPath: pairingPath) }
        
        let hasRemote = plistDict["alt_irk"] != nil || plistDict["private_key"] != nil
        let hasLockdown = plistDict["HostCertificate"] != nil && plistDict["HostPrivateKey"] != nil
        // 缝合怪 V30 修改：凭证值不进日志（原版打印 identifier/public_key），只报有无
        NSLog("[SideRemoteInstaller] 🔑 配对凭证: Remote=%@, Lockdown=%@", hasRemote ? "有" : "无", hasLockdown ? "有" : "无")
        
        // 收集候选连接目标 IP 地址 (全面兼容 LocalDevVPN、小火箭/Loon/Stash 代理以及软路由 10.7.0.1 回环反弹)
        var candidateIPs: [String] = []
        
        let isNoWiFi = CellularNetworkChecker.shared.isNoWiFi
        let isVPNActive = LoopbackVPNManager.shared.is10_7_LoopbackActive
        if isNoWiFi {
            NSLog("[SideRemoteInstaller] 📱 识别到当前未连接 Wi-Fi (纯蜂窝移动环境)，自动启用免 Wi-Fi 蜂窝直通通道")
        }
        
        // 1. 优先加入明确指定的目标 IP
        if !targetIP.isEmpty && !candidateIPs.contains(targetIP) {
            candidateIPs.append(targetIP)
        }
        
        let utunInfo = LoopbackVPNManager.shared.getActiveUtunInfo()
        
        // 2. 始终加入 10.7.0.1 标准回环地址 (支持 WireGuard 本地虚拟网卡与软路由 NAT 反弹；因有下方 isHostPortReachable 毫秒级非阻塞预检，绝不阻塞界面)
        // 在免 Wi-Fi 蜂窝网络或已开启标准回环 VPN 模式下将其置于首位，确保直连 TUN 网卡
        if isNoWiFi || (isVPNActive && utunInfo.ipAddress?.hasPrefix("10.7.0.") == true) {
            if !candidateIPs.contains("10.7.0.1") {
                candidateIPs.insert("10.7.0.1", at: 0)
            }
        } else {
            if !candidateIPs.contains("10.7.0.1") {
                candidateIPs.append("10.7.0.1")
            }
        }
        
        // 3. 若检测到小火箭、Loon、Stash 等代理分配的 utun 虚拟网卡 IP，加入其自身 IP 与网段网关
        // 注意：仅当 utun 是标准 10.7.0.* 回环网段时网关才是本机；其它第三方代理网段网关是远端服务器，不能置顶以防 ConnectionReset
        if let uip = utunInfo.ipAddress {
            let parts = uip.split(separator: ".")
            if parts.count == 4 {
                let gateway = "\(parts[0]).\(parts[1]).\(parts[2]).1"
                if uip.hasPrefix("10.7.0.") {
                    if !candidateIPs.contains(gateway) { candidateIPs.insert(gateway, at: 0) }
                    if !candidateIPs.contains(uip) { candidateIPs.insert(uip, at: 1) }
                } else {
                    if !candidateIPs.contains(uip) { candidateIPs.append(uip) }
                    if !candidateIPs.contains(gateway) { candidateIPs.append(gateway) }
                }
            }
        }
        
        // 4. 加入本地局域网候选 IP (仅在连接 Wi-Fi 时加入局域网 IP；纯蜂窝模式下严禁加入，避免向无效内网发起超时等待)
        if !isNoWiFi {
            for host in getTunnelHostCandidates() {
                if !candidateIPs.contains(host) {
                    candidateIPs.append(host)
                }
            }
        }
        if !candidateIPs.contains("127.0.0.1") {
            candidateIPs.append("127.0.0.1")
        }
        
        // 收集候选 RemotePairing 端口列表：
        // 智能自适应：仅在已连接 Wi-Fi 时才执行 Bonjour 阻塞等待；若未连接 Wi-Fi，跳过 Bonjour 等待直接使用缓存与自愈端口
        if !isNoWiFi && hasRemote && RemotePairingPortDiscoverer.shared.allDiscoveredPorts.isEmpty {
            RemotePairingPortDiscoverer.shared.waitForDiscoveryIfNeeded(timeout: 1.0)
        }
        
        var candidatePorts: [UInt16] = []
        
        // 🌟 关键：无论何种网络，Bonjour 动态发现的真实端口永远具备最高优先级！
        for p in RemotePairingPortDiscoverer.shared.allDiscoveredPorts where p > 0 && !candidatePorts.contains(p) {
            candidatePorts.append(p)
        }
        if let disc = RemotePairingPortDiscoverer.shared.discoveredPort, disc > 0 && !candidatePorts.contains(disc) {
            candidatePorts.append(disc)
        }
        
        // 其次加入历史保存成功的端口与标准 49152
        let savedPort = UInt16(UserDefaults.standard.integer(forKey: "DiscoveredRemotePairingPort"))
        if savedPort > 0 && !candidatePorts.contains(savedPort) {
            candidatePorts.append(savedPort)
        }
        if !candidatePorts.contains(Self.rsdPort) {
            candidatePorts.append(Self.rsdPort)
        }
        
        // 若处于 Wi-Fi 环境，补充常规候选高端口
        if !isNoWiFi {
            for fallback in [49153, 49154, 49155] {
                let p = UInt16(fallback)
                if !candidatePorts.contains(p) {
                    candidatePorts.append(p)
                }
            }
        }
        
        NSLog("[SideRemoteInstaller] 正在连接设备，候选 IP 列表: %@, 候选端口: %@, 模式: %@, 凭证模式: (Remote: %@, Lockdown: %@)",
              candidateIPs.joined(separator: ", "),
              candidatePorts.map { String($0) }.joined(separator: ", "),
              isNoWiFi ? "免Wi-Fi蜂窝直通" : "标准局域网",
              hasRemote ? "有" : "无", hasLockdown ? "有" : "无")
        
        var lastErr: Error? = nil
        let checkTimeout = isNoWiFi ? 0.15 : 0.35
        var remoteInvalidHostID = false
        var lockdownInvalidHostID = false

        // 0. 最高优先级：免 VPN 本机直连（AF_INET6 ::ffff:<en0/bridge100>:62078 -> CoreDeviceProxy）
        if hasLockdown {
            let directCandidates = NetworkInterface.directLockdownCandidates()
            for entry in directCandidates {
                let mappedIP = "::ffff:\(entry.address)"
                guard LoopbackVPNManager.isHostPortReachable(host: mappedIP, ports: [Int(Self.lockdownPort)], timeoutSeconds: 0.25) else {
                    continue
                }
                do {
                    NSLog("[SideRemoteInstaller] 尝试免 VPN 本机直连 CoreDeviceProxy: %@ [%@]:62078", entry.name, mappedIP)
                    try connectCoreDeviceProxy(deviceIP: mappedIP, pairingFilePath: pairingPath, hostname: "LiveContainer" /* 缝合怪 V30 修改 */)
                    self.lastConnectedPairingUDID = pairing.udid
                    self.lastConnectFailTime = nil
                    self.lastConnectFailError = nil
                    NSLog("[SideRemoteInstaller] 🎉 免 VPN 本机直连通道已建立 (%@ [%@])", entry.name, mappedIP)
                    return
                } catch {
                    lastErr = error
                    NSLog("[SideRemoteInstaller] 免 VPN 本机直连 %@ [%@] 未成功: %@", entry.name, mappedIP, error.localizedDescription)
                    if self.isInvalidHostIDError(error) {
                        lockdownInvalidHostID = true
                        if !hasRemote {
                            self.flagPairingCredentialRejected()
                            throw error
                        }
                        NSLog("[SideRemoteInstaller] Classic 配对记录已被设备清除，继续尝试可用的 RemotePairing 凭证")
                        break
                    }
                    if let ffi = error as? FFIError, ffi.isInvalidService {
                        break
                    }
                }
            }
        }

        // 1. 优先尝试 iOS 17+ RemotePairing 隧道路由
        if hasRemote {
            var triedPorts = Set<UInt16>()
            var stopRemoteForLockdownFallback = false
            for ip in candidateIPs {
                if stopRemoteForLockdownFallback { break }
                for port in candidatePorts {
                    if stopRemoteForLockdownFallback { break }
                    triedPorts.insert(port)
                    // 毫秒级预检：若端口无响应则秒级跳过，杜绝进入 C/Rust 层触发 75 秒套接字超时导致界面卡死
                    guard LoopbackVPNManager.isHostPortReachable(host: ip, ports: [Int(port)], timeoutSeconds: checkTimeout) else {
                        continue
                    }
                    do {
                        NSLog("[SideRemoteInstaller] 尝试通过 RemotePairing 连接 IP: %@:%d (超时预检: %.2fs)", ip, port, checkTimeout)
                        try connectRemotePairing(deviceIP: ip, pairingFilePath: pairingPath, hostname: "LiveContainer" /* 缝合怪 V30 修改 */, port: port, extraHosts: candidateIPs)
                        RemotePairingPortDiscoverer.shared.recordDiscoveredPort(port)
                        if isNoWiFi {
                            NSLog("[SideRemoteInstaller] 🎉 免 Wi-Fi 蜂窝直连通道握手成功！(IP: %@:%d)", ip, port)
                        }
                        self.lastConnectedPairingUDID = pairing.udid
                        self.lastConnectFailTime = nil
                        self.lastConnectFailError = nil
                        return
                    } catch {
                        lastErr = error
                        NSLog("[SideRemoteInstaller] IP: %@:%d 的 RemotePairing 路由连接未成功: %@", ip, port, error.localizedDescription)
                        if self.isInvalidHostIDError(error) {
                            remoteInvalidHostID = true
                            if hasLockdown {
                                NSLog("[SideRemoteInstaller] ⚠️ RemotePairing 凭证被拒 (InvalidHostID)，保留同一文件中的 Classic Lockdown 凭证并回退 CoreDeviceProxy/Lockdown 路由")
                                stopRemoteForLockdownFallback = true
                                break
                            }
                            self.flagPairingCredentialRejected()
                            throw error
                        }
                        if let ffi = error as? FFIError, (ffi.isPairVerifyExpiredOrMismatched || ffi.isConnectionResetOrVPNInterference) {
                            // 端口可达但系统直接掐断握手，说明配对凭证在系统端失效或被 VPN 代理重置，立即中断其它无效端口探测
                            throw ffi
                        }
                    }
                }
            }
            
            // 1.5 核心自愈：仅当 Bonjour 完全未发现任何可用端口时，才尝试本地动态端口盲扫自愈；
            // 若 Bonjour 已经发现有效端口，严禁向无关随机端口发起连接，杜绝 Rust 阻塞卡死！
            if !stopRemoteForLockdownFallback && !isNoWiFi && RemotePairingPortDiscoverer.shared.allDiscoveredPorts.isEmpty {
                for ip in candidateIPs where ip != "127.0.0.1" {
                    if stopRemoteForLockdownFallback { break }
                    let scannedPorts = scanLocalDynamicRemotePairingPorts(on: ip, excluding: triedPorts, maxResults: 5)
                    for port in scannedPorts {
                        if stopRemoteForLockdownFallback { break }
                        triedPorts.insert(port)
                        do {
                            NSLog("[SideRemoteInstaller] ⚡️ 尝试通过自愈扫描到的动态 RemotePairing 端口连接: %@:%d", ip, port)
                            try connectRemotePairing(deviceIP: ip, pairingFilePath: pairingPath, hostname: "LiveContainer" /* 缝合怪 V30 修改 */, port: port, extraHosts: candidateIPs)
                            RemotePairingPortDiscoverer.shared.recordDiscoveredPort(port)
                            self.lastConnectedPairingUDID = pairing.udid
                            self.lastConnectFailTime = nil
                            self.lastConnectFailError = nil
                            return
                        } catch {
                            lastErr = error
                            NSLog("[SideRemoteInstaller] IP: %@:%d 的动态端口 RemotePairing 连接未成功: %@", ip, port, error.localizedDescription)
                            if self.isInvalidHostIDError(error) {
                                remoteInvalidHostID = true
                                if hasLockdown {
                                    NSLog("[SideRemoteInstaller] ⚠️ RemotePairing 动态端口亦被拒 (InvalidHostID)，回退同一文件中的 Lockdown 凭证")
                                    stopRemoteForLockdownFallback = true
                                    break
                                }
                                self.flagPairingCredentialRejected()
                                throw error
                            }
                        }
                    }
                }
            }
            if !isNoWiFi {
                RemotePairingPortDiscoverer.shared.invalidateAndRefresh()
            }
        }
        
        // 2. 备用尝试 CoreDeviceProxy (Lockdown) 路由
        if hasLockdown {
            for ip in candidateIPs {
                // 若该 IP 连不上 62078 则秒级跳过，避免长时间阻塞
                guard LoopbackVPNManager.isHostPortReachable(host: ip, ports: [62078], timeoutSeconds: 0.3) else {
                    continue
                }
                do {
                    NSLog("[SideRemoteInstaller] 尝试通过 CoreDeviceProxy 连接 IP: %@", ip)
                    try connectCoreDeviceProxy(deviceIP: ip, pairingFilePath: pairingPath, hostname: "LiveContainer" /* 缝合怪 V30 修改 */)
                    self.lastConnectedPairingUDID = pairing.udid
                    self.lastConnectFailTime = nil
                    self.lastConnectFailError = nil
                    return
                } catch {
                    if lastErr == nil {
                        lastErr = error
                    }
                    NSLog("[SideRemoteInstaller] IP: %@ 的 CoreDeviceProxy 路由连接未成功: %@", ip, error.localizedDescription)
                    if self.isInvalidHostIDError(error) {
                        lockdownInvalidHostID = true
                        if !hasRemote {
                            self.flagPairingCredentialRejected()
                            throw error
                        }
                        NSLog("[SideRemoteInstaller] ⚠️ Lockdown 凭证亦被拒 (InvalidHostID)，继续检查是否还有其它可用路由")
                        break
                    }
                    if let ffi = error as? FFIError, ffi.isInvalidService {
                        break
                    }
                }
            }
        }
        
        let finalError: Error
        if hasRemote && !hasLockdown && !LoopbackVPNManager.shared.has10_7LoopbackOnly && LoopbackVPNManager.shared.hasDirectLockdownChannel {
            finalError = fail("当前配对文件仅含 RemotePairing 凭证：Wi‑Fi 免 VPN 直连需同时导入经典 Lockdown 配对文件（双槽自动合并为双协议），或开启 10.7.0.1 回环 VPN（LocalDevVPN / WireGuard / 内置回环）。")
        } else {
            finalError = lastErr ?? fail("配对凭证缺少有效的 RemotePairing 或 Lockdown 密钥，或无法连接至设备")
        }
        let allProtocolsRejected = (remoteInvalidHostID || !hasRemote) && (lockdownInvalidHostID || !hasLockdown) && (remoteInvalidHostID || lockdownInvalidHostID)
        if allProtocolsRejected || (isInvalidHostIDError(finalError) && !hasRemote) {
            flagPairingCredentialRejected()
        }
        self.lastConnectedPairingUDID = pairing.udid
        self.lastConnectFailTime = Date()
        self.lastConnectFailError = finalError
        throw finalError
    }

    private func connectSubServiceWithAutoHeal(
        pairing: PairingFile,
        serviceName: String,
        connector: (OpaquePointer, OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    ) throws -> OpaquePointer {
        connectionLock.lock()
        defer { connectionLock.unlock() }

        let hadExistingConnection = (self.adapter != nil && self.handshake != nil)
        try ensureConnected(pairing: pairing)
        guard let adapter = self.adapter, let handshake = self.handshake else {
            throw fail("RemotePairing CDTunnel 隧道未建立")
        }

        let wrapServiceError: (FFIError) -> FFIError = { err in
            if serviceName == "debug_proxy",
               (err.isInvalidService || err.message.lowercased().contains("servicenotfound") || err.message.lowercased().contains("service not found")) {
                return self.fail("无法启动 debug_proxy 调试服务（\(err.message)）。请确认已在「设置 -> 隐私与安全性」开启开发者模式，并保持配对文件与网络通道可用；宿主会自动尝试挂载开发者镜像 (DDI)。")
            }
            return err
        }

        var client: OpaquePointer?
        if let firstErr = ffiError(connector(adapter, handshake, &client), "无法通过 RSD 建立 \(serviceName) 会话") {
            if hadExistingConnection {
                NSLog("[SideRemoteInstaller] 🔄 复用的持久隧道在连接 %@ 时已失效 (%@)，正在自动重连新通道...", serviceName, firstErr.description)
                disconnect()
                RemotePairingPortDiscoverer.shared.invalidateAndRefresh()
                try ensureConnected(pairing: pairing)
                guard let newAdapter = self.adapter, let newHandshake = self.handshake else {
                    throw fail("RemotePairing CDTunnel 隧道未建立")
                }
                if let retryErr = ffiError(connector(newAdapter, newHandshake, &client), "无法通过 RSD 建立 \(serviceName) 会话") {
                    throw wrapServiceError(retryErr)
                }
            } else {
                throw wrapServiceError(firstErr)
            }
        }
        guard let validClient = client else {
            throw fail("\(serviceName) 客户端句柄为空")
        }
        if serviceName == "debug_proxy" {
            ensureTXMRSDHeartbeatLocked()
        }
        return validClient
    }

    // MARK: - 端内一键挂载 JIT (通过 RemotePairing CDTunnel + debugserver 直接激活 CS_DEBUGGED)
    public func enableJIT(pid: pid_t = getpid(), pairing: PairingFile? = nil) async throws {
        // 1. 确保回环 VPN 与 CDTunnel 隧道就绪
        let pairingFile: PairingFile
        if let pairing {
            pairingFile = pairing
        } else if let saved = await MainActor.run(body: { LCGnoixJITBridge.currentPairingFile() }) /* 缝合怪 V30 修改：配对来自双槽桥接 */ {
            pairingFile = saved
        } else {
            throw fail("未找到本地配对文件 (PairingFile)，请先在证书设置中导入配对文件")
        }
        
        guard let connectFn = SideFFI.debugProxyConnectRsd,
              let freeProxyFn = SideFFI.debugProxyFree else {
            throw fail("底层 IDevice 框架中未找到 debug_proxy 调试服务符号")
        }
        
        NSLog("[SideRemoteInstaller] 🚀 正在连接 debugserver 调试代理服务...")
        let proxy = try connectSubServiceWithAutoHeal(pairing: pairingFile, serviceName: "debug_proxy") { adapter, handshake, outClient in
            connectFn(adapter, handshake, outClient)
        }
        defer { freeProxyFn(proxy) }
        
        NSLog("[SideRemoteInstaller] ✅ debugserver 代理连接成功，正在附加目标进程 (PID: %d)...", pid)

        let isSelfAttach = (pid == getpid())

        // 统一释放 Rust idevice 分配的 C 字符串（对齐 StikDebug，优先走 idevice_string_free 避免 allocator 错配）
        let freeIDeviceCString: (UnsafeMutablePointer<CChar>?) -> Void = { ptr in
            guard let ptr else { return }
            if let fn = SideFFI.ideviceStringFree {
                fn(ptr)
            } else {
                free(ptr)
            }
        }

        // 情形 A：非自身子进程（如 iOS 16–18 或非 TXM 硬件多任务子进程）— 走标准同步 GDB RSP 握手：
        // 先发送两次 ACK + QStartNoAckMode，再 vAttach 并严格确认（确保 CS_DEBUGGED=1 真正落位），最后确认 Detach (D) 返回 OK。
        if !isSelfAttach,
           let cmdNewFn = SideFFI.debugserverCommandNew,
           let sendCmdFn = SideFFI.debugProxySendCommand,
           let freeCmdFn = SideFFI.debugserverCommandFree {
            func sendSyncGDB(_ cmdStr: String) -> String? {
                guard let cmd = cmdStr.withCString({ cmdNewFn($0, nil, 0) }) else { return nil }
                defer { freeCmdFn(cmd) }
                var outResp: UnsafeMutablePointer<CChar>?
                let err = sendCmdFn(proxy, cmd, &outResp)
                if let err {
                    _ = self.ffiError(err, "GDB \(cmdStr) 失败")
                    freeIDeviceCString(outResp)
                    return nil
                }
                defer { freeIDeviceCString(outResp) }
                return outResp.map { String(cString: $0) } ?? ""
            }

            _ = Self.performStandardDebugHandshake(proxy: proxy, sendGDB: sendSyncGDB)
            let attachCmd = String(format: "vAttach;%x", pid)
            let attachResp = sendSyncGDB(attachCmd)
            guard Self.isConfirmedDebugAttach(attachResp) else {
                throw fail("debugserver 附加子进程未确认 (PID: \(pid), resp=\(attachResp ?? "<nil>"))")
            }
            var detachResp = sendSyncGDB("D")
            if detachResp != "OK" {
                NSLog("[SideRemoteInstaller] ⚠️ 子进程 Detach 未返回 OK (resp=%@)，重试一次 D...", detachResp ?? "<nil>")
                detachResp = sendSyncGDB("D")
            }
            guard detachResp == "OK" else {
                throw fail("debugserver 分离子进程未确认 (PID: \(pid), resp=\(detachResp ?? "<nil>"))")
            }
            NSLog("[SideRemoteInstaller] 🎉 子进程 JIT 同步附加并优雅分离完成 (pid=%d, CS_DEBUGGED=1)", pid)
            LCV22LogWrite("子进程 JIT attach 完成 pid \(pid)", category: .jit)
            return
        }

        // 情形 B：自身进程（单开模式 pid == getpid()）— 非阻塞底层 Raw RSP 注入，杜绝自身 attach 死锁：
        // 先发送 QStartNoAckMode 关闭 ACK，再将 vAttach 与 D 连续打包一次性写入底层 socket 发送缓冲区，
        // debugserver 冻结自身后立即读到 D 恢复运行，0.05 秒内即可完成 attach+detach。
        let formatGdbPacket: (String) -> Data = { cmd in
            var sum: UInt8 = 0
            for byte in cmd.utf8 {
                sum = sum &+ byte
            }
            return Data(String(format: "$%@#%02x", cmd, sum).utf8)
        }

        if let sendRawFn = SideFFI.debugProxySendRaw {
            if let cmdNewFn = SideFFI.debugserverCommandNew,
               let sendCmdFn = SideFFI.debugProxySendCommand,
               let freeCmdFn = SideFFI.debugserverCommandFree {
                if let noAckCmd = "QStartNoAckMode".withCString({ cmdNewFn($0, nil, 0) }) {
                    defer { freeCmdFn(noAckCmd) }
                    var outResp: UnsafeMutablePointer<CChar>?
                    let err = sendCmdFn(proxy, noAckCmd, &outResp)
                    if err == nil, let outResp, String(cString: outResp).contains("OK") {
                        SideFFI.debugProxySetAckMode?(proxy, 0)
                    } else if let err {
                        _ = self.ffiError(err, "QStartNoAckMode")
                    }
                    freeIDeviceCString(outResp)
                }
            }

            var payload = Data()
            payload.append(formatGdbPacket(String(format: "vAttach;%x", pid)))
            // 同时兼容 NoAck 与默认 ACK 模式：NoAck 下 debugserver 会忽略 '+'，ACK 模式下 '+' 直接确认 vAttach 响应
            payload.append(Data("+".utf8))
            payload.append(formatGdbPacket("D"))

            let sendErr = payload.withUnsafeBytes { rawBuffer -> UnsafeMutablePointer<IdeviceFfiError>? in
                guard let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                return sendRawFn(proxy, base, payload.count)
            }
            if let sendErr, let e = ffiError(sendErr, "debugserver Raw RSP 发送失败") {
                throw e
            }
            NSLog("[SideRemoteInstaller] ✅ 极速自附加 JIT 指令已非阻塞下发至 debugserver (pid=%d)", pid)
        } else if let cmdNewFn = SideFFI.debugserverCommandNew,
                  let sendCmdFn = SideFFI.debugProxySendCommand,
                  let freeCmdFn = SideFFI.debugserverCommandFree {
            let hexPidStr = String(format: "vAttach;%x", pid)
            if let cmd = hexPidStr.withCString({ cmdNewFn($0, nil, 0) }) {
                defer { freeCmdFn(cmd) }
                var outResponse: UnsafeMutablePointer<CChar>?
                if let err = sendCmdFn(proxy, cmd, &outResponse) {
                    freeIDeviceCString(outResponse)
                    if let e = ffiError(err, "vAttach 失败") {
                        throw e
                    }
                }
                freeIDeviceCString(outResponse)
            }
        }

        // 轮询等待内核完成 csops CS_DEBUGGED 置位（最多 400ms，成功即刻返回）
        for _ in 0..<16 {
            if LCGnoixJITBridge.isSelfJITEnabled() /* 缝合怪 V30 修改 */ {
                NSLog("[SideRemoteInstaller] 🎉 恭喜！当前进程真 JIT 已激活 (pid=%d, CS_DEBUGGED=1)！", pid)
                return
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        NSLog("[SideRemoteInstaller] ⚠️ JIT 握手指令已下发但 CS_DEBUGGED 暂未置位 (pid=%d)", pid)
        throw fail("debugserver 握手已发送，但内核未置位 CS_DEBUGGED（请确认配对文件有效且本地 VPN/回环隧道正常）")
    }

    // MARK: - 内置 iOS 26+ TXM 协同调试器 (免 StikDebug，支持 brk #0xf00d / brk #0x68 / brk #0x69 协议)

    private static func isConfirmedDebugAttach(_ response: String?) -> Bool {
        guard let response, !response.isEmpty else { return false }
        if response == "OK" { return true }
        guard let kind = response.first, kind == "S" || kind == "T" else { return false }
        let signal = response.dropFirst().prefix(2)
        return signal.count == 2 && UInt8(signal, radix: 16) != nil
    }

    private static func performStandardDebugHandshake(
        proxy: OpaquePointer,
        sendGDB: (String) -> String?
    ) -> Bool {
        for _ in 0..<2 {
            if let ackErr = SideFFI.debugProxySendAck?(proxy) {
                SideFFI.ideviceErrorFree?(ackErr)
            }
        }
        if let ackResp = sendGDB("QStartNoAckMode"), ackResp.contains("OK") {
            SideFFI.debugProxySetAckMode?(proxy, 0)
            return true
        }
        return false
    }

    private enum PipelineBlessResult {
        case ok
        case gdbError(failedIndices: [Int])
        case transportError
    }

    private final class TXMDebugSessionFlag: @unchecked Sendable {
        private let proxyIOLock = NSLock()
        private let targetPID: pid_t
        private var _stopped = false
        private var _inContinueWait = false
        private var _interruptSent = false
        private var _proxy: OpaquePointer?
        private var _finished = false
        private let finishedSemaphore = DispatchSemaphore(value: 0)

        init(targetPID: pid_t) {
            self.targetPID = targetPID
        }

        var isStopped: Bool {
            proxyIOLock.lock()
            defer { proxyIOLock.unlock() }
            return _stopped
        }

        func attachProxy(_ proxy: OpaquePointer) {
            proxyIOLock.lock()
            _proxy = proxy
            proxyIOLock.unlock()
        }

        /// 原子检查停止标记并进入阻塞 continue/vCont 等待状态，防止与 stopTXMDebuggerSession 竞态漏发 0x03
        func enterContinueWaitIfNotStopped() -> Bool {
            proxyIOLock.lock()
            defer { proxyIOLock.unlock() }
            if _stopped { return false }
            _inContinueWait = true
            _interruptSent = false
            return true
        }

        func setInContinueWait(_ waiting: Bool) {
            proxyIOLock.lock()
            _inContinueWait = waiting
            if waiting {
                _interruptSent = false
            }
            proxyIOLock.unlock()
        }

        /// 仅在守护线程确实阻塞于 `c`/`vCont` 等待且目标进程仍存活时发送单字节 0x03 中断（不修改 _stopped）
        func sendInterruptByteIfWaiting() {
            proxyIOLock.lock()
            defer { proxyIOLock.unlock() }
            guard !_stopped, _inContinueWait, !_interruptSent,
                  let activeProxy = _proxy,
                  let sendRaw = SideFFI.debugProxySendRaw else {
                return
            }
            if targetPID > 0, Darwin.kill(targetPID, 0) != 0 {
                return
            }
            _interruptSent = true
            var breakByte: UInt8 = 0x03
            if let err = sendRaw(activeProxy, &breakByte, 1) {
                SideFFI.ideviceErrorFree?(err)
            }
        }

        /// 对齐 StikDebug：标记停止；若守护线程正阻塞在 continue 等待且目标仍存活，安全发送 0x03 唤醒其干净 Detach
        func markStoppedAndInterrupt() {
            proxyIOLock.lock()
            defer { proxyIOLock.unlock() }
            _stopped = true
            guard _inContinueWait, !_interruptSent,
                  let activeProxy = _proxy,
                  let sendRaw = SideFFI.debugProxySendRaw else {
                return
            }
            if targetPID > 0, Darwin.kill(targetPID, 0) != 0 {
                return
            }
            _interruptSent = true
            var breakByte: UInt8 = 0x03
            if let err = sendRaw(activeProxy, &breakByte, 1) {
                SideFFI.ideviceErrorFree?(err)
            }
        }

        /// 在 proxyIOLock 保护下置空并释放 proxy，确保并发 sendRaw 绝不触发 UAF，随后通知等待方结束
        func clearProxyAndFree(_ freeFn: ((OpaquePointer) -> Void)?) {
            proxyIOLock.lock()
            let proxyToFree = _proxy
            _proxy = nil
            _inContinueWait = false
            let alreadyFinished = _finished
            _finished = true
            if let proxyToFree, let freeFn {
                freeFn(proxyToFree)
            }
            proxyIOLock.unlock()
            if !alreadyFinished {
                finishedSemaphore.signal()
            }
        }

        func waitUntilFinished(timeout: TimeInterval = 0.5) {
            proxyIOLock.lock()
            let done = _finished
            proxyIOLock.unlock()
            if done { return }
            _ = finishedSemaphore.wait(timeout: .now() + timeout)
        }
    }

    private let txmSessionsLock = NSLock()
    private var activeTXMSessions: [pid_t: TXMDebugSessionFlag] = [:]
    private var runningTXMLoopCount: Int = 0
    private var retiredTXMTunnels: [(adapter: OpaquePointer, handshake: OpaquePointer, rsdHeartbeat: RSDDebugHeartbeatKeepAlive?)] = []

    /// 必须在持有 connectionLock 时调用：为 RemotePairing RSD 调试会话启动轻量化 Marco/Polo 心跳保活
    private func ensureTXMRSDHeartbeatLocked() {
        guard self.heartbeat == nil,
              self.rsdDebugHeartbeat == nil,
              let adapter = self.adapter,
              let handshake = self.handshake,
              let connectRsd = SideFFI.heartbeatConnectRsd else {
            return
        }
        var hbClient: OpaquePointer?
        if let err = ffiError(connectRsd(adapter, handshake, &hbClient), "heartbeat_connect_rsd failed") {
            NSLog("[TXMDebugger] ⚠️ RSD 调试心跳启动失败（不阻断会话）: %@", err.description)
            return
        }
        guard let hbClient else { return }
        self.rsdDebugHeartbeat = RSDDebugHeartbeatKeepAlive(client: hbClient)
        NSLog("[TXMDebugger] 💓 已为 RSD 调试通道启动 Marco/Polo 心跳保活")
    }

    private func ensureTXMRSDHeartbeat() {
        connectionLock.lock()
        defer { connectionLock.unlock() }
        ensureTXMRSDHeartbeatLocked()
    }

    /// 判断当前是否存在活跃或收尾中的 TXM 调试会话（调用方可持有 connectionLock，保持 connectionLock -> txmSessionsLock 锁序）
    private func hasActiveTXMSession() -> Bool {
        txmSessionsLock.withLock {
            !activeTXMSessions.isEmpty || runningTXMLoopCount > 0
        }
    }

    /// disconnect() 调用（持有 connectionLock）：若存在活跃或收尾中的 TXM 调试会话，暂留旧隧道句柄与心跳至彻底退出后再释放
    private func retainTunnelIfTXMActive(
        adapter: OpaquePointer?,
        handshake: OpaquePointer?,
        rsdHeartbeat: RSDDebugHeartbeatKeepAlive?
    ) -> Bool {
        txmSessionsLock.lock()
        defer { txmSessionsLock.unlock() }
        guard !activeTXMSessions.isEmpty || runningTXMLoopCount > 0 else { return false }
        if let adapter, let handshake {
            retiredTXMTunnels.append((adapter: adapter, handshake: handshake, rsdHeartbeat: rsdHeartbeat))
            NSLog("[TXMDebugger] 🛡️ 检测到活跃 TXM 会话 (active=%d, loops=%d)，暂留旧隧道句柄防踢断",
                  activeTXMSessions.count, runningTXMLoopCount)
        }
        return true
    }

    private func drainRetiredTXMTunnelsIfIdle() {
        var toFree: [(adapter: OpaquePointer, handshake: OpaquePointer, rsdHeartbeat: RSDDebugHeartbeatKeepAlive?)] = []
        txmSessionsLock.lock()
        if activeTXMSessions.isEmpty && runningTXMLoopCount == 0 && !retiredTXMTunnels.isEmpty {
            toFree = retiredTXMTunnels
            retiredTXMTunnels.removeAll()
        }
        txmSessionsLock.unlock()

        for item in toFree {
            item.rsdHeartbeat?.stop()
            SideFFI.rsdHandshakeFree(item.handshake)
            SideFFI.adapterFree(item.adapter)
        }
        if !toFree.isEmpty {
            NSLog("[TXMDebugger] 🧹 所有 TXM 会话已结束，已安全释放 %d 条暂留隧道", toFree.count)
        }
    }

    /// 在不持有 txmSessionsLock 的前提下调用：所有 TXM 会话空闲后停止活跃 RSD 心跳，保持 connectionLock -> txmSessionsLock 锁序
    private func stopActiveRSDHeartbeatIfTXMIdle() {
        connectionLock.lock()
        let allIdle = txmSessionsLock.withLock {
            activeTXMSessions.isEmpty && runningTXMLoopCount == 0
        }
        let activeHB: RSDDebugHeartbeatKeepAlive?
        if allIdle {
            activeHB = self.rsdDebugHeartbeat
            self.rsdDebugHeartbeat = nil
        } else {
            activeHB = nil
        }
        connectionLock.unlock()
        activeHB?.stop()
    }

    public func stopTXMDebuggerSession(pid: pid_t) {
        txmSessionsLock.lock()
        let flag = activeTXMSessions.removeValue(forKey: pid)
        txmSessionsLock.unlock()
        flag?.markStoppedAndInterrupt()
    }

    /// 启动面向 iOS 26+ TXM 多任务子进程的常驻内置调试器：
    /// 1) 连接 debug_proxy 并 attach 目标子进程 PID（支持 RSD 心跳保活与严格 Attach 校验）；
    /// 2) 响应 `brk #0xf00d` (Universal TXM 协议 x16=0/1/2)、`brk #0x68` (动态脚本)、`brk #0x69` (兼容旧版 RX 区域与探测断点)；
    /// 3) 优先从 Stop-Reply 中零往返提取寄存器，对大型池高频信号期采用滑动爆发窗口 + `vCont;S` 安全干净 Detach。
    public func startTXMDebuggerSession(pid: pid_t, pairing: PairingFile? = nil) async throws {
        guard pid > 0, pid != getpid() else {
            throw fail("TXM 内置调试器仅支持附加独立子进程 (pid=\(pid))")
        }

        let pairingFile: PairingFile
        if let pairing {
            pairingFile = pairing
        } else if let saved = await MainActor.run(body: { LCGnoixJITBridge.currentPairingFile() }) /* 缝合怪 V30 修改：配对来自双槽桥接 */ {
            pairingFile = saved
        } else {
            throw fail("未找到本地配对文件 (PairingFile)，请先在证书设置中导入配对文件")
        }

        guard let connectFn = SideFFI.debugProxyConnectRsd,
              let freeProxyFn = SideFFI.debugProxyFree,
              let cmdNewFn = SideFFI.debugserverCommandNew,
              let cmdFreeFn = SideFFI.debugserverCommandFree,
              let sendCmdFn = SideFFI.debugProxySendCommand else {
            throw fail("底层 IDevice 框架缺少 debug_proxy 调试器完整符号")
        }

        // 停止同一 PID 的旧会话（若存在），发送 0x03 并等待其干净 Detach，避免重复 vAttach 冲突
        let previousFlag: TXMDebugSessionFlag? = txmSessionsLock.withLock {
            activeTXMSessions.removeValue(forKey: pid)
        }
        if let previousFlag {
            previousFlag.markStoppedAndInterrupt()
            previousFlag.waitUntilFinished(timeout: 0.5)
        }
        let sessionFlag = TXMDebugSessionFlag(targetPID: pid)
        txmSessionsLock.withLock { activeTXMSessions[pid] = sessionFlag }

        NSLog("[TXMDebugger] 🚀 正在为多任务子进程 (PID: %d) 启动内置 TXM 调试器...", pid)
        let proxy: OpaquePointer
        do {
            proxy = try connectSubServiceWithAutoHeal(pairing: pairingFile, serviceName: "debug_proxy") { adapter, handshake, outClient in
                connectFn(adapter, handshake, outClient)
            }
        } catch {
            sessionFlag.clearProxyAndFree(nil)
            txmSessionsLock.withLock {
                if activeTXMSessions[pid] === sessionFlag {
                    activeTXMSessions.removeValue(forKey: pid)
                }
            }
            drainRetiredTXMTunnelsIfIdle()
            stopActiveRSDHeartbeatIfTXMIdle()
            throw error
        }
        sessionFlag.attachProxy(proxy)

        @Sendable func freeIDeviceCString(_ ptr: UnsafeMutablePointer<CChar>?) {
            guard let ptr else { return }
            if let fn = SideFFI.ideviceStringFree {
                fn(ptr)
            } else {
                free(ptr)
            }
        }

        // GDB RSP 命令发送封装（返回响应字符串，使用 idevice_string_free 严格释放 Rust FFI 内存）
        @Sendable func sendGDB(_ cmdStr: String) -> String? {
            guard let cmd = cmdStr.withCString({ cmdNewFn($0, nil, 0) }) else { return nil }
            defer { cmdFreeFn(cmd) }
            var outResp: UnsafeMutablePointer<CChar>?
            let err = sendCmdFn(proxy, cmd, &outResp)
            if let err {
                _ = self.ffiError(err, "GDB command failed")
                freeIDeviceCString(outResp)
                return nil
            }
            defer { freeIDeviceCString(outResp) }
            guard let outResp else { return "" }
            return String(cString: outResp)
        }

        // 1. 标准 debug_proxy 握手（连续两次 ACK + QStartNoAckMode + 关闭本地 ACK）
        let isNoAckMode = Self.performStandardDebugHandshake(proxy: proxy, sendGDB: sendGDB)

        // 2. 附加目标子进程 PID（置位 CS_DEBUGGED=1 并严格确认响应为 OK / Txx / Sxx）
        let attachCmd = String(format: "vAttach;%x", pid)
        let attachResp = sendGDB(attachCmd)
        guard Self.isConfirmedDebugAttach(attachResp) else {
            sessionFlag.clearProxyAndFree(freeProxyFn)
            txmSessionsLock.withLock {
                if activeTXMSessions[pid] === sessionFlag {
                    activeTXMSessions.removeValue(forKey: pid)
                }
            }
            drainRetiredTXMTunnelsIfIdle()
            stopActiveRSDHeartbeatIfTXMIdle()
            throw fail("TXM 调试器附加子进程未确认 (PID: \(pid), resp=\(attachResp ?? "<nil>"))")
        }
        NSLog("[TXMDebugger] ✅ 已成功附加子进程 (PID: %d)，启动 TXM brk #0xf00d / #0x68 / #0x69 常驻守护循环...", pid)
        LCV22LogWrite("TXM 已 attach 子进程 pid \(pid)，常驻守护中", category: .jit)

        // 尝试开启 QPassSignals：让 SIGPIPE/SIGALRM/SIGURG/SIGCHLD/SIGIO/SIGXCPU/SIGXFSZ/SIGVTALRM/SIGPROF/SIGWINCH/SIGINFO/SIGUSR1/SIGUSR2
        // 直接交由内核投递给客态，避免频繁停住全部线程经过调试器往返。
        if let passResp = sendGDB("QPassSignals:0d;0e;10;14;17;18;19;1a;1b;1c;1d;1e;1f"), passResp.contains("OK") {
            NSLog("[TXMDebugger] ⚡️ debugserver 已启用 QPassSignals 高频信号直通")
        }

        // 辅助：64位小端 16 进制编解码（LLDB AArch64 寄存器协议格式）
        @Sendable func decodeLE64(_ hex: String) -> UInt64? {
            let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 16 else { return nil }
            var value: UInt64 = 0
            let chars = Array(clean.prefix(16))
            for byteIdx in 0..<8 {
                let s = String(chars[byteIdx * 2 ... byteIdx * 2 + 1])
                guard let b = UInt64(s, radix: 16) else { return nil }
                value |= (b << UInt64(byteIdx * 8))
            }
            return value
        }

        @Sendable func encodeLE64(_ value: UInt64) -> String {
            var out = ""
            out.reserveCapacity(16)
            for byteIdx in 0..<8 {
                let b = UInt8((value >> UInt64(byteIdx * 8)) & 0xff)
                out += String(format: "%02x", b)
            }
            return out
        }

        @Sendable func decodeLE32(_ hex: String) -> UInt32? {
            let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.count >= 8 else { return nil }
            var value: UInt32 = 0
            let chars = Array(clean.prefix(8))
            for byteIdx in 0..<4 {
                let s = String(chars[byteIdx * 2 ... byteIdx * 2 + 1])
                guard let b = UInt32(s, radix: 16) else { return nil }
                value |= (b << UInt32(byteIdx * 8))
            }
            return value
        }

        @Sendable func extractThreadID(from stopReply: String) -> String? {
            if let range = stopReply.range(of: "thread:") {
                let rest = stopReply[range.upperBound...]
                if let semi = rest.firstIndex(of: ";") {
                    let tid = String(rest[..<semi])
                    if !tid.isEmpty { return tid }
                }
            }
            return nil
        }

        @Sendable func extractThreadSuffix(from stopReply: String) -> String {
            if let tid = extractThreadID(from: stopReply) {
                return ";thread:\(tid);"
            }
            return ""
        }

        /// 零 RTT 寄存器提取：优先直接解析 Stop-Reply 中附带的 `;00:` / `;01:` / `;10:` / `;20:` 小端寄存器值
        @Sendable func extractExpeditedRegister(_ regKey: String, from stopReply: String) -> UInt64? {
            let needle = ";\(regKey):"
            guard let range = stopReply.range(of: needle) else { return nil }
            let rest = stopReply[range.upperBound...]
            let slice = rest.firstIndex(of: ";").map { rest[..<$0] } ?? rest
            return decodeLE64(String(slice))
        }

        let noAckEnabled = isNoAckMode
        let sendRawFn = SideFFI.debugProxySendRaw
        let readRespFn = SideFFI.debugProxyReadResponse
        let readRawFn = SideFFI.debugProxyRead

        /// 流水线批量发送 `$M<pageAddr>,1:69#<cc>` 并严格回收全部 `pageCount` 帧回复：
        /// 对齐 StikDebug JSDebugSupport（每批 128 页）；遇到 GDB `E` 错误帧时记录页索引并继续读完剩余帧，
        /// 杜绝半截退出导致后续 GDB-RSP 帧流错位失步。
        @Sendable func sendPipelinedBlessBatch(
            startAddr: UInt64,
            pageCount: Int,
            txBuf: inout [UInt8]
        ) -> PipelineBlessResult {
            guard let sendRawFn, (readRespFn != nil || readRawFn != nil), pageCount > 0 else {
                return .transportError
            }
            let hexDigits: [UInt8] = [
                0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
                0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66
            ]

            txBuf.removeAll(keepingCapacity: true)
            for idx in 0..<pageCount {
                let pageAddr = startAddr &+ UInt64(idx) &* 0x4000
                let payload = String(format: "M%llx,1:69", pageAddr)
                var csum: UInt8 = 0
                txBuf.append(0x24) // '$'
                for b in payload.utf8 {
                    csum = csum &+ b
                    txBuf.append(b)
                }
                txBuf.append(0x23) // '#'
                txBuf.append(hexDigits[Int((csum >> 4) & 0x0F)])
                txBuf.append(hexDigits[Int(csum & 0x0F)])
            }

            let sendErr = txBuf.withUnsafeBufferPointer { ptr -> UnsafeMutablePointer<IdeviceFfiError>? in
                sendRawFn(proxy, ptr.baseAddress, ptr.count)
            }
            if let sendErr {
                _ = self.ffiError(sendErr, "TXM pipelined M sendRaw failed")
                return .transportError
            }

            if let readRespFn {
                var failedIndices: [Int] = []
                for idx in 0..<pageCount {
                    var outResp: UnsafeMutablePointer<CChar>?
                    let readErr = readRespFn(proxy, &outResp)
                    let respText = outResp.map { String(cString: $0) }
                    freeIDeviceCString(outResp)
                    if let readErr {
                        _ = self.ffiError(readErr, "TXM pipelined M readResponse failed")
                        return .transportError
                    }
                    if let respText {
                        if respText.hasPrefix("E") || respText.isEmpty {
                            failedIndices.append(idx)
                        }
                    } else {
                        failedIndices.append(idx)
                    }
                }
                if !failedIndices.isEmpty {
                    NSLog("[TXMDebugger] ⚠️ 流水线祝福本批有 %d/%d 页返回错误帧，将针对性单页重试", failedIndices.count, pageCount)
                    return .gdbError(failedIndices: failedIndices)
                }
                return .ok
            }

            guard let readRawFn else { return .transportError }
            var state = 0
            var completed = 0
            while completed < pageCount {
                let rem = pageCount - completed
                let minBytes: UInt
                switch state {
                case 0: minBytes = UInt(rem * 4)
                case 1: minBytes = UInt(3 + (rem - 1) * 4)
                case 2: minBytes = UInt(2 + (rem - 1) * 4)
                default: minBytes = UInt(1 + (rem - 1) * 4)
                }

                var outResp: UnsafeMutablePointer<CChar>?
                let readErr = readRawFn(proxy, max(minBytes, 1), &outResp)
                if let readErr {
                    _ = self.ffiError(readErr, "TXM pipelined M read failed")
                    freeIDeviceCString(outResp)
                    return .transportError
                }
                guard let outResp else { return .transportError }
                defer { freeIDeviceCString(outResp) }

                let chunk = String(cString: outResp)
                if chunk.isEmpty { return .transportError }
                for b in chunk.utf8 {
                    switch state {
                    case 0:
                        if b == 0x24 { state = 1 }
                    case 1:
                        if b == 0x23 { state = 2 }
                    case 2:
                        state = 3
                    default:
                        state = 0
                        completed += 1
                    }
                }
            }
            return .ok
        }

        @Sendable func blessTXMRegion(addr: UInt64, length: UInt64) -> UInt64 {
            if addr == 0 && length == 0 {
                return 0
            }
            if addr != 0 && length == 0 {
                return addr
            }

            let pageSize: UInt64 = 0x4000
            let isFreshAlloc = (addr == 0)
            var targetAddr = addr
            let startTime = CFAbsoluteTimeGetCurrent()

            if isFreshAlloc {
                let alignedLen = ((max(length, pageSize) + pageSize - 1) / pageSize) * pageSize
                let allocCmd = String(format: "_M%llx,rx", alignedLen)
                if let resp = sendGDB(allocCmd), !resp.isEmpty, !resp.hasPrefix("E"),
                   let allocated = UInt64(resp.trimmingCharacters(in: .whitespacesAndNewlines), radix: 16),
                   allocated != 0 {
                    targetAddr = allocated
                    NSLog("[TXMDebugger] 🧩 _M 分配 TXM RX 区域成功: addr=0x%llx, len=0x%llx", targetAddr, alignedLen)
                } else {
                    NSLog("[TXMDebugger] ⚠️ _M 分配 TXM RX 区域失败 (len=0x%llx)", alignedLen)
                    return 0
                }
            }

            let startPage = targetAddr & ~(pageSize - 1)
            let endByte = targetAddr &+ max(length, 1) &- 1
            let endPage = endByte & ~(pageSize - 1)
            let totalPages = Int(((endPage - startPage) / pageSize) + 1)

            // iOS 26/27 TXM 按 16 KiB (0x4000) 物理页逐页授权可执行权
            if isFreshAlloc || totalPages > 64 {
                var pageIdx = 0
                if noAckEnabled && sendRawFn != nil && (readRespFn != nil || readRawFn != nil) {
                    let batchSize = 128
                    var txBuf = [UInt8]()
                    txBuf.reserveCapacity(batchSize * 24)
                    var transportAborted = false

                    while pageIdx < totalPages {
                        if sessionFlag.isStopped {
                            NSLog("[TXMDebugger] ⏹️ 会话已停止，中止剩余 TXM 祝福 (%d/%d 页)", pageIdx, totalPages)
                            return 0
                        }
                        let count = min(batchSize, totalPages - pageIdx)
                        let batchAddr = startPage &+ UInt64(pageIdx) &* pageSize
                        switch sendPipelinedBlessBatch(startAddr: batchAddr, pageCount: count, txBuf: &txBuf) {
                        case .ok:
                            pageIdx += count
                        case .gdbError(let failedIndices):
                            for relIdx in failedIndices {
                                if sessionFlag.isStopped { return 0 }
                                let retryAddr = batchAddr &+ UInt64(relIdx) &* pageSize
                                if sendGDB(String(format: "M%llx,1:69", retryAddr)) == nil {
                                    transportAborted = true
                                    break
                                }
                            }
                            if transportAborted { return 0 }
                            pageIdx += count
                        case .transportError:
                            NSLog("[TXMDebugger] ❌ 流水线祝福底层连接中断 (%d/%d 页)，中止重试", pageIdx, totalPages)
                            return 0
                        }
                    }

                    let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                    NSLog("[TXMDebugger] ✅ TXM 全区域流水线祝福完成 (batch=%d, %d 页, %.1f ms)", batchSize, totalPages, elapsedMs)
                    return targetAddr
                }

                // 兜底：无 NoAck 或缺少 Raw 符号时逐 16 KiB 页发送 M<page>,1:69
                while pageIdx < totalPages {
                    if sessionFlag.isStopped { return 0 }
                    let pageAddr = startPage &+ UInt64(pageIdx) &* pageSize
                    if sendGDB(String(format: "M%llx,1:69", pageAddr)) == nil {
                        return 0
                    }
                    pageIdx += 1
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                NSLog("[TXMDebugger] ✅ TXM 全区域逐页祝福完成 (M-page, %d 页, %.1f ms)", totalPages, elapsedMs)
            } else {
                // 小规模已有区域（addr != 0 且 <= 64 页）：逐 16 KiB 页无损祝福（读取原字节 -> 写入 0x69 触发 TXM 授权 -> 还原原字节）
                for pageIdx in 0..<totalPages {
                    if sessionFlag.isStopped { return 0 }
                    let pageAddr = startPage &+ UInt64(pageIdx) &* pageSize
                    let origByte = sendGDB(String(format: "m%llx,1", pageAddr))?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if sendGDB(String(format: "M%llx,1:69", pageAddr)) == nil {
                        return 0
                    }
                    if let orig = origByte, orig.count == 2, !orig.hasPrefix("E"), orig.lowercased() != "69" {
                        _ = sendGDB(String(format: "M%llx,1:%@", pageAddr, orig))
                    }
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                NSLog("[TXMDebugger] ✅ TXM 已有区域无损逐页祝福完成 (%d 页, %.1f ms)", totalPages, elapsedMs)
            }

            return targetAddr
        }

        // 在正式派发循环前递增 runningTXMLoopCount，确保旧隧道和 proxy 生命周期被严格保护
        txmSessionsLock.withLock {
            runningTXMLoopCount += 1
        }

        // 3. 在独立后台守护线程持续运行调试事件循环（不阻塞主线程，子进程退出或主动停止即干净 Detach 并释放）
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer {
                sessionFlag.clearProxyAndFree(freeProxyFn)
                if let self {
                    self.txmSessionsLock.withLock {
                        if self.activeTXMSessions[pid] === sessionFlag {
                            self.activeTXMSessions.removeValue(forKey: pid)
                        }
                        self.runningTXMLoopCount = max(0, self.runningTXMLoopCount - 1)
                    }
                    self.drainRetiredTXMTunnelsIfIdle()
                    self.stopActiveRSDHeartbeatIfTXMIdle()
                }
                NSLog("[TXMDebugger] ⏹️ 内置 TXM 调试器会话已结束 (PID: %d)", pid)
            }

            // 若在 vAttach 期间已收到 stopTXMDebuggerSession，直接优雅 Detach 后退出，防止子进程永久停在 SIGSTOP
            if sessionFlag.isStopped {
                _ = sendGDB("D")
                return
            }

            var nextResumeCmd = "c"
            var lastFaultKey = ""
            var repeatedFaultCount = 0
            var lastUnknownBrkPC: UInt64 = 0
            var repeatedUnknownBrkCount = 0
            var lastLargeTXMAllocTime: CFAbsoluteTime = 0
            var recentRuntimeSignalTimestamps: [CFAbsoluteTime] = []
            var pendingAutoDetachViaStep = false
            var pendingAutoDetachViaInterrupt = false
            var lastAutoDetachInterruptTime: CFAbsoluteTime = 0
            var lastStepSigHex = ""
            var lastStepTID: String? = nil
            var continuesWithSignal = true
            var lazyScriptRuntime: TXMLazyScriptRuntime? = nil

            func makeScriptRuntimeIfNeeded() -> TXMLazyScriptRuntime {
                if let existing = lazyScriptRuntime {
                    return existing
                }
                let rt = TXMLazyScriptRuntime(
                    pid: pid,
                    hasTXM: ProcessInfo.processInfo.gnoixHasTXM,
                    sendGDB: sendGDB,
                    blessRegion: blessTXMRegion
                )
                lazyScriptRuntime = rt
                return rt
            }

            while true {
                guard sessionFlag.enterContinueWaitIfNotStopped() else {
                    _ = sendGDB("D")
                    NSLog("[TXMDebugger] 🔌 会话已标记停止，干净 Detach 子进程 (PID: %d)", pid)
                    break
                }
                let replyOpt = sendGDB(nextResumeCmd)
                sessionFlag.setInContinueWait(false)
                let currentResumeCmd = nextResumeCmd
                nextResumeCmd = "c"

                guard let reply = replyOpt, !reply.isEmpty else {
                    break
                }

                // 若是被 stopTXMDebuggerSession 唤醒，主动发 D 干净脱离后再退出
                if sessionFlag.isStopped {
                    if !reply.hasPrefix("W") && !reply.hasPrefix("X") {
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🔌 收到主动停止指令，已干净 Detach 子进程 (PID: %d)", pid)
                    }
                    break
                }

                // 子进程退出或终止 (Wxx / Xxx)
                if reply.hasPrefix("W") || reply.hasPrefix("X") {
                    NSLog("[TXMDebugger] 子进程已退出 (PID: %d, reply=%@)", pid, reply)
                    break
                }

                if reply.hasPrefix("E") {
                    if pendingAutoDetachViaStep, currentResumeCmd.hasPrefix("vCont;S") {
                        // 设备端不支持单步带信号时平滑降级为 vCont;C + 0x03 安全空窗 Detach
                        pendingAutoDetachViaStep = false
                        pendingAutoDetachViaInterrupt = true
                        let fallbackResume = lastStepTID.map { "vCont;C\(lastStepSigHex):\($0);c" } ?? ("C" + lastStepSigHex)
                        nextResumeCmd = fallbackResume
                        let now = CFAbsoluteTimeGetCurrent()
                        if (now - lastAutoDetachInterruptTime) >= 0.25 {
                            lastAutoDetachInterruptTime = now
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                                sessionFlag.sendInterruptByteIfWaiting()
                            }
                        }
                        continue
                    }
                    break
                }

                // 解析 T<AA> / S<AA> 信号编号（例如 05=SIGTRAP, 0b=SIGSEGV, 0a=SIGBUS, 1e=SIGUSR1, 0e=SIGALRM）
                var sigHex = ""
                if (reply.hasPrefix("T") || reply.hasPrefix("S")), reply.count >= 3 {
                    let sIdx = reply.index(reply.startIndex, offsetBy: 1)
                    let eIdx = reply.index(reply.startIndex, offsetBy: 3)
                    sigHex = String(reply[sIdx..<eIdx]).lowercased()
                }

                // 非 SIGTRAP (05) 信号：
                // QEMU TCG 自修改代码页保护、Unity BoehmGC 线程同步及 Android ART 空指针检查高度依赖客态 sigaction 处理器！
                // 必须使用 `vCont;C<sig>:<tid>;c` 将信号精准投递给触发线程并恢复所有其他线程。
                if sigHex != "05" {
                    if sigHex == "11" || sigHex == "02" || sigHex.isEmpty {
                        // SIGSTOP (11) / SIGINT (02) 为调试器自身 0x03 中断，无任何待投递的客态业务信号
                        if pendingAutoDetachViaInterrupt || pendingAutoDetachViaStep {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🚀 大型 TXM 区域已就绪且子进程进入高频运行信号期，已在安全空窗期自动干净 Detach (PID: %d)", pid)
                            break
                        }
                        nextResumeCmd = "c"
                        continue
                    }

                    let tid = extractThreadID(from: reply)
                    let resumeWithSignal = tid.map { "vCont;C\(sigHex):\($0);c" } ?? ("C" + sigHex)

                    let crashOrFaultSignals: Set<String> = ["04", "06", "0a", "0b"]
                    if !crashOrFaultSignals.contains(sigHex) {
                        // 大型 TXM 池就绪 2 秒后，在 1.0 秒滑动爆发窗口内累计 >= 8 次运行时信号才判定进入高频运行期
                        let now = CFAbsoluteTimeGetCurrent()
                        if lastLargeTXMAllocTime > 0, (now - lastLargeTXMAllocTime) > 2.0 {
                            recentRuntimeSignalTimestamps.append(now)
                            recentRuntimeSignalTimestamps.removeAll { (now - $0) > 1.0 }
                            if recentRuntimeSignalTimestamps.count >= 8 {
                                if let tid {
                                    // 优先使用 vCont;S<sig>:<tid> 单步投递当前信号后在 T05 同线程干净 Detach，零跨线程 0x03 竞争
                                    pendingAutoDetachViaStep = true
                                    lastStepSigHex = sigHex
                                    lastStepTID = tid
                                    nextResumeCmd = "vCont;S\(sigHex):\(tid)"
                                    continue
                                } else {
                                    pendingAutoDetachViaInterrupt = true
                                    if (now - lastAutoDetachInterruptTime) >= 0.25 {
                                        lastAutoDetachInterruptTime = now
                                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.15) {
                                            sessionFlag.sendInterruptByteIfWaiting()
                                        }
                                    }
                                }
                            }
                        }
                        nextResumeCmd = resumeWithSignal
                        continue
                    }

                    let threadSuffix = tid.map { ";thread:\($0);" } ?? ""
                    let faultPC = extractExpeditedRegister("20", from: reply)
                        ?? sendGDB("p20" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    let faultKey = "\(sigHex)@\(threadSuffix):\(String(format: "%llx", faultPC))"
                    if faultKey == lastFaultKey {
                        repeatedFaultCount += 1
                    } else {
                        lastFaultKey = faultKey
                        repeatedFaultCount = 1
                    }

                    if repeatedFaultCount == 1 || repeatedFaultCount == 16 {
                        NSLog("[TXMDebugger] 📡 透传子进程信号 %@ (PID: %d, pc=0x%llx, count=%d, reply=%@)",
                              resumeWithSignal, pid, faultPC, repeatedFaultCount, String(reply.prefix(64)))
                    }
                    if repeatedFaultCount > 24 && (sigHex == "0b" || sigHex == "0a" || sigHex == "04" || sigHex == "06") {
                        NSLog("[TXMDebugger] ❌ 子进程在 pc=0x%llx 处连续触发不可恢复致命信号 0x%@ (%d 次)，安全脱离调试会话",
                              faultPC, sigHex, repeatedFaultCount)
                        _ = sendGDB("D")
                        break
                    }

                    nextResumeCmd = resumeWithSignal
                    continue
                }

                repeatedFaultCount = 0
                lastFaultKey = ""
                pendingAutoDetachViaInterrupt = false

                let tid = extractThreadID(from: reply)
                let threadSuffix = tid.map { ";thread:\($0);" } ?? ""
                let pcValue = extractExpeditedRegister("20", from: reply)
                    ?? sendGDB("p20" + threadSuffix).flatMap(decodeLE64)
                guard let pc = pcValue, pc > 0 else {
                    pendingAutoDetachViaStep = false
                    continue
                }

                // 读取当前 PC 处 4 字节 ARM64 指令，识别是否为 TXM 协同断点
                guard let insnHex = sendGDB(String(format: "m%llx,4", pc)),
                      let insn = decodeLE32(insnHex) else {
                    if pendingAutoDetachViaStep {
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🚀 大型 TXM 区域已就绪且子进程进入高频运行信号期，已在单步安全空窗期自动干净 Detach (PID: %d)", pid)
                        break
                    }
                    continue
                }

                let isBrkInsn = (insn & 0xffe0001f) == 0xd4200000
                if pendingAutoDetachViaStep {
                    pendingAutoDetachViaStep = false
                    if !isBrkInsn {
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🚀 大型 TXM 区域已就绪且子进程进入高频运行信号期，已在单步安全空窗期自动干净 Detach (PID: %d)", pid)
                        break
                    }
                }

                // 任意 brk 到达均刷新信号爆发统计
                if isBrkInsn {
                    recentRuntimeSignalTimestamps.removeAll(keepingCapacity: true)
                }

                // ARM64 brk #imm16 编码: 0xd4200000 | (imm16 << 5)
                // brk #0xf00d -> 0xd43e01a0 ; brk #0x68 -> 0xd4200d00 ; brk #0x69 -> 0xd4200d20
                if insn == 0xd43e01a0 {
                    let x16 = extractExpeditedRegister("10", from: reply)
                        ?? sendGDB("p10" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    if x16 == 0 {
                        // JIT26Detach: 跳过 brk 指令并干净 Detach
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        _ = sendGDB("D")
                        NSLog("[TXMDebugger] 🔌 收到子进程 JIT26Detach (x16=0)，已安全断开调试器 (PID: %d)", pid)
                        break
                    } else if x16 == 1 {
                        // JIT26PrepareRegion: x0=address, x1=length
                        let reqAddr = extractExpeditedRegister("00", from: reply)
                            ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let reqLen = extractExpeditedRegister("01", from: reply)
                            ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let resultAddr = blessTXMRegion(addr: reqAddr, length: reqLen)
                        if sessionFlag.isStopped {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🔌 祝福过程收到停止信号，已干净 Detach 子进程 (PID: %d)", pid)
                            break
                        }
                        _ = sendGDB("P0=" + encodeLE64(resultAddr) + threadSuffix)
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        if reqAddr == 0 && reqLen >= (256 * 1024 * 1024) && resultAddr != 0 {
                            lastLargeTXMAllocTime = CFAbsoluteTimeGetCurrent()
                            recentRuntimeSignalTimestamps.removeAll(keepingCapacity: true)
                        }
                        NSLog("[TXMDebugger] ⚡️ 已响应 brk #0xf00d (x16=1): req=0x%llx len=0x%llx -> res=0x%llx", reqAddr, reqLen, resultAddr)
                    } else if x16 == 2 {
                        // BreakSendJITScript: x0=scriptPtr, x1=scriptLen
                        let reqAddr = extractExpeditedRegister("00", from: reply)
                            ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let reqLen = extractExpeditedRegister("01", from: reply)
                            ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        let rt = makeScriptRuntimeIfNeeded()
                        let outcome = rt.executeScriptAt(
                            address: reqAddr,
                            length: reqLen,
                            tid: tid ?? "",
                            pc: pc,
                            x0: reqAddr,
                            x1: reqLen,
                            x16: x16
                        )
                        continuesWithSignal = outcome.continuesWithSignal
                        if outcome.detached {
                            NSLog("[TXMDebugger] 🔌 动态 JS 脚本触发 Detach (PID: %d)", pid)
                            break
                        }
                    } else if let rt = lazyScriptRuntime, rt.hasCommand(x16) {
                        let reqAddr = extractExpeditedRegister("00", from: reply)
                            ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let reqLen = extractExpeditedRegister("01", from: reply)
                            ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        let outcome = rt.dispatchHandler(
                            isLegacy: false,
                            code: x16,
                            stopReply: reply,
                            tid: tid ?? "",
                            pc: pc,
                            x0: reqAddr,
                            x1: reqLen,
                            x16: x16
                        )
                        continuesWithSignal = outcome.continuesWithSignal
                        if outcome.detached {
                            NSLog("[TXMDebugger] 🔌 自定义 JS 指令 x16=0x%llx 触发 Detach (PID: %d)", x16, pid)
                            break
                        }
                    } else {
                        // 其他未知指令码：安全跳过 brk 避免子进程死锁
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                    }
                } else if insn == 0xd4200d00 {
                    // brk #0x68: 等价于 BreakSendJITScript
                    let reqAddr = extractExpeditedRegister("00", from: reply)
                        ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    let reqLen = extractExpeditedRegister("01", from: reply)
                        ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    let x16 = extractExpeditedRegister("10", from: reply)
                        ?? sendGDB("p10" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                    let rt = makeScriptRuntimeIfNeeded()
                    let outcome = rt.executeScriptAt(
                        address: reqAddr,
                        length: reqLen,
                        tid: tid ?? "",
                        pc: pc,
                        x0: reqAddr,
                        x1: reqLen,
                        x16: x16
                    )
                    continuesWithSignal = outcome.continuesWithSignal
                    if outcome.detached {
                        NSLog("[TXMDebugger] 🔌 brk #0x68 动态脚本触发 Detach (PID: %d)", pid)
                        break
                    }
                } else if insn == 0xd4200d20 {
                    // brk #0x69: 若脚本注册了 legacyCommands[0x69] 则优先执行；
                    // 否则智能区分老式 RX 区域请求（如 MeloNX/旧版模拟器）与纯探测断点。
                    let reqAddr = extractExpeditedRegister("00", from: reply)
                        ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    let reqLen = extractExpeditedRegister("01", from: reply)
                        ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                        ?? 0
                    if let rt = lazyScriptRuntime, rt.hasLegacyCommand(0x69) {
                        let x16 = extractExpeditedRegister("10", from: reply)
                            ?? sendGDB("p10" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        let outcome = rt.dispatchHandler(
                            isLegacy: true,
                            code: 0x69,
                            stopReply: reply,
                            tid: tid ?? "",
                            pc: pc,
                            x0: reqAddr,
                            x1: reqLen,
                            x16: x16
                        )
                        continuesWithSignal = outcome.continuesWithSignal
                        if outcome.detached { break }
                    } else if reqAddr >= 0x1_0000_0000 && reqAddr < 0x80_0000_0000 && (reqAddr & 0x3fff) == 0 &&
                              reqLen >= 0x4000 && reqLen <= 0x8000_0000 && (reqLen & 0x3fff) == 0,
                              let regionInfo = sendGDB(String(format: "qMemoryRegionInfo:%llx", reqAddr)),
                              !regionInfo.contains("error:"),
                              regionInfo.range(of: #"permissions:[^\n;]*x"#, options: .regularExpression) != nil {
                        let resultAddr = blessTXMRegion(addr: reqAddr, length: reqLen)
                        if sessionFlag.isStopped {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🔌 brk #0x69 祝福过程收到停止信号，已干净 Detach (PID: %d)", pid)
                            break
                        }
                        _ = sendGDB("P0=" + encodeLE64(resultAddr) + threadSuffix)
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        NSLog("[TXMDebugger] ⚡️ 已兼容响应老式 brk #0x69 RX 祝福: addr=0x%llx len=0x%llx -> res=0x%llx", reqAddr, reqLen, resultAddr)
                    } else if reqAddr >= 0x4000 && reqAddr <= 0x4000_0000 && (reqAddr & 0x3fff) == 0 {
                        // OpenJDK 21 BreakGetJITMapping(size_t bytes): x0 传入页对齐字节数 (16KB ~ 1GB)，返回已祝福 RX 镜像起始地址。
                        let resultAddr = blessTXMRegion(addr: 0, length: reqAddr)
                        if sessionFlag.isStopped {
                            _ = sendGDB("D")
                            NSLog("[TXMDebugger] 🔌 brk #0x69 OpenJDK 分配过程收到停止信号，已干净 Detach (PID: %d)", pid)
                            break
                        }
                        _ = sendGDB("P0=" + encodeLE64(resultAddr) + threadSuffix)
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        NSLog("[TXMDebugger] ⚡️ 已响应 OpenJDK brk #0x69 TXM RX 分配: size=0x%llx -> addr=0x%llx", reqAddr, resultAddr)
                    } else {
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        NSLog("[TXMDebugger] ⚡️ 已响应 brk #0x69 探测断点 (pc=0x%llx -> +4)", pc)
                    }
                } else if isBrkInsn {
                    let brkImm = UInt64((insn >> 5) & 0xFFFF)
                    if let rt = lazyScriptRuntime, rt.hasLegacyCommand(brkImm) {
                        let reqAddr = extractExpeditedRegister("00", from: reply)
                            ?? sendGDB("p0" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let reqLen = extractExpeditedRegister("01", from: reply)
                            ?? sendGDB("p1" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        let x16 = extractExpeditedRegister("10", from: reply)
                            ?? sendGDB("p10" + threadSuffix).flatMap(decodeLE64)
                            ?? 0
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        let outcome = rt.dispatchHandler(
                            isLegacy: true,
                            code: brkImm,
                            stopReply: reply,
                            tid: tid ?? "",
                            pc: pc,
                            x0: reqAddr,
                            x1: reqLen,
                            x16: x16
                        )
                        continuesWithSignal = outcome.continuesWithSignal
                        if outcome.detached { break }
                    } else if brkImm == 0x1 || (brkImm & 0xfff0) == 0xc470 {
                        // __builtin_trap / Swift fatalError (brk #0x1) 或 ARM64e PAC 校验失败：
                        // 属于不可恢复致命陷阱，绝不能原地 pc+4 跳过造成死循环刷屏，应干净脱离交由系统结束进程。
                        NSLog("[TXMDebugger] ❌ 子进程命中致命陷阱 brk #0x%llx (PID: %d, pc=0x%llx)，干净脱离调试会话", brkImm, pid, pc)
                        _ = sendGDB("D")
                        break
                    } else {
                        if pc == lastUnknownBrkPC {
                            repeatedUnknownBrkCount += 1
                        } else {
                            lastUnknownBrkPC = pc
                            repeatedUnknownBrkCount = 1
                        }
                        if repeatedUnknownBrkCount >= 3 {
                            NSLog("[TXMDebugger] ❌ 子进程在 pc=0x%llx 处重复命中未知 brk #0x%llx (%d 次)，停止跳过并干净脱离 (PID: %d)", pc, brkImm, repeatedUnknownBrkCount, pid)
                            _ = sendGDB("D")
                            break
                        }
                        _ = sendGDB("P20=" + encodeLE64(pc &+ 4) + threadSuffix)
                        NSLog("[TXMDebugger] ⚠️ 跳过未知 brk #0x%llx 指令 0x%08x (pc=0x%llx -> +4)", brkImm, insn, pc)
                    }
                } else {
                    if continuesWithSignal {
                        nextResumeCmd = tid.map { "vCont;C05:\($0);c" } ?? "C05"
                    } else {
                        nextResumeCmd = "c"
                    }
                }
            }
        }
    }
}

// MARK: - 对齐 SideStore：Bonjour 动态 RemotePairing 端口自动发现器 (强制绑定主线程 RunLoop.main)

public final class RemotePairingPortDiscoverer: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    public static let shared = RemotePairingPortDiscoverer()
    private var browser: NetServiceBrowser?
    private var remotedBrowser: NetServiceBrowser?
    private var activeServices: [NetService] = []
    private let lock = NSLock()
    private var _discoveredPorts: [UInt16] = []
    private var isStarted = false
    
    public var discoveredPort: UInt16? {
        lock.lock()
        defer { lock.unlock() }
        if let first = _discoveredPorts.first {
            return first
        }
        if let cached = UserDefaults.standard.value(forKey: "DiscoveredRemotePairingPort") as? Int, cached > 0 {
            return UInt16(cached)
        }
        return nil
    }
    
    public var allDiscoveredPorts: [UInt16] {
        lock.lock()
        defer { lock.unlock() }
        return _discoveredPorts
    }
    
    public func recordDiscoveredPort(_ port: UInt16) {
        guard port > 0 else { return }
        lock.lock()
        _discoveredPorts.removeAll { $0 == port }
        _discoveredPorts.insert(port, at: 0)
        lock.unlock()
        UserDefaults.standard.set(Int(port), forKey: "DiscoveredRemotePairingPort")
        
        // 发现有效端口后延时安全停止 Bonjour 探测，彻底避免后台 RunLoop 句柄累积导致发热与卡死
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.stopBrowsers()
        }
    }
    
    public func stopBrowsers() {
        self.browser?.stop()
        self.browser?.delegate = nil
        self.browser = nil
        self.remotedBrowser?.stop()
        self.remotedBrowser?.delegate = nil
        self.remotedBrowser = nil
        
        lock.lock()
        for s in activeServices {
            s.stop()
            s.delegate = nil
            s.remove(from: .main, forMode: .common)
        }
        activeServices.removeAll()
        isStarted = false
        lock.unlock()
    }
    
    public func start() {
        let block = { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let alreadyStarted = self.isStarted
            self.isStarted = true
            self.lock.unlock()
            guard !alreadyStarted else { return }
            self.startBrowsersOnMainRunLoop()
        }
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
    
    public func invalidateAndRefresh() {
        lock.lock()
        _discoveredPorts.removeAll()
        isStarted = false
        lock.unlock()

        let refreshBlock = { [weak self] in
            guard let self else { return }
            self.stopBrowsers()
            self.start()
        }
        if Thread.isMainThread {
            refreshBlock()
        } else {
            DispatchQueue.main.async(execute: refreshBlock)
        }
    }

    private func startBrowsersOnMainRunLoop() {
        // 先断开旧浏览器 delegate 再 stop，避免已停止实例的延迟回调重复记录端口/二次 stop。
        self.browser?.delegate = nil
        self.browser?.stop()
        self.remotedBrowser?.delegate = nil
        self.remotedBrowser?.stop()
        
        let b1 = NetServiceBrowser()
        b1.includesPeerToPeer = true
        b1.delegate = self
        b1.schedule(in: .main, forMode: .common)
        b1.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        self.browser = b1
        
        let b2 = NetServiceBrowser()
        b2.includesPeerToPeer = true
        b2.delegate = self
        b2.schedule(in: .main, forMode: .common)
        b2.searchForServices(ofType: "_remoted._tcp.", inDomain: "local.")
        self.remotedBrowser = b2
        
        NSLog("[RemotePairingDiscoverer] 🚀 已在主线程 RunLoop 启动 Bonjour 动态服务探测 (_remotepairing._tcp / _remoted._tcp)")
    }
    
    /// 当后台连接线程发现尚未拿到实时 Bonjour 端口时，主动触发主线程刷新并等待最多 timeout 秒
    public func waitForDiscoveryIfNeeded(timeout: TimeInterval = 1.0) {
        if !allDiscoveredPorts.isEmpty { return }
        DispatchQueue.main.async { [weak self] in
            // 统一走 start() 幂等检查，已有浏览器运行时不再重复创建一套。
            self?.start()
        }
        guard !Thread.isMainThread else { return }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !allDiscoveredPorts.isEmpty {
                break
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
    }
    
    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        NSLog("[RemotePairingDiscoverer] 🔍 发现 RemotePairing 服务: %@ (%@), 正在解析端口...", service.name, service.type)
        service.includesPeerToPeer = true
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 4.0)
        lock.lock()
        activeServices.append(service)
        lock.unlock()
    }
    
    public func netServiceDidResolveAddress(_ sender: NetService) {
        if sender.port > 0 {
            let port = UInt16(sender.port)
            recordDiscoveredPort(port)
            NSLog("[RemotePairingDiscoverer] 🎉 成功通过 Bonjour 解析到动态 RemotePairing 端口: %d (服务: %@)", port, sender.name)
        }
        cleanupService(sender)
    }
    
    public func netService(_ sender: NetService, didNotResolve errorDict: [String : NSNumber]) {
        NSLog("[RemotePairingDiscoverer] ⚠️ RemotePairing 端口解析未成功: %@", errorDict)
        cleanupService(sender)
    }
    
    private func cleanupService(_ sender: NetService) {
        sender.stop()
        sender.delegate = nil
        sender.remove(from: .main, forMode: .common)
        lock.lock()
        activeServices.removeAll { $0 === sender }
        lock.unlock()
    }
}

/// 回答 lockdownd 的 `Marco` 并回 `Polo`。
///
/// loopback VPN 过来的连接会被 lockdownd 当作网络 host；没有 heartbeat 时，
/// CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被挂断（SideInstaller / StikDebug /
/// Feather / minimuxer 都保持同样的 heartbeat）。iOS 每个 pairing 只保留一个 heartbeat，
/// 因此新连接建立前必须先停掉旧的。
final class LockdownHeartbeat {
    private let client: OpaquePointer
    let deviceIP: String
    private let lock = NSLock()
    private var stopped = false
    private var answered = false
    private var alive = true
    private var thread: Thread?
    var onUnexpectedExit: (() -> Void)?

    /// 当前心跳线程是否仍在正常运行
    var isAlive: Bool {
        lock.lock(); defer { lock.unlock() }
        return alive
    }

    /// idevice 的 `IdeviceError::Heartbeat` 错误码；subCode 1 表示设备即将休眠，2 表示 Marco 迟到。
    private static let heartbeatErrorCode: Int32 = 100

    init(client: OpaquePointer, deviceIP: String) {
        self.client = client
        self.deviceIP = deviceIP
        // 强引用 self：线程必须在退出前执行 run() 的 defer，把 heartbeat client 释放掉。
        let t = Thread { [self] in run() }
        t.name = "gnoix.lockdown.heartbeat"
        t.qualityOfService = .userInitiated
        self.thread = t
        t.start()
    }

    func waitUntilAnswered(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let ok = answered
            let isStopped = stopped
            lock.unlock()
            if ok { return true }
            if isStopped { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        lock.lock()
        let ok = answered
        lock.unlock()
        return ok
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func run() {
        var unexpectedExit = false
        defer {
            SideFFI.heartbeatClientFree?(client)
            lock.lock()
            alive = false
            let callback = unexpectedExit ? onUnexpectedExit : nil
            lock.unlock()
            if let callback {
                DispatchQueue.global(qos: .utility).async(execute: callback)
            }
        }
        var wait: UInt64 = 15
        while !isStopped {
            var interval: UInt64 = 0
            if let err = SideFFI.heartbeatGetMarco?(client, wait, &interval) {
                let code = err.pointee.code
                let subCode = err.pointee.sub_code
                SideFFI.ideviceErrorFree?(err)
                if isStopped { return }
                if code == Self.heartbeatErrorCode {
                    // 设备休眠或 Marco 迟到：继续等待，不结束 heartbeat。
                    continue
                }
                NSLog("[SideRemoteInstaller] lockdownd heartbeat 结束 (%@, code=%d, sub=%d)", deviceIP, code, subCode)
                unexpectedExit = true
                return
            }
            if isStopped { return }
            if let err = SideFFI.heartbeatSendPolo?(client) {
                let code = err.pointee.code
                SideFFI.ideviceErrorFree?(err)
                NSLog("[SideRemoteInstaller] lockdownd heartbeat Polo 发送失败 (code=%d)", code)
                unexpectedExit = true
                return
            }
            wait = interval + 5
            lock.lock()
            let firstAnswer = !answered
            answered = true
            lock.unlock()
            if firstAnswer {
                NSLog("[SideRemoteInstaller] lockdownd heartbeat 已应答 (%@，间隔 %llu 秒)", deviceIP, interval)
            }
        }
    }
}

/// RemotePairing RSD 调试通道保活器（对齐 StikDebug DebugHeartbeatKeepAlive）：
/// 在常驻 TXM 调试期间以 2~3 秒高频节奏响应 Marco/Polo，避免空闲后系统挂断 CDTunnel。
final class RSDDebugHeartbeatKeepAlive {
    private static let defaultInterval: UInt64 = 2
    private static let maxInterval: UInt64 = 3
    private static let heartbeatErrorCode: Int32 = 100

    private let client: OpaquePointer
    private let lock = NSLock()
    private let stoppedSemaphore = DispatchSemaphore(value: 0)
    private var stopRequested = false
    private var thread: Thread?

    init(client: OpaquePointer) {
        self.client = client
        let t = Thread { [self] in run() }
        t.name = "gnoix.txm.rsd.heartbeat"
        t.qualityOfService = .utility
        self.thread = t
        t.start()
    }

    func stop() {
        lock.lock()
        let alreadyStopped = stopRequested
        stopRequested = true
        lock.unlock()
        if !alreadyStopped {
            _ = stoppedSemaphore.wait(timeout: .now() + .seconds(Int(Self.maxInterval + 1)))
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    private static func isFatalHeartbeatError(code: Int32, msg: String) -> Bool {
        let lower = msg.lowercased()
        let fatalPatterns = [
            "eof",
            "broken pipe",
            "brokenpipe",
            "channel closed",
            "connection reset",
            "connectionreset",
            "connection aborted",
            "connectionaborted",
            "not connected",
            "notconnected",
            "unexpectedeof",
            "pipe"
        ]
        if fatalPatterns.contains(where: { lower.contains($0) }) {
            return true
        }
        // idevice FFI Socket(...) 错误（code == 1）只要不是超时或可重试中断，均视为底层隧道已断开
        if (code == 1 || lower.contains("socket("))
            && !lower.contains("timedout")
            && !lower.contains("timeout")
            && !lower.contains("wouldblock")
            && !lower.contains("interrupted") {
            return true
        }
        return false
    }

    private func run() {
        defer {
            SideFFI.heartbeatClientFree?(client)
            stoppedSemaphore.signal()
        }

        var interval = Self.defaultInterval
        var consecutiveErrors = 0
        while !isStopped {
            var suggestedInterval: UInt64 = 0
            if let err = SideFFI.heartbeatGetMarco?(client, interval, &suggestedInterval) {
                let rawAddr = UInt(bitPattern: err)
                var code: Int32 = 0
                var subCode: Int32 = 0
                var msg = ""
                if rawAddr >= 0x100000000 {
                    code = err.pointee.code
                    subCode = err.pointee.sub_code
                    msg = err.pointee.message.flatMap { String(validatingUTF8: $0) } ?? ""
                    SideFFI.ideviceErrorFree?(err)
                }

                if isStopped { break }
                if msg.contains("HeartbeatSleepyTime") || (code == Self.heartbeatErrorCode && subCode == 1) {
                    NSLog("[TXMDebugger] 💓 RSD 心跳收到 SleepyTime，优雅结束")
                    break
                }
                if msg.contains("HeartbeatTimeout") || (code == Self.heartbeatErrorCode && subCode == 2) {
                    consecutiveErrors = 0
                    interval = Self.defaultInterval
                    continue
                }
                if Self.isFatalHeartbeatError(code: code, msg: msg) {
                    NSLog("[TXMDebugger] 💓 RSD 心跳连接已关闭 (%@)", msg)
                    break
                }
                consecutiveErrors += 1
                NSLog("[TXMDebugger] ⚠️ RSD 心跳告警 (code=%d, sub=%d): %@", code, subCode, msg)
                if consecutiveErrors >= 3 {
                    NSLog("[TXMDebugger] 💓 RSD 心跳连续异常 %d 次，主动退出保活循环", consecutiveErrors)
                    break
                }
                interval = Self.defaultInterval
                Thread.sleep(forTimeInterval: 0.25)
                continue
            }

            if isStopped { break }
            consecutiveErrors = 0
            interval = min(max(suggestedInterval, 1), Self.maxInterval)

            if let err = SideFFI.heartbeatSendPolo?(client) {
                var code: Int32 = 0
                var msg = ""
                if UInt(bitPattern: err) >= 0x100000000 {
                    code = err.pointee.code
                    msg = err.pointee.message.flatMap { String(validatingUTF8: $0) } ?? ""
                    SideFFI.ideviceErrorFree?(err)
                }
                if isStopped { break }
                if Self.isFatalHeartbeatError(code: code, msg: msg) {
                    NSLog("[TXMDebugger] 💓 RSD 心跳 Polo 发送时连接已关闭 (%@)", msg)
                    break
                }
                consecutiveErrors += 1
                NSLog("[TXMDebugger] ⚠️ RSD 心跳 Polo 发送失败 (code=%d): %@", code, msg)
                if consecutiveErrors >= 3 {
                    NSLog("[TXMDebugger] 💓 RSD 心跳 Polo 连续失败 %d 次，主动退出保活循环", consecutiveErrors)
                    break
                }
                interval = Self.defaultInterval
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
    }
}

/// 懒加载 JS 协同调试运行时（对齐 StikDebug universal.js / RunJSView）：
/// 仅在客态主动触发 `brk #0x68` 或 `brk #0xf00d (x16 == 2)` 注入自定义 JIT 脚本时才初始化 JSContext。
final class TXMLazyScriptRuntime {
    struct Outcome {
        let continuesWithSignal: Bool
        let detached: Bool
    }

    private let pid: pid_t
    private let sendGDB: (String) -> String?
    private let blessRegion: (UInt64, UInt64) -> UInt64
    private let context: JSContext
    private var didSendDetachOK = false

    init(
        pid: pid_t,
        hasTXM: Bool,
        sendGDB: @escaping (String) -> String?,
        blessRegion: @escaping (UInt64, UInt64) -> UInt64
    ) {
        self.pid = pid
        self.sendGDB = sendGDB
        self.blessRegion = blessRegion

        let ctx = JSContext()!
        self.context = ctx

        let getPidFn: @convention(block) () -> Int = { [pid] in
            Int(pid)
        }
        let sendCommandFn: @convention(block) (String?) -> String = { [weak self] cmd in
            guard let self, let cmd else { return "" }
            let resp = self.sendGDB(cmd) ?? ""
            if cmd == "D", resp == "OK" {
                self.didSendDetachOK = true
            }
            return resp
        }
        let prepareHexFn: @convention(block) (String?, String?) -> String = { [weak self] addrHex, lenHex in
            guard let self,
                  let addrHex, let lenHex,
                  let addr = UInt64(addrHex, radix: 16),
                  let len = UInt64(lenHex, radix: 16) else {
                return ""
            }
            let res = self.blessRegion(addr, len)
            return res != 0 ? "OK" : ""
        }
        let logFn: @convention(block) (String?) -> Void = { msg in
            if let msg {
                NSLog("[TXMDebugger-JS] %@", msg)
            }
        }
        let hasTXMFn: @convention(block) () -> Bool = {
            hasTXM
        }

        ctx.setObject(getPidFn, forKeyedSubscript: "get_pid" as NSString)
        ctx.setObject(sendCommandFn, forKeyedSubscript: "send_command" as NSString)
        ctx.setObject(prepareHexFn, forKeyedSubscript: "__gnoix_prepare_memory_region_hex" as NSString)
        ctx.setObject(logFn, forKeyedSubscript: "log" as NSString)
        ctx.setObject(hasTXMFn, forKeyedSubscript: "hasTXM" as NSString)

        let prelude = """
        var commands = {};
        var legacyCommands = {};
        var continuesWithSignal = true;
        var detached = false;
        var tid = "";
        var pc = 0n;
        var x0 = 0n;
        var x1 = 0n;
        var x16 = 0n;
        function prepare_memory_region(addr, len) {
            const a = (typeof addr === 'bigint') ? addr.toString(16) : BigInt(addr).toString(16);
            const l = (typeof len === 'bigint') ? len.toString(16) : BigInt(len).toString(16);
            return __gnoix_prepare_memory_region_hex(a, l);
        }
        function littleEndianHexStringToNumber(hexStr) {
            const bytes = [];
            for (let i = 0; i < hexStr.length; i += 2) {
                bytes.push(parseInt(hexStr.substr(i, 2), 16));
            }
            let num = 0n;
            for (let i = Math.min(bytes.length, 8) - 1; i >= 0; i--) {
                num = (num << 8n) | BigInt(bytes[i]);
            }
            return num;
        }
        function numberToLittleEndianHexString(num) {
            let v = BigInt(num);
            const bytes = [];
            for (let i = 0; i < 8; i++) {
                bytes.push(Number(v & 0xFFn));
                v >>= 8n;
            }
            return bytes.map(b => b.toString(16).padStart(2, '0')).join('');
        }
        function littleEndianHexToU32(hexStr) {
            const m = hexStr.match(/../g);
            return m ? parseInt(m.reverse().join(''), 16) : 0;
        }
        function extractBrkImmediate(u32) {
            return (u32 >> 5) & 0xFFFF;
        }
        function hexToAscii(hexStr) {
            let str = '';
            for (let i = 0; i < hexStr.length; i += 2) {
                const byte = parseInt(hexStr.substr(i, 2), 16);
                if (byte === 0) break;
                str += String.fromCharCode(byte);
            }
            return str;
        }
        function __gnoix_sync_regs(t, p, r0, r1, r16) {
            tid = t;
            pc = BigInt("0x" + p);
            x0 = BigInt("0x" + r0);
            x1 = BigInt("0x" + r1);
            x16 = BigInt("0x" + r16);
        }
        function __gnoix_eval_script(code) {
            try {
                const value = eval(code);
                return { ok: true, value };
            } catch (err) {
                return { ok: false, message: err ? String(err) : "unknown" };
            }
        }
        function __gnoix_invoke_handler(isLegacy, codeHex, brkResp) {
            const key = Number(BigInt("0x" + codeHex));
            const table = isLegacy ? legacyCommands : commands;
            const fn = table[key];
            if (typeof fn !== 'function') return false;
            fn(brkResp);
            return true;
        }
        """
        ctx.evaluateScript(prelude)
    }

    func hasCommand(_ code: UInt64) -> Bool {
        let script = String(format: "typeof commands[Number(BigInt('0x%llx'))] === 'function'", code)
        return context.evaluateScript(script)?.toBool() ?? false
    }

    func hasLegacyCommand(_ imm: UInt64) -> Bool {
        let script = String(format: "typeof legacyCommands[Number(BigInt('0x%llx'))] === 'function'", imm)
        return context.evaluateScript(script)?.toBool() ?? false
    }

    private func syncRegisters(tid: String, pc: UInt64, x0: UInt64, x1: UInt64, x16: UInt64) {
        let fn = context.objectForKeyedSubscript("__gnoix_sync_regs")
        _ = fn?.call(withArguments: [
            tid,
            String(format: "%llx", pc),
            String(format: "%llx", x0),
            String(format: "%llx", x1),
            String(format: "%llx", x16)
        ])
    }

    private func currentOutcome() -> Outcome {
        let cont = context.objectForKeyedSubscript("continuesWithSignal")?.toBool() ?? true
        let detached = didSendDetachOK || (context.objectForKeyedSubscript("detached")?.toBool() ?? false)
        return Outcome(continuesWithSignal: cont, detached: detached)
    }

    func executeScriptAt(
        address: UInt64,
        length: UInt64,
        tid: String,
        pc: UInt64,
        x0: UInt64,
        x1: UInt64,
        x16: UInt64
    ) -> Outcome {
        guard address != 0, length > 0 else {
            return currentOutcome()
        }
        let maxLen: UInt64 = 256 * 1024
        let targetLen = min(length, maxLen)
        let chunkSize: UInt64 = 0x400
        var offset: UInt64 = 0
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(min(targetLen, 8192)))

        outer: while offset < targetLen {
            let curLen = min(chunkSize, targetLen - offset)
            let cmd = String(format: "m%llx,%llx", address &+ offset, curLen)
            guard let hexResp = sendGDB(cmd), !hexResp.isEmpty, !hexResp.hasPrefix("E") else {
                break
            }
            let clean = hexResp.trimmingCharacters(in: .whitespacesAndNewlines)
            var idx = clean.startIndex
            while idx < clean.endIndex {
                let next = clean.index(idx, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
                if clean.distance(from: idx, to: next) < 2 { break }
                if let b = UInt8(clean[idx..<next], radix: 16) {
                    if b == 0 { break outer }
                    bytes.append(b)
                }
                idx = next
            }
            offset &+= curLen
        }

        guard let scriptText = String(bytes: bytes, encoding: .utf8), !scriptText.isEmpty else {
            NSLog("[TXMDebugger-JS] ⚠️ 读取动态 JIT 脚本失败或为空 (addr=0x%llx, len=0x%llx)", address, length)
            return currentOutcome()
        }

        syncRegisters(tid: tid, pc: pc, x0: x0, x1: x1, x16: x16)
        didSendDetachOK = false
        let evalFn = context.objectForKeyedSubscript("__gnoix_eval_script")
        let res = evalFn?.call(withArguments: [scriptText])
        let ok = res?.objectForKeyedSubscript("ok")?.toBool() ?? false
        if ok {
            NSLog("[TXMDebugger-JS] ✅ 已执行客态动态 JIT 脚本 (%d bytes, pid=%d)", bytes.count, pid)
        } else {
            let errMsg = res?.objectForKeyedSubscript("message")?.toString() ?? "unknown"
            NSLog("[TXMDebugger-JS] ❌ 动态 JIT 脚本执行异常: %@", errMsg)
        }
        return currentOutcome()
    }

    func dispatchHandler(
        isLegacy: Bool,
        code: UInt64,
        stopReply: String,
        tid: String,
        pc: UInt64,
        x0: UInt64,
        x1: UInt64,
        x16: UInt64
    ) -> Outcome {
        syncRegisters(tid: tid, pc: pc, x0: x0, x1: x1, x16: x16)
        didSendDetachOK = false
        let invokeFn = context.objectForKeyedSubscript("__gnoix_invoke_handler")
        _ = invokeFn?.call(withArguments: [isLegacy, String(format: "%llx", code), stopReply])
        return currentOutcome()
    }
}



