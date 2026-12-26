//
//  LCV22Sources.swift
//  LiveContainer 缝合怪 V22 — 扩展源解析 + GitHub Token / 配额
//
//  范围（单文件、无外部依赖、iOS 15+ API）：
//  1. 越狱源：Sileo / Zebra 的 apt `Packages` 文本格式（stanza 字段），
//     以及 Sileo depiction JSON（DepictionTabView 等视图树的描述/截图抽取）。
//  2. Feather / ESign 源 JSON：`apps` 数组的各种键名变体
//     （bundleId/bid、down/download、icon、desc 等），顶层也可是裸数组
//     或 data/list/items 包裹。
//  3. TrollStore 源 JSON：同为 apps 数组，下载多为 .tipa，按 URL/扩展名识别。
//  4. 自动识别：`LCV22SourceParser.parse(data:sourceURL:)` 按内容嗅探 +
//     URL 提示判定格式，统一产出 `[LCV22ParsedApp]`，并可转成既有的
//     `[LCStoreApp]`（StoreV21 类型）直接喂商店列表。
//  5. GitHub Token：只存 Keychain generic password，绝不写日志/Defaults；
//     配额走 `GET https://api.github.com/rate_limit`，有 token 带 Bearer，
//     没有就走未认证（60 次/小时）。设置页 `LCV22GitHubSettingsView`。
//
//  约定：解析层是纯函数（不碰网络/UI）；单个 app 字段坏掉只丢这个 app；
//  压缩过的 Packages（.gz/.bz2/.xz）需调用方先解压，本文件只吃明文，
//  遇到压缩魔数会明确抛错而不是假装解析成功。
//

import Foundation
import Security
import SwiftUI

// MARK: - 格式与结果类型

enum LCV22SourceFormat: String, Equatable {
    case aptPackages      // Sileo/Zebra apt Packages 文本
    case sileoDepiction   // Sileo depiction JSON（单个包的详情，不是源列表）
    case featherESign     // Feather / ESign / 同类签名源 JSON
    case trollStore       // TrollStore 源 JSON（.tipa 为主）
    case altStoreLike     // 带 versions 数组的 AltStore 形 JSON（兜底兼容）
    case pluginIndex      // V35 插件聚合索引 JSON（plugins 数组/单插件元数据）
    case unknown

    var displayName: String {
        switch self {
        case .aptPackages:    return LCStoreL10n("lc.v22.format.apt", "越狱源（Sileo/Zebra）")
        case .sileoDepiction: return LCStoreL10n("lc.v22.format.depiction", "Sileo Depiction")
        case .featherESign:   return LCStoreL10n("lc.v22.format.feather", "Feather/ESign 源")
        case .trollStore:     return LCStoreL10n("lc.v22.format.troll", "TrollStore 源")
        case .altStoreLike:   return LCStoreL10n("lc.v22.format.altstore", "AltStore 形源")
        case .pluginIndex:    return LCStoreL10n("lc.v22.format.plugin", "扩展索引源")
        case .unknown:        return LCStoreL10n("lc.v22.format.unknown", "未知格式")
        }
    }
}

/// 各格式统一后的扁平 app 条目：一个条目 = 一个可下载版本。
/// 同一 app 的多版本是多条（apt 多 stanza / JSON versions 数组都会展开），
/// 转 `LCStoreApp` 时再按 bundleId+名称合并回 versions。
struct LCV22ParsedApp: Identifiable, Equatable, Hashable {
    var name: String
    var bundleId: String?
    var version: String
    var downloadURL: URL
    var iconURL: URL?
    var description: String?
    // 以下为可选富信息，没有就为 nil/空，不编造。
    var developerName: String?
    var subtitle: String?
    var screenshotURLs: [URL] = []
    var category: String?
    var size: Int64?
    var sha256: String?
    var minOSVersion: String?
    var date: Date?
    /// apt 的 SileoDepiction / Depiction 链接；拿到 depiction JSON 后
    /// 用 `LCV22SourceParser.enrich(_:withDepictionData:)` 回填描述与截图。
    var depictionURL: URL?
    var format: LCV22SourceFormat = .unknown

    var id: String {
        "\(bundleId ?? name)|\(version)|\(downloadURL.absoluteString)"
    }

    /// 建议保存的文件名：优先用下载 URL 最后一段（.ipa/.tipa/.deb 都保留）。
    var fileName: String {
        let last = downloadURL.lastPathComponent
        let ext = (last as NSString).pathExtension.lowercased()
        if ["ipa", "tipa", "deb", "gnoixplugin", "fhgplugin", "zip"].contains(ext), last.count > ext.count + 1 {
            return last
        }
        return LCStoreParsingUtil.fileName(from: downloadURL, fallback: name)
    }
}

struct LCV22ParseResult: Equatable {
    var format: LCV22SourceFormat
    var sourceName: String?
    var sourceIconURL: URL?
    var apps: [LCV22ParsedApp]
    /// format == .sileoDepiction 时有值（此时 apps 为空）。
    var depiction: LCV22SileoDepiction?
}

/// Sileo depiction JSON 抽出的可用部分（其余视图类型忽略，不报错）。
struct LCV22SileoDepiction: Equatable {
    var description: String?
    var screenshotURLs: [URL] = []
    var headerImageURL: URL?
    var tintColorHex: String?
}

enum LCV22SourceError: LocalizedError, Equatable {
    case emptyData
    case unsupportedCompression(String)
    case unrecognizedFormat
    case malformed(String)
    case noAppsFound(LCV22SourceFormat)

