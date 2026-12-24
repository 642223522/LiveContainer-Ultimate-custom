//
//  CellularRefreshCoordinator.swift
//  LiveContainerSwiftUI / HostJIT
//
//  Host-side cellular refresh: the SideStore "Cellular Refresh" shortcut
//  dance, moved into the host so refreshing no longer requires opening the
//  embedded SideStore guest (SideStoreApp.framework).
//
//  Why the dance exists: on cellular-only (no Wi-Fi) the loopback/VPN route
//  the refresh talks to is shadowed by the cellular interface. SideStore's
//  recipe toggles cellular data off via a user shortcut, refreshes over the
//  loopback, then toggles it back on. The two shortcuts are the user's own:
//
//      TurnOffData:  [Set Cellular Data: Off] -> [Open URL: <return URL>]
//      TurnOnData:   [Set Cellular Data: On]  -> [Open URL: <return URL>]
//
//  (Each shortcut needs BOTH actions; the second action is what brings the
//  user back here. Shortcut names are configurable below — users who renamed
//  theirs, e.g. 开蜂窝/关蜂窝, point the settings at their names.)
//
//  Return claim:
//    - Preferred return URL: livecontainer://cellular-return
//      (clone-aware: the host's own scheme, e.g. livecontainer2, is used
//      when this is a secondary LiveContainer; the claim accepts any
//      livecontainer* scheme with host "cellular-return".)
//    - Legacy return: a bare `sidestore://` (no host/path/query), which is
//      what existing TurnOnData/TurnOffData shortcuts built for SideStore
//      already open. It is intercepted ONLY while a host cellular refresh
//      flag is live; at all other times handleIncomingURL returns false and
//      the existing sidestore:// routing (embedded SideStore guest) is
//      untouched. Non-bare sidestore:// URLs (refreshall, enable-jit, ...)
//      are never intercepted.
//    - The flag lives in the App Group defaults with a 5-minute expiry per
//      leg, so a stale shortcut return hours later cannot trigger a refresh
//      or swallow a genuine sidestore:// open.
//
//  Flow:
//      begin() --run TurnOffData--> [Shortcuts] --cellular-return-->
//      claim -> refresh handler runs (cellular off, loopback route)
//            --run TurnOnData--> [Shortcuts] --cellular-return-->
//      claim -> completion(refreshSucceeded, cellularRestored: true)
//
//  If the app is killed while the user is in Shortcuts, the persisted flag
//  survives; the next launch should call `restorePendingState()` and
//  re-register a handler with `registerHandler(...)` before the return URL
//  is claimed. A claim with no handler registered parks in `.readyToRefresh`
//  instead of dropping the refresh.
//
//  iOS 15 safe.
//

import Foundation
import UIKit
import Combine

// MARK: - Settings

enum LCCellularRefreshSettings {
    static let turnOnShortcutNameKey = "LCHostCellularRefreshTurnOnShortcutName"
    static let turnOffShortcutNameKey = "LCHostCellularRefreshTurnOffShortcutName"
    static let defaultTurnOnShortcutName = "TurnOnData"
    static let defaultTurnOffShortcutName = "TurnOffData"

    static var turnOnShortcutName: String {
        get { storedName(forKey: turnOnShortcutNameKey) ?? defaultTurnOnShortcutName }
        set { storeName(newValue, forKey: turnOnShortcutNameKey) }
    }

    static var turnOffShortcutName: String {
        get { storedName(forKey: turnOffShortcutNameKey) ?? defaultTurnOffShortcutName }
        set { storeName(newValue, forKey: turnOffShortcutNameKey) }
    }

    private static func storedName(forKey key: String) -> String? {
        let raw = (LCUtils.appGroupUserDefault.string(forKey: key) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    private static func storeName(_ name: String, forKey key: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            LCUtils.appGroupUserDefault.removeObject(forKey: key)
        } else {
            LCUtils.appGroupUserDefault.set(trimmed, forKey: key)
        }
    }
}

// MARK: - Coordinator

@MainActor
final class LCCellularRefreshCoordinator: ObservableObject {
    static let shared = LCCellularRefreshCoordinator()

