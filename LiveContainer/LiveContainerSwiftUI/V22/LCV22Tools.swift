//
//  LCV22Tools.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V22（LC 3.8.16 底座）工具集，单文件三件套：
//  1) 运行日志：LCV22Log / LCV22LogView / 全局函数 LCV22LogWrite
//  2) JIT 脚本：LCV22JITScript / LCV22JITScriptStore / LCV22JITScriptsView
//     预置 Ultimate/Gnoix/原版真脚本，选中后经 script-data 交给
//     StikDebug/StosDebug attach 到客人进程执行；内置 JIT 不执行脚本。
//
//  iOS 15+，仅系统框架（Foundation / SwiftUI / UIKit / Network / Combine）。
//  未真机验证（无 Mac 构建环境），接入工程后需编译 + 真机各验一遍。
//

import Combine
import Foundation
import Network
import SwiftUI
import UIKit

// MARK: - 1) 运行日志：模型

/// 日志级别。
enum LCV22LogLevel: String, CaseIterable, Codable {
    case debug
    case info
    case warning
    case error

    var displayName: String {
        switch self {
        case .debug: return "调试"
        case .info: return "信息"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }

    var shortName: String {
        switch self {
        case .debug: return "D"
        case .info: return "I"
        case .warning: return "W"
        case .error: return "E"
        }
    }

    var color: Color {
        switch self {
        case .debug: return .gray
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    /// 警告与错误筛选：level >= warning。
    var isWarningOrError: Bool {
        self == .warning || self == .error
    }
}

/// 日志分类（写入时打的标签）。
enum LCV22LogCategory: String, CaseIterable, Codable {
    case signing   // 自签
    case sandbox   // 沙盒
    case core      // Core
    case general   // 通用
    // V32: fuller runtime log coverage. Old raw values kept so
    // persisted entries still decode.
    case guest     // 客人启停/被杀/自动重启
    case jit       // JIT 隧道/DDI/attach
    case keepAlive // 后台保活
    case source    // 源/安装
    case pairing   // 配对/远程服务器
    case `extension` // V35 宿主扩展

    var displayName: String {
        switch self {
        case .signing: return "自签"
        case .sandbox: return "沙盒"
        case .core: return "Core"
        case .general: return "通用"
        case .guest: return "客人"
        case .jit: return "JIT"
        case .keepAlive: return "保活"
        case .source: return "源/安装"
        case .pairing: return "配对"
        case .extension: return "扩展"
        }
    }
}

/// 日志页筛选 chips：全部 / 自签 / 沙盒 / 警告与错误 / Core。
enum LCV22LogFilter: String, CaseIterable, Identifiable {
    case all
    case guest
    case jit
    case keepAlive
    case source
    case pairing
    case `extension`
    case signing
    case sandbox
    case warningsAndErrors
    case core

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "全部"
        case .guest: return "客人"
        case .jit: return "JIT"
        case .keepAlive: return "保活"
        case .source: return "源/安装"
        case .pairing: return "配对"
        case .extension: return "扩展"
        case .signing: return "自签"
        case .sandbox: return "沙盒"
        case .warningsAndErrors: return "警告与错误"
        case .core: return "Core"
        }
    }

    func matches(_ entry: LCV22LogEntry) -> Bool {
        switch self {
        case .all: return true
        case .guest: return entry.category == .guest
        case .jit: return entry.category == .jit || entry.category == .core
        case .keepAlive: return entry.category == .keepAlive
        case .source: return entry.category == .source
        case .pairing: return entry.category == .pairing
        case .extension: return entry.category == .extension
        case .signing: return entry.category == .signing
        case .sandbox: return entry.category == .sandbox
        case .warningsAndErrors: return entry.level.isWarningOrError
        case .core: return entry.category == .core
        }
    }
}

struct LCV22LogEntry: Identifiable, Codable, Equatable {
    var id: UUID
    var timestamp: Date
    var level: LCV22LogLevel
    var category: LCV22LogCategory
    var message: String

    init(id: UUID = UUID(),
         timestamp: Date = Date(),
         level: LCV22LogLevel,
         category: LCV22LogCategory,
         message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }

