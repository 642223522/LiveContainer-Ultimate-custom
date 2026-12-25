//
//  LCStoreViews.swift
//  LiveContainer V21 — 商店列表 / 详情页 / 源管理 / 热门推荐
//
//  合并方式（详见 INTEGRATION.md）：
//  把现有 .sources tab 的内容换成 LCStoreRootView(installer: ...)，
//  installer 传容器现有的 IPA 安装入口。没传 installer 时点「安装到容器」
//  会明确报错，不会假装装上了。
//
//  兼容性：只用 iOS 15 可用 API（NavigationView / searchable /
//  confirmationDialog / AsyncImage），跟上游 iOS 15+ 基线一致。
//

import SwiftUI
import UIKit

/// 容器现有安装入口的适配签名：给本地 IPA 文件 + app/版本元数据，
/// 内部走现有解包/签名/入容器流程。抛错会原样显示给用户。
typealias LCStoreInstaller = (URL, LCStoreApp, LCStoreVersion) async throws -> Void

// MARK: - 根视图（商店 tab）

struct LCStoreRootView: View {
    @StateObject private var viewModel = LCStoreViewModel()
    @EnvironmentObject private var sharedModel: SharedModel
    private let installer: LCStoreInstaller?

    @State private var searchText = ""
    @State private var showingManage = false
    @State private var didInitialRefresh = false

    init(installer: LCStoreInstaller? = nil) {
        self.installer = installer
    }

    var body: some View {
        NavigationView {
            Group {
                if viewModel.records.isEmpty {
                    emptyState
                } else {
                    storeList
                }
            }
            .navigationTitle(LCStoreL10n("lc.store.title", "商店"))
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showingManage = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(LCStoreL10n("lc.store.manage", "管理源"))
                }
            }
            .searchable(text: $searchText,
                        prompt: LCStoreL10n("lc.store.search", "搜索应用"))
            .onChange(of: sharedModel.deepLink) { link in
                guard sharedModel.selectedTab == .sources, let link else { return }
                sharedModel.deepLink = nil
                Task { await viewModel.handleDeepLink(link) }
            }
            .sheet(isPresented: $showingManage) {
                LCStoreManageView(viewModel: viewModel)
            }
            .alert(LCStoreL10n("lc.store.error.title", "出错了"),
                   isPresented: Binding(
                       get: { viewModel.lastError != nil },
                       set: { if !$0 { viewModel.lastError = nil } })) {
                Button(LCStoreL10n("lc.store.ok", "好"), role: .cancel) {}
            } message: {
                Text(viewModel.lastError ?? "")
            }
            .task {
                guard !didInitialRefresh else { return }
                didInitialRefresh = true
                await viewModel.refreshAllEnabled()
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: 空状态：推荐 + 手动添加，不预订阅任何源

    private var emptyState: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(LCStoreL10n("lc.store.empty.title", "还没有添加任何源"))
                        .font(.headline)
                    Text(LCStoreL10n("lc.store.empty.body",
                                     "添加 AltStore 源或 GitHub 仓库后，这里会显示可安装的应用。推荐源不会自动订阅，点「添加」才会加入。"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Button(LCStoreL10n("lc.store.empty.add", "手动添加源")) {
                        showingManage = true
                    }
                }
                .padding(.vertical, 4)
            }
            recommendedSection
        }
    }

    private var recommendedSection: some View {
        Section(header: Text(LCStoreL10n("lc.store.recommended", "热门推荐"))) {
            ForEach(LCStoreRecommended.all) { item in
                LCStoreRecommendedRow(item: item, viewModel: viewModel)
            }
        }
    }

    // MARK: 商店列表

    private var storeList: some View {
        List {
            ForEach(viewModel.enabledCatalogs) { catalog in
                Section(header: sectionHeader(catalog)) {
                    if let error = catalog.errorMessage, catalog.apps.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(error)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Button(LCStoreL10n("lc.store.retry", "重试")) {
                                Task { await viewModel.refresh(catalog.record) }
                            }
                        }
                    }
                    ForEach(filteredApps(catalog)) { app in
                        NavigationLink {
                            LCStoreAppDetailView(app: app, installer: installer)
                        } label: {
                            LCStoreAppRow(app: app)
                        }
                    }
                }
            }
            // 有源时推荐收进管理页，商店列表保持干净；这里不再重复展示
        }
        .refreshable {
            await viewModel.refreshAllEnabled()
        }
    }

    private func sectionHeader(_ catalog: LCStoreCatalog) -> some View {
        HStack(spacing: 6) {
            Text(catalog.record.remark.isEmpty ? catalog.name : catalog.record.remark)
            if !catalog.record.remark.isEmpty {
                Text(catalog.name)
                    .foregroundColor(.secondary)
            }
            if viewModel.refreshingIDs.contains(catalog.record.id) {
                ProgressView()
                    .scaleEffect(0.7)
            }
            Spacer()
            Text(catalog.record.kind.displayName)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private func filteredApps(_ catalog: LCStoreCatalog) -> [LCStoreApp] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return catalog.apps }
        return catalog.apps.filter {
            $0.name.lowercased().contains(query)
                || ($0.bundleIdentifier ?? "").lowercased().contains(query)
                || ($0.developerName ?? "").lowercased().contains(query)
                || ($0.subtitle ?? "").lowercased().contains(query)
        }
    }
}