    enum Phase: String {
        case idle
        /// TurnOffData launched; waiting for its return claim.
        case awaitingCellularOffReturn
        /// Return claimed but no refresh handler registered yet (app was
        /// relaunched mid-flow). Parks here until registerHandler is called.
        case readyToRefresh
        /// Refresh handler is running with cellular data off.
        case refreshing
        /// TurnOnData launched; waiting for its return claim.
        case awaitingCellularOnReturn
    }

    struct Outcome {
        let refreshSucceeded: Bool
        /// False when TurnOnData could not be launched/claimed — the UI must
        /// tell the user to re-enable cellular data manually.
        let cellularRestored: Bool
        let message: String
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var statusMessage: String = ""

    /// How long a return claim stays valid, per leg.
    static let flagLifetime: TimeInterval = 5 * 60

    private enum DefaultsKey {
        static let phase = "LCHostCellularRefreshPhase"
        static let startedAt = "LCHostCellularRefreshFlagStartedAt"
        static let nonce = "LCHostCellularRefreshNonce"
    }

    private var refreshHandler: (() async -> Bool)?
    private var completion: ((Outcome) -> Void)?
    private var lastRefreshSucceeded = false

    private init() {
        restorePendingState()
    }

    // MARK: Flag state

    var isFlagLive: Bool {
        phase != .idle && !isFlagExpired
    }

    private var isFlagExpired: Bool {
        // Only the two waiting legs expire. While the refresh handler itself
        // is running (cellular off), expiring would strand the user with
        // data off; the restore leg gets a fresh window when it starts.
        guard phase == .awaitingCellularOffReturn
                || phase == .awaitingCellularOnReturn
                || phase == .readyToRefresh else { return false }
        let started = LCUtils.appGroupUserDefault.double(forKey: DefaultsKey.startedAt)
        guard started > 0 else { return true }
        return Date().timeIntervalSince1970 - started > Self.flagLifetime
    }

    /// Seconds left on the current leg's claim window (0 when idle/expired).
    var flagSecondsRemaining: Int {
        guard phase != .idle else { return 0 }
        let started = LCUtils.appGroupUserDefault.double(forKey: DefaultsKey.startedAt)
        guard started > 0 else { return 0 }
        let remaining = Self.flagLifetime - (Date().timeIntervalSince1970 - started)
        return max(0, Int(remaining.rounded()))
    }

    /// Re-reads the persisted flag (call on launch / scene activation).
    /// An expired flag is cleared; if it expired while waiting for the
    /// cellular-off return, cellular data may still be off, so TurnOnData
    /// is launched best-effort to restore it.
    func restorePendingState() {
        let defaults = LCUtils.appGroupUserDefault
        guard let raw = defaults.string(forKey: DefaultsKey.phase),
              let restored = Phase(rawValue: raw), restored != .idle else {
            phase = .idle
            return
        }
        phase = restored
        if isFlagExpired {
            let wasAwaitingOff = restored == .awaitingCellularOffReturn
                || restored == .readyToRefresh
            clearFlag()
            statusMessage = "蜂窝刷新回调已超时（5 分钟），已取消。"
            if wasAwaitingOff {
                _ = runShortcut(named: LCCellularRefreshSettings.turnOnShortcutName,
                                leg: "on")
            }
        }
    }

    // MARK: Begin / cancel

    /// Registers the refresh work + completion without starting. Call this
    /// on launch when `phase == .readyToRefresh`, or before `begin`.
    func registerHandler(refresh: @escaping () async -> Bool,
                         completion: ((Outcome) -> Void)? = nil) {
        refreshHandler = refresh
        if let completion = completion { self.completion = completion }
        if phase == .readyToRefresh {
            startRefresh()
        }
    }

