// LCOnDevicePairing.swift — 缝合怪 V34
// 本机远程配对：端内生成 RemotePairing 凭证，不靠电脑导入。
// 流程借鉴/抽取自 Gnoix (oilycn) AutoSign/Services/
// OnDevicePairingService.swift（commit 1568aed, v1.3.40，AGPL-3.0），
// 许可见仓库 LICENSE 与 THIRD_PARTY_NOTICES.md。
// 缝合怪 V33 修改：去掉 Gnoix 依赖（LoopbackVPN/NetworkMonitor/
// AutoSignManager/PairingFile 解析），成功后自动导入远程配对槽
// （LCPairingManager 双槽，经典槽不动）；PIN/凭证内容不进日志；
// 增加整体超时、取消后结果作废、广播/监听/后台保活统一收尾。
// 缝合怪 V34 闪退修复（V33 真机输 PIN 后闪退）：
// ① 收尾不再 shutdown/close 已被后台线程关掉的监听 fd、成功/失败
//    路径不再向旧端口发打断连接（fd 号会被 accept_fd 内部 dup 复用，
//    主线程误关/误连与后台释放句柄竞态；参考实现成功/失败只清状态）；
// ② peer/pairing 句柄与 client fd 在回主线程前显式释放，不靠 defer
//    与主线程导入并发；③ 主机名改 ASCII（参考实现同为 ASCII，
//    pair-setup 身份名不走非 ASCII）；④ 每步同步落盘日志定位崩点。

import AVFoundation
import Darwin
import Foundation
import SwiftUI
import UIKit
import UserNotifications

@MainActor
final class LCOnDevicePairingService: NSObject, ObservableObject, NetServiceDelegate {
    static let shared = LCOnDevicePairingService()

    enum Step: Equatable {
        case idle
        case preparing
        case broadcasting
        case pin(String)
        case verifying
        case success
        case failure(String)
    }

    @Published private(set) var step: Step = .idle
    @Published private(set) var pin: String?
    @Published private(set) var statusMessage = "未开始"
    @Published private(set) var isRunning = false

    private var netService: NetService?
    private var currentSessionId: UUID?
    private var currentOutPath: String?
    private var activePort: UInt16?
    private var activeListenFd: Int32 = -1
    private var startWatchdog: Timer?
    private var overallTimeout: Timer?
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var silentAudioPlayer: AVAudioPlayer?

    private override init() { super.init() }

    var isAvailable: Bool { SideFFI.isIDevicePairingAvailable && SideFFI.isIDeviceLoaded }

    // MARK: - 启动（只由用户点击触发，进页不自动开始）