    var errorDescription: String? {
        switch self {
        case .emptyData:
            return LCStoreL10n("lc.v22.error.empty", "源内容为空")
        case .unsupportedCompression(let kind):
            return LCStoreL10n("lc.v22.error.compressed", "源是压缩格式（")
                + kind
                + LCStoreL10n("lc.v22.error.compressedAfter", "），需先解压再解析")
        case .unrecognizedFormat:
            return LCStoreL10n("lc.v22.error.unrecognized",
                               "无法识别的源格式（不是 Packages / Feather·ESign / TrollStore / AltStore JSON）")
        case .malformed(let detail):
            return LCStoreL10n("lc.v22.error.malformed", "源格式不正确：") + detail
        case .noAppsFound(let format):
            return LCStoreL10n("lc.v22.error.noApps", "源里没有可下载的应用（格式：")
                + format.displayName + "）"
        }
    }
}

// MARK: - 自动识别入口

enum LCV22SourceParser {

    /// 主入口：按内容 + URL 提示自动识别格式。
    /// - Parameters:
    ///   - data: 源文件原始字节（Packages 需为解压后的明文）。
    ///   - sourceURL: 源地址，用于相对 URL 解析与格式提示，可为 nil。
    static func parse(data: Data, sourceURL: URL?) throws -> LCV22ParseResult {
        guard !data.isEmpty else { throw LCV22SourceError.emptyData }
        // V23: compressed Packages (.gz/.bz2/.xz/.zst) decompress
        // in-process via libarchive, then parse as plain text.
        var data = data
        if let kind = compressionKind(of: data) {
            guard let decompressed = LCDecompressData(data), !decompressed.isEmpty else {
                throw LCV22SourceError.unsupportedCompression(kind)
            }
            data = decompressed
        }

        let trimmed = trimmedData(data)
        if let first = trimmed.first, first == 0x7B || first == 0x5B { // { 或 [
            return try parseJSON(data: trimmed, sourceURL: sourceURL)
        }
        // 非 JSON：只认 apt Packages 文本。
        if looksLikeAptPackages(trimmed) || isPackagesURL(sourceURL) {
            let apps = try parseAptPackages(data: trimmed, sourceURL: sourceURL)
            guard !apps.isEmpty else { throw LCV22SourceError.noAppsFound(.aptPackages) }
            return LCV22ParseResult(format: .aptPackages, sourceName: nil,
                                    sourceIconURL: nil, apps: apps, depiction: nil)
        }
        throw LCV22SourceError.unrecognizedFormat
    }

    /// 只要 app 列表时的便捷入口。
    static func parseApps(data: Data, sourceURL: URL?) throws -> [LCV22ParsedApp] {
        try parse(data: data, sourceURL: sourceURL).apps
    }

    /// 解析并直接转成既有商店类型，挂到一条已订阅的源记录下。
    /// depiction 格式没有 app 列表，会抛 `noAppsFound(.sileoDepiction)`。
    static func parseStoreApps(data: Data, sourceURL: URL?,
                               record: LCStoreSourceRecord) throws -> [LCStoreApp] {
        let result = try parse(data: data, sourceURL: sourceURL)
        guard !result.apps.isEmpty else {
            throw LCV22SourceError.noAppsFound(result.format)
        }
        return storeApps(from: result.apps, record: record,
                         sourceName: result.sourceName ?? record.locator)
    }

    /// `[LCV22ParsedApp]` → `[LCStoreApp]`：同 bundleId+名称合并为一个 app，
    /// 各条目成为 versions（保持解析顺序，约定第一条最新；apt 已按
    /// Debian 版本比较降序排好）。
    static func storeApps(from parsed: [LCV22ParsedApp],
                          record: LCStoreSourceRecord,
                          sourceName: String) -> [LCStoreApp] {
        var order: [String] = []
        var grouped: [String: [LCV22ParsedApp]] = [:]
        for app in parsed {
            let key = "\(app.bundleId?.lowercased() ?? "")|\(app.name.lowercased())"
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(app)
        }
        return order.compactMap { key in
            guard let group = grouped[key], let first = group.first else { return nil }
            let versions = group.map { item in
                LCStoreVersion(
                    version: item.version,
                    buildVersion: nil,
                    date: item.date,
                    localizedDescription: nil,
                    downloadURL: item.downloadURL,
                    size: item.size,
                    minOSVersion: item.minOSVersion,
                    sha256: item.sha256,
                    fileName: item.fileName
                )
            }
            return LCStoreApp(
                id: "\(record.id.uuidString)|\(first.bundleId ?? first.name)",
                sourceRecordID: record.id,
                sourceName: sourceName,
                name: first.name,
                bundleIdentifier: first.bundleId,
                developerName: first.developerName,
                subtitle: first.subtitle,
                localizedDescription: first.description,
                iconURL: first.iconURL,
                screenshotURLs: first.screenshotURLs,
                category: first.category,
                isBeta: false,
                versions: versions
            )
        }
    }

    // MARK: 格式嗅探小工具

