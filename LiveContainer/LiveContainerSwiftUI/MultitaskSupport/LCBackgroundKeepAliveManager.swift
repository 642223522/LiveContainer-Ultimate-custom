//
//  LCBackgroundKeepAliveManager.swift
//  LiveContainerSwiftUI
//
//  V31: restored from 三合一缝合怪 V19 (LCUltimateCore) verbatim —
//  host silent-audio keep-alive (0 volume, mixWithOthers, watchdog,
//  interruption/route recovery, timed auto-off, per-window requests).
//

import AVFoundation
import Foundation
import SwiftUI
import UIKit


@MainActor
final class LCBackgroundKeepAliveManager: NSObject, ObservableObject {
    static let shared = LCBackgroundKeepAliveManager()
    static let defaultsKey = "LCBackgroundKeepAliveEnabled"
    // Custom: timed auto-off (minutes in background; 0 = never).
    static let autoOffMinutesKey = "LCBackgroundKeepAliveAutoOffMinutes"
    // Custom v12: per-window keep-alive requests (window menu toggle).
    // Reference-counted: playback runs while the global toggle OR any
    // window request is on. Ids are mirrored to defaults so the ObjC
    // window menu can read state synchronously; cleared on launch since
    // windows do not survive a host restart.
    static let windowKeepAliveIdsKey = "LCWindowKeepAliveIds"
    private var windowKeepAliveIds: Set<String> = []
    var effectiveEnabled: Bool { isEnabled || !windowKeepAliveIds.isEmpty }

    func setWindowKeepAlive(_ on: Bool, windowId: String) {
        if on { windowKeepAliveIds.insert(windowId) } else { windowKeepAliveIds.remove(windowId) }
        LCUtils.appGroupUserDefault.set(Array(windowKeepAliveIds), forKey: Self.windowKeepAliveIdsKey)
        if effectiveEnabled {
            isSuspendedByAutoOff = false
            startPlayback()
        } else {
            stopPlayback(deactivateSessionIfAllowed: true)
        }
    }

    @Published private(set) var isEnabled: Bool
    @Published private(set) var isActive: Bool = false
    @Published private(set) var autoOffMinutes: Int
    @Published private(set) var autoOffDeadline: Date?
    @Published private(set) var isSuspendedByAutoOff: Bool = false

    private var player: AVAudioPlayer?
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var didRegisterObservers = false
    private var watchdogTimer: Timer?

    private override init() {
        self.isEnabled = LCUtils.appGroupUserDefault.bool(forKey: Self.defaultsKey)
        self.autoOffMinutes = LCUtils.appGroupUserDefault.integer(forKey: Self.autoOffMinutesKey)
        LCUtils.appGroupUserDefault.removeObject(forKey: Self.windowKeepAliveIdsKey)
        super.init()
        registerLifecycleObserversIfNeeded()
    }