    /// Starts a host cellular refresh. Returns false (without side effects)
    /// when one is already in flight or Shortcuts cannot be opened.
    @discardableResult
    func begin(refresh: @escaping () async -> Bool,
               completion: ((Outcome) -> Void)? = nil) -> Bool {
        restorePendingState()
        guard phase == .idle else {
            statusMessage = "蜂窝刷新已在进行中。"
            return false
        }
        refreshHandler = refresh
        self.completion = completion
        lastRefreshSucceeded = false

        let nonce = UUID().uuidString
        setFlag(phase: .awaitingCellularOffReturn, nonce: nonce)
        guard runShortcut(named: LCCellularRefreshSettings.turnOffShortcutName,
                          leg: "off", nonce: nonce) else {
            clearFlag()
            statusMessage = "无法打开快捷指令「\(LCCellularRefreshSettings.turnOffShortcutName)」，请确认已创建该快捷指令（设定蜂窝数据：关 + 打开回调 URL）。"
            return false
        }
        statusMessage = "正在调用快捷指令「\(LCCellularRefreshSettings.turnOffShortcutName)」关闭蜂窝数据…"
        return true
    }

    /// Cancels an in-flight flow. By default also launches TurnOnData so the
    /// user is not left with cellular data off.
    func cancel(restoreCellular: Bool = true) {
        let wasActive = phase != .idle
        clearFlag()
        refreshHandler = nil
        let done = completion
        completion = nil
        statusMessage = wasActive ? "蜂窝刷新已取消。" : statusMessage
        if wasActive && restoreCellular {
            _ = runShortcut(named: LCCellularRefreshSettings.turnOnShortcutName, leg: "on")
        }
        if wasActive {
            done?(Outcome(refreshSucceeded: false,
                          cellularRestored: restoreCellular,
                          message: "已取消"))
        }
    }

    // MARK: Return claim (wire into LCAppListView.handleURL FIRST)

    /// Claims an incoming URL if it is this flow's return. Must be consulted
    /// before the existing `sidestore://` -> embedded-SideStore routing in
    /// handleURL; returns false for everything it does not claim, leaving
    /// all existing routing untouched.
    @discardableResult
    func handleIncomingURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        let host = url.host?.lowercased() ?? ""

        if host == "cellular-return", scheme.hasPrefix("livecontainer") {
            return claimReturn(url: url, viaLegacyBareSideStore: false)
        }
        if scheme == "sidestore", Self.isBareSideStoreURL(url) {
            // Legacy shortcut return. Intercept ONLY during a live host
            // cellular refresh; otherwise this is a genuine sidestore://
            // open and belongs to the existing routing.
            guard isFlagLive,
                  phase == .awaitingCellularOffReturn || phase == .awaitingCellularOnReturn
            else { return false }
            return claimReturn(url: url, viaLegacyBareSideStore: true)
        }
        return false
    }

    /// `sidestore://` with nothing after it — the exact URL existing
    /// TurnOnData/TurnOffData shortcuts open to relaunch SideStore.
    static func isBareSideStoreURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "sidestore" else { return false }
        let host = url.host ?? ""
        let path = url.path
        let hasQuery = !(URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.isEmpty ?? true)
        return host.isEmpty && (path.isEmpty || path == "/") && !hasQuery
    }

    /// The return URL to put in the shortcuts' Open URL action, and the text
    /// input handed to the shortcut when we launch it.
    var returnURLString: String {
        let scheme = LCUtils.appUrlScheme() ?? "livecontainer"
        return "\(scheme)://cellular-return"
    }

    // MARK: Internals

