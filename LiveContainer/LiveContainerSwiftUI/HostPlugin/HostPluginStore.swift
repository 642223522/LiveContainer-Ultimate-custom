//
//  HostPluginStore.swift
//  LiveContainerSwiftUI
//
//  插件源 / 商店 for 缝合怪 host plugins, Gnoix-style: the user adds
//  one or more plugin sources, each an HTTPS URL serving an
//  index.json; the store tab lists what the sources offer and
//  installs on tap.
//
//  index.json format (a bare top-level array of entries is also
//  accepted):
//
//      {
//        "name": "示例插件源",
//        "version": 1,
//        "plugins": [
//          {
//            "id": "com.example.myplugin",
//            "name": "My Plugin",
//            "version": "1.0.0",
//            "apiVersion": 1,
//            "author": "Example",
//            "description": "一句话说明",
//            "iconSystemName": "puzzlepiece.extension",
//            "downloadURL": "https://example.com/MyPlugin-1.0.0.zip",
//            "sha256": "<64 位小写十六进制>",
//            "sizeBytes": 123456,
//            "minHostVersion": "3.8.15",
//            "homepageURL": "https://example.com/myplugin"
//          }
//        ]
//      }
//
//  Trust model, stated plainly because it matters: a source is
//  trusted exactly as much as the user trusts whoever runs it.
//  HTTPS + the index's SHA256 guarantee the downloaded zip is the
//  file the source published (no tampering in transit, no swapped
//  file on the CDN) — they say nothing about whether that file is
//  safe. Installed plugins run in-process with no sandbox, so
//  installs land DISABLED and enabling still goes through the
//  manager's confirmation, same as a local import. There is no
//  built-in default source; the user adds their own.
//
//  Downloads must be .zip plugin packages (see HostPluginLoader
//  for accepted zip layouts). Plain HTTP is refused for both the
//  index and the download, including after redirects.
//

import CryptoKit
import Foundation

/// One user-added plugin source (an index.json URL).
public struct LCHostPluginSource: Codable, Identifiable, Equatable {
    /// The index URL string; also the identity.
    public var id: String { url.absoluteString }
    /// Name from the index itself, once fetched. Until then the
    /// UI falls back to the host name.
    public var name: String?
    public var url: URL
    public var addedAt: Date

    public init(name: String? = nil, url: URL, addedAt: Date = Date()) {
        self.name = name
        self.url = url
        self.addedAt = addedAt
    }

    public var displayName: String {
        if let name = name, !name.isEmpty { return name }
        return url.host ?? url.absoluteString
    }
}

/// One plugin offered by a source's index.json.
public struct LCHostPluginStoreEntry: Codable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var version: String
    public var apiVersion: Int
    public var author: String?
    public var description: String?
    public var iconSystemName: String?
    /// HTTPS URL of the .zip plugin package.
    public var downloadURL: URL
    /// SHA256 of the zip file, 64 hex characters. Required: an
    /// entry without a verifiable hash is not installable.
    public var sha256: String
    public var sizeBytes: Int64?
    public var minHostVersion: String?
    public var homepageURL: URL?

    public init(id: String, name: String, version: String, apiVersion: Int,
                author: String? = nil, description: String? = nil,
                iconSystemName: String? = nil, downloadURL: URL,
                sha256: String, sizeBytes: Int64? = nil,
                minHostVersion: String? = nil, homepageURL: URL? = nil) {
        self.id = id
        self.name = name
        self.version = version
        self.apiVersion = apiVersion
        self.author = author
        self.description = description
        self.iconSystemName = iconSystemName
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.minHostVersion = minHostVersion
        self.homepageURL = homepageURL
    }

    /// Why this entry cannot run on this host, or nil. Mirrors the
    /// manifest gate so the store can say 不兼容 before downloading
    /// anything; the loader re-checks the real manifest at import.
    public func incompatibilityReason(hostVersion: String?) -> String? {
        if apiVersion > LCHostPluginAPI.currentVersion {
            return "需要宿主插件 API v\(apiVersion)，当前宿主只支持到 v\(LCHostPluginAPI.currentVersion)"
        }
        if apiVersion < LCHostPluginAPI.minimumSupportedVersion {
            return "插件 API v\(apiVersion) 已不再支持"
        }
        if let minHostVersion = minHostVersion, let hostVersion = hostVersion,
           LCHostPluginManifest.compareVersions(hostVersion, minHostVersion) == .orderedAscending {
            return "需要宿主版本 ≥ \(minHostVersion)，当前 \(hostVersion)"
        }
        return nil
    }
}

