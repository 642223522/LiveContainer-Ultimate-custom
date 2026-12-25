//
//  LCV22Tools.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V22（LC 3.8.16 底座）工具集，单文件三件套：
//  1) 运行日志：LCV22Log / LCV22LogView / 全局函数 LCV22LogWrite
//  2) MCP AI 插件调试：LCV22MCPServer / LCV22MCPView
//     本机 HTTP JSON-RPC 风格子集，127.0.0.1:8765，默认关闭，需手动开启。
//     不是完整的 MCP Streamable HTTP 实现（无 SSE、无会话管理、无鉴权），
//     仅供本机 AI 插件 / 脚本调试；开启期间本机其他 App 或网页理论上也能访问。
//  3) JIT 脚本：LCV22JITScript / LCV22JITScriptStore / LCV22JITScriptsView
//     内置脚本均为占位模板，尚未接通 StikDebug 执行链路；目前只做保存与选择。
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

    var displayName: String {
        switch self {
        case .signing: return "自签"
        case .sandbox: return "沙盒"
        case .core: return "Core"
        case .general: return "通用"
        }
    }
}

/// 日志页筛选 chips：全部 / 自签 / 沙盒 / 警告与错误 / Core。
enum LCV22LogFilter: String, CaseIterable, Identifiable {
    case all
    case signing
    case sandbox
    case warningsAndErrors
    case core

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "全部"
        case .signing: return "自签"
        case .sandbox: return "沙盒"
        case .warningsAndErrors: return "警告与错误"
        case .core: return "Core"
        }
    }

    func matches(_ entry: LCV22LogEntry) -> Bool {
        switch self {
        case .all: return true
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
        let entry = LCV22LogEntry(level: level, category: category, message: message)
        lock.lock()
        storage.append(entry)
        if storage.count > Self.capacity {
            storage.removeFirst(storage.count - Self.capacity)
        }
        lock.unlock()
        publishEntries()
        scheduleSave()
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

    /// 最近 count 条（升序），可按分类 / 级别过滤。供 MCP log.tail 用。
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

// MARK: - 2) MCP AI 插件调试：本机 HTTP JSON-RPC 服务器

/// 本机调试服务器：NWListener 绑 127.0.0.1:8765，只接受本机连接。
/// 协议为 JSON-RPC 2.0 风格子集（非完整 MCP Streamable HTTP，无 SSE / 会话 / 鉴权）：
/// - POST /mcp  {"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
/// - POST /mcp  {"jsonrpc":"2.0","id":2,"method":"tools/list"}
/// - POST /mcp  {"jsonrpc":"2.0","id":3,"method":"tools/call",
///               "params":{"name":"log.tail","arguments":{"count":50}}}
/// - 另支持 JSON-RPC 方法 ping、通知 notifications/initialized（无 id 返回 202）。
/// - GET / 或 /mcp 返回服务信息 JSON，可作健康检查。
/// 工具：ping / log.tail / app.info。
/// 默认关闭：init 不启动、不读任何自启开关，必须在 LCV22MCPView 里手动开启。
final class LCV22MCPServer: ObservableObject {
    static let shared = LCV22MCPServer()
    static let port: UInt16 = 8765
    static let maxRequestBytes = 1_048_576

    var endpoint: String { "http://127.0.0.1:\(Self.port)/mcp" }

    @Published private(set) var isRunning = false
    /// 启动中（已点开启、listener 尚未 ready），供开关保持开启态避免闪烁。
    @Published private(set) var isStarting = false
    @Published private(set) var statusText = "未启动（默认关闭）"
    @Published private(set) var lastErrorText: String?
    @Published private(set) var requestCount = 0
    @Published private(set) var lastMethodText: String?

    private let queue = DispatchQueue(label: "LCV22MCPServer", qos: .userInitiated)
    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var sessionID = UUID().uuidString
    private var runningOnQueue = false
    private var totalRequests = 0

    private init() {
        // 默认 OFF：这里什么都不启动。
    }

    // MARK: 启停（任意线程可调用）

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func startOnQueue() {
        guard listener == nil else { return }
        guard let port = NWEndpoint.Port(rawValue: Self.port) else {
            publishState(running: false, status: "启动失败", error: "端口 \(Self.port) 无效")
            return
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // 只绑回环地址，不对外网 / 局域网开放。
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: port)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            publishState(running: false, status: "启动失败", error: "\(error)")
            LCV22LogWrite("MCP 调试服务启动失败：\(error)", category: .core, level: .error)
            return
        }

        sessionID = UUID().uuidString
        newListener.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.runningOnQueue = true
                self.publishState(running: true, status: "监听中 \(self.endpoint)", error: nil)
                LCV22LogWrite("MCP 调试服务已启动：\(self.endpoint)", category: .core)
            case .waiting(let error):
                self.publishState(running: false, status: "等待中（端口可能被占用）", error: "\(error)")
            case .failed(let error):
                self.runningOnQueue = false
                self.listener = nil
                self.publishState(running: false, status: "已停止（失败）", error: "\(error)")
                LCV22LogWrite("MCP 调试服务失败：\(error)", category: .core, level: .error)
            case .cancelled:
                self.runningOnQueue = false
                self.publishState(running: false, status: "已停止", error: nil)
            default:
                break
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            self?.acceptOnQueue(connection)
        }
        listener = newListener
        publishState(running: false, status: "启动中…", error: nil)
        newListener.start(queue: queue)
    }

    private func stopOnQueue() {
        let wasRunning = listener != nil
        listener?.cancel()
        listener = nil
        for connection in connections.values {
            connection.cancel()
        }
        connections.removeAll()
        runningOnQueue = false
        publishState(running: false, status: "已停止", error: nil)
        if wasRunning {
            LCV22LogWrite("MCP 调试服务已停止", category: .core)
        }
    }

    private func publishState(running: Bool, status: String, error: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isRunning = running
            self.isStarting = (status == "启动中…")
            self.statusText = status
            self.lastErrorText = error
        }
    }

    private func publishRequest(method: String) {
        totalRequests += 1
        let count = totalRequests
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.requestCount = count
            self.lastMethodText = method
        }
    }

    // MARK: 连接与 HTTP 解析（均在 queue 上）

    private func acceptOnQueue(_ connection: NWConnection) {
        let id = UUID()
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.connections[id] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveOnQueue(id: id, connection: connection, buffer: Data())
    }

    private func receiveOnQueue(id: UUID, connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            var accumulated = buffer
            if let data = data, !data.isEmpty {
                accumulated.append(data)
            }
            if error != nil {
                connection.cancel()
                self.connections[id] = nil
                return
            }
            switch Self.parseHTTPRequest(accumulated) {
            case .incomplete:
                if isComplete || accumulated.count > Self.maxRequestBytes {
                    connection.cancel()
                    self.connections[id] = nil
                } else {
                    self.receiveOnQueue(id: id, connection: connection, buffer: accumulated)
                }
            case .tooLarge:
                self.respondOnQueue(id: id, connection: connection, status: 413,
                                    object: ["error": "request too large"])
            case .request(let request):
                let response = self.handleOnQueue(request)
                self.respondOnQueue(id: id, connection: connection,
                                    status: response.status, object: response.object)
            }
        }
    }

    private struct LCV22HTTPRequest {
        var method: String
        var path: String
        var body: Data
    }

    private enum LCV22HTTPParseResult {
        case incomplete
        case tooLarge
        case request(LCV22HTTPRequest)
    }

    private static func parseHTTPRequest(_ buffer: Data) -> LCV22HTTPParseResult {
        if buffer.count > maxRequestBytes {
            return .tooLarge
        }
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = buffer.range(of: separator) else {
            return buffer.count > 16_384 ? .tooLarge : .incomplete
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .tooLarge
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .tooLarge }
        let parts = requestLine.split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return .tooLarge }
        let method = parts[0].uppercased()
        let path = parts[1]

        var contentLength = 0
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let value = line.dropFirst("content-length:".count)
                    .trimmingCharacters(in: .whitespaces)
                contentLength = Int(value) ?? 0
            }
        }
        if contentLength < 0 || contentLength > maxRequestBytes {
            return .tooLarge
        }
        let bodyStart = headerRange.upperBound
        let available = buffer.count - bodyStart
        if available < contentLength {
            return .incomplete
        }
        let body = contentLength > 0
            ? buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
            : Data()
        return .request(LCV22HTTPRequest(method: method, path: path, body: body))
    }

    private func respondOnQueue(id: UUID, connection: NWConnection, status: Int, object: [String: Any]?) {
        let body: Data
        if let object = object,
           let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
            body = data
        } else {
            body = Data()
        }
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 202: reason = "Accepted"
        case 204: reason = "No Content"
        case 400: reason = "Bad Request"
        case 405: reason = "Method Not Allowed"
        case 413: reason = "Payload Too Large"
        default: reason = "OK"
        }
        var header = "HTTP/1.1 \(status) \(reason)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Mcp-Session-Id: \(sessionID)\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        header += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        header += "Access-Control-Allow-Headers: Content-Type, Authorization, Mcp-Session-Id, MCP-Protocol-Version\r\n"
        header += "Access-Control-Expose-Headers: Mcp-Session-Id\r\n"
        header += "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            self?.connections[id] = nil
        })
    }

    // MARK: JSON-RPC 分发

    private func handleOnQueue(_ request: LCV22HTTPRequest) -> (status: Int, object: [String: Any]?) {
        switch request.method {
        case "OPTIONS":
            return (204, nil)
        case "GET":
            publishRequest(method: "GET \(request.path)")
            return (200, [
                "name": "LCV22 MCP Debug",
                "endpoint": endpoint,
                "transport": "http-jsonrpc-subset",
                "methods": ["initialize", "ping", "tools/list", "tools/call"],
                "tools": Self.toolNames
            ])
        case "POST":
            return handleJSONRPCOnQueue(body: request.body)
        default:
            return (405, ["error": "method not allowed: \(request.method)"])
        }
    }

    private static let toolNames = ["ping", "log.tail", "app.info"]

    private func handleJSONRPCOnQueue(body: Data) -> (status: Int, object: [String: Any]?) {
        guard let parsed = try? JSONSerialization.jsonObject(with: body, options: []) else {
            return (400, Self.rpcError(id: NSNull(), code: -32700, message: "Parse error"))
        }
        if parsed is [Any] {
            return (400, Self.rpcError(id: NSNull(), code: -32600,
                                       message: "Batch requests are not supported"))
        }
        guard let dict = parsed as? [String: Any],
              let method = dict["method"] as? String else {
            return (400, Self.rpcError(id: NSNull(), code: -32600, message: "Invalid Request"))
        }
        let hasID = dict.keys.contains("id")
        let id: Any = dict["id"] ?? NSNull()
        let params = dict["params"] as? [String: Any] ?? [:]

        publishRequest(method: method)
        LCV22LogWrite("MCP 请求：\(method)", category: .core, level: .debug)

        let result: [String: Any]
        switch method {
        case "initialize":
            result = [
                "protocolVersion": "2024-11-05",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "LCV22 MCP Debug", "version": "22.0"]
            ]
        case "notifications/initialized", "notifications/cancelled":
            result = [:]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": Self.toolDefinitions]
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let outcome = callToolOnQueue(name: name, arguments: arguments)
            result = [
                "content": [["type": "text", "text": outcome.text]],
                "isError": outcome.isError
            ]
        default:
            if !hasID {
                return (202, nil)
            }
            return (200, Self.rpcError(id: id, code: -32601, message: "Method not found: \(method)"))
        }

        if !hasID {
            // JSON-RPC 通知：无 id，不回结果体。
            return (202, nil)
        }
        return (200, ["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func rpcError(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private static var toolDefinitions: [[String: Any]] {
        [
            [
                "name": "ping",
                "description": "连通性检查，返回 pong 与当前时间。",
                "inputSchema": ["type": "object", "properties": [String: Any](), "additionalProperties": false]
            ],
            [
                "name": "log.tail",
                "description": "读取最近的运行日志（JSON 文本）。arguments: count(1-500,默认50), category(signing/sandbox/core/general,可选), level(debug/info/warning/error,可选)。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "count": ["type": "integer", "minimum": 1, "maximum": 500, "default": 50],
                        "category": ["type": "string", "enum": ["signing", "sandbox", "core", "general"]],
                        "level": ["type": "string", "enum": ["debug", "info", "warning", "error"]]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "app.info",
                "description": "返回 App / 系统 / 日志 / MCP / 当前 JIT 脚本的基本信息（JSON 文本，不含设备名与账号信息）。",
                "inputSchema": ["type": "object", "properties": [String: Any](), "additionalProperties": false]
            ]
        ]
    }

    private func callToolOnQueue(name: String, arguments: [String: Any]) -> (text: String, isError: Bool) {
        switch name {
        case "ping":
            return ("pong\n\(LCV22LogDateFormatter.iso8601.string(from: Date()))", false)
        case "log.tail":
            let count = (arguments["count"] as? NSNumber)?.intValue ?? 50
            let category = (arguments["category"] as? String).flatMap { LCV22LogCategory(rawValue: $0) }
            let level = (arguments["level"] as? String).flatMap { LCV22LogLevel(rawValue: $0) }
            let entries = LCV22Log.shared.tail(count: count, category: category, level: level)
            let payload: [String: Any] = [
                "count": entries.count,
                "entries": entries.map { entry in
                    [
                        "time": LCV22LogDateFormatter.iso8601.string(from: entry.timestamp),
                        "level": entry.level.rawValue,
                        "category": entry.category.rawValue,
                        "message": entry.message
                    ] as [String: Any]
                }
            ]
            return (Self.jsonText(payload), false)
        case "app.info":
            let info = Bundle.main.infoDictionary ?? [:]
            let script = LCV22JITScriptStore.shared.selectedScript
            let payload: [String: Any] = [
                "appName": (info["CFBundleDisplayName"] as? String)
                    ?? (info["CFBundleName"] as? String) ?? "LiveContainer",
                "bundleID": Bundle.main.bundleIdentifier ?? "",
                "version": (info["CFBundleShortVersionString"] as? String) ?? "",
                "build": (info["CFBundleVersion"] as? String) ?? "",
                "systemName": UIDevice.current.systemName,
                "systemVersion": UIDevice.current.systemVersion,
                "deviceModel": UIDevice.current.model,
                "processName": ProcessInfo.processInfo.processName,
                "logEntryCount": LCV22Log.shared.count,
                "logCapacity": LCV22Log.capacity,
                "mcpEndpoint": endpoint,
                "mcpRunning": runningOnQueue,
                "selectedJITScriptID": script.id,
                "selectedJITScriptName": script.name
            ]
            return (Self.jsonText(payload), false)
        default:
            return ("Unknown tool: \(name). Available: \(Self.toolNames.joined(separator: ", "))", true)
        }
    }

    private static func jsonText(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

// MARK: - 2) MCP AI 插件调试：SwiftUI 页面

/// AI 插件调试 (MCP) 页：启停开关（默认关）/ 状态 / 端点 / 工具说明。
struct LCV22MCPView: View {
    @ObservedObject private var server = LCV22MCPServer.shared
    @State private var copiedEndpoint = false

    private var runningBinding: Binding<Bool> {
        Binding(
            get: { server.isRunning || server.isStarting },
            set: { newValue in
                if newValue {
                    server.start()
                } else {
                    server.stop()
                }
            }
        )
    }

    var body: some View {
        List {
            Section {
                Toggle("启用本机 MCP 调试服务", isOn: runningBinding)
                HStack {
                    Text("状态")
                    Spacer()
                    Text(server.statusText)
                        .foregroundColor(server.isRunning ? .green : .secondary)
                        .multilineTextAlignment(.trailing)
                }
                HStack {
                    Text("端点")
                    Spacer()
                    Text(server.endpoint)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
                Button(copiedEndpoint ? "已复制端点" : "复制端点") {
                    UIPasteboard.general.string = server.endpoint
                    copiedEndpoint = true
                }
                HStack {
                    Text("已处理请求")
                    Spacer()
                    Text("\(server.requestCount)")
                        .foregroundColor(.secondary)
                }
                if let lastMethod = server.lastMethodText {
                    HStack {
                        Text("最近方法")
                        Spacer()
                        Text(lastMethod)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
                if let error = server.lastErrorText {
                    Text(error)
                        .font(.footnote)
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                }
            } header: {
                Text("服务")
            } footer: {
                Text("默认关闭，App 重启后不会自动开启。只监听 127.0.0.1 本机回环，不对外网开放；但无鉴权，开启期间本机其他 App 或网页理论上也能访问，调试完请关掉。")
            }

            Section {
                toolRow(name: "ping", detail: "连通性检查，返回 pong 与时间。")
                toolRow(name: "log.tail", detail: "读取最近运行日志。参数 count(默认50) / category / level。")
                toolRow(name: "app.info", detail: "App、系统、日志、MCP 与当前 JIT 脚本信息。")
            } header: {
                Text("工具（tools/call）")
            }

            Section {
                Text("curl -s http://127.0.0.1:8765/mcp -H 'Content-Type: application/json' -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}'")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            } header: {
                Text("调用示例")
            } footer: {
                Text("支持 initialize / ping / tools/list / tools/call 的 JSON-RPC 风格子集，非完整 MCP Streamable HTTP（无 SSE、无会话管理）。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("AI 插件调试 (MCP)")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func toolRow(name: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.system(.subheadline, design: .monospaced).bold())
            Text(detail)
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 3) JIT 脚本：模型与内置预设（占位模板）

/// 一条 JIT 脚本。内置脚本 isBuiltIn = true，只读；
/// 自定义脚本由用户编辑，持久化在 UserDefaults。
/// 注意：内置脚本全部是占位模板，尚未接通 StikDebug 的脚本执行链路，
/// 真正接入时需按 StikDebug 实际脚本 API 改写，不能当成已生效的功能。
struct LCV22JITScript: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var summary: String
    var body: String
    var isBuiltIn: Bool
}

extension LCV22JITScript {
    /// 内置预设（6 条，均为占位模板，已在名称 / 说明 / 脚本注释里标注）。
    static let builtIns: [LCV22JITScript] = [
        LCV22JITScript(
            id: "builtin.default",
            name: "默认（占位）",
            summary: "占位模板：只打一行日志。接通 StikDebug 后替换为其默认脚本。",
            body: """
            // LCV22 内置 JIT 脚本：默认（占位模板，未接通 StikDebug 执行链路）
            // 接入时按 StikDebug 的脚本 API 改写本文件内容。
            (function () {
              var log = (typeof console !== "undefined" && console.log)
                ? console.log
                : function () {};
              log("[LCV22 JIT] default placeholder script loaded");
              // TODO: 在此调用 StikDebug 提供的 JIT 启用接口（占位）。
              return true;
            })();
            """,
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.memory-limit-raise",
            name: "提高内存上限（占位，未生效）",
            summary: "占位模板：JS 本身改不了内存上限，真正靠 increased-memory-limit 权限；此处仅预留钩子。",
            body: """
            // LCV22 内置 JIT 脚本：提高内存上限（占位模板，未生效）
            // 说明：iOS 内存上限由 entitlement（increased-memory-limit）
            // 与系统 memorystatus 决定，JS 脚本无法直接提高。
            // 本脚本只预留钩子位置，接通 StikDebug 后若其提供对应接口再填。
            (function () {
              var log = (typeof console !== "undefined" && console.log)
                ? console.log
                : function () {};
              function raiseMemoryLimitPlaceholder() {
                log("[LCV22 JIT] memory-limit raise is a placeholder, no effect");
                return false;
              }
              return raiseMemoryLimitPlaceholder();
            })();
            """,
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.verbose-log",
            name: "详细日志（占位）",
            summary: "占位模板：预留分级日志输出，排查 JIT 附加失败时用。",
            body: """
            // LCV22 内置 JIT 脚本：详细日志（占位模板，未接通 StikDebug 执行链路）
            (function () {
              var log = (typeof console !== "undefined" && console.log)
                ? console.log
                : function () {};
              var levels = ["debug", "info", "warning", "error"];
              for (var i = 0; i < levels.length; i++) {
                log("[LCV22 JIT][verbose][" + levels[i] + "] placeholder");
              }
              // TODO: 接通后把 StikDebug 的附加过程日志转发到运行日志。
              return true;
            })();
            """,
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.minimal",
            name: "最小脚本（占位）",
            summary: "占位模板：什么都不做，验证脚本链路本身是否通。",
            body: """
            // LCV22 内置 JIT 脚本：最小脚本（占位模板）
            // 用途：链路接通后先跑它，确认脚本能被加载执行，再换正式脚本。
            (function () {
              return true;
            })();
            """,
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.delayed-attach",
            name: "延迟附加（占位）",
            summary: "占位模板：预留延迟执行钩子；脚本环境未必有 setTimeout，已做存在性判断。",
            body: """
            // LCV22 内置 JIT 脚本：延迟附加（占位模板，未接通 StikDebug 执行链路）
            // 注意：StikDebug 脚本环境未必提供 setTimeout，下面已做判断，
            // 没有定时器时退化为立即执行占位逻辑。
            (function () {
              var log = (typeof console !== "undefined" && console.log)
                ? console.log
                : function () {};
              function attachPlaceholder() {
                log("[LCV22 JIT] delayed attach placeholder fired");
                // TODO: 在此调用 StikDebug 的附加 / JIT 启用接口（占位）。
              }
              if (typeof setTimeout === "function") {
                setTimeout(attachPlaceholder, 1000);
              } else {
                attachPlaceholder();
              }
              return true;
            })();
            """,
            isBuiltIn: true
        ),
        LCV22JITScript(
            id: "builtin.diagnostics",
            name: "环境诊断（占位）",
            summary: "占位模板：枚举脚本环境里常见全局对象是否存在，接通后用来摸清可用 API。",
            body: """
            // LCV22 内置 JIT 脚本：环境诊断（占位模板，未接通 StikDebug 执行链路）
            // 用途：链路接通后跑一遍，看脚本环境到底暴露了哪些全局对象，
            // 再据此改写其他脚本，避免凭空假设 API。
            (function () {
              var log = (typeof console !== "undefined" && console.log)
                ? console.log
                : function () {};
              var names = ["console", "setTimeout", "setInterval",
                           "require", "module", "process", "globalThis"];
              var report = {};
              for (var i = 0; i < names.length; i++) {
                try {
                  report[names[i]] = typeof eval(names[i]);
                } catch (e) {
                  report[names[i]] = "undefined";
                }
              }
              log("[LCV22 JIT] diagnostics: " + JSON.stringify(report));
              return report;
            })();
            """,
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
            // 自定义 JIT 脚本（占位：尚未接通 StikDebug 执行链路）
            (function () {
              var log = (typeof console !== "undefined" && console.log)
                ? console.log
                : function () {};
              log("[LCV22 JIT] custom script loaded");
              return true;
            })();
            """,
            isBuiltIn: false
        )
    }
}

// MARK: - 3) JIT 脚本：存储与选择

/// JIT 脚本存储单例：自定义脚本 + 当前选中 id 持久化在 UserDefaults。
/// selectedScript 线程安全（MCP app.info 会在后台线程读）。
final class LCV22JITScriptStore: ObservableObject {
    static let shared = LCV22JITScriptStore()

    private static let customScriptsKey = "LCV22JITScripts.custom.v1"
    private static let selectedIDKey = "LCV22JITScripts.selectedID.v1"

    @Published private(set) var customScripts: [LCV22JITScript] = []
    @Published private(set) var selectedID: String = LCV22JITScript.builtIns[0].id

    private let lock = NSLock()
    private var customScriptsValue: [LCV22JITScript] = []
    private var selectedIDValue: String = LCV22JITScript.builtIns[0].id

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
            selectedIDValue = LCV22JITScript.builtIns[0].id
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
        return script(withID: id, custom: custom) ?? LCV22JITScript.builtIns[0]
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
            selectedIDValue = LCV22JITScript.builtIns[0].id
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
/// 后续接通 StikDebug 时，执行链路从这里取脚本正文。
func LCV22SelectedJITScript() -> LCV22JITScript {
    LCV22JITScriptStore.shared.selectedScript
}

// MARK: - 3) JIT 脚本：SwiftUI 选择页与编辑器

/// 内置 JIT 脚本页：点选当前脚本，查看 / 编辑 / 新建 / 删除自定义脚本。
struct LCV22JITScriptsView: View {
    @ObservedObject private var store = LCV22JITScriptStore.shared
    @State private var editingScript: LCV22JITScript?

    var body: some View {
        List {
            Section {
                Text("内置脚本均为占位模板，尚未接通 StikDebug 执行链路；当前只保存与选择，选中脚本供后续接入时读取。")
                    .font(.footnote)
                    .foregroundColor(.orange)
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
                Text("内置脚本（占位模板）")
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
                Text("点一行即选中；点「查看」打开正文，内置脚本只读，可复制为自定义后修改。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("内置 JIT 脚本")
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

/// 脚本查看 / 编辑页。内置脚本只读（可复制为自定义），自定义脚本可改名、改说明、改正文、删除。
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
            Form {
                Section {
                    TextField("名称", text: $name)
                        .disabled(isReadOnly)
                    TextField("说明（可选）", text: $summary)
                        .disabled(isReadOnly)
                } header: {
                    Text(isReadOnly ? "内置脚本（只读，占位模板）" : "自定义脚本")
                }

                Section {
                    TextEditor(text: $scriptBody)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 260)
                        .disabled(isReadOnly)
                        .autocorrectionDisabled(true)
                } header: {
                    Text("脚本正文（JavaScript）")
                } footer: {
                    Text("尚未接通 StikDebug 执行链路，保存后只作为当前选中脚本的候选正文。")
                }

                Section {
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
                    Button("取消", role: .cancel) {
                        dismiss()
                    }
                }
            }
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