    private static func trimmedData(_ data: Data) -> Data {
        // 去掉 UTF-8 BOM 与首尾空白，方便看第一个字节。
        var bytes = [UInt8](data)
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            bytes.removeFirst(3)
        }
        while let first = bytes.first, first == 0x20 || first == 0x09
                || first == 0x0A || first == 0x0D {
            bytes.removeFirst()
        }
        return Data(bytes)
    }

    private static func compressionKind(of data: Data) -> String? {
        let head = [UInt8](data.prefix(6))
        if head.count >= 2, head[0] == 0x1F, head[1] == 0x8B { return "gzip" }
        if head.count >= 3, head[0] == 0x42, head[1] == 0x5A, head[2] == 0x68 { return "bzip2" }
        if head.count >= 6, head[0] == 0xFD, head[1] == 0x37, head[2] == 0x7A,
           head[3] == 0x58, head[4] == 0x5A, head[5] == 0x00 { return "xz" }
        if head.count >= 4, head[0] == 0x28, head[1] == 0xB5, head[2] == 0x2F, head[3] == 0xFD {
            return "zstd"
        }
        return nil
    }

    private static func looksLikeAptPackages(_ data: Data) -> Bool {
        guard let text = String(data: data.prefix(8192), encoding: .utf8) else { return false }
        // stanza 字段行：Package: 与 Filename:/Version: 同时出现才算。
        let hasPackage = text.hasPrefix("Package:") || text.contains("\nPackage:")
        let hasFilename = text.contains("\nFilename:")
        let hasVersion = text.contains("\nVersion:")
        return hasPackage && (hasFilename || hasVersion)
    }

    private static func isPackagesURL(_ url: URL?) -> Bool {
        guard let last = url?.lastPathComponent.lowercased() else { return false }
        return last == "packages" || last.hasPrefix("packages.")
    }

    private static func urlHintsTrollStore(_ url: URL?) -> Bool {
        guard let url else { return false }
        let s = url.absoluteString.lowercased()
        return s.contains("trollstore") || s.contains("trollapps") || s.contains("/troll")
    }
}

// MARK: - apt Packages（Sileo / Zebra）

extension LCV22SourceParser {

    /// 解析 apt `Packages` 明文。每个 stanza 一个包版本；
    /// 同 Package 的多版本按 Debian 版本规则降序（最新在前）。
    /// 没有 Filename 的 stanza（纯元包）跳过；Icon 为 file:// 的丢弃。
    static func parseAptPackages(data: Data, sourceURL: URL?) throws -> [LCV22ParsedApp] {
        guard let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1) else {
            throw LCV22SourceError.malformed("Packages 不是可读文本")
        }
        let repoBase = aptRepoBase(from: sourceURL)
        var apps: [LCV22ParsedApp] = []

        for stanza in aptStanzas(in: text) {
            guard let package = stanza["package"], !package.isEmpty,
                  let filename = stanza["filename"], !filename.isEmpty,
                  let downloadURL = httpURL(filename, base: repoBase) else {
                continue
            }
            let version = stanza["version"] ?? ""
            let name = stanza["name"] ?? package
            // Description 首行是短描述，后续行是长描述；短的作 subtitle。
            let rawDescription = stanza["description"]
            var subtitle: String?
            var longDescription: String?
            if let rawDescription {
                let lines = rawDescription
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                subtitle = lines.first.flatMap { $0.isEmpty ? nil : $0 }
                let rest = lines.dropFirst().filter { $0 != "." && !$0.isEmpty }
                longDescription = rest.isEmpty ? subtitle : rest.joined(separator: "\n")
            }
            let depictionRaw = stanza["sileodepiction"] ?? stanza["depiction"]
            apps.append(LCV22ParsedApp(
                name: name,
                bundleId: package,
                version: version.isEmpty ? "未知" : version,
                downloadURL: downloadURL,
                iconURL: stanza["icon"].flatMap { httpURL($0, base: repoBase) },
                description: longDescription,
                developerName: stanza["author"] ?? stanza["maintainer"],
                subtitle: subtitle,
                screenshotURLs: [],
                category: stanza["section"],
                size: stanza["size"].flatMap { Int64($0) },
                sha256: stanza["sha256"]?.lowercased(),
                minOSVersion: nil,
                date: nil,
                depictionURL: depictionRaw.flatMap { httpURL($0, base: repoBase) },
                format: .aptPackages
            ))
        }

