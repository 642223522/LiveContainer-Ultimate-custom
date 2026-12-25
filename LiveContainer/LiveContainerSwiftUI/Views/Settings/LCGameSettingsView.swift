//
//  LCGameSettingsView.swift
//  LiveContainerSwiftUI
//
//  V24: 游戏设置 restored from 缝合怪 V19 (custom v10 page)
//  under 缝合怪 settings, adapted to the clean LC 3.8.16 base.
//  导入数据包 / 存档导出导入 / 导入 Mod / 导入金手指 / 恢复默认设置.
//  Data root = selected container Documents; if a shared shell keeps
//  games under Documents/games/<tid>, pick the game first.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Export presenter (document picker, copy-out)

final class LCExportPresenter: NSObject, UIDocumentPickerDelegate {
    private static var active: LCExportPresenter?
    private var onFinish: (() -> Void)?
    // Custom v33: picked destination (nil = cancelled / no presenter)
    private var onPick: (([URL]?) -> Void)?

    static func export(urls: [URL], onPick: @escaping ([URL]?) -> Void) {
        export(urls: urls, onFinish: nil, onPick: onPick)
    }

    static func export(urls: [URL], onFinish: (() -> Void)? = nil,
                       onPick: (([URL]?) -> Void)? = nil) {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            onPick?(nil)
            onFinish?()
            return
        }
        var presenter = root
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        let helper = LCExportPresenter()
        helper.onFinish = onFinish
        helper.onPick = onPick
        active = helper
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = helper
        presenter.present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        finish(picked: urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(picked: nil)
    }

    private func finish(picked: [URL]?) {
        let callback = onFinish
        let pick = onPick
        onFinish = nil
        onPick = nil
        Self.active = nil
        pick?(picked)
        callback?()
    }
}

// MARK: - Cheat file model

struct LCCheatEntry: Identifiable {
    let id: String
    let name: String
    let body: String
}

enum LCCheatFile {
    static func parse(_ text: String) -> [LCCheatEntry] {
        var entries: [LCCheatEntry] = []
        var currentName: String? = nil
        var currentBody: [String] = []
        func flush() {
            if let name = currentName {
                entries.append(LCCheatEntry(id: name, name: name, body: currentBody.joined(separator: "\n")))
            }
            currentBody = []
        }
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
                flush()
                currentName = String(trimmed.dropFirst().dropLast())
            } else if currentName != nil {
                currentBody.append(line)
            }
        }
        flush()
        return entries
    }

    static func render(entries: [LCCheatEntry], disabled: Set<String>) -> String {
        entries
            .filter { !disabled.contains($0.name) }
            .map { "[\($0.name)]\n\($0.body.trimmingCharacters(in: .whitespacesAndNewlines))" }
            .joined(separator: "\n\n") + "\n"
    }
}

// MARK: - Main view

struct LCGameSettingsView: View {
    @EnvironmentObject private var sharedModel: SharedModel

    @AppStorage("LCGameSettingsAppId") private var storedAppId = ""
    @AppStorage("LCGameSettingsContainer") private var storedContainer = ""
    @AppStorage("LCGameSettingsTid") private var storedTid = ""

    @State private var busy = false
    @State private var errorInfo = ""
    @State private var errorShow = false
    @State private var successInfo = ""
    @State private var successShow = false
    @State private var refreshToken = 0

    @State private var importingDataPack = false
    @State private var importingSave = false
    @State private var importingMod = false
    @State private var importingCheat = false
    @State private var pendingSaveDestName: String? = nil

    private var allApps: [LCAppModel] {
        sharedModel.isHiddenAppUnlocked ? sharedModel.apps + sharedModel.hiddenApps : sharedModel.apps
    }

    private func appId(_ app: LCAppModel) -> String {
        "\(app.uiIsShared ? "shared" : "local")|\(app.appInfo.relativeBundlePath ?? app.displayName)"
    }

    private var selectedApp: LCAppModel? {
        if let app = allApps.first(where: { appId($0) == storedAppId }) {
            return app
        }
        return allApps.first
    }