/// An entry plus the source it came from (the same plugin id may
/// be offered by several sources; the UI shows provenance).
public struct LCHostPluginStoreListing: Identifiable, Equatable {
    public var entry: LCHostPluginStoreEntry
    public var source: LCHostPluginSource
    public var id: String { source.id + "|" + entry.id + "|" + entry.version }
}

public enum LCHostPluginStoreError: LocalizedError {
    case invalidSourceURL(String)
    case sourceAlreadyAdded(String)
    case insecureURL(String)
    case httpStatus(Int, String)
    case indexTooLarge
    case indexInvalid(String)
    case downloadTooLarge
    case sizeMismatch(expected: Int64, actual: Int64)
    case sha256Mismatch(expected: String, actual: String)
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSourceURL(let text):
            return "插件源地址不合法：\(text)（需要 https:// 开头的 index.json 地址）"
        case .sourceAlreadyAdded(let url):
            return "插件源已添加：\(url)"
        case .insecureURL(let url):
            return "拒绝非 HTTPS 地址：\(url)"
        case .httpStatus(let code, let url):
            return "请求失败（HTTP \(code)）：\(url)"
        case .indexTooLarge:
            return "插件源 index.json 过大，已拒绝"
        case .indexInvalid(let detail):
            return "插件源 index.json 无效：\(detail)"
        case .downloadTooLarge:
            return "插件包过大，已拒绝下载"
        case .sizeMismatch(let expected, let actual):
            return "插件包大小与 index 不符（index \(expected) 字节，实际 \(actual) 字节），已拒绝安装"
        case .sha256Mismatch(let expected, let actual):
            return "SHA256 校验失败，已拒绝安装。index 声明 \(expected)，下载文件实际 \(actual)"
        case .network(let message):
            return "网络请求失败：\(message)"
        }
    }
}

/// Where plugin-related cache lives: fetched source indexes and
/// in-flight store downloads. This is the only thing「清除缓存」
/// deletes — installed plugins in Documents/Plugins are not cache.
public enum LCHostPluginCache {
    public static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory,
                                              in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Caches")
        return caches.appendingPathComponent("HostPlugins", isDirectory: true)
    }

    public static var indexCacheDirectory: URL {
        directory.appendingPathComponent("IndexCache", isDirectory: true)
    }

    public static var downloadsDirectory: URL {
        directory.appendingPathComponent("Downloads", isDirectory: true)
    }

    static func ensureDirectories(fileManager: FileManager = .default) {
        for url in [indexCacheDirectory, downloadsDirectory] {
            try? fileManager.createDirectory(at: url,
                                             withIntermediateDirectories: true)
        }
    }
}

public final class LCHostPluginStore: ObservableObject {
    public static let shared = LCHostPluginStore()

    @Published public private(set) var sources: [LCHostPluginSource] = []
    /// Listings grouped by source id, in index order.
    @Published public private(set) var listingsBySourceID: [String: [LCHostPluginStoreListing]] = [:]
    /// Last fetch error per source id (listings may still show
    /// from cache when this is set).
    @Published public private(set) var errorsBySourceID: [String: String] = [:]
    /// Sources whose listings currently come from the on-disk
    /// cache because the last refresh failed (or has not run yet).
    @Published public private(set) var staleSourceIDs: Set<String> = []
    /// Entries the index contained but that failed validation
    /// (non-HTTPS download, missing/short SHA256, …), per source.
    @Published public private(set) var invalidEntryCountBySourceID: [String: Int] = [:]
    @Published public private(set) var isRefreshing = false
    /// Listing ids with a download in flight.
    @Published public private(set) var installingListingIDs: Set<String> = []
    @Published public private(set) var lastRefreshDate: Date?

    private static let sourcesDefaultsKey = "LCHostPluginStore.sources.v1"
    private static let maxIndexBytes = 4 * 1024 * 1024

    private let loader: LCHostPluginLoader
    private let defaults: UserDefaults
    private let session: URLSession
    private let fileManager: FileManager
    private var downloadTasks: [String: URLSessionDownloadTask] = [:]

    public init(loader: LCHostPluginLoader = .shared,
                defaults: UserDefaults = .standard,
                session: URLSession = .shared,
                fileManager: FileManager = .default) {
        self.loader = loader
        self.defaults = defaults
        self.session = session
        self.fileManager = fileManager
        sources = Self.loadSources(from: defaults)
        loadCachedListings()
    }