    /// 导出 / 分享用的单行文本。
    var formattedLine: String {
        "[\(LCV22LogDateFormatter.full.string(from: timestamp))] "
            + "[\(level.displayName)] [\(category.displayName)] \(message)"
    }
}

enum LCV22LogDateFormatter {
    static let full: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static let short: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    static let iso8601 = ISO8601DateFormatter()
}

// MARK: - 1) 运行日志：单例环形缓冲 + 落盘

/// 运行日志单例。内存环形缓冲（上限 capacity 条，超出丢最旧），
/// 持久化到 Documents/LCV22/runtime-log.json（写入节流合并落盘）。
/// 线程安全：任意线程可写；@Published entries 在主线程更新。
final class LCV22Log: ObservableObject {
    static let shared = LCV22Log()
    static let capacity = 2000

    /// 按时间升序（旧 → 新）。UI 展示时自行反转。
    @Published private(set) var entries: [LCV22LogEntry] = []

    private var storage: [LCV22LogEntry] = []
    private let lock = NSLock()
    private let saveQueue = DispatchQueue(label: "LCV22Log.save", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    private let fileURL: URL

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = documents.appendingPathComponent("LCV22", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("runtime-log.json")
        storage = Self.loadEntries(from: fileURL)
        entries = storage
    }

    // MARK: 写入

    func write(_ message: String,
               category: LCV22LogCategory = .general,
               level: LCV22LogLevel = .info) {
        let entry = LCV22LogEntry(level: level, category: category, message: Self.sanitized(message))
        lock.lock()
        storage.append(entry)
        if storage.count > Self.capacity {
            storage.removeFirst(storage.count - Self.capacity)
        }
        lock.unlock()
        publishEntries()
        scheduleSave()
    }

    /// V34: 同步落盘版 — 配对等可能闪退的流程用，崩前最后一步也留得住
    /// （普通 write 是 0.5 秒防抖保存，崩了会丢最后几条）。
    func writeSync(_ message: String,
                   category: LCV22LogCategory = .general,
                   level: LCV22LogLevel = .info) {
        let entry = LCV22LogEntry(level: level, category: category, message: Self.sanitized(message))
        lock.lock()
        storage.append(entry)
        if storage.count > Self.capacity {
            storage.removeFirst(storage.count - Self.capacity)
        }
        pendingSave?.cancel()
        pendingSave = nil
        lock.unlock()
        saveNow()
        publishEntries()
    }

    func debug(_ message: String, category: LCV22LogCategory = .general) {
        write(message, category: category, level: .debug)
    }

    func info(_ message: String, category: LCV22LogCategory = .general) {
        write(message, category: category, level: .info)
    }

    func warning(_ message: String, category: LCV22LogCategory = .general) {
        write(message, category: category, level: .warning)
    }

    func error(_ message: String, category: LCV22LogCategory = .general) {
        write(message, category: category, level: .error)
    }

    func clear() {
        lock.lock()
        storage.removeAll()
        lock.unlock()
        publishEntries()
        scheduleSave()
    }

    // MARK: 读取

    /// 线程安全的当前快照（升序）。
    func snapshot() -> [LCV22LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    /// 最近 count 条（升序），可按分类 / 级别过滤。
    func tail(count: Int,
              category: LCV22LogCategory? = nil,
              level: LCV22LogLevel? = nil) -> [LCV22LogEntry] {
        var result = snapshot()
        if let category = category {
            result = result.filter { $0.category == category }
        }
        if let level = level {
            result = result.filter { $0.level == level }
        }
        let limit = max(1, min(count, Self.capacity))
        if result.count > limit {
            result = Array(result.suffix(limit))
        }
        return result
    }

    /// 导出文本（升序，一行一条）。
    func exportText(entries exported: [LCV22LogEntry]? = nil) -> String {
        let list = exported ?? snapshot()
        if list.isEmpty {
            return "（无日志）"
        }
        return list.map { $0.formattedLine }.joined(separator: "\n")
    }

    /// 把给定条目（默认全部）写成临时 .txt 文件供分享，失败返回 nil。
    func makeExportFile(entries exported: [LCV22LogEntry]? = nil) -> URL? {
        let stamp = LCV22LogDateFormatter.full.string(from: Date())
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: ":", with: "")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LCV22-log-\(stamp).txt")
        do {
            try exportText(entries: exported).write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    /// V32: never persist addresses or token-like blobs in the
    /// shareable runtime log (IPs, long hex/base64 runs).
    static func sanitized(_ message: String) -> String {
        var result = message
        let patterns = [
            (#"\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b"#, "<ip>"),
            (#"\b[0-9a-fA-F]{32,}\b"#, "<hex>"),
            (#"\b[A-Za-z0-9+/=_-]{40,}\b"#, "<token>"),
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                result = regex.stringByReplacingMatches(
                    in: result,
                    range: NSRange(result.startIndex..., in: result),
                    withTemplate: replacement)
            }
        }
        return result
    }

    // MARK: 内部

    private func publishEntries() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.entries = self.snapshot()
        }
    }

    private func scheduleSave() {
        lock.lock()
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.saveNow()
        }
        pendingSave = work
        lock.unlock()
        saveQueue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func saveNow() {
        let list = snapshot()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(list) else { return }
        try? data.write(to: fileURL, options: [.atomic])
    }

    private static func loadEntries(from url: URL) -> [LCV22LogEntry] {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([LCV22LogEntry].self, from: data) else {
            return []
        }
        if decoded.count > capacity {
            return Array(decoded.suffix(capacity))
        }
        return decoded
    }
}

/// 全局写日志入口，任意线程可调用。
/// 例：LCV22LogWrite("签名完成", category: .signing)
///     LCV22LogWrite("沙盒创建失败：\(error)", category: .sandbox, level: .error)
func LCV22LogWrite(_ message: String,
                   category: LCV22LogCategory = .general,
                   level: LCV22LogLevel = .info) {
    LCV22Log.shared.write(message, category: category, level: level)
}

/// V34: 同步落盘，任意线程可调用。只给崩前定位用的关键步骤。
func LCV22LogWriteSync(_ message: String,
                       category: LCV22LogCategory = .general,
                       level: LCV22LogLevel = .info) {
    LCV22Log.shared.writeSync(message, category: category, level: level)
}

/// V32: ObjC bridge so window/PiP code can write the same log.
@objc final class LCV22LogBridge: NSObject {
    @objc static func write(_ message: String, category: String, level: String) {
        LCV22Log.shared.write(
            message,
            category: LCV22LogCategory(rawValue: category) ?? .general,
            level: LCV22LogLevel(rawValue: level) ?? .info)
    }
}

// MARK: - 1) 运行日志：SwiftUI 页面

private struct LCV22ShareItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

private struct LCV22ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 系统运行日志页：搜索 + 分类 chips + 计数 + 清空 + 分享（当前筛选结果）。
struct LCV22LogView: View {
    @ObservedObject private var log = LCV22Log.shared
    @State private var searchText = ""
    @State private var filter: LCV22LogFilter = .all
    @State private var shareItem: LCV22ShareItem?
    @State private var showClearConfirm = false

    /// 筛选后条目，新 → 旧。
    private var filteredEntries: [LCV22LogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return log.entries.reversed().filter { entry in
            guard filter.matches(entry) else { return false }
            if query.isEmpty { return true }
            return entry.message.lowercased().contains(query)
                || entry.category.displayName.lowercased().contains(query)
                || entry.level.displayName.lowercased().contains(query)
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            searchBar
            filterChips
            countRow
            entryList
        }
        .navigationTitle("系统运行日志")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $shareItem) { item in
            LCV22ActivityView(items: [item.url])
        }
        .confirmationDialog("清空全部运行日志？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                log.clear()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("内存与落盘文件中的日志都会删除，不可恢复。")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField("搜索日志内容 / 分类 / 级别", text: $searchText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled(true)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(UIColor.secondarySystemBackground))
        .cornerRadius(10)
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LCV22LogFilter.allCases) { item in
                    Button {
                        filter = item
                    } label: {
                        Text(item.displayName)
                            .font(.subheadline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(filter == item ? Color.accentColor : Color(UIColor.secondarySystemBackground))
                            .foregroundColor(filter == item ? .white : .primary)
                            .cornerRadius(16)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    private var countRow: some View {
        HStack {
            Text("显示 \(filteredEntries.count) / 共 \(log.entries.count) 条（上限 \(LCV22Log.capacity)）")
                .font(.footnote)
                .foregroundColor(.secondary)
            Spacer()
            Button("分享") {
                // 分享当前筛选结果，按时间升序导出。
                if let url = log.makeExportFile(entries: Array(filteredEntries.reversed())) {
                    shareItem = LCV22ShareItem(url: url)
                }
            }
            .font(.footnote)
            .disabled(filteredEntries.isEmpty)
            Button("清空") {
                showClearConfirm = true
            }
            .font(.footnote)
            .foregroundColor(.red)
            .disabled(log.entries.isEmpty)
        }
        .padding(.horizontal)
    }

    private var entryList: some View {
        Group {
            if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text(log.entries.isEmpty ? "暂无日志" : "当前筛选下无日志")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredEntries) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(entry.level.shortName)
                                .font(.caption2.bold())
                                .foregroundColor(.white)
                                .frame(width: 16, height: 16)
                                .background(entry.level.color)
                                .cornerRadius(4)
                            Text(entry.category.displayName)
                                .font(.caption.bold())
                            Text(LCV22LogDateFormatter.short.string(from: entry.timestamp))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Text(entry.message)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
    }
}

// MARK: - 3) JIT 脚本：模型与内置预设（V23 真脚本）

/// 一条 JIT 脚本。预置脚本 isBuiltIn = true，只读；
/// 自定义脚本由用户编辑，持久化在 UserDefaults。
/// 预置脚本为 Ultimate（三合一）/ Gnoix / 原版的真脚本，客人
/// 启动时以 script-data 交给 StikDebug/StosDebug 执行；
/// 内置 JIT attach 不执行脚本。
struct LCV22JITScript: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var summary: String
    var body: String
    var isBuiltIn: Bool
}

extension LCV22JITScript {
    /// 预置脚本：Ultimate（三合一）+ Gnoix 的真脚本，逐字导入。
    /// 选中后经 script-data（base64）交给 StikDebug/StosDebug，
    /// 由它 attach 到客人进程执行；内置 JIT 不执行。
    static func decoded(_ base64: String) -> String {
        guard let data = Data(base64Encoded: base64),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text
    }

    static let builtIns: [LCV22JITScript] = [
        LCV22JITScript(
            id: "builtin.follow-app",
            name: "跟随应用设置（默认）",
            summary: "不覆盖：用每个应用自己设置的 JIT 脚本（没设过默认原版 universal.js）。",
            body: "",
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.ultimate-universal",
            name: "Ultimate universal.js（三合一）",
            summary: "三合一 V19 内置 universal（10983 字节，TXM brk 守卫增强版），全局覆盖所有客人。",
            body: decoded(LCV23JITData_ultimateUniversal.base64),
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.gnoix-universal",
            name: "universal.js（优化版）",
            summary: "优化版 universal（10558 字节），全局覆盖所有客人。",
            body: decoded(LCV23JITData_gnoixUniversal.base64),
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.ultimate-geode",
            name: "Ultimate Geode.js（三合一）",
            summary: "三合一内置 Geode 脚本（5859 字节），Geode 类客人用。",
            body: decoded(LCV23JITData_ultimateGeode.base64),
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.ultimate-macios",
            name: "Ultimate maciOS.js（三合一）",
            summary: "三合一内置 maciOS 脚本（3990 字节）。",
            body: decoded(LCV23JITData_ultimateMacIOS.base64),
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.stock-universal",
            name: "原版 universal.js（LC 3.8.16）",
            summary: "原版 LiveContainer 内置 universal（9828 字节），全局覆盖所有客人。",
            body: decoded(LCV23JITData_stockUniversal.base64),
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.none",
            name: "无脚本（只 attach）",
            summary: "不带脚本，只 attach 客人进程开 JIT。",
            body: "",
            isBuiltIn: true
        )
    ]

    /// 新建自定义脚本的草稿（未保存前不进列表）。
    static func newCustomDraft() -> LCV22JITScript {
        LCV22JITScript(
            id: "custom-\(UUID().uuidString)",
            name: "新自定义脚本",
            summary: "",
            body: """
            // 自定义 JIT 脚本：选中后以 script-data 交给 StikDebug/StosDebug
            // （内置 JIT 不执行脚本），
            // 在客人进程的调试会话里执行（send_command / log 等 API
            // 与 universal.js 相同）。可复制内置脚本再改。
            log("custom JIT script loaded");
            """,
            isBuiltIn: false
        )
    }
}

// MARK: - 3) JIT 脚本：存储与选择

/// JIT 脚本存储单例：自定义脚本 + 当前选中 id 持久化在 UserDefaults。
/// selectedScript 线程安全（后台线程可读）。
final class LCV22JITScriptStore: ObservableObject {
    static let shared = LCV22JITScriptStore()

    private static let customScriptsKey = "LCV22JITScripts.custom.v1"
    private static let selectedIDKey = "LCV22JITScripts.selectedID.v1"

    /// V24: fresh installs default to a real preset (Ultimate
    /// universal) so launch-with-JIT attaches with a script out of
    /// the box; an explicit earlier ⚡️ choice is kept as-is.
    static let defaultSelectedID = "builtin.ultimate-universal"

    @Published private(set) var customScripts: [LCV22JITScript] = []
    @Published private(set) var selectedID: String = LCV22JITScriptStore.defaultSelectedID

    private let lock = NSLock()
    private var customScriptsValue: [LCV22JITScript] = []
    private var selectedIDValue: String = LCV22JITScriptStore.defaultSelectedID

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.customScriptsKey),
           let decoded = try? JSONDecoder().decode([LCV22JITScript].self, from: data) {
            customScriptsValue = decoded.filter { !$0.isBuiltIn }
        }
        if let savedID = UserDefaults.standard.string(forKey: Self.selectedIDKey),
           !savedID.isEmpty {
            selectedIDValue = savedID
        }
        // 选中 id 指向已删除的自定义脚本时回退默认内置脚本。
        if script(withID: selectedIDValue, custom: customScriptsValue) == nil {
            selectedIDValue = Self.defaultSelectedID
        }
        customScripts = customScriptsValue
        selectedID = selectedIDValue
    }

    /// 内置 + 自定义（UI 列表用，主线程读）。
    var allScripts: [LCV22JITScript] {
        LCV22JITScript.builtIns + customScripts
    }

    /// 当前选中的脚本；选中项不存在时回退第一条内置脚本。任意线程可读。
    var selectedScript: LCV22JITScript {
        lock.lock()
        let id = selectedIDValue
        let custom = customScriptsValue
        lock.unlock()
        return script(withID: id, custom: custom)
            ?? script(withID: Self.defaultSelectedID, custom: custom)
            ?? LCV22JITScript.builtIns[0]
    }

    /// Look up any script (built-in or custom) by id. Any thread.
    func script(withID id: String) -> LCV22JITScript? {
        lock.lock()
        let custom = customScriptsValue
        lock.unlock()
        return script(withID: id, custom: custom)
    }

    func select(id: String) {
        lock.lock()
        let exists = script(withID: id, custom: customScriptsValue) != nil
        if exists {
            selectedIDValue = id
        }
        lock.unlock()
        guard exists else { return }
        UserDefaults.standard.set(id, forKey: Self.selectedIDKey)
        publish()
        LCV22LogWrite("JIT 脚本已切换：\(selectedScript.name)（\(id)）", category: .core)
    }

    /// 新增或更新一条自定义脚本（内置脚本不可写）。
    func upsertCustom(_ script: LCV22JITScript) {
        guard !script.isBuiltIn else { return }
        lock.lock()
        if let index = customScriptsValue.firstIndex(where: { $0.id == script.id }) {
            customScriptsValue[index] = script
        } else {
            customScriptsValue.append(script)
        }
        let snapshot = customScriptsValue
        lock.unlock()
        persistCustom(snapshot)
        publish()
        LCV22LogWrite("JIT 自定义脚本已保存：\(script.name)", category: .core)
    }

    func deleteCustom(id: String) {
        lock.lock()
        customScriptsValue.removeAll { $0.id == id }
        if selectedIDValue == id {
            selectedIDValue = Self.defaultSelectedID
            UserDefaults.standard.set(selectedIDValue, forKey: Self.selectedIDKey)
        }
        let snapshot = customScriptsValue
        lock.unlock()
        persistCustom(snapshot)
        publish()
        LCV22LogWrite("JIT 自定义脚本已删除：\(id)", category: .core)
    }

    /// 把一条内置脚本复制为自定义脚本并选中它，返回副本。
    @discardableResult
    func duplicateAsCustom(_ script: LCV22JITScript) -> LCV22JITScript {
        let copy = LCV22JITScript(
            id: "custom-\(UUID().uuidString)",
            name: "\(script.name) 副本",
            summary: script.summary,
            body: script.body,
            isBuiltIn: false
        )
        upsertCustom(copy)
        select(id: copy.id)
        return copy
    }

    private func script(withID id: String, custom: [LCV22JITScript]) -> LCV22JITScript? {
        LCV22JITScript.builtIns.first { $0.id == id } ?? custom.first { $0.id == id }
    }

    private func persistCustom(_ scripts: [LCV22JITScript]) {
        if let data = try? JSONEncoder().encode(scripts) {
            UserDefaults.standard.set(data, forKey: Self.customScriptsKey)
        }
    }

    private func publish() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            self.customScripts = self.customScriptsValue
            self.selectedID = self.selectedIDValue
            self.lock.unlock()
        }
    }
}

/// 当前选中的 JIT 脚本（全局访问器，任意线程可读）。
/// StikDebug/StosDebug 启动链路从这里取脚本正文；内置 JIT 不取。
func LCV22SelectedJITScript() -> LCV22JITScript {
    LCV22JITScriptStore.shared.selectedScript
}

/// V24 per-app JIT script resolution — the single owner of
/// "which script attaches to this guest".
/// - perAppID nil / "" / "follow-bolt": follow the ⚡️ selection.
///   If ⚡️ itself is 跟随应用设置， use the app's local-file script,
///   else the stock universal.js, so script-data is never empty
///   by accident.
/// - "local-file": the app's imported .js (base64 in appInfo).
/// - a built-in/custom script id: that script (builtin.none = "").
/// - unknown id (deleted custom): fall back to the ⚡️ selection.
/// Returns base64 script-data ("" = attach with no script) + name
/// for the launch log.
func LCV24ResolvedJITScript(perAppID: String?,
                            localBase64: String?) -> (base64: String, name: String) {
    let store = LCV22JITScriptStore.shared
    func base64(of script: LCV22JITScript) -> String {
        script.body.isEmpty ? "" : Data(script.body.utf8).base64EncodedString()
    }
    func stockUniversal() -> (base64: String, name: String) {
        if let stock = store.script(withID: "builtin.stock-universal") {
            return (base64(of: stock), stock.name)
        }
        return ("", "无脚本（只 attach）")
    }
    func followBolt() -> (base64: String, name: String) {
        let bolt = store.selectedScript
        if bolt.id == "builtin.follow-app" {
            if let localBase64, !localBase64.isEmpty {
                return (localBase64, "应用本地脚本文件")
            }
            return stockUniversal()
        }
        return (base64(of: bolt), "⚡️ \(bolt.name)")
    }
    switch perAppID ?? "" {
    case "", "follow-bolt":
        return followBolt()
    case "local-file":
        if let localBase64, !localBase64.isEmpty {
            return (localBase64, "应用本地脚本文件")
        }
        return followBolt()
    default:
        guard let script = store.script(withID: perAppID ?? "") else {
            return followBolt()
        }
        if script.id == "builtin.follow-app" {
            if let localBase64, !localBase64.isEmpty {
                return (localBase64, "应用本地脚本文件")
            }
            return stockUniversal()
        }
        return (base64(of: script), script.name)
    }
}

// MARK: - 3) JIT 脚本：SwiftUI 选择页与编辑器

/// JIT 脚本页（仅 StikDebug/StosDebug 生效）：点选当前脚本，
/// 查看 / 编辑 / 新建 / 删除自定义脚本。
struct LCV22JITScriptsView: View {
    @ObservedObject private var store = LCV22JITScriptStore.shared
    @State private var editingScript: LCV22JITScript?