// MARK: - 推荐行

struct LCStoreRecommendedRow: View {
    let item: LCStoreRecommendedSource
    @ObservedObject var viewModel: LCStoreViewModel
    @State private var adding = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                Text(item.detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(item.locator)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if viewModel.isAdded(item) {
                Text(LCStoreL10n("lc.store.recommended.added", "已添加"))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else if adding {
                ProgressView()
            } else {
                Button(LCStoreL10n("lc.store.recommended.add", "添加")) {
                    adding = true
                    Task {
                        await viewModel.addRecommended(item)
                        adding = false
                    }
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

// MARK: - app 行

struct LCStoreAppRow: View {
    let app: LCStoreApp

    var body: some View {
        HStack(spacing: 12) {
            LCStoreIconView(url: app.iconURL, size: 52)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .lineLimit(1)
                    if app.isBeta {
                        Text("BETA")
                            .font(.caption2).bold()
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.2))
                            .cornerRadius(4)
                    }
                }
                Text(app.subtitle ?? app.developerName ?? app.bundleIdentifier ?? "")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if let v = app.latestVersion {
                    Text(versionLine(v))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func versionLine(_ v: LCStoreVersion) -> String {
        var parts = ["v\(v.version)"]
        if let size = v.size {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }
}

struct LCStoreIconView: View {
    let url: URL?
    var size: CGFloat = 52

    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image.resizable().scaledToFill()
            default:
                ZStack {
                    Color.secondary.opacity(0.15)
                    Image(systemName: "app.dashed")
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .cornerRadius(size * 0.22)
        .clipped()
    }
}

// MARK: - 详情页

struct LCStoreAppDetailView: View {
    let app: LCStoreApp
    let installer: LCStoreInstaller?

    @StateObject private var downloader = LCStoreDownloader()
    @State private var selectedVersion: LCStoreVersion?
    @State private var showingDownloadOptions = false
    @State private var working = false
    @State private var errorMessage: String?
    @State private var savedFileURL: URL?
    @State private var showingShareSheet = false

    private var version: LCStoreVersion? {
        selectedVersion ?? app.latestVersion
    }

    var body: some View {
        List {
            headerSection
            if !app.screenshotURLs.isEmpty {
                screenshotsSection
            }
            if let desc = app.localizedDescription, !desc.isEmpty {
                Section(header: Text(LCStoreL10n("lc.store.detail.about", "简介"))) {
                    Text(desc).font(.subheadline)
                }
            }
            versionsSection
            if let notes = version?.localizedDescription, !notes.isEmpty {
                Section(header: Text(LCStoreL10n("lc.store.detail.notes", "更新说明"))) {
                    Text(notes).font(.subheadline)
                }
            }
            metaSection
        }
        .navigationTitle(app.name)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            downloadBar
        }
        .confirmationDialog(
            LCStoreL10n("lc.store.detail.downloadTitle", "下载选项"),
            isPresented: $showingDownloadOptions,
            titleVisibility: .visible
        ) {
            Button(LCStoreDownloadAction.installToContainer.displayName) {
                Task { await perform(.installToContainer) }
            }
            Button(LCStoreDownloadAction.saveLocally.displayName) {
                Task { await perform(.saveLocally) }
            }
            // p12 占位：位置留好，本批禁用。后续批次把 disabled 去掉并接签名流程。
            Button(LCStoreDownloadAction.signWithP12.displayName) {}
                .disabled(!LCStoreDownloadAction.signWithP12.isAvailableInThisBatch)
            Button(LCStoreL10n("lc.store.cancel", "取消"), role: .cancel) {}
        }
        .alert(LCStoreL10n("lc.store.error.title", "出错了"),
               isPresented: Binding(
                   get: { errorMessage != nil },
                   set: { if !$0 { errorMessage = nil } })) {
            Button(LCStoreL10n("lc.store.ok", "好"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .sheet(isPresented: $showingShareSheet) {
            if let savedFileURL {
                LCStoreShareSheet(items: [savedFileURL])
            }
        }
    }

    private var headerSection: some View {
        Section {
            HStack(spacing: 14) {
                LCStoreIconView(url: app.iconURL, size: 72)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name).font(.title3).bold()
                    if let developer = app.developerName {
                        Text(developer)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    Text(app.sourceName)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var screenshotsSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(app.screenshotURLs, id: \.absoluteString) { url in
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let image):
                                image.resizable().scaledToFill()
                            default:
                                Color.secondary.opacity(0.15)
                            }
                        }
                        .frame(width: 140, height: 280)
                        .cornerRadius(12)
                        .clipped()
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var versionsSection: some View {
        Section(header: Text(LCStoreL10n("lc.store.detail.versions", "版本"))) {
            ForEach(app.versions) { v in
                Button {
                    selectedVersion = v
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("v\(v.version)" + (v.buildVersion.map { " (\($0))" } ?? ""))
                                .foregroundColor(.primary)
                            Text(versionSubtitle(v))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if v.id == version?.id {
                            Image(systemName: "checkmark")
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }
        }
    }

    private func versionSubtitle(_ v: LCStoreVersion) -> String {
        var parts: [String] = []
        if let date = v.date {
            parts.append(DateFormatter.localizedString(
                from: date, dateStyle: .medium, timeStyle: .none))
        }
        if let size = v.size {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        if v.sha256 != nil {
            parts.append("SHA-256 ✓")
        }
        return parts.joined(separator: " · ")
    }

    private var metaSection: some View {
        Section(header: Text(LCStoreL10n("lc.store.detail.info", "信息"))) {
            if let bundle = app.bundleIdentifier {
                metaRow(LCStoreL10n("lc.store.detail.bundleID", "Bundle ID"), bundle)
            }
            if let category = app.category {
                metaRow(LCStoreL10n("lc.store.detail.category", "类别"), category)
            }
            if let minOS = version?.minOSVersion {
                metaRow(LCStoreL10n("lc.store.detail.minOS", "最低系统"), "iOS \(minOS)")
            }
            metaRow(LCStoreL10n("lc.store.detail.source", "来源"), app.sourceName)
            if let v = version {
                metaRow(LCStoreL10n("lc.store.detail.file", "文件"), v.fileName)
            }
        }
    }

    private func metaRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundColor(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private var downloadBar: some View {
        VStack(spacing: 8) {
            if downloader.isDownloading {
                ProgressView(value: downloader.progress)
                HStack {
                    Text(LCStoreL10n("lc.store.detail.downloading", "下载中…")
                         + " \(Int(downloader.progress * 100))%")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button(LCStoreL10n("lc.store.cancel", "取消")) {
                        downloader.cancel()
                    }
                    .font(.caption)
                }
            } else {
                Button {
                    showingDownloadOptions = true
                } label: {
                    Text(working
                         ? LCStoreL10n("lc.store.detail.working", "处理中…")
                         : LCStoreL10n("lc.store.detail.get", "获取"))
                        .bold()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(working || version == nil)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    // MARK: 下载动作分发

    private func perform(_ action: LCStoreDownloadAction) async {
        guard let version else { return }
        guard action.isAvailableInThisBatch else {
            errorMessage = LCStoreError.p12NotInThisBatch.errorDescription
            return
        }
        working = true
        defer { working = false }
        do {
            let fileURL = try await downloader.download(
                from: version.downloadURL, fileName: version.fileName)
            // 有校验值就必须验，验不过不安装、也不存
            try LCStoreViewModel.verifyChecksum(
                fileURL: fileURL, expectedSHA256: version.sha256)

            switch action {
            case .installToContainer:
                guard let installer else { throw LCStoreError.installerNotWired }
                try await installer(fileURL, app, version)
            case .saveLocally:
                savedFileURL = try saveToLocalDownloads(fileURL, fileName: version.fileName)
                showingShareSheet = true
            case .signWithP12:
                throw LCStoreError.p12NotInThisBatch // 上面已拦截，这里兜底
            }
        } catch {
            if (error as NSError).code != NSURLErrorCancelled {
                errorMessage = error.localizedDescription
            }
        }
        downloader.reset()
    }

    /// 存到沙盒 Documents/LCStoreDownloads，再弹分享面板让用户存到「文件」/隔空投送。
    /// 注意：沙盒 Documents 默认不在「文件」App 里可见（除非开 UIFileSharingEnabled），
    /// 所以分享面板才是真正的「保存到本地」出口，这一步不能省。
    private func saveToLocalDownloads(_ fileURL: URL, fileName: String) throws -> URL {
        let dir = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LCStoreDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: fileURL, to: dest)
        return dest
    }
}

// MARK: - 源管理

struct LCStoreManageView: View {
    @ObservedObject var viewModel: LCStoreViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var newKind: LCStoreSourceKind = .altStore
    @State private var newLocator = ""
    @State private var newRemark = ""
    @State private var newIncludePrereleases = false
    @State private var adding = false
    @State private var addError: String?
    @State private var editingRecord: LCStoreSourceRecord?

    var body: some View {
        NavigationView {
            List {
                addSection
                if !viewModel.records.isEmpty {
                    sourcesSection
                }
                Section(header: Text(LCStoreL10n("lc.store.recommended", "热门推荐")),
                        footer: Text(LCStoreL10n("lc.store.recommended.footer",
                                                  "推荐源不会自动订阅，点「添加」才会加入。"))) {
                    ForEach(LCStoreRecommended.all) { item in
                        LCStoreRecommendedRow(item: item, viewModel: viewModel)
                    }
                }
            }
            .navigationTitle(LCStoreL10n("lc.store.manage", "管理源"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    EditButton()
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(LCStoreL10n("lc.store.done", "完成")) { dismiss() }
                }
            }
            .sheet(item: $editingRecord) { record in
                LCStoreEditSourceView(viewModel: viewModel, record: record)
            }
        }
        .navigationViewStyle(.stack)
    }

    private var addSection: some View {
        Section(header: Text(LCStoreL10n("lc.store.manage.add", "添加源"))) {
            Picker(LCStoreL10n("lc.store.manage.kind", "类型"), selection: $newKind) {
                ForEach(LCStoreSourceKind.allCases, id: \.self) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .pickerStyle(.segmented)

            TextField(newKind == .altStore
                      ? LCStoreL10n("lc.store.manage.altPlaceholder",
                                    "源地址，如 https://example.com/apps.json")
                      : LCStoreL10n("lc.store.manage.ghPlaceholder",
                                    "仓库，如 owner/repo 或 GitHub 链接"),
                      text: $newLocator)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .keyboardType(.URL)

            TextField(LCStoreL10n("lc.store.manage.remark", "备注（可选）"),
                      text: $newRemark)

            if newKind == .gitHub {
                Toggle(LCStoreL10n("lc.store.manage.prerelease", "包含预发布版本"),
                       isOn: $newIncludePrereleases)
            }

            if let addError {
                Text(addError)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Button {
                Task { await add() }
            } label: {
                if adding {
                    ProgressView()
                } else {
                    Text(LCStoreL10n("lc.store.manage.addButton", "添加"))
                }
            }
            .disabled(adding || newLocator.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var sourcesSection: some View {
        Section(header: Text(LCStoreL10n("lc.store.manage.sources", "已添加的源"))) {
            ForEach(viewModel.records) { record in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.displayTitle)
                            .lineLimit(1)
                        Text("\(record.kind.displayName) · \(record.locator)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        if let error = viewModel.catalogs[record.id]?.errorMessage,
                           viewModel.catalogs[record.id]?.apps.isEmpty == true {
                            Text(error)
                                .font(.caption2)
                                .foregroundColor(.red)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { record.isEnabled },
                        set: { newValue in
                            Task { await viewModel.setEnabled(newValue, for: record) }
                        }))
                        .labelsHidden()
                }
                .contentShape(Rectangle())
                .onTapGesture { editingRecord = record }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        viewModel.removeSource(record)
                    } label: {
                        Label(LCStoreL10n("lc.store.delete", "删除"),
                              systemImage: "trash")
                    }
                    Button {
                        Task { await viewModel.refresh(record) }
                    } label: {
                        Label(LCStoreL10n("lc.store.refresh", "刷新"),
                              systemImage: "arrow.clockwise")
                    }
                    .tint(.blue)
                }
            }
            .onMove { viewModel.moveSources(fromOffsets: $0, toOffset: $1) }
            .onDelete { offsets in
                offsets.map { viewModel.records[$0] }
                    .forEach { viewModel.removeSource($0) }
            }
        }
    }

    private func add() async {
        adding = true
        addError = nil
        defer { adding = false }
        do {
            try await viewModel.addSource(
                kind: newKind,
                rawLocator: newLocator,
                remark: newRemark,
                includePrereleases: newIncludePrereleases)
            newLocator = ""
            newRemark = ""
            newIncludePrereleases = false
            if let error = viewModel.lastError {
                addError = error
                viewModel.lastError = nil
            }
        } catch {
            addError = error.localizedDescription
        }
    }
}

// MARK: - 编辑单个源（备注 / 启停 / 预发布）

struct LCStoreEditSourceView: View {
    @ObservedObject var viewModel: LCStoreViewModel
    let record: LCStoreSourceRecord
    @Environment(\.dismiss) private var dismiss

    @State private var remark: String = ""
    @State private var includePrereleases: Bool = false

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text(LCStoreL10n("lc.store.edit.locator", "地址"))) {
                    Text(record.locator)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text(record.kind.displayName)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Section(header: Text(LCStoreL10n("lc.store.manage.remark", "备注（可选）"))) {
                    TextField(LCStoreL10n("lc.store.edit.remarkPlaceholder",
                                          "给这个源起个好认的名字"),
                              text: $remark)
                }
                if record.kind == .gitHub {
                    Section {
                        Toggle(LCStoreL10n("lc.store.manage.prerelease", "包含预发布版本"),
                               isOn: $includePrereleases)
                    }
                }
                Section {
                    Button(LCStoreL10n("lc.store.refresh", "刷新")) {
                        Task {
                            if let current = viewModel.records.first(where: { $0.id == record.id }) {
                                await viewModel.refresh(current)
                            }
                            dismiss()
                        }
                    }
                    Button(role: .destructive) {
                        viewModel.removeSource(record)
                        dismiss()
                    } label: {
                        Text(LCStoreL10n("lc.store.deleteSource", "删除这个源"))
                    }
                }
            }
            .navigationTitle(LCStoreL10n("lc.store.edit.title", "编辑源"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(LCStoreL10n("lc.store.done", "完成")) {
                        viewModel.setRemark(remark, for: record)
                        if record.kind == .gitHub,
                           includePrereleases != record.includePrereleases {
                            Task {
                                await viewModel.setIncludePrereleases(
                                    includePrereleases, for: record)
                            }
                        }
                        dismiss()
                    }
                }
            }
            .onAppear {
                remark = record.remark
                includePrereleases = record.includePrereleases
            }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - 分享面板（保存到「文件」等）

struct LCStoreShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
