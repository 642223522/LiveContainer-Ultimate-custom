//
//  LCStoreParsing.swift
//  LiveContainer V21 — 源解析：AltStore JSON + GitHub Releases
//
//  纯函数层：不碰网络、不碰 UI，方便单测（见 Tests/LCStoreV21Tests.swift）。
//  容错原则：单个 app 字段缺失只丢这个 app，不让整个源挂掉；
//  源本身没有 name/apps 才算 malformed。
//

import Foundation

// MARK: - 输入规范化

enum LCStoreLocatorNormalizer {

    /// AltStore 源地址。接受：
    /// - https://example.com/apps.json
    /// - example.com/apps.json            （自动补 https://）
    /// - altstore://source?url=<encoded>  （也认 sidestore:// / livecontainer:// 的同形链接，
    ///   只是拆出里面的 url，不引入任何 Side 相关逻辑）
    static func normalizeAltStoreURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        if let unwrapped = unwrapSourceDeepLink(s) {
            s = unwrapped
        }
        if !s.contains("://") {
            s = "https://" + s
        }
        guard let url = URL(string: s),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            return nil
        }
        // http 只放行本机/局域网调试源；公网 http 源直接拒绝，避免明文下载 IPA。
        if scheme == "http", let host = url.host, !isLocalHost(host) {
            return nil
        }
        return url
    }

    /// GitHub 仓库。接受：
    /// - owner/repo
    /// - https://github.com/owner/repo(.git)(/releases/...)
    /// - git@github.com:owner/repo.git
    /// 返回 "owner/repo"（保留原始大小写，去重时再 lowercased）。
    static func normalizeGitHubRepo(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }

        if s.hasPrefix("git@github.com:") {
            s = String(s.dropFirst("git@github.com:".count))
        } else if let url = URL(string: s), url.host?.lowercased() == "github.com" {
            s = url.path
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if s.hasSuffix(".git") { s = String(s.dropLast(4)) }

        let parts = s.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        let owner = parts[0]
        var repo = parts[1]
        if repo.hasSuffix(".git") { repo = String(repo.dropLast(4)) }

        // GitHub 命名规则的宽松版：字母数字、-、_、.；owner 不能以 - 开头结尾。
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard !owner.isEmpty, !repo.isEmpty,
              owner.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              repo.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              !owner.hasPrefix("-"), !owner.hasSuffix("-") else {
            return nil
        }
        return "\(owner)/\(repo)"
    }

    static func unwrapSourceDeepLink(_ s: String) -> String? {
        guard let comps = URLComponents(string: s),
              let scheme = comps.scheme?.lowercased(),
              ["altstore", "sidestore", "livecontainer", "livecontainer2", "livecontainer3"].contains(scheme),
              let host = comps.host?.lowercased(),
              host == "source" || host == "sources",
              let value = comps.queryItems?.first(where: { $0.name == "url" })?.value,
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "localhost" || h.hasSuffix(".local")
            || h.hasPrefix("192.168.") || h.hasPrefix("10.")
            || h.hasPrefix("172.16.") || h.hasPrefix("172.17.")
            || h.hasPrefix("172.18.") || h.hasPrefix("172.19.")
            || h.hasPrefix("172.2") || h.hasPrefix("172.30.") || h.hasPrefix("172.31.")
            || h == "127.0.0.1"
    }
}

// MARK: - 日期 / URL 小工具

enum LCStoreParsingUtil {
    static func parseDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: raw) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        for fmt in ["yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            f.dateFormat = fmt
            if let d = f.date(from: raw) { return d }
        }
        return nil
    }

    /// 相对 URL 按源地址解析；已经是绝对 URL 就原样返回。
    static func resolve(_ raw: String?, base: URL?) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        if let abs = URL(string: raw), abs.scheme != nil { return abs }
        guard let base else { return URL(string: raw) }
        return URL(string: raw, relativeTo: base)?.absoluteURL
    }

    static func fileName(from url: URL, fallback: String) -> String {
        let name = url.lastPathComponent
        let lower = name.lowercased()
        if (lower.hasSuffix(".ipa") || lower.hasSuffix(".tipa")
            || lower.hasSuffix(".gnoixplugin")
            || lower.hasSuffix(".fhgplugin") || lower.hasSuffix(".zip")),
           name.count > 4 { return name }
        let safe = fallback
            .components(separatedBy: CharacterSet(charactersIn: "/\\:"))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        return (safe.isEmpty ? "app" : safe) + ".ipa"
    }
}

// MARK: - AltStore 源 DTO（宽容解码）

private struct LCAltStoreSourceDTO: Decodable {
    var name: String?
    var identifier: String?
    var iconURL: String?
    var featuredApps: [String]?
    var apps: [LCAltStoreAppDTO]?
}

private struct LCAltStoreAppDTO: Decodable {
    var name: String?
    var bundleIdentifier: String?
    var developerName: String?
    var subtitle: String?
    var localizedDescription: String?
    var iconURL: String?
    var category: String?
    var beta: Bool?
    var screenshots: LCAltStoreScreenshotsDTO?
    var screenshotURLs: [String]?
    var versions: [LCAltStoreVersionDTO]?
    // legacy 扁平格式：版本字段直接挂在 app 上
    var version: String?
    var buildVersion: String?
    var versionDate: String?
    var versionDescription: String?
    var downloadURL: String?
    var size: LCStoreFlexibleInt64?
    var minOSVersion: String?
    var sha256: String?
}

