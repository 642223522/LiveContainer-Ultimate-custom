//
//  LCSettingsView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UserNotifications

enum JITEnablerType : Int, CaseIterable, Identifiable {
    var id: Int { rawValue }
    case SideJITServer = 0
    case StikJIT = 1
    case JITStreamerEBLegacy = 2
    case StikJITLC = 3
    case SideStore = 4
    case StosDebug = 5
    case StosDebugLC = 6
    case StikJITHeadless = 7
    case StikDebugBuiltIn = 8

    static var availableCases: [JITEnablerType] {
        var cases: [JITEnablerType] = []
#if LC_ENABLE_BUILTIN_STIKJIT
        if #available(iOS 17.4, *) {
            cases.append(.StikDebugBuiltIn)
            cases.append(.StikJITHeadless)
        }
#endif
        cases.append(contentsOf: [
            .StikJIT,
            .StikJITLC,
            .StosDebug,
            .StosDebugLC,
            .SideStore,
            .JITStreamerEBLegacy,
            .SideJITServer
        ])
        return cases
    }

    var displayName: String {
        switch self {
        case .StikDebugBuiltIn: "StikDebug (内置 3.3.0 · 自动脚本/协议拦截)".loc
        case .StikJITHeadless: "StikJIT (内置 · 纯净快速)".loc
        case .StikJIT: "StikDebug (外置备用)".loc
        case .StikJITLC: "StikDebug (Another LiveContainer/Multitask)"
        case .StosDebug: "StosDebug"
        case .StosDebugLC: "StosDebug (Another LiveContainer/Multitask)"
        case .SideStore: "SideStore"
        case .JITStreamerEBLegacy: "JitStreamer-EB (Relaunch)"
        case .SideJITServer: "SideJITServer/JITStreamer 2.0"
        }
    }
}

struct LCSettingsView: View {
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""

    @State private var certificateDataFound = false
    @State private var showLanguageRestart = false
    @AppStorage("LCAppLanguage", store: LCUtils.appGroupUserDefault) private var appLanguage = ""
    
    @StateObject private var certificateImportAlert = YesNoHelper()
    @StateObject private var certificateImportFromBuiltInSideStoreAlert = YesNoHelper()
    @StateObject private var certificateRemoveAlert = YesNoHelper()
    @StateObject private var certificateImportFileAlert = AlertHelper<URL>()
    @StateObject private var certificateImportPasswordAlert = InputHelper()
    
