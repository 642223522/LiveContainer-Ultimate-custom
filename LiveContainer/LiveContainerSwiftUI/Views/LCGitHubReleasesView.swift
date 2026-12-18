//
//  LCGitHubReleasesView.swift
//  LiveContainerSwiftUI
//
//  Custom v10: GitHub repository source — list release IPA assets,
//  download, then let the user pick 安装 (into container) or 导出
//  (save elsewhere; temp download auto-deleted either way).
//

import SwiftUI
import UIKit
import Security

struct GitHubRepoSelection: Identifiable {
    let repo: String
    var id: String { repo }
}

/// Custom v26: optional GitHub personal access token. Without it the
/// GitHub API rate-limits by IP (60/hour shared); with it the quota is
/// per-account (5000/hour). Stored only in the device keychain, sent
/// only as the Authorization header to api.github.com, never logged.
enum LCGitHubTokenStore {
    private static let service = "com.kdt.livecontainer.github-token"
    private static let account = "github-pat"

    static var token: String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        delete()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func apply(to request: inout URLRequest) {
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
    }

    struct Quota {
        let remaining: Int
        let limit: Int
        let reset: Date?
    }

    /// GET /rate_limit (does not consume quota). Throws on HTTP error,
    /// e.g. 401 for a bad token.
    static func fetchQuota() async throws -> Quota {
        var request = URLRequest(url: URL(string: "https://api.github.com/rate_limit")!)
        apply(to: &request)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "GitHub", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "GitHub API HTTP \(http.statusCode)"])
        }
        struct RateLimit: Decodable {
            struct Core: Decodable { let limit: Int; let remaining: Int; let reset: TimeInterval }
            struct Resources: Decodable { let core: Core }
            let resources: Resources
        }
        let decoded = try JSONDecoder().decode(RateLimit.self, from: data)
        let core = decoded.resources.core
        return Quota(remaining: core.remaining, limit: core.limit,
                     reset: Date(timeIntervalSince1970: core.reset))
    }
}

struct GitHubRelease: Codable, Identifiable {
    struct Asset: Codable, Identifiable {
        let name: String
        let size: Int64
        let browserDownloadUrl: String
        var id: String { browserDownloadUrl }

        enum CodingKeys: String, CodingKey {
            case name
            case size
            case browserDownloadUrl = "browser_download_url"
        }

        // Custom v36: all assets are listed/downloadable;
        // only IPA/TIPA gets install/move options afterwards.
        var isIPA: Bool {
            let lower = name.lowercased()
            return lower.hasSuffix(".ipa") || lower.hasSuffix(".tipa")
        }
    }

    let tagName: String
    let name: String?
    let publishedAt: String?
    let body: String?
    let htmlUrl: String?
    let assets: [Asset]
    var id: String { tagName }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case publishedAt = "published_at"
        case body
        case htmlUrl = "html_url"
        case assets
    }

    var ipaAssets: [Asset] {
        assets.filter { $0.isIPA }
    }

    /// Custom v27: shared fetch (token-aware) for the releases page
    /// and the store-home GitHub sections.
    static func fetchReleases(repo: String) async throws -> [GitHubRelease] {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=20") else {
            throw NSError(domain: "GitHub", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "仓库地址不对".loc])
        }
        var request = URLRequest(url: url)
        LCGitHubTokenStore.apply(to: &request)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let hint = (http.statusCode == 403 || http.statusCode == 429)
                ? "（GitHub 限流，在应用源管理的 GitHub 仓库源下面填令牌可提升配额）".loc : ""
            throw NSError(domain: "GitHub", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "GitHub API HTTP \(http.statusCode)\(hint)"])
        }
        return try JSONDecoder().decode([GitHubRelease].self, from: data)
    }
}