        // 同包多版本降序；不同包按包首次出现的顺序。
        // 先算每组首下标再比，保证比较器传递一致（交错 stanza 也不成环）。
        var groupFirstOffset: [String: Int] = [:]
        for (offset, app) in apps.enumerated() {
            let key = (app.bundleId ?? app.name).lowercased()
            if groupFirstOffset[key] == nil { groupFirstOffset[key] = offset }
        }
        let indexed = Array(apps.enumerated())
        let sorted = indexed.sorted { lhs, rhs in
            let lKey = (lhs.element.bundleId ?? lhs.element.name).lowercased()
            let rKey = (rhs.element.bundleId ?? rhs.element.name).lowercased()
            let lGroup = groupFirstOffset[lKey] ?? lhs.offset
            let rGroup = groupFirstOffset[rKey] ?? rhs.offset
            if lGroup != rGroup { return lGroup < rGroup }
            let cmp = compareDebianVersions(lhs.element.version, rhs.element.version)
            if cmp != 0 { return cmp > 0 }
            return lhs.offset < rhs.offset
        }
        return sorted.map { $0.element }
    }

    /// stanza 切分：空行分隔；续行以空格/Tab 开头，拼回上一字段（保留换行）。
    private static func aptStanzas(in text: String) -> [[String: String]] {
        var stanzas: [[String: String]] = []
        var current: [String: String] = [:]
        var lastKey: String?

        func flush() {
            if !current.isEmpty { stanzas.append(current) }
            current = [:]
            lastKey = nil
        }

        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                flush()
                continue
            }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if let key = lastKey {
                    let continuation = String(line.dropFirst())
                    current[key] = (current[key] ?? "") + "\n" + continuation
                }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            var value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value = String(value.dropFirst()) }
            current[key] = value.trimmingCharacters(in: .whitespaces)
            lastKey = key
        }
        flush()
        return stanzas
    }

    /// Packages 文件所在目录即仓库根；Filename 相对它解析。
    /// sourceURL 本身是目录（以 / 结尾或无扩展名）时直接当根。
    private static func aptRepoBase(from sourceURL: URL?) -> URL? {
        guard let sourceURL else { return nil }
        if isPackagesURL(sourceURL) {
            return sourceURL.deletingLastPathComponent()
        }
        if sourceURL.absoluteString.hasSuffix("/") { return sourceURL }
        return sourceURL.deletingLastPathComponent()
    }

    /// Debian 版本比较（epoch:upstream-revision 的简化版，够给同包排序）。
    /// 返回 >0 表示 lhs 更新。
    private static func compareDebianVersions(_ lhs: String, _ rhs: String) -> Int {
        func splitEpoch(_ v: String) -> (Int, String) {
            if let colon = v.firstIndex(of: ":"),
               let epoch = Int(v[..<colon]) {
                return (epoch, String(v[v.index(after: colon)...]))
            }
            return (0, v)
        }
        let (lEpoch, lRest) = splitEpoch(lhs)
        let (rEpoch, rRest) = splitEpoch(rhs)
        if lEpoch != rEpoch { return lEpoch > rEpoch ? 1 : -1 }
        return compareDebianFragment(lRest, rRest)
    }

    private static func compareDebianFragment(_ lhs: String, _ rhs: String) -> Int {
        let l = Array(lhs.unicodeScalars)
        let r = Array(rhs.unicodeScalars)
        var i = 0
        var j = 0
        func order(_ scalar: Unicode.Scalar?) -> Int {
            guard let scalar else { return 0 }
            if scalar == "~" { return -1 }
            if CharacterSet.letters.contains(scalar) { return Int(scalar.value) }
            if CharacterSet.decimalDigits.contains(scalar) { return 0 }
            return Int(scalar.value) + 256
        }
        while i < l.count || j < r.count {
            // 非数字段
            while (i < l.count && !CharacterSet.decimalDigits.contains(l[i]))
                    || (j < r.count && !CharacterSet.decimalDigits.contains(r[j])) {
                let lo = order(i < l.count ? l[i] : nil)
                let ro = order(j < r.count ? r[j] : nil)
                if lo != ro { return lo > ro ? 1 : -1 }
                if i < l.count { i += 1 }
                if j < r.count { j += 1 }
            }
            // 数字段：去前导零后先比长度再比字典序
            while i < l.count, l[i] == "0" { i += 1 }
            while j < r.count, r[j] == "0" { j += 1 }
            var firstDiff = 0
            while i < l.count, j < r.count,
                  CharacterSet.decimalDigits.contains(l[i]),
                  CharacterSet.decimalDigits.contains(r[j]) {
                if firstDiff == 0, l[i] != r[j] {
                    firstDiff = l[i].value > r[j].value ? 1 : -1
                }
                i += 1
                j += 1
            }
            if i < l.count, CharacterSet.decimalDigits.contains(l[i]) { return 1 }
            if j < r.count, CharacterSet.decimalDigits.contains(r[j]) { return -1 }
            if firstDiff != 0 { return firstDiff }
        }
        return 0
    }
}

// MARK: - Sileo depiction JSON

extension LCV22SourceParser {

    /// 抽取 depiction 里的描述（Markdown 视图）、截图与头图。
    /// 视图树任意嵌套都递归走；不认识的 class 直接跳过。
    static func parseSileoDepiction(data: Data, sourceURL: URL?) throws -> LCV22SileoDepiction {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw LCV22SourceError.malformed(error.localizedDescription)
        }
        var depiction = LCV22SileoDepiction()
        var markdownParts: [String] = []
        collectDepiction(object, base: sourceURL,
                         depiction: &depiction, markdown: &markdownParts)
        if !markdownParts.isEmpty {
            depiction.description = markdownParts.joined(separator: "\n\n")
        }
        return depiction
    }

    /// 把 depiction 的描述/截图/头图回填到一个已解析条目（已有值不覆盖，
    /// 截图为空才填）。depiction 拿不到时原样返回，不抛错打断列表。
    static func enrich(_ app: LCV22ParsedApp, withDepictionData data: Data) -> LCV22ParsedApp {
        guard let depiction = try? parseSileoDepiction(data: data,
                                                        sourceURL: app.depictionURL) else {
            return app
        }
        var copy = app
        if copy.description == nil || copy.description?.isEmpty == true {
            copy.description = depiction.description
        }
        if copy.screenshotURLs.isEmpty {
            copy.screenshotURLs = depiction.screenshotURLs
        }
        if copy.iconURL == nil {
            copy.iconURL = depiction.headerImageURL
        }
        return copy
    }

    private static func collectDepiction(_ node: Any, base: URL?,
                                         depiction: inout LCV22SileoDepiction,
                                         markdown: inout [String]) {
        if let dict = node as? [String: Any] {
            let viewClass = (dict["class"] as? String) ?? ""
            switch viewClass {
            case "DepictionMarkdownView":
                if let text = (dict["markdown"] as? String) ?? (dict["text"] as? String) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { markdown.append(trimmed) }
                }
            case "DepictionScreenshotsView":
                for shot in (dict["screenshots"] as? [Any]) ?? [] {
                    if let urlString = shot as? String,
                       let url = httpURL(urlString, base: base) {
                        depiction.screenshotURLs.append(url)
                    } else if let shotDict = shot as? [String: Any],
                              let urlString = (shotDict["url"] as? String)
                                ?? (shotDict["URL"] as? String),
                              let url = httpURL(urlString, base: base) {
                        depiction.screenshotURLs.append(url)
                    }
                }
            case "DepictionImageView":
                if depiction.headerImageURL == nil,
                   let urlString = (dict["URL"] as? String) ?? (dict["url"] as? String) {
                    depiction.headerImageURL = httpURL(urlString, base: base)
                }
            default:
                break
            }
            if depiction.headerImageURL == nil,
               let header = dict["headerImage"] as? String {
                depiction.headerImageURL = httpURL(header, base: base)
            }
            if depiction.tintColorHex == nil,
               let tint = dict["tintColor"] as? String {
                depiction.tintColorHex = tint
            }
            // 按结构键的固定顺序下钻，保住 tabs/views 的原始先后
            // （直接遍历 dict.values 顺序不定，描述段落会乱序）。
            let orderedKeys = ["tabs", "views", "view", "content", "screenshots"]
            for key in orderedKeys {
                if let value = dict[key] {
                    collectDepiction(value, base: base, depiction: &depiction, markdown: &markdown)
                }
            }
            for key in dict.keys.sorted() where !orderedKeys.contains(key) {
                if let value = dict[key] {
                    collectDepiction(value, base: base, depiction: &depiction, markdown: &markdown)
                }
            }
        } else if let array = node as? [Any] {
            for value in array {
                collectDepiction(value, base: base, depiction: &depiction, markdown: &markdown)
            }
        }
    }

    private static func isDepictionObject(_ dict: [String: Any]) -> Bool {
        if let viewClass = dict["class"] as? String, viewClass.hasPrefix("Depiction") {
            return true
        }
        // 顶层没有 class 但带 tabs + headerImage 的也是 depiction。
        return dict["tabs"] != nil && dict["headerImage"] != nil && dict["apps"] == nil
    }
}