    private func registerLifecycleObserversIfNeeded() {
        guard !didRegisterObservers else { return }
        didRegisterObservers = true
        let nc = NotificationCenter.default
        nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleDidEnterBackground()
            }
        }
        nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                // Custom: foreground return resets the timed auto-off.
                self?.autoOffDeadline = nil
                self?.isSuspendedByAutoOff = false
                self?.endSafetyBackgroundTask()
                self?.ensureActiveIfEnabled()
            }
        }
        nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let rawType = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let type = rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            Task { @MainActor in
                guard let self, self.effectiveEnabled else { return }
                if type == .began {
                    self.isActive = false
                } else if type == .ended {
                    self.startPlayback()
                }
            }
        }
        nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.effectiveEnabled else { return }
                self.player = nil
                self.isActive = false
                self.startPlayback()
            }
        }
        // Custom: unplugging headphones or losing a Bluetooth route can pause
        // the silent player; resume so the host stays resident in background.
        nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let rawReason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue
            let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            Task { @MainActor in
                guard let self, self.effectiveEnabled else { return }
                if reason == .oldDeviceUnavailable || reason == .newDeviceAvailable || reason == .categoryChange {
                    self.startPlayback()
                }
            }
        }
    }

    // Custom: watchdog that restarts silent playback if anything stopped it
    // while keep-alive is enabled (route loss, session deactivation, etc.).
    private func ensureWatchdog() {
        guard watchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.effectiveEnabled else { return }
                // Custom: timed auto-off expiry suspends playback until the
                // host next returns to foreground.
                if let deadline = self.autoOffDeadline, Date.now >= deadline {
                    self.autoOffDeadline = nil
                    self.isSuspendedByAutoOff = true
                    self.player?.stop()
                    self.isActive = false
                    return
                }
                if !self.isSuspendedByAutoOff, self.player?.isPlaying != true {
                    self.startPlayback()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    func syncWithPreference() {
        let saved = LCUtils.appGroupUserDefault.bool(forKey: Self.defaultsKey)
        if saved != isEnabled {
            isEnabled = saved
        }
        if effectiveEnabled {
            startPlayback()
        } else {
            stopPlayback(deactivateSessionIfAllowed: false)
        }
    }

    func setEnabled(_ enabled: Bool) {
        LCUtils.appGroupUserDefault.set(enabled, forKey: Self.defaultsKey)
        isEnabled = enabled
        if enabled {
            isSuspendedByAutoOff = false
            autoOffDeadline = nil
            startPlayback()
        } else {
            autoOffDeadline = nil
            isSuspendedByAutoOff = false
            // Custom v12: a per-window request keeps playback alive even
            // when the global toggle goes off.
            if !effectiveEnabled {
                stopPlayback(deactivateSessionIfAllowed: true)
            }
        }
    }

    // Custom: 0 = never auto-off; otherwise minutes allowed in background.
    func setAutoOffMinutes(_ minutes: Int) {
        LCUtils.appGroupUserDefault.set(minutes, forKey: Self.autoOffMinutesKey)
        autoOffMinutes = minutes
        if minutes == 0 {
            autoOffDeadline = nil
            if isSuspendedByAutoOff {
                isSuspendedByAutoOff = false
                ensureActiveIfEnabled()
            }
        } else if UIApplication.shared.applicationState == .background, isEnabled, !isSuspendedByAutoOff {
            autoOffDeadline = Date.now.addingTimeInterval(TimeInterval(minutes * 60))
        }
    }

    func ensureActiveIfEnabled() {
        guard effectiveEnabled, !isSuspendedByAutoOff else { return }
        if player?.isPlaying != true {
            startPlayback()
        } else if !isActive {
            isActive = true
        }
    }

    private func handleDidEnterBackground() {
        guard effectiveEnabled else { return }
        beginSafetyBackgroundTask()
        ensureActiveIfEnabled()
        // Custom: start the timed auto-off countdown on background entry.
        if autoOffMinutes > 0, !isSuspendedByAutoOff {
            autoOffDeadline = Date.now.addingTimeInterval(TimeInterval(autoOffMinutes * 60))
            ensureWatchdog()
        }
    }

    private func beginSafetyBackgroundTask() {
        guard bgTaskID == .invalid else { return }
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "LiveContainerKeepAliveTransition") { [weak self] in
            Task { @MainActor in
                self?.endSafetyBackgroundTask()
            }
        }
    }

    private func endSafetyBackgroundTask() {
        guard bgTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTaskID)
        bgTaskID = .invalid
    }

    private static func makeSilentWavData() -> Data {
        let sampleRate: UInt32 = 8000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let chunkSize: UInt32 = 36 + dataSize
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)

        var wav = Data()
        wav.reserveCapacity(44 + Int(dataSize))

        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var little = v.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }

        wav.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1))
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        wav.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        wav.append(Data(count: Int(dataSize)))
        return wav
    }

    private func startPlayback() {
        // Custom: timed auto-off suspension wins over resume paths.
        guard !isSuspendedByAutoOff else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            if player == nil {
                let p = try AVAudioPlayer(data: Self.makeSilentWavData(), fileTypeHint: AVFileType.wav.rawValue)
                p.numberOfLoops = -1
                p.volume = 0.0
                p.prepareToPlay()
                player = p
            }
            if player?.isPlaying != true {
                player?.play()
            }
            isActive = (player?.isPlaying == true)
        } catch {
            isActive = false
        }
        if effectiveEnabled {
            ensureWatchdog()
        }
    }

    private func stopPlayback(deactivateSessionIfAllowed: Bool) {
        stopWatchdog()
        player?.stop()
        player = nil
        isActive = false
        endSafetyBackgroundTask()
        if deactivateSessionIfAllowed && true {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }
}
