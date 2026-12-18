//
//  MultitaskAppWindow.swift
//  LiveContainer
//
//  Created by s s on 2025/5/17.
//
import SwiftUI

@available(iOS 16.1, *)
struct MultitaskAppInfo {
    var displayName: String
    var dataUUID: String
    var bundleId: String
    
    init(displayName: String, dataUUID: String, bundleId: String) {
        self.displayName = displayName
        self.dataUUID = dataUUID
        self.bundleId = bundleId
    }
}

@available(iOS 16.1, *)
@objc class MultitaskWindowManager: NSObject {
    @Environment(\.openWindow) static var openWindow
    static var appDict: [String: MultitaskAppInfo] = [:]
    
    @objc class func openAppWindow(displayName: String, dataUUID: String, bundleId: String, pidCallback: ((NSNumber, Error?) -> Void)?) {
        DataManager.shared.model.enableMultipleWindow = true
        DataManager.shared.model.pidCallback = pidCallback
        appDict[dataUUID] = MultitaskAppInfo(displayName: displayName, dataUUID: dataUUID, bundleId: bundleId)
        openWindow(id: "appView", value: dataUUID)
    }
    
    @objc class func openExistingAppWindow(dataUUID: String) -> Bool {
        for a in appDict {
            if a.value.dataUUID == dataUUID {
                openWindow(id: "appView", value: a.key)
                return true
            }
        }
        return false
    }
}

@available(iOS 16.1, *)
struct AppSceneViewSwiftUI: UIViewControllerRepresentable {
    @Binding var show: Bool
    /// Custom v13: when migrating back to a virtual window, scene
    /// teardown must NOT terminate the guest.
    @Binding var isMigrating: Bool
    let bundleId: String
    let dataUUID: String
    let initSize: CGSize
    let onAppInitialize: (Int32, Error?) -> Void

    class Coordinator: NSObject, AppSceneViewControllerDelegate {
        let onExit: () -> Void
        let onAppInitialize: (Int32, Error?) -> Void
        weak var sceneVC: AppSceneViewController?
        init(onAppInitialize: @escaping (Int32, Error?) -> Void, onExit: @escaping () -> Void) {
            self.onAppInitialize = onAppInitialize
            self.onExit = onExit
        }
        
        func appSceneVCAppDidExit(_: AppSceneViewController!) {
            onExit()
        }
        
        func appSceneVC(_ vc: AppSceneViewController!, didInitializeWithError error: (any Error)!) {
            DispatchQueue.main.async {
                (vc.view.window?.windowScene?.statusBarManager as? LCStatusBarManager)?.nativeWindowViewController = vc
            }
            onAppInitialize(vc.pid, error)
        }
        