final class LCIPADownloader: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var progress: Double = 0
    @Published var isDownloading = false
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var completion: ((Result<URL, Error>) -> Void)?
    private var destinationName = "download.ipa"

    func download(from url: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        cancel()
        self.completion = completion
        destinationName = url.lastPathComponent.isEmpty ? "download.ipa" : url.lastPathComponent
        progress = 0
        isDownloading = true
        let config = URLSessionConfiguration.default
        session = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        task = session?.downloadTask(with: url)
        task?.resume()
    }

    func cancel() {
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        isDownloading = false
        completion = nil
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc-github-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let fileURL = dest.appendingPathComponent(destinationName)
            try FileManager.default.moveItem(at: location, to: fileURL)
            finish(.success(fileURL))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        isDownloading = false
        let callback = completion
        completion = nil
        session?.finishTasksAndInvalidate()
        session = nil
        task = nil
        callback?(result)
    }
}

struct LCGitHubReleasesView: View {
    let repo: String
    /// Called after 安装 is chosen so callers can close the store sheets.
    var onInstallChosen: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var releases: [GitHubRelease] = []
    @State private var isLoading = true
    @State private var errorMessage: String? = nil
    @StateObject private var downloader = LCIPADownloader()
    @State private var downloadingAssetId: String? = nil
    @State private var downloadedFile: URL? = nil
    @State private var showInstallOrExport = false
    @State private var detailRelease: GitHubRelease? = nil
    @State private var toastMessage: String? = nil