private struct LCAltStoreVersionDTO: Decodable {
    var version: String?
    var buildVersion: String?
    var date: String?
    var localizedDescription: String?
    var downloadURL: String?
    var size: LCStoreFlexibleInt64?
    var minOSVersion: String?
    var sha256: String?
}

/// screenshots 两种形态都见过：["url", ...] 或 {"iphone": [...], "ipad": [...]}
private struct LCAltStoreScreenshotsDTO: Decodable {
    var urls: [String] = []

    init(from decoder: Decoder) throws {
        if let list = try? decoder.singleValueContainer().decode([String].self) {
            urls = list
            return
        }
        let container = try decoder.container(keyedBy: DynamicKey.self)
        // iphone 优先，其次 ipad，再兜底其它键（顺序不稳定时至少有图）
        for key in ["iphone", "ipad"] {
            if let k = DynamicKey(stringValue: key),
               let list = try? container.decode([String].self, forKey: k),
               !list.isEmpty {
                urls = list
                return
            }
        }
        for k in container.allKeys {
            if let list = try? container.decode([String].self, forKey: k), !list.isEmpty {
                urls = list
                return
            }
        }
    }

    private struct DynamicKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
}

/// size 有时是数字、有时是字符串，两种都吃。
private struct LCStoreFlexibleInt64: Decodable {
    var value: Int64?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let n = try? c.decode(Int64.self) { value = n; return }
        if let d = try? c.decode(Double.self) { value = Int64(d); return }
        if let s = try? c.decode(String.self) { value = Int64(s) }
    }
}

// MARK: - AltStore 解析入口

enum LCStoreAltStoreParser {
    static func parse(data: Data, record: LCStoreSourceRecord) throws -> LCStoreCatalog {
        let dto: LCAltStoreSourceDTO
        do {
            dto = try JSONDecoder().decode(LCAltStoreSourceDTO.self, from: data)
        } catch {
            throw LCStoreError.malformedSource(error.localizedDescription)
        }
        guard let rawApps = dto.apps else {
            throw LCStoreError.malformedSource("missing \"apps\" array")
        }
        let base = URL(string: record.locator)
        var apps: [LCStoreApp] = []
        for raw in rawApps {
            guard let app = buildApp(raw, record: record, base: base,
                                     sourceName: dto.name ?? record.locator) else {
                continue // 单个 app 坏掉不拖垮整个源
            }
            apps.append(app)
        }
        // featuredApps 排前面，其余保持源内顺序
        if let featured = dto.featuredApps, !featured.isEmpty {
            let rank = Dictionary(uniqueKeysWithValues: featured.enumerated().map { ($1, $0) })
            apps.sort {
                (rank[$0.bundleIdentifier ?? ""] ?? Int.max)
                    < (rank[$1.bundleIdentifier ?? ""] ?? Int.max)
            }
        }
        return LCStoreCatalog(
            record: record,
            name: dto.name ?? record.locator,
            iconURL: LCStoreParsingUtil.resolve(dto.iconURL, base: base),
            apps: apps,
            fetchedAt: Date(),
            errorMessage: nil
        )
    }

    private static func buildApp(_ raw: LCAltStoreAppDTO,
                                 record: LCStoreSourceRecord,
                                 base: URL?,
                                 sourceName: String) -> LCStoreApp? {
        guard let name = raw.name, !name.isEmpty else { return nil }

        var versions: [LCStoreVersion] = []
        if let list = raw.versions, !list.isEmpty {
            for v in list {
                guard let version = v.version,
                      let url = LCStoreParsingUtil.resolve(v.downloadURL, base: base) else {
                    continue
                }
                versions.append(LCStoreVersion(
                    version: version,
                    buildVersion: v.buildVersion,
                    date: LCStoreParsingUtil.parseDate(v.date),
                    localizedDescription: v.localizedDescription,
                    downloadURL: url,
                    size: v.size?.value,
                    minOSVersion: v.minOSVersion,
                    sha256: v.sha256?.lowercased(),
                    fileName: LCStoreParsingUtil.fileName(from: url, fallback: name)
                ))
            }
        } else if let version = raw.version,
                  let url = LCStoreParsingUtil.resolve(raw.downloadURL, base: base) {
            // legacy 扁平格式
            versions.append(LCStoreVersion(
                version: version,
                buildVersion: raw.buildVersion,
                date: LCStoreParsingUtil.parseDate(raw.versionDate),
                localizedDescription: raw.versionDescription,
                downloadURL: url,
                size: raw.size?.value,
                minOSVersion: raw.minOSVersion,
                sha256: raw.sha256?.lowercased(),
                fileName: LCStoreParsingUtil.fileName(from: url, fallback: name)
            ))
        }
        guard !versions.isEmpty else { return nil }

        let shots = (raw.screenshots?.urls ?? raw.screenshotURLs ?? [])
            .compactMap { LCStoreParsingUtil.resolve($0, base: base) }

        return LCStoreApp(
            id: "\(record.id.uuidString)|\(raw.bundleIdentifier ?? name)",
            sourceRecordID: record.id,
            sourceName: sourceName,
            name: name,
            bundleIdentifier: raw.bundleIdentifier,
            developerName: raw.developerName,
            subtitle: raw.subtitle,
            localizedDescription: raw.localizedDescription,
            iconURL: LCStoreParsingUtil.resolve(raw.iconURL, base: base),
            screenshotURLs: shots,
            category: raw.category,
            isBeta: raw.beta ?? false,
            versions: versions
        )
    }
}

