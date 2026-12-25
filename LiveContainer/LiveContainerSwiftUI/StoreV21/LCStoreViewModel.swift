//
//  LCStoreViewModel.swift
//  LiveContainer V21 — 源管理状态、持久化、拉取与缓存
//
//  持久化：UserDefaults "LCStoreV21.sources.v1" 存 [LCStoreSourceRecord] 的 JSON。
//  缓存：Caches/LCStoreV21/<recordUUID>.json 存原始响应，启动先读缓存秒开、再刷新。
//  迁移：首次启动若新 key 为空且上游旧 key "LCAltStoreSourceURLs" 有值，
//        把旧源导入为 AltStore 源（启用、无备注），避免用户升级后源全没了。
//        旧 key 不删，万一回退到旧版 Sources 页还能用。
//
//  网络规矩：只用免费额度。GitHub 未认证 60 次/小时/IP，所以：
//  - 只刷新启用的源；禁用源不发请求。
//  - 同一源刷新中不重复发（inFlight 去重）。
//  - 403/429 且带 X-RateLimit-Reset 时明确告诉用户几点能再刷，不自动重试轰炸。
//

import Foundation
import Combine
import CryptoKit

@MainActor
final class LCStoreViewModel: ObservableObject {

    @Published private(set) var records: [LCStoreSourceRecord] = []
    @Published private(set) var catalogs: [UUID: LCStoreCatalog] = [:]
    @Published private(set) var refreshingIDs: Set<UUID> = []
    @Published var lastError: String?

    private let defaults: UserDefaults
    private let session: URLSession
    private static let storageKey = "LCStoreV21.sources.v1"
    private static let legacyStorageKey = "LCAltStoreSourceURLs"
    /// 源 JSON 上限 10MB：防恶意/误填的超大文件把内存打爆。IPA 下载不走这里。
    private static let maxSourceBytes = 10 * 1024 * 1024

    init(defaults: UserDefaults = .standard, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
        loadRecords()
        loadCachedCatalogs()
    }

    // MARK: - 查询

    var enabledCatalogs: [LCStoreCatalog] {
        records.filter(\.isEnabled).compactMap { catalogs[$0.id] }
    }

    func isAdded(_ recommended: LCStoreRecommendedSource) -> Bool {
        records.contains {
            $0.kind == recommended.kind
                && $0.locator.lowercased() == recommended.locator.lowercased()
        }
    }

    // MARK: - 增删改

    /// 添加源。locator 传用户原始输入，内部规范化；失败抛 LCStoreError。
    @discardableResult
    func addSource(kind: LCStoreSourceKind,
                   rawLocator: String,
                   remark: String = "",
                   includePrereleases: Bool = false) async throws -> LCStoreSourceRecord {
        let locator: String
        switch kind {
        case .altStore:
            guard let url = LCStoreLocatorNormalizer.normalizeAltStoreURL(rawLocator) else {
                throw LCStoreError.invalidLocator(rawLocator)
            }
            locator = url.absoluteString
        case .gitHub:
            guard let repo = LCStoreLocatorNormalizer.normalizeGitHubRepo(rawLocator) else {
                throw LCStoreError.invalidLocator(rawLocator)
            }
            locator = repo
        }
        let record = LCStoreSourceRecord(
            kind: kind,
            locator: locator,
            remark: remark.trimmingCharacters(in: .whitespacesAndNewlines),
            includePrereleases: includePrereleases
        )
        guard !records.contains(where: { $0.identity == record.identity }) else {
            throw LCStoreError.duplicateSource
        }
        records.append(record)
        saveRecords()
        // 先落盘再拉取：拉取失败源也保留，用户能看到错误并重试/改备注/删除，
        // 而不是添加了个寂寞。
        await refresh(record)
        if let error = catalogs[record.id]?.errorMessage, catalogs[record.id]?.apps.isEmpty == true {
            // 把首拉错误抛给添加表单提示，但不回滚记录
            lastError = error
        }
        return record
    }

