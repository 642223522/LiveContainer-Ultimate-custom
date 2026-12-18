//
//  LCAltStoreSourcesView.swift
//  LiveContainerSwiftUI
//
//  Created by Stephen B on 2025/2/15.
//

import Foundation
import SwiftUI
import UIKit
import CryptoKit
import NaturalLanguage
#if canImport(Translation)
import Translation
#endif

struct AltStoreSourceAppVersion: Identifiable, Hashable {
    let id = UUID()
    let version: String
    let buildVersion: String?
    let releaseDate: Date?
    let localizedDescription: String?
    let downloadURL: URL
    let size: Int64?
}

struct AltStoreSourceApp: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let bundleIdentifier: String
    let developerName: String?
    let subtitle: String?
    let description: String?
    /// Custom v12: latest version's changelog, kept separate from the
    /// app description so the detail page can show both.
    var versionDescription: String? = nil
    let iconURL: URL?
    let tintColor: Color?
    let screenshots: [URL]
    let versions: [AltStoreSourceAppVersion]
    let latestVersion: AltStoreSourceAppVersion?
    let isBeta: Bool
    /// Custom v10: GitHub Store (HiWiki) entries carry owner/repo; tapping
    /// 获取 opens the GitHub releases flow instead of a direct download.
    var githubRepo: String? = nil
    /// Custom v18: extra detail fields, shown only when the source
    /// actually provides them (never fabricated).
    var category: String? = nil
    var starCount: Int? = nil
    var latestTag: String? = nil
    var publishedDate: Date? = nil
    var fileSize: Int64? = nil
}

struct AltStoreSource: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let identifier: String?
    let subtitle: String?
    let description: String?
    let iconURL: URL?
    let headerURL: URL?
    let tintColor: Color?
    let website: URL?
    let apps: [AltStoreSourceApp]
}

private struct AltStoreSourceResponse: Decodable {
    let name: String?
    let identifier: String?
    let subtitle: String?
    let description: String?
    let iconURL: String?
    let headerURL: String?
    let tintColor: String?
    let website: String?
    let apps: [AltStoreSourceAppResponse]?
}

private struct AltStoreSourceAppResponse: Decodable {
    let beta: Bool?
    let name: String?
    let bundleIdentifier: String?
    let developerName: String?
    let subtitle: String?
    let version: String?
    let versionDate: String?
    let versionDescription: String?
    let downloadURL: String?
    let localizedDescription: String?
    let iconURL: String?
    let tintColor: String?
    let screenshotURLs: [String]?
    let versions: [AltStoreSourceAppVersionResponse]?
    let category: String?
    let size: Int64?
    
    enum CodingKeys: String, CodingKey {
        case beta
        case name
        case bundleIdentifier
        case developerName
        case subtitle
        case version
        case versionDate
        case versionDescription
        case downloadURL
        case localizedDescription
        case iconURL
        case tintColor
        case screenshotURLs
        case versions
        case category
        case size
    }
}

private struct AltStoreSourceAppVersionResponse: Decodable {
    let version: String?
    let buildVersion: String?
    let date: String?
    let localizedDescription: String?
    let downloadURL: String?
    let size: Int64?
    
    enum CodingKeys: String, CodingKey {
        case version
        case buildVersion = "buildNumber"
        case date
        case localizedDescription
        case downloadURL
        case size
    }
}

@MainActor
final class AltStoreSourcesViewModel: ObservableObject {
    // Custom v25: shared instance so reopening the store sheet
    // reuses loaded sources instead of refetching everything.
    static let shared = AltStoreSourcesViewModel()
    struct SourceItem: Identifiable, Hashable {
        let id: URL
        let url: URL
        var source: AltStoreSource?
        var isLoading: Bool
        var error: String?
        
        init(url: URL, isLoading: Bool = false, source: AltStoreSource? = nil, error: String? = nil) {
            self.url = url
            self.id = url
            self.isLoading = isLoading
            self.source = source
            self.error = error
        }
        
        var displayName: String {
            if let source {
                return source.name
            }
            if let host = url.host, !host.isEmpty {
                return host
            }
            return url.absoluteString
        }
        
        var primaryIconURL: URL? {
            if let icon = source?.iconURL {
                return icon
            }
            if let appIcon = source?.apps.first(where: { $0.iconURL != nil })?.iconURL {
                return appIcon
            }
            return nil
        }
    }
    
    @Published private(set) var sources: [SourceItem] = []
    @Published var isRefreshingAll = false
    private let defaultsKey = "LCAltStoreSourceURLs"

    // Custom v10: per-source enable toggle + GitHub repo sources.
    @Published private(set) var disabledSourceURLs: Set<String> = []
    @Published private(set) var githubRepos: [String] = []
    // Custom v36: per-repo 显示开关 — hidden repos stay added
    // (and reorderable) but leave the store home + chips.
    @Published private(set) var hiddenGitHubRepos: Set<String> = []
    // Custom V7: per-repo 备注 (custom display name).
    @Published private(set) var githubRepoRemarks: [String: String] = [:]
    private let disabledDefaultsKey = "LCAltStoreDisabledSourceURLs"
    private let githubReposDefaultsKey = "LCGitHubRepoSources"
    private let hiddenGitHubReposDefaultsKey = "LCGitHubHiddenRepoSources"
    private let githubRepoRemarksDefaultsKey = "LCGitHubRepoRemarks"

    func isEnabled(_ item: SourceItem) -> Bool {
        !disabledSourceURLs.contains(item.url.absoluteString)
    }

    func setEnabled(_ enabled: Bool, for item: SourceItem) {
        if enabled {
            disabledSourceURLs.remove(item.url.absoluteString)
        } else {
            disabledSourceURLs.insert(item.url.absoluteString)
        }
        UserDefaults.standard.set(Array(disabledSourceURLs), forKey: disabledDefaultsKey)
    }

    func addGitHubRepo(from rawValue: String) -> String? {
        guard let repo = Self.normalizeGitHubRepo(rawValue) else {
            return "仓库地址不对，填 owner/repo 或 GitHub 仓库链接".loc
        }
        if githubRepos.contains(repo) {
            return "lc.sources.error.duplicate".loc
        }
        githubRepos.append(repo)
        UserDefaults.standard.set(githubRepos, forKey: githubReposDefaultsKey)
        Task { await refreshGitHubRepo(repo) }
        return nil
    }

    // Custom v35: user drag-reorder, persisted; store home
    // follows sources/githubRepos array order.
    func moveSources(fromOffsets: IndexSet, toOffset: Int) {
        sources.move(fromOffsets: fromOffsets, toOffset: toOffset)
        persistSources()
    }

    func moveGitHubRepos(fromOffsets: IndexSet, toOffset: Int) {
        githubRepos.move(fromOffsets: fromOffsets, toOffset: toOffset)
        UserDefaults.standard.set(githubRepos, forKey: githubReposDefaultsKey)
    }

    // Custom V7: remark shown as the source name everywhere;
    // empty remark falls back to owner/repo.
    func gitHubRepoDisplayName(_ repo: String) -> String {
        let remark = githubRepoRemarks[repo]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return remark.isEmpty ? repo : remark
    }