// MARK: - JSON 源（Feather/ESign / TrollStore / AltStore 形）

extension LCV22SourceParser {

    /// 显式按 Feather/ESign 解析（不做格式判定，条目 format 标 featherESign）。
    static func parseFeatherESign(data: Data, sourceURL: URL?) throws -> LCV22ParseResult {
        try parseJSON(data: data, sourceURL: sourceURL, forcedFormat: .featherESign)
    }

    /// 显式按 TrollStore 解析（条目 format 标 trollStore）。
    static func parseTrollStore(data: Data, sourceURL: URL?) throws -> LCV22ParseResult {
        try parseJSON(data: data, sourceURL: sourceURL, forcedFormat: .trollStore)
    }

    private static func parseJSON(data: Data, sourceURL: URL?,
                                  forcedFormat: LCV22SourceFormat? = nil) throws -> LCV22ParseResult {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw LCV22SourceError.malformed(error.localizedDescription)
        }

        // depiction 优先：它没有 apps 数组，别误判成空源。
        if forcedFormat == nil, let dict = object as? [String: Any], isDepictionObject(dict) {
            let depiction = try parseSileoDepiction(data: data, sourceURL: sourceURL)
            return LCV22ParseResult(format: .sileoDepiction, sourceName: nil,
                                    sourceIconURL: depiction.headerImageURL,
                                    apps: [], depiction: depiction)
        }

        var sourceName: String?
        var sourceIconRaw: String?
        var rawApps: [[String: Any]] = []

        if let array = object as? [Any] {
            rawApps = array.compactMap { $0 as? [String: Any] }
        } else if let dict = object as? [String: Any] {
            sourceName = stringValue(dict, ["name", "title", "sourceName"])
            sourceIconRaw = stringValue(dict, ["iconURL", "icon", "image", "logo"])
            for key in ["plugins", "apps", "app", "data", "list", "items", "results"] {
                if let array = dict[key] as? [Any] {
                    rawApps = array.compactMap { $0 as? [String: Any] }
                    if !rawApps.isEmpty { break }
                }
            }
            if rawApps.isEmpty, downloadRawValue(dict) != nil {
                rawApps = [dict] // 顶层就是单个 app
            }
        }

        guard !rawApps.isEmpty else {
            throw LCV22SourceError.noAppsFound(forcedFormat ?? .featherESign)
        }

        // 格式判定：versions 数组 → AltStore 形；.tipa / URL 提示 → TrollStore；
        // 其余扁平 apps 数组一律 Feather/ESign 家族。
        let format: LCV22SourceFormat
        if forcedFormat == nil,
           (object as? [String: Any])?["plugins"] is [Any]
            || rawApps.contains(where: {
                let dl = (downloadRawValue($0) ?? "").lowercased()
                return dl.contains(".gnoixplugin") || dl.contains(".fhgplugin")
            }) {
            // V35: 插件聚合索引 / 单插件元数据 / 下载是扩展包的条目
            format = .pluginIndex
        } else if let forcedFormat {
            format = forcedFormat
        } else if rawApps.contains(where: { ($0["versions"] as? [Any])?.isEmpty == false }) {
            format = .altStoreLike
        } else if urlHintsTrollStore(sourceURL)
                    || rawApps.contains(where: {
                        (downloadRawValue($0) ?? "").lowercased().contains(".tipa")
                    }) {
            format = .trollStore
        } else {
            format = .featherESign
        }

        var apps: [LCV22ParsedApp] = []
        for raw in rawApps {
            apps.append(contentsOf: parsedApps(fromJSONApp: raw,
                                               base: sourceURL, format: format))
        }
        guard !apps.isEmpty else { throw LCV22SourceError.noAppsFound(format) }