    private func claimReturn(url: URL, viaLegacyBareSideStore: Bool) -> Bool {
        restorePendingState()
        guard phase == .awaitingCellularOffReturn || phase == .awaitingCellularOnReturn else {
            // Stale/duplicate cellular-return: swallow it (it is ours) but do
            // nothing. A bare sidestore:// never reaches here unless live.
            return !viaLegacyBareSideStore
        }
        guard isFlagLive else {
            // Expired between restore and claim.
            let wasAwaitingOff = phase == .awaitingCellularOffReturn
            clearFlag()
            statusMessage = "蜂窝刷新回调已超时（5 分钟），已取消。"
            if wasAwaitingOff {
                _ = runShortcut(named: LCCellularRefreshSettings.turnOnShortcutName, leg: "on")
            }
            return true
        }
        // Nonce check when the return URL carries one (our preferred URL
        // does; the legacy bare sidestore:// cannot).
        if !viaLegacyBareSideStore,
           let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let nonce = items.first(where: { $0.name == "nonce" })?.value,
           let expected = LCUtils.appGroupUserDefault.string(forKey: DefaultsKey.nonce),
           nonce != expected {
            return true // ours, but not this run — swallow, keep waiting
        }

        switch phase {
        case .awaitingCellularOffReturn:
            if refreshHandler != nil {
                startRefresh()
            } else {
                setFlag(phase: .readyToRefresh, nonce: currentNonce)
                statusMessage = "蜂窝数据已关闭，等待刷新任务就绪…"
            }
            return true
        case .awaitingCellularOnReturn:
            let succeeded = lastRefreshSucceeded
            clearFlag()
            refreshHandler = nil
            let done = completion
            completion = nil
            statusMessage = succeeded ? "蜂窝刷新完成，蜂窝数据已恢复。" : "蜂窝刷新未成功，蜂窝数据已恢复。"
            done?(Outcome(refreshSucceeded: succeeded,
                          cellularRestored: true,
                          message: statusMessage))
            return true
        default:
            return true
        }
    }

    private func startRefresh() {
        guard let handler = refreshHandler else { return }
        setFlag(phase: .refreshing, nonce: currentNonce)
        statusMessage = "蜂窝数据已关闭，正在刷新签名…"
        Task { @MainActor [weak self] in
            let succeeded = await handler()
            guard let self = self, self.phase == .refreshing else { return }
            self.lastRefreshSucceeded = succeeded
            // Fresh 5-minute window for the restore leg.
            self.setFlag(phase: .awaitingCellularOnReturn, nonce: self.currentNonce)
            if self.runShortcut(named: LCCellularRefreshSettings.turnOnShortcutName,
                                leg: "on", nonce: self.currentNonce) {
                self.statusMessage = "刷新\(succeeded ? "完成" : "未成功")，正在调用快捷指令「\(LCCellularRefreshSettings.turnOnShortcutName)」恢复蜂窝数据…"
            } else {
                self.clearFlag()
                self.refreshHandler = nil
                let done = self.completion
                self.completion = nil
                self.statusMessage = "刷新\(succeeded ? "完成" : "未成功")，但无法打开快捷指令「\(LCCellularRefreshSettings.turnOnShortcutName)」，请手动重新打开蜂窝数据。"
                done?(Outcome(refreshSucceeded: succeeded,
                              cellularRestored: false,
                              message: self.statusMessage))
            }
        }
    }

    private var currentNonce: String {
        LCUtils.appGroupUserDefault.string(forKey: DefaultsKey.nonce) ?? UUID().uuidString
    }

    private func setFlag(phase newPhase: Phase, nonce: String) {
        phase = newPhase
        let defaults = LCUtils.appGroupUserDefault
        defaults.set(newPhase.rawValue, forKey: DefaultsKey.phase)
        defaults.set(Date().timeIntervalSince1970, forKey: DefaultsKey.startedAt)
        defaults.set(nonce, forKey: DefaultsKey.nonce)
    }

    private func clearFlag() {
        phase = .idle
        let defaults = LCUtils.appGroupUserDefault
        defaults.removeObject(forKey: DefaultsKey.phase)
        defaults.removeObject(forKey: DefaultsKey.startedAt)
        defaults.removeObject(forKey: DefaultsKey.nonce)
    }

    /// Launches a user shortcut with the return URL as text input, so a
    /// shortcut whose second action is "Open URL: Shortcut Input" works as
    /// well as one with the URL hardcoded.
    @discardableResult
    private func runShortcut(named name: String, leg: String, nonce: String? = nil) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var returnURL = "\(returnURLString)?leg=\(leg)"
        if let nonce = nonce {
            returnURL += "&nonce=\(nonce)"
        }
        let encName = LCURLQueryEncoder.encodeValue(trimmed)
        let encInput = LCURLQueryEncoder.encodeValue(returnURL)
        guard let url = URL(string: "shortcuts://run-shortcut?name=\(encName)&input=text&text=\(encInput)"),
              UIApplication.shared.canOpenURL(url) else { return false }
        UIApplication.shared.open(url)
        return true
    }
}