    func setGitHubRepoRemark(_ remark: String, repo: String) {
        let trimmed = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            githubRepoRemarks.removeValue(forKey: repo)
        } else {
            githubRepoRemarks[repo] = trimmed
        }
        UserDefaults.standard.set(githubRepoRemarks, forKey: githubRepoRemarksDefaultsKey)
    }

    func removeGitHubRepo(_ repo: String) {
        githubRepos.removeAll { $0 == repo }
        hiddenGitHubRepos.remove(repo)
        githubRepoRemarks.removeValue(forKey: repo)
        UserDefaults.standard.set(githubRepoRemarks, forKey: githubRepoRemarksDefaultsKey)
        githubHome[repo] = nil
        UserDefaults.standard.set(githubRepos, forKey: githubReposDefaultsKey)
        UserDefaults.standard.set(Array(hiddenGitHubRepos), forKey: hiddenGitHubReposDefaultsKey)
    }

    // Custom v36: 显示开关 for GitHub repos.
    func isGitHubRepoVisible(_ repo: String) -> Bool {
        !hiddenGitHubRepos.contains(repo)
    }

    func setGitHubRepoVisible(_ visible: Bool, repo: String) {
        if visible {
            hiddenGitHubRepos.remove(repo)
        } else {
            hiddenGitHubRepos.insert(repo)
        }
        UserDefaults.standard.set(Array(hiddenGitHubRepos), forKey: hiddenGitHubReposDefaultsKey)
    }

    // Custom v27: GitHub repos on the store home. Latest release
    // (with IPA assets) per repo, disk-cached like sources (v25):
    // show cache immediately, refetch when missing or over an hour
    // old; manual refresh always forces. Token-aware via
    // GitHubRelease.fetchReleases (v26).
    struct GitHubHomeItem {
        // Custom v28: keep ALL fetched releases so the home section
        // can expand inline like other sources.
        var releases: [GitHubRelease] = []
        var isLoading = false
        var error: String?
        var release: GitHubRelease? {
            releases.first { !$0.assets.isEmpty } ?? releases.first
        }
    }
    @Published private(set) var githubHome: [String: GitHubHomeItem] = [:]
    private let githubLastRefreshKey = "LCGitHubHomeLastRefresh"

    func loadGitHubHomeIfNeeded() {
        for repo in githubRepos where githubHome[repo] == nil {
            if let cached = loadGitHubCache(repo: repo) {
                githubHome[repo] = GitHubHomeItem(releases: cached)
            }
        }
        let last = UserDefaults.standard.object(forKey: githubLastRefreshKey) as? Date
        let stale = last.map { Date().timeIntervalSince($0) > 3600 } ?? true
        let missing = githubRepos.contains { githubHome[$0]?.releases.isEmpty ?? true }
        if stale || missing {
            Task { await refreshGitHubHome() }
        }
    }

    func refreshGitHubHome() async {
        for repo in githubRepos {
            await refreshGitHubRepo(repo)
        }
        UserDefaults.standard.set(Date(), forKey: githubLastRefreshKey)
    }

    func refreshGitHubRepo(_ repo: String) async {
        var item = githubHome[repo] ?? GitHubHomeItem()
        item.isLoading = item.releases.isEmpty
        item.error = nil
        githubHome[repo] = item
        do {
            let releases = try await GitHubRelease.fetchReleases(repo: repo)
            githubHome[repo] = GitHubHomeItem(releases: releases)
            if let data = try? JSONEncoder().encode(releases) {
                storeGitHubCache(data, repo: repo)
            }
        } catch {
            var failed = githubHome[repo] ?? GitHubHomeItem()
            failed.isLoading = false
            if failed.releases.isEmpty {
                failed.error = error.localizedDescription
            }
            githubHome[repo] = failed
        }
    }

    private func githubCacheURL(repo: String) -> URL? {
        guard let dir = ensureCacheDirectory() else { return nil }
        let name = repo.replacingOccurrences(of: "/", with: "_") + ".github.json"
        return dir.appendingPathComponent(name)
    }

    private func loadGitHubCache(repo: String) -> [GitHubRelease]? {
        guard let url = githubCacheURL(repo: repo),
              let data = try? Data(contentsOf: url) else { return nil }
        if let all = try? JSONDecoder().decode([GitHubRelease].self, from: data) {
            return all
        }
        // v27 cache held only the latest release.
        if let single = try? JSONDecoder().decode(GitHubRelease.self, from: data) {
            return [single]
        }
        return nil
    }

    private func storeGitHubCache(_ data: Data, repo: String) {
        guard let url = githubCacheURL(repo: repo) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func normalizeGitHubRepo(_ rawValue: String) -> String? {
        var value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasSuffix(".git") {
            value = String(value.dropLast(4))
        }
        if let url = URL(string: value), let host = url.host, host.contains("github.com") {
            let parts = url.pathComponents.filter { $0 != "/" }
            guard parts.count >= 2 else { return nil }
            return "\(parts[0])/\(parts[1])"
        }
        let parts = value.split(separator: "/").map(String.init)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              !value.contains(" "), !value.contains("://") else {
            return nil
        }
        return "\(parts[0])/\(parts[1])"
    }

    private let cacheDirectoryName = "AltStoreSourceCache"
    private var hasLoadedSources = false
    
    // Custom v25: stale-while-revalidate. Show disk cache
    // immediately; only refetch on open when a source has no
    // cache or the last refresh is over an hour old. Manual
    // refresh buttons always force a refetch.
    private let lastRefreshDefaultsKey = "LCAltStoreSourcesLastRefresh"
    private var lastRefreshDate: Date? {
        get { UserDefaults.standard.object(forKey: lastRefreshDefaultsKey) as? Date }
        set { UserDefaults.standard.set(newValue, forKey: lastRefreshDefaultsKey) }
    }

    func loadSourcesIfNeeded() {
        guard !hasLoadedSources else { return }
        hasLoadedSources = true
        loadStoredSources()
        let missingCache = sources.contains { $0.source == nil }
        let stale = lastRefreshDate.map { Date().timeIntervalSince($0) > 3600 } ?? true
        if missingCache || stale {
            Task {
                await refreshAllSources()
            }
        }
    }
    
    func addSource(from rawValue: String) async -> String? {
        guard let normalizedURL = normalizeSourceURL(from: rawValue) else {
            return "lc.sources.error.invalidUrl".loc
        }
        
        if sources.contains(where: { $0.url == normalizedURL }) {
            return "lc.sources.error.duplicate".loc
        }
        
        sources.append(SourceItem(url: normalizedURL, isLoading: true))
        persistSources()
        await refreshSource(url: normalizedURL)
        return nil
    }
    
    func removeSource(_ item: SourceItem) {
        sources.removeAll { $0.id == item.id }
        persistSources()
        removeCache(for: item.url)
    }
    
    func refreshSource(_ item: SourceItem) async {
        await refreshSource(url: item.url)
    }
    
    func refreshAllSources() async {
        if sources.isEmpty {
            await refreshGitHubHome()
            return
        }
        isRefreshingAll = true
        for url in sources.map({ $0.url }) {
            await refreshSource(url: url)
        }
        await refreshGitHubHome()
        isRefreshingAll = false
        lastRefreshDate = Date()
    }
    
    private func refreshSource(url: URL) async {
        guard let index = sources.firstIndex(where: { $0.url == url }) else {
            return
        }
        // Custom v25: no loading flash when cached content is
        // already on screen; refresh silently behind it.
        sources[index].isLoading = sources[index].source == nil
        sources[index].error = nil
        let previousData = cachedData(for: url)
        do {
            let (source, data) = try await AltStoreSourceLoader.load(from: url)
            guard let sourceIndex = sources.firstIndex(where: { $0.url == url }) else {
                return
            }
            if let previousData, previousData == data {
                sources[sourceIndex].isLoading = false
                return
            }
            sources[sourceIndex].source = source
            sources[sourceIndex].isLoading = false
            storeCache(data, for: url)
        } catch {
            if let sourceIndex = sources.firstIndex(where: { $0.url == url }) {
                if sources[sourceIndex].source == nil {
                    sources[sourceIndex].error = error.localizedDescription
                }
                sources[sourceIndex].isLoading = false
            }
        }
    }
    
    private func loadStoredSources() {
        let defaults = UserDefaults.standard
        disabledSourceURLs = Set(defaults.array(forKey: disabledDefaultsKey) as? [String] ?? [])
        githubRepos = defaults.array(forKey: githubReposDefaultsKey) as? [String] ?? []
        hiddenGitHubRepos = Set(defaults.array(forKey: hiddenGitHubReposDefaultsKey) as? [String] ?? [])
        githubRepoRemarks = defaults.dictionary(forKey: githubRepoRemarksDefaultsKey) as? [String: String] ?? [:]
        let stored = defaults.array(forKey: defaultsKey) as? [String] ?? []
        let urls = stored.compactMap { URL(string: $0) }
        self.sources = urls.map { SourceItem(url: $0, isLoading: false) }
        for index in sources.indices {
            let url = sources[index].url
            if let data = cachedData(for: url),
               let cachedSource = try? AltStoreSourceLoader.decode(from: data, baseURL: url) {
                sources[index].source = cachedSource
            }
        }
    }
    
    private func persistSources() {
        let urls = sources.map { $0.url.absoluteString }
        UserDefaults.standard.set(urls, forKey: defaultsKey)
    }
    
    private func normalizeSourceURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed)
        }
        if let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty {
            return url
        }
        if let httpsURL = URL(string: "https://\(trimmed)") {
            return httpsURL
        }
        return nil
    }
}

private extension AltStoreSourcesViewModel {
    func cachedData(for url: URL) -> Data? {
        guard let fileURL = cacheFileURL(for: url) else { return nil }
        return try? Data(contentsOf: fileURL)
    }
    
    func storeCache(_ data: Data, for url: URL) {
        guard let fileURL = cacheFileURL(for: url) else { return }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Ignore cache write errors
        }
    }
    
    func cacheFileURL(for url: URL) -> URL? {
        guard let directory = ensureCacheDirectory() else { return nil }
        let fileName = cacheFileName(for: url)
        return directory.appendingPathComponent(fileName)
    }
    
    func ensureCacheDirectory() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent(cacheDirectoryName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return directory
    }
    
    func cacheFileName(for url: URL) -> String {
        let data = Data(url.absoluteString.utf8)
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).json"
    }
    
    func removeCache(for url: URL) {
        guard let fileURL = cacheFileURL(for: url) else { return }
        do {
            try FileManager.default.removeItem(at: fileURL)
        } catch {
            // Ignore cache removal errors
        }
    }
}

enum AltStoreSourceLoader {
    static func load(from url: URL) async throws -> (AltStoreSource, Data) {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            throw NSError(domain: "AltStoreSource", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"])
        }
        let source = try decode(from: data, baseURL: url)
        return (source, data)
    }
    
    static func decode(from data: Data, baseURL: URL) throws -> AltStoreSource {
        // Custom v10: GitHub Store (HiWiki) is not an AltStore JSON source;
        // it ships a Nuxt devalue payload of GitHub repos. Parse rows into
        // apps that route through the GitHub releases flow.
        if baseURL.host == "git.hiwiki.org" {
            return try decodeHiWiki(from: data)
        }
        return try decodeSource(from: data, baseURL: baseURL)
    }

