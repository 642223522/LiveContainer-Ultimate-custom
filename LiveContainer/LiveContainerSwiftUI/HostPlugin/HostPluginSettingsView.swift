//
//  HostPluginSettingsView.swift
//  LiveContainerSwiftUI
//
//  Settings sections shown under the plugin manager's 已安装 tab
//  (and standalone via LCHostPluginSettingsView for LC 设置）:
//  备份与恢复 / 存储与缓存 / 外观主题 / 桌面图标 / 底部导航.
//
//  The sections themselves own no presentation: backup export /
//  import / share and message alerts go through
//  LCHostPluginBackupActions, provided by LCHostPluginBackupHost.
//  That keeps exactly one fileImporter / fileExporter / alert set
//  per screen instead of several competing SwiftUI presentations.
//  iOS 15 safe: no NavigationStack, no iOS 16+ modifiers.
//

import SwiftUI
import UniformTypeIdentifiers
import UIKit

// MARK: - Backup presentation host

struct LCHostPluginBackupActions {
    var exportBackup: () -> Void
    var importBackup: () -> Void
    var shareBackup: () -> Void
    var showMessage: (String) -> Void
}

/// Wraps content that needs backup export/import/share, owning the
/// file picker, exporter, share sheet and message alert.
struct LCHostPluginBackupHost<Content: View>: View {
    private let loader: LCHostPluginLoader
    private let registry: LCHostModuleRegistry
    private let store: LCHostPluginStore
    private let content: (LCHostPluginBackupActions) -> Content

    @State private var isImportingBackup = false
    @State private var isExportingBackup = false
    @State private var exportDocument = LCHostJSONDocument(data: Data())
    @State private var shareItem: LCHostShareItem?
    @State private var message: String?

    init(loader: LCHostPluginLoader = .shared,
         registry: LCHostModuleRegistry = .shared,
         store: LCHostPluginStore = .shared,
         @ViewBuilder content: @escaping (LCHostPluginBackupActions) -> Content) {
        self.loader = loader
        self.registry = registry
        self.store = store
        self.content = content
    }

    var body: some View {
        content(actions)
            .fileImporter(isPresented: $isImportingBackup,
                          allowedContentTypes: [.json],
                          allowsMultipleSelection: false) { result in
                handleBackupImport(result)
            }
            .fileExporter(isPresented: $isExportingBackup,
                          document: exportDocument,
                          contentType: .json,
                          defaultFilename: Self.backupFilename) { result in
                if case .failure(let error) = result {
                    message = "导出失败：\(error.localizedDescription)"
                }
            }
            .sheet(item: $shareItem) { item in
                LCHostActivityView(activityItems: [item.url])
            }
            .alert(isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } })) {
                Alert(title: Text("宿主插件"),
                      message: Text(message ?? ""),
                      dismissButton: .default(Text("好")))
            }
    }

    private var actions: LCHostPluginBackupActions {
        LCHostPluginBackupActions(
            exportBackup: {
                do {
                    exportDocument = LCHostJSONDocument(
                        data: try makeBackupData())
                    isExportingBackup = true
                } catch {
                    message = "导出失败：\(error.localizedDescription)"
                }
            },
            importBackup: { isImportingBackup = true },
            shareBackup: {
                do {
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent(Self.backupFilename)
                    try makeBackupData().write(to: url, options: [.atomic])
                    shareItem = LCHostShareItem(url: url)
                } catch {
                    message = "分享失败：\(error.localizedDescription)"
                }
            },
            showMessage: { message = $0 })
    }

    private static var backupFilename: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return "缝合怪插件备份-\(formatter.string(from: Date())).json"
    }

    private func makeBackupData() throws -> Data {
        try LCHostPluginBackupService.encode(
            LCHostPluginBackupService.makeBackup(
                loader: loader, registry: registry, store: store))
    }

    private func handleBackupImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let backup = try LCHostPluginBackupService.decode(
                    try Data(contentsOf: url))
                LCHostPluginBackupService.restore(
                    backup, loader: loader, registry: registry,
                    store: store) { summary in
                    message = summary.displayText
                }
            } catch {
                message = error.localizedDescription
            }
        case .failure(let error):
            let nsError = error as NSError
            if nsError.domain != NSCocoaErrorDomain
                || nsError.code != NSUserCancelledError {
                message = error.localizedDescription
            }
        }
    }
}

struct LCHostJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct LCHostShareItem: Identifiable {
    var url: URL
    var id: String { url.path }
}

struct LCHostActivityView: UIViewControllerRepresentable {
    var activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems,
                                 applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController,
                                context: Context) {}
}

// MARK: - Settings sections

/// 备份与恢复 / 存储与缓存 / 外观主题 / 桌面图标 / 底部导航 sections,
/// for embedding in a List (plugin manager 已安装 tab, or the
/// standalone settings view below).
struct LCHostPluginSettingsSections: View {
    @ObservedObject private var loader: LCHostPluginLoader
    private let actions: LCHostPluginBackupActions