        func appSceneVCWillActivateScene(_ vc: AppSceneViewController!) {
            vc.updateSettings { settings in
                guard let settings else { return }
                let defaultInsets = vc.view.window?.safeAreaInsets ?? .zero
                settings.peripheryInsets = defaultInsets
                settings.safeAreaInsetsPortrait = defaultInsets
                settings.deviceOrientation = UIDevice.current.orientation
                settings.setInterfaceOrientation(UIApplication.shared.statusBarOrientation)
                if(settings.interfaceOrientation().isLandscape) {
                    settings.setFrame(CGRect(x: 0, y: 0, width: vc.view.frame.size.height, height: vc.view.frame.size.width))
                } else {
                    settings.setFrame(CGRect(x: 0, y: 0, width: vc.view.frame.size.width, height: vc.view.frame.size.height))
                }
            }
            // fix live resize
            vc.contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        
        func appSceneVC(_ vc: AppSceneViewController!, didUpdateFrom settings: UIMutableApplicationSceneSettings!, transitionContext context: Any!, lifecycleActionType actionType: UInt32) {
            settings.interruptionPolicy = 0
            //settings.peripheryInsets = vc.view.window?.safeAreaInsets ?? .zero
            vc.presenter.scene.updateSettings(settings, withTransitionContext: context, completion: nil)
            // Not sure what actionType 2 is, but it's only set when this scene enters foreground, so we can pass URL scheme here
            if actionType == 2, let launchUrl = UserDefaults.standard.string(forKey: "launchAppUrlScheme") {
                UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
                vc.openURLScheme(launchUrl)
            }
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(onAppInitialize: onAppInitialize, onExit: {
            show = false
        })
    }
    
    func makeUIViewController(context: Context) -> UIViewController {
        // Custom v15: live virtual→native migration — adopt the
        // in-transit guest VC (same process) instead of launching anew.
        if let adopted = LCWindowMenuFacade.takeNativeAdoption(dataUUID: dataUUID) {
            adopted.delegate = context.coordinator
            context.coordinator.sceneVC = adopted
            LCWindowMenuFacade.registerSceneVC(adopted, dataUUID: dataUUID)
            adopted.view.translatesAutoresizingMaskIntoConstraints = true
            adopted.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            adopted.finishRehost()
            let pid = adopted.pid
            DispatchQueue.main.async {
                self.onAppInitialize(pid, nil)
            }
            return adopted
        }
        let vc = AppSceneViewController(bundleId: bundleId, dataUUID: dataUUID, delegate: context.coordinator)!
        context.coordinator.sceneVC = vc
        LCWindowMenuFacade.registerSceneVC(vc, dataUUID: dataUUID)
        return vc
    }

    // Custom v15: on live return-to-virtual the guest VC has already
    // been re-parented into a decorated window; dismantling this
    // representable must not tear it down.
    static func dismantleUIViewController(_ vc: UIViewController, coordinator: Coordinator) {}

    func updateUIViewController(_ vc: UIViewController, context: Context) {
        if let vc = vc as? AppSceneViewController {
            if !show && !isMigrating {
                vc.terminate()
            }
        }
    }
}

@available(iOS 16.1, *)
struct MultitaskAppWindow: View {
    @State var show = true
    @State var pid = 0
    @State var appInfo: MultitaskAppInfo? = nil
    @State var errorMessage: String? = nil
    @State private var hasScheduledAutoClose = false
    @State private var didRequestManualClose = false
    /// Custom v13: migrating back to a virtual window — teardown of this
    /// scene must not terminate/unregister the guest.
    @State private var isMigrating = false
    @State private var keepAliveOn = false
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @Environment(\.openWindow) var openWindow
    // Custom v19: SwiftUI-managed WindowGroup scenes must be closed
    // through SwiftUI (dismissWindow, iOS 17+); a UIKit destruction
    // request alone leaves the session in the app switcher because
    // SwiftUI's scene graph still considers the window open and
    // restores it. The action is captured by a helper view below
    // because this struct is iOS 16.1-available.
    @State private var dismissWindowBox = DismissWindowBox()
    @AppStorage("LCMultitaskMode", store: LCUtils.appGroupUserDefault) var multitaskMode: MultitaskMode = .virtualWindow
    @AppStorage("LCSkipTerminatedScreen", store: LCUtils.appGroupUserDefault) var skipTerminatedScreen = false
    @AppStorage("LCBackgroundAutoRestartEnabled", store: LCUtils.appGroupUserDefault) var backgroundAutoRestart = true
    @AppStorage("LCCrashAutoReconnectEnabled", store: LCUtils.appGroupUserDefault) var crashAutoReconnect = true
    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    init(id: String) {
        guard let appInfo = MultitaskWindowManager.appDict[id] else {
            return
        }
        _appInfo = State(initialValue: appInfo)
    }
    
