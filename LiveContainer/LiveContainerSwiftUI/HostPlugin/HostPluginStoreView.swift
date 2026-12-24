//
//  HostPluginStoreView.swift
//  LiveContainerSwiftUI
//
//  商店 tab of the plugin manager: plugin sources (index.json
//  URLs) and what they offer. Installing downloads the zip,
//  verifies its SHA256 against the index, and installs it
//  DISABLED through the loader — the enable confirmation in the
//  已安装 tab is still where code actually starts running.
//  iOS 15 safe: no NavigationStack.
//

import SwiftUI

struct LCHostPluginStoreView: View {
    @ObservedObject private var store: LCHostPluginStore
    @ObservedObject private var loader: LCHostPluginLoader

    @State private var isAddingSource = false
    @State private var alert: StoreAlert?

    init(store: LCHostPluginStore = .shared,
         loader: LCHostPluginLoader = .shared) {
        _store = ObservedObject(wrappedValue: store)
        _loader = ObservedObject(wrappedValue: loader)
    }

    private enum StoreAlert: Identifiable {
        case confirmInstall(LCHostPluginStoreListing, replacing: LCHostPluginRecord?)
        case message(String)

        var id: String {
            switch self {
            case .confirmInstall(let listing, _):
                return "install-" + listing.id
            case .message(let text):
                return "message-" + text
            }
        }
    }

    var body: some View {
        List {
            sourcesSection
            if store.sources.isEmpty {
                emptySection
            }
            ForEach(store.sources) { source in
                sourceSection(source)
            }
        }
        .onAppear {
            loader.scan()
            if !store.sources.isEmpty, store.lastRefreshDate == nil {
                store.refresh()
            }
        }
        .sheet(isPresented: $isAddingSource) {
            LCHostAddPluginSourceView(store: store)
        }
        .alert(item: $alert) { alert in
            switch alert {
            case .confirmInstall(let listing, let replacing):
                return Alert(
                    title: Text(replacing == nil
                                ? "安装插件「\(listing.entry.name)」？"
                                : "更新插件「\(listing.entry.name)」？"),
                    message: Text(confirmMessage(listing, replacing: replacing)),
                    primaryButton: .default(Text(replacing == nil ? "下载并安装" : "下载并更新")) {
                        install(listing, replacing: replacing)
                    },
                    secondaryButton: .cancel(Text("取消")))
            case .message(let text):
                return Alert(title: Text("插件商店"),
                             message: Text(text),
                             dismissButton: .default(Text("好")))
            }
        }
    }

    private func confirmMessage(_ listing: LCHostPluginStoreListing,
                                replacing: LCHostPluginRecord?) -> String {
        let entry = listing.entry
        var lines = [
            "来源：\(listing.source.displayName)（\(entry.downloadURL.host ?? "")）",
            "版本：v\(entry.version) · API v\(entry.apiVersion)",
            "SHA256：\(String(entry.sha256.prefix(16)))…（下载后校验，不符拒绝安装）",
            "插件与缝合怪同进程、同权限运行，没有沙盒隔离。SHA256 只能保证文件与插件源发布的一致，不能保证插件本身安全。只安装你完全信任来源的插件。",
        ]
        if replacing != nil {
            lines.append("更新后插件默认禁用，需要在「已安装」里重新确认启用。")
        } else {
            lines.append("安装后默认禁用，需要在「已安装」里确认启用才会运行。")
        }
        return lines.joined(separator: "\n")
    }

    private func install(_ listing: LCHostPluginStoreListing,
                         replacing: LCHostPluginRecord?) {
        store.install(listing, replacing: replacing) { result in
            switch result {
            case .success(let record):
                alert = .message(
                    "「\(record.manifest.name)」v\(record.manifest.version) 已\(replacing == nil ? "安装" : "更新")，默认禁用。去「已安装」确认启用。")
            case .failure(let error):
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain,
                   nsError.code == NSURLErrorCancelled {
                    return // user cancelled; nothing to report
                }
                alert = .message(error.localizedDescription)
            }
        }
    }

    // MARK: - Sections

