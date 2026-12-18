//
//  LCRunningGuestRegistry.swift
//  LiveContainer
//
//  Custom v12: single source of truth for "guest is alive" so the
//  container-home running indicator (green dot) shows persistently in
//  BOTH virtual-window and native-window multitask modes. Previously the
//  indicator read LCAppModel.isAppRunning, which is only a
//  launch-in-progress flag reset right after launch — hence the dot
//  vanished while the guest kept running (device finding 2026-12-15).
//

import Foundation
import UIKit

@objc final class LCRunningGuestRegistry: NSObject, ObservableObject {
    @objc static let shared = LCRunningGuestRegistry()

    /// dataUUIDs of guests currently alive (either multitask mode).
    @Published private(set) var runningDataUUIDs: Set<String> = []
    private var pids: [String: Int32] = [:]
    private let lock = NSLock()

    private override init() { super.init() }

    @objc func registerGuest(dataUUID: String, pid: Int32) {
        lock.lock()
        pids[dataUUID] = pid
        lock.unlock()
        DispatchQueue.main.async {
            self.runningDataUUIDs.insert(dataUUID)
        }
    }

    @objc func unregisterGuest(dataUUID: String) {
        lock.lock()
        pids.removeValue(forKey: dataUUID)
        lock.unlock()
        DispatchQueue.main.async {
            self.runningDataUUIDs.remove(dataUUID)
        }
    }

    /// Custom v20: stop live guests for the given containers (used
    /// before uninstall so files are not deleted under a running app).
    func killGuests(dataUUIDs: [String]) {
        lock.lock()
        let targets = dataUUIDs.compactMap { pids[$0] }
        lock.unlock()
        for pid in targets where pid > 0 {
            kill(pid, SIGKILL)
        }
        for uuid in dataUUIDs {
            unregisterGuest(dataUUID: uuid)
        }
    }

    /// True if any of the given container folder names has a live guest.
    /// Dead pids are pruned lazily so a killed guest never keeps its dot.
    func isRunning(dataUUIDs: [String]) -> Bool {
        var alive = false
        var dead: [String] = []
        lock.lock()
        for uuid in dataUUIDs {
            guard let pid = pids[uuid] else { continue }
            if pid > 0 && getpgid(pid) <= 0 {
                dead.append(uuid)
            } else {
                alive = true
            }
        }
        for uuid in dead { pids.removeValue(forKey: uuid) }
        lock.unlock()
        if !dead.isEmpty {
            DispatchQueue.main.async {
                for uuid in dead { self.runningDataUUIDs.remove(uuid) }
            }
        }
        return alive
    }
}

/// ObjC-facing helpers for the decorated window title bar / menu.
@objc final class LCWindowMenuFacade: NSObject {

    /// Guest app icon for the title bar, looked up by relative bundle path.
    @objc static func icon(forBundlePath bundlePath: String) -> UIImage? {
        let model = DataManager.shared.model
        let dark = LCUtils.appGroupUserDefault.bool(forKey: "darkModeIcon")
        if let app = model.apps.first(where: { $0.appInfo.relativeBundlePath == bundlePath }) {
            return app.appInfo.iconIsDarkIcon(dark)
        }
        if let app = model.hiddenApps.first(where: { $0.appInfo.relativeBundlePath == bundlePath }) {
            return app.appInfo.iconIsDarkIcon(dark)
        }
        return nil
    }

    /// StikDebug one-tap JIT for an already-running guest, using the same
    /// verified stikjit:// route as the app-list JIT flow.
    @objc static func openJIT(pid: Int32) {
        guard pid > 0,
              let bundleId = Bundle.main.bundleIdentifier,
              let url = URL(string: "stikjit://enable-jit?bundle-id=\(bundleId)&pid=\(pid)") else { return }
        UIApplication.shared.open(url)
    }

    // MARK: Per-window keep-alive (reference-counted in the manager)

    @objc static func setWindowKeepAlive(_ on: Bool, windowId: String) {
        Task { @MainActor in
            LCBackgroundKeepAliveManager.shared.setWindowKeepAlive(on, windowId: windowId)
        }
    }

    @objc static func isWindowKeepAlive(_ windowId: String) -> Bool {
        // Read synchronously from the defaults mirror the manager maintains.
        let ids = LCUtils.appGroupUserDefault.stringArray(forKey: "LCWindowKeepAliveIds") ?? []
        return ids.contains(windowId)
    }

    /// Explicit user restart: bypasses auto-restart toggles/manual-close
    /// gating, but still waits for the old process to actually die.
    @objc static func restartGuest(bundleId: String, dataUUID: String, pid: Int32) {
        MultitaskRelaunchManager.restartGuestExplicitly(bundleId: bundleId, dataUUID: dataUUID, pid: pid)
    }

    // MARK: Window frame hand-off across an explicit restart

    private static let frameKeyPrefix = "LCRestartWindowFrame."

    @objc static func saveWindowFrame(_ frame: CGRect, dataUUID: String) {
        LCUtils.appGroupUserDefault.set(NSCoder.string(for: frame), forKey: frameKeyPrefix + dataUUID)
    }

