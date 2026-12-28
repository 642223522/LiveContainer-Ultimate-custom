//
//  ContentView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Combine
import SwiftUI
import UniformTypeIdentifiers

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

/// V43: 安装被用户取消（替换确认取消/隐藏应用认证未过）单独
/// 成型：源页 installer 抛回源页显示，普通入口 catch 到它只
/// 收进度不弹错误，不误报成安装失败。
enum LCInstallCancelledError: LocalizedError {
    case cancelled
    var errorDescription: String? { "已取消安装" }
}

struct LCAppListView : View, LCAppBannerDelegate, LCAppModelDelegate {
    @State var didAppear = false
    // ipa choosing stuff
    @State var choosingIPA = false
    @State var choosingIDSignIPA = false
    @State var choosingP12SignIPA = false
    @State var idSignMessage: String? = nil
    @State var lastIDSignIPA: URL? = nil
    @State var lastSignRoute: SigningRoute = .appleID
    // V52: ID 签名安装全走 Gnoix AutoSign 原链（居中弹窗+签名控制台）。
    @ObservedObject private var autoSign = AutoSignManager.shared
    @State var gnoixModal: CustomModalType? = nil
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
    
    @State private var jitLog = ""
    @StateObject private var jitAlert = YesNoHelper()
    
    @StateObject private var runWhenMultitaskAlert = YesNoHelper()
    
    @StateObject private var generatedIconStyleSelector = AlertHelper<GeneratedIconStyle>()
    
    @State var safariViewOpened = false
    @State var safariViewURL = URL(string: "https://google.com")!
    
    @State private var navigateTo : AnyView?
    @State private var isNavigationActive = false
    

    @State private var customSortViewPresent = false
    
    @EnvironmentObject private var sharedModel : SharedModel
    @EnvironmentObject private var sharedAppSortManager : LCAppSortManager
    
    // V23: V19 container home — grid paging by default, scope chips.
    @AppStorage("LCContainerViewMode", store: LCUtils.appGroupUserDefault) private var containerViewMode = "grid"
    @State private var gridPage = 0
    // V32: available memory under the large-memory entitlement,
    // read once each time the container page appears (no timer).
    @State private var availableMemoryGB: Double? = nil
    @State private var counterRefreshTick = 0
    // V31: 三合一分组恢复 — 可编辑分类 chips（替代全部/共享/本地）
    // V43: 选中分组存 LCCategoryManager，改名跟随/删除回全部。
    private var selectedCategory: String? { categoryManager.selectedCategory }
    @State private var categoryManagePresent = false
    @ObservedObject private var categoryManager = LCCategoryManager.shared
    @ObservedObject private var extensionStore = LCExtensionStore.shared
    @State private var showSources = false
    // V43: livecontainer://source 深链转交源 sheet 的待处理 URL
    @State private var pendingSourceDeepLink: URL? = nil
    @State private var showPatches = false
    @State private var showJIT = false
    @State private var showExtensions = false
    // V39: 扩展直达行启动快照（nil=尚未快照）；导入/启停/
    // 更新/删除不即时增减，彻底退出重启后生效（弹窗明说）。
    @State private var extensionDirectItems: [LCExtensionDirectItem]? = nil
    @State private var openedExtensionID: String? = nil
    @State private var multitaskExtensionID: String? = nil
    @State private var uninstallTarget: LCAppModel?
    @ObservedObject private var wallpaper = LCV22Wallpaper.shared
    /// 经典模式内置 JIT attach 已失败：弹窗按钮改「无 JIT 启动」明说。
    @State private var jitAttachFailed = false
    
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
    
    // MARK: - V23 container home (V19 look)