    static let hiWikiPayloadURL = URL(string: "https://git.hiwiki.org/zh-CN/platform/ios/_payload.json")!

    private static func decodeHiWiki(from data: Data) throws -> AltStoreSource {
        guard let table = try JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw NSError(domain: "AltStoreSource", code: 0, userInfo: [NSLocalizedDescriptionKey: "lc.sources.error.malformed".loc])
        }
        // Devalue: values live in a flat table; dict/array entries are
        // indices into it, -1 means undefined, ["ShallowReactive", idx]
        // wraps a value.
        // References are indices into the table (-1 = undefined); table
        // entries that are primitives are final values.
        func deref(_ value: Any?, depth: Int) -> Any? {
            guard depth < 16, let index = value as? Int,
                  index >= 0, index < table.count else { return nil }
            return resolveValue(table[index], depth: depth + 1)
        }
        func resolveValue(_ value: Any, depth: Int) -> Any? {
            guard depth < 16 else { return nil }
            if let array = value as? [Any] {
                if array.count == 2, let tag = array.first as? String,
                   tag == "ShallowReactive" || tag == "Reactive" {
                    return deref(array[1], depth: depth + 1)
                }
                return array.map { deref($0, depth: depth + 1) as Any }
            }
            if let dict = value as? [String: Any] {
                var out: [String: Any] = [:]
                for (key, raw) in dict {
                    if let resolved = deref(raw, depth: depth + 1) {
                        out[key] = resolved
                    }
                }
                return out
            }
            return value
        }
        guard let first = table.first,
              let root = resolveValue(first, depth: 0) as? [String: Any],
              let dataDict = root["data"] as? [String: Any],
              let slice = dataDict.values.first(where: { ($0 as? [String: Any])?["rows"] != nil }) as? [String: Any],
              let rows = slice["rows"] as? [Any] else {
            throw NSError(domain: "AltStoreSource", code: 0, userInfo: [NSLocalizedDescriptionKey: "lc.sources.error.malformed".loc])
        }
        var apps: [AltStoreSourceApp] = []
        for rawRow in rows {
            guard let row = rawRow as? [String: Any],
                  let owner = row["owner"] as? String,
                  let repo = row["repo"] as? String else {
                continue
            }
            let stars = (row["starCount"] as? NSNumber)?.intValue ?? 0
            let tag = row["latestTag"] as? String ?? ""
            func rowString(_ keys: [String]) -> String? {
                for key in keys {
                    if let value = row[key] as? String, !value.isEmpty { return value }
                }
                return nil
            }
            func rowInt64(_ keys: [String]) -> Int64? {
                for key in keys {
                    if let value = (row[key] as? NSNumber)?.int64Value, value > 0 { return value }
                }
                return nil
            }
            let rowBundleId = rowString(["bundleId", "bundleIdentifier", "bundleID"])
            let rowCategory = rowString(["category", "categoryName", "type"])
            let rowSize = rowInt64(["size", "fileSize", "ipaSize", "downloadSize"])
            let rowDate = parseDate(rowString(["publishedAt", "releaseDate", "updatedAt", "latestReleaseDate", "versionDate", "date"]))
            var subtitleParts: [String] = [owner]
            if stars > 0 { subtitleParts.append("★ \(stars)") }
            if !tag.isEmpty { subtitleParts.append(tag) }
            apps.append(AltStoreSourceApp(
                name: repo,
                bundleIdentifier: rowBundleId ?? "\(owner)/\(repo)",
                developerName: owner,
                subtitle: subtitleParts.joined(separator: " · "),
                description: row["description"] as? String,
                iconURL: URL(string: "https://github.com/\(owner).png?size=120"),
                tintColor: nil,
                screenshots: [],
                versions: [],
                latestVersion: nil,
                isBeta: false,
                githubRepo: "\(owner)/\(repo)",
                category: rowCategory,
                starCount: stars > 0 ? stars : nil,
                latestTag: tag.isEmpty ? nil : tag,
                publishedDate: rowDate,
                fileSize: rowSize
            ))
        }
        return AltStoreSource(
            name: "GitHub Store",
            identifier: "git.hiwiki.org",
            subtitle: "HiWiki 开源应用商店".loc,
            description: nil,
            iconURL: URL(string: "https://git.hiwiki.org/favicon.ico"),
            headerURL: nil,
            tintColor: nil,
            website: URL(string: "https://git.hiwiki.org/zh-CN/platform/ios"),
            apps: apps
        )
    }
    
    private static func decodeSource(from data: Data, baseURL: URL) throws -> AltStoreSource {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom({ decoder in
            let container = try decoder.singleValueContainer()
            let rawValue = try container.decode(String.self)
            if let isoDate = ISO8601DateFormatter().date(from: rawValue) {
                return isoDate
            }
            let shortFormatter = DateFormatter()
            shortFormatter.dateFormat = "yyyy-MM-dd"
            if let shortDate = shortFormatter.date(from: rawValue) {
                return shortDate
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date format: \(rawValue)")
        })
        
        let response = try decoder.decode(AltStoreSourceResponse.self, from: data)
        guard let name = response.name else {
            throw NSError(domain: "AltStoreSource", code: 0, userInfo: [NSLocalizedDescriptionKey: "lc.sources.error.malformed".loc])
        }
        let apps = (response.apps ?? []).compactMap { appResponse in
            buildApp(from: appResponse, baseURL: baseURL, fallbackTint: response.tintColor)
        }
        return AltStoreSource(
            name: name,
            identifier: response.identifier,
            subtitle: response.subtitle,
            description: response.description,
            iconURL: url(for: response.iconURL, baseURL: baseURL),
            headerURL: url(for: response.headerURL, baseURL: baseURL),
            tintColor: color(from: response.tintColor),
            website: url(for: response.website, baseURL: baseURL),
            apps: apps
        )
    }
    
    private static func buildApp(from response: AltStoreSourceAppResponse, baseURL: URL, fallbackTint: String?) -> AltStoreSourceApp? {
        guard let name = response.name,
              let bundleIdentifier = response.bundleIdentifier else {
            return nil
        }
        
        let versions = buildVersions(from: response, baseURL: baseURL)
        let latest = versions.first ?? buildLegacyVersion(from: response, baseURL: baseURL)
        
        return AltStoreSourceApp(
            name: name,
            bundleIdentifier: bundleIdentifier,
            developerName: response.developerName,
            subtitle: response.subtitle,
            description: response.localizedDescription,
            versionDescription: response.versionDescription ?? latest?.localizedDescription,
            iconURL: url(for: response.iconURL, baseURL: baseURL),
            tintColor: color(from: response.tintColor ?? fallbackTint),
            screenshots: (response.screenshotURLs ?? []).compactMap { url(for: $0, baseURL: baseURL) },
            versions: versions,
            latestVersion: latest,
            isBeta: response.beta ?? false,
            category: response.category,
            publishedDate: latest?.releaseDate,
            fileSize: response.size ?? latest?.size
        )
    }
    
    private static func buildVersions(from response: AltStoreSourceAppResponse, baseURL: URL) -> [AltStoreSourceAppVersion] {
        guard let versions = response.versions else { return [] }
        return versions.compactMap { version in
            guard let versionString = version.version,
                  let downloadURLString = version.downloadURL,
                  let downloadURL = url(for: downloadURLString, baseURL: baseURL) else {
                return nil
            }
            return AltStoreSourceAppVersion(
                version: versionString,
                buildVersion: version.buildVersion,
                releaseDate: parseDate(version.date),
                localizedDescription: version.localizedDescription,
                downloadURL: downloadURL,
                size: version.size
            )
        }
    }
    
    private static func buildLegacyVersion(from response: AltStoreSourceAppResponse, baseURL: URL) -> AltStoreSourceAppVersion? {
        guard let versionString = response.version,
              let downloadURLString = response.downloadURL,
              let downloadURL = url(for: downloadURLString, baseURL: baseURL) else {
            return nil
        }
        return AltStoreSourceAppVersion(
            version: versionString,
            buildVersion: nil,
            releaseDate: parseDate(response.versionDate),
            localizedDescription: response.versionDescription ?? response.localizedDescription,
            downloadURL: downloadURL,
            size: nil
        )
    }
    
    private static func parseDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        if let isoDate = ISO8601DateFormatter().date(from: value) {
            return isoDate
        }
        let shortFormatter = DateFormatter()
        shortFormatter.dateFormat = "yyyy-MM-dd"
        return shortFormatter.date(from: value)
    }
    
    private static func url(for string: String?, baseURL: URL) -> URL? {
        guard let string = string, !string.isEmpty else { return nil }
        if let absoluteURL = URL(string: string), absoluteURL.scheme != nil {
            return absoluteURL
        }
        return URL(string: string, relativeTo: baseURL)?.absoluteURL
    }
    
    private static func color(from hex: String?) -> Color? {
        guard let hex = hex else { return nil }
        return Color(hexString: hex)
    }
}

