//
//  DDIDownloadManager.swift
//  LiveContainerSwiftUI / HostJIT
//
//  Host-side DeveloperDiskImage (DDI) download + cache manager.
//
//  Replaces the offline `BundledDDI/` payload that package_edition.sh used to
//  embed in the .app (and that StikJITHeadlessSpawner seeded into
//  SideStore/Documents/DMG/DDI). The DDI suite for the running iOS version is
//  downloaded on demand from doronz88/DeveloperDiskImage and cached under
//  Application Support, so the IPA no longer has to carry ~tens of MB of DDI
//  for two iOS generations.
//
//  Suite selection (same rule as LCPairingFileManager.deviceUsesCryptexDDI and
//  LCDeviceUsesCryptexDDI() in StikJITHeadlessSpawner.m):
//    - iOS 26.4+ / 27+        -> Xcode_iOS_DDI_Cryptex      (5 files)
//    - iOS 17.4 ... 26.3      -> Xcode_iOS_DDI_Personalized (3 files)
//    - iOS < 17.4             -> unsupported (StikJIT 2.0.1 requires 17.4+)
//
//  Sources, tried in order per file:
//    1. https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/<suite>/<file>
//    2. https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/PersonalizedImages/<suite>/<file>
//       (jsDelivr fallback; note jsDelivr's GitHub CDN refuses files over
//       ~20 MB, so a large Image.dmg may legitimately fail on this source —
//       that is recorded and the raw source remains authoritative.)
//
//  Cache layout (Application Support):
//    HostJIT/                          <- `ddiPathURL`, the "DMG-equivalent"
//      DDI/                            <- materialized current suite; this is
//        BuildManifest.plist              exactly the layout
//        Image.dmg                        StikJIT.DDIPaths.default(in:) expects
//        Image.dmg.trustcache             under <ddiPath>/DDI/
//        [Image.dmg.cryptex_info]
//        [Image.dmg.root_hash]
//        MountMethod                   <- "cryptex" | "personalized"
//      Suites/<suite>/...              <- per-suite archive (survives an OS
//                                         upgrade/downgrade suite switch)
//      ddi-metadata.json
//
//  iOS 15 safe: no async URLSession convenience APIs newer than iOS 15, no
//  SwiftUI, no Observation. Downloads run on URLSession's queue; file work is
//  done off the main thread by the caller-facing async API.
//

import Foundation

// MARK: - Suite model

enum LCHostDDISuite: String, CaseIterable {
    case cryptex = "Xcode_iOS_DDI_Cryptex"
    case personalized = "Xcode_iOS_DDI_Personalized"

    var suiteName: String { rawValue }

    /// Value written to the `MountMethod` marker file. Must stay identical to
    /// LCCurrentDDIMountMethod() in StikJITHeadlessSpawner.m and to the marker
    /// StikJITHeadless.downloadDDI writes, otherwise the spawner's
    /// seed-if-needed check treats the cache as stale.
    var mountMethod: String {
        switch self {
        case .cryptex: return "cryptex"
        case .personalized: return "personalized"
        }
    }

    struct FileSpec {
        let name: String
        /// Sanity bounds only — upstream sizes drift between Xcode releases,
        /// so these reject truncated/HTML-error downloads without pinning an
        /// exact byte count that would break on the next DDI refresh.
        let minBytes: Int64
        let maxBytes: Int64
    }