    public var hostVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    public func listings(for source: LCHostPluginSource) -> [LCHostPluginStoreListing] {
        listingsBySourceID[source.id] ?? []
    }

    // MARK: - Source management

    /// Add a source from user-typed text. HTTPS only; the URL
    /// should point at an index.json (not enforced — some sources
    /// serve it from a bare path — but the response must parse).
    @discardableResult
    public func addSource(urlString: String) throws -> LCHostPluginSource {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty else {
            throw LCHostPluginStoreError.invalidSourceURL(trimmed)
        }
        guard !sources.contains(where: { $0.id == url.absoluteString }) else {
            throw LCHostPluginStoreError.sourceAlreadyAdded(url.absoluteString)
        }
        let source = LCHostPluginSource(url: url)
        sources.append(source)
        persistSources()
        refresh()
        return source
    }

    public func removeSource(_ source: LCHostPluginSource) {
        sources.removeAll { $0.id == source.id }
        listingsBySourceID[source.id] = nil
        errorsBySourceID[source.id] = nil
        staleSourceIDs.remove(source.id)
        invalidEntryCountBySourceID[source.id] = nil
        try? fileManager.removeItem(at: indexCacheURL(for: source))
        persistSources()
    }

    /// Replace all sources (backup restore). Non-HTTPS or duplicate
    /// URLs are skipped; returns how many were accepted.
    @discardableResult
    public func replaceSources(urlStrings: [String]) -> Int {
        var accepted: [LCHostPluginSource] = []
        for text in urlStrings {
            guard let url = URL(string: text),
                  url.scheme?.lowercased() == "https",
                  url.host?.isEmpty == false,
                  !accepted.contains(where: { $0.id == url.absoluteString })
            else { continue }
            // Keep the fetched name/added date for sources we
            // already know.
            accepted.append(sources.first(where: { $0.id == url.absoluteString })
                            ?? LCHostPluginSource(url: url))
        }
        sources = accepted
        listingsBySourceID = listingsBySourceID.filter { key, _ in
            accepted.contains(where: { $0.id == key })
        }
        persistSources()
        loadCachedListings()
        refresh()
        return accepted.count
    }

