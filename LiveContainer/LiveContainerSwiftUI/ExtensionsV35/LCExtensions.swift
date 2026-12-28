//
//  LCExtensions.swift
//  缝合怪 V35 — 宿主扩展系统（本地导入，无源/商店）
//  V36: 导入识别全格式（.gnoixplugin/.fhgplugin 本身是 zip 包，
//  必须解压；zip 多层目录/嵌套插件包、.framework、清单文件夹）。
//  V37: 插件二进制多为无签名，dlopen 被 AMFI 拦（missing code
//  signature）。先试加载，签名类失败才用免 JIT 证书（与宿主同
//  Team）重签主二进制+私有依赖再重试一次；重签后下次直接加载，
//  不重复签。无证书/异 Team 不硬签，给人话原因与证书导入入口。
//
//  双格式共用加载器：
//  - .gnoixplugin：manifest.json + 动态库，入口 @objc 类实现
//    GnoixPluginEntryPoint.register()，注册进 ModuleRegistry。
//    契约层为同名 GnoixPluginKit.framework（PluginKit MIT，见
//    LiveContainer/GnoixPluginKit 与 THIRD_PARTY_NOTICES）。
//  - .fhgplugin：咱们自己的格式，同一清单结构与入口契约，
//    可带 format 字段区分，缺省兼容。
//  - .framework（Info.plist 带 GnoixPlugin* 键或内含 manifest.json）
//    与内含上述任一的 .zip 同样可导入。
//  加载流程借鉴 Gnoix ModulePluginLoader（AGPL-3.0，归属见
//  THIRD_PARTY_NOTICES，源码随包交付）：apiVersion 闸门、
//  私有依赖预载、dlopen、入口类解析、注册校验。
//  与客人 tweak 模块（补丁模块页，dylib 注入客人）完全分开。
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Darwin
import WebKit
import Combine
import Kingfisher
import GnoixPluginKit

// MARK: - 清单

struct LCExtensionManifest: Codable, Equatable {
    var id: String
    var name: String
    var version: String
    var apiVersion: Int
    var entryClass: String
    var binaryPath: String?
    var author: String?
    var details: String?
    var updateURL: String?   // 只存不查：不要源/在线更新
    var minIOSVersion: String?
    var format: String?      // .fhgplugin 可写 "fhg"，缺省兼容
}

enum LCExtensionError: LocalizedError {
    case noPluginFound(String)
    case badManifest(String)
    case alreadyExists(id: String, name: String)
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .noPluginFound(let s):
            return "没找到扩展（.gnoixplugin/.fhgplugin/.framework 或内含扩展的 zip）：\(s)"
        case .badManifest(let s):
            return "扩展清单不正确：\(s)"
        case .alreadyExists(_, let name):
            return "扩展「\(name)」已安装，确认覆盖更新？"
        case .copyFailed(let s):
            return "导入失败：\(s)"
        }
    }
}

struct LCExtensionRecord: Identifiable, Equatable {
    var manifest: LCExtensionManifest
    var directory: URL
    var enabled: Bool
    var loadState: LoadState

    var id: String { manifest.id }

    enum LoadState: Equatable {
        case notLoaded
        case signing
        case loaded
        case skipped(String)
        /// summary 一行摘要（列表显示），detail 完整原因（详情展开），
        /// needsCertificate 时详情给证书导入入口。
        case failed(summary: String, detail: String, needsCertificate: Bool)

        var text: String {
            switch self {
            case .notLoaded: return "未加载"
            case .signing: return "重签加载中…"
            case .loaded: return "已加载"
            case .skipped(let r): return "已跳过：\(r)"
            case .failed(let summary, _, _): return summary
            }
        }
    }
}

// MARK: - 存储与加载

@MainActor
final class LCExtensionStore: ObservableObject {
    static let shared = LCExtensionStore()
    static let apiVersion = 1

    @Published private(set) var records: [LCExtensionRecord] = []

    /// V39: 删除后详情页即关闭，重启提醒由扩展列表页出现时弹出。
    var pendingRestartNotice: String?

    private var loadedHandles: [String: UnsafeMutableRawPointer] = [:]
    /// V43: 依赖预载记录按扩展 id 分开（id -> 依赖文件名集），
    /// 删除/覆盖某扩展只清它自己的记录，不误清别的扩展的。
    private var loadedDependencyNames: [String: Set<String>] = [:]
    private var didLoadEnabled = false
    /// V43: 启动批次（loadEnabledIfNeeded 首次调用时已启用的 id 集）
    /// 与其终态发布：批次内全部进入终态（loaded/skipped/failed，
    /// 或记录已被删）后 initialLoadCompleted 置 true，容器页届时
    /// 才快照直达行；之后导入/启停不进快照，重启才生效。
    private(set) var initialBatchIDs: Set<String> = []
    @Published private(set) var initialLoadCompleted = false

    private let rootDirectory: URL
    private let disabledKey = "LCExtensionsDisabledIDs"
    /// V53: 每扩展多任务开关，开了扩展页小窗运行。
    @Published private(set) var multitaskIDs: Set<String> =
        Set(UserDefaults.standard.stringArray(forKey: "LCExtensionsMultitaskIDs") ?? [])
    func isMultitask(id: String) -> Bool { multitaskIDs.contains(id) }
    func setMultitask(_ on: Bool, id: String) {
        if on { multitaskIDs.insert(id) } else { multitaskIDs.remove(id) }
        UserDefaults.standard.set(Array(multitaskIDs),
                                  forKey: "LCExtensionsMultitaskIDs")
    }

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        rootDirectory = documents.appendingPathComponent("LCExtensions", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        refresh()
    }

