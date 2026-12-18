//
//  ContentView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Combine
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import SideStoreSupport

class SearchContext: ObservableObject {
    @Published var query: String = ""
    @Published var debouncedQuery: String = ""
    @Published var isTyping: Bool = false

    private var cancellables = Set<AnyCancellable>()

    init() {
        $query
            .debounce(for: .seconds(0.2), scheduler: DispatchQueue.main)
            .sink { [weak self] value in
                self?.isTyping = true
                self?.debouncedQuery = value
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    self?.isTyping = false
                }
            }
            .store(in: &cancellables)
    }
}

struct AppReplaceOption : Hashable {
    var isReplace: Bool
    var nameOfFolderToInstall: String
    var appToReplace: LCAppModel?
}

@objc(LCBuiltInThemeHostBridge)
@MainActor
final class LCBuiltInThemeHostBridge: NSObject {
    private final class ExportDelegate: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private var tempDirectory: URL?

        init(tempDirectory: URL) {
            self.tempDirectory = tempDirectory
            super.init()
        }

        private func cleanup() {
            if let dir = tempDirectory {
                try? FileManager.default.removeItem(at: dir)
                tempDirectory = nil
            }
            LCBuiltInThemeHostBridge.activeExportDelegate = nil
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            cleanup()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            cleanup()
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            cleanup()
        }
    }

    private static var hostView: LCAppListView?
    private static var activeExportDelegate: ExportDelegate?

    static func registerHost(_ view: LCAppListView) {
        hostView = view
    }

    private static func normalizedPath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func findAppModel(bundlePath: String, folderName: String, isShared: Bool) -> LCAppModel? {
        let model = DataManager.shared.model
        let allApps = model.apps + model.hiddenApps
        if let targetNorm = normalizedPath(bundlePath) {
            if let exact = allApps.first(where: { normalizedPath($0.appInfo.bundlePath()) == targetNorm }) {
                return exact
            }
        }
        return allApps.first {
            ($0.appInfo.relativeBundlePath ?? "") == folderName && $0.uiIsShared == isShared
        }
    }

    @objc(isHiddenAppUnlocked)
    static func isHiddenAppUnlocked() -> Bool {
        return DataManager.shared.model.isHiddenAppUnlocked
    }

    @objc(setHiddenAppUnlocked:)
    static func setHiddenAppUnlocked(_ unlocked: Bool) {
        DataManager.shared.model.isHiddenAppUnlocked = unlocked
    }

    @objc(shouldLaunchInMultitaskForBundlePath:folderName:isShared:)
    static func shouldLaunchInMultitask(bundlePath: String, folderName: String, isShared: Bool) -> Bool {
        guard let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            return false
        }
        return appModel.shouldLaunchInMultitaskMode
    }

    @objc(selectedContainerFolderForBundlePath:folderName:isShared:)
    static func selectedContainerFolder(bundlePath: String, folderName: String, isShared: Bool) -> String? {
        guard let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            return nil
        }
        return appModel.uiSelectedContainer?.folderName ?? appModel.uiDefaultDataFolder
    }

    @objc(selectContainerFolder:forBundlePath:folderName:isShared:)
    static func selectContainerFolder(_ containerFolder: String, bundlePath: String, folderName: String, isShared: Bool) -> Bool {
        guard let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            return false
        }
        guard let target = appModel.uiContainers.first(where: { $0.folderName == containerFolder }) else {
            return false
        }
        appModel.uiSelectedContainer = target
        return true
    }

    @objc(launchAppWithBundlePath:folderName:isShared:containerFolder:multitask:forceJIT:completion:)
    static func launchApp(
        bundlePath: String,
        folderName: String,
        isShared: Bool,
        containerFolder: String?,
        multitask: NSNumber?,
        forceJIT: NSNumber?,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            completion(false, "无法在主列表中定位该应用，请刷新后重试。")
            return
        }
        if appModel.delegate == nil, let host = hostView {
            appModel.delegate = host
        }
        Task { @MainActor in
            if appModel.appInfo.isLocked && !DataManager.shared.model.isHiddenAppUnlocked {
                do {
                    if !(try await LCUtils.authenticateUser()) {
                        completion(false, nil)
                        return
                    }
                } catch {
                    completion(false, error.localizedDescription)
                    return
                }
            }
            do {
                let targetContainer = (containerFolder?.isEmpty == false) ? containerFolder : appModel.uiSelectedContainer?.folderName
                try await appModel.runApp(
                    multitask: multitask?.boolValue,
                    containerFolderName: targetContainer,
                    forceJIT: forceJIT?.boolValue
                )
                completion(true, nil)
            } catch {
                completion(false, error.localizedDescription)
            }
        }
    }

    @objc(setAppHidden:bundlePath:folderName:isShared:)
    static func setAppHidden(_ hidden: Bool, bundlePath: String, folderName: String, isShared: Bool) -> Bool {
        guard let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            return false
        }
        appModel.appInfo.isHidden = hidden
        appModel.uiIsHidden = hidden
        if hidden {
            appModel.appInfo.isLocked = true
            appModel.uiIsLocked = true
        }
        let sharedModel = DataManager.shared.model
        let schemes = (appModel.appInfo.urlSchemes() as? [Any]) ?? []
        if hidden {
            sharedModel.apps.removeAll { $0 == appModel }
            if !sharedModel.hiddenApps.contains(appModel) {
                sharedModel.hiddenApps.append(appModel)
            }
            if !schemes.isEmpty {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes").removeObjects(in: schemes)
            }
        } else {
            sharedModel.hiddenApps.removeAll { $0 == appModel }
            if !sharedModel.apps.contains(appModel) {
                sharedModel.apps.append(appModel)
            }
            if !schemes.isEmpty {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes").addObjects(from: schemes)
            }
        }
        return true
    }

    @objc(openAppSettingsForBundlePath:folderName:isShared:)
    static func openAppSettings(bundlePath: String, folderName: String, isShared: Bool) -> Bool {
        guard let host = hostView,
              let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            return false
        }
        if appModel.delegate == nil {
            appModel.delegate = host
        }
        host.openNavigationView(view: AnyView(LCAppSettingsView(model: appModel)))
        return true
    }

    @objc(saveAppIconForBundlePath:folderName:isShared:presenter:)
    static func saveAppIcon(bundlePath: String, folderName: String, isShared: Bool, presenter: UIViewController) {
        guard let host = hostView,
              let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            return
        }
        Task { @MainActor in
            guard let style = await host.promptForGeneratedIconStyle() else {
                return
            }
            var tempDir: URL? = nil
            do {
                guard let image = appModel.appInfo.generateLiveContainerWrappedIcon(with: style),
                      let imageData = image.pngData() else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                tempDir = dir

                let rawName = appModel.appInfo.displayName() ?? appModel.displayName
                let safeName = rawName.replacingOccurrences(of: "/", with: "_")
                let fileURL = dir.appendingPathComponent("\(safeName) Icon.png")
                try imageData.write(to: fileURL, options: .atomic)

                guard presenter.viewIfLoaded?.window != nil, presenter.presentedViewController == nil else {
                    try? FileManager.default.removeItem(at: dir)
                    return
                }

                let del = ExportDelegate(tempDirectory: dir)
                activeExportDelegate = del
                let documentPicker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
                documentPicker.delegate = del
                documentPicker.presentationController?.delegate = del
                presenter.present(documentPicker, animated: true)
            } catch {
                if let dir = tempDir {
                    try? FileManager.default.removeItem(at: dir)
                }
                presenter.showError(error.localizedDescription)
            }
        }
    }

    @objc(createAppClipForBundlePath:folderName:isShared:containerFolder:)
    static func createAppClip(bundlePath: String, folderName: String, isShared: Bool, containerFolder: String?) {
        guard let host = hostView,
              let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            return
        }
        Task { @MainActor in
            guard let style = await host.promptForGeneratedIconStyle() else {
                return
            }
            do {
                let targetContainer = (containerFolder?.isEmpty == false) ? containerFolder : appModel.uiSelectedContainer?.folderName
                guard let profile = appModel.appInfo.generateWebClipConfig(withContainerId: targetContainer, iconStyle: style) else {
                    throw CocoaError(.propertyListWriteInvalid)
                }
                let data = try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
                host.installMdm(data: data)
            } catch {
                host.errorInfo = error.localizedDescription
                host.errorShow = true
            }
        }
    }

    @objc(uninstallAppForBundlePath:folderName:isShared:presenter:completion:)
    static func uninstallApp(
        bundlePath: String,
        folderName: String,
        isShared: Bool,
        presenter: UIViewController,
        completion: @escaping (Bool, String?) -> Void
    ) {
        guard !isShared,
              let appModel = findAppModel(bundlePath: bundlePath, folderName: folderName, isShared: isShared) else {
            completion(false, "找不到可卸载的私有应用。")
            return
        }
        Task { @MainActor in
            let appInfo = appModel.appInfo
            let displayName = appInfo.displayName() ?? appModel.displayName
            let shouldUninstall = await presenter.presentConfirmation(
                title: "lc.appBanner.confirmUninstallTitle".loc,
                message: "lc.appBanner.confirmUninstallMsg %@".localizeWithFormat(displayName),
                confirmTitle: "lc.appBanner.uninstall".loc,
                cancelTitle: "lc.common.cancel".loc
            )
            guard shouldUninstall == true else {
                completion(false, nil)
                return
            }

            var shouldRemoveAppFolders = false
            let containers = appInfo.containers
            if !containers.isEmpty {
                shouldRemoveAppFolders = await presenter.presentConfirmation(
                    title: "lc.appBanner.deleteDataTitle".loc,
                    message: "lc.appBanner.deleteDataMsg %@".localizeWithFormat(displayName),
                    confirmTitle: "lc.common.delete".loc,
                    cancelTitle: "lc.common.no".loc
                ) == true
            }

            do {
                guard let resolvedBundlePath = appInfo.bundlePath() else {
                    throw CocoaError(.fileNoSuchFile)
                }
                let fm = FileManager.default
                try fm.removeItem(atPath: resolvedBundlePath)

                let sharedModel = DataManager.shared.model
                sharedModel.apps.removeAll { $0 == appModel }
                sharedModel.hiddenApps.removeAll { $0 == appModel }

                if shouldRemoveAppFolders {
                    for container in containers {
                        let dataUUID = container.folderName
                        let dataDir = LCPath.dataPath.appendingPathComponent(dataUUID)
                        if fm.fileExists(atPath: dataDir.path) {
                            try fm.removeItem(at: dataDir)
                        }
                        LCUtils.removeAppKeychain(dataUUID: dataUUID)
                        sharedModel.appDataFolderNames.removeAll { $0 == dataUUID }
                    }
                }
                completion(true, nil)
            } catch {
                completion(false, error.localizedDescription)
            }
        }
    }
}

