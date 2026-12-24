//
//  HostPluginManagerView.swift
//  LiveContainerSwiftUI
//
//  Plugin page for 缝合怪 V20 host plugins, Gnoix-style: 已安装 /
//  商店 tabs, an 已启用 count + API version header, local import
//  (.lcplugin / .framework / .zip), 前往商店， and — under 已安装 —
//  the host settings sections （备份与恢复 / 存储与缓存 / 外观主题 /
//  桌面图标 / 底部导航， see HostPluginSettingsView.swift). The 商店
//  tab is HostPluginStoreView.swift （插件源 index.json + SHA256
//  verified installs).
//
//  iOS 15 safe: NavigationView-era APIs only, no NavigationStack.
//  The view does not create its own NavigationView; push it from
//  LC 设置 or wrap it when presenting standalone.
//

import SwiftUI
import UniformTypeIdentifiers

public struct LCHostPluginManagerView: View {
    @ObservedObject private var loader: LCHostPluginLoader
    @ObservedObject private var registry: LCHostModuleRegistry
    @ObservedObject private var store: LCHostPluginStore

    @State private var selectedTab: Tab = .installed
    @State private var isImportingPlugin = false
    @State private var alert: ManagerAlert?

    private enum Tab: String, CaseIterable, Identifiable {
        case installed
        case store

        var id: String { rawValue }
        var title: String {
            switch self {
            case .installed: return "已安装"
            case .store: return "商店"
            }
        }
    }

    private enum ManagerAlert: Identifiable {
        case confirmEnable(LCHostPluginRecord)
        case message(String)

        var id: String {
            switch self {
            case .confirmEnable(let record): return "enable-" + record.id
            case .message(let text): return "message-" + text
            }
        }
    }

    public init(loader: LCHostPluginLoader = .shared,
                registry: LCHostModuleRegistry = .shared,
                store: LCHostPluginStore = .shared) {
        _loader = ObservedObject(wrappedValue: loader)
        _registry = ObservedObject(wrappedValue: registry)
        _store = ObservedObject(wrappedValue: store)
    }

    /// Plugins actually on: enabled and loadable (ready/loaded).
    /// Disabled, incompatible, failed and duplicate records do not
    /// count, whatever their toggle position says.
    private var enabledPluginCount: Int {
        loader.records.filter { $0.state == .ready || $0.state == .loaded }.count
    }

    private var installedPluginCount: Int {
        loader.records.filter {
            if case .duplicate = $0.state { return false }
            return true
        }.count
    }