    var fileSpecs: [FileSpec] {
        switch self {
        case .cryptex:
            return [
                FileSpec(name: "BuildManifest.plist", minBytes: 512, maxBytes: 4 * 1024 * 1024),
                FileSpec(name: "Image.dmg", minBytes: 1 * 1024 * 1024, maxBytes: 512 * 1024 * 1024),
                FileSpec(name: "Image.dmg.trustcache", minBytes: 1024, maxBytes: 16 * 1024 * 1024),
                FileSpec(name: "Image.dmg.cryptex_info", minBytes: 16, maxBytes: 4 * 1024 * 1024),
                FileSpec(name: "Image.dmg.root_hash", minBytes: 16, maxBytes: 1024 * 1024),
            ]
        case .personalized:
            return [
                FileSpec(name: "BuildManifest.plist", minBytes: 512, maxBytes: 4 * 1024 * 1024),
                FileSpec(name: "Image.dmg", minBytes: 1 * 1024 * 1024, maxBytes: 512 * 1024 * 1024),
                FileSpec(name: "Image.dmg.trustcache", minBytes: 1024, maxBytes: 16 * 1024 * 1024),
            ]
        }
    }

    var requiredFilenames: [String] { fileSpecs.map { $0.name } }

    /// Files that must NOT be present for this suite. Mirrors
    /// LCDDIDirectoryIsComplete() in the spawner: a Personalized directory
    /// still holding Cryptex leftovers is treated as incomplete there, so we
    /// reject it here too instead of materializing a cache the spawner then
    /// refuses.
    var forbiddenFilenames: [String] {
        switch self {
        case .cryptex: return []
        case .personalized: return ["Image.dmg.cryptex_info", "Image.dmg.root_hash"]
        }
    }

    /// Suite for an OS version, or nil when built-in JIT cannot run at all.
    static func suite(for version: OperatingSystemVersion) -> LCHostDDISuite? {
        if version.majorVersion > 26 || (version.majorVersion == 26 && version.minorVersion >= 4) {
            return .cryptex
        }
        if version.majorVersion > 17 || (version.majorVersion == 17 && version.minorVersion >= 4) {
            return .personalized
        }
        return nil
    }

    static var current: LCHostDDISuite? {
        suite(for: ProcessInfo.processInfo.operatingSystemVersion)
    }
}

// MARK: - Status / errors

struct LCHostDDIStatus {
    let suite: LCHostDDISuite?
    /// Materialized suite directory (`<ddiPathURL>/DDI`).
    let directoryURL: URL
    let isComplete: Bool
    let fileSizes: [String: Int64]
    let mountMethod: String?
    let sourceDescription: String?
    let downloadedAt: Date?

    var totalBytes: Int64 { fileSizes.values.reduce(0, +) }
    var presentCount: Int { fileSizes.count }
    var requiredCount: Int { suite?.requiredFilenames.count ?? 0 }

    var summaryText: String {
        guard let suite = suite else { return "当前 iOS 版本不支持内置 JIT（需 17.4+）" }
        if isComplete {
            return "DDI 已缓存 · \(suite.suiteName) · \(presentCount)/\(requiredCount) 个文件"
        }
        return "DDI 未缓存完整 · \(suite.suiteName) · \(presentCount)/\(requiredCount) 个文件"
    }
}

enum LCHostDDIError: LocalizedError {
    case unsupportedOSVersion(String)
    case downloadFailed(file: String, details: String)
    case validationFailed(file: String, reason: String)
    case cacheWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedOSVersion(let v):
            return "iOS \(v) 不支持内置 StikJIT（需要 iOS 17.4 或更高版本）。"
        case .downloadFailed(let file, let details):
            return "DDI 文件 \(file) 下载失败：\(details)"
        case .validationFailed(let file, let reason):
            return "DDI 文件 \(file) 校验失败：\(reason)"
        case .cacheWriteFailed(let details):
            return "DDI 缓存写入失败：\(details)"
        }
    }
}

// MARK: - Manager

final class LCHostDDIManager {
    static let shared = LCHostDDIManager()

    /// Progress: fraction 0...1 across the whole suite, plus a status line.
    typealias ProgressHandler = (_ fraction: Double, _ status: String) -> Void

