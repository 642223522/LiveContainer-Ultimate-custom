//
//  LCStoreModels.swift
//  LiveContainer V21 — 源 / 商店模块（第一批）
//
//  设计约束（与主号同步的规矩对齐）：
//  - 只用免费额度：GitHub 走未认证 REST（60 次/小时/IP），不带 token、不产生费用。
//  - 不 dispatch 构建：本模块只是源码补丁，合并后由主号决定何时构建。
//  - 不带 Ultimate / Side / StikDebug 任何残留：类型统一 LCStore 前缀，
//    与上游已有的 AltStoreSource* 类型不重名，避免合并时符号冲突。
//  - p12 证书签名本批不进：只在 LCStoreDownloadAction 留一个占位 case，UI 禁用。
//

import Foundation

// MARK: - 本地化小工具
// 先用 NSLocalizedString + 中文默认值，合并后翻译同学往 Localizable.strings
// 里补 lc.store.* 即可，不需要改代码。不要臆造上游已有的 key。
func LCStoreL10n(_ key: String, _ fallback: String) -> String {
    // V23: forced-language bundle first (global language picker),
    // then system localization, then the Chinese fallback.
    if let bundle = LCV22Language.currentBundle() {
        let forced = bundle.localizedString(forKey: key, value: nil, table: nil)
        if forced != key { return forced }
        // Our store keys are not in Localizable.xcstrings; when a
        // non-Chinese language is forced, the fallback would mix
        // languages, so return it only for Chinese.
        if LCV22Language.current.effective == .en,
           let english = lcStoreEnglish[key] { return english }
        return fallback
    }
    return NSLocalizedString(key, value: fallback, comment: "V21 store module")
}


/// English for store keys not in Localizable.xcstrings (V23 global language).
private let lcStoreEnglish: [String: String] = [
    "lc.store.action.install": "Install to Container",
    "lc.store.action.p12": "p12 Sign & Install (later)",
    "lc.store.action.save": "Save Locally",
    "lc.store.cancel": "Cancel",
    "lc.store.delete": "Delete",
    "lc.store.deleteSource": "Delete This Source",
    "lc.store.detail.about": "About",
    "lc.store.detail.category": "Category",
    "lc.store.detail.downloadTitle": "Download Options",
    "lc.store.detail.downloading": "Downloading…",
    "lc.store.detail.file": "File",
    "lc.store.detail.get": "Get",
    "lc.store.detail.info": "Info",
    "lc.store.detail.minOS": "Minimum OS",
    "lc.store.detail.notes": "Release Notes",
    "lc.store.detail.source": "Source",
    "lc.store.detail.versions": "Versions",
    "lc.store.detail.working": "Working…",
    "lc.store.done": "Done",
    "lc.store.edit.locator": "Address",
    "lc.store.edit.title": "Edit Source",
    "lc.store.empty.add": "Add Source Manually",
    "lc.store.empty.title": "No Sources Yet",
    "lc.store.error.title": "Error",
    "lc.store.kind.github": "GitHub Repo",
    "lc.store.kind.parse": "Parse Source URL",
    "lc.store.manage": "Manage Sources",
    "lc.store.manage.add": "Add Source",
    "lc.store.manage.addButton": "Add",
    "lc.store.manage.kind": "Type",
    "lc.store.manage.prerelease": "Include Prereleases",
    "lc.store.manage.remark": "Remark (optional)",
    "lc.store.manage.sources": "Added Sources",
    "lc.store.ok": "OK",
    "lc.store.refresh": "Refresh",
    "lc.store.retry": "Retry",
    "lc.store.search": "Search Apps",
    "lc.store.title": "Store",
    "lc.v22.format.apt": "Jailbreak Source (Sileo/Zebra)",
    "lc.v22.format.feather": "Feather/ESign Source",
    "lc.v22.format.troll": "TrollStore Source",
    "lc.v22.format.unknown": "Unknown Format",
    "lc.v22.github.quotaHeader": "API Quota",
    "lc.v22.github.refresh": "Refresh Quota",
    "lc.v22.github.remaining": "Remaining",
    "lc.v22.github.resetAt": "Resets At",
    "lc.v22.github.save": "Save Token",
    "lc.v22.github.tokenHeader": "Access Token"
]