        return LCV22ParseResult(
            format: format,
            sourceName: sourceName,
            sourceIconURL: sourceIconRaw.flatMap { httpURL($0, base: sourceURL) },
            apps: apps,
            depiction: nil
        )
    }

    /// 一个 JSON app 对象 → 一条或多条（versions 数组展开）。
    private static func parsedApps(fromJSONApp raw: [String: Any], base: URL?,
                                   format: LCV22SourceFormat) -> [LCV22ParsedApp] {
        guard let name = stringValue(raw, ["name", "title", "appName", "id"]),
              !name.isEmpty else {
            return []
        }
        let bundleId = stringValue(raw, ["bundleIdentifier", "bundleId", "bundleID",
                                         "bundle_id", "bid", "packageId", "package", "id"])
        let iconURL = stringValue(raw, ["iconURL", "icon", "image", "logo", "appIcon"])
            .flatMap { httpURL($0, base: base) }
        let description = stringValue(raw, ["localizedDescription", "description",
                                            "desc", "intro", "detail", "details", "summary"])
        let developer = stringValue(raw, ["developerName", "developer", "author",
                                          "maintainer", "publisher"])
        let subtitle = stringValue(raw, ["subtitle", "subTitle"])
        let category = stringValue(raw, ["category", "section", "type"])
            ?? (format == .pluginIndex ? "扩展" : nil)
        let screenshots = screenshotURLs(from: raw, base: base)

        func makeApp(version: String, download: URL, size: Int64?, sha256: String?,
                     minOS: String?, date: Date?, versionDescription: String?) -> LCV22ParsedApp {
            LCV22ParsedApp(
                name: name,
                bundleId: bundleId,
                version: version.isEmpty ? "未知" : version,
                downloadURL: download,
                iconURL: iconURL,
                description: versionDescription ?? description,
                developerName: developer,
                subtitle: subtitle,
                screenshotURLs: screenshots,
                category: category,
                size: size,
                sha256: sha256?.lowercased(),
                minOSVersion: minOS,
                date: date,
                depictionURL: nil,
                format: format
            )
        }

        // AltStore 形：versions 数组，每条一个版本。
        if let versions = raw["versions"] as? [Any], !versions.isEmpty {
            var result: [LCV22ParsedApp] = []
            for case let versionDict as [String: Any] in versions {
                guard let downloadRaw = downloadRawValue(versionDict),
                      let download = httpURL(downloadRaw, base: base) else { continue }
                result.append(makeApp(
                    version: stringValue(versionDict, ["version", "versionName"]) ?? "",
                    download: download,
                    size: int64Value(versionDict, ["size", "fileSize"]),
                    sha256: stringValue(versionDict, ["sha256", "hash"]),
                    minOS: stringValue(versionDict, ["minOSVersion", "minimumOSVersion"]),
                    date: dateValue(versionDict, ["date", "versionDate", "releaseDate"]),
                    versionDescription: stringValue(versionDict, ["localizedDescription",
                                                                  "description"])
                ))
            }
            if !result.isEmpty { return result }
        }

        // 扁平形（Feather/ESign/TrollStore 主流）：版本字段挂在 app 上。
        guard let downloadRaw = downloadRawValue(raw),
              let download = httpURL(downloadRaw, base: base) else {
            return []
        }
        return [makeApp(
            version: stringValue(raw, ["version", "appVersion", "ver", "versionName"]) ?? "",
            download: download,
            size: int64Value(raw, ["size", "fileSize", "ipaSize"]),
            sha256: stringValue(raw, ["sha256", "hash"]),
            minOS: stringValue(raw, ["minOSVersion", "minimumOSVersion", "minOS", "iosVersion"]),
            date: dateValue(raw, ["versionDate", "date", "updatedAt", "releaseDate", "updateTime"]),
            versionDescription: nil
        )]
    }

    /// 下载地址键名变体。`url`/`link` 太泛，只在像文件链接时才认，
    /// 免得把主页当下载地址。
    private static func downloadRawValue(_ dict: [String: Any]) -> String? {
        if let direct = stringValue(dict, ["downloadURL", "downloadUrl", "download",
                                           "down", "ipaURL", "ipaUrl", "ipa",
                                           "fileURL", "fileUrl", "tipaURL",
                                           "pluginURL", "pluginUrl", "extensionURL"]) {
            return direct
        }
        if let generic = stringValue(dict, ["url", "link"]) {
            let lower = generic.lowercased()
            if lower.contains(".ipa") || lower.contains(".tipa") || lower.contains(".deb")
                || lower.contains(".gnoixplugin") || lower.contains(".fhgplugin") {
                return generic
            }
        }
        return nil
    }

    private static func screenshotURLs(from raw: [String: Any], base: URL?) -> [URL] {
        var collected: [URL] = []
        func appendStrings(_ value: Any?) {
            if let list = value as? [Any] {
                for item in list {
                    if let s = item as? String, let url = httpURL(s, base: base) {
                        collected.append(url)
                    } else if let d = item as? [String: Any],
                              let s = stringValue(d, ["url", "URL", "image"]),
                              let url = httpURL(s, base: base) {
                        collected.append(url)
                    }
                }
            } else if let dict = value as? [String: Any] {
                // {"iphone": [...], "ipad": [...]}
                for key in ["iphone", "ipad"] where dict[key] != nil {
                    appendStrings(dict[key])
                    if !collected.isEmpty { return }
                }
            }
        }
        appendStrings(raw["screenshotURLs"])
        if collected.isEmpty { appendStrings(raw["screenshots"]) }
        if collected.isEmpty { appendStrings(raw["images"]) }
        if collected.isEmpty { appendStrings(raw["previews"]) }
        return collected
    }

    // MARK: JSON 宽容取值

    private static func stringValue(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let s = dict[key] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            } else if let number = dict[key] as? NSNumber {
                return number.stringValue
            }
        }
        return nil
    }

    private static func int64Value(_ dict: [String: Any], _ keys: [String]) -> Int64? {
        for key in keys {
            if let number = dict[key] as? NSNumber { return number.int64Value }
            if let s = dict[key] as? String, let value = Int64(s) { return value }
        }
        return nil
    }

    private static func dateValue(_ dict: [String: Any], _ keys: [String]) -> Date? {
        for key in keys {
            if let s = dict[key] as? String,
               let date = LCStoreParsingUtil.parseDate(s) {
                return date
            }
            if let number = dict[key] as? NSNumber {
                // 秒或毫秒时间戳都吃；太小的值不像时间戳，跳过。
                var seconds = number.doubleValue
                if seconds > 10_000_000_000 { seconds /= 1000 }
                if seconds > 946_684_800 { // 2000-01-01
                    return Date(timeIntervalSince1970: seconds)
                }
            }
        }
        return nil
    }

    /// 只放行 http/https；相对路径按源地址解析。file:// 等一律丢弃。
    private static func httpURL(_ raw: String, base: URL?) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let resolved = LCStoreParsingUtil.resolve(trimmed, base: base),
              let scheme = resolved.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              resolved.host != nil else {
            return nil
        }
        return resolved
    }
}

