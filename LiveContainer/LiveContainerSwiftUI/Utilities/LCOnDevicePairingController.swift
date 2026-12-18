//
//  LCOnDevicePairingController.swift
//  LiveContainerSwiftUI
//
//  Native iOS 27 on-device wireless self-pairing powered by StikPairFFI (idevice remote_pairing)
//  and NetService (_remotepairing-pairable-host._tcp.). Zero computer required, zero extra App IDs.
//

import AVFAudio
import BackgroundTasks
import CoreLocation
import Foundation
import Network
import StikPairFFI
import UIKit
import UserNotifications

// MARK: - Local Network Authorization Probe (_stikpairprobe._tcp)

@MainActor
final class LCLocalNetworkProbe {
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var continuation: CheckedContinuation<Bool, Never>?
    private let probeType = "_stikpairprobe._tcp"

    func request(timeout: TimeInterval = 30) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            self.continuation = cont

            let params = NWParameters.tcp
            params.includePeerToPeer = true

            let listener = try? NWListener(using: params)
            listener?.service = NWListener.Service(name: "LiveContainerPairProbe", type: probeType)
            listener?.newConnectionHandler = { $0.cancel() }
            listener?.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    DispatchQueue.main.async { self?.finish(false) }
                }
            }
            self.listener = listener

            let browser = NWBrowser(for: .bonjour(type: probeType, domain: nil), using: params)
            browser.stateUpdateHandler = { [weak self] state in
                if case .failed = state {
                    DispatchQueue.main.async { self?.finish(false) }
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                if !results.isEmpty {
                    DispatchQueue.main.async { self?.finish(true) }
                }
            }
            self.browser = browser

            listener?.start(queue: .main)
            browser.start(queue: .main)

            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(false)
            }
        }
    }

    private func finish(_ authorized: Bool) {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(returning: authorized)
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
    }
}

// MARK: - Background Keep-Alive while User Switches to iOS Settings

@MainActor
final class LCPairingKeepAlive: NSObject {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var audioRunning = false

    private lazy var locationManager: CLLocationManager = {
        let m = CLLocationManager()
        m.delegate = self
        m.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        m.distanceFilter = kCLDistanceFilterNone
        m.pausesLocationUpdatesAutomatically = false
        return m
    }()
    private var locationRunning = false
    private var uiBgTaskID: UIBackgroundTaskIdentifier = .invalid

    func startAudio() {
        guard !audioRunning else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let format = engine.outputNode.inputFormat(forBus: 0)
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)

            let frames = AVAudioFrameCount(max(format.sampleRate, 44100))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            buffer.frameLength = frames

            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            audioRunning = true
        } catch {
            audioRunning = false
        }
    }

    func stopAudio() {
        guard audioRunning else { return }
        player.stop()
        engine.stop()
        engine.detach(player)
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        audioRunning = false
        if LCBackgroundKeepAliveManager.shared.isEnabled {
            LCBackgroundKeepAliveManager.shared.ensureActiveIfEnabled()
        }
    }

    func startLocation() {
        guard !locationRunning else { return }
        locationRunning = true
        locationManager.requestAlwaysAuthorization()
        if CLLocationManager.locationServicesEnabled() {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.startUpdatingLocation()
        }
    }

    func stopLocation() {
        guard locationRunning else { return }
        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
        locationRunning = false
    }

    func beginSystemBackgroundTask() {
        guard uiBgTaskID == .invalid else { return }
        uiBgTaskID = UIApplication.shared.beginBackgroundTask(withName: "LiveContainerOnDevicePairing") { [weak self] in
            DispatchQueue.main.async {
                self?.endSystemBackgroundTask()
            }
        }
    }

    func endSystemBackgroundTask() {
        guard uiBgTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(uiBgTaskID)
        uiBgTaskID = .invalid
    }

    func stopAll() {
        stopAudio()
        stopLocation()
        endSystemBackgroundTask()
    }
}