// MARK: - 源的种类

enum LCStoreSourceKind: String, Codable, CaseIterable {
    case altStore   // AltStore / SideStore 兼容的 JSON 源
    case gitHub     // GitHub 仓库源：读 Releases 里的 .ipa asset

    var displayName: String {
        switch self {
        case .altStore: return LCStoreL10n("lc.store.kind.parse", "解析源地址")
        case .gitHub:   return LCStoreL10n("lc.store.kind.github", "GitHub 仓库")
        }
    }
}

// MARK: - 用户订阅的一条源记录（持久化）

struct LCStoreSourceRecord: Identifiable, Codable, Equatable {
    var id: UUID
    var kind: LCStoreSourceKind
    /// altStore: 源 JSON 的 URL 字符串（已规范化，https）
    /// gitHub:   "owner/repo"（已规范化，不带域名/.git）
    var locator: String
    /// 备注：用户自己写的，GitHub 源尤其有用（仓库名看不出是干嘛的）。
    /// 显示在管理页和商店分区标题下，不参与去重。
    var remark: String
    var isEnabled: Bool
    /// 仅 GitHub 源有意义：是否包含 prerelease。默认 false。
    var includePrereleases: Bool
    var addedAt: Date

    init(kind: LCStoreSourceKind,
         locator: String,
         remark: String = "",
         isEnabled: Bool = true,
         includePrereleases: Bool = false) {
        self.id = UUID()
        self.kind = kind
        self.locator = locator
        self.remark = remark
        self.isEnabled = isEnabled
        self.includePrereleases = includePrereleases
        self.addedAt = Date()
    }

    /// 去重身份：同种类 + 规范化 locator（大小写不敏感）。
    /// 备注/启停不同不算新源。
    var identity: String {
        "\(kind.rawValue)|\(locator.lowercased())"
    }

    /// 列表里先显示备注，没有备注才显示 locator。
    var displayTitle: String {
        remark.isEmpty ? locator : remark
    }
}

// MARK: - 解析后的目录（运行时，不持久化；原始 JSON 走文件缓存）

struct LCStoreCatalog: Identifiable, Equatable {
    var record: LCStoreSourceRecord
    var name: String                 // 源自报的名字；GitHub 源为 "owner/repo"
    var iconURL: URL?
    var apps: [LCStoreApp]
    var fetchedAt: Date?
    var errorMessage: String?

    var id: UUID { record.id }
}

struct LCStoreApp: Identifiable, Equatable, Hashable {
    /// sourceRecordID + bundleID(或名字)：同一 app 在不同源里是不同条目，
    /// 不能只用 bundleID，否则两个源同 bundleID 会在 List 里撞 id。
    var id: String
    var sourceRecordID: UUID
    var sourceName: String
    var name: String
    var bundleIdentifier: String?    // GitHub 源在下载 IPA 前拿不到，为 nil
    var developerName: String?
    var subtitle: String?
    var localizedDescription: String?
    var iconURL: URL?
    var screenshotURLs: [URL]
    var category: String?
    var isBeta: Bool
    /// 约定 versions[0] 是最新版（AltStore 规范如此；GitHub 按发布时间倒序排）。
    var versions: [LCStoreVersion]

    var latestVersion: LCStoreVersion? { versions.first }
}

struct LCStoreVersion: Identifiable, Equatable, Hashable {
    var id: String { "\(version)|\(buildVersion ?? "")|\(downloadURL.absoluteString)" }
    var version: String
    var buildVersion: String?
    var date: Date?
    var localizedDescription: String?   // 更新说明
    var downloadURL: URL
    var size: Int64?
    var minOSVersion: String?
    /// 小写十六进制。AltStore 源的 sha256 字段 / GitHub asset 的 digest。
    /// 有值时下载完必须校验，不匹配就报错、不安装。
    var sha256: String?
    /// 建议保存的文件名（GitHub asset 名 / downloadURL 最后一段）。
    var fileName: String
    /// V24: ALL attachments of this version (GitHub release
    /// assets, not only .ipa). Empty = synthesize from
    /// downloadURL/fileName in the UI (non-GitHub sources).
    var assets: [LCStoreAsset] = []