    var body: some View {
        List {
            // V27: 回环双通道检测进 ⚡️ 流程（直连优先、VPN 回环
            // 回退、生效通道标明；与设置页配对区同一组件同一结论）。
            // ⚡️ 页本体（LCV22JITPageView）在 LCV22UI.swift，本子任务 一行
            // 加进 ⚡️ 页 Form 即可，届时这里可留可删。
            Section {
                Text("选中脚本仅在启动器为 StikDebug / StosDebug（含另一个缝合怪版）时，客人启动时交给它 attach 执行；内置 JIT 不执行脚本。选「跟随应用设置」则不覆盖，用每个应用自己的脚本。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                HStack {
                    Text("当前选中")
                    Spacer()
                    Text(store.selectedScript.name)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }

            Section {
                ForEach(LCV22JITScript.builtIns) { script in
                    scriptRow(script)
                }
            } header: {
                Text("预置脚本（Ultimate / 优化版 / 原版）")
            }

            Section {
                if store.customScripts.isEmpty {
                    Text("暂无自定义脚本")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(store.customScripts) { script in
                        scriptRow(script)
                    }
                }
                Button {
                    editingScript = LCV22JITScript.newCustomDraft()
                } label: {
                    Label("新建自定义脚本", systemImage: "plus.circle")
                }
            } header: {
                Text("自定义脚本")
            } footer: {
                Text("点一行即选中；点「查看」打开正文，预置脚本只读，可复制为自定义后修改。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("JIT 脚本")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingScript) { script in
            LCV22JITScriptEditorView(script: script)
        }
    }

    private func scriptRow(_ script: LCV22JITScript) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(script.name)
                    .font(.subheadline)
                if !script.summary.isEmpty {
                    Text(script.summary)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()
            if store.selectedID == script.id {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.accentColor)
            }
            Button("查看") {
                editingScript = script
            }
            .buttonStyle(.borderless)
            .font(.footnote)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            store.select(id: script.id)
        }
        .padding(.vertical, 2)
    }
}

/// 脚本查看 / 编辑页。预置脚本只读（可复制为自定义），自定义脚本可改名、改说明、改正文、删除。
struct LCV22JITScriptEditorView: View {
    let initial: LCV22JITScript