// MARK: - GitHub Token（Keychain）

enum LCV22GitHubError: LocalizedError, Equatable {
    case invalidTokenFormat
    case keychain(OSStatus)
    case httpStatus(Int)
    case invalidToken
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .invalidTokenFormat:
            return LCStoreL10n("lc.v22.github.error.format",
                               "Token 格式不对（不应含空格或换行）")
        case .keychain(let status):
            return LCStoreL10n("lc.v22.github.error.keychain", "钥匙串操作失败（")
                + "\(status)）"
        case .httpStatus(let code):
            return "GitHub HTTP \(code)"
        case .invalidToken:
            return LCStoreL10n("lc.v22.github.error.invalidToken",
                               "Token 无效或已过期（GitHub 返回 401）")
        case .malformedResponse:
            return LCStoreL10n("lc.v22.github.error.malformed", "GitHub 返回内容无法解析")
        }
    }
}

/// GitHub Token 存储：Keychain generic password，本机专用、解锁后可用。
/// 红线：token 不进 UserDefaults、不写文件、不打日志、不回显到 UI。
enum LCV22GitHubTokenStore {
    private static let service = "com.livecontainer.v22.github"
    private static let account = "api-token"

    static var hasToken: Bool { load() != nil }

    /// 保存（覆盖旧值）。空字符串视为删除。含空白字符直接拒绝，
    /// 多半是粘贴时带进了换行/空格，存进去只会 401。
    static func save(_ rawToken: String) throws {
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if token.isEmpty {
            try delete()
            return
        }
        guard token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let data = token.data(using: .utf8) else {
            throw LCV22GitHubError.invalidTokenFormat
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // 更新只改值；accessibility 在新建时定，避免 SecItemUpdate 拒收属性。
        var status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw LCV22GitHubError.keychain(status)
        }
    }

    static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let token = String(data: data, encoding: .utf8),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    static func delete() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw LCV22GitHubError.keychain(status)
        }
    }
}

// MARK: - GitHub 配额

struct LCV22GitHubQuota: Equatable {
    var limit: Int
    var remaining: Int
    var used: Int
    var resetAt: Date
    /// 本次查询是否带了 token（UI 用来标注 60/5000 的口径）。
    var authenticated: Bool
}

enum LCV22GitHubQuotaClient {

    /// 给任意 GitHub API 请求补上标准头 + 可选 Bearer。
    /// 合并时 GitHub 源的 Releases 请求也走这里，token 只此一处出口。
    static func authorizedRequest(url: URL, token: String? = LCV22GitHubTokenStore.load()) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("LiveContainer-V22", forHTTPHeaderField: "User-Agent")
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// `GET /rate_limit` 本身不消耗配额，可放心刷新。
    /// token 传 nil 表示用已存的；传空字符串表示强制未认证查询。
    static func fetchQuota(token: String? = nil,
                           session: URLSession = .shared) async throws -> LCV22GitHubQuota {
        let effectiveToken: String?
        if let token {
            effectiveToken = token.isEmpty ? nil : token
        } else {
            effectiveToken = LCV22GitHubTokenStore.load()
        }
        guard let url = URL(string: "https://api.github.com/rate_limit") else {
            throw LCV22GitHubError.malformedResponse
        }
        let request = authorizedRequest(url: url, token: effectiveToken)
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 { throw LCV22GitHubError.invalidToken }
            guard (200..<300).contains(http.statusCode) else {
                throw LCV22GitHubError.httpStatus(http.statusCode)
            }
        }
        return try parseQuota(data: data, authenticated: effectiveToken != nil)
    }

    /// 纯解析，方便单测。优先 resources.core，缺了退回顶层 rate。
    static func parseQuota(data: Data, authenticated: Bool) throws -> LCV22GitHubQuota {
        struct Payload: Decodable {
            struct Bucket: Decodable {
                var limit: Int
                var remaining: Int
                var used: Int?
                var reset: TimeInterval
            }
            struct Resources: Decodable { var core: Bucket? }
            var resources: Resources?
            var rate: Bucket?
        }
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: data)
        } catch {
            throw LCV22GitHubError.malformedResponse
        }
        guard let bucket = payload.resources?.core ?? payload.rate else {
            throw LCV22GitHubError.malformedResponse
        }
        return LCV22GitHubQuota(
            limit: bucket.limit,
            remaining: bucket.remaining,
            used: bucket.used ?? max(0, bucket.limit - bucket.remaining),
            resetAt: Date(timeIntervalSince1970: bucket.reset),
            authenticated: authenticated
        )
    }
}