    @objc static func consumeWindowFrame(dataUUID: String) -> CGRect {
        let key = frameKeyPrefix + dataUUID
        guard let str = LCUtils.appGroupUserDefault.string(forKey: key) else { return .zero }
        LCUtils.appGroupUserDefault.removeObject(forKey: key)
        return NSCoder.cgRect(for: str)
    }

    // MARK: Custom v15 live window-mode migration (virtual ⇄ native)
    //
    // Gnoix mechanism (oilycn/Gnoix source, GnoixMultitaskManager
    // openInNativeWindow/attachSessionToNativeScene): the SAME guest
    // scene VC is detached from the floating window and re-attached as
    // root of a new system window scene; its viewDidMoveToWindow
    // re-registers settings diffs on the new scene and refreshes the
    // scene frame. Guest process never restarts.
    //
    // Our v13 attempt black-screened because AppSceneVC
    // viewDidMoveToWindow nilled the delegate on detach (settings
    // forwarding died) and settings-diff registration stayed bound to
    // the old host scene. v15 fixes both in AppSceneVC
    // (prepareForRehost/finishRehost + per-scene diff registration)
    // and adopts the stashed VC in the native SwiftUI window instead
    // of creating a fresh guest. v14 restart switching is removed:
    // native→virtual restart white-screened on device.

    private static var liveSceneVCs: [String: WeakSceneVC] = [:]

    private final class WeakSceneVC {
        weak var vc: UIViewController?
        init(_ vc: UIViewController) { self.vc = vc }
    }

    @objc static func registerSceneVC(_ vc: UIViewController, dataUUID: String) {
        liveSceneVCs[dataUUID] = WeakSceneVC(vc)
    }

    @available(iOS 16.0, *)
    static func sceneVC(dataUUID: String) -> AppSceneViewController? {
        liveSceneVCs[dataUUID]?.vc as? AppSceneViewController
    }

    /// Guest VCs in transit virtual→native, plus their decorated shell
    /// kept alive for fallback if the native scene never adopts.
    // Type-erased to UIViewController: AppSceneVC/Decorated are iOS 16+
    // and this facade must compile for the iOS 15 deployment target.
    private static var pendingNativeAdoptions: [String: (vc: UIViewController, decorated: UIViewController)] = [:]

    @objc static func stashSceneVCForNativeAdoption(_ vc: UIViewController, dataUUID: String, decorated: UIViewController) {
        pendingNativeAdoptions[dataUUID] = (vc, decorated)
    }

    /// Called by the native window's representable: adopt the in-transit
    /// guest instead of launching a new one. Returns nil for fresh launches.
    @available(iOS 16.0, *)
    static func takeNativeAdoption(dataUUID: String) -> AppSceneViewController? {
        guard let vc = pendingNativeAdoptions.removeValue(forKey: dataUUID)?.vc as? AppSceneViewController, vc.isAppRunning else {
            return nil
        }
        return vc
    }

    @objc static func openNativeWindowForAdoption(displayName: String, bundleId: String, dataUUID: String) {
        if #available(iOS 16.1, *) {
            MultitaskWindowManager.openAppWindow(displayName: displayName, dataUUID: dataUUID, bundleId: bundleId, pidCallback: nil)
            // Dock removal of the virtual entry is async; add after it
            // lands so the native entry is not deduped away.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MultitaskDockManager.shared.addRunningApp(displayName, appUUID: dataUUID, view: nil)
            }
        }
        // Fallback: if the native scene never adopts (request failed),
        // put the guest back into its decorated window rather than
        // leaving it windowless.
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if #available(iOS 16.0, *),
               let pending = pendingNativeAdoptions.removeValue(forKey: dataUUID),
               let decorated = pending.decorated as? DecoratedAppSceneViewController {
                decorated.reattachGuestAfterFailedNativeMigration()
            }
        }
    }

    /// Native → virtual LIVE rehost: wrap the same guest VC in a fresh
    /// decorated window on the main host scene and bring that scene
    /// forward. Caller destroys the native scene afterwards.
    /// Returns false (guest left untouched in native window) if no
    /// host scene is available.
    @available(iOS 16.0, *)
    static func switchGuestToVirtualLive(displayName: String, bundleId: String, dataUUID: String, vc: AppSceneViewController, excludingScene: UIWindowScene?) -> Bool {
        // Custom v18: host scene MUST be the scene owning
        // windowHostingView (main tab scene). Picking any foreground
        // scene could land on another native guest window; parenting
        // the decorated window (view in main scene) under that
        // scene's hosting controller crashed on return-to-virtual.
        let hostingWindow = MultitaskDockManager.shared.windowHostingView.window
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0 != excludingScene && $0.session.role == .windowApplication }
        let hostScene = scenes.first(where: { $0 == hostingWindow?.windowScene })
            ?? scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        guard let hostScene, hostScene != excludingScene,
              let rootVC = hostingWindow?.rootViewController ?? hostScene.keyWindow?.rootViewController else {
            return false
        }
        _ = DecoratedAppSceneViewController(windowName: displayName, bundleId: bundleId, dataUUID: dataUUID, rootVC: rootVC, existingSceneVC: vc)
        // Bring the main scene forward so the user lands on the
        // floating window (v14 restart return white-screened partly
        // because the user was left on the dying native card).
        UIApplication.shared.requestSceneSessionActivation(hostScene.session, userActivity: nil, options: nil) { _ in }
        return true
    }
}