    @AppStorage("LCFrameShortcutIcons") var frameShortIcon = false
    @AppStorage("LCSwitchAppWithoutAsking") var silentSwitchApp = false
    @AppStorage("LCOpenWebPageWithoutAsking") var silentOpenWebPage = false
    @AppStorage("LCDontSignApp", store: LCUtils.appGroupUserDefault) var dontSignApp = false
    @AppStorage("LCStrictHiding", store: LCUtils.appGroupUserDefault) var strictHiding = false
    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) var dynamicColors = true
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) var darkModeIcon = false
    
    @AppStorage("LCSideJITServerAddress", store: LCUtils.appGroupUserDefault) var sideJITServerAddress : String = ""
    @AppStorage("LCDeviceUDID", store: LCUtils.appGroupUserDefault) var deviceUDID: String = ""
    @AppStorage("LCJITEnablerType", store: LCUtils.appGroupUserDefault) var JITEnabler: JITEnablerType = LCEditionInfo.defaultJITEnabler
    
    @State var store : Store = .Unknown
    
    @AppStorage("LCLoadTweaksToSelf") var injectToLCItelf = false
    @AppStorage(LCBuiltInModulesManager.animeThemeEnabledKey) var builtInAnimeThemeEnabled = true
    @AppStorage(LCBuiltInModulesManager.modHubEnabledKey) var builtInModHubEnabled = true
    @AppStorage("LCIgnoreJITOnLaunch") var ignoreJITOnLaunch = false
    @AppStorage("LCSelected32BitEmulator", store: LCUtils.appGroupUserDefault) var selected32BitEmulator : String = ""
    @AppStorage("LCKeepSelectedWhenQuit") var keepSelectedWhenQuit = false
    @AppStorage("LCWaitForDebugger") var waitForDebugger = false
    @AppStorage("LCSharePrivateDataWithLiveProcess") var sharePrivateDataWithLiveProcess = false
    @AppStorage("BKNoWatchdogs") var disableLiveProcessWatchdog = false
    
    @EnvironmentObject private var sharedModel : SharedModel
    @ObservedObject private var backgroundKeepAlive = LCBackgroundKeepAliveManager.shared
    
    @State private var isViewAppeared = false
    @State private var pairingStatus: LCPairingFileStatus? = nil
    
    let storeName = LCUtils.getStoreName()
    
    init() {
        _certificateDataFound = State(initialValue: LCSharedUtils.certificatePassword() != nil)
        _store = State(initialValue: LCUtils.store())
    }
    
    var body: some View {
        NavigationView {
            Form {
                // Custom v20: signing entry at top of LC设置.
                Section {
                        NavigationLink {
                            LCLazyNavigationDestination {
                                LCIntegratedSigningView()
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label("签名", systemImage: "checkmark.seal.fill")
                                    .font(.headline)
                                Text("账号 / Anisette 节点与覆盖 / 立即刷新 / 体检")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    NavigationLink {
                        LCLazyNavigationDestination { LCHostPluginManagerView() }
                    } label: {
                        Label("宿主插件", systemImage: "puzzlepiece.extension")
                    }
                }

                languageSection

                Section {
                    NavigationLink {
                        LCLazyNavigationDestination {
                            LCPerformanceJITCenterView()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Label("性能与 JIT 中心".loc, systemImage: "gauge.with.dots.needle.67percent")
                                .font(.headline)
                            Text(LCEditionInfo.editionName + " · " + "内存权限核对 / 配对与 DDI / 脚本管理".loc)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                    }

                    NavigationLink {
                        LCLazyNavigationDestination {
                            LCLoopbackProxyGuideView()
                        }
                    } label: {
                        Label("本地回环检测与代理共存 / 流量指南".loc, systemImage: "network.badge.shield.half.filled")
                    }

                    // Custom: keep-alive entry expands into the 后台与显示 page.
                    NavigationLink {
                        LCLazyNavigationDestination {
                            LCBackgroundDisplaySettingsView()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("后台与显示".loc, systemImage: backgroundKeepAlive.isActive ? "bolt.heart.fill" : "bolt.heart")
                            Text((backgroundKeepAlive.isEnabled
                                  ? (backgroundKeepAlive.isActive
                                     ? "保活已开启 · 静音保活运行中（不打断其他 App 音频）"
                                     : "保活已开启 · 正在激活后台静音会话")
                                  : "后台保活防冻结 / 定时关闭 / 自动重启 / 画中画").loc)
                                .font(.caption)
                                .foregroundColor(backgroundKeepAlive.isActive ? .green : .secondary)
                        }
                        .padding(.vertical, 2)
                    }

                    // Custom v10: 游戏设置 (Duo v22 spec).
                    NavigationLink {
                        LCLazyNavigationDestination {
                            LCGameSettingsView()
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("游戏设置".loc, systemImage: "gamecontroller")
                            Text("数据包 / 存档 / Mod / 金手指".loc)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Ultimate 性能增强".loc)
                }

                if LCBuiltInModulesManager.hasAnyBuiltInModule {
                    Section {
                        if LCBuiltInModulesManager.isAnimeThemeBundled {
                            Toggle(isOn: $builtInAnimeThemeEnabled) {
                                Label("启用二次元美化界面（关掉即切回原版）".loc, systemImage: "sparkles")
                            }
                            .onChange(of: builtInAnimeThemeEnabled) { newVal in
                                LCBuiltInModulesManager.isAnimeThemeEnabled = newVal
                            }
                        }
                        if LCBuiltInModulesManager.isModHubBundled {
                            Toggle(isOn: $builtInModHubEnabled) {
                                Label("启用 Mod 工坊悬浮球（LCModHub）".loc, systemImage: "puzzlepiece.extension.fill")
                            }
                            .onChange(of: builtInModHubEnabled) { newVal in
                                LCBuiltInModulesManager.isModHubEnabled = newVal
                            }
                        }
                    } header: {
                        Text("内置主题与 Mod 模块".loc)
                    } footer: {
                        Text("本版本已原生内嵌 LCAnimeTheme 美化模块与 LCModHub Mod 工坊模块，启动第 1 帧直接进入二次元界面（无原版闪烁）。随时可关闭开关无损切回纯原版界面，或再切回二次元主题。".loc)
                    }
                }

                if sharedModel.multiLCStatus != 2 {
                    Section{
                        if !certificateDataFound {
                            Button {
                                Task{ await importCertificate() }
                            } label: {
                                Text("lc.settings.importCertificate".loc)
                            }
                        } else {
                            Button {
                                Task{ await removeCertificate() }
                            } label: {
                                Text("lc.settings.removeCertificate".loc)
                            }
                        }
                        if store == .AltStore || store == .SideStore {
                            Button {
                                Task{ await importCertificateFromSideStore() }
                            } label: {
                                if certificateDataFound {
                                    Text("lc.settings.refreshCertificateFromStore %@".localizeWithFormat(storeName))
                                } else {
                                    Text("lc.settings.importCertificateFromStore %@".localizeWithFormat(storeName))
                                }
                            }
                        }
                        
                        NavigationLink {
                            LCLazyNavigationDestination {
                                LCJITLessDiagnoseView()
                            }
                        } label: {
                            Text("lc.settings.jitlessDiagnose".loc)
                        }

                    } header: {
                        Text("lc.settings.jitLess".loc)
                    } footer: {
                        Text("lc.settings.jitLessDesc".loc)
                    }
                }
                if (store != .Unknown && store != .ADP) || LCUtils.isAppGroupAltStoreLike() {
                    Section{
                        NavigationLink {
                            LCLazyNavigationDestination {
                                LCMultiLCManagementView()
                            }
                        } label: {
                            if sharedModel.multiLCStatus == 0 {
                                Text("lc.settings.multiLC".loc)
                            } else if sharedModel.multiLCStatus == 2 {
                                Text("lc.settings.multiLCIsSecond".loc)
                            }
                            
                        }
                        .disabled(sharedModel.multiLCStatus == 2)
                        
                        if(sharedModel.multiLCStatus == 2) {
                            NavigationLink {
                                LCLazyNavigationDestination {
                                    LCJITLessDiagnoseView()
                                }
                            } label: {
                                Text("lc.settings.jitlessDiagnose".loc)
                            }
                        }
                    } footer: {
                        Text("lc.settings.multiLCDesc".loc)
                    }
                }
                
                if #available(iOS 16.1, *) {
                    Section {
                        NavigationLink {
                            LCLazyNavigationDestination {
                                LCMultitaskSettingView()
                            }
                        } label: {
                            Text("lc.appBanner.multitask".loc)
                        }
                    } footer: {
                        Text("lc.settings.multitaskDesc".loc)
                    }
                }
                
                Section {
                    if JITEnabler == .SideJITServer || JITEnabler == .JITStreamerEBLegacy {
                        HStack {
                            Text("lc.settings.JitAddress".loc)
                            Spacer()
                            TextField(JITEnabler == .SideJITServer ? "http://x.x.x.x:8080" : "http://[fd00::]:9172", text: $sideJITServerAddress)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    if JITEnabler == .SideJITServer {
                        HStack {
                            Text("lc.settings.JitUDID".loc)
                            Spacer()
                            TextField("", text: $deviceUDID)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    Picker(selection: $JITEnabler) {
                        ForEach(JITEnablerType.availableCases) { enablerType in
                            Text(enablerType.displayName).tag(enablerType)
                        }
                    } label: {
                        Text("lc.settings.jitEnabler".loc)
                    }
                    if JITEnabler == .StikJITHeadless || JITEnabler == .StikDebugBuiltIn {
                        HStack {
                            Text("内置 StikJIT / StikDebug 配对状态".loc)
                            Spacer()
                            if let pairingStatus {
                                Text(pairingStatus.summaryText)
                                    .font(.caption)
                                    .foregroundColor(pairingStatus.isReadyForBuiltInStikJIT ? .green : .orange)
                                    .multilineTextAlignment(.trailing)
                            } else {
                                Text("检测中...".loc)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        if UserDefaults.stikDebugExist() {
                            Button {
                                LCUtils.openStikDebug(multitask: true)
                            } label: {
                                Label("打开内置 StikDebug 3.3.0（多任务浮窗）".loc, systemImage: "ladybug.fill")
                            }
                        }
                        NavigationLink {
                            LCLazyNavigationDestination {
                                LCOnDevicePairingView()
                            }
                        } label: {
                            Label("iOS 27 本机无线自配对（免电脑）".loc, systemImage: "iphone.radiowaves.left.and.right")
                        }
                        NavigationLink {
                            LCLazyNavigationDestination {
                                LCPerformanceJITCenterView()
                            }
                        } label: {
                            Text("管理配对文件、DDI、LocalDevVPN 与游戏脚本".loc)
                        }
                    }

                } header: {
                    Text("JIT")
                } footer: {
                    Text("lc.settings.JitDesc".loc)
                }
                
                Section {
                    Picker(selection: $selected32BitEmulator) {
                        ForEach(sharedModel.arm32EmuApps, id: \.self) { app in
                            Text("lc.common.none".loc).tag("")
                            Text(app.appInfo.displayName()).tag(app.appInfo.relativeBundlePath!)
                        }
                    } label: {
                        Text("lc.settings.selected32BitEmulator".loc)
                    }
                }
                
                Section{
                    Toggle(isOn: $dynamicColors) {
                        Text("lc.settings.dynamicColors".loc)
                    }
                    if #available(iOS 18.0, *) {
                        Toggle(isOn: $darkModeIcon) {
                            Text("lc.settings.darkModeIcon".loc)
                        }
                    }
                    
                } header: {
                    Text("lc.settings.interface".loc)
                } footer: {
                    Text("lc.settings.dynamicColors.desc".loc)
                }
                Section{
                    Toggle(isOn: $frameShortIcon) {
                        Text("lc.settings.FrameIcon".loc)
                    }
                } header: {
                    Text("lc.common.miscellaneous".loc)
                } footer: {
                    Text("lc.settings.FrameIconDesc".loc)
                }
                
                Section {
                    Toggle(isOn: $silentSwitchApp) {
                        Text("lc.settings.silentSwitchApp".loc)
                    }
                } footer: {
                    Text("lc.settings.silentSwitchAppDesc".loc)
                }
                
                Section {
                    Toggle(isOn: $silentOpenWebPage) {
                        Text("lc.settings.silentOpenWebPage".loc)
                    }
                } footer: {
                    Text("lc.settings.silentOpenWebPageDesc".loc)
                }
                
                if sharedModel.isHiddenAppUnlocked {
                    Section {
                        Toggle(isOn: $strictHiding) {
                            Text("lc.settings.strictHiding".loc)
                        }
                    } footer: {
                        Text("lc.settings.strictHidingDesc".loc)
                    }
                }
                
                Section {
                    Toggle(isOn: $dontSignApp) {
                        Text("lc.settings.dontSign".loc)
                    }
                } footer: {
                    Text("lc.settings.dontSignDesc".loc)
                }

                Section {
                    Button {
                        clearNotifications()
                    } label: {
                        Text("lc.settings.clearNotifications".loc)
                    }
                }

                Section {
                    if sharedModel.multiLCStatus != 2 {
                        NavigationLink {
                            LCLazyNavigationDestination {
                                LCStorageManagementView()
                            }
                        } label: {
                            Text("lc.settings.storageManagement".loc)
                        }
                    }
                    NavigationLink {
                        LCLazyNavigationDestination {
                            LCDataManagementView()
                        }
                    } label: {
                        Text("lc.settings.dataManagement".loc)
                    }
                }
                
                Section {
                    HStack {
                        Image("GitHub")
                        Button("LiveContainer/LiveContainer") {
                            openGitHub()
                        }
                    }
                    HStack {
                        Image("Twitter")
                        Button("khanhduytran0") {
                            openTwitter()
                        }
                    }
                    HStack {
                        Image("GitHub")
                        Button("Huge_Black") {
                            openGitHub2()
                        }
                    }
                } header: {
                    Text("lc.settings.about".loc)
                } footer: {
                    Text("lc.settings.warning".loc)
                }
                
                VStack{
                    Text(LCUtils.getVersionInfo())
                        .foregroundStyle(.gray)
                        .onTapGesture(count: 5) {
                            sharedModel.developerMode = true
                        }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .background(Color(UIColor.systemGroupedBackground))
                    .listRowInsets(EdgeInsets())
                
                if sharedModel.developerMode {
                    Section {
                        Toggle(isOn: $injectToLCItelf) {
                            Text("lc.settings.injectLCItself".loc)
                        }
                        Toggle(isOn: $ignoreJITOnLaunch) {
                            Text("Ignore JIT on Launching App")
                        }
                        Toggle(isOn: $keepSelectedWhenQuit) {
                            Text("Keep Selected App when Quit")
                        }
                        Toggle(isOn: $waitForDebugger) {
                            Text("Wait For Debugger")
                        }
                        Toggle(isOn: $sharePrivateDataWithLiveProcess) {
                            Text("Allow Private Data access from LiveProcess")
                        }
                        Toggle(isOn: $disableLiveProcessWatchdog) {
                            Text("Disable LiveProcess watchdog termination")
                        }
                        Button {
                            export()
                        } label: {
                            Text("Export Cert")
                        }
                        Button {
                            exportDyld()
                        } label: {
                            Text("Export Dyld")
                        }
                        Button {
                            Task { await nukeSideStore() }
                        } label: {
                            Text("Nuke SideStore")
                        }
                        Button {
                            exportMainBundle()
                        } label: {
                            Text("Export Main Bundle")
                        }
                        Button {
                            resetSymbolOffsets()
                        } label: {
                            Text("Reset Symbol Offsets")
                        }
                        Button {
                            presentFLEXOverlay()
                        } label: {
                            Text("Show FLEX Overlay")
                        }
                        .disabled(NSClassFromString("FLEXManager") == nil)
                    } header: {
                        Text("Developer Settings")
                    } footer: {
                        Text("lc.settings.injectLCItselfDesc".loc)
                    }
                }
            }
            .navigationBarTitle("lc.tabView.settings".loc)
            .alert("lc.settings.restartForLanguage".loc, isPresented: $showLanguageRestart) {
                Button("lc.settings.reopenNow".loc) {
                    LCSharedUtils.launchToGuestApp(withClassicMode: 0)
                }
                Button("lc.settings.reopenLater".loc, role: .cancel) {}
            }
            .alert("lc.common.error".loc, isPresented: $errorShow){
            } message: {
                Text(errorInfo)
            }
            .alert("lc.common.success".loc, isPresented: $successShow){
            } message: {
                Text(successInfo)
            }
            .alert("lc.settings.importCertificate".loc, isPresented: $certificateImportAlert.show) {
                Button {
                    certificateImportAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }

                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateImportAlert.close(result: false)
                }
            } message: {
                Text("lc.settings.importCertificateDesc".loc)
            }
            .alert("lc.settings.removeCertificate".loc, isPresented: $certificateRemoveAlert.show) {
                Button(role: .destructive) {
                    certificateRemoveAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }

                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateRemoveAlert.close(result: false)
                }
            } message: {
                Text("lc.settings.removeCertificateDesc".loc)
            }
            .alert("lc.settings.importCertFromBuiltinSideStore".loc, isPresented: $certificateImportFromBuiltInSideStoreAlert.show) {
                Button {
                    certificateImportFromBuiltInSideStoreAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }
                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateImportFromBuiltInSideStoreAlert.close(result: false)
                }
            } message: {
                Text("lc.settings.importCertFromBuiltinSideStoreDesc".loc)
            }
            .betterFileImporter(isPresented: $certificateImportFileAlert.show, types: [.p12], multiple: false, callback: { fileUrls in
                certificateImportFileAlert.close(result: fileUrls[0])
            }, onDismiss: {
                certificateImportFileAlert.close(result: nil)
            })
            .textFieldAlert(
                isPresented: $certificateImportPasswordAlert.show,
                title: "lc.settings.importCertificateInputPassword".loc,
                text: $certificateImportPasswordAlert.initVal,
                placeholder: "",
                action: { newText in
                    certificateImportPasswordAlert.close(result: newText)
                },
                actionCancel: {_ in
                    certificateImportPasswordAlert.close(result: nil)
                    certificateImportPasswordAlert.show = false
                }
            )
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear() {
            backgroundKeepAlive.ensureActiveIfEnabled()
            refreshPairingStatusAsync()
            if !isViewAppeared {
                guard sharedModel.selectedTab == .settings, let link = sharedModel.deepLink else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: sharedModel.selectedTab) { newTab in
            if newTab == .settings {
                refreshPairingStatusAsync()
            }
        }
        .onChange(of: JITEnabler) { _ in
            refreshPairingStatusAsync()
        }
        .onChange(of: sharedModel.deepLink) { link in
            guard sharedModel.selectedTab == .settings, let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
    }

    private var languageSection: some View {
        Section {
            Picker(selection: $appLanguage) {
                Text("lc.settings.followSystemLanguage".loc).tag("")
                ForEach(LCSharedUtils.supportedAppLanguages(), id: \.self) { language in
                    Text(Locale(identifier: language).localizedString(forIdentifier: language) ?? language)
                        .tag(language)
                }
            } label: {
                Label("lc.settings.appLanguage".loc, systemImage: "globe")
            }
        } footer: {
            Text("lc.settings.appLanguageFooter".loc)
        }
        .onChange(of: appLanguage) { _ in
            showLanguageRestart = true
        }
    }

    private func refreshPairingStatusAsync() {
        guard JITEnabler == .StikJITHeadless || JITEnabler == .StikDebugBuiltIn else {
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let status = LCPairingFileManager.inspectStatus()
            DispatchQueue.main.async {
                self.pairingStatus = status
            }
        }
    }
    
    func openGitHub() {
        UIApplication.shared.open(URL(string: "https://github.com/LiveContainer/LiveContainer")!)
    }
    
    func openGitHub2() {
        UIApplication.shared.open(URL(string: "https://github.com/hugeBlack")!)
    }
    
    func openTwitter() {
        UIApplication.shared.open(URL(string: "https://twitter.com/khanhduytran0")!)
    }

    func clearNotifications() {
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.removeAllDeliveredNotifications()
        notificationCenter.removeAllPendingNotificationRequests()
        if #available(iOS 16.0, *) {
            notificationCenter.setBadgeCount(0)
        } else {
            UIApplication.shared.applicationIconBadgeNumber = 0
        }
    }

    func export() {
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        
        // 1. Copy embedded.mobileprovision from the main bundle to Documents
        if let embeddedURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            let destinationURL = documentsURL.appendingPathComponent("embedded.mobileprovision")
            do {
                try fileManager.copyItem(at: embeddedURL, to: destinationURL)
                print("Successfully copied embedded.mobileprovision to Documents.")
            } catch {
                print("Error copying embedded.mobileprovision: \(error)")
            }
        } else {
            print("embedded.mobileprovision not found in the main bundle.")
        }
        
        // 2. Read "certData" from UserDefaults and save to cert.p12 in Documents
        if let certData = LCUtils.certificateData() {
            let certFileURL = documentsURL.appendingPathComponent("cert.p12")
            do {
                try certData.write(to: certFileURL)
                print("Successfully wrote certData to cert.p12 in Documents.")
            } catch {
                print("Error writing certData to cert.p12: \(error)")
            }
        } else {
            print("certData not found in UserDefaults.")
        }
        
        // 3. Read "certPassword" from UserDefaults and save to pass.txt in Documents
        if let certPassword = LCSharedUtils.certificatePassword() {
            let passwordFileURL = documentsURL.appendingPathComponent("pass.txt")
            do {
                try certPassword.write(to: passwordFileURL, atomically: true, encoding: .utf8)
                print("Successfully wrote certPassword to pass.txt in Documents.")
            } catch {
                print("Error writing certPassword to pass.txt: \(error)")
            }
        } else {
            print("certPassword not found in UserDefaults.")
        }
    }
    
    func exportMainBundle() {
        let url = Bundle.main.bundleURL
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let destinationURL = documentsURL.appendingPathComponent(url.lastPathComponent)
            try fileManager.copyItem(at: url, to: destinationURL)
            print("Successfully copied main bundle to Documents.")
        } catch {
            print("Error copying main bundle \(error)")
        }
    }
    
    func resetSymbolOffsets() {
        LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
    }
    
    func presentFLEXOverlay() {
        let manager = (NSClassFromString("FLEXManager") as? NSObject.Type)?.perform(NSSelectorFromString("sharedManager"))
            .takeUnretainedValue() as? NSObject
        manager?.perform(NSSelectorFromString("showExplorer"))
    }
    
    func importCertificate() async {
        guard let doImport = await certificateImportAlert.open(), doImport else {
            return
        }
        guard let certificateURL = await certificateImportFileAlert.open() else {
            return
        }
        guard let certificatePassword = await certificateImportPasswordAlert.open() else {
            return
        }
        let certificateData : Data
        do {
            certificateData = try Data(contentsOf: certificateURL)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
        
        guard let certTeamId = LCUtils.getCertTeamId(withKeyData: certificateData, password: certificatePassword),
              certTeamId == LCSharedUtils.teamIdentifier() else {
            errorInfo = "lc.settings.invalidCertError".loc
            errorShow = true
            return
        }

        LCUtils.appGroupUserDefault.set(certificateData, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(certificatePassword, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        certificateDataFound = true

        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")
    }
    
    func importCertificateFromSideStore() async {
        if UserDefaults.sideStoreExist() {
            if let ans = await certificateImportFromBuiltInSideStoreAlert.open(), ans {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: "signingCertificate",
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecAttrService as String: "com.kdt.livecontainer",
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                
                guard status == errSecSuccess else {
                    if status == errSecItemNotFound {
                        errorInfo = "lc.settings.importCertFromBuiltinSideStore.certNotFounndErr".loc
                        errorShow = true
                    } else {
                        errorInfo = "Keychain read error: \(status)"
                        errorShow = true
                    }
                    return
                }
                
                guard let data = item as? Data else {
                    errorInfo = "Failed to decode certificate data"
                    errorShow = true
                    return
                }
                
                let passwordQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: "signingCertificatePassword",
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecAttrService as String: "com.kdt.livecontainer",
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                
                var passwordItem: CFTypeRef?
                let passwordStatus = SecItemCopyMatching(passwordQuery as CFDictionary, &passwordItem)
                var password = ""
                if passwordStatus == errSecSuccess,
                   let passwordData = passwordItem as? Data,
                   let pwd = String(data: passwordData, encoding: .utf8) {
                    password = pwd
                }
                
                onSideStoreCertificateCallback(certificateData: data, password: password)
                
                return
            }
        }
        
        let storeScheme : String
        if store == .AltStore {
            storeScheme = "altstore-classic"
        } else {
            storeScheme = "sidestore"
        }
        
        guard let url = URL(string: "\(storeScheme.lowercased())://certificate?callback_template=livecontainer%3A%2F%2Fcertificate%3Fcert%3D%24%28BASE64_CERT%29%26password%3D%24%28PASSWORD%29") else {
            errorInfo = "Failed to initialize certificate import URL."
            errorShow = true
            return
        }
        await UIApplication.shared.open(url)
    }
    func onSideStoreCertificateCallback(certificateData: Data, password: String) {
        LCUtils.appGroupUserDefault.set(certificateData, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(password, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        certificateDataFound = true
    }
    
    func removeCertificate() async {
        guard let doRemove = await certificateRemoveAlert.open(), doRemove else {
            return
        }

        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificateUpdateDate")
        certificateDataFound = false

        UserDefaults.standard.set(nil, forKey: "LCAppGroupID")
    }
    
    func nukeSideStore() async {
        guard let doRemove = await certificateRemoveAlert.open(), doRemove else {
            return
        }
        do {
            let fm = FileManager.default
            let sidestoreAppGroupURL = LCPath.lcGroupDocPath.deletingLastPathComponent()
            try fm.removeItem(at: sidestoreAppGroupURL.appendingPathComponent("Database"))
            try fm.removeItem(at: sidestoreAppGroupURL.appendingPathComponent("Apps"))
        } catch {
            print("wtf \(error)")
        }
    }
    
    func exportDyld() {
        let url = URL(fileURLWithPath: "/usr/lib/dyld")
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let destinationURL = documentsURL.appendingPathComponent(url.lastPathComponent)
            try fileManager.copyItem(at: url, to: destinationURL)
            print("Successfully copied dyld to Documents.")
        } catch {
            print("Error copying dyld \(error)")
        }
    }
    
    func handleURL(url: URL) {
        if url.host == "certificate" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
                guard let encodedCert = queryItems["cert"]?.removingPercentEncoding,
                      let password = queryItems["password"],
                      let certData = Data(base64Encoded: encodedCert)
                else { return }
                
                onSideStoreCertificateCallback(certificateData: certData, password: password)
                
            }
        }
    }
}

// MARK: - Custom: 后台与显示 settings page (keep-alive suite)

struct LCBackgroundDisplaySettingsView: View {
    @ObservedObject private var keepAlive = LCBackgroundKeepAliveManager.shared
    @AppStorage("LCBackgroundAutoRestartEnabled", store: LCUtils.appGroupUserDefault) var backgroundAutoRestart = true
    @AppStorage("LCCrashAutoReconnectEnabled", store: LCUtils.appGroupUserDefault) var crashAutoReconnect = true

    private var statusText: String {
        if !keepAlive.isEnabled {
            return "已停".loc
        }
        if keepAlive.isSuspendedByAutoOff {
            return "已定时关闭 · 回前台自动恢复".loc
        }
        if keepAlive.isActive {
            if let deadline = keepAlive.autoOffDeadline {
                let remaining = max(0, Int(deadline.timeIntervalSinceNow / 60))
                return String(format: "播放中 · 剩余约 %d 分钟".loc, remaining)
            }
            return "播放中".loc
        }
        return "正在激活".loc
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { keepAlive.isEnabled },
                    set: { keepAlive.setEnabled($0) }
                )) {
                    Label("后台保活防冻结".loc, systemImage: keepAlive.isActive ? "bolt.heart.fill" : "bolt.heart")
                }
                .tint(.green)

                Picker(selection: Binding(
                    get: { keepAlive.autoOffMinutes },
                    set: { keepAlive.setAutoOffMinutes($0) }
                )) {
                    Text("15 分钟".loc).tag(15)
                    Text("30 分钟".loc).tag(30)
                    Text("60 分钟".loc).tag(60)
                    Text("永久".loc).tag(0)
                } label: {
                    Label("保活定时关闭".loc, systemImage: "timer")
                }
                .disabled(!keepAlive.isEnabled)

                HStack {
                    Label("当前保活状态".loc, systemImage: "waveform")
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text(statusText)
                            .foregroundColor(keepAlive.isActive ? .green : .secondary)
                    }
                }

                Toggle(isOn: $backgroundAutoRestart) {
                    Label("后台回收自动重启".loc, systemImage: "arrow.counterclockwise.circle")
                }
                .tint(.green)

                Toggle(isOn: $crashAutoReconnect) {
                    Label("意外闪退自动重连".loc, systemImage: "bolt.horizontal.circle")
                }
                .tint(.green)

            } header: {
                Text("后台与显示".loc)
            } footer: {
                Text("开启「保活定时关闭」可在短时切出时保持多任务存活，超时后自动释放省电；开启「后台回收自动重启」后，即便子进程在后台被系统回收，返回前台时也会自动无感重新拉起。".loc)
            }
        }
        .navigationTitle("后台与显示".loc)
        .navigationBarTitleDisplayMode(.inline)
    }
}