private extension Color {
    init?(hexString: String) {
        var cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.replacingOccurrences(of: "#", with: "")
        
        if cleaned.count == 3 {
            var expanded = ""
            for character in cleaned {
                expanded.append(character)
                expanded.append(character)
            }
            cleaned = expanded
        }
        
        if cleaned.count == 6 {
            cleaned.append("FF")
        }
        
        guard cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        
        let red = Double((value & 0xFF00_0000) >> 24) / 255.0
        let green = Double((value & 0x00FF_0000) >> 16) / 255.0
        let blue = Double((value & 0x0000_FF00) >> 8) / 255.0
        let alpha = Double(value & 0x0000_00FF) / 255.0
        
        self = Color(red: red, green: green, blue: blue, opacity: alpha)
    }
}

struct LCSourcesView: View {
    // Custom v10: store opens as a sheet from the container page.
    var showsCloseButton = false
    var initialDeepLink: URL? = nil

    @ObservedObject private var viewModel = AltStoreSourcesViewModel.shared
    @State private var errorMessage: String?
    @State private var sourcePendingRemoval: AltStoreSourcesViewModel.SourceItem?
    @ObservedObject public var searchContext: SearchContext = SearchContext()
    @State private var expandedSources: Set<URL> = []
    @State private var isManagingSources = false
    @State private var selectedSourceURL: URL? = nil
    @State private var selectedGitHubRepo: String? = nil
    @State private var githubRepoToOpen: String? = nil
    @State private var expandedGitHubRepos: Set<String> = []

    @EnvironmentObject private var sharedModel : SharedModel
    @Environment(\.dismiss) private var dismiss

    @State private var isViewAppeared = false

    private var visibleSources: [AltStoreSourcesViewModel.SourceItem] {
        // Custom v27: a selected GitHub repo chip shows only that
        // repo's section, no AltStore sources.
        guard selectedGitHubRepo == nil else { return [] }
        return viewModel.sources.filter { item in
            viewModel.isEnabled(item)
                && (selectedSourceURL == nil || selectedSourceURL == item.url)
        }
    }

    // Custom v27: GitHub repos shown on the store home (all of
    // them on 全部源, just the picked one on its chip), filtered
    // by the search query like source apps.
    private var visibleGitHubRepos: [String] {
        guard selectedSourceURL == nil else { return [] }
        let shown = viewModel.githubRepos.filter { viewModel.isGitHubRepoVisible($0) }
        let repos = selectedGitHubRepo.flatMap { shown.contains($0) ? [$0] : nil } ?? shown
        let query = searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return repos }
        return repos.filter { $0.lowercased().contains(query.lowercased()) }
    }
    
    var body: some View {
        NavigationView {
            Group {
                if viewModel.sources.isEmpty && viewModel.githubRepos.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "link.badge.plus")
                            .font(.system(size: 48))
                            .foregroundColor(.secondary)
                        Text("lc.sources.empty".loc)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else {
                    VStack(spacing: 0) {
                        sourceChipsRow
                        ScrollView {
                        LazyVStack(spacing: 16) {
                            ForEach(visibleSources, id: \.id) { item in
                                let apps = filteredApps(for: item)
                                AltStoreSourceSectionView(
                                    item: item,
                                    filteredApps: apps,
                                    isFiltering: isFiltering,
                                    isExpanded: expandedSources.contains(item.id),
                                    onRefresh: { Task { await viewModel.refreshSource(item) } },
                                    onInstall: install(app:),
                                    onRemove: { sourcePendingRemoval = item },
                                    toggleExpanded: { toggleExpansion(for: item.id) }
                                )
                                .padding(.horizontal)
                                .animation(.easeInOut, value: apps.count)
                            }
                            
                            // Custom v27: GitHub repo sections on home.
                            ForEach(visibleGitHubRepos, id: \.self) { repo in
                                LCGitHubHomeSectionView(
                                    repo: repo,
                                    displayName: viewModel.gitHubRepoDisplayName(repo),
                                    item: viewModel.githubHome[repo],
                                    isExpanded: expandedGitHubRepos.contains(repo) || selectedGitHubRepo == repo,
                                    onRefresh: { Task { await viewModel.refreshGitHubRepo(repo) } },
                                    onOpen: { githubRepoToOpen = repo },
                                    onInstallChosen: { dismiss() },
                                    toggleExpanded: {
                                        if expandedGitHubRepos.contains(repo) {
                                            expandedGitHubRepos.remove(repo)
                                        } else {
                                            expandedGitHubRepos.insert(repo)
                                        }
                                    }
                                )
                                .padding(.horizontal)
                            }

                            if totalFilteredAppCount == 0 && visibleGitHubRepos.isEmpty {
                                VStack(spacing: 8) {
                                    Text("lc.sources.section.noApps".loc)
                                        .foregroundStyle(.gray)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 160, alignment: .center)
                                .padding(.horizontal)
                            }
                        }
                        .padding(.vertical)
                        }
                    }
                }
            }
            .navigationTitle("商店".loc)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if viewModel.isRefreshingAll {
                        ProgressView()
                    } else {
                        Button("lc.sources.refreshAll".loc, systemImage: "arrow.clockwise") {
                            Task { await viewModel.refreshAllSources() }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 16) {
                        Button("lc.sources.addSource".loc, systemImage: "plus") {
                            isManagingSources = true
                        }
                        if showsCloseButton {
                            Button("lc.common.close".loc) {
                                dismiss()
                            }
                        }
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .alert("lc.common.error".loc, isPresented: Binding<Bool>(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } })
        ) {
            Button("lc.common.ok".loc, role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("lc.sources.removeConfirmation.title".loc, isPresented: Binding(
            get: { sourcePendingRemoval != nil },
            set: { if !$0 { sourcePendingRemoval = nil } })
        ) {
            Button("lc.common.remove".loc, role: .destructive) {
                if let sourcePendingRemoval {
                    viewModel.removeSource(sourcePendingRemoval)
                }
                sourcePendingRemoval = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                sourcePendingRemoval = nil
            }
        } message: {
            if let name = sourcePendingRemoval?.displayName {
                Text("lc.sources.removeConfirmation.message %@".localizeWithFormat(name))
            } else {
                Text("lc.sources.removeConfirmation.message %@".localizeWithFormat(""))
            }
        }
        .sheet(isPresented: $isManagingSources) {
            if #available(iOS 16.0, *) {
                ManageSourcesSheet(
                    viewModel: viewModel,
                    isPresented: $isManagingSources,
                    onAdd: { rawValue in
                        await handleAddSource(rawValue)
                    }
                )
                .presentationDetents([.large])
            } else {
                ManageSourcesSheet(
                    viewModel: viewModel,
                    isPresented: $isManagingSources,
                    onAdd: { rawValue in
                        await handleAddSource(rawValue)
                    }
                )
            }
        }
        .sheet(item: Binding(
            get: { githubRepoToOpen.map { GitHubRepoSelection(repo: $0) } },
            set: { githubRepoToOpen = $0?.repo }
        )) { selection in
            LCGitHubReleasesView(repo: selection.repo) {
                // Install chosen: close store, container page installs.
                githubRepoToOpen = nil
                dismiss()
            }
        }
        .searchable(text: $searchContext.query, placement: .navigationBarDrawer(displayMode: .always))

        .onAppear {
            viewModel.loadSourcesIfNeeded()
            viewModel.loadGitHubHomeIfNeeded()
            if !isViewAppeared {
                isViewAppeared = true
                if let initialDeepLink {
                    handleURL(url: initialDeepLink)
                }
            }
        }
        .onChange(of: viewModel.sources) { newSources in
            let newSet = Set(newSources.map { $0.id })
            expandedSources = expandedSources.intersection(newSet)
        }
    }

    // Custom v10: 全部源 / 单源 filter chips.
    private var sourceChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                LCCategoryChip(title: "全部源".loc,
                               selected: selectedSourceURL == nil && selectedGitHubRepo == nil) {
                    selectedSourceURL = nil
                    selectedGitHubRepo = nil
                }
                ForEach(viewModel.sources.filter { viewModel.isEnabled($0) }, id: \.id) { item in
                    LCCategoryChip(title: item.source?.name ?? item.displayName,
                                   selected: selectedSourceURL == item.url) {
                        selectedGitHubRepo = nil
                        selectedSourceURL = selectedSourceURL == item.url ? nil : item.url
                        expandedSources.insert(item.id)
                    }
                }
                // Custom v27: one chip per added GitHub repo.
                ForEach(viewModel.githubRepos.filter { viewModel.isGitHubRepoVisible($0) }, id: \.self) { repo in
                    LCCategoryChip(title: viewModel.gitHubRepoDisplayName(repo),
                                   selected: selectedGitHubRepo == repo) {
                        selectedSourceURL = nil
                        selectedGitHubRepo = selectedGitHubRepo == repo ? nil : repo
                        expandedGitHubRepos.insert(repo)
                    }
                }
                Button {
                    isManagingSources = true
                } label: {
                    Label("应用源管理".loc, systemImage: "slider.horizontal.3")
                        .font(.system(size: 14))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(Color(uiColor: UIColor.secondarySystemBackground)))
                        .foregroundColor(Color(uiColor: UIColor.label))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }
    
    private var isFiltering: Bool {
        !searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    
    private var totalFilteredAppCount: Int {
        visibleSources.reduce(0) { partialResult, item in
            partialResult + filteredApps(for: item).count
        }
    }
    
    private func filteredApps(for item: AltStoreSourcesViewModel.SourceItem) -> [AltStoreSourceApp] {
        guard let source = item.source else { return [] }
        let query = searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return source.apps
        }
        return source.apps.filter { app in
            let lower = query.lowercased()
            if app.name.lowercased().contains(lower) {
                return true
            }
            if app.bundleIdentifier.lowercased().contains(lower) {
                return true
            }
            if let developer = app.developerName?.lowercased(), developer.contains(lower) {
                return true
            }
            if let subtitle = app.subtitle?.lowercased(), subtitle.contains(lower) {
                return true
            }
            return false
        }
    }
    
    @MainActor
    private func handleAddSource(_ rawValue: String) async -> Bool {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let error = await viewModel.addSource(from: trimmed)
        if let error {
            errorMessage = error
            return false
        }
        return true
    }
    
    @MainActor
    private func install(app: AltStoreSourceApp) {
        // Custom v10: GitHub Store entries go through the releases flow.
        if let repo = app.githubRepo {
            githubRepoToOpen = repo
            return
        }
        guard let downloadURL = app.latestVersion?.downloadURL else {
            errorMessage = "lc.sources.error.missingDownload".loc
            return
        }
        dismiss()
        withAnimation {
            DataManager.shared.model.selectedTab = .apps
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(name: NSNotification.InstallAppNotification, object: ["url": downloadURL])
        }
    }
    
    private func toggleExpansion(for id: URL) {
        withAnimation(.easeInOut) {
            if expandedSources.contains(id) {
                expandedSources.remove(id)
            } else {
                expandedSources.insert(id)
            }
        }
    }
    
    func handleURL(url : URL) {
        if url.host == "source" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var sourceUrl : String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "url", let installUrl1 = queryItem.value {
                        sourceUrl = installUrl1
                    }
                }
                if let sourceUrl {
                    Task { await handleAddSource(sourceUrl) }
                }
            }
        }
    }
}