    var body: some View {
        let isVirtualWindowMode = multitaskMode == .virtualWindow
        if show, let appInfo {
            GeometryReader { geometry in
                AppSceneViewSwiftUI(show: $show, isMigrating: $isMigrating, bundleId: appInfo.bundleId, dataUUID: appInfo.dataUUID, initSize: geometry.size,
                                    onAppInitialize: { pid, error in
                    DispatchQueue.main.async {
                        if error == nil {
                            self.pid = Int(pid)
                            // Custom v12: running registry (native mode).
                            LCRunningGuestRegistry.shared.registerGuest(dataUUID: appInfo.dataUUID, pid: pid)
                        } else {
                            self.errorMessage = error?.localizedDescription
                        }
                        DataManager.shared.model.pidCallback?(NSNumber(value: pid), error)
                        DataManager.shared.model.pidCallback = nil
                    }
                })
                .background(.black)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(.all, edges: .all)
            .background { dismissWindowCapture }
            .navigationTitle(Text("\(appInfo.displayName) - \(String(pid))"))
            .overlay(alignment: .topTrailing) {
                nativeWindowMenu(appInfo: appInfo)
            }
            .onAppear {
                keepAliveOn = LCWindowMenuFacade.isWindowKeepAlive(appInfo.dataUUID)
            }
            .onChange(of: show) { newValue in
                if !newValue && !isMigrating {
                    LCRunningGuestRegistry.shared.unregisterGuest(dataUUID: appInfo.dataUUID)
                }
            }
            .onDisappear {
                if !isMigrating {
                    LCRunningGuestRegistry.shared.unregisterGuest(dataUUID: appInfo.dataUUID)
                }
            }
            .onReceive(pub) { out in
                if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                    show = false
                }
            }
            
        } else if !isMigrating && (skipTerminatedScreen || backgroundAutoRestart || crashAutoReconnect) && isVirtualWindowMode, appInfo != nil {
            Color.clear
                .ignoresSafeArea(.all, edges: .all)
                .onAppear {
                    guard !didRequestManualClose else { return }
                    if let appInfo {
                        MultitaskRelaunchManager.scheduleRelaunchIfNeeded(bundleId: appInfo.bundleId, dataUUID: appInfo.dataUUID, isManualTermination: false, pid: Int32(pid))
                    }
                    if !hasScheduledAutoClose {
                        hasScheduledAutoClose = true
                        DispatchQueue.main.async {
                            requestSceneDestruction(isManual: false)
                        }
                    }
                }
        } else if isMigrating {
            // Custom v15: live return-to-virtual in progress; this
            // native scene is being destroyed, guest keeps running.
            Color.clear.ignoresSafeArea(.all, edges: .all)
        } else {
            VStack {
                Text("lc.multitaskAppWindow.appTerminated".loc)
                    .font(.largeTitle)
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(.body, design: .monospaced))
                    Button("lc.common.copy".loc) {
                        UIPasteboard.general.string = errorMessage
                        requestSceneDestruction(isManual: true)
                    }
                    .buttonStyle(.bordered)
                }
                Button("lc.common.close".loc) {
                    requestSceneDestruction(isManual: true)
                }
                .buttonStyle(.bordered)
            }.onAppear {
                // appInfo == nil indicates this is the first scene opened in this launch. We don't want this so we open lc's main scene and close this view
                // however lc's main view may already be starting in another scene so we wait a bit before opening the main view
                // also we have to keep the view open for a little bit otherwise lc will be killed by iOS
                if appInfo == nil {
                    if DataManager.shared.model.mainWindowOpened {
                        requestSceneDestruction()
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            if !DataManager.shared.model.mainWindowOpened {
                                openWindow(id: "Main")
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                requestSceneDestruction()
                            }
                        }
                    }
                }
            }
        }
    }
    
    @ViewBuilder
    private var dismissWindowCapture: some View {
        if #available(iOS 17.0, *) {
            DismissWindowCaptureView(box: dismissWindowBox)
        } else {
            Color.clear
        }
    }

    /// Custom v14/v15: native-window menu attached directly to the guest
    /// window (UIKit button pinned inside the window's top-trailing
    /// corner, menu anchored to it). v13's SwiftUI Menu overlay
    /// collapsed into an icon-only capsule on device; user call:
    /// remove the floating layer, stick it on the app. Full labels.
    @ViewBuilder
    private func nativeWindowMenu(appInfo: MultitaskAppInfo) -> some View {
        NativeWindowMenuButton(
            pid: pid,
            keepAliveOn: keepAliveOn,
            onSwitchToVirtual: { switchToVirtualWindow(appInfo: appInfo) },
            onCopyPid: { UIPasteboard.general.string = String(pid) },
            onJIT: { LCWindowMenuFacade.openJIT(pid: Int32(pid)) },
            onPiP: {
                if let vc = LCWindowMenuFacade.sceneVC(dataUUID: appInfo.dataUUID) {
                    if PiPManager.shared!.isPiP(withVC: vc) {
                        PiPManager.shared!.stopPiP()
                    } else {
                        PiPManager.shared!.startPiP(withVC: vc)
                    }
                }
            },
            onToggleKeepAlive: {
                keepAliveOn.toggle()
                LCWindowMenuFacade.setWindowKeepAlive(keepAliveOn, windowId: appInfo.dataUUID)
            },
            onRestart: { restartNativeGuest(appInfo: appInfo) }
        )
        .fixedSize()
        // Custom v16: small round button attached to the window's
        // top-trailing corner below the system title bar — Gnoix has
        // no floating capsule layer; the 88x40 menu pill floated,
        // spaced wide and got clipped.
        .padding(.top, 46)
        .padding(.trailing, 8)
    }

    /// Native → virtual LIVE rehost (no restart): same guest VC gets
    /// wrapped in a decorated floating window on the main scene, then
    /// this native scene is destroyed. If no host scene exists the
    /// guest stays put — no white-screen path.
    private func switchToVirtualWindow(appInfo: MultitaskAppInfo) {
        guard !isMigrating, let vc = LCWindowMenuFacade.sceneVC(dataUUID: appInfo.dataUUID), vc.isAppRunning else { return }
        if PiPManager.shared!.isPiP(withVC: vc) {
            PiPManager.shared!.stopPiP()
        }
        // Custom v16: capture the NATIVE scene session from the
        // guest's own window before rehosting. sceneDelegate.window
        // is set from keyWindow in willConnectTo (often nil then),
        // so requestSceneDestruction silently no-opped and the
        // native card lingered in the app switcher.
        let nativeSession = vc.view.window?.windowScene?.session
        let currentScene = vc.view.window?.windowScene ?? sceneDelegate.window?.windowScene
        vc.prepareForRehost(toNative: false)
        guard LCWindowMenuFacade.switchGuestToVirtualLive(displayName: appInfo.displayName, bundleId: appInfo.bundleId, dataUUID: appInfo.dataUUID, vc: vc, excludingScene: currentScene) else {
            vc.finishRehost()
            return
        }
        isMigrating = true
        MultitaskWindowManager.appDict.removeValue(forKey: appInfo.dataUUID)
        // Custom v19: close this SwiftUI window through SwiftUI
        // first (dismissWindow removes the switcher card); UIKit
        // session destruction is only a fallback if the session is
        // still connected afterwards. v16-v18 relied on UIKit
        // destruction alone and the card lingered every time.
        dismissWindowBox.action?(appInfo.dataUUID)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            requestSceneDestruction(isManual: true, session: nativeSession)
        }
    }

    private func restartNativeGuest(appInfo: MultitaskAppInfo) {
        let oldPid = Int32(pid)
        if let vc = LCWindowMenuFacade.sceneVC(dataUUID: appInfo.dataUUID) {
            vc.terminate()
        }
        show = false
        LCWindowMenuFacade.restartGuest(bundleId: appInfo.bundleId, dataUUID: appInfo.dataUUID, pid: oldPid)
        requestSceneDestruction(isManual: true)
    }

    private func requestSceneDestruction(isManual: Bool = false, session explicitSession: UISceneSession? = nil) {
        if isManual {
            didRequestManualClose = true
        }
        // Custom v19: manual close of a known guest window also goes
        // through SwiftUI dismissal so no switcher card is left.
        if isManual, explicitSession == nil, let appInfo {
            dismissWindowBox.action?(appInfo.dataUUID)
        }
        guard let session = explicitSession ?? sceneDelegate.window?.windowScene?.session else { return }
        // Custom v18: native card still lingered after return-to-
        // virtual on device. Destruction must be issued AFTER the
        // guest VC is detached/rehosted (callers capture the session
        // before detaching) and retried until the session is actually
        // gone from connectedScenes — a single fire-and-forget request
        // raced SwiftUI scene teardown and silently left the card.
        Self.destroySceneSession(session, attempt: 0)
    }

    private static func destroySceneSession(_ session: UISceneSession, attempt: Int) {
        let stillConnected = UIApplication.shared.connectedScenes.contains { $0.session == session }
        guard stillConnected, attempt < 6 else { return }
        let options = UIWindowSceneDestructionRequestOptions()
        if #available(iOS 17.0, *) {
            options.windowDismissalAnimation = .standard
        }
        UIApplication.shared.requestSceneSessionDestruction(session, options: options) { error in
            // Custom v18 compile fix: this SDK's error handler passes a
            // non-optional Error, so no conditional binding.
            print("[LC] scene destruction attempt \(attempt) error: \(error)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                destroySceneSession(session, attempt: attempt + 1)
            }
        }
    }
}