    @ObservedObject private var store = LCV22JITScriptStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var summary: String
    @State private var scriptBody: String
    @State private var showDeleteConfirm = false

    init(script: LCV22JITScript) {
        initial = script
        _name = State(initialValue: script.name)
        _summary = State(initialValue: script.summary)
        _scriptBody = State(initialValue: script.body)
    }

    private var isReadOnly: Bool { initial.isBuiltIn }

    private var canSave: Bool {
        !isReadOnly
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !scriptBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var existsInCustom: Bool {
        store.customScripts.contains { $0.id == initial.id }
    }

    var body: some View {
        NavigationView {
            // V23 fix: code box must scroll. TextEditor inside a Form
            // fights the form's own scroll view and long scripts get
            // clipped (overflow hidden). Full-height VStack instead:
            // editable scripts use a TextEditor filling the remaining
            // height (internal scroll), read-only built-ins use a
            // ScrollView+Text (a disabled TextEditor cannot scroll).
            VStack(alignment: .leading, spacing: 12) {
                Text(isReadOnly ? "预置脚本（只读）" : "自定义脚本")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                TextField("名称", text: $name)
                    .disabled(isReadOnly)
                    .textFieldStyle(.roundedBorder)
                TextField("说明（可选）", text: $summary)
                    .disabled(isReadOnly)
                    .textFieldStyle(.roundedBorder)
                Text("脚本正文（JavaScript）")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Group {
                    if isReadOnly {
                        ScrollView([.vertical, .horizontal], showsIndicators: true) {
                            Text(scriptBody.isEmpty ? "（无脚本正文）" : scriptBody)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                        }
                    } else {
                        TextEditor(text: $scriptBody)
                            .font(.system(.footnote, design: .monospaced))
                            .autocorrectionDisabled(true)
                            .textInputAutocapitalization(.never)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(uiColor: UIColor.separator), lineWidth: 0.5)
                )
                Text("保存并选中后，仅启动器为 StikDebug / StosDebug 时客人启动才执行；内置 JIT 不执行脚本。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                HStack(spacing: 16) {
                    if isReadOnly {
                        Button("复制为自定义并选中") {
                            store.duplicateAsCustom(initial)
                            dismiss()
                        }
                    } else {
                        Button("保存") {
                            var edited = initial
                            edited.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                            edited.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                            edited.body = scriptBody
                            store.upsertCustom(edited)
                            dismiss()
                        }
                        .disabled(!canSave)
                        if existsInCustom {
                            Button("删除此脚本", role: .destructive) {
                                showDeleteConfirm = true
                            }
                        }
                    }
                    Spacer()
                    Button("取消", role: .cancel) {
                        dismiss()
                    }
                }
            }
            .padding()
            .navigationTitle(initial.name)
            .navigationBarTitleDisplayMode(.inline)
            .confirmationDialog("删除此自定义脚本？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    store.deleteCustom(id: initial.id)
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
        }
        .navigationViewStyle(.stack)
    }
}