    private var sourcesSection: some View {
        Section(header: Text("插件源"),
                footer: Text("插件源是 https 的 index.json 地址。没有内置源，只添加你信任的来源；源里声明的 SHA256 会在安装前校验。")) {
            ForEach(store.sources) { source in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(source.displayName)
                        if store.staleSourceIDs.contains(source.id) {
                            Text("缓存")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.2))
                                .cornerRadius(4)
                        }
                        Spacer()
                        Text("\(store.listings(for: source).count) 个插件")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Text(source.url.absoluteString)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    if let error = store.errorsBySourceID[source.id] {
                        Text("获取失败：\(error)")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    if let invalid = store.invalidEntryCountBySourceID[source.id],
                       invalid > 0 {
                        Text("\(invalid) 条条目无效已忽略（非 HTTPS 下载 / 缺少 SHA256 等）")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
                .padding(.vertical, 2)
            }
            .onDelete { offsets in
                for index in offsets {
                    store.removeSource(store.sources[index])
                }
            }
            Button {
                isAddingSource = true
            } label: {
                Label("添加插件源", systemImage: "plus.circle")
            }
            Button {
                store.refresh()
            } label: {
                HStack {
                    Label("刷新插件源", systemImage: "arrow.clockwise")
                    if store.isRefreshing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(store.isRefreshing || store.sources.isEmpty)
        }
    }

    private var emptySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Label("还没有插件源", systemImage: "bag")
                    .font(.headline)
                Text("添加一个 https 的 index.json 地址后，这里会列出它提供的插件。也可以在「已安装」里直接导入本地 .lcplugin / .framework / .zip。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private func sourceSection(_ source: LCHostPluginSource) -> some View {
        Section(header: Text(source.displayName)) {
            let listings = store.listings(for: source)
            if listings.isEmpty {
                Text(store.isRefreshing ? "正在获取…" : "这个源暂时没有可安装的插件")
                    .foregroundColor(.secondary)
            }
            ForEach(listings) { listing in
                listingRow(listing)
            }
        }
    }

    // MARK: - Rows

    private func installedRecord(for entry: LCHostPluginStoreEntry) -> LCHostPluginRecord? {
        loader.records.first { $0.pluginID == entry.id && !isDuplicate($0) }
    }

    private func isDuplicate(_ record: LCHostPluginRecord) -> Bool {
        if case .duplicate = record.state { return true }
        return false
    }

    private func listingRow(_ listing: LCHostPluginStoreListing) -> some View {
        let entry = listing.entry
        let installed = installedRecord(for: entry)
        let incompatible = entry.incompatibilityReason(hostVersion: store.hostVersion)
        let isInstalling = store.installingListingIDs.contains(listing.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Image(systemName: entry.iconSystemName ?? "puzzlepiece.extension")
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                    Text("\(entry.id) · v\(entry.version) · API v\(entry.apiVersion)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if let author = entry.author, !author.isEmpty {
                        Text(author)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                installButton(listing: listing, installed: installed,
                              incompatible: incompatible,
                              isInstalling: isInstalling)
            }
            if let description = entry.description, !description.isEmpty {
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 8) {
                if let size = entry.sizeBytes {
                    Text(LCHostPluginStorage.formatted(size))
                }
                Text("SHA256 \(String(entry.sha256.prefix(12)))…")
                if let installed = installed {
                    Text("已装 v\(installed.manifest.version)")
                }
            }
            .font(.caption2)
            .foregroundColor(.secondary)
            if let incompatible = incompatible {
                Text("不兼容：\(incompatible)")
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func installButton(listing: LCHostPluginStoreListing,
                               installed: LCHostPluginRecord?,
                               incompatible: String?,
                               isInstalling: Bool) -> some View {
        if isInstalling {
            HStack(spacing: 8) {
                ProgressView()
                Button("取消") { store.cancelInstall(listing) }
                    .font(.caption)
            }
        } else if incompatible != nil {
            Text("不兼容")
                .font(.caption)
                .foregroundColor(.secondary)
        } else if let installed = installed {
            if installed.location == .embeddedFrameworks {
                Text("内嵌版")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else if LCHostPluginManifest.compareVersions(
                        listing.entry.version, installed.manifest.version)
                        == .orderedDescending {
                Button("更新") {
                    alert = .confirmInstall(listing, replacing: installed)
                }
                .buttonStyle(.bordered)
            } else {
                Text("已安装")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } else {
            Button("安装") {
                alert = .confirmInstall(listing, replacing: nil)
            }
            .buttonStyle(.bordered)
        }
    }
}

// MARK: - Add source sheet

struct LCHostAddPluginSourceView: View {
    @ObservedObject private var store: LCHostPluginStore
    @Environment(\.presentationMode) private var presentationMode

    @State private var urlText = ""
    @State private var errorMessage: String?

    init(store: LCHostPluginStore = .shared) {
        _store = ObservedObject(wrappedValue: store)
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("插件源地址"),
                        footer: Text("填 https 的 index.json 地址，例如 https://example.com/plugins/index.json。只接受 HTTPS；index 里每个插件必须声明下载地址与 SHA256，安装前会校验。")) {
                    TextField("https://…/index.json", text: $urlText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                }
                if let errorMessage = errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                }
                Section {
                    Button("添加并刷新") { addSource() }
                        .disabled(urlText.trimmingCharacters(
                            in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("添加插件源")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func addSource() {
        do {
            _ = try store.addSource(urlString: urlText)
            presentationMode.wrappedValue.dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