private struct LCBuiltInAnimeLauncherView: UIViewControllerRepresentable {
    let hostView: LCAppListView
    @Environment(\.isSearching) private var isSearching

    final class Coordinator {
        var lastIsSearching = false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> UIViewController {
        context.coordinator.lastIsSearching = isSearching
        LCBuiltInThemeHostBridge.registerHost(hostView)
        if let cls = NSClassFromString("LCATLauncherViewController") as? UIViewController.Type {
            return cls.init()
        }
        return UIViewController()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        LCBuiltInThemeHostBridge.registerHost(hostView)
        if context.coordinator.lastIsSearching != isSearching {
            context.coordinator.lastIsSearching = isSearching
            let settleSel = NSSelectorFromString("scheduleNavigationGeometrySettlePass")
            if uiViewController.responds(to: settleSel) {
                uiViewController.perform(settleSel)
            } else {
                let syncSel = NSSelectorFromString("syncWithHostNavigationGeometry")
                if uiViewController.responds(to: syncSel) {
                    uiViewController.perform(syncSel)
                }
            }
        }
    }

    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: Coordinator) {
        let suspendSel = NSSelectorFromString("suspendForBackgroundOrMultitask:")
        if uiViewController.responds(to: suspendSel) {
            let imp = uiViewController.method(for: suspendSel)
            typealias SuspendFunc = @convention(c) (AnyObject, Selector, Bool) -> Void
            let fn = unsafeBitCast(imp, to: SuspendFunc.self)
            fn(uiViewController, suspendSel, false)
        }
        let restoreSel = NSSelectorFromString("restoreHostBarsIfNeeded")
        if uiViewController.responds(to: restoreSel) {
            uiViewController.perform(restoreSel)
        }
    }
}

struct LCAppListView : View, LCAppBannerDelegate, LCAppModelDelegate {
    @State var didAppear = false
    // ipa choosing stuff
    @State var choosingIPA = false
    // Custom v30: ID-sign install via embedded SideStore core.
    @State var choosingIDIPA = false
    @State var idInstallResult: String? = nil
    // Custom v33: keep/remove-extensions prompt before ID install.
    @State var idInstallPendingURL: URL? = nil
    @State var idInstallExtensionCount: Int = 0
    @State var showIDExtensionPrompt = false
    // Custom v35: self-overwrite ID install prompt + auto-exit.
    @State var idSelfInstallPending: (url: URL, extensionChoice: String)? = nil
    @State var showIDSelfInstallPrompt = false
    @State var errorShow = false
    @State var errorInfo = ""
    
    // ipa installing stuff
    @State var installprogressVisible = false
    @State var installProgressPercentage : Float = 0.0
    @State var installObserver : NSKeyValueObservation?
    
    @State var installOptions: [AppReplaceOption]
    @StateObject var installReplaceAlert = AlertHelper<AppReplaceOption>()
    
    @State var webViewOpened = false
    @State var webViewURL : URL = URL(string: "about:blank")!
    @StateObject private var webViewUrlInput = InputHelper()
    
    @EnvironmentObject var downloadHelper: DownloadHelper
    @StateObject private var installUrlInput = InputHelper()
    
    @State private var jitLog = ""
    @StateObject private var jitAlert = YesNoHelper()
    
    @StateObject private var runWhenMultitaskAlert = YesNoHelper()
    
    @StateObject private var generatedIconStyleSelector = AlertHelper<GeneratedIconStyle>()
    
    @State var safariViewOpened = false
    @State var safariViewURL = URL(string: "https://google.com")!
    
    @State private var navigateTo : AnyView?
    @State private var isNavigationActive = false
    
    @State private var helpPresent = false

    @State private var customSortViewPresent = false

    // Custom v10 container home state.
    @AppStorage("LCContainerViewMode", store: LCUtils.appGroupUserDefault) private var containerViewMode = "grid"
    @State private var selectedCategory: String? = nil
    // Custom v36: home-screen style horizontal paging grid.
    @State private var gridPage = 0
    @State private var storePresent = false
    @State private var categoryManagePresent = false
    @State private var pendingSourceURL: URL? = nil
    @ObservedObject private var categoryManager = LCCategoryManager.shared
    
    @EnvironmentObject private var sharedModel : SharedModel
    @EnvironmentObject private var sharedAppSortManager : LCAppSortManager
    
    @AppStorage("LCMultitaskMode", store: LCUtils.appGroupUserDefault) var multitaskMode: MultitaskMode = .virtualWindow
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false
    @AppStorage(LCBuiltInModulesManager.animeThemeEnabledKey) private var builtInAnimeThemeEnabled = true
    @State private var builtInThemeRevision = 0

    private var shouldRenderBuiltInAnimeTheme: Bool {
        _ = builtInThemeRevision
        return LCBuiltInModulesManager.isAnimeThemeBundled && builtInAnimeThemeEnabled && LCBuiltInModulesManager.isAnimeThemeLoaded
    }
    
    @State private var isViewAppeared = false
    
    @ObservedObject var searchContext: SearchContext = SearchContext()
    var sortedApps: [LCAppModel] {
        return sharedAppSortManager.sortedApps
    }
    
    var sortedHiddenApps: [LCAppModel] {
        return sharedAppSortManager.sortedHiddenApps
    }
    
    var filteredApps: [LCAppModel] {
        var apps = sortedApps
        if let selectedCategory, categoryManager.allCategories.contains(selectedCategory) {
            apps = apps.filter { categoryManager.category(for: $0) == selectedCategory }
        }
        if searchContext.debouncedQuery.isEmpty {
            return apps
        } else {
            return apps.filter { app in
                app.appInfo.displayName().localizedCaseInsensitiveContains(searchContext.debouncedQuery) ||
                app.appInfo.bundleIdentifier()!.localizedCaseInsensitiveContains(searchContext.debouncedQuery)
            }
        }
    }
    
    var filteredHiddenApps: [LCAppModel] {
        let apps = sortedHiddenApps
        if searchContext.debouncedQuery.isEmpty || !sharedModel.isHiddenAppUnlocked {
            return apps
        } else {
            return apps.filter { app in
                app.appInfo.displayName().localizedCaseInsensitiveContains(searchContext.debouncedQuery) ||
                app.appInfo.bundleIdentifier()!.localizedCaseInsensitiveContains(searchContext.debouncedQuery)
            }
        }
    }
    
    init() {
        _installOptions = State(initialValue: [])
    }
    