    private var disabledIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: disabledKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: disabledKey) }
    }

    func refresh() {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: rootDirectory,
                                                   includingPropertiesForKeys: nil)) ?? []
        var found: [LCExtensionRecord] = []
        for entry in entries {
            guard let manifest = Self.readManifest(in: entry) else { continue }
            let previous = records.first(where: { $0.id == manifest.id })
            found.append(LCExtensionRecord(
                manifest: manifest,
                directory: entry,
                enabled: !disabledIDs.contains(manifest.id),
                loadState: previous?.loadState
                    ?? (loadedHandles[manifest.id] != nil && Self.isRegistered(id: manifest.id)
                        ? .loaded : .notLoaded)))
        }
        records = found.sorted { $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending }
    }

    /// 宿主启动/进扩展页时加载已启用扩展，只跑一次；
    /// 新导入/重新启用的在导入与启用动作里即时加载。
    func loadEnabledIfNeeded() {
        // V39: 路由/播放面必须在插件 register/打开前就位（照 Gnoix
        // SceneDelegate 启动装配顺序），与是否已加载无关，幂等。
        LCExtensionShell.installIfNeeded()
        guard !didLoadEnabled else { return }
        didLoadEnabled = true
        initialBatchIDs = Set(records.filter(\.enabled).map(\.id))
        for record in records where record.enabled {
            load(id: record.id)
        }
        updateInitialLoadCompletion()
    }

    /// 批次内是否还有未终态的：signing（重签回调未回）与
    /// notLoaded 算未终态；记录已被删的不再等。
    private func updateInitialLoadCompletion() {
        guard didLoadEnabled, !initialLoadCompleted else { return }
        let pending = initialBatchIDs.contains { id in
            guard let record = records.first(where: { $0.id == id }) else {
                return false
            }
            switch record.loadState {
            case .loaded, .skipped, .failed:
                return false
            case .notLoaded, .signing:
                return true
            }
        }
        if !pending {
            initialLoadCompleted = true
        }
    }

    /// 注册表复核：模块已注册或能力已注册才算真加载。
    /// 注意 GnoixPluginCapabilityRegistry 没有 unregister API，
    /// 能力型扩展删除/覆盖后其 capability id 残留到进程结束，
    /// 这里复核到它不等于新文件已加载（靠 handle 记录已清 +
    /// 重启语义兜底），残留如实保留、不假装已注销。
    static func isRegistered(id: String) -> Bool {
        ModuleRegistry.shared.sortedModules.contains(where: { $0.id == id })
            || GnoixPluginCapabilityRegistry.shared.hasCapability(id: id)
    }

    /// V39: 容器页直达行项——已启用且已加载、且注册了模块
    /// （纯能力插件如 Minimuxer 无界面，不出页签）。调用方在
    /// 启动时快照一次，之后导入/启停/删除不即时增减页签，
    /// 彻底退出重启后才按新状态出图标（弹窗已明说）。
    func loadedDirectItems() -> [LCExtensionDirectItem] {
        loadedDirectItems(onlyIDs: nil)
    }

    /// V43: 启动批次直达行：只含批次内 id，批次外后来导入/
    /// 启用的不进本次快照，彻底退出重启后才出现。
    func initialDirectItems() -> [LCExtensionDirectItem] {
        loadedDirectItems(onlyIDs: initialBatchIDs)
    }

    private func loadedDirectItems(onlyIDs: Set<String>?) -> [LCExtensionDirectItem] {
        let loadedIDs = Set(records.filter {
            $0.enabled && $0.loadState == .loaded
                && (onlyIDs?.contains($0.id) ?? true)
        }.map(\.id))
        return ModuleRegistry.shared.sortedModules
            .filter { loadedIDs.contains($0.id) }
            .map { module in
                let icon = module.descriptor.iconSystemName
                return LCExtensionDirectItem(
                    id: module.id,
                    title: module.descriptor.title.isEmpty
                        ? (records.first(where: { $0.id == module.id })?.manifest.name ?? module.id)
                        : module.descriptor.title,
                    iconSystemName: icon.isEmpty ? "puzzlepiece.extension" : icon)
            }
    }

    // MARK: 导入

    /// 本地导入全格式（V36）：
    /// - .gnoixplugin/.fhgplugin：本身是 zip 包（根 manifest.json +
    ///   <Name>.framework），必须先解压（V35 只解 .zip 后缀导致
    ///   真实插件报「没找到扩展」）。
    /// - .zip 内含扩展（可多一层目录、清单/框架在子目录、甚至
    ///   嵌套一层插件包）；改了后缀的 zip 包按文件头识别。
    /// - .framework 目录（Info.plist 带 GnoixPlugin* 键或内含
    ///   manifest.json）；含 manifest.json 的文件夹。
    /// 客人 tweak（.dylib/.deb、无清单键的 .framework）不吞，
    /// 报错说清去补丁模块。重复 id 且 replace=false 时抛
    /// alreadyExists，由 UI 确认后 replace=true 重调。
    @discardableResult
    func importPlugin(from url: URL, replace: Bool = false) throws -> LCExtensionRecord {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        var cleanupTemps: [URL] = []
        defer { for temp in cleanupTemps { try? fm.removeItem(at: temp) } }

        func extractArchive(_ file: URL) throws -> URL {
            let temp = fm.temporaryDirectory
                .appendingPathComponent("LCExtensionImport-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: temp, withIntermediateDirectories: true)
            cleanupTemps.append(temp)
            let rc = extract(file.path, temp.path, Progress())
            guard rc == 0 else {
                throw LCExtensionError.copyFailed(
                    "\(file.lastPathComponent) 解压失败（\(rc)），可能不是有效的插件压缩包")
            }
            return temp
        }

        // 目录里找插件；找不到再解嵌套的插件包（zip 里套 .gnoixplugin 等）
        func resolvePluginDirectory(in root: URL, depth: Int) throws -> URL? {
            if let found = Self.findPluginDirectory(in: root) { return found }
            guard depth < 2,
                  let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil)
            else { return nil }
            for case let item as URL in enumerator {
                var itemIsDir: ObjCBool = false
                guard fm.fileExists(atPath: item.path, isDirectory: &itemIsDir),
                      !itemIsDir.boolValue,
                      ["zip", "gnoixplugin", "fhgplugin"].contains(item.pathExtension.lowercased())
                        || Self.isZipArchive(item)
                else { continue }
                let temp = try extractArchive(item)
                if let found = try resolvePluginDirectory(in: temp, depth: depth + 1) {
                    return found
                }
            }
            return nil
        }

        let ext = url.pathExtension.lowercased()
        var isDirectory: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDirectory)
        guard exists else {
            throw LCExtensionError.copyFailed("文件不存在：\(url.lastPathComponent)")
        }

        let sourceDirectory: URL
        if !isDirectory.boolValue,
           ["zip", "gnoixplugin", "fhgplugin"].contains(ext) || Self.isZipArchive(url) {
            let temp = try extractArchive(url)
            guard let found = try resolvePluginDirectory(in: temp, depth: 0) else {
                throw LCExtensionError.noPluginFound(
                    "\(url.lastPathComponent) 解压后没找到 manifest.json 或带 扩展清单键的 .framework")
            }
            sourceDirectory = found
        } else if isDirectory.boolValue {
            guard let found = try resolvePluginDirectory(in: url, depth: 0) else {
                if ext == "framework" {
                    throw LCExtensionError.noPluginFound(
                        "\(url.lastPathComponent) 没有 扩展清单键也没有 manifest.json，不是宿主扩展；客人 tweak 请去补丁模块导入")
                }
                throw LCExtensionError.noPluginFound(
                    "\(url.lastPathComponent) 里没找到 manifest.json 或带 扩展清单键的 .framework")
            }
            sourceDirectory = found
        } else {
            throw LCExtensionError.noPluginFound(
                "\(url.lastPathComponent) 不是宿主扩展格式（.gnoixplugin/.fhgplugin/.framework/内含扩展的 zip）；客人 tweak（.dylib/.deb）请去补丁模块导入")
        }

        guard let manifest = Self.readManifest(in: sourceDirectory) else {
            throw LCExtensionError.noPluginFound(url.lastPathComponent)
        }
        guard !manifest.id.isEmpty, !manifest.entryClass.isEmpty else {
            throw LCExtensionError.badManifest("id/entryClass 为空")
        }

        let destination = rootDirectory.appendingPathComponent(
            Self.safeDirectoryName(manifest.id), isDirectory: true)
        if fm.fileExists(atPath: destination.path), !replace {
            throw LCExtensionError.alreadyExists(id: manifest.id, name: manifest.name)
        }
        do {
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            if sourceDirectory.pathExtension.lowercased() == "framework" {
                // 纯 .framework 导入：保留框架目录层，否则存入后
                // readManifest 找不到清单（只有 Info.plist 键时）。
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                try fm.copyItem(at: sourceDirectory,
                                to: destination.appendingPathComponent(sourceDirectory.lastPathComponent))
            } else {
                try fm.copyItem(at: sourceDirectory, to: destination)
            }
        } catch {
            throw LCExtensionError.copyFailed(error.localizedDescription)
        }

        // V43: 覆盖导入清旧 handle/依赖记录，旧加载状态不冒充
        // 新文件已加载；已 dlopen 的旧代码仍在进程内（无法安全
        // 卸载），新文件真正生效靠重启，弹窗已明说。能力注册表
        // 无 unregister，capability id 残留见 isRegistered 注释。
        loadedHandles.removeValue(forKey: manifest.id)
        loadedDependencyNames.removeValue(forKey: manifest.id)
        LCV22Log.shared.write("扩展导入：\(manifest.name)（\(manifest.id)）v\(manifest.version)",
                              category: .extension)
        refresh()
        if !disabledIDs.contains(manifest.id) {
            load(id: manifest.id)
        }
        guard let record = records.first(where: { $0.id == manifest.id }) else {
            throw LCExtensionError.copyFailed("导入后未找到记录")
        }
        return record
    }

    func setEnabled(_ enabled: Bool, id: String) {
        var disabled = disabledIDs
        if enabled { disabled.remove(id) } else { disabled.insert(id) }
        disabledIDs = disabled
        refresh()
        if enabled {
            load(id: id)
        }
        // 停用：已加载的同进程无法真卸载，界面提示重启生效，
        // 不假装已卸载；下次启动不加载。
    }

    func delete(id: String) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: record.directory)
        var disabled = disabledIDs
        disabled.remove(id)
        disabledIDs = disabled
        ModuleRegistry.shared.unregister(id: id)
        // V43: 清 handle/依赖记录（不 dlclose：已注册代码可能仍
        // 被引用，进程内残留靠重启清）；能力注册表无 unregister
        // API，capability id 残留到进程结束，如实不假装已注销。
        loadedHandles.removeValue(forKey: id)
        loadedDependencyNames.removeValue(forKey: id)
        LCV22Log.shared.write("扩展删除：\(record.manifest.name)（\(id)）", category: .extension)
        refresh()
        updateInitialLoadCompletion()
    }

    // MARK: 加载

    func load(id: String) {
        // V43: 任一出口（跳过/已加载/失败/转重签）都复核启动
        // 批次终态；signing 非终态，重签回调里再复核。
        defer { updateInitialLoadCompletion() }
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let record = records[index]
        guard record.enabled else {
            records[index].loadState = .skipped("已停用")
            return
        }
        if loadedHandles[id] != nil {
            // V43: 早退前复核注册表；模块已被注销（如删除后
            // 重新导入同 id）时不冒充已加载，清记录后走完整加载。
            if Self.isRegistered(id: id) {
                records[index].loadState = .loaded
                updateInitialLoadCompletion()
                return
            }
            loadedHandles.removeValue(forKey: id)
            loadedDependencyNames.removeValue(forKey: id)
        }
        if record.loadState == .signing { return }
        let manifest = record.manifest

        guard manifest.apiVersion == Self.apiVersion else {
            records[index].loadState = .skipped(
                "契约版本不匹配（扩展 v\(manifest.apiVersion)，宿主 v\(Self.apiVersion)）")
            return
        }
        if let raw = manifest.minIOSVersion?.trimmingCharacters(in: .whitespaces),
           !raw.isEmpty {
            let parts = raw.split(separator: ".").map { Int($0) ?? 0 }
            let required = OperatingSystemVersion(
                majorVersion: parts.first ?? 0,
                minorVersion: parts.count > 1 ? parts[1] : 0,
                patchVersion: parts.count > 2 ? parts[2] : 0)
            guard ProcessInfo.processInfo.isOperatingSystemAtLeast(required) else {
                records[index].loadState = .skipped("需要 iOS \(raw) 或更高版本")
                return
            }
        }
        guard let binaryURL = Self.locateBinary(manifest: manifest, directory: record.directory) else {
            setFailed(id: id, summary: "加载失败：找不到动态库",
                      detail: "扩展目录里找不到清单指向的动态库文件。", needsCertificate: false)
            return
        }
        attemptLoad(id: id, binaryURL: binaryURL, isRetryAfterResign: false)
    }

    private func setFailed(id: String, summary: String, detail: String, needsCertificate: Bool) {
        guard let index = records.firstIndex(where: { $0.id == id }) else {
            updateInitialLoadCompletion()
            return
        }
        records[index].loadState = .failed(summary: summary, detail: detail,
                                           needsCertificate: needsCertificate)
        updateInitialLoadCompletion()
        LCV22Log.shared.write(
            "扩展加载失败：\(records[index].manifest.name)（\(id)）— \(summary)；\(detail)",
            category: .extension, level: .error)
    }

    /// 先试加载（已签/已重签过的不重复签）；签名类失败才重签重试一次。
    private func attemptLoad(id: String, binaryURL: URL, isRetryAfterResign: Bool) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let record = records[index]
        let manifest = record.manifest

        preloadBundledDependencies(id: id, directory: record.directory, binaryURL: binaryURL)

        // 同步落盘：插件在宿主进程内运行，自身崩溃会带崩宿主，
        // 崩前最后一步留得住。
        LCV22Log.shared.writeSync("扩展加载中：\(manifest.name)（\(id)）\(binaryURL.lastPathComponent)",
                                  category: .extension)
        guard let handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_GLOBAL) else {
            let detail = dlerror().map { String(cString: $0) } ?? "未知错误"
            if Self.isSignatureFailure(detail), !isRetryAfterResign {
                resignAndRetry(id: id, binaryURL: binaryURL, dlopenDetail: detail)
            } else if Self.isSignatureFailure(detail) {
                setFailed(id: id, summary: "加载失败：重签后签名仍无效",
                          detail: "已用免 JIT 证书重签仍被系统拒绝。请确认证书与签名宿主的 ID 同一个、证书未过期后，在详情页重新启用再试。\n\n\(detail)",
                          needsCertificate: true)
            } else {
                setFailed(id: id, summary: "加载失败：动态库打不开",
                          detail: detail, needsCertificate: false)
            }
            return
        }
        guard let cls = NSClassFromString(manifest.entryClass) else {
            dlclose(handle)
            setFailed(id: id, summary: "加载失败：入口类不存在",
                      detail: "未找到入口类 \(manifest.entryClass)，扩展可能与宿主契约不匹配。",
                      needsCertificate: false)
            return
        }
        guard let entry = cls as? GnoixPluginEntryPoint.Type else {
            dlclose(handle)
            setFailed(id: id, summary: "加载失败：入口类不对",
                      detail: "入口类 \(manifest.entryClass) 未实现 扩展入口。",
                      needsCertificate: false)
            return
        }
        entry.register()
        // V43: handle 只在注册表/能力校验通过后才记录；校验
        // 不过不记录（也不 dlclose，register 已跑过任意代码），
        // 下次 load 会重新 dlopen+register，不冒充已加载。
        if Self.isRegistered(id: id) {
            loadedHandles[id] = handle
            if let i = records.firstIndex(where: { $0.id == id }) {
                records[i].loadState = .loaded
            }
            updateInitialLoadCompletion()
            LCV22Log.shared.write("扩展已加载：\(manifest.name)（\(id)）", category: .extension)
        } else {
            setFailed(id: id, summary: "加载失败：模块未注册",
                      detail: "入口类执行了但模块未注册（\(id)）。", needsCertificate: false)
        }
    }

    nonisolated static func isSignatureFailure(_ detail: String) -> Bool {
        let lower = detail.lowercased()
        return lower.contains("code signature")
            || lower.contains("missing code signature")
            || lower.contains("not valid for use in process")
            || lower.contains("library not loaded") && lower.contains("signature")
    }

    /// V37: 用免 JIT 证书重签插件主二进制+Frameworks 私有依赖后重试。
    /// 无证书或 Team 与宿主不一致不硬签，给人话原因+证书入口。
    /// 密码只走 LCUtils 现有路径（钥匙串/共享 defaults），不进日志。
    private func resignAndRetry(id: String, binaryURL: URL, dlopenDetail: String) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let record = records[index]
        let manifest = record.manifest

        guard let certData = LCUtils.certificateData(),
              LCSharedUtils.certificatePassword() != nil else {
            setFailed(id: id, summary: "加载失败：插件未签名",
                      detail: "插件未签名，需要先在设置「免 JIT 模式」导入与宿主同 ID 的证书，导入后回到这里重新启用即可自动重签加载。\n\n\(dlopenDetail)",
                      needsCertificate: true)
            return
        }
        if let certTeam = LCUtils.getCertTeamId(withKeyData: certData,
                                                password: LCSharedUtils.certificatePassword()),
           let hostTeam = LCSharedUtils.teamIdentifier(),
           certTeam != hostTeam {
            setFailed(id: id, summary: "加载失败：证书与宿主不同 ID",
                      detail: "免 JIT 证书的 Team 与签名宿主的 ID 不一致，异源重签加载不了。请在设置「免 JIT 模式」换成与宿主同 ID 的证书。\n\n\(dlopenDetail)",
                      needsCertificate: true)
            return
        }

        var targets = Self.bundledDependencyBinaries(directory: record.directory, binaryURL: binaryURL)
        if !targets.contains(binaryURL) { targets.append(binaryURL) }
        records[index].loadState = .signing
        LCV22Log.shared.write(
            "扩展重签：\(manifest.name)（\(id)）\(targets.count) 个二进制",
            category: .extension)
        LCUtils.signFiles(with: targets) { [weak self] success, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if success {
                    LCV22Log.shared.write("扩展重签成功：\(manifest.name)（\(id)）",
                                          category: .extension)
                    self.attemptLoad(id: id, binaryURL: binaryURL, isRetryAfterResign: true)
                } else {
                    self.setFailed(
                        id: id, summary: "加载失败：重签失败",
                        detail: "用免 JIT 证书重签插件失败：\(error?.localizedDescription ?? "未知错误")。请确认证书与签名宿主的 ID 同一个、未过期。\n\n\(dlopenDetail)",
                        needsCertificate: true)
                }
            }
        }
    }

    /// 私有依赖二进制（V39 递归）：插件目录下任意层级的
    /// .framework 可执行文件与 .dylib（SnapKit/SwiftSoup/Kanna/
    /// FeedKit/SQLite 等随包私有依赖，含嵌套 Frameworks/），
    /// 预载与重签都覆盖；主二进制除外（调用方单独加）。
    nonisolated static func bundledDependencyBinaries(directory: URL, binaryURL: URL) -> [URL] {
        let fm = FileManager.default
        var result: [URL] = []
        let mainPath = binaryURL.standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: directory, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]) else { return result }
        for case let item as URL in enumerator {
            let dep: URL?
            if item.pathExtension == "framework" {
                dep = frameworkExecutable(in: item)
            } else if item.pathExtension == "dylib" {
                dep = item
            } else {
                dep = nil
            }
            if let dep, dep.standardizedFileURL.path != mainPath,
               !result.contains(dep) {
                result.append(dep)
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    private func preloadBundledDependencies(id: String, directory: URL, binaryURL: URL) {
        for dep in Self.bundledDependencyBinaries(directory: directory, binaryURL: binaryURL) {
            // 任一扩展已预载过同名依赖就跳过 dlopen（同名不同
            // 路径在进程内只能有一份），但记录记到本扩展名下，
            // 删别的扩展不会把这份记录一起清掉。
            let alreadyLoaded = loadedDependencyNames.values
                .contains { $0.contains(dep.lastPathComponent) }
            if alreadyLoaded {
                loadedDependencyNames[id, default: []].insert(dep.lastPathComponent)
                continue
            }
            if dlopen(dep.path, RTLD_LAZY | RTLD_GLOBAL) != nil {
                loadedDependencyNames[id, default: []].insert(dep.lastPathComponent)
            } else {
                let detail = dlerror().map { String(cString: $0) } ?? "未知错误"
                LCV22Log.shared.write("扩展依赖预载失败：\(dep.lastPathComponent) — \(detail)",
                                      category: .extension, level: .warning)
            }
        }
    }

    // MARK: 清单与定位（纯函数）

    /// zip 文件头（PK\x03\x04 / 空包 PK\x05\x06 / 跨卷 PK\x07\x08）：
    /// 改了后缀的插件包也能识别。
    nonisolated static func isZipArchive(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        let bytes = [UInt8](head)
        return bytes[0] == 0x50 && bytes[1] == 0x4B
            && ((bytes[2] == 0x03 && bytes[3] == 0x04)
                || (bytes[2] == 0x05 && bytes[3] == 0x06)
                || (bytes[2] == 0x07 && bytes[3] == 0x08))
    }

    nonisolated static func safeDirectoryName(_ id: String) -> String {
        id.components(separatedBy: CharacterSet(charactersIn: "/\\:"))
            .joined(separator: "-")
    }

    /// 任意插件目录读清单：manifest.json/plugin.json/Info.json 优先，
    /// 其次目录本身或子目录 .framework 的 Info.plist（GnoixPlugin* 键）。
    nonisolated static func readManifest(in directory: URL) -> LCExtensionManifest? {
        for name in ["manifest.json", "plugin.json", "Info.json"] {
            let url = directory.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url),
               let manifest = try? JSONDecoder().decode(LCExtensionManifest.self, from: data) {
                return manifest
            }
        }
        if directory.pathExtension == "framework",
           let manifest = readFrameworkManifest(in: directory) {
            return manifest
        }
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.pathExtension == "framework" {
            if let manifest = readFrameworkManifest(in: item) {
                return manifest
            }
            // .framework 内含 manifest.json 的形态
            if let data = try? Data(contentsOf: item.appendingPathComponent("manifest.json")),
               let manifest = try? JSONDecoder().decode(LCExtensionManifest.self, from: data) {
                return manifest
            }
        }
        return nil
    }

    nonisolated private static func readFrameworkManifest(in frameworkURL: URL) -> LCExtensionManifest? {
        let plistURL = frameworkURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, format: nil) as? [String: Any],
              let id = plist["GnoixPluginID"] as? String,
              let entry = plist["GnoixPluginEntryClass"] as? String else {
            return nil
        }
        return LCExtensionManifest(
            id: id,
            name: plist["GnoixPluginName"] as? String ?? id,
            version: plist["CFBundleShortVersionString"] as? String ?? "1.0.0",
            apiVersion: plist["GnoixPluginAPIVersion"] as? Int ?? 0,
            entryClass: entry,
            binaryPath: nil,
            author: plist["GnoixPluginAuthor"] as? String,
            details: plist["GnoixPluginDetails"] as? String,
            updateURL: plist["GnoixPluginUpdateURL"] as? String,
            minIOSVersion: nil,
            format: nil)
    }

    /// zip 解压后找插件目录：根目录本身，或递归找到的
    /// .gnoixplugin/.fhgplugin/.framework/manifest.json 所在目录。
    nonisolated static func findPluginDirectory(in root: URL) -> URL? {
        if readManifest(in: root) != nil { return root }
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else {
            return nil
        }
        var manifestDirs: [URL] = []
        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            if ["gnoixplugin", "fhgplugin", "framework"].contains(ext),
               readManifest(in: url) != nil {
                return url
            }
            if url.lastPathComponent == "manifest.json" {
                manifestDirs.append(url.deletingLastPathComponent())
            }
        }
        return manifestDirs.first { readManifest(in: $0) != nil }
    }

    nonisolated static func frameworkExecutable(in frameworkURL: URL) -> URL? {
        let plistURL = frameworkURL.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(
            from: data, format: nil) as? [String: Any],
           let executable = plist["CFBundleExecutable"] as? String {
            let url = frameworkURL.appendingPathComponent(executable)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        let fallback = frameworkURL.appendingPathComponent(
            frameworkURL.deletingPathExtension().lastPathComponent)
        return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
    }

    nonisolated private static func locateBinary(manifest: LCExtensionManifest, directory: URL) -> URL? {
        let fm = FileManager.default
        if let relative = manifest.binaryPath {
            let base = directory.standardizedFileURL.path
            let url = directory.appendingPathComponent(relative).standardizedFileURL
            if url.path.hasPrefix(base), fm.fileExists(atPath: url.path) {
                return url
            }
        }
        if directory.pathExtension == "framework",
           let exe = frameworkExecutable(in: directory) {
            return exe
        }
        let items = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.pathExtension == "framework" {
            if let exe = frameworkExecutable(in: item) { return exe }
        }
        for item in items where item.pathExtension == "dylib" {
            return item
        }
        // 无扩展名动态库：与目录同名或清单 id 末段同名
        for name in [directory.deletingPathExtension().lastPathComponent,
                     manifest.id.split(separator: ".").last.map(String.init) ?? ""] {
            let url = directory.appendingPathComponent(name)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                return url
            }
        }
        return nil
    }
}