    func start() {
        if isRunning { cancel() }
        guard let prepareFn = SideFFI.pairableHostPrepare,
              let acceptFdFn = SideFFI.pairableHostAcceptFd,
              let writePairingFn = SideFFI.rpPairingFileWrite,
              SideFFI.isIDeviceLoaded else {
            fail("底层配对引擎不可用（IDevice 配对符号缺失），无法本机配对")
            return
        }

        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        startBackgroundKeepAlive()

        let sessionId = UUID()
        currentSessionId = sessionId
        activePort = nil
        activeListenFd = -1
        isRunning = true
        pin = nil
        step = .preparing
        statusMessage = "正在准备本机配对…"
        LCV22LogWrite("本机远程配对开始", category: .pairing)

        let outPath = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("lc_remote_pairing_\(sessionId.uuidString).plist")
        currentOutPath = outPath
        startTimers(for: sessionId)

        let context = LCOnDevicePairingContext(sessionId: sessionId, service: self)
        let rawContext = UInt(bitPattern: Unmanaged.passRetained(context).toOpaque())

        DispatchQueue.global(qos: .userInitiated).async {
            guard let contextPtr = UnsafeMutableRawPointer(bitPattern: rawContext) else { return }

            func describeAndFreeError(_ errPtr: UnsafeMutablePointer<IdeviceFfiError>?) -> String {
                guard let errPtr else { return "未知底层错误" }
                let code = errPtr.pointee.code
                LCV22LogWriteSync("本机远程配对底层返回错误码 \(code)", category: .pairing, level: .error)
                let msg = errPtr.pointee.message.map { String(cString: $0) }
                    ?? "错误码 \(code)"
                SideFFI.ideviceErrorFree?(errPtr)
                return msg
            }
            func finishWithError(_ message: String) {
                DispatchQueue.main.async {
                    let retained = Unmanaged<LCOnDevicePairingContext>
                        .fromOpaque(contextPtr).takeRetainedValue()
                    retained.service?.handleFailure(sessionId: sessionId, message: message)
                }
            }

            // 1. 生成 RemotePairing Host 身份与 TXT 广播记录
            var hostHandle: OpaquePointer?
            var serviceIdPtr: UnsafeMutablePointer<CChar>?
            var txtDataPtr: UnsafeMutablePointer<UInt8>?
            var txtLen: UInt = 0
            var hostAltIRK = [UInt8](repeating: 0, count: 16)
            let prepErr = "FengHeGuai".withCString { cName in
                "Mac14,2".withCString { cModel in
                    hostAltIRK.withUnsafeMutableBufferPointer { irkBuf in
                        prepareFn(cName, cModel, false, &hostHandle,
                                  &serviceIdPtr, &txtDataPtr, &txtLen,
                                  irkBuf.baseAddress)
                    }
                }
            }
            if let prepErr {
                finishWithError("初始化配对宿主失败：\(describeAndFreeError(prepErr))")
                return
            }
            guard let validHostHandle = hostHandle else {
                finishWithError("初始化配对宿主失败：句柄为空")
                return
            }
            defer { SideFFI.pairableHostFree?(validHostHandle) }

            let serviceId = serviceIdPtr.map { String(cString: $0) } ?? "FengHeGuai"
            if let serviceIdPtr { SideFFI.ideviceStringFree?(serviceIdPtr) }
            var txtDict: [String: Data] = [:]
            if let txtDataPtr, txtLen > 0 {
                let plistData = Data(bytes: txtDataPtr, count: Int(txtLen))
                SideFFI.ideviceDataFree?(txtDataPtr, txtLen)
                if let parsed = try? PropertyListSerialization.propertyList(
                    from: plistData, options: [], format: nil) as? [String: Any] {
                    for (k, v) in parsed {
                        if let d = v as? Data { txtDict[k] = d }
                        else if let s = v as? String { txtDict[k] = Data(s.utf8) }
                        else if let n = v as? NSNumber { txtDict[k] = Data(n.stringValue.utf8) }
                    }
                }
            }

            // 2. 本地 TCP 监听（系统分配端口）
            let listenFd = socket(AF_INET, SOCK_STREAM, 0)
            guard listenFd >= 0 else {
                finishWithError("创建本地监听失败（errno=\(errno)）")
                return
            }
            var reuse: Int32 = 1
            setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &reuse,
                       socklen_t(MemoryLayout<Int32>.size))
            var bindAddr = sockaddr_in()
            bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            bindAddr.sin_family = sa_family_t(AF_INET)
            bindAddr.sin_port = 0
            bindAddr.sin_addr = in_addr(s_addr: INADDR_ANY.bigEndian)
            let bindRes = withUnsafePointer(to: &bindAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0, Darwin.listen(listenFd, 4) == 0 else {
                let code = errno
                close(listenFd)
                finishWithError("绑定本地配对监听端口失败（errno=\(code)）")
                return
            }
            var assignedAddr = sockaddr_in()
            var assignedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &assignedAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(listenFd, $0, &assignedLen)
                }
            }
            let assignedPort = UInt16(bigEndian: assignedAddr.sin_port)
            DispatchQueue.main.async {
                let ctx = Unmanaged<LCOnDevicePairingContext>
                    .fromOpaque(contextPtr).takeUnretainedValue()
                ctx.service?.handleReady(sessionId: sessionId, listenFd: listenFd,
                                         serviceName: serviceId, port: assignedPort,
                                         txtDict: txtDict)
            }