    private func persistSources() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(sources) {
            defaults.set(data, forKey: Self.sourcesDefaultsKey)
        }
    }

    private static func loadSources(from defaults: UserDefaults) -> [LCHostPluginSource] {
        guard let data = defaults.data(forKey: sourcesDefaultsKey) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([LCHostPluginSource].self, from: data)) ?? []
    }

    // MARK: - Fetching indexes

    /// Fetch every source's index.json. Failures are per-source:
    /// one dead source does not blank the others, and cached
    /// listings stay visible (marked stale) when a fetch fails.
    public func refresh() {
        guard !isRefreshing else { return }
        guard !sources.isEmpty else {
            lastRefreshDate = Date()
            return
        }
        isRefreshing = true
        let group = DispatchGroup()
        for source in sources {
            group.enter()
            fetchIndex(for: source) { [weak self] result in
                DispatchQueue.main.async {
                    self?.applyFetchResult(result, for: source)
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.isRefreshing = false
            self?.lastRefreshDate = Date()
        }
    }

    private struct FetchedIndex {
        var name: String?
        var entries: [LCHostPluginStoreEntry]
        var invalidEntryCount: Int
    }

    private func fetchIndex(for source: LCHostPluginSource,
                            completion: @escaping (Result<FetchedIndex, Error>) -> Void) {
        var request = URLRequest(url: source.url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(LCHostPluginStoreError.network(error.localizedDescription)))
                return
            }
            if let failure = Self.validateHTTPSResponse(response, requestedURL: source.url) {
                completion(.failure(failure))
                return
            }
            guard let data = data else {
                completion(.failure(LCHostPluginStoreError.indexInvalid("空响应")))
                return
            }
            guard data.count <= Self.maxIndexBytes else {
                completion(.failure(LCHostPluginStoreError.indexTooLarge))
                return
            }
            do {
                let fetched = try Self.parseIndex(data)
                self.writeIndexCache(data, for: source)
                completion(.success(fetched))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    private func applyFetchResult(_ result: Result<FetchedIndex, Error>,
                                  for source: LCHostPluginSource) {
        // The source may have been removed while fetching.
        guard sources.contains(where: { $0.id == source.id }) else { return }
        switch result {
        case .success(let fetched):
            listingsBySourceID[source.id] = fetched.entries.map {
                LCHostPluginStoreListing(entry: $0, source: source)
            }
            invalidEntryCountBySourceID[source.id] = fetched.invalidEntryCount
            errorsBySourceID[source.id] = nil
            staleSourceIDs.remove(source.id)
            if let name = fetched.name, !name.isEmpty,
               let index = sources.firstIndex(where: { $0.id == source.id }),
               sources[index].name != name {
                sources[index].name = name
                persistSources()
            }
        case .failure(let error):
            errorsBySourceID[source.id] = error.localizedDescription
            if listingsBySourceID[source.id] != nil {
                staleSourceIDs.insert(source.id)
            }
        }
    }

    /// A redirect must not downgrade us to plain HTTP, and the
    /// final status must be 200.
    private static func validateHTTPSResponse(_ response: URLResponse?,
                                              requestedURL: URL) -> Error? {
        guard let http = response as? HTTPURLResponse else {
            return LCHostPluginStoreError.network("无 HTTP 响应：\(requestedURL.absoluteString)")
        }
        if let finalURL = http.url, finalURL.scheme?.lowercased() != "https" {
            return LCHostPluginStoreError.insecureURL(finalURL.absoluteString)
        }
        guard http.statusCode == 200 else {
            return LCHostPluginStoreError.httpStatus(http.statusCode,
                                                     requestedURL.absoluteString)
        }
        return nil
    }

    // MARK: - Index parsing / validation

    private struct IndexDocument: Decodable {
        var name: String?
        var version: Int?
        var plugins: [FailableDecodable<LCHostPluginStoreEntry>]
    }

    /// Decodes to nil instead of failing the whole array, so one
    /// malformed entry does not hide every other plugin.
    private struct FailableDecodable<T: Decodable>: Decodable {
        var value: T?
        init(from decoder: Decoder) throws {
            value = try? T(from: decoder)
        }
    }

    private static func parseIndex(_ data: Data) throws -> FetchedIndex {
        let decoder = JSONDecoder()
        var name: String?
        var rawEntries: [LCHostPluginStoreEntry?]
        if let document = try? decoder.decode(IndexDocument.self, from: data) {
            name = document.name
            rawEntries = document.plugins.map { $0.value }
        } else if let array = try? decoder.decode(
            [FailableDecodable<LCHostPluginStoreEntry>].self, from: data) {
            rawEntries = array.map { $0.value }
        } else {
            throw LCHostPluginStoreError.indexInvalid(
                "不是 {\"plugins\": [...]} 或 [...] 形态的 JSON")
        }
        var entries: [LCHostPluginStoreEntry] = []
        var invalidCount = 0
        var seenIDs: Set<String> = []
        for raw in rawEntries {
            guard let entry = raw, isValid(entry),
                  !seenIDs.contains(entry.id) else {
                invalidCount += 1
                continue
            }
            seenIDs.insert(entry.id)
            entries.append(entry)
        }
        return FetchedIndex(name: name, entries: entries,
                            invalidEntryCount: invalidCount)
    }

    private static func isValid(_ entry: LCHostPluginStoreEntry) -> Bool {
        let idAllowed = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "._-"))
        guard !entry.id.isEmpty,
              !entry.id.unicodeScalars.contains(where: { !idAllowed.contains($0) }),
              !entry.name.trimmingCharacters(in: .whitespaces).isEmpty,
              !entry.version.trimmingCharacters(in: .whitespaces).isEmpty,
              entry.apiVersion >= 1,
              entry.downloadURL.scheme?.lowercased() == "https",
              entry.downloadURL.host?.isEmpty == false,
              isSHA256Hex(entry.sha256)
        else { return false }
        if let size = entry.sizeBytes, size <= 0 { return false }
        return true
    }

    static func isSHA256Hex(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy { $0.isHexDigit }
    }

    // MARK: - Index cache (offline / stale display)

    private func indexCacheURL(for source: LCHostPluginSource) -> URL {
        let digest = SHA256.hash(data: Data(source.url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return LCHostPluginCache.indexCacheDirectory
            .appendingPathComponent(name + ".json")
    }

    private func writeIndexCache(_ data: Data, for source: LCHostPluginSource) {
        LCHostPluginCache.ensureDirectories(fileManager: fileManager)
        try? data.write(to: indexCacheURL(for: source), options: [.atomic])
    }

    private func loadCachedListings() {
        for source in sources where listingsBySourceID[source.id] == nil {
            guard let data = try? Data(contentsOf: indexCacheURL(for: source)),
                  let fetched = try? Self.parseIndex(data) else { continue }
            listingsBySourceID[source.id] = fetched.entries.map {
                LCHostPluginStoreListing(entry: $0, source: source)
            }
            invalidEntryCountBySourceID[source.id] = fetched.invalidEntryCount
            staleSourceIDs.insert(source.id)
        }
    }

    // MARK: - Install / update

    /// Download a listing's zip, verify size (when declared) and
    /// SHA256 against the index, then hand it to the loader —
    /// which validates the manifest and installs it DISABLED.
    /// Pass `replacing` for a store update of an installed plugin.
    /// Completion is called on the main queue.
    public func install(_ listing: LCHostPluginStoreListing,
                        replacing record: LCHostPluginRecord? = nil,
                        completion: @escaping (Result<LCHostPluginRecord, Error>) -> Void) {
        let entry = listing.entry
        guard !installingListingIDs.contains(listing.id) else { return }
        if let reason = entry.incompatibilityReason(hostVersion: hostVersion) {
            completion(.failure(LCHostPluginStoreError.indexInvalid(reason)))
            return
        }
        guard entry.downloadURL.scheme?.lowercased() == "https" else {
            completion(.failure(LCHostPluginStoreError.insecureURL(
                entry.downloadURL.absoluteString)))
            return
        }
        installingListingIDs.insert(listing.id)

        var request = URLRequest(url: entry.downloadURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 120
        let task = session.downloadTask(with: request) { [weak self] tempURL, response, error in
            guard let self = self else { return }
            // The system temp file is only valid inside this
            // handler: move it into our cache synchronously, then
            // do verification/install on the main queue.
            var stagedURL: URL?
            var failure: Error?
            if let error = error {
                let nsError = error as NSError
                failure = (nsError.domain == NSURLErrorDomain
                           && nsError.code == NSURLErrorCancelled)
                    ? error
                    : LCHostPluginStoreError.network(error.localizedDescription)
            } else if let responseFailure = Self.validateHTTPSResponse(
                response, requestedURL: entry.downloadURL) {
                failure = responseFailure
            } else if let tempURL = tempURL {
                LCHostPluginCache.ensureDirectories(fileManager: self.fileManager)
                let destination = LCHostPluginCache.downloadsDirectory
                    .appendingPathComponent("download-\(UUID().uuidString).zip")
                do {
                    try self.fileManager.moveItem(at: tempURL, to: destination)
                    stagedURL = destination
                } catch {
                    failure = error
                }
            } else {
                failure = LCHostPluginStoreError.network("下载无响应")
            }

            DispatchQueue.main.async {
                self.installingListingIDs.remove(listing.id)
                self.downloadTasks[listing.id] = nil
                if let failure = failure {
                    completion(.failure(failure))
                    return
                }
                guard let stagedURL = stagedURL else {
                    completion(.failure(LCHostPluginStoreError.network("下载无响应")))
                    return
                }
                defer { try? self.fileManager.removeItem(at: stagedURL) }
                do {
                    try self.verifyDownload(at: stagedURL, entry: entry)
                    let installed: LCHostPluginRecord
                    if let record = record {
                        installed = try self.loader.updatePlugin(record, from: stagedURL)
                    } else {
                        installed = try self.loader.importPlugin(from: stagedURL)
                    }
                    completion(.success(installed))
                } catch {
                    completion(.failure(error))
                }
            }
        }
        downloadTasks[listing.id] = task
        task.resume()
    }

    public func cancelInstall(_ listing: LCHostPluginStoreListing) {
        downloadTasks[listing.id]?.cancel()
    }

    /// Size + SHA256 gate. Nothing reaches the loader (let alone
    /// dlopen) unless the bytes match what the index declared.
    private func verifyDownload(at url: URL, entry: LCHostPluginStoreEntry) throws {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let actualSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard actualSize <= LCHostPluginZip.maxZipBytes else {
            throw LCHostPluginStoreError.downloadTooLarge
        }
        if let expectedSize = entry.sizeBytes, expectedSize != actualSize {
            throw LCHostPluginStoreError.sizeMismatch(expected: expectedSize,
                                                      actual: actualSize)
        }
        let actualHash = try Self.sha256Hex(ofFileAt: url)
        guard actualHash == entry.sha256.lowercased() else {
            throw LCHostPluginStoreError.sha256Mismatch(
                expected: entry.sha256.lowercased(), actual: actualHash)
        }
    }

    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