    @AppStorage(LCHostSettingsKeys.themeMode)
    private var themeModeRaw = LCHostThemeMode.system.rawValue
    @AppStorage(LCHostSettingsKeys.accentColor)
    private var accentColorRaw = LCHostAccentColor.blue.rawValue
    @AppStorage(LCHostSettingsKeys.showTabLabels)
    private var showTabLabels = true
    @AppStorage(LCHostSettingsKeys.tabBarStyle)
    private var tabBarStyleRaw = LCHostTabBarStyle.standard.rawValue
    @AppStorage(LCHostSettingsKeys.defaultTabID)
    private var defaultTabRaw = LCHostDefaultTab.container.rawValue
    @AppStorage(LCHostSettingsKeys.rememberLastTab)
    private var rememberLastTab = false

    @State private var storageInfo: LCHostPluginStorageInfo?
    @State private var isMeasuringStorage = false
    @State private var isConfirmingClearCache = false
    /// Bumped after an icon switch so the row re-reads
    /// UIApplication.alternateIconName.
    @State private var iconRefreshTick = 0

    init(loader: LCHostPluginLoader = .shared,
         actions: LCHostPluginBackupActions) {
        _loader = ObservedObject(wrappedValue: loader)
        self.actions = actions
    }

    var body: some View {
        backupSection
        storageSection
        appearanceSection
        iconSection
        tabBarSection
    }

    // MARK: 备份与恢复

    private var backupSection: some View {
        Section(header: Text("备份与恢复"),
                footer: Text("备份包含插件清单与启停状态、插件源和宿主设置，不包含插件本体，也不包含任何证书或密码。恢复不会自动下载缺失的插件，也不会直接运行插件代码。")) {
            Button {
                actions.exportBackup()
            } label: {
                Label("导出备份", systemImage: "square.and.arrow.up")
            }
            Button {
                actions.shareBackup()
            } label: {
                Label("分享备份", systemImage: "square.and.arrow.up.on.square")
            }
            Button {
                actions.importBackup()
            } label: {
                Label("导入恢复", systemImage: "square.and.arrow.down")
            }
        }
    }

    // MARK: 存储与缓存