    /// V39: 扩展直达行——搜索栏与分组行之间，一行横排已启用
    /// 已加载扩展的图标+名字，点直接打开扩展界面（推入导航，
    /// 返回键回容器）；扩展多时横滑；无扩展整块不显示不占位。
    @ViewBuilder
    var extensionDirectRow: some View {
        if let items = extensionDirectItems, !items.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(items) { item in
                        Button {
                            if extensionStore.isMultitask(id: item.id) {
                                multitaskExtensionID = item.id
                            } else {
                                openedExtensionID = item.id
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: item.iconSystemName)
                                    .font(.system(size: 22))
                                    .frame(width: 48, height: 48)
                                    .background(RoundedRectangle(cornerRadius: 12)
                                        .fill(Color(uiColor: UIColor.secondarySystemBackground)))
                                Text(item.title)
                                    .font(.caption)
                                    .lineLimit(1)
                            }
                            .foregroundColor(Color(uiColor: UIColor.label))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开扩展\(item.title)")
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    var chipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Menu {
                    Picker("排序", selection: $sharedAppSortManager.appSortType) {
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
                    .background(Capsule().fill(Color(uiColor: UIColor.secondarySystemBackground)))
                    .foregroundColor(Color(uiColor: UIColor.label))
                }
                .onChange(of: sharedAppSortManager.appSortType) { newValue in
                    if newValue == .custom {
                        customSortViewPresent = true
                    }
                }
                LCCategoryChip(title: "全部", selected: selectedCategory == nil) {
                    categoryManager.selectedCategory = nil
                    gridPage = 0
                }
                ForEach(categoryManager.allCategories, id: \.self) { category in
                    LCCategoryChip(title: category, selected: selectedCategory == category) {
                        categoryManager.selectedCategory =
                            selectedCategory == category ? nil : category
                        gridPage = 0
                    }
                }
                // V37: 管理分组胶囊只显示 + 号，功能不变
                Button {
                    categoryManagePresent = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color(uiColor: UIColor.secondarySystemBackground)))
                        .foregroundColor(Color(uiColor: UIColor.label))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("管理分组")
            }
            .padding(.horizontal)
        }
    }

    private var appCounterText: some View {
        _ = counterRefreshTick // V35: tap-to-refresh recount
        let appCount = sharedModel.isHiddenAppUnlocked ? filteredApps.count + filteredHiddenApps.count : filteredApps.count
        let base = appCount > 0 || searchContext.debouncedQuery != "" ? "lc.appList.appCounter %lld".localizeWithFormat(appCount) : (sharedModel.multiLCStatus == 2 ? "lc.appList.convertToSharedToShowInLC2".loc : "lc.appList.installTip".loc)
        let text = availableMemoryGB.map { String(format: "%@ · 可用内存 %.2f GB", base, $0) } ?? base
        return Text(text)
            .padding(.horizontal)
            .foregroundStyle(.gray)
            .onTapGesture {
                // V35: single tap refreshes count + available memory
                // (no triple-tap unlock, no timer).
                let bytes = LCUtils.availableMemoryBytes()
                availableMemoryGB = bytes > 0 ? Double(bytes) / 1_000_000_000.0 : nil
                counterRefreshTick += 1
            }
    }

    /// V19 home-screen paging grid: columns/rows from actual area.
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
                                LCV23AppGridCell(model: app)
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
        }
    }

    @ViewBuilder
    var listContent: some View {
        LazyVStack(spacing: 12) {
            ForEach(filteredApps, id: \.self) { app in
                LCV23AppListCard(model: app) {
                    launchGuest(app)
                }
                .onTapGesture { launchGuest(app) }
                .contextMenu { appContextMenu(app) }
            }
            if sharedModel.hiddenApps.count > 0 {
                HStack {
                    Text("lc.appList.hiddenApps".loc)
                        .font(.system(.title2).bold())
                    Spacer()
                }
                if sharedModel.isHiddenAppUnlocked {
                    ForEach(filteredHiddenApps, id: \.self) { app in
                        LCV23AppListCard(model: app) {
                            launchGuest(app)
                        }
                        .onTapGesture { launchGuest(app) }
                        .contextMenu { appContextMenu(app) }
                    }
                } else {
                    LCAppSkeletonBanner()
                        .onTapGesture {
                            Task { await authenticateUser() }
                        }
                }
            }
            appCounterText
            if sharedModel.multiLCStatus == 2 {
                Text("lc.appList.manageInPrimaryTip".loc).foregroundStyle(.gray)
            }
        }
        .padding()
    }

    @ViewBuilder
    func appContextMenu(_ app: LCAppModel) -> some View {
        // V31: no 多任务启动/经典启动 long-press items (user); tap launches per settings.
        if app.uiContainers.count > 1 {
            Menu("Containers") {
                ForEach(app.uiContainers, id: \.folderName) { container in
                    Button {
                        app.uiSelectedContainer = container
                    } label: {
                        if container == app.uiSelectedContainer {
                            Label(container.name, systemImage: "checkmark")
                        } else {
                            Text(container.name)
                        }
                    }
                }
            }
        }
        Button {
            if app.delegate == nil {
                app.delegate = self
            }
            openNavigationView(view: AnyView(LCAppSettingsView(model: app)))
        } label: {
            Label("应用设置", systemImage: "gearshape")
        }
        Menu {
            Button {
                categoryManager.setCategory(nil, for: app)
            } label: {
                if categoryManager.category(for: app) == nil {
                    Label("未分组", systemImage: "checkmark")
                } else {
                    Text("未分组")
                }
            }
            ForEach(categoryManager.allCategories, id: \.self) { category in
                Button {
                    categoryManager.setCategory(category, for: app)
                } label: {
                    if categoryManager.category(for: app) == category {
                        Label(category, systemImage: "checkmark")
                    } else {
                        Text(category)
                    }
                }
            }
            Divider()
            Button {
                categoryManagePresent = true
            } label: {
                Label("管理分组", systemImage: "slider.horizontal.3")
            }
        } label: {
            Label("移到分组", systemImage: "folder")
        }
        Button {
            if app.delegate == nil {
                app.delegate = self
            }
            UserDefaults.standard.set("\(app.uiIsShared ? "shared" : "local")|\(app.appInfo.relativeBundlePath ?? app.displayName)", forKey: "LCGameSettingsAppId")
            // V43: 写当前选中容器 folderName 并清旧 Tid，
            // 游戏设置页不再落到上一个游戏的容器/数据目录。
            UserDefaults.standard.set(app.uiSelectedContainer?.folderName ?? "",
                                      forKey: "LCGameSettingsContainer")
            UserDefaults.standard.removeObject(forKey: "LCGameSettingsTid")
            openNavigationView(view: AnyView(LCGameSettingsView()))
        } label: {
            Label("游戏设置", systemImage: "gamecontroller")
        }
        if !app.uiIsShared, let folderName = app.uiSelectedContainer?.folderName,
           let url = URL(string: "shareddocuments://\(LCPath.dataPath.path)/\(folderName)") {
            Button {
                UIApplication.shared.open(url)
            } label: {
                Label("lc.appBanner.openDataFolder".loc, systemImage: "folder")
            }
        }
        if !app.uiIsShared {
            Button(role: .destructive) {
                uninstallTarget = app
            } label: {
                Label("删除卸载", systemImage: "trash")
            }
        }
    }

    func launchGuest(_ app: LCAppModel, multitask: Bool? = nil) {
        if app.delegate == nil {
            app.delegate = self
        }
        if #available(iOS 16.0, *),
           let folder = app.uiSelectedContainer?.folderName,
           MultitaskManager.isUsing(container: folder) {
            var found = false
            if #available(iOS 16.1, *) {
                found = MultitaskWindowManager.openExistingAppWindow(dataUUID: folder)
            }
            if !found {
                found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: folder)
            }
            if found {
                return
            }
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

    func uninstallGuest(_ app: LCAppModel, deleteData: Bool) {
        do {
            guard let bundlePath = app.appInfo.bundlePath() else {
                throw CocoaError(.fileNoSuchFile)
            }
            let containers = app.appInfo.containers
            try FileManager.default.removeItem(atPath: bundlePath)
            removeApp(app: app)
            if deleteData {
                for container in containers {
                    let dataUUID = container.folderName
                    try? FileManager.default.removeItem(at: LCPath.dataPath.appendingPathComponent(dataUUID))
                    LCUtils.removeAppKeychain(dataUUID: dataUUID)
                    DataManager.shared.model.appDataFolderNames.removeAll { $0 == dataUUID }
                }
            }
            LCV22LogWrite("已卸载：\(app.appInfo.displayName())\(deleteData ? "（含数据）" : "")", category: .sandbox, level: .warning)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            LCV22LogWrite("卸载失败：\(app.appInfo.displayName()) \(error.localizedDescription)", category: .sandbox, level: .error)
        }
    }

    /// V57 双入口并存不串（用户改定）：
    /// - 「p12 一键签名安装」= V56 现入口改名保留，自动
    ///   签名安装走 p12 证书通道，删选扩展那步（可保留
    ///   扩展自动全保留，不弹窗）；
    /// - 「ID 签名安装」专门走 ID 登录通道（咱们登录
    ///   主体同步会话），扩展保留选择照旧。
    /// 两条都选 IPA 直达控制台小窗，无安装方式选择、无
    /// Bundle ID 检测，界面无 Gnoix 字样；通道显式传，
    /// 不再靠 resolve 默认（V56 没传默认有 p12 优先 p12，
    /// ID 入口串去了 p12）。蜂窝先小窗提示确认才开始
    /// （一步一小窗手动飞行：开飞行→开隧道建连持有→
    /// 关飞行只验存活不新探、不重开 Wi-Fi、状态变化
    /// 自动续任务）；Wi-Fi 直接走不弹窗。p12 tab 保持
    /// 自己的引擎/控制台。
    func startIDSignInstall(_ picked: URL) {
        startDesktopSignInstall(
            picked, route: .appleID,
            keepExtensionsOverride: nil, action: "ID 签名安装")
    }

    func startP12SignInstall(_ picked: URL) {
        startDesktopSignInstall(
            picked, route: .customCertificate,
            keepExtensionsOverride: true,
            action: "p12 一键签名安装")
    }

    private func startDesktopSignInstall(
        _ picked: URL, route: SigningRoute,
        keepExtensionsOverride: Bool?, action: String
    ) {
        lastIDSignIPA = picked
        lastSignRoute = route
        Task { @MainActor in
            // V58: p12 一键直接装，不走流量回环流程（真机
            // 验通控制台飞行也能装）；只有 ID 签名走蜂窝引导。
            if route == .appleID {
                // V68 流量 ID 签名隧道识别（只改 ID 入口，
                // JIT 入口/⚡️检测零改动）：隧道真连上算识别
                // ——已有持有连接活着（LocalDevVPN 已连/
                // 飞行建立后保住）直接继续原任务，不再逼走
                // 飞行三步（SideStore 口径，只认已建立连接
                // 存活，绝不新建探测判隧道）。
                if SideRemoteInstallerService.shared
                    .hasHeldConnection {
                    LCV22LogWrite(
                        "流量 ID 签名：已识别持有隧道连接，直接继续\(action)",
                        category: .jit)
                } else {
                    // 等选包器收起再弹蜂窝确认小窗，免得小窗
                    // 被正在 dismiss 的选包器吞掉没识别。
                    try? await Task.sleep(
                        nanoseconds: 600_000_000)
                    guard await LCCellularGuide.shared
                        .prepareIfNeeded(action: action) else {
                        idSignMessage = "已取消\(action)（蜂窝模式引导未完成）。"
                        return
                    }
                }
            }
            LCGnoixSessionBridge.syncFromHostSign()
            autoSign.pendingInstallSigningRoute = nil
            let appName = (try? IPAParserService.shared
                .inspectIPA(at: picked))?.appName
                ?? picked.lastPathComponent
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                gnoixModal = .signingConsole(appName: appName)
            }
            let res = await autoSign.installExternalIPA(
                url: picked,
                keepExtensionsOverride: keepExtensionsOverride,
                signingRouteOverride: route)
            if !res.success {
                idSignMessage = res.message
            }
        }
    }

    /// V57: 分享进来的 IPA 走 p12 一键 / ID 签名入口：
    /// 先按书签解析分享文件并拷到本地临时目录（安全域
    /// 访问随分享扩展结束失效，拷贝后通道/流量流程
    /// 等多久都不丢文件），再进对应入口，前置检查与
    /// 容器「+」菜单一致。
    @MainActor
    func handleSharedSignInstall(urlStr: String, route: SigningRoute) async {
        if route == .customCertificate, !autoSign.hasCustomCertificate {
            idSignMessage = "还没导入 p12 证书。先到「证书」页导入 p12 与描述文件，再用 p12 一键签名安装；或用 ID 签名安装。"
            return
        }
        if route == .appleID, !LCHostSignManager.shared.isLoggedIn {
            idSignMessage = "先登录 Apple ID：点搜索栏右边的「登录」胶囊，登录后再用 ID 签名安装。"
            return
        }
        guard var fileURL = URL(string: urlStr), fileURL.isFileURL else {
            idSignMessage = "分享进来的文件打不开，请重新分享一次。"
            return
        }
        let fm = FileManager.default
        var didStartAccessing = false
        if !fm.isReadableFile(atPath: fileURL.path),
           let bookmarkData = LCUtils.appGroupUserDefault
               .data(forKey: "LCLaunchExtensionFileBookmark") {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: URL.BookmarkResolutionOptions(rawValue: 1 << 10),
                relativeTo: nil, bookmarkDataIsStale: &isStale) {
                fileURL = resolved
                didStartAccessing =
                    resolved.startAccessingSecurityScopedResource()
            }
        }
        if !fm.isReadableFile(atPath: fileURL.path), !didStartAccessing {
            didStartAccessing = fileURL.startAccessingSecurityScopedResource()
        }
        defer {
            if didStartAccessing {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }
        let copyURL = fm.temporaryDirectory
            .appendingPathComponent(
                "SharedSignInstall-\(UUID().uuidString)-\(fileURL.lastPathComponent)")
        do {
            try fm.copyItem(at: fileURL, to: copyURL)
        } catch {
            idSignMessage = "分享进来的文件读取失败：\(error.localizedDescription)"
            return
        }
        if route == .customCertificate {
            startP12SignInstall(copyURL)
        } else {
            startIDSignInstall(copyURL)
        }
    }

    /// V57: 控制台「写入桌面」重试（此前容器页没接回调，
    /// 按钮是死的）：已签产物走配对通道装机，蜂窝同样先
    /// 过流量引导，Wi-Fi 直接走。
    func retryIDSignDesktopInstall() {
        Task { @MainActor in
            guard let url = autoSign.lastSignedPackageURL,
                  let bundleID = autoSign.lastSignedApp?.bundleID,
                  !bundleID.isEmpty else {
                idSignMessage = "还没有已签名的安装包，先完成一次 ID 签名安装。"
                return
            }
            // V58: p12 产物重试直接装；ID 产物才走流量引导。
            if lastSignRoute == .appleID {
                guard await LCCellularGuide.shared.prepareIfNeeded(
                    action: "写入桌面") else {
                    autoSign.logSigning("已取消写入桌面（蜂窝模式引导未完成）")
                    return
                }
            }
            // V66: p12 产物 OTA 直装，不用配对隧道。
            if lastSignRoute == .customCertificate {
                LCOtaInstaller.shared.startInstall(
                    ipaURL: url, bundleID: bundleID,
                    appName: autoSign.lastSignedApp?.appName ?? bundleID,
                    version: autoSign.lastSignedApp?.version ?? "1.0")
                autoSign.isProcessing = false
                autoSign.signingCompletedSuccessfully = true
                autoSign.progress = 1.0
                autoSign.statusMessage = "已发起 OTA 安装，系统弹窗点安装"
                autoSign.logSigning("✔ OTA 直装已发起：\(bundleID)")
                return
            }
            guard let pairing = autoSign.pairingFile,
                  pairing.hasValidCredentials else {
                autoSign.logSigning("❌ 还没有配对文件。先到 ID 签名页完成配对，再回来装桌面。")
                idSignMessage = "还没有配对文件。先到 ID 签名页完成配对，再回来装桌面。"
                return
            }
            autoSign.isProcessing = true
            autoSign.progress = 0.7
            autoSign.statusMessage = "正在通过配对通道安装到桌面…"
            autoSign.logSigning("正在通过配对通道写入桌面…")
            do {
                try await SideRemoteInstallerService.shared.installIPA(
                    packageURL: url, bundleID: bundleID,
                    pairingFile: pairing
                ) { status, progress in
                    Task { @MainActor in
                        autoSign.statusMessage = status
                        autoSign.progress = 0.7 + progress * 0.3
                    }
                }
                autoSign.isProcessing = false
                autoSign.signingCompletedSuccessfully = true
                autoSign.progress = 1.0
                autoSign.statusMessage = "已安装到桌面"
                autoSign.logSigning("✔ 已安装到桌面：\(bundleID)")
            } catch {
                autoSign.isProcessing = false
                autoSign.signingCompletedSuccessfully = false
                autoSign.progress = 0
                autoSign.statusMessage = "安装到桌面失败"
                autoSign.logSigning(
                    "❌ 安装到桌面失败：\(error.localizedDescription)（需要回环 VPN/隧道在线）")
            }
        }
    }

    var body: some View {
        NavigationView {
            ZStack {
                LCV22WallpaperBackground()
                VStack(spacing: 10) {
                    LCV22ContainerHeaderView(
                        query: $searchContext.query,
                        onWallpaper: wallpaper.hasWallpaper
                    )
                    extensionDirectRow
                    chipsRow
                    NavigationLink(
                        destination: openedExtensionID.map {
                            LCExtensionModuleView(moduleID: $0)
                        },
                        isActive: Binding(
                            get: { openedExtensionID != nil },
                            set: { if !$0 { openedExtensionID = nil } }),
                        label: { EmptyView() })
                    .hidden()
                    NavigationLink(
                        destination: navigateTo,
                        isActive: $isNavigationActive,
                        label: {
                            EmptyView()
                    })
                    .hidden()
                    if containerViewMode == "grid" {
                        pagingGridContent
                    } else {
                        ScrollView {
                            listContent
                        }
                        .coordinateSpace(name: "scroll")
                    }
                }
            }
            .navigationBarProgressBar(show:$installprogressVisible, progress: $installProgressPercentage)
            .onAppear {
                // V32: read available memory once per entry, no refresh loop.
                let bytes = LCUtils.availableMemoryBytes()
                availableMemoryGB = bytes > 0 ? Double(bytes) / 1_000_000_000.0 : nil
                if !didAppear {
                    onAppear()
                    // V35: 宿主启动加载已启用扩展（只跑一次，
                    // 不触发任何 JIT 检测/连接）
                    LCExtensionStore.shared.loadEnabledIfNeeded()
                    // V43: 直达行不在加载刚发起时快照（重签中的
                    // 扩展还没终态会漏）；等启动批次全部终态后
                    // 快照一次，只含批次内 id，之后导入/启停/
                    // 删除重启才增减。批次已先完成则这里直接取。
                }
                if extensionDirectItems == nil,
                   extensionStore.initialLoadCompleted {
                    extensionDirectItems = extensionStore.initialDirectItems()
                }
            }
            .onChange(of: extensionStore.initialLoadCompleted) { completed in
                if completed, extensionDirectItems == nil {
                    extensionDirectItems = extensionStore.initialDirectItems()
                }
            }
            .navigationTitle("容器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // V25: ⚡️ + 补丁模块 together in ONE capsule at
                // top-right (single ToolbarItem, two buttons);
                // 源 / 网格·列表 / 添加 stay top-right too.
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 18) {
                        Button { showJIT = true } label: { LCV22BoltIcon().frame(width: 22, height: 22) }
                            .accessibilityLabel("JIT")
                        // V35: 扩展入口在 ⚡️ 和补丁模块中间
                        Button { showExtensions = true } label: {
                            Label("扩展", systemImage: "puzzlepiece.extension").labelStyle(.iconOnly)
                        }
                        .accessibilityLabel("扩展")
                        Button { showPatches = true } label: {
                            Label("补丁", systemImage: "wrench.and.screwdriver").labelStyle(.iconOnly)
                        }
                        .accessibilityLabel("补丁")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSources = true } label: {
                        Label("源", systemImage: "books.vertical").labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("源")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        containerViewMode = containerViewMode == "grid" ? "list" : "grid"
                    } label: {
                        Label("列表/网格切换", systemImage: containerViewMode == "grid" ? "list.bullet" : "square.grid.2x2")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("列表/网格切换")
                }
                if sharedModel.multiLCStatus != 2 {
                    ToolbarItem(placement: .topBarTrailing) {
                        if installprogressVisible {
                            ProgressView().progressViewStyle(.circular)
                        } else {
                            Menu {
                                Button("lc.appList.installFromIpa".loc, systemImage: "doc.badge.plus") {
                                    choosingIPA = true
                                }
                                // V57 双入口：p12 一键（自动 p12 通道，
                                // 不选扩展）+ ID 签名（ID 登录通道），不串。
                                Button("p12 一键签名安装", systemImage: "bolt.badge.checkmark") {
                                    if autoSign.hasCustomCertificate {
                                        choosingP12SignIPA = true
                                    } else {
                                        idSignMessage = "还没导入 p12 证书。先到「证书」页导入 p12 与描述文件，再用 p12 一键签名安装；或用 ID 签名安装。"
                                    }
                                }
                                Button("ID 签名安装", systemImage: "person.crop.circle.badge.checkmark") {
                                    if LCHostSignManager.shared.isLoggedIn {
                                        choosingIDSignIPA = true
                                    } else {
                                        idSignMessage = "先登录 Apple ID：点搜索栏右边的「登录」胶囊，登录后再用 ID 签名安装。"
                                    }
                                }
                            } label: {
                                Label("add", systemImage: "plus").labelStyle(.iconOnly)
                            }
                            .accessibilityLabel("添加")
                        }
                    }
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
        .alert("lc.appBanner.confirmUninstallTitle".loc, isPresented: Binding(
            get: { uninstallTarget != nil },
            set: { if !$0 { uninstallTarget = nil } }
        )) {
            Button("lc.appBanner.uninstall".loc, role: .destructive) {
                if let app = uninstallTarget { uninstallGuest(app, deleteData: false) }
                uninstallTarget = nil
            }
            Button("卸载并删除数据", role: .destructive) {
                if let app = uninstallTarget { uninstallGuest(app, deleteData: true) }
                uninstallTarget = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                uninstallTarget = nil
            }
        } message: {
            Text(uninstallTarget.map { "lc.appBanner.confirmUninstallMsg %@".localizeWithFormat($0.displayName) } ?? "")
        }
        .betterFileImporter(isPresented: $choosingIPA, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
            Task { await startInstallApp(fileUrls[0]) }
        }, onDismiss: {
            choosingIPA = false
        })
        .betterFileImporter(isPresented: $choosingIDSignIPA, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
            // V57: ID 签名选包直达控制台，ID 登录通道，
            // 扩展保留选择照旧。
            startIDSignInstall(fileUrls[0])
        }, onDismiss: {
            choosingIDSignIPA = false
        })
        .betterFileImporter(isPresented: $choosingP12SignIPA, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
            // V57: p12 一键选包直达控制台，自动 p12 通道，
            // 不选扩展（可保留扩展自动全保留）。
            startP12SignInstall(fileUrls[0])
        }, onDismiss: {
            choosingP12SignIPA = false
        })
        .overlay {
            if gnoixModal != nil {
                ModernModalHostView(
                    activeModal: $gnoixModal,
                    onInstallToSpringboard: {
                        retryIDSignDesktopInstall()
                    },
                    onExportSignedIPA: { url in
                        LCExportPresenter.export(urls: [url]) { _ in }
                    })
                    .zIndex(996)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSNotification.Name("LCIDSignInstallIPA"))) { note in
            if let url = note.object as? URL { startIDSignInstall(url) }
        }
        .overlay {
            if let mid = multitaskExtensionID {
                LCExtensionMultitaskWindow(
                    moduleID: mid,
                    title: extensionDirectItems?.first(where: { $0.id == mid })?.title ?? "扩展") {
                    multitaskExtensionID = nil
                }
                .zIndex(997)
            }
        }
        .background(EmptyView().cellularGuideSheet())
        .alert("签名安装", isPresented: Binding(
            get: { idSignMessage != nil },
            set: { if !$0 { idSignMessage = nil } }
        )) {
            // V59: 弹窗只弹一次。预检已自动复用过一次：
            // 真无匹配私钥不再给复用按钮（明说导入备份，
            // 只留「好」）；票据/网络类临时失败才给重试
            // 一次，失败后清标志只报真实错误，不再循环。
            // 绝不吊销之前的证书。
            if autoSign.showingCertReuseDecision {
                if autoSign.pendingCertReuseInfo?.canRetryReuse == true {
                    Button("复用已有证书并重试") {
                        idSignMessage = nil
                        Task { @MainActor in
                            if await LCHostSignManager.shared
                                .reuseExistingCertificate() {
                                autoSign.retryAfterCertReuseResolution()
                            } else {
                                autoSign.finishCertReuseDecisionAfterFailure()
                                lastIDSignIPA = nil
                                idSignMessage = LCHostSignManager.shared.lastError
                                    ?? "复用已有证书失败"
                            }
                        }
                    }
                }
                Button("取消", role: .cancel) {
                    idSignMessage = nil
                    autoSign.cancelCertReuseDecision()
                }
            } else if let lastIDSignIPA {
                Button("重试") {
                    idSignMessage = nil
                    // V57: 按上次入口的通道重试，不串。
                    if lastSignRoute == .customCertificate {
                        startP12SignInstall(lastIDSignIPA)
                    } else {
                        startIDSignInstall(lastIDSignIPA)
                    }
                }
            }
            Button("好", role: .cancel) { idSignMessage = nil }
        } message: {
            Text(idSignMessage ?? "")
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
        .sheet(isPresented: $jitAlert.show, onDismiss: {
            jitAlert.close(result: false)
        }) {
            JITEnablingModal.smallWindowSheet()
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
        .sheet(isPresented: $customSortViewPresent) {
            LCCustomSortView()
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
        .sheet(isPresented: $showSources, onDismiss: {
            pendingSourceDeepLink = nil
        }) {
            LCStoreRootView(installer: { fileURL, _, _ in
                // V43: 直接 await 真安装，失败抛回源页 perform
                // 的 catch 显示，不再通知转发 fire-and-forget；
                // 忙时抛错明说，不静默丢弃。
                defer { try? FileManager.default.removeItem(at: fileURL) }
                guard !installprogressVisible else {
                    throw "正在安装另一个应用，等它装完再试。"
                }
                guard sharedModel.multiLCStatus != 2 else {
                    throw "lc.appList.manageInPrimaryTip".loc
                }
                installprogressVisible = true
                do {
                    try await installIpaFile(fileURL)
                } catch {
                    installprogressVisible = false
                    throw error
                }
            }, deepLink: pendingSourceDeepLink)
        }
        .sheet(isPresented: $showPatches) { LCTweaksView() }
        .sheet(isPresented: $showExtensions) { LCExtensionsView() }
        .sheet(isPresented: $categoryManagePresent) { LCCategoryManageView() }
        .sheet(isPresented: $showJIT) { NavigationView { LCV22JITPageView() } }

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
                        Text(jitAttachFailed ? "无 JIT 启动" : "lc.appBanner.jitLaunchNow".loc)
                    }
                }
            }
        }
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
            // V35: strict hiding removed; hidden apps considered,
            // locked ones still authenticate below.
            appListsToConsider.append(sharedModel.hiddenApps)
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


    
    func startInstallApp(_ fileUrl:URL) async {
        do {
            self.installprogressVisible = true
            try await installIpaFile(fileUrl)
            try FileManager.default.removeItem(at: fileUrl)
        } catch is LCInstallCancelledError {
            // 用户取消不误报错误
            self.installprogressVisible = false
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
        LCV22LogWrite("开始安装 IPA：\(url.lastPathComponent)", category: .source)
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
                // V43: 认证未过=取消型抛错，认证报错原样抛，
                // 都不再静默 return 让调用方以为装上了。
                if !(try await LCUtils.authenticateUser()) {
                    self.installprogressVisible = false
                    throw LCInstallCancelledError.cancelled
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
                // V43: 用户取消单独成型抛回调用方
                self.installprogressVisible = false
                try? fm.removeItem(at: payloadPath)
                throw LCInstallCancelledError.cancelled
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
            throw "lc.appList.appInfoInitError".loc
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
        
        LCV22LogWrite("IPA 已安装：\(finalNewApp.displayName())\(signSuccess ? "，签名完成" : "，未签名")", category: .source, level: signSuccess ? .info : .warning)
        // 签名成功但带警告仍按旧行为弹提示；签名真失败在下面
        // 注册进列表后抛错回调用方（源页/普通入口各自显示），
        // 不再只弹个框就 return 成功。
        if let signError, signSuccess {
            errorInfo = "\("lc.appList.signSuccessWithError".loc)\n\n\(signError)"
            errorShow = true
        }
        
        if let appToReplace {
            LCAppModel.copy(fromApp: appToReplace, toAppInfo: finalNewApp)
        } else {
            // enable SDK version spoof by defalut
            finalNewApp.spoofSDKVersion = true
            // 缝合怪: new installs default ON 修复档案汇入/本地通知/后台处理任务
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
        if let signError, !signSuccess {
            throw signError.loc
        }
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
            } catch is LCInstallCancelledError {
                // 用户取消不误报错误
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
        } catch is LCInstallCancelledError {
            // 用户取消不误报错误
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
        if appFound == nil {
            for app in sharedModel.hiddenApps {
                if app.appInfo.relativeBundlePath == bundleId {
                    appFound = app
                    isFoundAppLocked = true
                    break
                }
            }
        }
        
        if appFound == nil && bundleId == "builtinSideStore" {
            appFound = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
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
        await MainActor.run {
            jitLog = ""
            jitAttachFailed = false
        }
        let enableJITTask = Task {
            let ok = await LCUtils.askForJIT(withScript: script, appName: appName, classicMode: classicMode) { newMsg in
                Task { await MainActor.run {
                    self.jitLog += "\(newMsg)\n"
                }}
            }
            // 内置 JIT 的 askForJIT 返回真 attach 结果，失败不许丢：
            // 弹窗按钮变「无 JIT 启动」+ 日志明说。外部启动器返回
            // false 是「已跳外部、等手动确认」的既有口径，不算失败。
            if !ok, JITEnablerType.resolved == .BuiltInScript {
                LCV22LogWrite("经典模式内置 JIT attach 失败，弹窗改为无 JIT 启动（\(appName)）",
                              category: .jit, level: .warning)
                await MainActor.run {
                    self.jitAttachFailed = true
                    self.jitLog += "内置 JIT attach 失败：点右上角「无 JIT 启动」将不带 JIT 启动客人。\n"
                }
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
        await MainActor.run {
            let encodedData = script?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
                
            
            do {
                let jitEnabler = JITEnablerType.resolved
                // 多任务 pid 路径只有内置 JIT / StikDebug / StosDebug
                // 有 pid 参数口径；其余启动器明确报错，不猜参数、
                // 不静默落 stikjit://。
                if jitEnabler == .SideStore || jitEnabler == .JITStreamerEBLegacy
                    || jitEnabler == .SideJITServer {
                    errorInfo = "启动器 \(jitEnabler.displayName) 不支持多任务（pid）JIT：请在 ⚡️ 页换内置 JIT / StikDebug / StosDebug，或用经典模式启动。"
                    errorShow = true
                    LCV22LogWrite("多任务 JIT 失败：启动器 \(jitEnabler.displayName) 不支持 pid 路径",
                                  category: .jit, level: .warning)
                    return
                }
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
                            errorInfo = "未找到 StosDebug，请先安装并转为共享应用。"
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

                // 内置 JIT = 宿主内 RSD attach 客人 pid，不带脚本；
                // 没配对直接报错，不许静默落 stikjit://。
                if jitEnabler == .BuiltInScript {
                    guard LCRSDJITManager.shared.hasRemotePairing else {
                        errorInfo = "内置 JIT 还没导入配对文件：先去设置导入经典/远程配对（任一），再带 JIT 启动。"
                        errorShow = true
                        LCV22LogWrite("多任务 JIT 失败：内置 JIT 无配对，未导入配对文件",
                                      category: .pairing, level: .warning)
                        return
                    }
                    Task {
                        let ok = await LCRSDJITManager.shared.attach(pid: pid)
                        if !ok {
                            await MainActor.run {
                                errorInfo = "JIT attach 失败：\(LCRSDJITManager.shared.state.label)"
                                errorShow = true
                            }
                        }
                    }
                    return
                }
                // 只剩 StikDebug/StikDebugLC：脚本在此生效。V24:
                // script already resolved by LCAppModel (per-app,
                // else ⚡️); empty hand-off resolves here.
                let effectiveScript = (script?.isEmpty == false)
                    ? (script ?? "")
                    : LCV24ResolvedJITScript(perAppID: nil, localBase64: nil).base64
                var components = URLComponents()
                components.scheme = "stikjit"
                components.host = "enable-jit"
                var queryItems = [URLQueryItem(name: "bundle-id", value: Bundle.main.bundleIdentifier ?? ""),
                                  URLQueryItem(name: "pid", value: String(pid))]
                if !effectiveScript.isEmpty {
                    queryItems.append(URLQueryItem(name: "script-data", value: effectiveScript))
                }
                components.queryItems = queryItems
                LCV22LogWrite("JIT 启动（PID \(pid)）：script-data \(effectiveScript.count) 字符，经 StikDebug attach 客人进程（启动器 \(jitEnabler.displayName)）", category: .jit)
                if let url = components.url {
                    if jitEnabler == .StikJITLC {
                        if let app = sharedModel.apps.first(where: { app in
                            return app.appInfo.urlSchemes().contains("stikjit") &&
                            (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                        }) {
                            Task { await openWebView(urlString: url.absoluteString) }
                        } else {
                            errorInfo = "未找到 StikDebug，请先安装并转为共享应用。"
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
        
        if url.scheme == "sidestore" && UserDefaults.sideStoreExist() {
            UserDefaults.standard.setValue(url.absoluteString, forKey: "launchAppUrlScheme")
            LCUtils.openSideStore(delegate: self)
            return
        }
        
        if url.host?.lowercased() == "source" || url.host?.lowercased() == "sources" {
            // V43: livecontainer://source?url= 打开源 sheet 并把
            // URL 交给 LCStoreRootView -> viewModel.handleDeepLink
            pendingSourceDeepLink = url
            showSources = true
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
                var action : String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "url", let installUrl1 = queryItem.value {
                        installUrl = installUrl1
                    } else if queryItem.name == "action" {
                        action = queryItem.value
                    }
                }
                if let installUrl {
                    // V57: 分享 Suggested 三条分发不串：
                    // install=装容器，p12=p12 一键签名安装，
                    // id=ID 签名安装（ID 通道+流量流程）。
                    switch action {
                    case "p12":
                        Task { await handleSharedSignInstall(
                            urlStr: installUrl, route: .customCertificate) }
                    case "id":
                        Task { await handleSharedSignInstall(
                            urlStr: installUrl, route: .appleID) }
                    default:
                        Task { await installFromUrl(urlStr: installUrl) }
                    }
                }
            }
        }
    }
    
}

extension View {
    func apply<V: View>(@ViewBuilder _ block: (Self) -> V) -> V { block(self) }
}