    private var selectedContainer: LCContainer? {
        guard let app = selectedApp else { return nil }
        if let container = app.uiContainers.first(where: { $0.folderName == storedContainer }) {
            return container
        }
        return app.uiSelectedContainer ?? app.uiContainers.first
    }

    private var documentsRoot: URL? {
        guard let container = selectedContainer else { return nil }
        return container.containerURL.appendingPathComponent("Documents", isDirectory: true)
    }

    private var gameTids: [String] {
        _ = refreshToken
        guard let docs = documentsRoot else { return [] }
        let gamesDir = docs.appendingPathComponent("games", isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: gamesDir.path)) ?? []
        return contents.filter { name in
            var isDir: ObjCBool = false
            let path = gamesDir.appendingPathComponent(name).path
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }.sorted()
    }

    private var dataRoot: URL? {
        guard let docs = documentsRoot else { return nil }
        let tids = gameTids
        if !tids.isEmpty {
            let tid = tids.contains(storedTid) ? storedTid : tids[0]
            return docs.appendingPathComponent("games", isDirectory: true)
                .appendingPathComponent(tid, isDirectory: true)
        }
        return docs
    }

    var body: some View {
        Form {
            targetSection
            if dataRoot != nil {
                dataPackSection
                saveSection
                modSection
                cheatSection
            }
            Section {
                Button(role: .destructive) {
                    storedAppId = ""
                    storedContainer = ""
                    storedTid = ""
                    refreshToken += 1
                    showSuccess("已恢复默认设置".loc)
                } label: {
                    Label("恢复默认设置".loc, systemImage: "arrow.counterclockwise")
                }
            } footer: {
                Text("只清除本页的选择，不动游戏数据。".loc)
            }
        }
        .navigationTitle("游戏设置".loc)
        .navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .overlay {
            if busy {
                ProgressView()
                    .padding(20)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color(uiColor: UIColor.secondarySystemBackground)))
            }
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(errorInfo)
        }
        .alert("完成".loc, isPresented: $successShow) {
            Button("lc.common.ok".loc, role: .cancel) {}
        } message: {
            Text(successInfo)
        }
        .betterFileImporter(isPresented: $importingDataPack, types: [UTType(filenameExtension: "img") ?? .data], multiple: false, callback: { urls in
            if let url = urls.first { importDataPack(from: url) }
        }, onDismiss: { importingDataPack = false })
        .betterFileImporter(isPresented: $importingSave, types: [.folder], multiple: false, callback: { urls in
            if let url = urls.first { importSave(from: url) }
        }, onDismiss: { importingSave = false })
        .betterFileImporter(isPresented: $importingMod, types: [.folder], multiple: false, callback: { urls in
            if let url = urls.first { importMod(from: url) }
        }, onDismiss: { importingMod = false })
        .betterFileImporter(isPresented: $importingCheat, types: [.plainText], multiple: false, callback: { urls in
            if let url = urls.first { importCheat(from: url) }
        }, onDismiss: { importingCheat = false })
    }

    // MARK: Sections

    private var targetSection: some View {
        Section {
            if allApps.isEmpty {
                Text("容器里还没有应用，先装一个游戏。".loc)
                    .foregroundStyle(.secondary)
            } else {
                Menu {
                    ForEach(allApps, id: \.self) { app in
                        Button {
                            storedAppId = appId(app)
                            storedContainer = ""
                            storedTid = ""
                            refreshToken += 1
                        } label: {
                            if app == selectedApp {
                                Label(app.displayName, systemImage: "checkmark")
                            } else {
                                Text(app.displayName)
                            }
                        }
                    }
                } label: {
                    HStack {
                        Label("游戏".loc, systemImage: "gamecontroller")
                        Spacer()
                        Text(selectedApp?.displayName ?? "未选择".loc)
                            .foregroundStyle(.secondary)
                    }
                }
                if let app = selectedApp, app.uiContainers.count > 1 {
                    Menu {
                        ForEach(app.uiContainers, id: \.folderName) { container in
                            Button {
                                storedContainer = container.folderName
                                storedTid = ""
                                refreshToken += 1
                            } label: {
                                if container.folderName == selectedContainer?.folderName {
                                    Label(container.name, systemImage: "checkmark")
                                } else {
                                    Text(container.name)
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Label("数据容器".loc, systemImage: "archivebox")
                            Spacer()
                            Text(selectedContainer?.name ?? "")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if gameTids.count > 1 {
                    Menu {
                        ForEach(gameTids, id: \.self) { tid in
                            Button {
                                storedTid = tid
                                refreshToken += 1
                            } label: {
                                if tid == (gameTids.contains(storedTid) ? storedTid : gameTids.first) {
                                    Label(tid, systemImage: "checkmark")
                                } else {
                                    Text(tid)
                                }
                            }
                        }
                    } label: {
                        HStack {
                            Label("游戏数据".loc, systemImage: "folder")
                            Spacer()
                            Text(gameTids.contains(storedTid) ? storedTid : (gameTids.first ?? ""))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let root = dataRoot {
                    Text(root.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        } header: {
            Text("目标".loc)
        }
    }

    private var dataPackSection: some View {
        Section {
            if let root = dataRoot {
                let romfs = root.appendingPathComponent("romfs.img")
                HStack {
                    Label("romfs.img", systemImage: "opticaldisc")
                    Spacer()
                    Text(FileManager.default.fileExists(atPath: romfs.path)
                         ? fileSizeText(romfs)
                         : "未导入".loc)
                        .foregroundStyle(.secondary)
                }
            }
            Button {
                importingDataPack = true
            } label: {
                Label("导入数据包".loc, systemImage: "square.and.arrow.down")
            }
        } header: {
            Text("数据包".loc)
        } footer: {
            Text("NX2 数据包 romfs.img 从这里导入；S2Arm 的 game.img 仍走壳内「放这里导入」。".loc)
        }
    }

    private var saveDirs: [URL] {
        _ = refreshToken
        guard let root = dataRoot else { return [] }
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        return names
            .filter { $0 == "save" || $0.hasPrefix("SaveData") }
            .sorted()
            .map { root.appendingPathComponent($0, isDirectory: true) }
            .filter { url in
                var isDir: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
            }
    }

    private var saveSection: some View {
        Section {
            if saveDirs.isEmpty {
                Text("还没有存档目录（save / SaveData）。".loc)
                    .foregroundStyle(.secondary)
            }
            ForEach(saveDirs, id: \.path) { dir in
                HStack {
                    Label(dir.lastPathComponent, systemImage: "memorychip")
                    Spacer()
                    Button("导出".loc) {
                        LCExportPresenter.export(urls: [dir])
                    }
                    .buttonStyle(.bordered)
                }
            }
            Menu {
                Button("导入为 save（NX2）".loc) {
                    pendingSaveDestName = "save"
                    importingSave = true
                }
                Button("导入为 SaveData（S2Arm）".loc) {
                    pendingSaveDestName = "SaveData"
                    importingSave = true
                }
            } label: {
                Label("导入存档".loc, systemImage: "square.and.arrow.down")
            }
        } header: {
            Text("存档".loc)
        } footer: {
            Text("导入前自动把现有存档备份到 save-backups/时间戳。".loc)
        }
    }

    private var modDirs: [(name: String, url: URL, enabled: Bool)] {
        _ = refreshToken
        guard let root = dataRoot else { return [] }
        let modsDir = root.appendingPathComponent("mods", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: modsDir.path)) ?? []
        return names.sorted().compactMap { name in
            let url = modsDir.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                return nil
            }
            if name.hasPrefix(".off-") {
                return (String(name.dropFirst(5)), url, false)
            }
            return (name, url, true)
        }
    }

    private var modSection: some View {
        Section {
            if modDirs.isEmpty {
                Text("还没有 Mod。".loc)
                    .foregroundStyle(.secondary)
            }
            ForEach(modDirs, id: \.url.path) { mod in
                HStack {
                    Label(mod.name, systemImage: "puzzlepiece.extension")
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { mod.enabled },
                        set: { setModEnabled(mod, enabled: $0) }
                    ))
                    .labelsHidden()
                    Button(role: .destructive) {
                        deleteItem(mod.url)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                }
            }
            Button {
                importingMod = true
            } label: {
                Label("导入 Mod".loc, systemImage: "square.and.arrow.down")
            }
        } header: {
            Text("Mod".loc)
        } footer: {
            Text("Mod 放进 mods/名称/romfs/，关掉开关改名 .off-名称 即禁用，重启游戏生效。".loc)
        }
    }

    private var cheatFiles: [URL] {
        _ = refreshToken
        guard let root = dataRoot else { return [] }
        let cheatsDir = root.appendingPathComponent("cheats", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cheatsDir.path)) ?? []
        return names
            .filter { $0.hasSuffix(".txt") && !$0.hasPrefix(".") }
            .sorted()
            .map { cheatsDir.appendingPathComponent($0) }
    }

    private var cheatSection: some View {
        Section {
            if cheatFiles.isEmpty {
                Text("还没有金手指文件。".loc)
                    .foregroundStyle(.secondary)
            }
            ForEach(cheatFiles, id: \.path) { file in
                NavigationLink {
                    LCCheatEntriesView(fileURL: file)
                } label: {
                    Label(file.lastPathComponent, systemImage: "wand.and.stars")
                }
            }
            Button {
                importingCheat = true
            } label: {
                Label("导入金手指".loc, systemImage: "square.and.arrow.down")
            }
        } header: {
            Text("金手指".loc)
        } footer: {
            Text("文件放进 cheats/BuildID.txt，点进去逐条开关。代码型金手指仍须打包烘入。".loc)
        }
    }

    // MARK: File operations

    private func fileSizeText(_ url: URL) -> String {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private func showSuccess(_ message: String) {
        successInfo = message
        successShow = true
    }

    private func runFileOp(_ work: @escaping () throws -> String) {
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let message = try work()
                DispatchQueue.main.async {
                    busy = false
                    refreshToken += 1
                    showSuccess(message)
                }
            } catch {
                DispatchQueue.main.async {
                    busy = false
                    refreshToken += 1
                    errorInfo = error.localizedDescription
                    errorShow = true
                }
            }
        }
    }

    private func withSecurityScope<T>(_ url: URL, _ work: () throws -> T) rethrows -> T {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        return try work()
    }

    private func importDataPack(from url: URL) {
        guard let root = dataRoot else { return }
        runFileOp {
            try withSecurityScope(url) {
                let fm = FileManager.default
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                let dest = root.appendingPathComponent("romfs.img")
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                try fm.copyItem(at: url, to: dest)
            }
            return "数据包已导入".loc
        }
    }

    private func importSave(from url: URL) {
        guard let root = dataRoot else { return }
        let destName = pendingSaveDestName ?? url.lastPathComponent
        pendingSaveDestName = nil
        runFileOp {
            try withSecurityScope(url) {
                let fm = FileManager.default
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
                let dest = root.appendingPathComponent(destName, isDirectory: true)
                if fm.fileExists(atPath: dest.path) {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyyMMdd-HHmmss"
                    let backupDir = root.appendingPathComponent("save-backups", isDirectory: true)
                        .appendingPathComponent(formatter.string(from: Date()), isDirectory: true)
                    try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
                    try fm.moveItem(at: dest, to: backupDir.appendingPathComponent(destName, isDirectory: true))
                }
                try fm.copyItem(at: url, to: dest)
            }
            return "存档已导入，旧存档已备份".loc
        }
    }

    private func importMod(from url: URL) {
        guard let root = dataRoot else { return }
        runFileOp {
            try withSecurityScope(url) {
                let fm = FileManager.default
                let modsDir = root.appendingPathComponent("mods", isDirectory: true)
                try fm.createDirectory(at: modsDir, withIntermediateDirectories: true)
                var name = url.lastPathComponent
                if name.hasPrefix(".off-") { name = String(name.dropFirst(5)) }
                let dest = modsDir.appendingPathComponent(name, isDirectory: true)
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                let offDest = modsDir.appendingPathComponent(".off-\(name)", isDirectory: true)
                if fm.fileExists(atPath: offDest.path) {
                    try fm.removeItem(at: offDest)
                }
                let pickedRomfs = url.appendingPathComponent("romfs", isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: pickedRomfs.path, isDirectory: &isDir), isDir.boolValue {
                    try fm.copyItem(at: url, to: dest)
                } else {
                    // Wrap bare contents into mods/<name>/romfs/
                    let romfsDest = dest.appendingPathComponent("romfs", isDirectory: true)
                    try fm.createDirectory(at: romfsDest, withIntermediateDirectories: true)
                    for item in try fm.contentsOfDirectory(atPath: url.path) {
                        try fm.copyItem(at: url.appendingPathComponent(item),
                                        to: romfsDest.appendingPathComponent(item))
                    }
                }
            }
            return "Mod 已导入".loc
        }
    }

    private func importCheat(from url: URL) {
        guard let root = dataRoot else { return }
        runFileOp {
            try withSecurityScope(url) {
                let fm = FileManager.default
                let cheatsDir = root.appendingPathComponent("cheats", isDirectory: true)
                try fm.createDirectory(at: cheatsDir, withIntermediateDirectories: true)
                let dest = cheatsDir.appendingPathComponent(url.lastPathComponent)
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                try fm.copyItem(at: url, to: dest)
                // Keep a pristine copy so per-entry toggles can rewrite.
                let orig = cheatsDir.appendingPathComponent(".orig-\(url.lastPathComponent)")
                if fm.fileExists(atPath: orig.path) {
                    try fm.removeItem(at: orig)
                }
                try fm.copyItem(at: dest, to: orig)
            }
            return "金手指已导入".loc
        }
    }

    private func setModEnabled(_ mod: (name: String, url: URL, enabled: Bool), enabled: Bool) {
        guard let root = dataRoot else { return }
        let modsDir = root.appendingPathComponent("mods", isDirectory: true)
        let dest = modsDir.appendingPathComponent(enabled ? mod.name : ".off-\(mod.name)", isDirectory: true)
        runFileOp {
            let fm = FileManager.default
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.moveItem(at: mod.url, to: dest)
            return enabled ? "Mod 已启用".loc : "Mod 已禁用".loc
        }
    }

    private func deleteItem(_ url: URL) {
        runFileOp {
            try FileManager.default.removeItem(at: url)
            return "已删除".loc
        }
    }
}

// MARK: - Cheat entries

struct LCCheatEntriesView: View {
    let fileURL: URL
    @State private var entries: [LCCheatEntry] = []
    @State private var disabled: Set<String> = []
    @State private var loadError = ""

    private var origURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent(".orig-\(fileURL.lastPathComponent)")
    }

    private var disabledURL: URL {
        fileURL.deletingLastPathComponent()
            .appendingPathComponent(".disabled-\(fileURL.deletingPathExtension().lastPathComponent).json")
    }

    var body: some View {
        List {
            if !loadError.isEmpty {
                Text(loadError).foregroundStyle(.red)
            } else if entries.isEmpty {
                Text("这个文件里没有可识别的金手指条目。".loc)
                    .foregroundStyle(.secondary)
            }
            ForEach(entries) { entry in
                Toggle(isOn: Binding(
                    get: { !disabled.contains(entry.name) },
                    set: { setEnabled(entry, enabled: $0) }
                )) {
                    Text(entry.name)
                }
            }
        }
        .navigationTitle(fileURL.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { load() }
    }

    private func load() {
        let fm = FileManager.default
        // First open of a pre-existing file: snapshot it as the original.
        if !fm.fileExists(atPath: origURL.path), fm.fileExists(atPath: fileURL.path) {
            try? fm.copyItem(at: fileURL, to: origURL)
        }
        do {
            let text = try String(contentsOf: origURL, encoding: .utf8)
            entries = LCCheatFile.parse(text)
        } catch {
            loadError = error.localizedDescription
        }
        if let data = try? Data(contentsOf: disabledURL),
           let list = try? JSONDecoder().decode([String].self, from: data) {
            disabled = Set(list)
        }
    }

    private func setEnabled(_ entry: LCCheatEntry, enabled: Bool) {
        if enabled {
            disabled.remove(entry.name)
        } else {
            disabled.insert(entry.name)
        }
        let rendered = LCCheatFile.render(entries: entries, disabled: disabled)
        try? rendered.write(to: fileURL, atomically: true, encoding: .utf8)
        if let data = try? JSONEncoder().encode(Array(disabled).sorted()) {
            try? data.write(to: disabledURL, options: .atomic)
        }
    }
}
