//
//  TabView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI

struct LCTabView: View {
    @State var errorShow = false
    @State var crashReportShow = false
    @State var errorInfo = ""
    // V36: 文件 App 分享/打开方式选缝合怪打开的扩展包
    @State var extensionImportMessage: String?
    @State var pendingExtensionReplace: (url: URL, name: String)?
    
    @EnvironmentObject var sharedModel : SharedModel
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @State var shouldToggleMainWindowOpen = false
    @Environment(\.scenePhase) var scenePhase
    @StateObject var downloadHelper = DownloadHelper()
    // V39: 扩展正在播放外壳状态（迷你条/全屏承载全局挂载）
    @ObservedObject var extensionShellState = LCExtensionShellState.shared

    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    
    var body: some View {
        ZStack {
        TabView(selection: $sharedModel.selectedTab) {
            LCAppListView()
                .tabItem {
                    Label("lc.tabView.apps".loc, systemImage: "square.stack.3d.up.fill")
                }
                .badge(sharedModel.tabBadges[.apps].map { Text(verbatim: $0) })
                .tag(LCTabIdentifier.apps)
            LCCertSignView()
                .tabItem {
                    Label("证书", systemImage: "checkmark.seal.fill")
                }
                .badge(sharedModel.tabBadges[.certSign].map { Text(verbatim: $0) })
                .tag(LCTabIdentifier.certSign)
            LCSettingsView()
                .tabItem {
                    Label("lc.tabView.settings".loc, systemImage: "gearshape.fill")
                }
                .badge(sharedModel.tabBadges[.settings].map { Text(verbatim: $0) })
                .tag(LCTabIdentifier.settings)
        }
        // V39: 照 Gnoix ContentView 全局挂载正在播放承载：
        // 全屏播放器 presenter 常驻，迷你条有曲目时悬浮底栏上方。
        // tick 变化（模块打开后 refresh）触发重读注册表。
        // V73: 扩展多任务窗就是客人虚拟窗口本体，挂
        // windowHostingView + 同一个停靠坞，不再有自制覆盖层。
        if extensionShellState.tick >= 0,
           let nowPlaying = LCExtensionShellState.shared.nowPlayingProvider {
            LCExtensionEnvironmentRoot { nowPlaying.makeFullPlayerPresenter() }
            if extensionShellState.hasTrack {
                VStack {
                    Spacer()
                    LCExtensionEnvironmentRoot { nowPlaying.makeMiniPlayerView() }
                        .padding(.bottom, 50)
                }
                .ignoresSafeArea(.keyboard)
            }
        }
        }
        // V91: 主界面明示不藏状态栏（时间/电量/信号常在）
        .statusBarHidden(false)
        .downloadAlert(helper: downloadHelper)
        .environmentObject(downloadHelper)
        .alert("lc.common.error".loc, isPresented: $errorShow){
            Button("lc.common.ok".loc, action: {
            })
            Button("lc.common.copy".loc, action: {
                copyError()
            })
        } message: {
            Text(errorInfo)
        }
        .sheet(isPresented: $crashReportShow) {
            NavigationView {
                ScrollView {
                    Text(errorInfo)
                        .font(.system(size: 12).monospaced())
                        .fixedSize(horizontal: false, vertical: false)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if #available(iOS 16.0, *) {
                            if let log = UserDefaults.lcShared().url(forKey: "LC32BitTranslationLayerLogFile") {
                                ShareLink(item: log)
                            } else {
                                ShareLink(item: errorInfo)
                            }
                        } else {
                            Button("lc.common.copy".loc) {
                                copyError()
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("lc.common.ok".loc, action: {
                            crashReportShow = false
                        })
                    }
                }
                .navigationTitle("lc.common.error".loc)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task {
            closeDuplicatedWindow()
            checkLastLaunchError()
            checkTeamId()
            checkAndSaveBundleId()
            checkGetTaskAllow()
            checkPrivateContainerBookmark()
        }
        .onReceive(pub) { out in
            if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                if shouldToggleMainWindowOpen {
                    DataManager.shared.model.mainWindowOpened = false
                }
            }
        }
        .onOpenURL { url in
            dispatchURL(url: url)
        }
        .alert("扩展导入", isPresented: Binding(
            get: { extensionImportMessage != nil },
            set: { if !$0 { extensionImportMessage = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(extensionImportMessage ?? "")
        }
        .confirmationDialog(
            pendingExtensionReplace.map { "扩展「\($0.name)」已安装，覆盖更新？" } ?? "",
            isPresented: Binding(
                get: { pendingExtensionReplace != nil },
                set: { if !$0 { pendingExtensionReplace = nil } }),
            titleVisibility: .visible
        ) {
            Button("覆盖更新", role: .destructive) {
                if let pending = pendingExtensionReplace {
                    pendingExtensionReplace = nil
                    importExtensionFile(pending.url, replace: true)
                }
            }
            Button("取消", role: .cancel) { pendingExtensionReplace = nil }
        }
    }

    // V36: .gnoixplugin/.fhgplugin 从文件 App 打开 → 走扩展导入，
    // 不进 deep-link/App 列表处理；其它文件/链接行为不变。
    func importExtensionFile(_ url: URL, replace: Bool) {
        do {
            let record = try LCExtensionStore.shared.importPlugin(from: url, replace: replace)
            if case .failed(let summary, _, _) = record.loadState {
                extensionImportMessage = "扩展「\(record.manifest.name)」已导入但\(summary)，详情在扩展页看。\n\(LCExtensionShell.restartNotice)"
            } else if record.loadState == .signing {
                extensionImportMessage = "扩展「\(record.manifest.name)」已导入，正在重签加载，稍后在扩展页看结果。\n\(LCExtensionShell.restartNotice)"
            } else if case .skipped(let reason) = record.loadState {
                extensionImportMessage = "扩展「\(record.manifest.name)」已导入，未加载：\(reason)\n\(LCExtensionShell.restartNotice)"
            } else {
                extensionImportMessage = "扩展「\(record.manifest.name)」已导入，在容器页右上扩展入口里打开。\n\(LCExtensionShell.restartNotice)"
            }
        } catch LCExtensionError.alreadyExists(_, let name) {
            pendingExtensionReplace = (url, name)
        } catch {
            extensionImportMessage = error.localizedDescription
        }
    }
    
    func dispatchURL(url: URL) {
        // V71: 流量刷新开关蜂窝快捷指令回跳先认领，
        // 不进深链/App 列表处理。
        if LCCellularRefreshCoordinator.shared.handleIncomingURL(url) {
            return
        }
        if url.isFileURL,
           ["gnoixplugin", "fhgplugin"].contains(url.pathExtension.lowercased()) {
            sharedModel.selectedTab = .apps
            importExtensionFile(url, replace: false)
            return
        }
        repeat {
            if url.isFileURL {
                sharedModel.selectedTab = .apps
                break
            }
            if url.scheme?.lowercased() == "sidestore" {
                sharedModel.selectedTab = .apps
                break
            }
            
            guard let host = url.host?.lowercased() else {
                return
            }
            
            switch host {
            case "livecontainer-launch", "install", "open-web-page", "open-url":
                sharedModel.selectedTab = .apps
            case "certificate":
                sharedModel.selectedTab = .settings
            case "source":
                sharedModel.selectedTab = .apps
            default:
                return
            }
            
        } while(false)

        sharedModel.deepLink = url
    }
    
    func closeDuplicatedWindow() {
        if let session = sceneDelegate.window?.windowScene?.session, DataManager.shared.model.mainWindowOpened {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { e in
                print(e)
            }
        } else {
            shouldToggleMainWindowOpen = true
        }
        DataManager.shared.model.mainWindowOpened = true
    }
    
    func checkLastLaunchError() {
        var errorStr = UserDefaults.standard.string(forKey: "error")
        
        if errorStr == nil && UserDefaults.standard.bool(forKey: "SigningInProgress") {
            errorStr = "lc.signer.crashDuringSignErr".loc
            UserDefaults.standard.removeObject(forKey: "SigningInProgress")
        }
        
        guard let errorStr else {
            return
        }
        LCV22LogWrite("上次客人启动错误：\(errorStr)", category: .guest, level: .error)
        UserDefaults.standard.removeObject(forKey: "error")
        errorInfo = errorStr
        crashReportShow = true
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func checkTeamId() {
        if let certificateTeamId = UserDefaults.standard.string(forKey: "LCCertificateTeamId") {
            if DataManager.shared.model.multiLCStatus != 2 {
                return
            }
            
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if certificateTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
            return
        }
        
        guard let currentTeamId = LCSharedUtils.teamIdentifier() else {
            print("Failed to determine team id.")
            return
        }
        
        if DataManager.shared.model.multiLCStatus == 2 {
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if currentTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
        }
        UserDefaults.standard.set(currentTeamId, forKey: "LCCertificateTeamId")
    }
    
    func checkAndSaveBundleId() {
        if DataManager.shared.model.multiLCStatus == 2 {
            let scheme = UserDefaults.lcAppUrlScheme() ?? ""
            LCUtils.appGroupUserDefault.set(Bundle.main.bundleIdentifier, forKey: "LCBundleID.\(scheme)")
        }
        
        if UserDefaults.standard.bool(forKey: "LCBundleIdChecked") {
            return
        }
        
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil), let appIdentifier = value.takeRetainedValue() as? String else {
            errorInfo = "Unable to determine application-identifier"
            errorShow = true
            return
        }
        
        guard let bundleId = Bundle.main.bundleIdentifier else {
            return
        }
        
        var correctBundleId = ""
        if appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
        }
        
        if(bundleId != correctBundleId) {
            errorInfo = "lc.settings.bundleIdMismatch %@ %@".localizeWithFormat(bundleId, correctBundleId)
            errorShow = true
        }
        UserDefaults.standard.set(true, forKey: "LCBundleIdChecked")
    }
    
    func checkGetTaskAllow() {
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil), (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false else {
            errorInfo = "lc.settings.notDevCert".loc
            errorShow = true
            return
        }
    }
    
    func checkPrivateContainerBookmark() {
        if sharedModel.multiLCStatus == 2 {
            return
        }
        if LCUtils.appGroupUserDefault.object(forKey: "LCLaunchExtensionPrivateDocBookmark") != nil {
            return
        }
        
        guard let bookmark = LCUtils.bookmark(for: LCPath.docPath) else {
            errorInfo = "Failed to create bookmark for Documents folder?"
            errorShow = true
            return
        }
        LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionPrivateDocBookmark")
    }
}