    private var storageSection: some View {
        Section(header: Text("存储与缓存"),
                footer: Text("缓存是插件源 index 与商店下载暂存，清除不影响已安装插件和启停状态；离线时插件源列表需要重新联网获取。")) {
            if let info = storageInfo {
                storageRow("插件存储（Documents/Plugins）",
                           bytes: info.documentsPluginsBytes)
                if info.embeddedPluginsBytes > 0 {
                    storageRow("内嵌插件（随 App，不可清理）",
                               bytes: info.embeddedPluginsBytes)
                }
                storageRow("插件缓存", bytes: info.cacheBytes)
                ForEach(info.perPlugin) { usage in
                    HStack {
                        Text(usage.name)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(LCHostPluginStorage.formatted(usage.bytes))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } else {
                HStack {
                    Text("插件存储").foregroundColor(.secondary)
                    Spacer()
                    if isMeasuringStorage {
                        ProgressView()
                    } else {
                        Text("未统计").foregroundColor(.secondary)
                    }
                }
            }
            Button {
                measureStorage()
            } label: {
                Label("重新统计", systemImage: "arrow.clockwise")
            }
            .disabled(isMeasuringStorage)
            Button(role: .destructive) {
                isConfirmingClearCache = true
            } label: {
                Label("清除缓存", systemImage: "trash")
            }
            .disabled((storageInfo?.cacheBytes ?? 0) == 0)
            .confirmationDialog("清除插件缓存？",
                                isPresented: $isConfirmingClearCache,
                                titleVisibility: .visible) {
                Button("清除缓存", role: .destructive) { clearCache() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将删除插件源 index 缓存与商店下载暂存，不影响已安装插件。")
            }
        }
        .onAppear {
            if storageInfo == nil { measureStorage() }
        }
    }

    private func storageRow(_ title: String, bytes: Int64) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(LCHostPluginStorage.formatted(bytes))
                .foregroundColor(.secondary)
        }
    }

    private func measureStorage() {
        guard !isMeasuringStorage else { return }
        isMeasuringStorage = true
        loader.scan() // fresh records before measuring, on main
        let loader = self.loader
        DispatchQueue.global(qos: .utility).async {
            let info = LCHostPluginStorage.measure(loader: loader)
            DispatchQueue.main.async {
                storageInfo = info
                isMeasuringStorage = false
            }
        }
    }

    private func clearCache() {
        do {
            let freed = try LCHostPluginStorage.clearCache()
            actions.showMessage(
                "缓存已清除，释放 \(LCHostPluginStorage.formatted(freed))。")
            measureStorage()
        } catch {
            actions.showMessage("清除缓存失败：\(error.localizedDescription)")
        }
    }

    // MARK: 外观主题

    private var appearanceSection: some View {
        Section(header: Text("外观主题"),
                footer: Text("主题与强调色保存在宿主设置中，由宿主根视图读取后应用；若当前构建尚未接线，改动会在接线后的版本生效。")) {
            Picker(selection: $themeModeRaw) {
                ForEach(LCHostThemeMode.allCases) { mode in
                    Text(mode.displayName).tag(mode.rawValue)
                }
            } label: {
                Label("主题模式", systemImage: "circle.lefthalf.fill")
            }
            Picker(selection: $accentColorRaw) {
                ForEach(LCHostAccentColor.allCases) { accent in
                    HStack {
                        Circle()
                            .fill(accent.color)
                            .frame(width: 12, height: 12)
                        Text(accent.displayName)
                    }
                    .tag(accent.rawValue)
                }
            } label: {
                Label("强调色", systemImage: "paintpalette")
            }
        }
    }

    // MARK: 桌面图标

    private var iconSection: some View {
        Section(header: Text("桌面图标"),
                footer: Text(iconFooterText)) {
            if LCHostAlternateIcon.isSupported,
               !LCHostAlternateIcon.declaredNames.isEmpty {
                Picker(selection: iconSelection) {
                    Text("默认图标").tag("")
                    ForEach(LCHostAlternateIcon.declaredNames, id: \.self) { name in
                        Text(name).tag(name)
                    }
                } label: {
                    Label("桌面图标", systemImage: "app.badge")
                }
            } else {
                HStack {
                    Label("桌面图标", systemImage: "app.badge")
                    Spacer()
                    Text("不可用").foregroundColor(.secondary)
                }
            }
        }
    }

    private var iconFooterText: String {
        _ = iconRefreshTick // re-read current icon after a switch
        if !LCHostAlternateIcon.isSupported {
            return "当前构建不支持更换桌面图标（UIApplication.supportsAlternateIcons 为 false）。"
        }
        if LCHostAlternateIcon.declaredNames.isEmpty {
            return "当前构建未在 Info.plist 的 CFBundleAlternateIcons 中声明备选图标，iOS 不允许切换到未声明的图标；声明后这里会自动列出。"
        }
        let current = LCHostAlternateIcon.currentName ?? "默认图标"
        return "当前：\(current)。切换时 iOS 会弹出系统确认提示，这是系统行为，无法关闭。"
    }

    private var iconSelection: Binding<String> {
        Binding(
            get: { LCHostAlternateIcon.currentName ?? "" },
            set: { selected in
                let name = selected.isEmpty ? nil : selected
                guard name != LCHostAlternateIcon.currentName else { return }
                LCHostAlternateIcon.setIcon(named: name) { error in
                    iconRefreshTick += 1
                    if let error = error {
                        actions.showMessage(
                            "更换图标失败：\(error.localizedDescription)")
                    }
                }
            })
    }

    // MARK: 底部导航

    private var tabBarSection: some View {
        Section(header: Text("底部导航"),
                footer: Text("底部导航设置保存在宿主设置中，由宿主标签栏读取后应用（显示文字、样式、默认/上次标签）；若当前构建尚未接线，改动会在接线后的版本生效。")) {
            Toggle(isOn: $showTabLabels) {
                Label("显示标签文字", systemImage: "textformat")
            }
            Picker(selection: $tabBarStyleRaw) {
                ForEach(LCHostTabBarStyle.allCases) { style in
                    Text(style.displayName).tag(style.rawValue)
                }
            } label: {
                Label("标签栏样式", systemImage: "rectangle.split.3x1")
            }
            Toggle(isOn: $rememberLastTab) {
                Label("记住上次打开的标签", systemImage: "clock.arrow.circlepath")
            }
            Picker(selection: $defaultTabRaw) {
                ForEach(LCHostDefaultTab.allCases) { tab in
                    Text(tab.displayName).tag(tab.rawValue)
                }
            } label: {
                Label("默认启动标签", systemImage: "play.rectangle")
            }
            .disabled(rememberLastTab)
        }
    }
}

// MARK: - Standalone settings view

/// The same sections as a standalone page, for pushing from
/// LC 设置 if the host wants them outside the plugin manager.
/// Does not create its own NavigationView.
public struct LCHostPluginSettingsView: View {
    private let loader: LCHostPluginLoader
    private let registry: LCHostModuleRegistry
    private let store: LCHostPluginStore

    public init(loader: LCHostPluginLoader = .shared,
                registry: LCHostModuleRegistry = .shared,
                store: LCHostPluginStore = .shared) {
        self.loader = loader
        self.registry = registry
        self.store = store
    }

    public var body: some View {
        LCHostPluginBackupHost(loader: loader, registry: registry,
                               store: store) { actions in
            List {
                LCHostPluginSettingsSections(loader: loader, actions: actions)
            }
            .navigationTitle("插件设置")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