            // 3. 等系统开发者模式发起配对连接
            var peerAddr = sockaddr_storage()
            var peerLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFd = withUnsafeMutablePointer(to: &peerAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFd, $0, &peerLen)
                }
            }
            close(listenFd)
            guard clientFd >= 0 else {
                finishWithError("配对监听已中断")
                return
            }
            LCV22LogWriteSync("本机远程配对系统已连入，开始 Pair-Setup 握手", category: .pairing)

            // 4. Pair-Setup 握手，PIN 经回调显示
            let pinCb: IDevicePairableHostPinCb = { pinPtr, ctx in
                guard let ctx, let pinPtr else { return }
                let pin = String(cString: pinPtr)
                let sess = Unmanaged<LCOnDevicePairingContext>
                    .fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async {
                    sess.service?.handlePin(sessionId: sess.sessionId, pin: pin)
                }
            }
            var peerDevicePtr: UnsafeMutablePointer<RpPairingPeerDeviceC>?
            var pairingFilePtr: OpaquePointer?
            let acceptErr = acceptFdFn(validHostHandle, clientFd, pinCb,
                                       contextPtr, &peerDevicePtr, &pairingFilePtr)
            // V34: 句柄/fd 在回主线程前显式释放（原 defer 与主线程
            // 导入/收尾并发，fd 号复用时可能误关）。每条路径只释放一次。
            func releaseAcceptResources() {
                if let peerDevicePtr { SideFFI.rpPairingPeerDeviceFree?(peerDevicePtr) }
                if let pairingFilePtr { SideFFI.rpPairingFileFree?(pairingFilePtr) }
                close(clientFd)
            }
            if let acceptErr {
                let message = describeAndFreeError(acceptErr)
                releaseAcceptResources()
                finishWithError(message)
                return
            }
            LCV22LogWriteSync("本机远程配对握手已返回成功，准备写配对文件", category: .pairing)
            guard let validPairingFile = pairingFilePtr else {
                releaseAcceptResources()
                finishWithError("配对握手完成但未生成配对文件")
                return
            }
            let writeErr = outPath.withCString { writePairingFn(validPairingFile, $0) }
            if let writeErr {
                let message = describeAndFreeError(writeErr)
                releaseAcceptResources()
                finishWithError("保存配对文件失败：\(message)")
                return
            }
            LCV22LogWriteSync("本机远程配对文件已写出，准备导入远程槽", category: .pairing)
            releaseAcceptResources()
            DispatchQueue.main.async {
                let retained = Unmanaged<LCOnDevicePairingContext>
                    .fromOpaque(contextPtr).takeRetainedValue()
                retained.service?.handleSuccess(sessionId: sessionId, filePath: outPath)
            }
        }
    }

    // MARK: - 取消 / 超时 / 收尾

    func cancel() {
        guard isRunning || currentSessionId != nil else { return }
        teardown()
        step = .idle
        statusMessage = "已取消配对"
        pin = nil
        LCV22LogWrite("本机远程配对已取消", category: .pairing, level: .warning)
    }

    /// 停广播/监听/保活/定时器并作废当前 session（迟到的成功/失败回调
    /// 因 session 不匹配被忽略，绝不覆盖已有远程配对）。
    /// V34: interruptListener 只在取消/超时（后台还堵在 accept）时为真；
    /// 成功/握手失败时监听 fd 已被后台线程关闭，fd 号可能已被
    /// accept_fd 内部 dup 复用，主线程再 shutdown/close/连旧端口
    /// 会误伤活 socket 并与后台释放竞态 — 只清状态，不碰 fd/端口。
    private func teardown(interruptListener: Bool = true) {
        stopTimers()
        stopBonjour()
        stopBackgroundKeepAlive()
        if interruptListener {
            if activeListenFd >= 0 {
                Darwin.shutdown(activeListenFd, SHUT_RDWR)
                Darwin.close(activeListenFd)
            }
            if let port = activePort {
                Self.interruptSocketAt(port: port)
            }
        }
        activeListenFd = -1
        activePort = nil
        isRunning = false
        currentSessionId = nil
        if let path = currentOutPath {
            try? FileManager.default.removeItem(atPath: path)
            currentOutPath = nil
        }
    }

    private func fail(_ message: String, interruptListener: Bool = true) {
        LCV22LogWriteSync("本机远程配对进入失败收尾", category: .pairing, level: .error)
        teardown(interruptListener: interruptListener)
        step = .failure(message)
        statusMessage = "配对失败：\(message)"
        pin = nil
        LCV22LogWrite("本机远程配对失败：\(message)", category: .pairing, level: .error)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    fileprivate func handleFailure(sessionId: UUID, message: String) {
        // 已取消/已超时的 session 迟到回调：只清临时文件，不改界面状态。
        guard currentSessionId == sessionId, isRunning else {
            if let path = currentOutPath {
                try? FileManager.default.removeItem(atPath: path)
            }
            return
        }
        fail(message, interruptListener: false)
    }

    private func startTimers(for sessionId: UUID) {
        stopTimers()
        startWatchdog = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.currentSessionId == sessionId,
                      self.step == .preparing else { return }
                self.fail("启动本机配对服务超时，请重试")
            }
        }
        overallTimeout = Timer.scheduledTimer(withTimeInterval: 180, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.currentSessionId == sessionId,
                      self.isRunning else { return }
                self.fail("配对超时（3 分钟未完成），请重试")
            }
        }
    }

    private func stopTimers() {
        startWatchdog?.invalidate(); startWatchdog = nil
        overallTimeout?.invalidate(); overallTimeout = nil
    }

    private static func interruptSocketAt(port: UInt16) {
        DispatchQueue.global(qos: .background).async {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)
            let sock = socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else { return }
            var tv = timeval(tv_sec: 0, tv_usec: 300_000)
            setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv,
                       socklen_t(MemoryLayout<timeval>.size))
            setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv,
                       socklen_t(MemoryLayout<timeval>.size))
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            close(sock)
        }
    }

    // MARK: - 流程回调

    fileprivate func handleReady(sessionId: UUID, listenFd: Int32,
                                 serviceName: String, port: UInt16,
                                 txtDict: [String: Data]) {
        guard currentSessionId == sessionId, isRunning else {
            Darwin.shutdown(listenFd, SHUT_RDWR)
            Darwin.close(listenFd)
            return
        }
        startWatchdog?.invalidate(); startWatchdog = nil
        activeListenFd = listenFd
        activePort = port
        startBonjour(serviceName: serviceName, port: port, txtDict: txtDict)
        step = .broadcasting
        statusMessage = "正在广播，等待系统开发者模式连接…请切到系统设置完成配对"
        LCV22LogWrite("本机远程配对广播已发布，等待系统连接", category: .pairing)
    }

    fileprivate func handlePin(sessionId: UUID, pin: String) {
        guard currentSessionId == sessionId, isRunning else { return }
        self.pin = pin
        step = .pin(pin)
        statusMessage = "请在系统开发者模式弹窗中输入 PIN 码"
        UIPasteboard.general.string = pin
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        LCV22LogWriteSync("本机远程配对 PIN 已生成（不记录 PIN 本身）", category: .pairing)
        let content = UNMutableNotificationContent()
        content.title = "本机配对验证码：\(pin)"
        content.body = "已复制到剪贴板，在系统配对框中粘贴或输入这 6 位 PIN 码。"
        content.sound = .default
        if #available(iOS 15.0, *) { content.interruptionLevel = .timeSensitive }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "LCOnDevicePairingPin",
                                  content: content, trigger: nil),
            withCompletionHandler: nil)
    }

    fileprivate func handleSuccess(sessionId: UUID, filePath: String) {
        defer { try? FileManager.default.removeItem(atPath: filePath) }
        LCV22LogWriteSync("本机远程配对主线程收到成功，开始导入", category: .pairing)
        guard currentSessionId == sessionId, isRunning else { return }
        step = .verifying
        statusMessage = "配对握手完成，正在导入远程配对槽…"
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: filePath))
            guard let hit = LCPairingManager.classify(data), hit.channel == .remote else {
                fail("生成的文件认不出是远程配对，未导入，原有配对未动", interruptListener: false)
                return
            }
            LCPairingManager.shared.importData(
                data, fileName: "rp_pairing_file.plist", expecting: .remote)
            guard LCPairingManager.shared.lastError == nil,
                  LCPairingManager.shared.slot(.remote)?.byteCount == data.count else {
                fail("配对成功但导入远程槽失败：\(LCPairingManager.shared.lastError ?? "未知错误")", interruptListener: false)
                return
            }
            teardown(interruptListener: false)
            step = .success
            pin = nil
            statusMessage = "配对成功，已自动导入远程配对槽"
            LCV22LogWrite("本机远程配对成功并已自动导入远程槽（\(data.count) 字节）",
                          category: .pairing)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            let content = UNMutableNotificationContent()
            content.title = "本机远程配对成功"
            content.body = "配对文件已自动导入远程配对槽。"
            content.sound = .default
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "LCOnDevicePairingSuccess",
                                      content: content, trigger: nil),
                withCompletionHandler: nil)
        } catch {
            fail("读取生成的配对文件失败：\(error.localizedDescription)", interruptListener: false)
        }
    }

    // MARK: - Bonjour 广播

    private func startBonjour(serviceName: String, port: UInt16,
                              txtDict: [String: Data]) {
        stopBonjour()
        let net = NetService(domain: "",
                             type: "_remotepairing-pairable-host._tcp.",
                             name: serviceName, port: Int32(port))
        net.delegate = self
        net.setTXTRecord(NetService.data(fromTXTRecord: txtDict))
        net.schedule(in: .main, forMode: .common)
        net.publish()
        netService = net
    }

    private func stopBonjour() {
        if let net = netService {
            net.stop()
            net.remove(from: .main, forMode: .common)
            net.delegate = nil
            netService = nil
        }
    }

    nonisolated func netServiceDidPublish(_ sender: NetService) {}

    nonisolated func netService(_ sender: NetService,
                                didNotPublish errorDict: [String: NSNumber]) {
        Task { @MainActor [weak self] in
            guard let self, self.isRunning, self.netService === sender else { return }
            self.fail("广播发布失败（多半是本地网络权限没给），请在系统设置允许本地网络后重试")
        }
    }

    // MARK: - 后台保活（配对期间切系统设置不被冻结，结束即停）

    private func startBackgroundKeepAlive() {
        stopBackgroundKeepAlive()
        backgroundTaskId = UIApplication.shared
            .beginBackgroundTask(withName: "LCOnDeviceRemotePairing") { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.backgroundTaskId != .invalid else { return }
                    UIApplication.shared.endBackgroundTask(self.backgroundTaskId)
                    self.backgroundTaskId = .invalid
                }
            }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let player = try AVAudioPlayer(data: Self.silentWAVData())
            player.numberOfLoops = -1
            player.volume = 0
            player.prepareToPlay()
            player.play()
            silentAudioPlayer = player
        } catch {
            // 静音保活失败不阻断配对，前台流程照常
        }
    }

    private func stopBackgroundKeepAlive() {
        silentAudioPlayer?.stop()
        silentAudioPlayer = nil
        if backgroundTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskId)
            backgroundTaskId = .invalid
        }
    }

    private static func silentWAVData() -> Data {
        let sampleRate: UInt32 = 8000
        let numSamples: UInt32 = sampleRate
        let dataSize = numSamples * 2
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        var chunkSize = (36 + dataSize).littleEndian
        data.append(Data(bytes: &chunkSize, count: 4))
        data.append(contentsOf: "WAVEfmt ".utf8)
        var subchunk1: UInt32 = 16
        data.append(Data(bytes: &subchunk1, count: 4))
        var format: UInt16 = 1
        data.append(Data(bytes: &format, count: 2))
        var channels: UInt16 = 1
        data.append(Data(bytes: &channels, count: 2))
        var rate = sampleRate.littleEndian
        data.append(Data(bytes: &rate, count: 4))
        var byteRate = (sampleRate * 2).littleEndian
        data.append(Data(bytes: &byteRate, count: 4))
        var blockAlign: UInt16 = 2
        data.append(Data(bytes: &blockAlign, count: 2))
        var bits: UInt16 = 16
        data.append(Data(bytes: &bits, count: 2))
        data.append(contentsOf: "data".utf8)
        var dSize = dataSize.littleEndian
        data.append(Data(bytes: &dSize, count: 4))
        data.append(Data(repeating: 0, count: Int(dataSize)))
        return data
    }
}