    public var body: some View {
        LCHostPluginBackupHost(loader: loader, registry: registry,
                               store: store) { actions in
            VStack(spacing: 0) {
                header
                switch selectedTab {
                case .installed:
                    installedList(actions: actions)
                case .store:
                    LCHostPluginStoreView(store: store, loader: loader)
                }
            }
        }
        .navigationTitle("宿主插件")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // One ToolbarItem with conditional buttons inside:
            // conditional ToolbarContent itself is not iOS 15-safe.
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 16) {
                    if selectedTab == .installed {
                        Button {
                            isImportingPlugin = true
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .accessibilityLabel("导入本地插件")
                    }
                    Button {
                        if selectedTab == .installed {
                            loader.scan()
                        } else {
                            store.refresh()
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel(selectedTab == .installed ? "重新扫描" : "刷新插件源")
                    .disabled(selectedTab == .store && store.isRefreshing)
                }
            }
        }
        .onAppear { loader.scan() }
        .fileImporter(isPresented: $isImportingPlugin,
                      allowedContentTypes: Self.importableTypes,
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .alert(item: $alert) { alert in
            switch alert {
            case .confirmEnable(let record):
                return Alert(
                    title: Text("启用插件「\(record.manifest.name)」？"),
                    message: Text("插件代码将立即在缝合怪进程内运行，与宿主同权限、无沙盒隔离。它可以访问宿主的文件、钥匙串与网络。只启用你完全信任来源的插件。"),
                    primaryButton: .destructive(Text("启用并加载")) {
                        loader.setEnabled(true, for: record)
                    },
                    secondaryButton: .cancel(Text("取消")))
            case .message(let text):
                return Alert(title: Text("宿主插件"),
                             message: Text(text),
                             dismissButton: .default(Text("好")))
            }
        }
    }

    // MARK: - Header （已安装/商店 + 已启用计数 + API 版本）

    private var header: some View {
        VStack(spacing: 8) {
            Picker("插件", selection: $selectedTab) {
                ForEach(Tab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            HStack(spacing: 8) {
                Label("已启用 \(enabledPluginCount)/\(installedPluginCount) 个插件",
                      systemImage: "puzzlepiece.extension")
                Spacer()
                Text("API v\(LCHostPluginAPI.currentVersion)")
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.15))
                    .cornerRadius(6)
            }
            .font(.subheadline)
            .foregroundColor(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    // MARK: - 已安装

    private func installedList(actions: LCHostPluginBackupActions) -> some View {
        List {
            warningSection
            actionsSection
            builtInSection
            pluginSection
            LCHostPluginSettingsSections(loader: loader, actions: actions)
            aboutSection
        }
    }

    private var actionsSection: some View {
        Section {
            Button {
                isImportingPlugin = true
            } label: {
                Label("导入本地插件", systemImage: "square.and.arrow.down")
            }
            Button {
                selectedTab = .store
            } label: {
                HStack {
                    Label("前往商店", systemImage: "bag")
                    Spacer()
                    if !store.sources.isEmpty {
                        Text("\(store.sources.count) 个插件源")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private static var importableTypes: [UTType] {
        var types: [UTType] = [.folder, .zip]
        if let lcplugin = UTType(filenameExtension: "lcplugin") { types.append(lcplugin) }
        if let framework = UTType(filenameExtension: "framework") { types.append(framework) }
        return types
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let record = try loader.importPlugin(from: url)
                // Imported plugins start disabled on purpose; say so.
                alert = .message(
                    "「\(record.manifest.name)」已导入到 Documents/Plugins，默认禁用。确认来源可信后，再打开它的开关启用。")
            } catch {
                alert = .message(error.localizedDescription)
            }
        case .failure(let error):
            // User cancelling the picker also lands here on some
            // iOS versions; only surface real failures.
            let nsError = error as NSError
            if nsError.domain != NSCocoaErrorDomain || nsError.code != NSUserCancelledError {
                alert = .message(error.localizedDescription)
            }
        }
    }

    // MARK: - Sections

    private var warningSection: some View {
        Section {
            Label {
                Text("宿主插件与缝合怪运行在同一进程、同一权限，没有沙盒隔离：能读写宿主文件与钥匙串、能联网。capabilities 声明只是说明，不构成限制。只安装你完全信任的插件。")
                    .font(.footnote)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
            }
            Label {
                Text("发行 / p12 共享证书签名的缝合怪无法直接加载放进 Documents 的插件（库校验）。这类插件必须内嵌进 App 的 Frameworks，并用同一证书把整个 App 重新签名后才能加载；导入后加载失败多半是这个原因。")
                    .font(.footnote)
            } icon: {
                Image(systemName: "checkmark.seal")
                    .foregroundColor(.secondary)
            }
        }
    }

    private var builtInSection: some View {
        Section(header: Text("内置模块")) {
            if registry.builtInModules.isEmpty {
                Text("暂无内置模块").foregroundColor(.secondary)
            }
            ForEach(registry.builtInModules) { module in
                moduleRow(module)
            }
        }
    }

    private var pluginSection: some View {
        Section(header: Text("已安装的插件"),
                footer: Text("禁用立即隐藏插件的标签/设置页，并阻止下次启动加载；已加载的代码要重启缝合怪后才彻底停用。")) {
            if loader.records.isEmpty {
                Text("未发现插件。导入 .lcplugin / .framework / .zip（含 manifest.json），去商店安装，或把插件内嵌进 App 的 Frameworks 后重签。")
                    .foregroundColor(.secondary)
            }
            ForEach(loader.records) { record in
                pluginRow(record)
            }
            .onDelete(perform: deletePlugins)
        }
    }

    private var aboutSection: some View {
        Section(header: Text("关于")) {
            HStack {
                Text("宿主插件 API")
                Spacer()
                Text("v\(LCHostPluginAPI.currentVersion)")
                    .foregroundColor(.secondary)
            }
            HStack {
                Text("扫描位置")
                Spacer()
                Text("Frameworks + Documents/Plugins")
                    .foregroundColor(.secondary)
            }
            HStack {
                Text("插件源")
                Spacer()
                Text(store.sources.isEmpty ? "未添加" : "\(store.sources.count) 个")
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Rows

    @ViewBuilder
    private func moduleRow(_ module: LCHostModuleDescriptor) -> some View {
        let label = HStack(spacing: 12) {
            Image(systemName: module.systemImage)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(module.title)
                if let subtitle = module.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Text(module.id)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer()
        }
        // Toggle sits outside the NavigationLink label so tapping
        // it switches the module instead of navigating.
        HStack(spacing: 12) {
            if let settings = module.settingsView() {
                NavigationLink(destination: settings.navigationTitle(module.title)) {
                    label
                }
            } else {
                label
            }
            Toggle("", isOn: Binding(
                get: { registry.isEnabled(module) },
                set: { registry.setEnabled($0, moduleID: module.id) }))
                .labelsHidden()
        }
    }

    private func pluginRow(_ record: LCHostPluginRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: record.manifest.iconSystemName ?? "puzzlepiece.extension")
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.manifest.name)
                    Text("\(record.manifest.id) · v\(record.manifest.version) · API v\(record.manifest.apiVersion)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(record.location.displayName)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { record.isEnabled },
                    set: { wantsEnabled in
                        if wantsEnabled {
                            // Confirm before running third-party code.
                            alert = .confirmEnable(record)
                        } else {
                            loader.setEnabled(false, for: record)
                        }
                    }))
                    .labelsHidden()
                    .disabled(!isToggleable(record))
            }
            Text(record.state.displayText)
                .font(.caption)
                .foregroundColor(stateColor(record.state))
            if let description = record.manifest.description, !description.isEmpty {
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            let modules = registry.modules(fromPlugin: record.pluginID)
            if !modules.isEmpty {
                Text("模块：" + modules.map { $0.title }.joined(separator: "、"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if !record.manifest.capabilities.isEmpty {
                Text("声明能力：" + record.manifest.capabilities.joined(separator: "、") + "（仅声明，不构成沙盒限制）")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func isToggleable(_ record: LCHostPluginRecord) -> Bool {
        // Failed/incompatible stay toggleable so the user can
        // persist-disable them instead of retrying every launch.
        if case .duplicate = record.state { return false }
        return true
    }

    private func stateColor(_ state: LCHostPluginState) -> Color {
        switch state {
        case .loaded: return .green
        case .ready: return .secondary
        case .disabled: return .secondary
        case .incompatible, .failed: return .red
        case .duplicate: return .orange
        }
    }

    private func deletePlugins(at offsets: IndexSet) {
        for index in offsets {
            let record = loader.records[index]
            do {
                try loader.deletePlugin(record)
            } catch {
                alert = .message(error.localizedDescription)
            }
        }
    }
}