// MARK: - GitHub 设置页

/// Token 管理 + 配额展示。挂到设置页任意 NavigationLink 即可，
/// 自带 Form，不需要外部状态。已存 token 永不回显，只显示保存状态。
struct LCV22GitHubSettingsView: View {
    @State private var tokenInput: String = ""
    @State private var hasToken: Bool = false
    @State private var quota: LCV22GitHubQuota?
    @State private var isLoadingQuota: Bool = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        Form {
            tokenSection
            quotaSection
            aboutSection
        }
        .navigationTitle(LCStoreL10n("lc.v22.github.title", "GitHub"))
        .onAppear { hasToken = LCV22GitHubTokenStore.hasToken }
        .task { await refreshQuota() }
    }

    private var tokenSection: some View {
        Section {
            HStack {
                Image(systemName: hasToken ? "key.fill" : "key")
                    .foregroundColor(hasToken ? .green : .secondary)
                Text(hasToken
                     ? LCStoreL10n("lc.v22.github.saved", "Token 已保存在钥匙串")
                     : LCStoreL10n("lc.v22.github.notSaved", "未保存 Token（走未认证额度）"))
                    .font(.subheadline)
            }
            SecureField(LCStoreL10n("lc.v22.github.placeholder",
                                    "粘贴 GitHub Token（ghp_… / github_pat_…）"),
                        text: $tokenInput)
                .disableAutocorrection(true)
                .textInputAutocapitalization(.never)
            Button {
                saveToken()
            } label: {
                Text(LCStoreL10n("lc.v22.github.save", "保存 Token"))
            }
            .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if hasToken {
                Button(role: .destructive) {
                    deleteToken()
                } label: {
                    Text(LCStoreL10n("lc.v22.github.delete", "删除已存 Token"))
                }
            }
            if let statusMessage {
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundColor(.red)
            }
        } header: {
            Text(LCStoreL10n("lc.v22.github.tokenHeader", "访问令牌"))
        } footer: {
            Text(LCStoreL10n("lc.v22.github.tokenFooter",
                             "Token 只存在本机钥匙串，不会上传或写入日志。建议用只读权限的细粒度 Token（public_repo 即可），不要给写权限。"))
        }
    }

    private var quotaSection: some View {
        Section {
            if let quota {
                HStack {
                    Text(LCStoreL10n("lc.v22.github.remaining", "剩余配额"))
                    Spacer()
                    Text("\(quota.remaining) / \(quota.limit)")
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                if quota.limit > 0 {
                    ProgressView(value: Double(quota.remaining),
                                 total: Double(quota.limit))
                }
                HStack {
                    Text(LCStoreL10n("lc.v22.github.resetAt", "重置时间"))
                    Spacer()
                    Text(resetText(quota.resetAt))
                        .foregroundColor(.secondary)
                }
                HStack {
                    Text(LCStoreL10n("lc.v22.github.mode", "查询方式"))
                    Spacer()
                    Text(quota.authenticated
                         ? LCStoreL10n("lc.v22.github.modeAuth", "已认证")
                         : LCStoreL10n("lc.v22.github.modeAnon", "未认证"))
                        .foregroundColor(.secondary)
                }
            } else if isLoadingQuota {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(LCStoreL10n("lc.v22.github.loading", "正在查询配额…"))
                        .foregroundColor(.secondary)
                }
            } else {
                Text(LCStoreL10n("lc.v22.github.noQuota", "暂无配额数据"))
                    .foregroundColor(.secondary)
            }
            Button {
                Task { await refreshQuota() }
            } label: {
                Text(LCStoreL10n("lc.v22.github.refresh", "刷新配额"))
            }
            .disabled(isLoadingQuota)
        } header: {
            Text(LCStoreL10n("lc.v22.github.quotaHeader", "API 配额"))
        } footer: {
            Text(LCStoreL10n("lc.v22.github.quotaFooter",
                             "未认证 60 次/小时，带 Token 约 5000 次/小时。查询配额本身不消耗次数。"))
        }
    }

    private var aboutSection: some View {
        Section {
            Text(LCStoreL10n("lc.v22.github.about",
                             "GitHub 仓库源刷新会消耗配额。额度用完时商店会提示重置时间；保存 Token 后同一出口 IP 下也不容易被别人挤爆。"))
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    // MARK: 动作

    private func saveToken() {
        do {
            try LCV22GitHubTokenStore.save(tokenInput)
            tokenInput = ""
            hasToken = LCV22GitHubTokenStore.hasToken
            errorMessage = nil
            statusMessage = LCStoreL10n("lc.v22.github.saveOK", "已保存，正在用新 Token 查询配额…")
            Task { await refreshQuota() }
        } catch {
            statusMessage = nil
            errorMessage = error.localizedDescription
        }
    }

    private func deleteToken() {
        do {
            try LCV22GitHubTokenStore.delete()
            tokenInput = ""
            hasToken = false
            errorMessage = nil
            statusMessage = LCStoreL10n("lc.v22.github.deleteOK", "已删除，回到未认证额度")
            Task { await refreshQuota() }
        } catch {
            statusMessage = nil
            errorMessage = error.localizedDescription
        }
    }

    private func refreshQuota() async {
        guard !isLoadingQuota else { return }
        isLoadingQuota = true
        defer { isLoadingQuota = false }
        do {
            quota = try await LCV22GitHubQuotaClient.fetchQuota()
            if errorMessage == nil {
                statusMessage = nil
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func resetText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        let time = formatter.string(from: date)
        if Calendar.current.isDateInToday(date) {
            return time
        }
        formatter.dateStyle = .short
        return formatter.string(from: date)
    }
}