    var body: some View {
        NavigationView {
            Group {
                if shouldRenderBuiltInAnimeTheme {
                    ZStack {
                        NavigationLink(
                            destination: navigateTo,
                            isActive: $isNavigationActive,
                            label: {
                                EmptyView()
                        })
                        .hidden()

                        LCBuiltInAnimeLauncherView(hostView: self)
                            .ignoresSafeArea()
                    }
                } else {
                    // Custom v10: Gnoix-style container home.
                    ZStack {
                        // Custom V2: container wallpaper behind
                        // grid and list alike.
                        LCContainerWallpaperBackground()
                        VStack(spacing: 10) {
                            containerHeader
                            categoryChipsRow
                            NavigationLink(
                                destination: navigateTo,
                                isActive: $isNavigationActive,
                                label: {
                                    EmptyView()
                            })
                            .hidden()
                            // Custom v36: grid mode pages horizontally
                            // like the iOS home screen (swipe left/
                            // right, dots below); list mode keeps
                            // the vertical scroll.
                            if containerViewMode == "grid" {
                                pagingGridContent
                            } else {
                                ScrollView {
                                    appsContent
                                    hiddenAppsContent
                                    appCounterText
                                    if sharedModel.multiLCStatus == 2 {
                                        Text("lc.appList.manageInPrimaryTip".loc).foregroundStyle(.gray).padding()
                                    }
                                }
                                .coordinateSpace(name: "scroll")
                            }
                        }
                    }
                    .onAppear {
                        onAppear()
                        if sharedAppSortManager.sortedApps.isEmpty && !sharedModel.apps.isEmpty {
                            sharedAppSortManager.sortedApps = sharedAppSortManager.getSortedApps(
                                sharedModel.apps,
                                sortType: sharedAppSortManager.appSortType,
                                customSortOrder: sharedAppSortManager.customSortOrder
                            )
                        }
                    }
                }
            }
            .navigationBarProgressBar(show:$installprogressVisible, progress: $installProgressPercentage)
            .onAppear {
                if !didAppear {
                    onAppear()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: LCBuiltInModulesManager.themeModeDidChangeNotification)) { _ in
                builtInAnimeThemeEnabled = LCBuiltInModulesManager.isAnimeThemeEnabled
                builtInThemeRevision += 1
            }
            
            .navigationTitle("容器".loc)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if UserDefaults.sideStoreExist() || UserDefaults.stikDebugExist() {
                        HStack(spacing: 12) {
                            if UserDefaults.sideStoreExist() {
                                Button {
                                    if LCLoopbackPolicy.isSideStoreAutoCheckEnabled {
                                        LCUtils.openSideStoreWithLoopbackCheck(delegate: self, autoRefreshAll: false)
                                    } else {
                                        LCUtils.openSideStore(delegate: self)
                                    }
                                } label: {
                                    IconImageView(icon: BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                        .frame(width: UIFont.preferredFont(forTextStyle: .body).lineHeight, height: UIFont.preferredFont(forTextStyle: .body).lineHeight)
                                }
                                .contextMenu {
                                    Button {
                                        LCUtils.openSideStoreWithLoopbackCheck(delegate: self, autoRefreshAll: true)
                                    } label: {
                                        Label("一键检测回环并刷新全部应用".loc, systemImage: "arrow.triangle.2.circlepath")
                                    }
                                    Button {
                                        LCUtils.openSideStore(delegate: self)
                                    } label: {
                                        Label("直接打开内置 SideStore（跳过检测）".loc, systemImage: "arrow.up.forward.app")
                                    }
                                }
                            }
                            if UserDefaults.stikDebugExist() {
                                Button {
                                    // Custom v24: JIT (StikDebug) button tap
                                    // defaults to multitask launch (user
                                    // 2026-12-16); classic stays in menu.
                                    LCUtils.openStikDebug(delegate: self, multitask: true)
                                } label: {
                                    IconImageView(icon: BuiltInStikDebugAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                        .frame(width: UIFont.preferredFont(forTextStyle: .body).lineHeight, height: UIFont.preferredFont(forTextStyle: .body).lineHeight)
                                }
                                .contextMenu {
                                    Button {
                                        LCUtils.openStikDebug(delegate: self, multitask: false)
                                    } label: {
                                        Label("前台完整模式（支持 SideStore 安装的应用）".loc, systemImage: "arrow.up.forward.app")
                                    }
                                    Button {
                                        LCUtils.openStikDebug(delegate: self, multitask: true)
                                    } label: {
                                        Label("多任务浮窗模式".loc, systemImage: "macwindow")
                                    }
                                }
                            }
                        }
                    } else {
                        Button("Help", systemImage: "questionmark") {
                            helpPresent = true
                        }
                    }
                }
                
            }
            .overlay(alignment: .trailing) {
                // Custom V6 (user 2026-12-18 22:22): container
                // store / view-mode / add move from the top
                // toolbar to a right-edge vertical rail, same
                // style as the cert-sign section rail.
                if !shouldRenderBuiltInAnimeTheme {
                    VStack(spacing: 4) {
                        Button {
                            storePresent = true
                        } label: {
                            Image(systemName: "storefront")
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("商店".loc)
                        Button {
                            containerViewMode = containerViewMode == "grid" ? "list" : "grid"
                        } label: {
                            Image(systemName: containerViewMode == "grid" ? "list.bullet" : "square.grid.2x2")
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("列表/网格切换".loc)
                        if sharedModel.multiLCStatus != 2 {
                            if installprogressVisible {
                                ProgressView().progressViewStyle(.circular)
                                    .frame(width: 44, height: 44)
                            } else {
                                Menu {
                                    Button("lc.appList.installFromIpa".loc, systemImage: "doc.badge.plus") {
                                        choosingIPA = true
                                    }
                                    Button("lc.appList.installFromUrl".loc, systemImage: "link.badge.plus") {
                                        Task { await startInstallFromUrl() }
                                    }
                                    Button("lc.appList.openLink".loc, systemImage: "link") {
                                        Task { await onOpenWebViewTapped() }
                                    }
                                    Button("ID 签名安装", systemImage: "person.badge.key") {
                                        choosingIDIPA = true
                                    }
                                } label: {
                                    Label("add", systemImage: "plus")
                                        .labelStyle(.iconOnly)
                                        .frame(width: 44, height: 44)
                                }
                                .accessibilityLabel("添加".loc)
                            }
                        }
                    }
                    .padding(6)
                    .modifier { content in
                        if #available(iOS 26.0, *), SharedModel.isLiquidGlassEnabled {
                            content.glassEffect(.regular, in: Capsule())
                        } else {
                            content.background(Capsule().fill(.ultraThinMaterial))
                        }
                    }
                    .shadow(radius: 6)
                    .padding(.trailing, 10)
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .alert("lc.common.error".loc, isPresented: $errorShow){
            Button("lc.common.ok".loc, action: {
            })
            Button("lc.common.copy".loc, action: {
                copyError()
            })
        } message: {
            Text(errorInfo)
        }
        .betterFileImporter(isPresented: $choosingIPA, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
            Task { await startInstallApp(fileUrls[0]) }
        }, onDismiss: {
            choosingIPA = false
        })
        .betterFileImporter(isPresented: $choosingIDIPA, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
            // Custom v33: ask keep/remove extensions like
            // SideStore does (headless install silently removed
            // excess extensions before).
            let url = fileUrls[0]
            let scoped = url.startAccessingSecurityScopedResource()
            let extensionCount = LCCertSignIPAPeek.peek(url)?.extensionCount ?? 0
            if scoped { url.stopAccessingSecurityScopedResource() }
            if extensionCount > 0 {
                idInstallPendingURL = url
                idInstallExtensionCount = extensionCount
                showIDExtensionPrompt = true
            } else {
                Task { await startIDSignInstall(url, extensionChoice: "") }
            }
        }, onDismiss: {
            choosingIDIPA = false
        })
        .confirmationDialog("保留扩展？", isPresented: $showIDExtensionPrompt, titleVisibility: .visible) {
            Button("保留扩展（用主描述文件）") {
                if let url = idInstallPendingURL {
                    Task { await startIDSignInstall(url, extensionChoice: "use-main-profile") }
                }
                idInstallPendingURL = nil
            }
            Button("保留扩展（逐个注册）") {
                if let url = idInstallPendingURL {
                    Task { await startIDSignInstall(url, extensionChoice: "keep-all") }
                }
                idInstallPendingURL = nil
            }
            Button("移除扩展", role: .destructive) {
                if let url = idInstallPendingURL {
                    Task { await startIDSignInstall(url, extensionChoice: "remove-all") }
                }
                idInstallPendingURL = nil
            }
            Button("取消", role: .cancel) {
                idInstallPendingURL = nil
            }
        } message: {
            Text("这个 IPA 带 \(idInstallExtensionCount) 个扩展。保留扩展会占用更多 App ID 名额；用主描述文件不额外占名额。")
        }
        // Custom v35: big persistent modal, only a button
        // dismisses it; only for installing LC itself.
        .alert("覆盖安装本容器？", isPresented: $showIDSelfInstallPrompt) {
            Button("继续安装，提交后自动退出") {
                if let pending = idSelfInstallPending {
                    idSelfInstallPending = nil
                    Task { await runIDSignInstall(pending.url, extensionChoice: pending.extensionChoice, autoExitWhenSubmitted: true) }
                }
            }
            Button("取消", role: .cancel) { idSelfInstallPending = nil }
        } message: {
            Text("装的是 LiveContainer 本身。系统要等本应用退出才完成替换；继续后安装提交到系统会自动退出本应用，稍等一下再重新打开就是新版。")
        }
        .alert("ID 签名安装", isPresented: Binding(
            get: { idInstallResult != nil },
            set: { if !$0 { idInstallResult = nil } }
        )) {
            Button("lc.common.ok".loc) { idInstallResult = nil }
            if idInstallResult?.contains("退出 LiveContainer") == true {
                Button("现在退出 LiveContainer") { exit(0) }
            }
        } message: {
            Text(idInstallResult ?? "")
        }
        .alert("lc.appList.installation".loc, isPresented: $installReplaceAlert.show) {
            ForEach(installOptions, id: \.self) { installOption in
                Button(role: installOption.isReplace ? .destructive : nil, action: {
                    installReplaceAlert.close(result: installOption)
                }, label: {
                    Text(installOption.isReplace ? installOption.nameOfFolderToInstall : "lc.appList.installAsNew".loc)
                })
            
            }
            Button(role: .cancel, action: {
                installReplaceAlert.close(result: nil)
            }, label: {
                Text("lc.appList.abortInstallation".loc)
            })
        } message: {
            Text("lc.appList.installReplaceTip".loc)
        }
        .alert("lc.webView.runApp".loc, isPresented: $runWhenMultitaskAlert.show) {
            Button(role: .destructive) {
                runWhenMultitaskAlert.close(result: true)
            } label: {
                Text("lc.common.continue".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                runWhenMultitaskAlert.close(result: false)
            }
        } message: {
            Text("lc.appBanner.confirmRunWhenMultitasking".loc)
        }
        .alert("lc.appList.generatedIconStyleSelector.title".loc, isPresented:$generatedIconStyleSelector.show) {
            Button {
                generatedIconStyleSelector.close(result: .Light)
            } label: {
                Text("lc.appList.generatedIconStyleSelector.light".loc)
            }
            Button {
                generatedIconStyleSelector.close(result: .Dark)
            } label: {
                Text("lc.appList.generatedIconStyleSelector.dark".loc)
            }
            Button {
                generatedIconStyleSelector.close(result: .Original)
            } label: {
                Text("lc.appList.generatedIconStyleSelector.original".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                generatedIconStyleSelector.close(result: nil)
            }
        }
        .textFieldAlert(
            isPresented: $webViewUrlInput.show,
            title:  "lc.appList.enterUrlTip".loc,
            text: $webViewUrlInput.initVal,
            placeholder: "scheme://",
            action: { newText in
                webViewUrlInput.close(result: newText)
            },
            actionCancel: {_ in
                webViewUrlInput.close(result: nil)
            }
        )
        .textFieldAlert(
            isPresented: $installUrlInput.show,
            title:  "lc.appList.installUrlInputTip".loc,
            text: $installUrlInput.initVal,
            placeholder: "https://",
            action: { newText in
                installUrlInput.close(result: newText)
            },
            actionCancel: {_ in
                installUrlInput.close(result: nil)
            }
        )
        .sheet(isPresented: $jitAlert.show, onDismiss: {
            jitAlert.close(result: false)
        }) {
            JITEnablingModal
        }
        .onChange(of: jitAlert.show) { newValue in
            sharedModel.isJITModalOpen = newValue
        }
        .fullScreenCover(isPresented: $webViewOpened) {
            LCWebView(url: $webViewURL, isPresent: $webViewOpened, itmsServicesHandler: { urlStr in
                await installFromPlist(urlStr: urlStr)
            })
        }
        .fullScreenCover(isPresented: $safariViewOpened) {
            SafariView(url: $safariViewURL)
        }
        .sheet(isPresented: $helpPresent) {
            LCHelpView(isPresent: $helpPresent)
        }
        .sheet(isPresented: $customSortViewPresent) {
            LCCustomSortView()
        }
        .sheet(isPresented: $storePresent, onDismiss: {
            pendingSourceURL = nil
        }) {
            LCSourcesView(showsCloseButton: true, initialDeepLink: pendingSourceURL)
        }
        .sheet(isPresented: $categoryManagePresent) {
            LCCategoryManageView()
        }
        .onAppear() {
            if !isViewAppeared {
                if let webpageUrlStr = UserDefaults.standard.string(forKey: "webPageToOpen") {
                    Task { await openWebView(urlString: webpageUrlStr) }
                    UserDefaults.standard.set(nil, forKey: "webPageToOpen")
                }
                
                guard sharedModel.selectedTab == .apps, let link = sharedModel.deepLink else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: sharedModel.deepLink) { link in
            guard sharedModel.selectedTab == .apps, let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
        .onDrop(of: [.url], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                guard let url else { return }
                Task {
                    guard let urlToOpen = await webViewUrlInput.open(initVal: url.absoluteString), urlToOpen != "" else {
                        return
                    }
                    await openWebView(urlString: urlToOpen)
                }
            }
            return true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.InstallAppNotification)) { obj in
            if let obj2 = obj.object as? [String: Any], let installUrl = obj2["url"] as? URL {
                Task { await installFromUrl(urlStr: installUrl.absoluteString) }
            }
        }
        // Custom v35: cert-sign 安装到容器 parks the IPA in the
        // shared model; consume it here once this page is mounted
        // and selected, through the same installFromUrl path the
        // container + file install uses.
        .onChange(of: sharedModel.pendingContainerInstallURL) { _ in
            consumePendingContainerInstall()
        }
        .onChange(of: sharedModel.selectedTab) { tab in
            if tab == .apps { consumePendingContainerInstall() }
        }

    }
    
    var JITEnablingModal : some View {
        NavigationView {
            ScrollViewReader { proxy in
                ScrollView {
                    Text("lc.appBanner.waitForJitMsg".loc)
                        .padding(.vertical)
                        .id(0)
                    
                    HStack {
                        Text(jitLog)
                            .font(.system(size: 12).monospaced())
                            .fixedSize(horizontal: false, vertical: false)
                            .textSelection(.enabled)
                        Spacer()
                    }
                    
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .onAppear {
                    proxy.scrollTo(0)
                }
            }
            .navigationTitle("lc.appBanner.waitForJitTitle".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("lc.common.cancel".loc, role: .cancel) {
                        jitAlert.close(result: false)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        jitAlert.close(result: true)
                    } label: {
                        Text("lc.appBanner.jitLaunchNow".loc)
                    }
                }
            }
        }
    }
    
    func onOpenWebViewTapped() async {
        guard let urlToOpen = await webViewUrlInput.open(), urlToOpen != "" else {
            return
        }
        await openWebView(urlString: urlToOpen)
        
    }
    func onAppear() {
        for app in sharedModel.apps {
            app.delegate = self
        }
        for app in sharedModel.hiddenApps {
            app.delegate = self
        }
        didAppear = true
    }
    
    
    func openWebView(urlString: String) async {
        guard var urlToOpen = URLComponents(string: urlString), urlToOpen.url != nil else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }
        if urlToOpen.scheme == nil || urlToOpen.scheme! == "" {
            urlToOpen.scheme = "https"
        }
        
        if urlToOpen.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: urlString)
            return
        }
        
        if urlToOpen.scheme != "https" && urlToOpen.scheme != "http" {
            var appToLaunch : LCAppModel? = nil
            var appListsToConsider = [sharedModel.apps]
            if sharedModel.isHiddenAppUnlocked || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
                appListsToConsider.append(sharedModel.hiddenApps)
            }
            appLoop:
            for appList in appListsToConsider {
                for app in appList {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == urlToOpen.scheme {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
            }


            guard let appToLaunch = appToLaunch else {
                errorInfo = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(urlToOpen.scheme!)
                errorShow = true
                return
            }
            
            if appToLaunch.appInfo.isLocked && !sharedModel.isHiddenAppUnlocked {
                do {
                    if !(try await LCUtils.authenticateUser()) {
                        return
                    }
                } catch {
                    errorInfo = error.localizedDescription
                    errorShow = true
                    return
                }
            }
            
            do {
                try await appToLaunch.runApp(urlStr: urlToOpen.url!.absoluteString)
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
            
            return
        }
        webViewURL = urlToOpen.url!
        if webViewOpened {
            webViewOpened = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: {
                webViewOpened = true
            })
        } else {
            webViewOpened = true
        }
    }


    
    // Custom v30: copy picked IPA into guest Documents/
    // LCInstallInbox and run embedded SideStore ID-sign install
    // headlessly. Same account/cert pool; quota and pipeline
    // errors surface honestly. Temp copy always cleaned up.
    func startIDSignInstall(_ fileURL: URL, extensionChoice: String) async {
        // Custom v35: warn BEFORE installing over ourselves and
        // offer auto-exit once submitted; previously the only
        // hint came after the 90s watchdog, so it looked hung.
        let scopedPeek = fileURL.startAccessingSecurityScopedResource()
        let targetBundleID = LCCertSignIPAPeek.peek(fileURL)?.bundleID ?? ""
        if scopedPeek { fileURL.stopAccessingSecurityScopedResource() }
        if !targetBundleID.isEmpty && targetBundleID == Bundle.main.bundleIdentifier {
            idSelfInstallPending = (url: fileURL, extensionChoice: extensionChoice)
            showIDSelfInstallPrompt = true
            return
        }
        await runIDSignInstall(fileURL, extensionChoice: extensionChoice, autoExitWhenSubmitted: false)
    }

    func consumePendingContainerInstall() {
        guard sharedModel.selectedTab == .apps,
              let url = sharedModel.pendingContainerInstallURL else { return }
        sharedModel.pendingContainerInstallURL = nil
        let completion = sharedModel.pendingContainerInstallCompletion
        sharedModel.pendingContainerInstallCompletion = nil
        Task {
            await installFromUrl(urlStr: url.absoluteString)
            completion?()
        }
    }

    func runIDSignInstall(_ fileURL: URL, extensionChoice: String, autoExitWhenSubmitted: Bool) async {
        installprogressVisible = true
        installProgressPercentage = 0
        defer {
            installprogressVisible = false
            installProgressPercentage = 0
        }
        let inbox = LCPath.docPath
            .appendingPathComponent("SideStore", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("LCInstallInbox", isDirectory: true)
        let fileName = fileURL.lastPathComponent
        let destination = inbox.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            let scoped = fileURL.startAccessingSecurityScopedResource()
            defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
            try FileManager.default.copyItem(at: fileURL, to: destination)
        } catch {
            idInstallResult = "复制安装文件失败：\(error.localizedDescription)"
            return
        }
        defer { try? FileManager.default.removeItem(at: destination) }
        let isSelfOverwrite = autoExitWhenSubmitted
        var autoExitScheduled = false
        do {
            let submittedToSystem = try await LCSideStoreAppsClient.installIPA(
                fileName: fileName, extensionChoice: extensionChoice) { value in
                Task { @MainActor in
                    installProgressPercentage = Float(value)
                    // Custom v35: submitted to installd — exit so
                    // iOS can finish replacing us.
                    if autoExitWhenSubmitted && value >= 0.98 && !autoExitScheduled {
                        autoExitScheduled = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
                    }
                }
            }
            if submittedToSystem || isSelfOverwrite {
                idInstallResult = "已提交系统安装。装的是覆盖本容器，退出 LiveContainer（划掉或退到桌面等一下）后系统会完成替换，临时文件已删除。"
            } else {
                idInstallResult = "ID 签名安装完成，临时文件已删除"
            }
        } catch {
            idInstallResult = "ID 签名安装失败：\(error.localizedDescription)（临时文件已删除）"
        }
    }

    func startInstallApp(_ fileUrl:URL) async {
        do {
            self.installprogressVisible = true
            try await installIpaFile(fileUrl)
            try FileManager.default.removeItem(at: fileUrl)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            self.installprogressVisible = false
        }
    }
    
    nonisolated func decompress(_ path: String, _ destination: String ,_ progress: Progress) async -> Int32 {
        extract(path, destination, progress)
    }
    
    func installIpaFile(_ url:URL) async throws {
        let fm = FileManager()
        
        let installProgress = Progress.discreteProgress(totalUnitCount: 100)
        self.installProgressPercentage = 0.0
        self.installObserver = installProgress.observe(\.fractionCompleted) { p, v in
            DispatchQueue.main.async {
                self.installProgressPercentage = Float(p.fractionCompleted)
            }
        }
        let decompressProgress = Progress.discreteProgress(totalUnitCount: 100)
        installProgress.addChild(decompressProgress, withPendingUnitCount: 80)
        let payloadPath = fm.temporaryDirectory.appendingPathComponent("Payload")
        if fm.fileExists(atPath: payloadPath.path) {
            try fm.removeItem(at: payloadPath)
        }
        
        // decompress
        guard await decompress(url.path, fm.temporaryDirectory.path, decompressProgress) == 0 else {
            throw "lc.appList.urlFileIsNotIpaError".loc
        }

        let payloadContents = try fm.contentsOfDirectory(atPath: payloadPath.path)
        var appBundleName : String? = nil
        for fileName in payloadContents {
            if fileName.hasSuffix(".app") {
                appBundleName = fileName
                break
            }
        }
        guard let appBundleName = appBundleName else {
            throw "lc.appList.bundleNotFondError".loc
        }

        let appFolderPath = payloadPath.appendingPathComponent(appBundleName)
        
        guard let newAppInfo = LCAppInfo(bundlePath: appFolderPath.path) else {
            throw "lc.appList.infoPlistCannotReadError".loc
        }

        var appRelativePath = "\(newAppInfo.bundleIdentifier()!.sanitizeNonACSII()).app"
        var outputFolder = LCPath.bundlePath.appendingPathComponent(appRelativePath)
        var appToReplace : LCAppModel? = nil
        // Folder exist! show alert for user to choose which bundle to replace
        var sameBundleIdApp = sharedModel.apps.filter { app in
            return app.appInfo.bundleIdentifier()! == newAppInfo.bundleIdentifier()
        }
        if sameBundleIdApp.count == 0 {
            sameBundleIdApp = sharedModel.hiddenApps.filter { app in
                return app.appInfo.bundleIdentifier()! == newAppInfo.bundleIdentifier()
            }
            
            // we found a hidden app, we need to authenticate before proceeding
            if sameBundleIdApp.count > 0 && !sharedModel.isHiddenAppUnlocked {
                do {
                    if !(try await LCUtils.authenticateUser()) {
                        self.installprogressVisible = false
                        return
                    }
                } catch {
                    errorInfo = error.localizedDescription
                    errorShow = true
                    self.installprogressVisible = false
                    return
                }
            }
            
        }
        
        if fm.fileExists(atPath: outputFolder.path) || sameBundleIdApp.count > 0 {
            appRelativePath = "\(newAppInfo.bundleIdentifier()!)_\(Int(CFAbsoluteTimeGetCurrent())).app"
            
            self.installOptions = [AppReplaceOption(isReplace: false, nameOfFolderToInstall: appRelativePath)]
            
            for app in sameBundleIdApp {
                self.installOptions.append(AppReplaceOption(isReplace: true, nameOfFolderToInstall: app.appInfo.relativeBundlePath, appToReplace: app))
            }

            guard let installOptionChosen = await installReplaceAlert.open() else {
                // user cancelled
                self.installprogressVisible = false
                try fm.removeItem(at: payloadPath)
                return
            }
            
            if let appToReplace = installOptionChosen.appToReplace, appToReplace.uiIsShared {
                outputFolder = LCPath.lcGroupBundlePath.appendingPathComponent(installOptionChosen.nameOfFolderToInstall)
            } else {
                outputFolder = LCPath.bundlePath.appendingPathComponent(installOptionChosen.nameOfFolderToInstall)
            }
            appRelativePath = installOptionChosen.nameOfFolderToInstall
            appToReplace = installOptionChosen.appToReplace
            if installOptionChosen.isReplace {
                try fm.removeItem(at: outputFolder)
            }
        }
        // Move it!
        try fm.moveItem(at: appFolderPath, to: outputFolder)
        let finalNewApp = LCAppInfo(bundlePath: outputFolder.path)
        finalNewApp?.relativeBundlePath = appRelativePath
        
        guard let finalNewApp else {
            errorInfo = "lc.appList.appInfoInitError".loc
            errorShow = true
            return
        }
        
        // patch and sign it
        var signError : String? = nil
        var signSuccess = false
        await withUnsafeContinuation({ c in
            if appToReplace?.uiDontSign ?? false || LCUtils.appGroupUserDefault.bool(forKey: "LCDontSignApp") {
                finalNewApp.dontSign = true
            }
            finalNewApp.patchExecAndSignIfNeed(completionHandler: { success, error in
                signError = error
                signSuccess = success
                c.resume()
            }, progressHandler: { signProgress in
                installProgress.addChild(signProgress!, withPendingUnitCount: 20)
            }, forceSign: false)
        })
        
        // we leave it unsigned even if signing failed
        if let signError {
            if signSuccess {
                errorInfo = "\("lc.appList.signSuccessWithError".loc)\n\n\(signError)"
            } else {
                errorInfo = signError.loc
            }
            errorShow = true
        }
        
        if let appToReplace {
            LCAppModel.copy(fromApp: appToReplace, toAppInfo: finalNewApp)
        } else {
            // enable SDK version spoof by defalut
            finalNewApp.spoofSDKVersion = true
            // Custom v10: new guest installs default the three 修复 toggles on
            // （修复文件导入 / 修复本地通知 / 修复后台处理任务）.
            finalNewApp.fixFilePickerNew = true
            finalNewApp.fixLocalNotification = true
            finalNewApp.fixBackgroundTaskIdentifiers = true
        }
        finalNewApp.installationDate = Date.now
        
        DispatchQueue.main.async {
            if let appToReplace {
                let newAppModel = LCAppModel(appInfo: finalNewApp, delegate: self)
                
                if appToReplace.uiIsHidden {
                    sharedModel.hiddenApps.removeAll { $0 == appToReplace }
                    sharedModel.hiddenApps.append(newAppModel)
                } else {
                    sharedModel.apps.removeAll { $0 == appToReplace }
                    sharedModel.apps.append(newAppModel)
                }

            } else {
                let newAppModel = LCAppModel(appInfo: finalNewApp, delegate: self)
                sharedModel.apps.append(newAppModel)
                
                // add url schemes
                if let urlSchemes = finalNewApp.urlSchemes(), urlSchemes.count > 0 {
                    UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                        .addObjects(from: urlSchemes as! [Any])
                }
            }

            self.installprogressVisible = false
        }
    }
    
    func startInstallFromUrl() async {
        guard let installUrlStr = await installUrlInput.open(), installUrlStr.count > 0 else {
            return
        }
        if let url = URL(string:installUrlStr), url.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: installUrlStr)
            return
        }
        await installFromUrl(urlStr: installUrlStr)
    }
    