    var body: some View {
        NavigationView {
            Group {
                if isLoading {
                    ProgressView("正在拉取发行版…".loc)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Text(errorMessage)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试".loc) {
                            Task { await load() }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if releases.allSatisfy({ $0.assets.isEmpty }) {
                    Text("这个仓库的发行版里没有可下载文件。".loc)
                        .foregroundStyle(.secondary)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(releases.filter { !$0.assets.isEmpty }) { release in
                            Section {
                                ForEach(release.assets) { asset in
                                    assetRow(asset)
                                }
                            } header: {
                                HStack {
                                    Text(release.name?.isEmpty == false ? "\(release.tagName) · \(release.name!)" : release.tagName)
                                    Spacer()
                                    Button("发行说明".loc) {
                                        detailRelease = release
                                    }
                                    .font(.caption)
                                    .textCase(nil)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle(repo)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) {
                        downloader.cancel()
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .task { await load() }
        .sheet(item: $detailRelease) { release in
            GitHubReleaseDetailView(release: release) { asset in
                detailRelease = nil
                startDownload(asset)
            }
        }
        .confirmationDialog(
            "下载完成".loc,
            isPresented: $showInstallOrExport,
            titleVisibility: .visible
        ) {
            // Custom v36: non-IPA downloads only offer 保存本地.
            if downloadedFileIsIPA {
                Button("安装到容器".loc) {
                    installDownloaded()
                }
                // Custom v32: hand the IPA to the 证书签名 tab.
                Button("移动到p12签名".loc) {
                    moveToCertSign()
                }
            }
            Button("保存本地".loc) {
                exportDownloaded()
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                discardDownloaded()
            }
        } message: {
            Text(downloadedFile?.lastPathComponent ?? "")
        }
        .overlay(alignment: .bottom) {
            if let toastMessage {
                Text(toastMessage)
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color(uiColor: UIColor.secondarySystemBackground)))
                    .shadow(radius: 6)
                    .transition(.opacity)
                    .padding(.bottom, 24)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
    }

    private var downloadedFileIsIPA: Bool {
        guard let ext = downloadedFile?.pathExtension.lowercased() else { return false }
        return ext == "ipa" || ext == "tipa"
    }

    private func showToast(_ message: String) {
        toastMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }

    private func assetRow(_ asset: GitHubRelease.Asset) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "shippingbox")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(asset.name)
                    .font(.system(size: 14))
                    .lineLimit(2)
                Text(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if downloadingAssetId == asset.id && downloader.isDownloading {
                VStack(spacing: 4) {
                    ProgressView(value: downloader.progress)
                        .frame(width: 70)
                    Text("\(Int(downloader.progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Button("下载".loc) {
                    startDownload(asset)
                }
                .buttonStyle(.bordered)
                .disabled(downloader.isDownloading)
            }
        }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            releases = try await GitHubRelease.fetchReleases(repo: repo)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func startDownload(_ asset: GitHubRelease.Asset) {
        guard let url = URL(string: asset.browserDownloadUrl) else { return }
        downloadingAssetId = asset.id
        downloader.download(from: url) { result in
            downloadingAssetId = nil
            switch result {
            case .success(let fileURL):
                downloadedFile = fileURL
                showInstallOrExport = true
            case .failure(let error):
                if (error as NSError).code != NSURLErrorCancelled {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func installDownloaded() {
        guard let fileURL = downloadedFile else { return }
        downloadedFile = nil
        // Move into Documents/Inbox: the container installer deletes the
        // IPA from Inbox after installing, so no temp copy is left behind.
        let fm = FileManager.default
        let inbox = LCPath.docPath.appendingPathComponent("Inbox", isDirectory: true)
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        var installURL = inbox.appendingPathComponent(fileURL.lastPathComponent)
        if fm.fileExists(atPath: installURL.path) {
            try? fm.removeItem(at: installURL)
        }
        do {
            try fm.moveItem(at: fileURL, to: installURL)
            try? fm.removeItem(at: fileURL.deletingLastPathComponent())
        } catch {
            installURL = fileURL
        }
        showToast("临时文件已删除".loc)
        onInstallChosen()
        dismiss()
        DataManager.shared.model.selectedTab = .apps
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(name: NSNotification.InstallAppNotification,
                                            object: ["url": installURL])
        }
    }

    private func exportDownloaded() {
        guard let fileURL = downloadedFile else { return }
        downloadedFile = nil
        LCExportPresenter.export(urls: [fileURL]) {
            // Auto-delete the downloaded temp copy after export.
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            showToast("临时文件已删除".loc)
        }
    }

    // Custom v32: move the downloaded IPA into the cert-signing
    // inbox and jump to the 证书签名 tab.
    private func moveToCertSign() {
        guard let fileURL = downloadedFile else { return }
        downloadedFile = nil
        let fm = FileManager.default
        let inbox = LCPath.docPath.appendingPathComponent("CertSignInbox", isDirectory: true)
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        let destination = inbox.appendingPathComponent(fileURL.lastPathComponent)
        try? fm.removeItem(at: destination)
        do {
            try fm.moveItem(at: fileURL, to: destination)
            try? fm.removeItem(at: fileURL.deletingLastPathComponent())
        } catch {
            showToast("移动失败：\(error.localizedDescription)")
            return
        }
        showToast("已移动到p12签名".loc)
        onInstallChosen()
        dismiss()
        DataManager.shared.model.selectedTab = .certSign
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(name: .LCCertSignImportIPA, object: nil)
        }
    }

    private func discardDownloaded() {
        if let fileURL = downloadedFile {
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            showToast("临时文件已删除".loc)
        }
        downloadedFile = nil
    }
}


/// Custom v26: full release notes for one GitHub release.
struct GitHubReleaseDetailView: View {
    let release: GitHubRelease
    let onDownload: (GitHubRelease.Asset) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(release.name?.isEmpty == false ? release.name! : release.tagName)
                            .font(.title3).bold()
                        HStack(spacing: 8) {
                            Text(release.tagName)
                            if let published = release.publishedAt {
                                Text(String(published.prefix(10)))
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if let notes = release.body, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        // Custom v28: offline translation (same flow
                        // as store source detail), original/译文
                        // toggle, hidden when notes already Chinese.
                        LCTranslatableSection(title: "发行说明".loc, text: notes, markdown: true)
                    } else {
                        Text("这个发行版没有说明。".loc)
                            .foregroundStyle(.secondary)
                    }
                    if !release.assets.isEmpty {
                        Divider()
                        Text("文件".loc).bold()
                        ForEach(release.assets) { asset in
                            HStack(spacing: 12) {
                                Image(systemName: "shippingbox")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(asset.name).font(.system(size: 14)).lineLimit(2)
                                    Text(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("下载".loc) { onDownload(asset) }
                                    .buttonStyle(.bordered)
                            }
                        }
                    }
                    if let html = release.htmlUrl, let url = URL(string: html) {
                        Link("在 GitHub 打开".loc, destination: url)
                            .font(.callout)
                    }
                }
                .padding()
            }
            .navigationTitle("发行说明".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func markdown(_ text: String) -> AttributedString {
        if let attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return attributed
        }
        return AttributedString(text)
    }
}