private struct ManageSourcesSheet: View {
    @ObservedObject var viewModel: AltStoreSourcesViewModel
    @Binding var isPresented: Bool
    let onAdd: (String) async -> Bool
    
    @State private var manualSourceValue = ""
    @State private var isAddingManual = false
    @State private var sourcePendingRemoval: AltStoreSourcesViewModel.SourceItem?
    @FocusState private var isManualFieldFocused: Bool
    // Custom v10
    @State private var githubRepoValue = ""
    @State private var githubError: String? = nil
    @State private var githubRepoToOpen: String? = nil
    // Custom V7: remark editing.
    @State private var remarkRepo: String? = nil
    @State private var remarkValue = ""
    @State private var addingRecommendedURL: String? = nil
    // Custom v26: GitHub token setting.
    @State private var githubTokenValue = ""
    @State private var githubTokenSaved = LCGitHubTokenStore.token != nil
    @State private var githubQuotaText: String? = nil
    @State private var githubTokenBusy = false
    @State private var githubTokenError: String? = nil
    @State private var githubTokenExpanded = false

    /// Gnoix's recommended sources (verified live 2026-12-14), shown in
    /// 热门推荐 only — tap 添加 to subscribe. Flycast omitted (404 dead).
    static let recommendedSources: [(name: String, subtitle: String, url: String)] = [
        ("GitHub Store", "HiWiki 开源应用商店", "https://git.hiwiki.org/zh-CN/platform/ios/_payload.json"),
        ("AltGallery", "社区开源精品源", "https://raw.githubusercontent.com/bebound/AltGallery/master/all-apps.json"),
        ("CyPwn IPA Library", "顶级修改与破解库", "https://ipa.cypwn.xyz/cypwn.json"),
        ("Quantum Source++", "量子源++", "https://raw.githubusercontent.com/QuarkSources/quarksources.github.io/main/dist/quantumsource++.min.json"),
        ("UTM Repository", "UTM 虚拟机官方源", "https://alt.getutm.app"),
        ("SideStore Team Picks", "社区精选经典应用源", "https://community-apps.sidestore.io/sidecommunity.json"),
        ("AltStore", "AltStore 官方应用源", "https://apps.altstore.io"),
        ("Epic Games", "Epic Games 官方大作源", "https://content-download-egs.distro.on.epicgames.com/iOS/altstore/source.json"),
    ]
    