// MARK: - 模块上下文服务（缝合怪外壳，V39 对齐 Gnoix ShellServices）

private final class LCExtensionPreferences: GnoixPreferencesProviding {
    private let prefix: String
    // 与 Gnoix ShellPreferencesService 同前缀 module.<id>.
    init(moduleID: String) { prefix = "module.\(moduleID)." }
    func bool(forKey key: String) -> Bool { UserDefaults.standard.bool(forKey: prefix + key) }
    func integer(forKey key: String) -> Int { UserDefaults.standard.integer(forKey: prefix + key) }
    func string(forKey key: String) -> String? { UserDefaults.standard.string(forKey: prefix + key) }
    func object(forKey key: String) -> Any? { UserDefaults.standard.object(forKey: prefix + key) }
    func set(_ value: Any?, forKey key: String) {
        if let value {
            UserDefaults.standard.set(value, forKey: prefix + key)
        } else {
            UserDefaults.standard.removeObject(forKey: prefix + key)
        }
    }
    func removeObject(forKey key: String) { UserDefaults.standard.removeObject(forKey: prefix + key) }
}

@MainActor
private final class LCExtensionTheme: GnoixThemeProviding {
    var accentColor: Color { .accentColor }
    // GnoixLayout.cardCornerRadius = 14
    var cardCornerRadius: CGFloat { 14 }
    var isDarkMode: Bool {
        switch ThemeManager.shared.currentTheme {
        case .dark: return true
        case .light: return false
        default: return UITraitCollection.current.userInterfaceStyle == .dark
        }
    }
}