@objcMembers
class MultitaskRelaunchManager: NSObject {
    private static var pendingKeys: Set<String> = []
    private static var relaunchHistory: [String: [Date]] = [:]
    private static let pendingLock = NSLock()

    // Custom: independent toggles in the 后台与显示 settings page, both
    // default on (unset means on). Background-killed guests are gated by
    // LCBackgroundAutoRestartEnabled; guests that exit while the host is in
    // foreground (crash) by LCCrashAutoReconnectEnabled.
    static func isAutoRestartEnabled(hostInBackground: Bool) -> Bool {
        let defaults = LCUtils.appGroupUserDefault
        let key = hostInBackground ? "LCBackgroundAutoRestartEnabled" : "LCCrashAutoReconnectEnabled"
        if defaults.object(forKey: key) == nil {
            return true
        }
        return defaults.bool(forKey: key)
    }

    static func scheduleRelaunchIfNeeded(bundleId: String, dataUUID: String, isManualTermination: Bool, pid: Int32 = 0) {
        // Custom v10 false-trigger guard: never relaunch a guest whose
        // process is still alive.
        if pid > 0 && getpgid(pid) > 0 {
            return
        }
        let defaults = LCUtils.appGroupUserDefault
        let multitaskMode = MultitaskMode(rawValue: defaults.integer(forKey: "LCMultitaskMode")) ?? .virtualWindow
        let hostInBackground = Thread.isMainThread
            ? UIApplication.shared.applicationState != .active
            : true
        guard isAutoRestartEnabled(hostInBackground: hostInBackground),
              multitaskMode == .virtualWindow,
              !isManualTermination else { return }

        let key = "\(bundleId)#\(dataUUID)"
        // Custom: cap relaunches so a guest that crashes on launch cannot loop.
        guard recordRelaunchAttemptIfAllowed(key: key) else { return }
        guard markPendingIfNeeded(key: key) else { return }
        
        Task {
            defer { clearPending(key: key) }
            try? await Task.sleep(nanoseconds: 500_000_000)
            await relaunchApp(bundleId: bundleId, dataUUID: dataUUID)
        }
    }
    