extension LCPairingKeepAlive: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        if status == .authorizedAlways || status == .authorizedWhenInUse {
            DispatchQueue.main.async {
                guard self.locationRunning else { return }
                manager.allowsBackgroundLocationUpdates = true
                manager.startUpdatingLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

// MARK: - On-Device iOS 27 Wireless Self-Pairing Controller

@MainActor
final class LCOnDevicePairingController: ObservableObject {
    static let shared = LCOnDevicePairingController()
    static let taskIdentifier = "com.kdt.livecontainer.pairing"

    enum Phase: Equatable {
        case idle
        case requestingPermission
        case waitingForDevice(port: Int)
        case showPin(String)
        case success(PairedInfo)
        case failed(String)
    }

    struct PairedInfo: Equatable {
        let deviceName: String
        let deviceModel: String
        let savedPath: String
        let syncedSideStore: Bool
    }

    @Published var phase: Phase = .idle
    @Published var syncToBuiltInSideStore: Bool = {
        if UserDefaults.standard.object(forKey: "LCPairingSyncSideStore") == nil { return true }
        return UserDefaults.standard.bool(forKey: "LCPairingSyncSideStore")
    }() {
        didSet { UserDefaults.standard.set(syncToBuiltInSideStore, forKey: "LCPairingSyncSideStore") }
    }

    @Published var keepAliveAudio: Bool = {
        if UserDefaults.standard.object(forKey: "LCPairingKeepAliveAudio") == nil { return true }
        return UserDefaults.standard.bool(forKey: "LCPairingKeepAliveAudio")
    }() {
        didSet { UserDefaults.standard.set(keepAliveAudio, forKey: "LCPairingKeepAliveAudio") }
    }

    @Published var keepAliveLocation: Bool = UserDefaults.standard.bool(forKey: "LCPairingKeepAliveLocation") {
        didSet { UserDefaults.standard.set(keepAliveLocation, forKey: "LCPairingKeepAliveLocation") }
    }

    private let hostName = "LiveContainer"
    private let bindAddress = "0.0.0.0"

    private var netService: NetService?
    private let localNetwork = LCLocalNetworkProbe()
    private let keepAlive = LCPairingKeepAlive()
    private var bgTaskObject: AnyObject?
    private var pairingStarted = false
    private var taskFinished = false
    private var userCancelled = false

    var isRunning: Bool {
        if pairingStarted { return true }
        switch phase {
        case .requestingPermission, .waitingForDevice, .showPin:
            return true
        default:
            return false
        }
    }

    private init() {}

    nonisolated func registerBackgroundTask() {
        if #available(iOS 26.0, *) {
            BGTaskScheduler.shared.register(
                forTaskWithIdentifier: Self.taskIdentifier,
                using: DispatchQueue.main
            ) { task in
                guard let continuedTask = task as? BGContinuedProcessingTask else { return }
                DispatchQueue.main.async {
                    LCOnDevicePairingController.shared.runPairing(bgTaskObj: continuedTask)
                }
            }
        }
    }

    func start() {
        guard !isRunning else { return }
        userCancelled = false
        phase = .requestingPermission

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        keepAlive.beginSystemBackgroundTask()
        if keepAliveAudio { keepAlive.startAudio() }
        if keepAliveLocation { keepAlive.startLocation() }

        Task {
            let authorized = await localNetwork.request()
            guard !userCancelled else {
                keepAlive.stopAll()
                phase = .idle
                return
            }
            guard authorized else {
                keepAlive.stopAll()
                phase = .failed("需要「本地网络」权限才能发起本机自配对。请前往系统「设置 -> LiveContainer -> 本地网络」开启后重试。".loc)
                return
            }
            submitBackgroundTaskOrRun()
        }
    }

    func cancel() {
        userCancelled = true
        stikpair_cancel_host()
        stopAdvertising()
        keepAlive.stopAll()
        finishBackgroundTask(success: false)
        pairingStarted = false
        phase = .idle
    }

    func reset() {
        guard !isRunning else { return }
        phase = .idle
    }

    private func submitBackgroundTaskOrRun() {
        if #available(iOS 26.0, *) {
            let request = BGContinuedProcessingTaskRequest(
                identifier: Self.taskIdentifier,
                title: "LiveContainer 自配对".loc,
                subtitle: "请前往 系统设置 › 隐私与安全性 › 开发者模式 配对".loc
            )
            request.strategy = .queue
            do {
                try BGTaskScheduler.shared.submit(request)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self, !self.pairingStarted, !self.userCancelled else { return }
                    self.runPairing(bgTaskObj: nil)
                }
                return
            } catch {
                // Fall back to direct execution with audio/system keep-alive
            }
        }
        runPairing(bgTaskObj: nil)
    }

    private func runPairing(bgTaskObj: AnyObject?) {
        guard !pairingStarted, !userCancelled else { return }
        pairingStarted = true
        taskFinished = false
        bgTaskObject = bgTaskObj
        phase = .waitingForDevice(port: 0)

        if #available(iOS 26.0, *), let task = bgTaskObj as? BGContinuedProcessingTask {
            task.progress.totalUnitCount = 100
            task.progress.completedUnitCount = 10
            task.expirationHandler = { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    stikpair_cancel_host()
                    self.stopAdvertising()
                    self.keepAlive.stopAll()
                    self.finishBackgroundTask(success: false)
                    self.pairingStarted = false
                    if !self.userCancelled {
                        self.phase = .failed("后台保活时间已到期，请点击「开始本机无线自配对」重试（建议保持后台静音保活开启）。".loc)
                    }
                }
            }
        }

        let bind = bindAddress
        let name = hostName
        let tmpOutURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc_selfpair_\(UUID().uuidString).plist")
        let tmpOutPath = tmpOutURL.path
        let shouldSyncSideStore = syncToBuiltInSideStore
        let ctxBits = UInt(bitPattern: Unmanaged.passRetained(self).toOpaque())

        DispatchQueue.global(qos: .userInitiated).async {
            let ctx = UnsafeMutableRawPointer(bitPattern: ctxBits)
            var result = StikPairResult()
            let rc = bind.withCString { bindC in
                name.withCString { nameC in
                    "Mac17,7".withCString { modelC in
                        tmpOutPath.withCString { outC in
                            stikpair_run_host(
                                bindC,
                                0,
                                nameC,
                                modelC,
                                outC,
                                lcStikPairReadyCallback,
                                lcStikPairPinCallback,
                                ctx,
                                &result
                            )
                        }
                    }
                }
            }

            let deviceName = lcCString(result.device_name)
            let deviceModel = lcCString(result.device_model)
            let rawError = lcCString(result.error)
            stikpair_result_free(&result)
            if let ctx {
                Unmanaged<LCOnDevicePairingController>.fromOpaque(ctx).release()
            }

            var finalPhase: Phase
            if rc == 0 {
                do {
                    let pairingData = try Data(contentsOf: tmpOutURL)
                    _ = try LCPairingFileManager.savePairingData(
                        pairingData,
                        alsoSyncToSideStore: shouldSyncSideStore
                    )
                    try? FileManager.default.removeItem(at: tmpOutURL)
                    finalPhase = .success(PairedInfo(
                        deviceName: deviceName.isEmpty ? UIDevice.current.name : deviceName,
                        deviceModel: deviceModel.isEmpty ? "iPhone" : deviceModel,
                        savedPath: LCPairingFileManager.stikJITPairingURL.path,
                        syncedSideStore: shouldSyncSideStore
                    ))
                } catch {
                    try? FileManager.default.removeItem(at: tmpOutURL)
                    finalPhase = .failed("配对已握手成功，但保存配对文件失败：\(error.localizedDescription)")
                }
            } else {
                try? FileManager.default.removeItem(at: tmpOutURL)
                let msg = rawError.isEmpty ? "本机配对失败（错误码 \(rc)）" : rawError
                finalPhase = .failed(msg)
            }

            DispatchQueue.main.async {
                self.stopAdvertising()
                self.keepAlive.stopAll()
                self.pairingStarted = false

                if self.userCancelled {
                    self.phase = .idle
                    self.finishBackgroundTask(success: false)
                    return
                }

                self.phase = finalPhase
                if case .success = finalPhase {
                    if #available(iOS 26.0, *), let task = self.bgTaskObject as? BGContinuedProcessingTask {
                        task.progress.completedUnitCount = 100
                    }
                    self.notify(
                        id: "lc.selfpair.done",
                        title: "LiveContainer 本机自配对完成".loc,
                        body: "iOS 27 RemotePairing 配对文件已自动保存并生效，请返回 LiveContainer。".loc
                    )
                }
                self.finishBackgroundTask(success: rc == 0)
            }
        }
    }

    private func finishBackgroundTask(success: Bool) {
        guard !taskFinished else { return }
        taskFinished = true
        if #available(iOS 26.0, *), let task = bgTaskObject as? BGContinuedProcessingTask {
            task.setTaskCompleted(success: success)
        }
        bgTaskObject = nil
    }

    fileprivate func startAdvertising(serviceID: String, port: Int32, txt: [String: Data]) {
        guard !userCancelled else { return }
        stopAdvertising()
        let service = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
            name: serviceID,
            port: port
        )
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
        service.publish()
        netService = service
        phase = .waitingForDevice(port: Int(port))
    }

    fileprivate func presentPin(_ pin: String) {
        guard !userCancelled else { return }
        phase = .showPin(pin)
        if #available(iOS 26.0, *), let task = bgTaskObject as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = 50
            task.updateTitle("LiveContainer 配对码：\(pin)", subtitle: "请在开发者模式配对弹窗中输入 \(pin)")
        }
        notify(
            id: "lc.selfpair.pin",
            title: "LiveContainer 配对验证码：\(pin)",
            body: "请在系统设置 › 开发者模式中输入 6 位验证码：\(pin)"
        )
    }

    private func stopAdvertising() {
        netService?.stop()
        netService = nil
    }

    private func notify(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}

private let lcStikPairReadyCallback: StikPairReadyCb = { ctx, serviceID, port, keys, vals, count in
    guard let ctx, let serviceID else { return }
    let controller = Unmanaged<LCOnDevicePairingController>.fromOpaque(ctx).takeUnretainedValue()
    let id = String(cString: serviceID)

    var txt: [String: Data] = [:]
    if let keys, let vals {
        for i in 0..<Int(count) {
            guard let k = keys[i], let v = vals[i] else { continue }
            txt[String(cString: k)] = Data(String(cString: v).utf8)
        }
    }

    DispatchQueue.main.async {
        controller.startAdvertising(serviceID: id, port: Int32(port), txt: txt)
    }
}

private let lcStikPairPinCallback: StikPairPinCb = { pin, ctx in
    guard let ctx, let pin else { return }
    let controller = Unmanaged<LCOnDevicePairingController>.fromOpaque(ctx).takeUnretainedValue()
    let pinStr = String(cString: pin)
    DispatchQueue.main.async {
        controller.presentPin(pinStr)
    }
}

private func lcCString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
    guard let ptr else { return "" }
    return String(cString: ptr)
}