// MARK: - GitHub Releases DTO + 解析

private struct LCGitHubReleaseDTO: Decodable {
    var tagName: String?
    var name: String?
    var body: String?
    var draft: Bool?
    var prerelease: Bool?
    var publishedAt: String?
    var htmlURL: String?
    var assets: [LCGitHubAssetDTO]?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name, body, draft, prerelease
        case publishedAt = "published_at"
        case htmlURL = "html_url"
        case assets
    }
}

private struct LCGitHubAssetDTO: Decodable {
    var name: String?
    var size: Int64?
    var browserDownloadURL: String?
    var digest: String?   // 新版 API: "sha256:<hex>"

    enum CodingKeys: String, CodingKey {
        case name, size, digest
        case browserDownloadURL = "browser_download_url"
    }
}

enum LCStoreGitHubParser {
    /// 一个仓库 = 商店里一个 app；每个 release = 一个版本条目，
    /// 该 release 的全部附件（不只 .ipa）挂在版本下展开显示。
    static func parse(data: Data, record: LCStoreSourceRecord) throws -> LCStoreCatalog {
        let releases: [LCGitHubReleaseDTO]
        do {
            releases = try JSONDecoder().decode([LCGitHubReleaseDTO].self, from: data)
        } catch {
            throw LCStoreError.malformedSource(error.localizedDescription)
        }

        let parts = record.locator.split(separator: "/").map(String.init)
        let owner = parts.first ?? ""
        let repo = parts.count > 1 ? parts[1] : record.locator

        var versions: [LCStoreVersion] = []
        for release in releases {
            if release.draft == true { continue }
            if release.prerelease == true, !record.includePrereleases { continue }
            let tag = release.tagName ?? release.name ?? ""
            let versionString = tag.hasPrefix("v") || tag.hasPrefix("V")
                ? String(tag.dropFirst()) : tag
            // V24: pull ALL assets, not only .ipa. One version per
            // release; attachments listed under it when expanded.
            let assets: [LCStoreAsset] = (release.assets ?? []).compactMap { asset in
                guard let rawURL = asset.browserDownloadURL,
                      let url = URL(string: rawURL) else { return nil }
                var sha: String?
                if let digest = asset.digest, digest.lowercased().hasPrefix("sha256:") {
                    sha = String(digest.dropFirst("sha256:".count)).lowercased()
                }
                return LCStoreAsset(
                    name: asset.name ?? url.lastPathComponent,
                    downloadURL: url,
                    size: asset.size,
                    sha256: sha)
            }
            let primary = assets.first(where: { $0.isIPA }) ?? assets.first
            let notes = (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            versions.append(LCStoreVersion(
                version: versionString.isEmpty ? (primary?.name ?? "unknown") : versionString,
                buildVersion: nil,
                date: LCStoreParsingUtil.parseDate(release.publishedAt),
                localizedDescription: notes.isEmpty ? nil : notes,
                downloadURL: primary?.downloadURL
                    ?? URL(string: release.htmlURL ?? "https://github.com/\(record.locator)")!,
                size: primary?.size,
                minOSVersion: nil,
                sha256: primary?.sha256,
                fileName: primary?.name ?? (versionString.isEmpty ? repo : versionString),
                assets: assets
            ))
        }
        // API 本身按创建时间倒序；再按日期兜底排一次，保证 versions[0] 最新
        versions.sort { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }

        var apps: [LCStoreApp] = []
        if !versions.isEmpty {
            apps.append(LCStoreApp(
                id: "\(record.id.uuidString)|github:\(record.locator.lowercased())",
                sourceRecordID: record.id,
                sourceName: record.locator,
                name: repo,
                bundleIdentifier: nil,
                developerName: owner,
                subtitle: record.locator,
                localizedDescription: record.remark.isEmpty ? nil : record.remark,
                iconURL: URL(string: "https://github.com/\(owner).png?size=128"),
                screenshotURLs: [],
                category: nil,
                isBeta: false,
                versions: versions
            ))
        }
        return LCStoreCatalog(
            record: record,
            name: record.locator,
            iconURL: URL(string: "https://github.com/\(owner).png?size=128"),
            apps: apps,
            fetchedAt: Date(),
            errorMessage: versions.isEmpty
                ? LCStoreL10n("lc.store.github.noIPA",
                              "这个仓库还没有 Release（或都在 prerelease 里，可在管理页打开包含预发布）")
                : nil
        )
    }
}