private final class LCExtensionStorage: GnoixStorageProviding {
    let dataDirectory: URL
    let cacheDirectory: URL
    init(moduleID: String) {
        // 与 Gnoix ShellStorageService 同路径：
        // Documents/Modules/<moduleID>/{,Cache}
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let safe = LCExtensionStore.safeDirectoryName(moduleID)
        dataDirectory = documents
            .appendingPathComponent("Modules", isDirectory: true)
            .appendingPathComponent(safe, isDirectory: true)
        cacheDirectory = dataDirectory.appendingPathComponent("Cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }
    func currentUsageBytes() -> Int64 {
        // 与 Gnoix 一致只统计缓存目录
        var total: Int64 = 0
        for root in [cacheDirectory] {
            guard let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: [.fileSizeKey]) else { continue }
            for case let url as URL in enumerator {
                total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
        return total
    }
    func clearCache() throws {
        let fm = FileManager.default
        for url in try fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) {
            try? fm.removeItem(at: url)
        }
    }
}

@MainActor
private final class LCExtensionNetwork: GnoixNetworkMonitoring {
    var isConnected: Bool { NetworkMonitor.shared.isConnected }
    var isWiFi: Bool { NetworkMonitor.shared.isOnWiFi }
}

private final class LCExtensionLogger: GnoixLogging {
    private let moduleTag: String
    init(moduleID: String) { moduleTag = moduleID.capitalized }
    func log(_ message: String, level: GnoixLogLevel, tag: String) {
        // 与 Gnoix ShellLogService 一致过滤高频生命周期日志
        if level == .info,
           tag == "Lifecycle" || message.contains("模块已激活") || message.contains("模块已挂起") {
            return
        }
        let mapped: LCV22LogLevel = level == .error ? .error : (level == .warn ? .warning : .info)
        LCV22Log.shared.write("[\(moduleTag)/\(tag)] \(message)", category: .extension, level: mapped)
        let hostLevel: SystemLogLevel = level == .error ? .error : (level == .warn ? .warn : .info)
        SystemLogManager.shared.log(message, level: hostLevel, tag: "\(moduleTag)/\(tag)")
    }
}

@MainActor
enum LCExtensionContextFactory {
    // 与 Gnoix ShellModuleContextStore 一致按模块缓存，
    // 服务实例稳定不每次重建。
    private static var cache: [String: GnoixModuleContext] = [:]

    static func make(moduleID: String) -> GnoixModuleContext {
        if let existing = cache[moduleID] { return existing }
        let context = GnoixModuleContext(
            moduleID: moduleID,
            preferences: LCExtensionPreferences(moduleID: moduleID),
            theme: LCExtensionTheme(),
            storage: LCExtensionStorage(moduleID: moduleID),
            network: LCExtensionNetwork(),
            logger: LCExtensionLogger(moduleID: moduleID))
        cache[moduleID] = context
        return context
    }
}

// MARK: - 扩展页

struct LCExtensionsView: View {
    @ObservedObject private var store = LCExtensionStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showingImporter = false
    @State private var errorMessage: String?
    @State private var restartNotice: String?
    @State private var pendingReplace: (url: URL, name: String)?
    @State private var importingBackup = false
    @State private var backupShareURL: URL?
    @State private var backupMessage: String?

    var body: some View {
        NavigationView {
            List {
                Section {
                    Button {
                        // V43: 本地导入入口先清备份标记，备份选择
                        // 取消后残留的标记不误吞这次本地导入。
                        importingBackup = false
                        showingImporter = true
                    } label: {
                        Label("本地导入扩展", systemImage: "square.and.arrow.down")
                    }
                } footer: {
                    Text("支持 .gnoixplugin、.fhgplugin、.framework 和内含扩展的 zip。扩展在宿主进程内运行，扩展自身崩溃会带崩宿主；外部动态库加载受签名限制，共享证书签的宿主可能加载失败。已启用已加载的扩展会出现在容器页搜索栏下方直达行，导入/启停/删除后彻底退出重启生效。")
                }

                // V39: 模块备份（ModuleBackupRegistry，照 Gnoix
                // 备份格式 modulePayloads；只含已打开过的扩展）
                Section(header: Text("扩展备份")) {
                    Button {
                        exportBackup()
                    } label: {
                        Label("导出扩展备份", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        importingBackup = true
                        showingImporter = true
                    } label: {
                        Label("导入扩展备份", systemImage: "square.and.arrow.down.on.square")
                    }
                }

                if store.records.isEmpty {
                    Section {
                        Text("还没有扩展，点上面本地导入。")
                            .foregroundColor(.secondary)
                    }
                } else {
                    Section(header: Text("已安装扩展"), footer: Text("每行后面的开关是多任务窗口：打开后点扩展像容器里那样开窗运行（可拖动、缩放、最小化到停靠条、多窗共存），关了还是整页打开。")) {
                        ForEach(store.records) { record in
                            HStack {
                                NavigationLink {
                                    LCExtensionDetailView(recordID: record.id)
                                } label: {
                                    row(record)
                                }
                                Toggle("", isOn: Binding(
                                    get: { store.isMultitask(id: record.id) },
                                    set: { store.setMultitask($0, id: record.id) }))
                                    .labelsHidden()
                                    .accessibilityLabel("多任务窗口")
                            }
                        }
                    }
                }
            }
            .navigationTitle("扩展")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                store.refresh()
                store.loadEnabledIfNeeded()
                // V39: 删除后从详情返回，弹出重启提醒
                if let pending = store.pendingRestartNotice {
                    store.pendingRestartNotice = nil
                    restartNotice = pending
                }
            }
            .alert("扩展", isPresented: Binding(
                get: { restartNotice != nil },
                set: { if !$0 { restartNotice = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(restartNotice ?? "")
            }
            .alert("扩展备份", isPresented: Binding(
                get: { backupMessage != nil },
                set: { if !$0 { backupMessage = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(backupMessage ?? "")
            }
            .sheet(isPresented: Binding(
                get: { backupShareURL != nil },
                set: { if !$0 { backupShareURL = nil } })) {
                if let backupShareURL {
                    ActivityViewController(activityItems: [backupShareURL])
                }
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: Self.importTypes,
                allowsMultipleSelection: false
            ) { result in
                // V43: 成功/空结果/失败（含取消报错）都先清备份
                // 标记再分发，标记不残留到下一次导入。
                let wasImportingBackup = importingBackup
                importingBackup = false
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        if wasImportingBackup {
                            importBackup(url)
                        } else {
                            importPicked(url, replace: false)
                        }
                    }
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .alert("出错了", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .confirmationDialog(
                pendingReplace.map { "扩展「\($0.name)」已安装，覆盖更新？" } ?? "",
                isPresented: Binding(
                    get: { pendingReplace != nil },
                    set: { if !$0 { pendingReplace = nil } }),
                titleVisibility: .visible
            ) {
                Button("覆盖更新", role: .destructive) {
                    if let pending = pendingReplace {
                        pendingReplace = nil
                        importPicked(pending.url, replace: true)
                    }
                }
                Button("取消", role: .cancel) { pendingReplace = nil }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private static var importTypes: [UTType] {
        var types: [UTType] = [.zip, .json, .item]
        for ext in ["gnoixplugin", "fhgplugin", "framework"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }

    private func row(_ record: LCExtensionRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(record.manifest.name)
                Spacer()
                Text("v\(record.manifest.version)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 6) {
                if let author = record.manifest.author, !author.isEmpty {
                    Text(author)
                }
                Text(record.enabled ? record.loadState.text : "已停用")
                    .lineLimit(1)
                    .foregroundColor(record.loadState == .loaded && record.enabled ? .green : .secondary)
            }
            .font(.caption)
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func exportBackup() {
        let payloads = ModuleBackupRegistry.shared.exportAll()
        guard !payloads.isEmpty else {
            backupMessage = "没有可备份的扩展数据。先打开一次对应扩展（让它注册备份），再回来导出。"
            return
        }
        let root: [String: Any] = [
            "version": 1,
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "modulePayloads": payloads
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            backupMessage = "备份生成失败。"
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("缝合怪扩展备份.json")
        do {
            try data.write(to: url)
            backupShareURL = url
        } catch {
            backupMessage = "备份写入失败：\(error.localizedDescription)"
        }
    }

    private func importBackup(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            backupMessage = "备份文件读不了。"
            return
        }
        var payloads: [String: String] = [:]
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = root["modulePayloads"] as? [String: String] {
            payloads = raw
        }
        let messages = ModuleBackupRegistry.shared.restore(
            payloads: payloads, rawBackup: data, merge: true)
        backupMessage = messages.isEmpty
            ? "没有扩展认领这份备份。先打开一次对应扩展再导入，或确认备份文件没选错。"
            : messages.joined(separator: "\n")
    }

    private func importPicked(_ url: URL, replace: Bool) {
        do {
            _ = try store.importPlugin(from: url, replace: replace)
            restartNotice = LCExtensionShell.restartNotice
        } catch LCExtensionError.alreadyExists(_, let name) {
            pendingReplace = (url, name)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct LCExtensionDetailView: View {
    let recordID: String
    @ObservedObject private var store = LCExtensionStore.shared
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sharedModel: SharedModel
    @State private var showingDeleteConfirm = false
    @State private var showFailureDetail = false
    @State private var restartNotice: String?

    private var record: LCExtensionRecord? {
        store.records.first(where: { $0.id == recordID })
    }

    var body: some View {
        List {
            if let record {
                Section(header: Text("信息")) {
                    metaRow("名称", record.manifest.name)
                    metaRow("版本", record.manifest.version)
                    if let author = record.manifest.author, !author.isEmpty {
                        metaRow("作者", author)
                    }
                    metaRow("标识", record.manifest.id)
                    metaRow("状态", record.enabled ? record.loadState.text : "已停用")
                    if let details = record.manifest.details, !details.isEmpty {
                        Text(details).font(.subheadline)
                    }
                }

                if case .failed(let summary, let detail, let needsCertificate) = record.loadState {
                    Section(header: Text("加载失败")) {
                        Text(summary).font(.subheadline)
                        DisclosureGroup("完整原因", isExpanded: $showFailureDetail) {
                            Text(detail)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                            Button("复制完整原因") {
                                UIPasteboard.general.string = detail
                            }
                        }
                        if needsCertificate {
                            Button {
                                sharedModel.selectedTab = .settings
                                dismiss()
                            } label: {
                                Label("去设置导入证书（免 JIT 模式）",
                                      systemImage: "checkmark.seal")
                            }
                            Text("导入与宿主同 ID 的证书后，回到扩展页重新启用即可自动重签加载。")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                if record.loadState == .loaded,
                   let module = ModuleRegistry.shared.module(id: record.id) {
                    Section {
                        if store.isMultitask(id: record.id) {
                            Button {
                                LCExtensionMultitaskManager.shared.open(
                                    id: record.id, title: record.manifest.name)
                            } label: {
                                Label("多任务打开\(module.descriptor.title)", systemImage: module.descriptor.iconSystemName)
                            }
                        } else {
                            NavigationLink {
                                LCExtensionModuleView(moduleID: record.id)
                            } label: {
                                Label("打开\(module.descriptor.title)", systemImage: module.descriptor.iconSystemName)
                            }
                        }
                    }
                }

                let settings = ModuleSettingsRegistry.shared.entries(for: record.id)
                if !settings.isEmpty {
                    Section(header: Text("扩展设置")) {
                        ForEach(settings) { entry in
                            NavigationLink {
                                // V39: 设置页与模块页统一环境注入
                                LCExtensionEnvironmentRoot { entry.destination() }
                            } label: {
                                Label(entry.title, systemImage: entry.iconSystemName)
                            }
                        }
                    }
                }

                Section {
                    Toggle("多任务窗口", isOn: Binding(
                        get: { store.isMultitask(id: record.id) },
                        set: { store.setMultitask($0, id: record.id) }))
                    Toggle("启用", isOn: Binding(
                        get: { record.enabled },
                        set: {
                            store.setEnabled($0, id: record.id)
                            restartNotice = LCExtensionShell.restartNotice
                        }))
                    if !record.enabled, record.loadState == .loaded {
                        Text("已加载的扩展停用后重启宿主才真正卸载。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Button("删除扩展", role: .destructive) {
                        showingDeleteConfirm = true
                    }
                }
            } else {
                Text("扩展已删除。").foregroundColor(.secondary)
            }
        }
        .navigationTitle(record?.manifest.name ?? "扩展")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除这个扩展？文件和记录一起删。",
                            isPresented: $showingDeleteConfirm,
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                store.delete(id: recordID)
                store.pendingRestartNotice = LCExtensionShell.restartNotice
                dismiss()
            }
            Button("取消", role: .cancel) {}
        }
        .alert("扩展", isPresented: Binding(
            get: { restartNotice != nil },
            set: { if !$0 { restartNotice = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(restartNotice ?? "")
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
}

// MARK: - V39 外壳补齐（照 Gnoix SceneDelegate/ContentView 装配）
//
// V38 真机：红果能打开能播，音乐已加载但点打开宿主闪退。
// 两包依赖只有 GnoixPluginKit+Kingfisher+自身，契约层与上游
// 仅两文件不同（Kingfisher 剥离）；差异在外壳——Gnoix 根视图
// 注入 ThemeManager/UserPreferencesManager/各模块环境对象，
// 并设置路由与网页播放面，咱们此前只 makeRootView 没注入。
// 音乐根视图若用 @EnvironmentObject 取上述对象，缺失即崩。
// 本节把三件套补齐：环境注入 + 路由 + 播放面 + 弹层挂载。

/// 底部导航栏扩展页签项（启动快照用）。
struct LCExtensionDirectItem: Identifiable, Equatable {
    let id: String
    let title: String
    let iconSystemName: String
}

@MainActor
enum LCExtensionShell {
    /// 导入/启停/更新/删除后的统一弹窗文案。
    static let restartNotice =
        "已即时加载的扩展现在就能在扩展页打开；容器页的扩展直达行以彻底退出重启软件后为准，重启后生效。"

    private static var didWarmUp = false

    /// 路由/播放面注入契约层访问点（weak，单例保活），幂等。
    /// 另照 Gnoix AppDelegate 做契约单例预热与 Kingfisher 配置。
    static func installIfNeeded() {
        if GnoixRouterAccess.router == nil {
            GnoixRouterAccess.router = LCExtensionShellRouter.shared
        }
        if GnoixPlayerSurfaceRegistry.provider == nil {
            GnoixPlayerSurfaceRegistry.provider = LCExtensionWebPlayerSurface.shared
        }
        guard !didWarmUp else { return }
        didWarmUp = true
        _ = LanguageManager.shared
        _ = SystemLogManager.shared
        _ = NetworkMonitor.shared
        // 主题与偏好同步（照 GnoixApp：启动以偏好为准）
        let savedTheme = UserPreferencesManager.shared.preferences.theme
        if ThemeManager.shared.selectedTheme != savedTheme {
            ThemeManager.shared.setTheme(savedTheme)
        }
        // Kingfisher 全局配置（照 Gnoix setupKingfisher）：
        // 缓存上限、下载超时、自签图源放行、自动解密处理器。
        ImageCache.default.memoryStorage.config.totalCostLimit = 100 * 1024 * 1024
        ImageCache.default.diskStorage.config.sizeLimit = 500 * 1024 * 1024
        ImageDownloader.default.downloadTimeout = 10.0
        ImageDownloader.default.authenticationChallengeResponder =
            LCExtensionPermissiveImageResponder.shared
        KingfisherManager.shared.defaultOptions = [
            .processor(AutoDecryptImageProcessor.default)
        ]
        // 内存警告广播给模块（照 Gnoix AppDelegate）
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { _ in
            ImageCache.default.clearMemoryCache()
            URLCache.shared.removeAllCachedResponses()
            ShellMemoryPressureCenter.shared.broadcast()
        }
    }

    // 打开路径逐步同步落盘（每模块每步每启动只记一次，避免
    // SwiftUI body 反复求值刷爆日志）：插件在宿主进程内运行，
    // 打开时崩溃带崩宿主，崩前最后一步必须留得住。不记内容。
    private static var loggedOpenSteps: Set<String> = []
    static func logOpenStep(_ step: String, moduleID: String) {
        let key = "\(moduleID)|\(step)"
        guard !loggedOpenSteps.contains(key) else { return }
        loggedOpenSteps.insert(key)
        LCV22Log.shared.writeSync("扩展打开[\(step)]：\(moduleID)", category: .extension)
    }
}

/// 模块 → 外壳路由（照 Gnoix ShellModuleRouter 语义）：
/// 搜索/历史转当前打开模块自有弹层（无当前模块时转第一个
/// 已注册弹层），设置切到底栏设置页签，内容加载完记日志。
@MainActor
final class LCExtensionShellRouter: GnoixHostRouting {
    static let shared = LCExtensionShellRouter()
    var currentModuleID: String?
    private init() {}

    private func surface() -> GnoixModuleSurfaceProviding? {
        if let currentModuleID,
           let surface = ModuleRegistry.shared.surface(for: currentModuleID) {
            return surface
        }
        return ModuleRegistry.shared.allSurfaceProviders.first
    }

    func requestSearch() {
        LCV22Log.shared.write("扩展请求搜索（\(currentModuleID ?? "无当前模块")）",
                              category: .extension)
        surface()?.openSearch()
    }

    func requestHistory() {
        LCV22Log.shared.write("扩展请求历史（\(currentModuleID ?? "无当前模块")）",
                              category: .extension)
        surface()?.openHistory()
    }

    func contentDidLoad(moduleID: String) {
        LCV22Log.shared.write("扩展内容加载完成：\(moduleID)", category: .extension)
    }

    func requestSettings() {
        LCV22Log.shared.write("扩展请求打开设置（\(currentModuleID ?? "无当前模块")）",
                              category: .extension)
        DataManager.shared.model.selectedTab = .settings
    }
}

/// 图片下载自签/代理图源放行（照 Gnoix PermissiveImageAuthenticationChallengeResponder）。
final class LCExtensionPermissiveImageResponder: AuthenticationChallengeResponsible {
    static let shared = LCExtensionPermissiveImageResponder()

    func downloader(
        _ downloader: ImageDownloader,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.disposition(for: challenge)
    }

    func downloader(
        _ downloader: ImageDownloader,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        Self.disposition(for: challenge)
    }

    private static func disposition(
        for challenge: URLAuthenticationChallenge
    ) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        SecTrustSetPolicies(serverTrust, SecPolicyCreateBasicX509())
        return (.useCredential, URLCredential(trust: serverTrust))
    }
}

/// 正在播放外壳状态（照 Gnoix ContentView：迷你条 + 全屏承载
/// 全局挂载，曲目变化订阅驱动显隐）。注册表非 Observable，
/// 模块打开后 refresh() 触发根视图重读 nowPlaying。
@MainActor
final class LCExtensionShellState: ObservableObject {
    static let shared = LCExtensionShellState()
    @Published private(set) var hasTrack = false
    @Published private(set) var tick = 0
    private var cancellable: AnyCancellable?
    private weak var subscribedProvider: AnyObject?

    private init() {}

    var nowPlayingProvider: GnoixNowPlayingProviding? {
        ModuleRegistry.shared.nowPlaying
    }

    func refresh() {
        tick += 1
        guard let nowPlaying = ModuleRegistry.shared.nowPlaying else {
            hasTrack = false
            return
        }
        if subscribedProvider !== nowPlaying {
            subscribedProvider = nowPlaying
            cancellable = nowPlaying.trackChangedPublisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] hasTrack in
                    self?.hasTrack = hasTrack
                }
        }
        hasTrack = nowPlaying.hasTrack
    }
}

/// 网页播放面（照 Gnoix WebPlayerSurfaceProvider：WKWebView）。
@MainActor
final class LCExtensionWebPlayerSurface: GnoixPlayerSurfaceProviding {
    static let shared = LCExtensionWebPlayerSurface()
    private init() {}

    func makeWebPlayer(url: String) -> AnyView {
        AnyView(LCExtensionWebPlayerView(urlString: url))
    }
}

private struct LCExtensionWebPlayerView: UIViewRepresentable {
    let urlString: String

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let webView = WKWebView(frame: .zero, configuration: configuration)
        if let url = URL(string: urlString) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}

/// 环境注入根（照 Gnoix ModuleEnvironmentRoot + SceneDelegate）：
/// ThemeManager.shared + UserPreferencesManager.shared +
/// 各模块 aggregatedEnvironmentObjects() 统一注入；模块视图
/// 另挂载 surfaceProviders 的弹层（搜索/历史），设置页不挂
/// 避免与模块页重复呈现同一弹层状态。
struct LCExtensionEnvironmentRoot<Content: View>: View {
    private let content: Content
    private let mountOverlays: Bool
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var languageManager = LanguageManager.shared

    init(mountOverlays: Bool = false, @ViewBuilder content: () -> Content) {
        self.mountOverlays = mountOverlays
        self.content = content()
    }

    var body: some View {
        var view = AnyView(content
            .environmentObject(ThemeManager.shared)
            .environmentObject(UserPreferencesManager.shared))
        for entry in ModuleRegistry.shared.aggregatedEnvironmentObjects() {
            view = AnyView(view.environmentObject(entry.object))
        }
        return ZStack {
            view
            if mountOverlays {
                ForEach(Array(ModuleRegistry.shared.allSurfaceProviders.enumerated()),
                        id: \.offset) { _, provider in
                    provider.makeOverlayPresenter()
                }
            }
        }
        // 照 Gnoix 根视图：语言 locale、主题强调色与配色方案
        .environment(\.locale, languageManager.currentLocale)
        .accentColor(themeManager.getAccentColor())
        .preferredColorScheme(themeManager.currentTheme)
    }
}

/// 打开已加载扩展的模块界面（容器直达行与扩展详情共用）。
/// 顺序要紧：先取实例（onInstanceCreated 登记环境/弹层
/// 提供者），再建根视图并注入环境对象，与 Gnoix 一致。
struct LCExtensionModuleView: View {
    let moduleID: String

    var body: some View {
        LCExtensionShell.installIfNeeded()
        LCExtensionShellRouter.shared.currentModuleID = moduleID
        return Group { content }
            .onAppear {
                LCExtensionShell.logOpenStep("激活", moduleID: moduleID)
                ModuleRegistry.shared.notifyActivated(id: moduleID)
                LCExtensionShellState.shared.refresh()
            }
            .onDisappear {
                ModuleRegistry.shared.notifyDeactivated(id: moduleID)
            }
    }

    @ViewBuilder
    private var content: some View {
        if ModuleRegistry.shared.module(id: moduleID) != nil {
            let _ = LCExtensionShell.logOpenStep("打开前·注册表命中", moduleID: moduleID)
            if let instance = makeInstance() {
                rootView(instance)
            } else {
                Text("模块未加载。").foregroundColor(.secondary)
            }
        } else {
            let _ = LCExtensionShell.logOpenStep("打开前·注册表未命中", moduleID: moduleID)
            Text("模块未加载。").foregroundColor(.secondary)
        }
    }

    private func makeInstance() -> GnoixModule? {
        LCExtensionShell.logOpenStep("实例创建前", moduleID: moduleID)
        let instance = ModuleRegistry.shared.instance(for: moduleID)
        LCExtensionShell.logOpenStep("实例创建后", moduleID: moduleID)
        return instance
    }

    private func rootView(_ instance: GnoixModule) -> some View {
        LCExtensionShell.logOpenStep("视图创建前", moduleID: moduleID)
        let root = instance.makeRootView(
            context: LCExtensionContextFactory.make(moduleID: moduleID))
        LCExtensionShell.logOpenStep("视图创建后", moduleID: moduleID)
        return LCExtensionEnvironmentRoot(mountOverlays: true) { root }
    }
}


/// V72: 扩展多任务像容器里客人那样——全局多窗共存、标题栏
/// 拖动、右下角缩放、最小化到停靠条、最大化/还原、关闭；
/// 窗口挂在根视图（LCTabView），切 tab/返回不销毁，最小化
/// 只隐藏不卸载（播放/状态不断）；重复打开同一扩展置前还原，
/// 不重建。停靠条常驻底栏上方，点图标置前/还原。
@MainActor
final class LCExtensionMultitaskManager: ObservableObject {
    static let shared = LCExtensionMultitaskManager()

    struct WindowState: Identifiable {
        let id: String
        var title: String
        var offset: CGSize = .zero
        var size: CGSize? = nil
        var minimized = false
        var maximized = false
        var z: Int = 0
    }

    @Published private(set) var windows: [WindowState] = []
    private var zCounter = 0

    func open(id: String, title: String) {
        zCounter += 1
        if let idx = windows.firstIndex(where: { $0.id == id }) {
            windows[idx].title = title
            windows[idx].minimized = false
            windows[idx].z = zCounter
        } else {
            // 级联错开，像容器多窗那样不完全重叠
            let step = CGFloat(windows.count % 5) * 28
            windows.append(WindowState(
                id: id, title: title,
                offset: CGSize(width: step, height: step),
                z: zCounter))
        }
    }

    func close(id: String) {
        windows.removeAll { $0.id == id }
    }

    func minimize(id: String) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].minimized = true
    }

    func restore(id: String) {
        zCounter += 1
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].minimized = false
        windows[idx].z = zCounter
    }

    func bringToFront(id: String) {
        guard let idx = windows.firstIndex(where: { $0.id == id }),
              windows[idx].z != zCounter else { return }
        zCounter += 1
        windows[idx].z = zCounter
    }

    func toggleMaximized(id: String) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        windows[idx].maximized.toggle()
        bringToFront(id: id)
    }

    func update(id: String, offset: CGSize? = nil, size: CGSize? = nil) {
        guard let idx = windows.firstIndex(where: { $0.id == id }) else { return }
        if let offset { windows[idx].offset = offset }
        if let size { windows[idx].size = size }
    }
}

/// 全局覆盖层：所有扩展多任务窗 + 停靠条。挂 LCTabView 根部。
struct LCExtensionMultitaskOverlay: View {
    @ObservedObject private var manager = LCExtensionMultitaskManager.shared

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(manager.windows.sorted(by: { $0.z < $1.z })) { win in
                    LCExtensionMultitaskWindowView(
                        window: win, containerSize: geo.size)
                        .zIndex(Double(win.z))
                }
                if !manager.windows.isEmpty {
                    VStack {
                        Spacer()
                        dock
                            .padding(.bottom, 56)
                    }
                    .zIndex(10_000)
                }
            }
        }
        .ignoresSafeArea(.keyboard)
        .allowsHitTesting(!manager.windows.isEmpty)
    }

    private var dock: some View {
        HStack(spacing: 8) {
            ForEach(manager.windows.sorted(by: { $0.z < $1.z })) { win in
                Button {
                    if win.minimized {
                        manager.restore(id: win.id)
                    } else {
                        manager.bringToFront(id: win.id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: win.minimized
                              ? "macwindow" : "macwindow.badge.plus")
                            .font(.caption)
                        Text(win.title)
                            .font(.caption)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(
                        Color(uiColor: UIColor.secondarySystemBackground)))
                    .opacity(win.minimized ? 0.55 : 1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("扩展窗口\(win.title)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Capsule().fill(.ultraThinMaterial))
        .shadow(radius: 8)
    }
}

private struct LCExtensionMultitaskWindowView: View {
    let window: LCExtensionMultitaskManager.WindowState
    let containerSize: CGSize
    @ObservedObject private var manager = LCExtensionMultitaskManager.shared
    @State private var dragOffset: CGSize? = nil
    @State private var dragStart: CGSize = .zero
    @State private var resizeSize: CGSize? = nil
    @State private var resizeStart: CGSize = .zero

    private var defaultSize: CGSize {
        CGSize(width: min(containerSize.width * 0.92, 560),
               height: min(containerSize.height * 0.82, 760))
    }

    private var size: CGSize {
        if window.maximized { return containerSize }
        return resizeSize ?? window.size ?? defaultSize
    }

    private var offset: CGSize {
        window.maximized ? .zero : (dragOffset ?? window.offset)
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            LCExtensionModuleView(moduleID: window.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: size.width, height: size.height)
        .background(Color(uiColor: UIColor.systemBackground))
        .clipShape(RoundedRectangle(
            cornerRadius: window.maximized ? 0 : 16))
        .shadow(radius: window.maximized ? 0 : 18)
        .overlay(alignment: .bottomTrailing) {
            if !window.maximized {
                resizeHandle
            }
        }
        .position(x: containerSize.width / 2 + offset.width,
                  y: containerSize.height / 2 + offset.height)
        // 最小化只隐藏不卸载，状态/播放不断
        .opacity(window.minimized ? 0 : 1)
        .allowsHitTesting(!window.minimized)
        .simultaneousGesture(TapGesture().onEnded {
            manager.bringToFront(id: window.id)
        })
    }

    private var titleBar: some View {
        HStack(spacing: 14) {
            Text(window.title).font(.subheadline).bold().lineLimit(1)
            Spacer()
            Button {
                manager.minimize(id: window.id)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("最小化")
            Button {
                manager.toggleMaximized(id: window.id)
            } label: {
                Image(systemName: window.maximized
                      ? "arrow.down.right.and.arrow.up.left.circle.fill"
                      : "arrow.up.left.and.arrow.down.right.circle.fill")
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel(window.maximized ? "还原窗口" : "最大化")
            Button {
                manager.close(id: window.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .accessibilityLabel("关闭窗口")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: UIColor.secondarySystemBackground))
        .gesture(
            DragGesture()
                .onChanged { value in
                    if dragOffset == nil { dragStart = window.offset }
                    let maxX = max(0, (containerSize.width - 120) / 2)
                    let maxY = max(0, (containerSize.height - 80) / 2)
                    dragOffset = CGSize(
                        width: min(max(dragStart.width + value.translation.width,
                                       -maxX), maxX),
                        height: min(max(dragStart.height + value.translation.height,
                                        -maxY), maxY))
                }
                .onEnded { _ in
                    if let dragOffset {
                        manager.update(id: window.id, offset: dragOffset)
                    }
                    dragOffset = nil
                })
    }

    private var resizeHandle: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.caption2)
            .foregroundColor(.secondary)
            .frame(width: 28, height: 28)
            .background(Circle().fill(
                Color(uiColor: UIColor.secondarySystemBackground)))
            .padding(6)
            .gesture(
                DragGesture()
                    .onChanged { value in
                        if resizeSize == nil {
                            resizeStart = window.size ?? defaultSize
                        }
                        resizeSize = CGSize(
                            width: min(max(resizeStart.width + value.translation.width,
                                           260), containerSize.width),
                            height: min(max(resizeStart.height + value.translation.height,
                                            320), containerSize.height))
                    }
                    .onEnded { _ in
                        if let resizeSize {
                            manager.update(id: window.id, size: resizeSize)
                        }
                        resizeSize = nil
                    })
            .accessibilityLabel("缩放窗口")
    }
}