    private let fileManager = FileManager.default
    private let lock = NSLock()
    private var inFlight: Task<LCHostDDIStatus, Error>?
    private var inFlightID: UUID?
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.waitsForConnectivity = false
        config.httpAdditionalHeaders = ["User-Agent": "LiveContainer-HostJIT"]
        session = URLSession(configuration: config)
    }

    // MARK: Paths

    /// Application Support/HostJIT — pass this as `ddiPath` wherever the old
    /// code passed `SideStore/Documents/DMG`. DDIPaths.default(in:) appends
    /// `DDI/`, which is where `materializedDirectoryURL` points.
    var ddiPathURL: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("HostJIT", isDirectory: true)
    }

    var materializedDirectoryURL: URL {
        ddiPathURL.appendingPathComponent("DDI", isDirectory: true)
    }

    func suiteArchiveURL(_ suite: LCHostDDISuite) -> URL {
        ddiPathURL
            .appendingPathComponent("Suites", isDirectory: true)
            .appendingPathComponent(suite.suiteName, isDirectory: true)
    }

    private var metadataURL: URL {
        ddiPathURL.appendingPathComponent("ddi-metadata.json")
    }

    // MARK: Status (synchronous, cheap — safe to call from UI)

    func status() -> LCHostDDIStatus {
        let suite = LCHostDDISuite.current
        let dir = materializedDirectoryURL
        var sizes: [String: Int64] = [:]
        if let suite = suite {
            for name in suite.requiredFilenames {
                if let size = fileSize(dir.appendingPathComponent(name)) {
                    sizes[name] = size
                }
            }
        }
        let meta = loadMetadata()
        return LCHostDDIStatus(
            suite: suite,
            directoryURL: dir,
            isComplete: suite.map { validate(directory: dir, suite: $0) == nil } ?? false,
            fileSizes: sizes,
            mountMethod: readMountMethod(in: dir),
            sourceDescription: meta?.source,
            downloadedAt: meta?.downloadedAt
        )
    }

    var isCachedAndComplete: Bool { status().isComplete }

    // MARK: Ensure (download if needed)

    /// Returns a complete, validated DDI cache for the running iOS version,
    /// downloading it first if necessary. Concurrent callers share one
    /// in-flight download. With `forceRedownload`, the archive for the
    /// current suite is fetched again even if a valid cache exists (the old
    /// cache is only replaced after the new suite validates, so a failed
    /// forced refresh never leaves the device without a DDI).
    func ensureDDI(forceRedownload: Bool = false,
                   progress: ProgressHandler? = nil) async throws -> LCHostDDIStatus {
        lock.lock()
        if let existing = inFlight {
            lock.unlock()
            return try await existing.value
        }
        let task = Task<LCHostDDIStatus, Error> { [weak self] in
            guard let self = self else { throw LCHostDDIError.cacheWriteFailed("manager deallocated") }
            return try await self.performEnsure(forceRedownload: forceRedownload, progress: progress)
        }
        let taskID = UUID()
        inFlight = task
        inFlightID = taskID
        lock.unlock()
        defer {
            lock.lock()
            if inFlightID == taskID {
                inFlight = nil
                inFlightID = nil
            }
            lock.unlock()
        }
        return try await task.value
    }

    private func performEnsure(forceRedownload: Bool,
                               progress: ProgressHandler?) async throws -> LCHostDDIStatus {
        guard let suite = LCHostDDISuite.current else {
            let v = ProcessInfo.processInfo.operatingSystemVersion
            throw LCHostDDIError.unsupportedOSVersion("\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
        }

        if !forceRedownload {
            // Fast path: materialized cache already valid.
            if validate(directory: materializedDirectoryURL, suite: suite) == nil {
                progress?(1.0, "DDI 已缓存")
                return status()
            }
            // Archive for this suite valid (e.g. after an OS suite switch
            // back) — materialize without touching the network.
            let archive = suiteArchiveURL(suite)
            if validate(directory: archive, suite: suite) == nil {
                try materialize(from: archive, suite: suite)
                progress?(1.0, "DDI 已从本地缓存恢复")
                return status()
            }
        }

        progress?(0.0, "正在下载 DDI（\(suite.suiteName)）…")
        let staging = ddiPathURL.appendingPathComponent(".staging-\(suite.suiteName)-\(UUID().uuidString)",
                                                        isDirectory: true)
        try createDirectory(staging)
        defer { try? fileManager.removeItem(at: staging) }

        var sourcesUsed: [String] = []
        let specs = suite.fileSpecs
        for (index, spec) in specs.enumerated() {
            let source = try await downloadFile(spec: spec, suite: suite,
                                                into: staging.appendingPathComponent(spec.name))
            sourcesUsed.append("\(spec.name)←\(source)")
            progress?(Double(index + 1) / Double(specs.count),
                      "已下载 \(spec.name)（\(index + 1)/\(specs.count)）")
        }

        // Whole-suite validation before anything replaces the live cache.
        if let problem = validate(directory: staging, suite: suite) {
            throw LCHostDDIError.validationFailed(file: suite.suiteName, reason: problem)
        }
        try writeMountMethod(suite.mountMethod, in: staging)

        // Swap staging into the per-suite archive, then materialize.
        let archive = suiteArchiveURL(suite)
        try createDirectory(archive.deletingLastPathComponent())
        try swapDirectory(staging: staging, into: archive)
        try materialize(from: archive, suite: suite)
        saveMetadata(suite: suite, source: sourcesUsed.joined(separator: ", "))
        progress?(1.0, "DDI 下载完成")
        return status()
    }

    // MARK: Legacy bridge (pre-rewire spawner compatibility)

    /// Copies the materialized cache into the location the *current*
    /// StikJITHeadlessSpawner hardcodes (`<docPath>/SideStore/Documents/DMG/DDI`),
    /// so the existing helper path works unchanged until the spawner is
    /// rewired to take `ddiPathURL` (and to issue a sandbox-extension token
    /// for Application Support/HostJIT the way it already does for
    /// SideStore/Documents and Documents/StikJIT).
    ///
    /// No-op when the legacy directory already holds the same complete suite
    /// with a matching MountMethod marker — which is also exactly the
    /// condition under which the spawner's seedBundledDDIIfNeeded returns
    /// early, so a bridged cache is never overwritten by BundledDDI seeding.
    @discardableResult
    func installIntoLegacySideStoreDMG(docPath: URL) throws -> Bool {
        guard let suite = LCHostDDISuite.current else { return false }
        guard validate(directory: materializedDirectoryURL, suite: suite) == nil else { return false }
        let legacyDDI = docPath
            .appendingPathComponent("SideStore/Documents/DMG/DDI", isDirectory: true)
        if validate(directory: legacyDDI, suite: suite) == nil,
           readMountMethod(in: legacyDDI) == suite.mountMethod {
            return false
        }
        try createDirectory(legacyDDI.deletingLastPathComponent())
        let staging = legacyDDI.deletingLastPathComponent()
            .appendingPathComponent(".DDI-staging-\(UUID().uuidString)", isDirectory: true)
        try copyDirectory(from: materializedDirectoryURL, to: staging)
        defer { try? fileManager.removeItem(at: staging) }
        try swapDirectory(staging: staging, into: legacyDDI)
        return true
    }

    /// Removes the downloaded cache (archive + materialized). Does not touch
    /// the legacy SideStore/Documents/DMG copy; the spawner's resetDDI
    /// operation owns that one until the rewire.
    func clearCache() throws {
        lock.lock()
        let busy = inFlight != nil
        lock.unlock()
        guard !busy else { throw LCHostDDIError.cacheWriteFailed("DDI 正在下载中，无法清除缓存") }
        if fileManager.fileExists(atPath: ddiPathURL.path) {
            try fileManager.removeItem(at: ddiPathURL)
        }
    }

    // MARK: Download

    private func candidateURLs(suite: LCHostDDISuite, file: String) -> [(label: String, url: URL)] {
        let path = "PersonalizedImages/\(suite.suiteName)/\(file)"
        var result: [(String, URL)] = []
        if let raw = URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/\(path)") {
            result.append(("raw.githubusercontent.com", raw))
        }
        if let cdn = URL(string: "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/\(path)") {
            result.append(("cdn.jsdelivr.net", cdn))
        }
        return result
    }

    /// Downloads one file, trying each source in order. Returns the label of
    /// the source that produced a validated file.
    private func downloadFile(spec: LCHostDDISuite.FileSpec,
                              suite: LCHostDDISuite,
                              into destination: URL) async throws -> String {
        var failures: [String] = []
        for candidate in candidateURLs(suite: suite, file: spec.name) {
            do {
                let tempURL = try await download(candidate.url)
                defer { try? fileManager.removeItem(at: tempURL) }
                if let problem = validate(fileAt: tempURL, spec: spec) {
                    throw LCHostDDIError.validationFailed(file: spec.name, reason: problem)
                }
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.moveItem(at: tempURL, to: destination)
                return candidate.label
            } catch {
                failures.append("\(candidate.label): \(error.localizedDescription)")
            }
        }
        throw LCHostDDIError.downloadFailed(file: spec.name,
                                            details: failures.joined(separator: "；"))
    }

    private func download(_ url: URL) async throws -> URL {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let session = self.session
        return try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: request) { tempURL, response, error in
                if let error = error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: LCHostDDIError.downloadFailed(
                        file: url.lastPathComponent, details: "无 HTTP 响应"))
                    return
                }
                guard http.statusCode == 200 else {
                    continuation.resume(throwing: LCHostDDIError.downloadFailed(
                        file: url.lastPathComponent, details: "HTTP \(http.statusCode)"))
                    return
                }
                guard let tempURL = tempURL else {
                    continuation.resume(throwing: LCHostDDIError.downloadFailed(
                        file: url.lastPathComponent, details: "下载无临时文件"))
                    return
                }
                // URLSession deletes the temp file when this handler returns;
                // move it somewhere we own first.
                let owned = FileManager.default.temporaryDirectory
                    .appendingPathComponent("hostjit-ddi-\(UUID().uuidString)")
                do {
                    try FileManager.default.moveItem(at: tempURL, to: owned)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // Content-Length cross-check catches truncated transfers that
                // still ended with a 200.
                let downloadedSize = ((try? FileManager.default
                    .attributesOfItem(atPath: owned.path))?[.size] as? NSNumber)?.int64Value
                if http.expectedContentLength > 0,
                   let size = downloadedSize,
                   size != http.expectedContentLength {
                    try? FileManager.default.removeItem(at: owned)
                    continuation.resume(throwing: LCHostDDIError.validationFailed(
                        file: url.lastPathComponent,
                        reason: "大小与 Content-Length 不符（\(size) ≠ \(http.expectedContentLength)）"))
                    return
                }
                continuation.resume(returning: owned)
            }
            task.resume()
        }
    }

    // MARK: Validation

    /// Returns nil when `directory` holds a complete, sane suite; otherwise a
    /// human-readable reason. Size bounds + MountMethod + manifest parse +
    /// forbidden-leftover check (see `forbiddenFilenames`).
    func validate(directory: URL, suite: LCHostDDISuite) -> String? {
        for spec in suite.fileSpecs {
            if let problem = validate(fileAt: directory.appendingPathComponent(spec.name), spec: spec) {
                return problem
            }
        }
        for extra in suite.forbiddenFilenames
        where fileManager.fileExists(atPath: directory.appendingPathComponent(extra).path) {
            return "存在不应出现的残留文件 \(extra)（套件不匹配）"
        }
        if let marker = readMountMethod(in: directory), marker != suite.mountMethod {
            return "MountMethod 为 \(marker)，与当前套件 \(suite.mountMethod) 不符"
        }
        return nil
    }

    private func validate(fileAt url: URL, spec: LCHostDDISuite.FileSpec) -> String? {
        guard let size = fileSize(url) else { return "缺少文件 \(spec.name)" }
        if size < spec.minBytes {
            return "\(spec.name) 过小（\(size) B < \(spec.minBytes) B），疑似截断或错误页"
        }
        if size > spec.maxBytes {
            return "\(spec.name) 过大（\(size) B > \(spec.maxBytes) B）"
        }
        // Reject HTML/JSON error bodies served with a 200 (CDN soft-404s).
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            let head = handle.readData(ofLength: 64)
            if let first = head.first, first == UInt8(ascii: "<") || first == UInt8(ascii: "{") {
                if spec.name != "BuildManifest.plist" || first == UInt8(ascii: "{") {
                    return "\(spec.name) 内容疑似 HTML/JSON 错误页"
                }
            }
        }
        if spec.name == "BuildManifest.plist" {
            guard let data = try? Data(contentsOf: url),
                  (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) != nil
            else {
                return "BuildManifest.plist 不是有效的 plist"
            }
        }
        return nil
    }

    // MARK: Filesystem helpers

    private func fileSize(_ url: URL) -> Int64? {
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value
        else { return nil }
        return size
    }

    private func createDirectory(_ url: URL) throws {
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw LCHostDDIError.cacheWriteFailed("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func copyDirectory(from source: URL, to destination: URL) throws {
        try createDirectory(destination)
        for name in try fileManager.contentsOfDirectory(atPath: source.path) {
            try fileManager.copyItem(at: source.appendingPathComponent(name),
                                     to: destination.appendingPathComponent(name))
        }
    }

    /// Replaces `destination` with `staging` (same volume). The previous
    /// directory is kept until the new one is in place, then removed.
    private func swapDirectory(staging: URL, into destination: URL) throws {
        let backup = destination.deletingLastPathComponent()
            .appendingPathComponent(".backup-\(destination.lastPathComponent)-\(UUID().uuidString)",
                                    isDirectory: true)
        var movedOld = false
        do {
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.moveItem(at: destination, to: backup)
                movedOld = true
            }
            try fileManager.moveItem(at: staging, to: destination)
        } catch {
            if movedOld, !fileManager.fileExists(atPath: destination.path) {
                try? fileManager.moveItem(at: backup, to: destination)
            }
            throw LCHostDDIError.cacheWriteFailed(error.localizedDescription)
        }
        if movedOld { try? fileManager.removeItem(at: backup) }
    }

    private func materialize(from archive: URL, suite: LCHostDDISuite) throws {
        if validate(directory: materializedDirectoryURL, suite: suite) == nil,
           readMountMethod(in: materializedDirectoryURL) == suite.mountMethod {
            return
        }
        try createDirectory(ddiPathURL)
        let staging = ddiPathURL.appendingPathComponent(".materialize-\(UUID().uuidString)",
                                                        isDirectory: true)
        try copyDirectory(from: archive, to: staging)
        defer { try? fileManager.removeItem(at: staging) }
        try writeMountMethod(suite.mountMethod, in: staging)
        try swapDirectory(staging: staging, into: materializedDirectoryURL)
    }

    private func readMountMethod(in directory: URL) -> String? {
        let url = directory.appendingPathComponent("MountMethod")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func writeMountMethod(_ method: String, in directory: URL) throws {
        do {
            try method.write(to: directory.appendingPathComponent("MountMethod"),
                             atomically: true, encoding: .utf8)
        } catch {
            throw LCHostDDIError.cacheWriteFailed("MountMethod: \(error.localizedDescription)")
        }
    }

    // MARK: Metadata

    private struct Metadata: Codable {
        var suite: String
        var source: String
        var downloadedAt: Date
    }

    private func saveMetadata(suite: LCHostDDISuite, source: String) {
        let meta = Metadata(suite: suite.suiteName, source: source, downloadedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(meta) {
            try? createDirectory(ddiPathURL)
            try? data.write(to: metadataURL, options: [.atomic])
        }
    }

    private func loadMetadata() -> Metadata? {
        guard let data = try? Data(contentsOf: metadataURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Metadata.self, from: data)
    }
}