    func installFromPlist(urlStr: String) async {
        if self.installprogressVisible {
            return
        }
        
        if sharedModel.multiLCStatus == 2 {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }
        
        var plistUrlStr = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if plistUrlStr.lowercased().hasPrefix("itms-services://") {
            if let urlComponents = URLComponents(string: plistUrlStr),
               let queryItems = urlComponents.queryItems,
               let urlParam = queryItems.first(where: { $0.name == "url" })?.value {
                plistUrlStr = urlParam
            } else {
                errorInfo = "lc.appList.plistInvalidError".loc
                errorShow = true
                return
            }
        }
        
        guard let plistUrl = URL(string: plistUrlStr) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }
        
        do {
            let (data, _) = try await URLSession.shared.data(from: plistUrl)
            
            guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let items = plist["items"] as? [[String: Any]],
                  let firstItem = items.first,
                  let assets = firstItem["assets"] as? [[String: Any]] else {
                errorInfo = "lc.appList.plistParseError".loc
                errorShow = true
                return
            }
            
            var ipaUrlStr: String?
            for asset in assets {
                if let kind = asset["kind"] as? String, kind == "software-package",
                   let url = asset["url"] as? String {
                    ipaUrlStr = url
                    break
                }
            }
            
            guard let ipaUrlStr else {
                errorInfo = "lc.appList.plistNoIpaError".loc
                errorShow = true
                return
            }
            
            await installFromUrl(urlStr: ipaUrlStr)
            
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    func installFromUrl(urlStr: String) async {
        // ignore any install request if we are installing another app
        if self.installprogressVisible {
            return
        }
        
        if sharedModel.multiLCStatus == 2 {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }
        
        guard var installUrl = URL(string: urlStr) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }
        
        self.installprogressVisible = true
        defer {
            self.installprogressVisible = false
        }
        
        if installUrl.isFileURL {
            // install from local, we directly call local install method
            let fileExtension = installUrl.pathExtension.lowercased()
            if fileExtension != "ipa" && fileExtension != "tipa" {
                errorInfo = "lc.appList.urlFileIsNotIpaError".loc
                errorShow = true
                return
            }
            
            let fm = FileManager.default
            var didStartAccessing = false
            if !fm.isReadableFile(atPath: installUrl.path),
               let bookmarkData = LCUtils.appGroupUserDefault.data(forKey: "LCLaunchExtensionFileBookmark") {
                do {
                    var isStale = false
                    let resolvedURL = try URL(
                        resolvingBookmarkData: bookmarkData,
                        options: URL.BookmarkResolutionOptions(rawValue: 1 << 10),
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                    installUrl = resolvedURL
                    didStartAccessing = resolvedURL.startAccessingSecurityScopedResource()
                } catch {
                    errorInfo =  "Failed to resolve shared IPA bookmark: \(error.localizedDescription)"
                    errorShow = true
                    return
                }
            }

            if !fm.isReadableFile(atPath: installUrl.path) && !didStartAccessing {
                didStartAccessing = installUrl.startAccessingSecurityScopedResource()
            }

            if !fm.isReadableFile(atPath: installUrl.path) && !didStartAccessing {
                errorInfo = "lc.appList.ipaAccessError".loc
                errorShow = true
                return
            }
            
            defer {
                if didStartAccessing {
                    installUrl.stopAccessingSecurityScopedResource()
                }
            }
            
            do {
                try await installIpaFile(installUrl)
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
            
            do {
                // delete ipa if it's in inbox
                var shouldDelete = false
                if let documentsDirectory = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
                    let inboxURL = documentsDirectory.appendingPathComponent("Inbox")
                    shouldDelete = installUrl.deletingLastPathComponent().standardizedFileURL == inboxURL.standardizedFileURL
                }
                if shouldDelete {
                    try fm.removeItem(at: installUrl)
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
            return
        }
        
        do {
            let fileManager = FileManager.default
            let destinationURL = fileManager.temporaryDirectory.appendingPathComponent(installUrl.lastPathComponent)
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            
            try await downloadHelper.download(url: installUrl, to: destinationURL)
            if downloadHelper.cancelled {
                return
            }
            try await installIpaFile(destinationURL)
            try fileManager.removeItem(at: destinationURL)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
        
    }
    
    func removeApp(app: LCAppModel) {
        DispatchQueue.main.async {
            sharedModel.apps.removeAll { now in
                return app == now
            }
            sharedModel.hiddenApps.removeAll { now in
                return app == now
            }
            
        }
    }
    
    func changeAppVisibility(app: LCAppModel) {
        DispatchQueue.main.async {
            if app.appInfo.isHidden {
                sharedModel.apps.removeAll { now in
                    return app == now
                }
                if !sharedModel.hiddenApps.contains(app) {
                    sharedModel.hiddenApps.append(app)
                }
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .removeObjects(in: app.appInfo.urlSchemes() as! [Any])
            } else {
                sharedModel.hiddenApps.removeAll { now in
                    return app == now
                }
                if !sharedModel.apps.contains(app) {
                    sharedModel.apps.append(app)
                }
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .addObjects(from: app.appInfo.urlSchemes() as! [Any])
            }
            
        }
    }
    
    func launchAppWithBundleId(bundleId : String, container : String?, urlStr: String? = nil, forceJIT: Bool? = nil) async {
        if bundleId == "" {
            return
        }
        var appFound : LCAppModel? = nil
        var isFoundAppLocked = false
        for app in sharedModel.apps {
            if app.appInfo.relativeBundlePath == bundleId {
                appFound = app
                if app.appInfo.isLocked {
                    isFoundAppLocked = true
                }
                break
            }
        }
        if appFound == nil && !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            for app in sharedModel.hiddenApps {
                if app.appInfo.relativeBundlePath == bundleId {
                    appFound = app
                    isFoundAppLocked = true
                    break
                }
            }
        }
        
        if appFound == nil && bundleId == "builtinSideStore" {
            appFound = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: self)
        }
        if appFound == nil && bundleId == "builtinStikDebug" {
            appFound = LCAppModel(appInfo: BuiltInStikDebugAppInfo.shared, delegate: self)
        }
        
        if isFoundAppLocked && !sharedModel.isHiddenAppUnlocked {
            do {
                let result = try await LCUtils.authenticateUser()
                if !result {
                    return
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
                return
            }
        }
        
        guard let appFound else {
            errorInfo = "lc.appList.appNotFoundError".loc
            errorShow = true
            return
        }

        do {
            try await appFound.runApp(multitask: nil, containerFolderName: container, urlStr: urlStr, forceJIT: forceJIT)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
        
    }
    
    func authenticateUser() async {
        do {
            if !(try await LCUtils.authenticateUser()) {
                return
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }
    
    func jitLaunch(appName: String, classicMode: UInt) async {
        await jitLaunch(withScript: "", appName: appName, classicMode: classicMode)
    }

    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async {
        let defaults = LCUtils.appGroupUserDefault
        let rawEnabler = defaults.object(forKey: "LCJITEnablerType") != nil
            ? defaults.integer(forKey: "LCJITEnablerType")
            : LCEditionInfo.defaultJITEnabler.rawValue
        let externalInstalled = await MainActor.run { LCUtils.isExternalStikDebugInstalled() }
        if let enabler = JITEnablerType(rawValue: rawEnabler),
           LCUtils.shouldUseBuiltInStikJIT(for: enabler, externalStikDebugInstalled: externalInstalled) {
            var failureMessage = ""
            let ok = await LCUtils.askForJIT(withScript: script, appName: appName, classicMode: classicMode) { msg in
                failureMessage = msg
            }
            if !ok {
                UserDefaults.standard.removeObject(forKey: "selected")
                UserDefaults.standard.removeObject(forKey: "selectedContainer")
                await MainActor.run {
                    self.errorInfo = failureMessage.isEmpty ? "内置 StikJIT / StikDebug 启动前检查失败。" : failureMessage
                    self.errorShow = true
                }
            }
            return
        }

        await MainActor.run {
            jitLog = ""
        }
        let enableJITTask = Task {
            
            let _ = await LCUtils.askForJIT(withScript: script, appName: appName, classicMode: classicMode) { newMsg in
                Task { await MainActor.run {
                    self.jitLog += "\(newMsg)\n"
                }}
            }
            guard let _ = JITEnablerType(rawValue: LCUtils.appGroupUserDefault.integer(forKey: "LCJITEnablerType")) else {
                return
            }
        }
        guard let result = await jitAlert.open(), result else {
            UserDefaults.standard.removeObject(forKey: "selected")
            enableJITTask.cancel()
            return
        }
        LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)

    }
    
    func jitLaunch(withPID pid: Int, withScript script: String? = nil, appName: String) async {
        let defaults = LCUtils.appGroupUserDefault
        let rawEnabler = defaults.object(forKey: "LCJITEnablerType") != nil
            ? defaults.integer(forKey: "LCJITEnablerType")
            : LCEditionInfo.defaultJITEnabler.rawValue
        let externalInstalled = await MainActor.run { LCUtils.isExternalStikDebugInstalled() }
        if let enabler = JITEnablerType(rawValue: rawEnabler),
           LCUtils.shouldUseBuiltInStikJIT(for: enabler, externalStikDebugInstalled: externalInstalled) {
            let hostScheme = LCUtils.appUrlScheme() ?? "livecontainer"
            let docPath = LCPath.docPath.path
            let matchedModel = (sharedModel.apps + sharedModel.hiddenApps).first {
                $0.appInfo.displayName() == appName || $0.appInfo.bundleIdentifier() == appName
            }
            let appForceScript = (matchedModel?.appInfo.info()?["lcForceJITScript"] as? Bool) ?? false
            let forceScript = appForceScript || defaults.bool(forKey: "LCStikJITForceScript")
            var resolvedScript = script ?? ""
            if resolvedScript == "auto" || resolvedScript.isEmpty {
                let bundleDirName = matchedModel?.appInfo.bundlePath().map {
                    URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                } ?? ""
                let candidates = [
                    appName,
                    bundleDirName,
                    matchedModel?.appInfo.bundleIdentifier() ?? "",
                    (matchedModel?.appInfo.info()?["CFBundleName"] as? String) ?? "",
                    (matchedModel?.appInfo.info()?["CFBundleExecutable"] as? String) ?? "",
                ]
                var autoMatched = ""
                for cand in candidates where !cand.isEmpty {
                    let s = NSExtension.autoStikDebugScript(forAppName: cand) ?? ""
                    if !s.isEmpty {
                        autoMatched = s
                        break
                    }
                }
                if autoMatched.isEmpty && enabler != .StikJITHeadless && NSExtension.isTXMDevice() {
                    autoMatched = "/Frameworks/StikJIT.framework/universal.js"
                }
                resolvedScript = autoMatched
            }
            let finalScript = resolvedScript
            let errText: String? = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let err = NSExtension.spawnStikJIT(
                        withHostURLScheme: hostScheme,
                        docPath: docPath,
                        script: finalScript,
                        forceScript: forceScript,
                        targetPID: pid_t(pid)
                    )
                    continuation.resume(returning: err)
                }
            }
            if let errText, !errText.isEmpty {
                await MainActor.run {
                    self.errorInfo = errText
                    self.errorShow = true
                }
            }
            return
        }

        await MainActor.run {
            let normalizedExternalScript = LCPerformanceOptimizer.externalJITScriptData(from: script)
            let encodedData = normalizedExternalScript?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
                
            
            if let jitEnabler = JITEnablerType(rawValue: rawEnabler) {
                if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
                    let encoded = encodedData.map { "&script=\($0)" } ?? ""
                    if jitEnabler == .StosDebugLC {
                        if let app = sharedModel.apps.first(where: { app in
                            return app.appInfo.urlSchemes().contains("stosdebug") &&
                            (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                        }) {
                            if var url = URL(string: "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)&pid=\(pid)&relaunchApp=false& forcePID=true\(encoded)") {
                                Task { await openWebView(urlString: url.absoluteString) }
                            }
                        } else {
                            errorInfo = "StosDebug is not found. Please install it first and switch it to shared app."
                            errorShow = true
                            return
                        }
                    } else {
                        if var url = URL(string: "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)&pid=\(pid)&forcePID=true\(encoded)") {
                            UIApplication.shared.open(url)
                        }
                    }
                    return
                }
                
                let encoded = encodedData.map { "&script-data=\($0)" } ?? ""
                if let url = URL(string: "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)&pid=\(pid)\(encoded)") {
                    if jitEnabler == .StikJITLC {
                        if let app = sharedModel.apps.first(where: { app in
                            return app.appInfo.urlSchemes().contains("stikjit") &&
                            (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                        }) {
                            Task { await openWebView(urlString: url.absoluteString) }
                        } else {
                            errorInfo = "StikDebug is not found. Please install it first and switch it to shared app."
                            errorShow = true
                            return
                        }
                    } else {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
    }

    func showRunWhenMultitaskAlert() async -> Bool? {
        return await runWhenMultitaskAlert.open()
    }
    
    func installMdm(data: Data) {
        safariViewURL = URL(string:"data:application/x-apple-aspen-config;base64,\(data.base64EncodedString())")!
        safariViewOpened = true
    }
    
    func openNavigationView(view: AnyView) {
        navigateTo = view
        isNavigationActive = true
    }
    
    func promptForGeneratedIconStyle() async -> GeneratedIconStyle? {
        if #available(iOS 18.0, *) {
            return await generatedIconStyleSelector.open()
        } else {
            return .Light
        }
        
    }
    
    func closeNavigationView() {
        isNavigationActive = false
        navigateTo = nil
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func handleURL(url : URL) {
        if url.isFileURL {
            Task { await installFromUrl(urlStr: url.absoluteString) }
            return
        }

        if url.host == "source" {
            pendingSourceURL = url
            storePresent = true
            return
        }
        
        if url.scheme == "sidestore" && UserDefaults.sideStoreExist() {
            UserDefaults.standard.setValue(url.absoluteString, forKey: "launchAppUrlScheme")
            LCUtils.openSideStore(delegate: self)
            return
        }

        let incomingScheme = url.scheme?.lowercased() ?? ""
        if (incomingScheme == "stikdebug" || incomingScheme == "stikjit") && UserDefaults.stikDebugExist() {
            LCUtils.openStikDebug(delegate: self, multitask: false, urlStr: url.absoluteString)
            return
        }
        
        if url.host == "open-web-page" || url.host == "open-url" {
            if let urlComponent = URLComponents(url: url, resolvingAgainstBaseURL: false), let queryItem = urlComponent.queryItems?.first {
                if queryItem.value?.isEmpty ?? true {
                    return
                }
                
                if let decodedData = Data(base64Encoded: queryItem.value ?? ""),
                   let decodedUrl = String(data: decodedData, encoding: .utf8) {
                    Task { await openWebView(urlString: decodedUrl) }
                }
            }
        } else if url.host == "livecontainer-launch" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var bundleId : String? = nil
                var containerName : String? = nil
                var forceJIT: Bool? = nil
                var urlStr: String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "bundle-name", let bundleId1 = queryItem.value {
                        bundleId = bundleId1
                    } else if queryItem.name == "container-folder-name", let containerName1 = queryItem.value {
                        containerName = containerName1
                    } else if queryItem.name == "jit", let forceJIT1 = queryItem.value {
                        if forceJIT1 == "true" {
                            forceJIT = true
                        } else if forceJIT1 == "false" {
                            forceJIT = false
                        }
                    } else if queryItem.name == "open-url" {
                        if let decodedData = Data(base64Encoded: queryItem.value ?? ""),
                           let decodedUrl = String(data: decodedData, encoding: .utf8) {
                            urlStr = decodedUrl
                        }
                    }
                }
                if let bundleId, bundleId != "ui"{
                    Task { await launchAppWithBundleId(bundleId: bundleId, container: containerName, urlStr: urlStr, forceJIT: forceJIT) }
                }
            }
        } else if url.host == "install" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var installUrl : String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "url", let installUrl1 = queryItem.value {
                        installUrl = installUrl1
                    }
                }
                if let installUrl {
                    Task { await installFromUrl(urlStr: installUrl) }
                }
            }
        }
    }
    
}

extension View {
    func apply<V: View>(@ViewBuilder _ block: (Self) -> V) -> V { block(self) }
}

// MARK: - Custom v10 container home helpers

extension LCAppListView {

    var containerHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索应用…".loc, text: $searchContext.query)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                if !searchContext.query.isEmpty {
                    Button {
                        searchContext.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(uiColor: UIColor.secondarySystemBackground))
            )

            // Custom v13: signing days remaining beside the search bar.
            LCSigningDaysPill()

            NavigationLink {
                LCLazyNavigationDestination {
                    LCSandboxSettingsView()
                }
            } label: {
                Label("容器设置".loc, systemImage: "shield.lefthalf.filled")
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color(uiColor: UIColor.secondarySystemBackground))
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    var categoryChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Menu {
                    Picker("排序".loc, selection: $sharedAppSortManager.appSortType) {
                        ForEach(AppSortType.allCases, id: \.self) { sortType in
                            Label(sortType.displayName, systemImage: sortType.systemImage)
                                .tag(sortType)
                        }
                    }
                    if sharedAppSortManager.appSortType == .custom {
                        Divider()
                        Button {
                            customSortViewPresent = true
                        } label: {
                            Label("lc.appList.sort.customManage".loc, systemImage: "slider.horizontal.3")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                        Text(sharedAppSortManager.appSortType.displayName)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10))
                    }
                    .font(.system(size: 14))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        Capsule().fill(Color(uiColor: UIColor.secondarySystemBackground))
                    )
                    .foregroundColor(Color(uiColor: UIColor.label))
                }
                .onChange(of: sharedAppSortManager.appSortType) { newValue in
                    if newValue == .custom {
                        customSortViewPresent = true
                    }
                }

                LCCategoryChip(title: "全部".loc, selected: selectedCategory == nil) {
                    selectedCategory = nil
                }
                ForEach(categoryManager.allCategories, id: \.self) { category in
                    LCCategoryChip(title: category, selected: selectedCategory == category) {
                        selectedCategory = selectedCategory == category ? nil : category
                    }
                }
                Button {
                    categoryManagePresent = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            Capsule().fill(Color(uiColor: UIColor.secondarySystemBackground))
                        )
                        .foregroundColor(Color(uiColor: UIColor.label))
                }
                .buttonStyle(.plain)
                Button {
                    categoryManagePresent = true
                } label: {
                    Label("管理".loc, systemImage: "slider.horizontal.3")
                        .font(.system(size: 14))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            Capsule().fill(Color(uiColor: UIColor.secondarySystemBackground))
                        )
                        .foregroundColor(Color(uiColor: UIColor.label))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
        }
    }

    private var appCounterText: some View {
        let appCount = sharedModel.isHiddenAppUnlocked ? filteredApps.count + filteredHiddenApps.count : filteredApps.count
        return Text(appCount > 0 || searchContext.debouncedQuery != "" ? "lc.appList.appCounter %lld".localizeWithFormat(appCount) : (sharedModel.multiLCStatus == 2 ? "lc.appList.convertToSharedToShowInLC2".loc : "lc.appList.installTip".loc))
            .padding(.horizontal)
            .foregroundStyle(.gray)
            .onTapGesture(count: 3) {
                Task { await authenticateUser() }
            }
    }

    /// Custom v36: home-screen paging grid. Page size follows
    /// the actual area (foldable inner/outer, split view):
    /// columns from width, rows from height, cell ~76x98.
    /// Unlocked hidden apps join the pages; locked hidden apps
    /// collapse to a tap-to-unlock banner under the dots.
    @ViewBuilder
    var pagingGridContent: some View {
        GeometryReader { geo in
            let columns = max(1, Int((geo.size.width - 32 + 12) / 88))
            let rows = max(1, Int((geo.size.height - 70 + 16) / 114))
            let perPage = max(1, columns * rows)
            let apps = filteredApps + (sharedModel.isHiddenAppUnlocked ? filteredHiddenApps : [])
            let pages: [[LCAppModel]] = stride(from: 0, to: max(apps.count, 1), by: perPage).map {
                Array(apps[$0..<min($0 + perPage, apps.count)])
            }
            VStack(spacing: 6) {
                TabView(selection: $gridPage) {
                    ForEach(Array(pages.enumerated()), id: \.offset) { index, pageApps in
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: columns),
                                  alignment: .leading, spacing: 16) {
                            ForEach(pageApps, id: \.self) { app in
                                LCAppGridCell(model: app)
                                    .onTapGesture { launchGuest(app) }
                                    .contextMenu { appContextMenu(app) }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                if pages.count > 1 {
                    HStack(spacing: 7) {
                        ForEach(pages.indices, id: \.self) { index in
                            Circle()
                                .fill(index == gridPage ? Color.primary : Color.secondary.opacity(0.35))
                                .frame(width: 7, height: 7)
                        }
                    }
                    .padding(.vertical, 2)
                }
                if !sharedModel.isHiddenAppUnlocked && sharedModel.hiddenApps.count > 0 {
                    Text("lc.appList.hiddenApps".loc)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .onTapGesture {
                            Task { await authenticateUser() }
                        }
                }
                appCounterText
                    .font(.footnote)
                if sharedModel.multiLCStatus == 2 {
                    Text("lc.appList.manageInPrimaryTip".loc)
                        .font(.footnote)
                        .foregroundStyle(.gray)
                }
            }
            .onChange(of: pages.count) { count in
                if gridPage >= count { gridPage = max(0, count - 1) }
            }
            .onChange(of: searchContext.debouncedQuery) { _ in gridPage = 0 }
            .onChange(of: selectedCategory) { _ in gridPage = 0 }
        }
    }

    @ViewBuilder
    var appsContent: some View {
        if containerViewMode == "list" {
            LazyVStack(spacing: 12) {
                ForEach(filteredApps, id: \.self) { app in
                    LCAppListCard(model: app) {
                        launchGuest(app)
                    }
                    .onTapGesture {
                        launchGuest(app)
                    }
                    .contextMenu { appContextMenu(app) }
                }
            }
            .padding()
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 12)], spacing: 16) {
                ForEach(filteredApps, id: \.self) { app in
                    LCAppGridCell(model: app)
                        .onTapGesture {
                            launchGuest(app)
                        }
                        .contextMenu { appContextMenu(app) }
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    var hiddenAppsContent: some View {
        if LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            if sharedModel.isHiddenAppUnlocked {
                VStack(alignment: .leading) {
                    HStack {
                        Text("lc.appList.hiddenApps".loc)
                            .font(.system(.title2).bold())
                        Spacer()
                    }
                    .padding(.horizontal)
                    hiddenAppsGridOrList
                    if sharedModel.hiddenApps.count == 0 {
                        Text("lc.appList.hideAppTip".loc)
                            .foregroundStyle(.gray)
                            .padding(.horizontal)
                    }
                }
            }
        } else if sharedModel.hiddenApps.count > 0 {
            VStack(alignment: .leading) {
                HStack {
                    Text("lc.appList.hiddenApps".loc)
                        .font(.system(.title2).bold())
                    Spacer()
                }
                .padding(.horizontal)
                if sharedModel.isHiddenAppUnlocked {
                    hiddenAppsGridOrList
                } else {
                    LazyVStack {
                        ForEach(filteredHiddenApps, id: \.self) { _ in
                            LCAppSkeletonBanner()
                        }
                    }
                    .padding()
                    .onTapGesture {
                        Task { await authenticateUser() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    var hiddenAppsGridOrList: some View {
        if containerViewMode == "list" {
            LazyVStack(spacing: 12) {
                ForEach(filteredHiddenApps, id: \.self) { app in
                    LCAppListCard(model: app) {
                        launchGuest(app)
                    }
                    .onTapGesture {
                        launchGuest(app)
                    }
                    .contextMenu { appContextMenu(app) }
                }
            }
            .padding()
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 12)], spacing: 16) {
                ForEach(filteredHiddenApps, id: \.self) { app in
                    LCAppGridCell(model: app)
                        .onTapGesture {
                            launchGuest(app)
                        }
                        .contextMenu { appContextMenu(app) }
                }
            }
            .padding()
        }
    }

    @ViewBuilder
    func appContextMenu(_ app: LCAppModel) -> some View {
        // Custom v11: label the two launch entries by mode (both read
        // 「启动」 before); add 游戏设置 next to 应用设置， scoped to app.
        Button {
            launchGuest(app)
        } label: {
            Label(app.shouldLaunchInMultitaskMode ? "多任务启动".loc : "经典启动".loc,
                  systemImage: app.shouldLaunchInMultitaskMode ? "macwindow.badge.plus" : "play.fill")
        }
        if #available(iOS 16.0, *) {
            Button {
                launchGuest(app, multitask: !app.shouldLaunchInMultitaskMode)
            } label: {
                Label(app.shouldLaunchInMultitaskMode ? "经典启动".loc : "多任务启动".loc,
                      systemImage: app.shouldLaunchInMultitaskMode ? "play.fill" : "macwindow.badge.plus")
            }
        }
        Button {
            if app.delegate == nil {
                app.delegate = self
            }
            openNavigationView(view: AnyView(LCAppSettingsView(model: app)))
        } label: {
            Label("应用设置".loc, systemImage: "gearshape")
        }
        Button {
            if let id = LCCategoryManager.uniqueId(for: app) {
                UserDefaults.standard.set(id, forKey: "LCGameSettingsAppId")
                UserDefaults.standard.set("", forKey: "LCGameSettingsContainer")
                UserDefaults.standard.set("", forKey: "LCGameSettingsTid")
            }
            openNavigationView(view: AnyView(LCGameSettingsView()))
        } label: {
            Label("游戏设置".loc, systemImage: "gamecontroller")
        }
        if !app.uiIsShared, let folderName = app.uiSelectedContainer?.folderName,
           let url = URL(string: "shareddocuments://\(LCPath.dataPath.path)/\(folderName)") {
            Button {
                UIApplication.shared.open(url)
            } label: {
                Label("lc.appBanner.openDataFolder".loc, systemImage: "folder")
            }
        }
        // Custom v20: 分类 entry replaced by red 删除卸载 (user
        // 2026-12-15: no way to delete guests; category management
        // stays via 管理）. Uses the existing uninstall flow with its
        // confirm + delete-data dialogs; running guest stopped first.
        if !app.uiIsShared {
            Button(role: .destructive) {
                deleteGuest(app)
            } label: {
                Label("删除卸载".loc, systemImage: "trash")
            }
        }
    }

    func deleteGuest(_ app: LCAppModel) {
        let containerIds = app.appInfo.containers.map { $0.folderName }
        LCRunningGuestRegistry.shared.killGuests(dataUUIDs: containerIds)
        guard let bundlePath = app.appInfo.bundlePath(),
              let presenter = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })?
                .keyWindow?.rootViewController else {
            return
        }
        // Give the killed guest a beat to die before files go away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            LCBuiltInThemeHostBridge.uninstallApp(
                bundlePath: bundlePath,
                folderName: app.appInfo.relativeBundlePath ?? "",
                isShared: app.uiIsShared,
                presenter: presenter
            ) { success, error in
                if !success, let error {
                    let alert = UIAlertController(title: "删除失败".loc, message: error, preferredStyle: .alert)
                    alert.addAction(UIAlertAction(title: "lc.common.ok".loc, style: .default))
                    presenter.present(alert, animated: true)
                }
            }
        }
    }

    func launchGuest(_ app: LCAppModel, multitask: Bool? = nil) {
        if app.delegate == nil {
            app.delegate = self
        }
        Task {
            if app.appInfo.isLocked && !sharedModel.isHiddenAppUnlocked {
                do {
                    if !(try await LCUtils.authenticateUser()) {
                        return
                    }
                } catch {
                    errorInfo = error.localizedDescription
                    errorShow = true
                    return
                }
            }
            do {
                try await app.runApp(multitask: multitask)
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
        }
    }
}