    var isIPA: Bool {
        let lower = fileName.lowercased()
        return lower.hasSuffix(".ipa") || lower.hasSuffix(".tipa")
    }
    /// V35: 宿主扩展附件（.gnoixplugin/.fhgplugin，zip 内含扩展
    /// 下载后由扩展导入流程判定）。
    var isExtension: Bool { LCStoreAsset.isExtensionFileName(fileName) }
}

/// One downloadable attachment of a version.
struct LCStoreAsset: Identifiable, Equatable, Hashable {
    var name: String
    var downloadURL: URL
    var size: Int64?
    var sha256: String?

    var id: String { downloadURL.absoluteString }
    var isIPA: Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".ipa") || lower.hasSuffix(".tipa")
    }
    var isExtension: Bool { Self.isExtensionFileName(name) }
    /// zip 可能是内含扩展的包，给安装动作、导入时判定，
    /// 不是扩展会明确报错，不装成客人 App。
    var isMaybeExtension: Bool { isExtension || name.lowercased().hasSuffix(".zip") }

    static func isExtensionFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".gnoixplugin") || lower.hasSuffix(".fhgplugin")
    }
}

// MARK: - 下载动作（详情页的选项）

enum LCStoreDownloadAction: String, CaseIterable {
    case installToContainer   // 本批：下载 -> 交给容器现有安装入口
    case saveLocally          // 本批：下载 -> 存本地 + 分享面板存到「文件」
    case signWithP12          // 占位：后续批次接 p12 签名，本批 UI 禁用、逻辑抛错

    var displayName: String {
        switch self {
        case .installToContainer:
            return LCStoreL10n("lc.store.action.install", "安装到容器")
        case .saveLocally:
            return LCStoreL10n("lc.store.action.save", "保存到本地")
        case .signWithP12:
            return LCStoreL10n("lc.store.action.p12", "p12 签名安装（后续批次）")
        }
    }

    var isAvailableInThisBatch: Bool { self != .signWithP12 }
}
// MARK: - 错误

enum LCStoreError: LocalizedError, Equatable {
    case invalidLocator(String)
    case duplicateSource
    case httpStatus(Int, String)
    case rateLimited(resetAt: Date?)
    case malformedSource(String)
    case responseTooLarge
    case checksumMismatch(expected: String, actual: String)
    case installerNotWired
    case p12NotInThisBatch
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidLocator(let s):
            return LCStoreL10n("lc.store.error.invalid", "地址无法识别：") + s
        case .duplicateSource:
            return LCStoreL10n("lc.store.error.duplicate", "这个源已经添加过了")
        case .httpStatus(let code, let body):
            return "HTTP \(code)" + (body.isEmpty ? "" : "：\(body)")
        case .rateLimited(let resetAt):
            if let resetAt {
                let f = DateFormatter()
                f.timeStyle = .short
                f.dateStyle = .none
                return LCStoreL10n("lc.store.error.rateLimitedUntil",
                                   "GitHub 未认证额度已用完（60 次/小时），请在 ")
                    + f.string(from: resetAt)
                    + LCStoreL10n("lc.store.error.rateLimitedAfter", " 后再刷新")
            }
            return LCStoreL10n("lc.store.error.rateLimited",
                               "GitHub 未认证额度已用完（60 次/小时），稍后再刷新")
        case .malformedSource(let s):
            return LCStoreL10n("lc.store.error.malformed", "源格式不正确：") + s
        case .responseTooLarge:
            return LCStoreL10n("lc.store.error.tooLarge", "源文件过大，已拒绝解析")
        case .checksumMismatch:
            return LCStoreL10n("lc.store.error.checksum",
                               "下载文件校验失败（SHA-256 不匹配），已停止安装")
        case .installerNotWired:
            return LCStoreL10n("lc.store.error.installerNotWired",
                               "安装入口未接线：合并时需把现有 IPA 安装函数传给 LCStoreRootView")
        case .p12NotInThisBatch:
            return LCStoreL10n("lc.store.error.p12Later", "p12 签名不在这一批")
        case .downloadFailed(let s):
            return LCStoreL10n("lc.store.error.download", "下载失败：") + s
        }
    }
}