    func addRecommended(_ recommended: LCStoreRecommendedSource) async {
        do {
            try await addSource(kind: recommended.kind,
                                rawLocator: recommended.locator,
                                remark: recommended.suggestedRemark)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func removeSource(_ record: LCStoreSourceRecord) {
        records.removeAll { $0.id == record.id }
        catalogs.removeValue(forKey: record.id)
        saveRecords()
        try? FileManager.default.removeItem(at: cacheURL(for: record))
    }

    func setEnabled(_ enabled: Bool, for record: LCStoreSourceRecord) async {
        update(record) { $0.isEnabled = enabled }
        if enabled {
            if let updated = records.first(where: { $0.id == record.id }) {
                await refresh(updated)
            }
        }
    }

    func setRemark(_ remark: String, for record: LCStoreSourceRecord) {
        update(record) {
            $0.remark = remark.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // GitHub 源的 app 描述用备注充当，改完同步一份到已加载目录
        if var catalog = catalogs[record.id] {
            catalog.record = records.first(where: { $0.id == record.id }) ?? catalog.record
            catalogs[record.id] = catalog
        }
    }

    func setIncludePrereleases(_ include: Bool, for record: LCStoreSourceRecord) async {
        update(record) { $0.includePrereleases = include }
        if let updated = records.first(where: { $0.id == record.id }), updated.isEnabled {
            await refresh(updated)
        }
    }

    func moveSources(fromOffsets: IndexSet, toOffset: Int) {
        // 手写移动，避免为了 Array.move(fromOffsets:) 把 SwiftUI 引进 ViewModel
        let moving = fromOffsets.sorted().map { records[$0] }
        var result = records
        for index in fromOffsets.sorted(by: >) {
            result.remove(at: index)
        }
        let insertAt = toOffset - fromOffsets.filter { $0 < toOffset }.count
        result.insert(contentsOf: moving, at: max(0, min(insertAt, result.count)))
        records = result
        saveRecords()
    }

    /// 深链入口：livecontainer://source?url=<encoded>
    /// 合并时在 LCTabView 现有的 deepLink 分发里调这一句即可（见 INTEGRATION.md）。
    func handleDeepLink(_ url: URL) async {
        guard let raw = LCStoreLocatorNormalizer.unwrapSourceDeepLink(url.absoluteString) else {
            return
        }
        do {
            try await addSource(kind: .altStore, rawLocator: raw)
        } catch LCStoreError.duplicateSource {
            // 重复点深链不报错打扰用户
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - 刷新

    func refreshAllEnabled() async {
        // 串行刷新：GitHub 未认证额度金贵，串行也避免一堆请求同时打出去。
        for record in records where record.isEnabled {
            await refresh(record)
        }
    }

    func refresh(_ record: LCStoreSourceRecord) async {
        guard !refreshingIDs.contains(record.id) else { return }
        refreshingIDs.insert(record.id)
        defer { refreshingIDs.remove(record.id) }

        do {
            let data = try await fetchData(for: record)
            let catalog = try parse(data: data, record: record)
            catalogs[record.id] = catalog
            try? data.write(to: cacheURL(for: record), options: [.atomic])
        } catch {
            // 刷新失败保留旧目录（如果有），只更新错误信息，不让商店突然变空。
            var catalog = catalogs[record.id]
                ?? LCStoreCatalog(record: record, name: record.displayTitle,
                                  iconURL: nil, apps: [], fetchedAt: nil,
                                  errorMessage: nil)
            catalog.errorMessage = error.localizedDescription
            catalogs[record.id] = catalog
        }
    }

    // MARK: - 网络

    private func fetchData(for record: LCStoreSourceRecord) async throws -> Data {
        let request: URLRequest
        switch record.kind {
        case .altStore:
            guard let url = URL(string: record.locator) else {
                throw LCStoreError.invalidLocator(record.locator)
            }
            var req = URLRequest(url: url)
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("LiveContainer-V21Store", forHTTPHeaderField: "User-Agent")
            request = req
        case .gitHub:
            // 只读公开 Releases，未认证。per_page=10 够看版本历史，又省额度/流量。
            guard let url = URL(string:
                "https://api.github.com/repos/\(record.locator)/releases?per_page=10") else {
                throw LCStoreError.invalidLocator(record.locator)
            }
            request = LCV22GitHubQuotaClient.authorizedRequest(url: url)
        }

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 403 || http.statusCode == 429,
               http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" {
                var reset: Date?
                if let raw = http.value(forHTTPHeaderField: "X-RateLimit-Reset"),
                   let ts = TimeInterval(raw) {
                    reset = Date(timeIntervalSince1970: ts)
                }
                throw LCStoreError.rateLimited(resetAt: reset)
            }
            guard (200...299).contains(http.statusCode) else {
                let body = String(data: data.prefix(200), encoding: .utf8) ?? ""
                throw LCStoreError.httpStatus(http.statusCode, body)
            }
        }
        guard data.count <= Self.maxSourceBytes else {
            throw LCStoreError.responseTooLarge
        }
        return data
    }

    private func parse(data: Data, record: LCStoreSourceRecord) throws -> LCStoreCatalog {
        switch record.kind {
        case .gitHub:
            return try LCStoreGitHubParser.parse(data: data, record: record)
        case .altStore:
            // AltStore 栏整合各种源：先 AltStore，失败再万能解析
            // （Sileo/Zebra 越狱源、Feather/ESign、TrollStore）。
            if let catalog = try? LCStoreAltStoreParser.parse(data: data, record: record),
               !catalog.apps.isEmpty {
                return catalog
            }
            let apps = try LCV22SourceParser.parseStoreApps(
                data: data, sourceURL: URL(string: record.locator), record: record)
            return LCStoreCatalog(record: record, name: record.displayTitle,
                                  iconURL: nil, apps: apps, fetchedAt: Date(),
                                  errorMessage: nil)
        }
    }

    // MARK: - 持久化 / 缓存 / 迁移

    private func update(_ record: LCStoreSourceRecord,
                        _ mutate: (inout LCStoreSourceRecord) -> Void) {
        guard let idx = records.firstIndex(where: { $0.id == record.id }) else { return }
        mutate(&records[idx])
        saveRecords()
    }

    private func saveRecords() {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private func loadRecords() {
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([LCStoreSourceRecord].self, from: data) {
            records = decoded
            return
        }
        // 迁移上游旧源列表（只导一次：导入后立刻写新 key）
        if let legacy = defaults.stringArray(forKey: Self.legacyStorageKey), !legacy.isEmpty {
            var seen = Set<String>()
            records = legacy.compactMap { raw in
                guard let url = LCStoreLocatorNormalizer.normalizeAltStoreURL(raw) else {
                    return nil
                }
                let record = LCStoreSourceRecord(kind: .altStore, locator: url.absoluteString)
                guard seen.insert(record.identity).inserted else { return nil }
                return record
            }
            saveRecords()
        }
    }

    private func cacheURL(for record: LCStoreSourceRecord) -> URL {
        let dir = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LCStoreV21", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(record.id.uuidString).json")
    }

    private func loadCachedCatalogs() {
        for record in records {
            guard let data = try? Data(contentsOf: cacheURL(for: record)),
                  let catalog = try? parse(data: data, record: record) else {
                continue
            }
            catalogs[record.id] = catalog
        }
    }

    // MARK: - 下载后校验（详情页调用）

    /// 有 sha256 就必须验；没有就跳过（老源常见），不假装验过。
    static func verifyChecksum(fileURL: URL, expectedSHA256: String?) throws {
        guard let expected = expectedSHA256?.lowercased(), !expected.isEmpty else { return }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == expected else {
            throw LCStoreError.checksumMismatch(expected: expected, actual: actual)
        }
    }
}