private final class LCOnDevicePairingContext {
    let sessionId: UUID
    weak var service: LCOnDevicePairingService?
    init(sessionId: UUID, service: LCOnDevicePairingService) {
        self.sessionId = sessionId
        self.service = service
    }
}

// MARK: - 配对页区

struct LCOnDevicePairingSection: View {
    @ObservedObject private var service = LCOnDevicePairingService.shared

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(service.statusMessage)
                    .font(.footnote)
                    .foregroundStyle(statusColor)
                if let pin = service.pin, service.isRunning {
                    HStack(spacing: 12) {
                        Text(pin)
                            .font(.system(size: 40, weight: .bold, design: .monospaced))
                        Button("复制") { UIPasteboard.general.string = pin }
                            .buttonStyle(.borderless)
                    }
                    Text("切到系统设置，在开发者模式配对弹窗里输入这 6 位 PIN（已自动复制）。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if service.isRunning {
                Button("取消配对", role: .destructive) { service.cancel() }
            } else {
                Button(buttonTitle) { service.start() }
                    .disabled(!service.isAvailable)
                if !service.isAvailable {
                    Text("底层配对引擎不可用，无法本机配对。")
                        .font(.footnote).foregroundStyle(.red)
                }
            }
        } header: {
            Text("本机远程配对")
        } footer: {
            Text("不用电脑，在本机生成远程配对：点开始后切到系统设置完成开发者模式配对，"
                + "成功后自动导入远程配对槽（经典槽不动）。广播只在配对期间开，"
                + "取消/超时/失败都会停。")
        }
    }

    private var buttonTitle: String {
        switch service.step {
        case .success: return "重新本机配对"
        case .failure: return "重试本机配对"
        default: return "开始本机远程配对"
        }
    }

    private var statusColor: Color {
        switch service.step {
        case .success: return .green
        case .failure: return .red
        default: return .secondary
        }
    }
}
