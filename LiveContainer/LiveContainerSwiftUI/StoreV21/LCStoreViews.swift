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
import NaturalLanguage
#if canImport(Translation)
import Translation
#endif

/// 容器现有安装入口的适配签名：给本地 IPA 文件 + app/版本元数据，
/// 内部走现有解包/签名/入容器流程。抛错会原样显示给用户。
typealias LCStoreInstaller = (URL, LCStoreApp, LCStoreVersion) async throws -> Void

// MARK: - 根视图（商店 tab）

struct LCStoreRootView: View {
    @StateObject private var viewModel = LCStoreViewModel()
    @EnvironmentObject private var sharedModel: SharedModel
    private let installer: LCStoreInstaller?
    /// V43: 容器页 handleURL 转交的 livecontainer://source 深链；
    /// sheet 打开时（或打开期间变化时）交给 viewModel.handleDeepLink。
    private let deepLink: URL?

    @State private var searchText = ""
    @State private var expandedAppID: String?
    @State private var showingManage = false
    @State private var didInitialRefresh = false
    /// 已消费的深链，防 onAppear 重入/双通道重复添加同一源；
    /// deepLink 变回 nil（sheet 关闭清 pending）时重置。
    @State private var handledDeepLink: URL? = nil

    init(installer: LCStoreInstaller? = nil, deepLink: URL? = nil) {
        self.installer = installer
        self.deepLink = deepLink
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
            .onAppear {
                if let deepLink { consumeDeepLink(deepLink) }
            }
            .onChange(of: deepLink) { link in
                guard let link else {
                    handledDeepLink = nil
                    return
                }
                consumeDeepLink(link)
            }
            .onChange(of: sharedModel.deepLink) { link in
                // 源页是容器页的 sheet，没有 .sources tab；深链在
                // sheet 已打开时到达也直接处理，不再用 tab 守卫挡掉。
                // force：同一链接在 sheet 打开期间再点一次也重新处理，
                // 与参数通道的重复由 handledDeepLink 挡住。
                guard let link, link.host?.lowercased() == "source"
                        || link.host?.lowercased() == "sources" else { return }
                sharedModel.deepLink = nil
                consumeDeepLink(link, force: true)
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

    private func consumeDeepLink(_ url: URL, force: Bool = false) {
        guard force || handledDeepLink != url else { return }
        handledDeepLink = url
        Task { await viewModel.handleDeepLink(url) }
    }

    // MARK: 空状态：手动添加

    private var emptyState: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(LCStoreL10n("lc.store.empty.title", "还没有添加任何源"))
                        .font(.headline)
                    Text(LCStoreL10n("lc.store.empty.body",
                                     "在「解析源地址」里粘贴 AltStore / Feather / ESign / TrollStore / Sileo·Zebra 越狱源（含 Packages.gz 等压缩）地址，或在 GitHub 栏添加仓库，这里会显示可安装的应用。"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Button(LCStoreL10n("lc.store.empty.add", "手动添加源")) {
                        showingManage = true
                    }
                }
                .padding(.vertical, 4)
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
                        // V24: detail expands inline below the item
                        // (V19 style), not a pushed page.
                        Button {
                            withAnimation {
                                expandedAppID = expandedAppID == app.id ? nil : app.id
                            }
                        } label: {
                            HStack {
                                LCStoreAppRow(app: app)
                                Spacer()
                                Image(systemName: expandedAppID == app.id
                                      ? "chevron.up" : "chevron.down")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if expandedAppID == app.id {
                            LCStoreAppDetailView(app: app, installer: installer, embedded: true)
                        }
                    }
                }
            }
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
    @EnvironmentObject private var sharedModel: SharedModel
    /// V24: rendered inline under the store-list item.
    var embedded: Bool = false

    @StateObject private var downloader = LCStoreDownloader()
    @State private var selectedVersion: LCStoreVersion?
    @State private var expandedVersionID: String?
    // V72: source has only a download button; after download, prompt save/install/p12.
    @State private var pendingDownloaded: (fileURL: URL, asset: LCStoreAsset, version: LCStoreVersion)?
    @State private var showingDownloadedOptions = false
    @State private var working = false
    @State private var errorMessage: String?
    @State private var savedFileURL: URL?
    @State private var showingShareSheet = false
    // V35: 源里扩展附件覆盖确认（已下载文件暂存）
    @State private var pendingExtensionReplace: (fileURL: URL, name: String)?

    private var version: LCStoreVersion? {
        selectedVersion ?? app.latestVersion
    }

    var body: some View {
        Group {
            if embedded {
                VStack(alignment: .leading, spacing: 16) {
                    detailSections
                    downloadBar
                }
                .padding(.vertical, 4)
            } else {
                List {
                    detailSections
                }
                .navigationTitle(app.name)
                .navigationBarTitleDisplayMode(.inline)
                .safeAreaInset(edge: .bottom) {
                    downloadBar
                }
            }
        }
        .confirmationDialog(
            LCStoreL10n("lc.store.detail.downloadedTitle", "下载完成"),
            isPresented: $showingDownloadedOptions,
            titleVisibility: .visible
        ) {
            if let pending = pendingDownloaded {
                if pending.asset.isIPA || pending.asset.isMaybeExtension {
                    Button(pending.asset.isIPA
                           ? LCStoreDownloadAction.installToContainer.displayName
                           : "安装扩展") {
                        Task { await handleDownloaded(.installToContainer) }
                    }
                }
                Button(LCStoreDownloadAction.saveLocally.displayName) {
                    Task { await handleDownloaded(.saveLocally) }
                }
                if pending.asset.isIPA {
                    Button(LCStoreDownloadAction.signWithP12.displayName) {
                        Task { await handleDownloaded(.signWithP12) }
                    }
                }
            }
            Button(LCStoreL10n("lc.store.cancel", "取消"), role: .cancel) {
                if let pending = pendingDownloaded {
                    try? FileManager.default.removeItem(at: pending.fileURL)
                }
                pendingDownloaded = nil
            }
        } message: {
            Text(pendingDownloaded?.asset.name ?? "")
        }
        .alert(LCStoreL10n("lc.store.error.title", "出错了"),
               isPresented: Binding(
                   get: { errorMessage != nil },
                   set: { if !$0 { errorMessage = nil } })) {
            Button(LCStoreL10n("lc.store.ok", "好"), role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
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
                    installExtensionFile(pending.fileURL, replace: true)
                }
            }
            Button("取消", role: .cancel) { pendingExtensionReplace = nil }
        }
        .sheet(isPresented: $showingShareSheet) {
            if let savedFileURL {
                LCStoreShareSheet(items: [savedFileURL])
            }
        }
    }

    @ViewBuilder
    private var detailSections: some View {
        headerSection
        if !app.screenshotURLs.isEmpty {
            screenshotsSection
        }
        if let desc = app.localizedDescription, !desc.isEmpty {
            Section(header: Text(LCStoreL10n("lc.store.detail.about", "简介"))) {
                LCV24TranslatableText(text: desc)
            }
        }
        versionsSection
        metaSection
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
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        selectedVersion = v
                        withAnimation {
                            expandedVersionID = expandedVersionID == v.id ? nil : v.id
                        }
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
                            Image(systemName: expandedVersionID == v.id
                                  ? "chevron.up" : "chevron.down")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // V24: expanding a version shows its release
                    // notes (translatable) right here, then ALL
                    // attachments below them.
                    if expandedVersionID == v.id {
                        if let notes = v.localizedDescription, !notes.isEmpty {
                            LCV24TranslatableText(text: notes)
                        }
                        ForEach(assets(of: v)) { asset in
                            assetRow(asset, version: v)
                        }
                        if assets(of: v).isEmpty {
                            Text("这个版本没有附件。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func assets(of v: LCStoreVersion) -> [LCStoreAsset] {
        if !v.assets.isEmpty { return v.assets }
        // Non-GitHub sources: the version itself is the attachment.
        return [LCStoreAsset(name: v.fileName, downloadURL: v.downloadURL,
                             size: v.size, sha256: v.sha256)]
    }

    private func assetRow(_ asset: LCStoreAsset, version v: LCStoreVersion) -> some View {
        HStack(spacing: 8) {
            Image(systemName: asset.isIPA ? "app.badge"
                  : (asset.isExtension ? "puzzlepiece.extension" : "doc"))
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(asset.name)
                    .font(.subheadline)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if asset.isExtension {
                        Text("扩展")
                            .font(.caption2)
                            .foregroundColor(.accentColor)
                    }
                    if let size = asset.size {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
            Spacer()
            // V88: 正在下载的附件行就地显示进度条+百分比+大小，
            // 不用滚到详情底部才看得到。
            if downloader.isDownloading,
               downloader.currentFileName == asset.name {
                VStack(alignment: .trailing, spacing: 4) {
                    downloadProgressBar
                        .frame(width: 110)
                    HStack(spacing: 6) {
                        Text(downloadProgressText)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        Button(LCStoreL10n("lc.store.cancel", "取消")) {
                            downloader.cancel()
                        }
                        .font(.caption2)
                    }
                }
            } else {
                Button("下载") {
                    Task { await downloadOnly(asset: asset, version: v) }
                }
                .buttonStyle(.bordered)
                .disabled(working || downloader.isDownloading)
            }
        }
    }

    /// V88: 有总长显示确定进度条；总长未知显示不确定进度条，
    /// 配合已下载大小，不再一直停在 0%。
    @ViewBuilder
    private var downloadProgressBar: some View {
        if downloader.totalBytesExpected > 0 {
            ProgressView(value: downloader.progress)
        } else {
            ProgressView()
                .progressViewStyle(.linear)
        }
    }

    private var downloadProgressText: String {
        let done = ByteCountFormatter.string(
            fromByteCount: downloader.bytesWritten, countStyle: .file)
        if downloader.totalBytesExpected > 0 {
            let total = ByteCountFormatter.string(
                fromByteCount: downloader.totalBytesExpected,
                countStyle: .file)
            return "\(Int(downloader.progress * 100))% · \(done) / \(total)"
        }
        return "已下载 \(done)"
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
                downloadProgressBar
                HStack {
                    Text(LCStoreL10n("lc.store.detail.downloading", "下载中…")
                         + " " + downloadProgressText)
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
                    Task { await downloadOnly() }
                } label: {
                    Text(working
                         ? LCStoreL10n("lc.store.detail.working", "处理中…")
                         : LCStoreL10n("lc.store.detail.download", "下载"))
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

    /// V72: only download first (progress in download bar);
    /// when done, prompt save / install to container / move to p12.
    private func downloadOnly() async {
        guard let version else { return }
        let asset = assets(of: version).first(where: { $0.isIPA })
            ?? assets(of: version).first(where: { $0.isExtension })
            ?? assets(of: version).first
        guard let asset else {
            errorMessage = "这个版本没有可下载的附件。"
            return
        }
        await downloadOnly(asset: asset, version: version)
    }

    private func downloadOnly(asset: LCStoreAsset,
                              version: LCStoreVersion) async {
        working = true
        defer { working = false }
        do {
            let fileURL = try await downloader.download(
                from: asset.downloadURL, fileName: asset.name,
                expectedBytes: asset.size)
            try LCStoreViewModel.verifyChecksum(
                fileURL: fileURL, expectedSHA256: asset.sha256)
            pendingDownloaded = (fileURL, asset, version)
            showingDownloadedOptions = true
        } catch {
            if (error as NSError).code != NSURLErrorCancelled {
                errorMessage = error.localizedDescription
            }
        }
        downloader.reset()
    }

    /// Action chosen after download finished; uses downloaded file.
    private func handleDownloaded(_ action: LCStoreDownloadAction) async {
        guard let pending = pendingDownloaded else { return }
        pendingDownloaded = nil
        let fileURL = pending.fileURL
        let asset = pending.asset
        let version = pending.version
        working = true
        defer { working = false }
        do {
            switch action {
            case .installToContainer where asset.isMaybeExtension && !asset.isIPA:
                installExtensionFile(fileURL, replace: false)
            case .installToContainer:
                guard let installer else { throw LCStoreError.installerNotWired }
                try await installer(fileURL, app, version)
            case .saveLocally:
                savedFileURL = try saveToLocalDownloads(fileURL, fileName: asset.name)
                showingShareSheet = true
            case .signWithP12:
                let dir = FileManager.default.urls(
                    for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("LCCertSignProjects",
                                            isDirectory: true)
                try FileManager.default.createDirectory(
                    at: dir, withIntermediateDirectories: true)
                let dest = dir.appendingPathComponent(asset.name)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.copyItem(at: fileURL, to: dest)
                var projects = UserDefaults.standard.stringArray(
                    forKey: "LCCertSignProjects") ?? []
                if !projects.contains(dest.path) {
                    projects.append(dest.path)
                    UserDefaults.standard.set(projects,
                                              forKey: "LCCertSignProjects")
                }
                NotificationCenter.default.post(
                    name: NSNotification.Name("LCCertSignAddProject"),
                    object: dest)
                await MainActor.run {
                    sharedModel.selectedTab = .certSign
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// V35: 下载好的扩展文件走扩展导入流程；重复 id 弹覆盖确认。
    private func installExtensionFile(_ fileURL: URL, replace: Bool) {
        do {
            let record = try LCExtensionStore.shared.importPlugin(from: fileURL, replace: replace)
            if case .failed(let summary, _, _) = record.loadState {
                errorMessage = "扩展已导入但\(summary)，详情在扩展页看。\n\(LCExtensionShell.restartNotice)"
            } else if record.loadState == .signing {
                errorMessage = "扩展已导入，正在重签加载，稍后在扩展页看结果。\n\(LCExtensionShell.restartNotice)"
            } else {
                errorMessage = "扩展已导入。\n\(LCExtensionShell.restartNotice)"
            }
        } catch LCExtensionError.alreadyExists(_, let name) {
            pendingExtensionReplace = (fileURL, name)
        } catch {
            errorMessage = error.localizedDescription
        }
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

// MARK: - V24 source translation (system offline Translation)
//
// Restored from 缝合怪 V19's LCTranslatableSection mechanism:
// explicit source-language detection, paragraph batching, 25s hard
// timeout with the error shown, prepareTranslation() only when the
// pack still needs downloading (unconditional prepare hangs on the
// download-approval UI even with every pack installed). Target
// follows the global language picker.

struct LCV24TranslatableText: View {
    let text: String
    @State private var translatedText: String?
    @State private var showsTranslation = false
    @State private var isTranslating = false
    @State private var translationError: String?

    static func isPredominantlyChinese(_ text: String) -> Bool {
        var cjk = 0
        var letters = 0
        for scalar in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value) {
                cjk += 1
                letters += 1
            } else if CharacterSet.letters.contains(scalar) {
                letters += 1
            }
        }
        return letters > 0 && Double(cjk) / Double(letters) > 0.5
    }

    private var targetIdentifier: String {
        switch LCV22Language.current.effective {
        case .zhTW: return "zh-Hant"
        case .en, .system: return "en"
        case .zhCN: return "zh-Hans"
        }
    }

    private var needsTranslation: Bool {
        let chinese = Self.isPredominantlyChinese(text)
        return targetIdentifier == "en" ? chinese : !chinese
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(showsTranslation ? (translatedText ?? text) : text)
                .font(.subheadline)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if #available(iOS 18.0, *), needsTranslation {
                if isTranslating {
                    HStack(spacing: 6) {
                        ProgressView().scaleEffect(0.8)
                        Text("翻译中…").font(.footnote).foregroundColor(.secondary)
                    }
                } else if translatedText != nil {
                    Button {
                        showsTranslation.toggle()
                    } label: {
                        Label(showsTranslation ? "原文" : "译文", systemImage: "translate")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                } else {
                    Button {
                        isTranslating = true
                        translationError = nil
                    } label: {
                        Label("翻译", systemImage: "translate")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                }
            }
            if let translationError {
                Text(translationError)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .modifier(LCV24TranslationTaskModifier(
            isActive: isTranslating,
            text: text,
            targetIdentifier: targetIdentifier,
            onResult: { result, errorMessage in
                isTranslating = false
                if let result {
                    translatedText = result
                    showsTranslation = true
                } else {
                    translationError = errorMessage ?? "翻译失败，请重试"
                }
            }
        ))
    }
}

private struct LCV24TranslationTaskModifier: ViewModifier {
    let isActive: Bool
    let text: String
    let targetIdentifier: String
    let onResult: (String?, String?) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(LCV24TranslationTaskModifier18(
                isActive: isActive, text: text,
                targetIdentifier: targetIdentifier, onResult: onResult))
        } else {
            content
        }
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct LCV24TranslationTaskModifier18: ViewModifier {
    let isActive: Bool
    let text: String
    let targetIdentifier: String
    let onResult: (String?, String?) -> Void
    @State private var configuration: TranslationSession.Configuration?
    @State private var finishedAttempt = 0

    func body(content: Content) -> some View {
        content
            .onChange(of: isActive) { active in
                if active {
                    var source: Locale.Language?
                    let recognizer = NLLanguageRecognizer()
                    recognizer.processString(String(text.prefix(2000)))
                    if let lang = recognizer.dominantLanguage {
                        source = Locale.Language(identifier: lang.rawValue)
                    }
                    configuration = TranslationSession.Configuration(
                        source: source,
                        target: Locale.Language(identifier: targetIdentifier))
                } else {
                    configuration = nil
                }
            }
            .translationTask(configuration) { session in
                guard configuration != nil else { return }
                let attempt = finishedAttempt + 1
                await translate(session: session, attempt: attempt)
            }
    }

    private func finish(attempt: Int, result: String?, error: String?) async {
        await MainActor.run {
            guard finishedAttempt < attempt else { return }
            finishedAttempt = attempt
            onResult(result, error)
        }
    }

    private func translate(session: TranslationSession, attempt: Int) async {
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            await finish(attempt: attempt, result: nil, error: "翻译超时，请重试")
        }
        defer { timeout.cancel() }
        do {
            if let source = configuration?.source {
                let status = await LanguageAvailability().status(
                    from: source,
                    to: Locale.Language(identifier: targetIdentifier))
                switch status {
                case .installed:
                    break
                case .supported:
                    try await session.prepareTranslation()
                case .unsupported:
                    await finish(attempt: attempt, result: nil,
                                 error: "该语言暂不支持离线翻译")
                    return
                @unknown default:
                    break
                }
            }
            let paragraphs = text.components(separatedBy: "\n")
            let requests = paragraphs.enumerated().compactMap { index, para -> TranslationSession.Request? in
                let trimmed = para.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { return nil }
                return TranslationSession.Request(
                    sourceText: para, clientIdentifier: String(index))
            }
            var translatedByIndex: [Int: String] = [:]
            if requests.count == 1, let only = requests.first {
                let response = try await session.translate(only.sourceText)
                translatedByIndex[Int(only.clientIdentifier ?? "0") ?? 0] = response.targetText
            } else if !requests.isEmpty {
                let responses = try await session.translations(from: requests)
                for response in responses {
                    if let id = response.clientIdentifier, let index = Int(id) {
                        translatedByIndex[index] = response.targetText
                    }
                }
            }
            let joined = paragraphs.enumerated().map { index, para in
                translatedByIndex[index] ?? para
            }.joined(separator: "\n")
            await finish(attempt: attempt, result: joined, error: nil)
        } catch {
            await finish(attempt: attempt, result: nil,
                         error: "翻译失败：\(error.localizedDescription)")
        }
    }
}
#endif