    var body: some View {
        NavigationView {
            List {
                // Custom v26: manual add + GitHub repo add on top.
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("https://example.com/source.json", text: $manualSourceValue)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                            .focused($isManualFieldFocused)

                        Button {
                            attemptManualAdd()
                        } label: {
                            if isAddingManual {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text("lc.sources.addSource".loc)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(manualSourceValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingManual)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("lc.sources.manage.manual".loc)
                }

                // Custom v10/v26: GitHub repository sources + token.
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("owner/repo 或 GitHub 仓库链接".loc, text: $githubRepoValue)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        Button {
                            githubError = viewModel.addGitHubRepo(from: githubRepoValue)
                            if githubError == nil {
                                githubRepoValue = ""
                            }
                        } label: {
                            Text("添加 GitHub 仓库源".loc)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(githubRepoValue.trimmingCharacters(in: .whitespaces).isEmpty)
                        if let githubError {
                            Text(githubError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(.vertical, 4)

                    // Custom v26: GitHub token (rate-limit quota).
                    VStack(alignment: .leading, spacing: 10) {
                        // Custom v35: whole token block collapsible;
                        // borderless styles below keep each button's
                        // hit area separate inside the List row.
                        Button {
                            withAnimation { githubTokenExpanded.toggle() }
                        } label: {
                            HStack {
                                Label("GitHub 令牌".loc, systemImage: "key")
                                    .font(.headline)
                                Spacer()
                                Text(githubTokenSaved ? "已填写".loc : "未填写令牌".loc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Image(systemName: githubTokenExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        if githubTokenExpanded {
                        Text("不填令牌时，GitHub 按 IP 地址限流，每小时 60 次 API 请求，同一网络下的所有人共用这个配额。填了令牌后按你的账号算，每小时 5000 次。只读公开仓库的话，不勾选任何权限范围的令牌就够了。令牌只存在本机钥匙串。".loc)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        // Custom v35: plain Button, not Link — a Link
                        // inside a List row makes the whole card tap
                        // open the browser.
                        Button {
                            if let url = URL(string: "https://github.com/settings/tokens/new?description=LiveContainer&scopes=") {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Label("在 GitHub 上创建令牌".loc, systemImage: "safari")
                                .font(.callout)
                        }
                        .buttonStyle(.borderless)
                        SecureField("ghp_…", text: $githubTokenValue)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        HStack(spacing: 12) {
                            Button {
                                saveAndVerifyGitHubToken()
                            } label: {
                                if githubTokenBusy {
                                    ProgressView()
                                } else {
                                    Text("保存并验证".loc)
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(githubTokenValue.trimmingCharacters(in: .whitespaces).isEmpty || githubTokenBusy)
                            if githubTokenSaved {
                                Button("清除令牌".loc, role: .destructive) {
                                    LCGitHubTokenStore.delete()
                                    githubTokenSaved = false
                                    githubTokenValue = ""
                                    githubQuotaText = nil
                                    githubTokenError = nil
                                }
                                .buttonStyle(.bordered)
                            }
                            Spacer()
                            Button("查看当前配额".loc) {
                                refreshGitHubQuota()
                            }
                            .buttonStyle(.borderless)
                            .font(.callout)
                            .disabled(githubTokenBusy)
                        }
                        if let githubQuotaText {
                            Text(githubQuotaText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let githubTokenError {
                            Text(githubTokenError)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("GitHub 仓库源".loc)
                } footer: {
                    Text("下载发行版里的 IPA，选安装进容器或导出保存。".loc)
                }

                // Custom v26: subscribed sources, GitHub repos included
                // in the same list instead of the add section.
                Section {
                    if viewModel.sources.isEmpty && viewModel.githubRepos.isEmpty {
                        Text("lc.sources.empty".loc)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.sources, id: \.id) { item in
                            HStack(alignment: .top, spacing: 12) {
                                SourceIconView(url: resolvedIconURL(for: item))
                                    .frame(width: 36, height: 36)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.displayName)
                                        .bold()
                                    Text(item.url.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { viewModel.isEnabled(item) },
                                    set: { viewModel.setEnabled($0, for: item) }
                                ))
                                .labelsHidden()
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    sourcePendingRemoval = item
                                } label: {
                                    Label("lc.sources.removeSource".loc, systemImage: "trash")
                                }
                            }
                        }
                        .onMove { viewModel.moveSources(fromOffsets: $0, toOffset: $1) }
                    }
                } header: {
                    Text("lc.sources.manage.current".loc)
                }

                // Custom v36: GitHub repos in their OWN section —
                // a second ForEach+onMove inside the sources
                // section never got drag handles on device, so
                // repos could not be reordered. Own section =
                // drag reorder works; 显示开关 hides a repo from
                // the store home without removing it.
                if !viewModel.githubRepos.isEmpty {
                    Section {
                        ForEach(viewModel.githubRepos, id: \.self) { repo in
                            HStack(alignment: .center, spacing: 12) {
                                Image(systemName: "chevron.left.forwardslash.chevron.right")
                                    .frame(width: 36, height: 36)
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(viewModel.gitHubRepoDisplayName(repo))
                                        .bold()
                                        .lineLimit(1)
                                    Text(viewModel.gitHubRepoDisplayName(repo) == repo ? "GitHub 仓库源".loc : repo)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("发行版".loc) {
                                    githubRepoToOpen = repo
                                }
                                .buttonStyle(.bordered)
                                .font(.caption)
                                Toggle("", isOn: Binding(
                                    get: { viewModel.isGitHubRepoVisible(repo) },
                                    set: { viewModel.setGitHubRepoVisible($0, repo: repo) }
                                ))
                                .labelsHidden()
                                .accessibilityLabel("在商店显示".loc)
                            }
                            .swipeActions(edge: .leading) {
                                Button {
                                    remarkValue = viewModel.githubRepoRemarks[repo] ?? ""
                                    remarkRepo = repo
                                } label: {
                                    Label("备注".loc, systemImage: "pencil")
                                }
                                .tint(.orange)
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    viewModel.removeGitHubRepo(repo)
                                } label: {
                                    Label("lc.sources.removeSource".loc, systemImage: "trash")
                                }
                            }
                            .contextMenu {
                                Button {
                                    remarkValue = viewModel.githubRepoRemarks[repo] ?? ""
                                    remarkRepo = repo
                                } label: {
                                    Label("改备注".loc, systemImage: "pencil")
                                }
                            }
                        }
                        .onMove { viewModel.moveGitHubRepos(fromOffsets: $0, toOffset: $1) }
                    } header: {
                        Text("GitHub 仓库源".loc)
                    } footer: {
                        Text("点右上角「编辑」拖动排序；左滑或长按改备注；开关关掉的仓库不在商店首页显示。".loc)
                    }
                }

                // Custom v10: recommended sources, tap 添加 to subscribe.
                Section {
                    ForEach(Self.recommendedSources, id: \.url) { recommended in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(recommended.name)
                                    .bold()
                                Text(recommended.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if viewModel.sources.contains(where: { $0.url.absoluteString == recommended.url }) {
                                Text("已添加".loc)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if addingRecommendedURL == recommended.url {
                                ProgressView()
                            } else {
                                Button("添加".loc) {
                                    addingRecommendedURL = recommended.url
                                    Task {
                                        _ = await onAdd(recommended.url)
                                        addingRecommendedURL = nil
                                    }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                } header: {
                    Text("热门推荐源".loc)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("应用源管理".loc)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) {
                        isPresented = false
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                }
            }
        }
        .alert("改备注".loc, isPresented: Binding<Bool>(
            get: { remarkRepo != nil },
            set: { if !$0 { remarkRepo = nil } }
        )) {
            TextField("备注名（清空恢复仓库名）".loc, text: $remarkValue)
            Button("lc.common.cancel".loc, role: .cancel) {
                remarkRepo = nil
            }
            Button("保存".loc) {
                if let remarkRepo {
                    viewModel.setGitHubRepoRemark(remarkValue, repo: remarkRepo)
                }
                remarkRepo = nil
            }
        } message: {
            Text(remarkRepo ?? "")
        }
        .confirmationDialog(
            "lc.sources.removeConfirmation.title".loc,
            isPresented: Binding<Bool>(
                get: { sourcePendingRemoval != nil },
                set: { if !$0 { sourcePendingRemoval = nil } }
            ),
            presenting: sourcePendingRemoval
        ) { item in
            Button("lc.common.remove".loc, role: .destructive) {
                viewModel.removeSource(item)
                sourcePendingRemoval = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                sourcePendingRemoval = nil
            }
        } message: { item in
            Text("lc.sources.removeConfirmation.message %@".localizeWithFormat(item.displayName))
        }
        .sheet(item: Binding(
            get: { githubRepoToOpen.map { GitHubRepoSelection(repo: $0) } },
            set: { githubRepoToOpen = $0?.repo }
        )) { selection in
            LCGitHubReleasesView(repo: selection.repo) {
                githubRepoToOpen = nil
                isPresented = false
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
    
    private func resolvedIconURL(for item: AltStoreSourcesViewModel.SourceItem) -> URL? {
        if let icon = item.primaryIconURL {
            return icon
        }
        if let existing = viewModel.sources.first(where: { $0.url == item.url }) {
            if let icon = existing.primaryIconURL {
                return icon
            }
        }
        return nil
    }
    
    private func saveAndVerifyGitHubToken() {
        let token = githubTokenValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !githubTokenBusy else { return }
        githubTokenBusy = true
        githubTokenError = nil
        Task {
            let previous = LCGitHubTokenStore.token
            LCGitHubTokenStore.save(token)
            do {
                let quota = try await LCGitHubTokenStore.fetchQuota()
                githubTokenSaved = true
                githubTokenValue = ""
                githubQuotaText = quotaDescription(quota)
            } catch {
                // Roll back so a bad token never replaces a working one.
                if let previous {
                    LCGitHubTokenStore.save(previous)
                } else {
                    LCGitHubTokenStore.delete()
                }
                githubTokenSaved = previous != nil
                githubTokenError = "令牌验证失败：".loc + error.localizedDescription
            }
            githubTokenBusy = false
        }
    }

    private func refreshGitHubQuota() {
        guard !githubTokenBusy else { return }
        githubTokenBusy = true
        githubTokenError = nil
        Task {
            do {
                let quota = try await LCGitHubTokenStore.fetchQuota()
                githubQuotaText = quotaDescription(quota)
            } catch {
                githubTokenError = error.localizedDescription
            }
            githubTokenBusy = false
        }
    }

    private func quotaDescription(_ quota: LCGitHubTokenStore.Quota) -> String {
        var text = (githubTokenSaved ? "已填令牌，按账号配额。".loc : "未填令牌，当前用的是按 IP 的匿名配额。".loc)
        text += "\n" + "本小时剩余：".loc + " \(quota.remaining) / \(quota.limit)"
        if let reset = quota.reset {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm"
            text += "\n" + "配额重置时间 ".loc + formatter.string(from: reset)
        }
        return text
    }

    private func attemptManualAdd() {
        let trimmed = manualSourceValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAddingManual else { return }
        isAddingManual = true
        Task {
            let success = await onAdd(trimmed)
            if success {
                manualSourceValue = ""
                isManualFieldFocused = false
            }
            isAddingManual = false
        }
    }
}

private struct AltStoreSourceSectionView: View {
    let item: AltStoreSourcesViewModel.SourceItem
    let filteredApps: [AltStoreSourceApp]
    let isFiltering: Bool
    let isExpanded: Bool
    let onRefresh: () -> Void
    let onInstall: (AltStoreSourceApp) -> Void
    let onRemove: () -> Void
    let toggleExpanded: () -> Void
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Button(action: toggleExpanded) {
                    HStack(spacing: 10) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(.secondary)
                        SourceIconView(url: item.primaryIconURL)
                            .frame(width: 36, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        Text(item.source?.name ?? item.displayName)
                            .font(.system(.title2).bold())
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                if item.isLoading {
                    ProgressView()
                } else {
                    Menu {
                        Button("lc.sources.refresh".loc, systemImage: "arrow.clockwise", action: onRefresh)
                        Button("lc.sources.removeSource".loc, systemImage: "trash", role: .destructive, action: onRemove)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .imageScale(.large)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            if let subtitle = item.source?.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if item.source == nil, let host = item.url.host {
                Text(host)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            
            if let error = item.error {
                VStack(alignment: .leading, spacing: 6) {
                    Text("lc.sources.section.error".loc)
                        .font(.subheadline)
                        .bold()
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("lc.sources.refresh".loc, action: onRefresh)
                        .font(.footnote)
                }
                .padding()
                .background(
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color(uiColor: UIColor.secondarySystemBackground))
                )
            } else if let source = item.source, isExpanded || isFiltering {
                VStack(spacing: 12) {
                    ForEach(filteredApps[0..<min(50, filteredApps.count)]) { app in
                        LCSourceAppBanner(app: app, source: source, installAction: onInstall)
                    }
                    if filteredApps.isEmpty {
                        if source.apps.isEmpty || isFiltering {
                            Text("lc.sources.section.noApps".loc)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if filteredApps.count > 50 {
                        Text("lc.sources.section.tooManyApps".loc)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if item.isLoading {
                ProgressView("lc.sources.loading".loc)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct LCSourceAppBanner: View {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    let installAction: (AltStoreSourceApp) -> Void
    @State private var showsDetail = false
    
    @AppStorage("dynamicColors") private var dynamicColors = true
    @Environment(\.colorScheme) var colorScheme
    
    private var primaryColor: Color {
        guard dynamicColors else { return Color("FontColor") }
        return app.tintColor ?? source.tintColor ?? Color("FontColor")
    }
    
    private var textColor: Color {
        _ = colorScheme == .dark // trigger refresh
        let color = dynamicColors ? primaryColor : Color("FontColor")
        return color.readableTextColor()
    }
    
    private var backgroundColor: Color {
        dynamicColors ? primaryColor.opacity(0.5) : Color("AppBannerBG")
    }
    
    private var metadataText: String {
        guard let latest = app.latestVersion else {
            return app.bundleIdentifier
        }
        if let build = latest.buildVersion, !build.isEmpty {
            return "\(latest.version) (\(build)) • \(app.bundleIdentifier)"
        }
        return "\(latest.version) • \(app.bundleIdentifier)"
    }
    
    private var subtitleText: String {
        if let subtitle = app.subtitle, !subtitle.isEmpty {
            return subtitle
        }
        if let developer = app.developerName, !developer.isEmpty {
            return developer
        }
        return ""
    }
    
    var body: some View {
        HStack {
            HStack(alignment: .center, spacing: 12) {
                SourceIconView(url: app.iconURL)
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 16)).bold()
                        if app.isBeta {
                            Text("lc.sources.badge.beta".loc.uppercased())
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.orange))
                        }
                    }
                    Text(metadataText)
                        .font(.system(size: 12))
                        .foregroundColor(textColor)
                        .lineLimit(1)
                    if !subtitleText.isEmpty {
                        Text(subtitleText)
                            .font(.system(size: 11))
                            .foregroundColor(textColor)
                            .lineLimit(1)
                    }
                }
            }
            .allowsHitTesting(false)
            Spacer()
            Button {
                installAction(app)
            } label: {
                Text(app.githubRepo != nil ? "获取".loc : "lc.common.install".loc)
                    .bold()
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .frame(height: 32)
                    .minimumScaleFactor(0.1)
            }
            .buttonStyle(BasicButtonStyle())
            .padding()
            .frame(idealWidth: 70)
            .frame(height: 32)
            .fixedSize()
            .background(
                Capsule().fill(dynamicColors ? primaryColor : Color("FontColor"))
            )
            .clipShape(Capsule())
        }
        .padding()
        .frame(height: 88)
        .background {
            RoundedRectangle(cornerSize: CGSize(width: 22, height: 22))
                .fill(backgroundColor)
        }
        .contentShape(RoundedRectangle(cornerRadius: 22))
        .onTapGesture { showsDetail = true }
        .sheet(isPresented: $showsDetail) {
            LCSourceAppDetailView(app: app, source: source, installAction: installAction)
        }
    }
}

// Custom v25: memory + disk cached remote image. AsyncImage
// refetched icons/screenshots on every store entry.
private final class LCCachedImageStore {
    static let shared = LCCachedImageStore()
    private let memory = NSCache<NSString, UIImage>()
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024,
                                   diskCapacity: 256 * 1024 * 1024)
        return URLSession(configuration: config)
    }()

    private func diskURL(for url: URL) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("AltStoreIconCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hex = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(hex)
    }

    func cachedImage(for url: URL) -> UIImage? {
        if let image = memory.object(forKey: url.absoluteString as NSString) {
            return image
        }
        if let file = diskURL(for: url), let data = try? Data(contentsOf: file),
           let image = UIImage(data: data) {
            memory.setObject(image, forKey: url.absoluteString as NSString)
            return image
        }
        return nil
    }

    func load(_ url: URL) async -> UIImage? {
        if let image = cachedImage(for: url) { return image }
        guard let (data, _) = try? await session.data(from: url),
              let image = UIImage(data: data) else { return nil }
        memory.setObject(image, forKey: url.absoluteString as NSString)
        if let file = diskURL(for: url) {
            try? data.write(to: file, options: .atomic)
        }
        return image
    }
}

private struct LCCachedRemoteImage<Placeholder: View>: View {
    let url: URL
    let contentMode: ContentMode
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            image = LCCachedImageStore.shared.cachedImage(for: url)
            if image == nil {
                image = await LCCachedImageStore.shared.load(url)
            }
        }
    }
}

private struct SourceIconView: View {
    let url: URL?

    var body: some View {
        if let url {
            LCCachedRemoteImage(url: url, contentMode: .fill) { placeholder }
        } else {
            placeholder
        }
    }
    
    private var placeholder: some View {
        Image("DefaultIcon")
            .resizable()
            .scaledToFill()
    }
}

// MARK: - Custom v12: app detail page + offline source translation

private struct LCSourceAppDetailView: View {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    let installAction: (AltStoreSourceApp) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .center, spacing: 14) {
                        SourceIconView(url: app.iconURL)
                            .frame(width: 72, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.name)
                                .font(.title3.bold())
                            if let developer = app.developerName, !developer.isEmpty {
                                Text(developer)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Text(metadataText)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            dismiss()
                            installAction(app)
                        } label: {
                            Text(app.githubRepo != nil ? "获取".loc : "lc.common.install".loc)
                                .bold()
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                        }
                        .buttonStyle(.plain)
                    }

                    if !app.screenshots.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(app.screenshots, id: \.self) { url in
                                    LCCachedRemoteImage(url: url, contentMode: .fit) {
                                        RoundedRectangle(cornerRadius: 12)
                                            .fill(Color(uiColor: UIColor.secondarySystemBackground))
                                    }
                                    .frame(height: 320)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                            }
                        }
                    }

                    if let subtitle = app.subtitle, !subtitle.isEmpty {
                        LCTranslatableSection(title: "简介", text: subtitle)
                    }
                    if let description = app.description, !description.isEmpty {
                        LCTranslatableSection(title: "说明", text: description)
                    }
                    if let changelog = app.versionDescription, !changelog.isEmpty {
                        LCTranslatableSection(title: "更新日志", text: changelog)
                    }
                    if app.description == nil && app.versionDescription == nil && app.subtitle == nil {
                        Text("该源未提供说明")
                            .foregroundStyle(.secondary)
                    }

                    // Custom v18: rich detail info (reference form) —
                    // every row only when the source provides it.
                    if hasMetaRows {
                        VStack(alignment: .leading, spacing: 6) {
                            if let developer = app.developerName, !developer.isEmpty {
                                metaRow("开发者", developer)
                            }
                            if let repo = app.githubRepo,
                               let url = URL(string: "https://github.com/\(repo)") {
                                HStack(alignment: .firstTextBaseline, spacing: 4) {
                                    Text("· GitHub:")
                                        .foregroundStyle(.secondary)
                                    Link(url.absoluteString, destination: url)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .font(.subheadline)
                            }
                            if let stars = app.starCount, stars > 0 {
                                metaRow("收藏星标", "★ \(stars)")
                            }
                            if let tag = app.latestTag, !tag.isEmpty {
                                metaRow("最新版本标签", tag)
                            }
                            if let date = app.publishedDate ?? app.latestVersion?.releaseDate {
                                metaRow("发布时间", Self.detailDateText(date))
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        Text("信息")
                            .font(.headline)
                            .padding(.bottom, 8)
                        infoRow("应用来源", source.name)
                        infoDivider
                        infoRow("Bundle ID", app.bundleIdentifier)
                        if let size = app.fileSize ?? app.latestVersion?.size, size > 0 {
                            infoDivider
                            infoRow("文件大小", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        }
                        if let category = app.category, !category.isEmpty {
                            infoDivider
                            infoRow("分类", category)
                        }
                        if let version = app.latestVersion?.version ?? app.latestTag, !version.isEmpty {
                            infoDivider
                            infoRow("版本号", version)
                        }
                        if let build = app.latestVersion?.buildVersion, !build.isEmpty {
                            infoDivider
                            infoRow("构建版本", build)
                        }
                        if let date = app.publishedDate ?? app.latestVersion?.releaseDate {
                            infoDivider
                            infoRow("更新时间", Self.detailDateText(date))
                        }
                        if app.isBeta {
                            infoDivider
                            infoRow("版本类型", "Beta")
                        }
                        if let website = source.website {
                            infoDivider
                            HStack {
                                Text("源网站")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Link(website.host ?? website.absoluteString, destination: website)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .font(.subheadline)
                            .padding(.vertical, 8)
                        }
                    }
                    .padding()
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: UIColor.secondarySystemBackground)))
                }
                .padding()
            }
            .navigationTitle(app.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.close".loc) { dismiss() }
                }
            }
        }
    }


    private var hasMetaRows: Bool {
        (app.developerName?.isEmpty == false) || app.githubRepo != nil
            || (app.starCount ?? 0) > 0 || (app.latestTag?.isEmpty == false)
            || app.publishedDate != nil || app.latestVersion?.releaseDate != nil
    }

    private func metaRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("· \(label):")
                .foregroundStyle(.secondary)
            Text(value)
                .textSelection(.enabled)
        }
        .font(.subheadline)
    }

    private var infoDivider: some View {
        Divider()
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.subheadline)
        .padding(.vertical, 8)
    }

    private static func detailDateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private var metadataText: String {
        guard let latest = app.latestVersion else { return app.bundleIdentifier }
        var parts = [latest.version]
        if let date = latest.releaseDate {
            parts.append(date.formatted(date: .abbreviated, time: .omitted))
        }
        if let size = latest.size, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }
}

/// Text section with system offline translation (Translation framework,
/// on-device language packs only — no network translation service) and an
/// original/translation toggle.
struct LCTranslatableSection: View {
    let title: String
    let text: String
    var markdown: Bool = false
    @State private var translatedText: String? = nil
    @State private var showsTranslation = false
    @State private var isTranslating = false
    @State private var translationError: String? = nil

    /// True when most letters are CJK — already Chinese, no translation
    /// button needed.
    static func isPredominantlyChinese(_ text: String) -> Bool {
        var cjk = 0
        var letters = 0
        for scalar in text.unicodeScalars {
            if (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value) {
                cjk += 1
                letters += 1
            } else if CharacterSet.letters.contains(scalar) {
                letters += 1
            }
        }
        return letters > 0 && Double(cjk) / Double(letters) > 0.5
    }

    private var displayText: AttributedString {
        let shown = showsTranslation ? (translatedText ?? text) : text
        if markdown,
           let attributed = try? AttributedString(
               markdown: shown,
               options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return attributed
        }
        return AttributedString(shown)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
                // Custom v13: default shows ORIGINAL text. One button
                // flips 翻译 → 原文 → 翻译. Hidden entirely when the
                // source text is already predominantly Chinese (showing
                // a 翻译 button there made it look pre-translated with
                // no way back to the original — device finding).
                if #available(iOS 18.0, *), !Self.isPredominantlyChinese(text) {
                    if isTranslating {
                        ProgressView()
                    } else if translatedText != nil {
                        Button {
                            showsTranslation.toggle()
                        } label: {
                            Label(showsTranslation ? "原文" : "译文", systemImage: "translate")
                                .font(.subheadline)
                        }
                    } else {
                        Button {
                            isTranslating = true
                            translationError = nil
                        } label: {
                            Label("翻译", systemImage: "translate")
                                .font(.subheadline)
                        }
                    }
                }
            }
            Text(displayText)
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let translationError {
                Text(translationError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .modifier(LCTranslationTaskModifier(
            isActive: isTranslating,
            text: text,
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

private struct LCTranslationTaskModifier: ViewModifier {
    let isActive: Bool
    let text: String
    let onResult: (String?, String?) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(LCTranslationTaskModifier18(isActive: isActive, text: text, onResult: onResult))
        } else {
            content
        }
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct LCTranslationTaskModifier18: ViewModifier {
    let isActive: Bool
    let text: String
    let onResult: (String?, String?) -> Void
    @State private var configuration: TranslationSession.Configuration? = nil
    @State private var finishedAttempt = 0

    func body(content: Content) -> some View {
        content
            .onChange(of: isActive) { active in
                if active {
                    // Custom v19: detect the source language explicitly
                    // instead of leaving it nil for the framework.
                    var source: Locale.Language? = nil
                    let recognizer = NLLanguageRecognizer()
                    recognizer.processString(String(text.prefix(2000)))
                    if let lang = recognizer.dominantLanguage {
                        source = Locale.Language(identifier: lang.rawValue)
                    }
                    configuration = TranslationSession.Configuration(
                        source: source,
                        target: Locale.Language(identifier: "zh-Hans")
                    )
                } else {
                    // Reset so the next tap is a fresh configuration
                    // change and re-triggers the task.
                    configuration = nil
                }
            }
            .translationTask(configuration) { session in
                // Custom v19: do NOT guard on the captured isActive —
                // the closure can capture the pre-tap value (false),
                // making the task return silently and the spinner run
                // forever (device finding). A non-nil configuration
                // is the trigger.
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
        // Hard timeout: never leave the spinner running forever.
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            await finish(attempt: attempt, result: nil, error: "翻译超时，请重试")
        }
        defer { timeout.cancel() }
        do {
            // Custom v19: only call prepareTranslation() when the
            // language pair still needs downloading. Calling it
            // unconditionally can hang waiting on download-approval
            // UI (anchored inside our detail sheet) even when every
            // pack is already installed (device finding: all packs
            // downloaded, spinner forever).
            if let source = configuration?.source {
                let status = await LanguageAvailability().status(
                    from: source,
                    to: Locale.Language(identifier: "zh-Hans")
                )
                switch status {
                case .installed:
                    break
                case .supported:
                    try await session.prepareTranslation()
                case .unsupported:
                    await finish(attempt: attempt, result: nil, error: "该语言暂不支持离线翻译")
                    return
                @unknown default:
                    break
                }
            }
            // Chunk by paragraph and batch-translate: one giant
            // multi-paragraph string can stall/fail in a single
            // translate() call.
            let paragraphs = text.components(separatedBy: "\n")
            let requests = paragraphs.enumerated().compactMap { index, para -> TranslationSession.Request? in
                let trimmed = para.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { return nil }
                return TranslationSession.Request(sourceText: para, clientIdentifier: String(index))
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
            await finish(attempt: attempt, result: nil, error: "翻译失败：\(error.localizedDescription)")
        }
    }
}
#endif


// Custom v27/v28: one added GitHub repo as a store-home section.
// v28: tapping the arrow expands inline like other sources and
// shows ALL releases (tag/name, IPA download, 发行说明), download
// runs here with install/export + temp-cleanup toast.
private struct LCGitHubHomeSectionView: View {
    let repo: String
    // Custom V7: remark if set, else owner/repo.
    var displayName: String = ""
    let item: AltStoreSourcesViewModel.GitHubHomeItem?
    let isExpanded: Bool
    let onRefresh: () -> Void
    let onOpen: () -> Void
    let onInstallChosen: () -> Void
    let toggleExpanded: () -> Void

    @StateObject private var downloader = LCIPADownloader()
    @State private var downloadingAssetId: String? = nil
    @State private var downloadedFile: URL? = nil
    @State private var showInstallOrExport = false
    @State private var detailRelease: GitHubRelease? = nil
    @State private var toastMessage: String? = nil
    @State private var downloadError: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Button(action: toggleExpanded) {
                    HStack(spacing: 10) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                            .frame(width: 36, height: 36)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(uiColor: UIColor.secondarySystemBackground)))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(displayName.isEmpty ? repo : displayName)
                                .font(.system(.title2).bold())
                                .lineLimit(1)
                            if !displayName.isEmpty && displayName != repo {
                                Text(repo)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                if item?.isLoading == true {
                    ProgressView()
                } else {
                    Menu {
                        Button("lc.sources.refresh".loc, systemImage: "arrow.clockwise", action: onRefresh)
                        Button("发行版".loc, systemImage: "shippingbox", action: onOpen)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .imageScale(.large)
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let release = item?.release {
                Text(release.name?.isEmpty == false ? "\(release.tagName) · \(release.name!)" : release.tagName)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let downloadError {
                Text(downloadError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }

            if isExpanded {
                if let releases = item?.releases, !releases.isEmpty {
                    if releases.allSatisfy({ $0.assets.isEmpty }) {
                        Text("这个仓库的发行版里没有可下载文件。".loc)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(releases) { release in
                        releaseBlock(release)
                    }
                } else if let error = item?.error {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button("lc.sources.refresh".loc, action: onRefresh)
                            .font(.footnote)
                    }
                    .padding()
                    .background(RoundedRectangle(cornerRadius: 18).fill(Color(uiColor: UIColor.secondarySystemBackground)))
                } else {
                    ProgressView("lc.sources.loading".loc)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let error = item?.error, item?.releases.isEmpty != false {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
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
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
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
                Button("安装到容器".loc) { installDownloaded() }
                // Custom v32: hand the IPA to the 证书签名 tab.
                Button("移动到p12签名".loc) { moveToCertSign() }
            }
            Button("保存本地".loc) { exportDownloaded() }
            Button("lc.common.cancel".loc, role: .cancel) { discardDownloaded() }
        } message: {
            Text(downloadedFile?.lastPathComponent ?? "")
        }
    }

    private var downloadedFileIsIPA: Bool {
        guard let ext = downloadedFile?.pathExtension.lowercased() else { return false }
        return ext == "ipa" || ext == "tipa"
    }

    private func releaseBlock(_ release: GitHubRelease) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(release.name?.isEmpty == false ? "\(release.tagName) · \(release.name!)" : release.tagName)
                    .font(.subheadline).bold()
                    .lineLimit(1)
                if let published = release.publishedAt {
                    Text(String(published.prefix(10)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("发行说明".loc) { detailRelease = release }
                    .font(.caption)
            }
            // Custom v36: every asset is downloadable, not
            // just IPA/TIPA (plugins, deb, zip, ...).
            ForEach(release.assets) { asset in
                assetRow(asset)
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
                    .multilineTextAlignment(.leading)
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
                Button("下载".loc) { startDownload(asset) }
                    .buttonStyle(.bordered)
                    .disabled(downloader.isDownloading)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: UIColor.secondarySystemBackground)))
    }

    private func showToast(_ message: String) {
        toastMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if toastMessage == message {
                toastMessage = nil
            }
        }
    }

    private func startDownload(_ asset: GitHubRelease.Asset) {
        guard let url = URL(string: asset.browserDownloadUrl) else { return }
        downloadError = nil
        downloadingAssetId = asset.id
        downloader.download(from: url) { result in
            downloadingAssetId = nil
            switch result {
            case .success(let fileURL):
                downloadedFile = fileURL
                showInstallOrExport = true
            case .failure(let error):
                if (error as NSError).code != NSURLErrorCancelled {
                    downloadError = error.localizedDescription
                }
            }
        }
    }

    private func installDownloaded() {
        guard let fileURL = downloadedFile else { return }
        downloadedFile = nil
        // Move into Documents/Inbox: the container installer deletes
        // the IPA from Inbox after installing; the temp download
        // directory is removed right away.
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
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            showToast("临时文件已删除".loc)
        }
    }

    // Custom v32: move the downloaded IPA into the cert-signing
    // inbox and jump to the 证书签名 tab, which adopts it as the
    // project. No sources inside the cert module; the store is
    // the only download route.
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