    private static func recordRelaunchAttemptIfAllowed(key: String) -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        let cutoff = Date.now.addingTimeInterval(-300)
        var attempts = (relaunchHistory[key] ?? []).filter { $0 > cutoff }
        guard attempts.count < 3 else {
            relaunchHistory[key] = attempts
            return false
        }
        attempts.append(.now)
        relaunchHistory[key] = attempts
        return true
    }

    private static func markPendingIfNeeded(key: String) -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        if pendingKeys.contains(key) {
            return false
        }
        pendingKeys.insert(key)
        return true
    }
    
    private static func clearPending(key: String) {
        pendingLock.lock()
        pendingKeys.remove(key)
        pendingLock.unlock()
    }
    
    /// Custom v12: explicit user-requested restart from the window menu.
    /// Bypasses auto-restart toggles and manual-close gating; waits for the
    /// old process to die before relaunching so containers never collide.
    static func restartGuestExplicitly(bundleId: String, dataUUID: String, pid: Int32) {
        Task {
            if pid > 0 {
                for _ in 0..<50 {
                    if getpgid(pid) <= 0 { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            LCRunningGuestRegistry.shared.unregisterGuest(dataUUID: dataUUID)
            guard let appModel = await MainActor.run(body: { lookupAppModel(bundleId: bundleId) }) else { return }
            do {
                try await appModel.runApp(multitask: true, containerFolderName: dataUUID)
            } catch {
                print("Failed to restart \(bundleId): \(error)")
            }
        }
    }

    private static func relaunchApp(bundleId: String, dataUUID: String) async {
        guard let appModel = await MainActor.run(body: { lookupAppModel(bundleId: bundleId) }),
              appModel.appInfo.lastLaunched.distance(to: .now) > 2
        else {
            return
        }
        
        do {
            try await appModel.runApp(multitask: true, containerFolderName: dataUUID)
        } catch {
            print("Failed to restart \(bundleId): \(error)")
        }
    }
    
    @MainActor private static func lookupAppModel(bundleId: String) -> LCAppModel? {
        let sharedModel = DataManager.shared.model
        if let app = sharedModel.apps.first(where: { $0.appInfo.relativeBundlePath == bundleId }) {
            return app
        }
        return sharedModel.hiddenApps.first(where: { $0.appInfo.relativeBundlePath == bundleId })
    }
}

/// Custom v14: UIKit menu button stuck on the native guest window.
/// Menu is anchored to the button inside the window — no separate
/// floating layer, no icon-only collapse, full item labels.
@available(iOS 16.1, *)
struct NativeWindowMenuButton: UIViewRepresentable {
    var pid: Int
    var keepAliveOn: Bool
    var onSwitchToVirtual: () -> Void
    var onCopyPid: () -> Void
    var onJIT: () -> Void
    var onPiP: () -> Void
    var onToggleKeepAlive: () -> Void
    var onRestart: () -> Void

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        let image = UIImage(systemName: "ellipsis.circle.fill",
                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        button.setImage(image, for: .normal)
        button.tintColor = .secondaryLabel
        button.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.9)
        button.layer.cornerRadius = 14
        button.clipsToBounds = true
        button.showsMenuAsPrimaryAction = true
        button.menu = buildMenu()
        button.accessibilityLabel = "窗口菜单"
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        CGSize(width: 28, height: 28)
    }

    func updateUIView(_ button: UIButton, context: Context) {
        button.menu = buildMenu()
    }

    private func buildMenu() -> UIMenu {
        let switchItem = UIAction(title: "收回小窗", image: UIImage(systemName: "rectangle.on.rectangle")) { _ in onSwitchToVirtual() }
        let copyItem = UIAction(title: "复制 PID (\(pid))", image: UIImage(systemName: "doc.on.doc")) { _ in onCopyPid() }
        let jitItem = UIAction(title: "StikDebug JIT", image: UIImage(systemName: "bolt.fill")) { _ in onJIT() }
        let pipItem = UIAction(title: "系统画中画 (PiP)", image: UIImage(systemName: "pip.enter")) { _ in onPiP() }
        let keepAliveItem = UIAction(title: "后台保活运行", image: UIImage(systemName: "heart.fill"), state: keepAliveOn ? .on : .off) { _ in onToggleKeepAlive() }
        let restartItem = UIAction(title: "重启进程", image: UIImage(systemName: "arrow.clockwise"), attributes: .destructive) { _ in onRestart() }
        return UIMenu(children: [
            switchItem,
            UIMenu(options: .displayInline, children: [copyItem, jitItem, pipItem, keepAliveItem]),
            restartItem
        ])
    }
}


/// Custom v19: box capturing SwiftUI's dismissWindow action (iOS 17+)
/// so the iOS 16.1-available MultitaskAppWindow can close its own
/// WindowGroup scene through SwiftUI.
final class DismissWindowBox {
    var action: ((String) -> Void)?
}

@available(iOS 17.0, *)
private struct DismissWindowCaptureView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    let box: DismissWindowBox
    var body: some View {
        Color.clear.onAppear {
            box.action = { value in
                dismissWindow(id: "appView", value: value)
            }
        }
    }
}
