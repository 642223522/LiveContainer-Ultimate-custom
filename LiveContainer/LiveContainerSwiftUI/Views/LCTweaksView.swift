//
//  LCTweaksView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct LCTweakItem : Hashable {
    let fileUrl: URL
    let isFolder: Bool
    let isFramework: Bool
    let isTweak: Bool
    let isEnabled: Bool

    var displayName: String {
        let name = fileUrl.lastPathComponent
        return isEnabled ? name : String(name.dropLast(LCTweakItem.disabledSuffix.count))
    }

    static let disabledSuffix = ".disabled"
}

struct LCTweakFolderView : View {
    @State var baseUrl : URL
    @State var tweakItems : [LCTweakItem]
    private var isRoot : Bool
    @EnvironmentObject private var sharedModel: SharedModel
    
    @State private var errorShow = false
    @State private var errorInfo = ""
    
    // V27: native SwiftUI text-field alerts. The old InputHelper /
    // textFieldAlert path presents a UIAlertController from the root
    // view controller, which silently fails while this page is up as
    // a sheet (模块页 is showPatches sheet) — the new-folder button
    // looked dead/grey and the continuation never resumed. Native
    // .alert presents in this view's own context, sheet included.
    // One alert(item:) for error / new-folder / rename: chained
    // .alert modifiers on one view can swallow each other.
    enum ActiveAlert: Identifiable {
        case error, newFolder, rename
        var id: Self { self }
    }
    @State private var activeAlert: ActiveAlert?
    @State private var alertText = ""
    @State private var renameTarget: LCTweakItem?
    
    @State private var choosingTweak = false
    
    @State private var isTweakSigning = false
    
    init(baseUrl: URL, isRoot: Bool = false) {
        _baseUrl = State(initialValue: baseUrl)
        self.isRoot = isRoot
        var tmpTweakItems : [LCTweakItem] = []
        let fm = FileManager()
        do {
            // V27: fresh install may not have the folder yet; an
            // empty page beats an error alert, and create/import
            // then have somewhere to land.
            try? fm.createDirectory(at: baseUrl, withIntermediateDirectories: true)
            let files = try fm.contentsOfDirectory(atPath: baseUrl.path)
            for fileName in files {
                let fileUrl = baseUrl.appendingPathComponent(fileName)
                var isFolder : ObjCBool = false
                fm.fileExists(atPath: fileUrl.path, isDirectory: &isFolder)
                let isEnabled = !fileName.hasSuffix(LCTweakItem.disabledSuffix)
                let baseName = isEnabled ? fileName : String(fileName.dropLast(LCTweakItem.disabledSuffix.count))
                let isFramework = isFolder.boolValue && baseName.hasSuffix(".framework")
                let isTweak = !isFolder.boolValue && baseName.hasSuffix(".dylib")
                tmpTweakItems.append(LCTweakItem(fileUrl: fileUrl, isFolder: isFolder.boolValue, isFramework: isFramework, isTweak: isTweak, isEnabled: isEnabled))
            }
            _tweakItems = State(initialValue: tmpTweakItems)
        } catch {
            NSLog("[LC] failed to load tweaks \(error.localizedDescription)")
            _errorShow = State(initialValue: true)
            _activeAlert = State(initialValue: .error)
            _errorInfo = State(initialValue: error.localizedDescription)
            _tweakItems = State(initialValue: [])
        }
    }

    var body: some View {
        List {
    // V25: import row deleted; side toolbar + imports.
            Section {
                ForEach(tweakItems, id:\.self) { tweakItem in
                    HStack {
                        Group {
                            if tweakItem.isFolder && !tweakItem.isFramework {
                                // hidden link so the row navigates without the toggle triggering it
                                ZStack {
                                    NavigationLink {
                                        LCTweakFolderView(baseUrl: tweakItem.fileUrl, isRoot: false)
                                    } label: {
                                        EmptyView()
                                    }
                                    .opacity(0)
                                    HStack {
                                        Label(tweakItem.displayName, systemImage: "folder.fill")
                                        Spacer()
                                        Image(systemName: "chevron.forward")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundColor(.secondary)
                                    }
                                }
                            } else if tweakItem.isFramework {
                                Label(tweakItem.displayName, systemImage: "shippingbox.fill")
                                Spacer()
                            } else if tweakItem.isTweak {
                                Label(tweakItem.displayName, systemImage: "building.columns.fill")
                                Spacer()
                            } else {
                                Label(tweakItem.displayName, systemImage: "document.fill")
                                Spacer()
                            }
                        }
                        .opacity(tweakItem.isEnabled ? 1 : 0.4)
                        if tweakItem.displayName != "TweakLoader.dylib" {
                            Toggle("", isOn: Binding(
                                get: { tweakItem.isEnabled },
                                set: { setTweakEnabled(tweakItem: tweakItem, enabled: $0) }
                            ))
                            .labelsHidden()
                        }
                    }
                    .contextMenu {
                        Button {
                            alertText = tweakItem.displayName
                            renameTarget = tweakItem
                            activeAlert = .rename
                        } label: {
                            Label("lc.common.rename".loc, systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            deleteTweakItem(tweakItem: tweakItem)
                        } label: {
                            Label("lc.common.delete".loc, systemImage: "trash")
                        }
                    }

                }.onDelete { indexSet in
                    deleteTweakItem(indexSet: indexSet)
                }
            } footer: {
                if isRoot {
                    Text("lc.tweakView.globalFolderDesc".loc)
                        .foregroundStyle(.gray)
                        .font(.system(size: 12))
                } else {
                    Text("lc.tweakView.appFolderDesc".loc)
                        .foregroundStyle(.gray)
                        .font(.system(size: 12))
                }
            }
        }
        .navigationTitle(isRoot ? "lc.tabView.tweaks".loc : baseUrl.lastPathComponent)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !isTweakSigning {
                    Button {
                        Task { await signAllTweaks() }
                    } label: {
                        Label("sign".loc, systemImage: "signature")
                    }
                }

            }
            // V27: direct new-folder button next to + (the menu entry
            // below stays too) so creating a folder is one tap and
            // visibly enabled, root and inside folders alike.
            ToolbarItem(placement: .topBarTrailing) {
                if !isTweakSigning {
                    Button {
                        alertText = ""
                        activeAlert = .newFolder
                    } label: {
                        Label("lc.tweakView.newFolder".loc, systemImage: "folder.badge.plus")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if !isTweakSigning {
                    Menu {
                        Button {
                            if choosingTweak {
                                choosingTweak = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: {
                                    choosingTweak = true
                                })
                            } else {
                                choosingTweak = true
                            }
                        } label: {
                            Label("lc.tweakView.importTweak".loc, systemImage: "square.and.arrow.down")
                        }
                        
                        Button {
                            alertText = ""
                            activeAlert = .newFolder
                        } label: {
                            Label("lc.tweakView.newFolder".loc, systemImage: "folder.badge.plus")
                        }
                    } label: {
                        Label("add", systemImage: "plus")
                    }
                } else {
                    ProgressView().progressViewStyle(.circular)
                }

            }
        }
        .alert(activeAlertTitle, item: $activeAlert) { kind in
            switch kind {
            case .error:
                Button("lc.common.ok".loc) { errorShow = false }
            case .newFolder:
                TextField("文件夹名", text: $alertText)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                Button("lc.common.cancel".loc, role: .cancel) {}
                Button("lc.common.ok".loc) { createNewFolder(named: alertText) }
            case .rename:
                TextField("新名字", text: $alertText)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                Button("lc.common.cancel".loc, role: .cancel) { renameTarget = nil }
                Button("lc.common.ok".loc) {
                    if let target = renameTarget {
                        renameTweakItem(tweakItem: target, to: alertText)
                    }
                    renameTarget = nil
                }
            }
        } message: { kind in
            switch kind {
            case .error:
                Text(errorInfo)
            case .newFolder:
                Text(isRoot ? "在全局模块目录新建文件夹，建好后点进文件夹即可往里导入模块。"
                            : "在当前文件夹里新建子文件夹。")
            case .rename:
                Text(renameTarget?.displayName ?? "")
            }
        }
        .onChange(of: errorShow) { show in
            // Errors raised from inside the naming alert (e.g. name
            // taken) must wait for that alert to finish dismissing,
            // otherwise SwiftUI drops the second presentation.
            if show {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    if errorShow { activeAlert = .error }
                }
            }
        }
        .onAppear { reloadItems() }
        .betterFileImporter(isPresented: $choosingTweak, types: [.dylib, .lcFramework, .data], multiple: true, callback: { fileUrls in
            Task { await startInstallTweak(fileUrls) }
        }, onDismiss: {
            choosingTweak = false
        })
    }
    
    func setTweakEnabled(tweakItem: LCTweakItem, enabled: Bool) {
        if tweakItem.isEnabled == enabled {
            return
        }
        let displayName = tweakItem.displayName
        let newName = enabled ? displayName : displayName + LCTweakItem.disabledSuffix
        let newUrl = baseUrl.appendingPathComponent(newName)
        let fm = FileManager()
        do {
            try fm.moveItem(at: tweakItem.fileUrl, to: newUrl)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        guard let index = tweakItems.firstIndex(of: tweakItem) else {
            return
        }
        tweakItems[index] = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: enabled)
    }

    func deleteTweakItem(indexSet: IndexSet) {
        var indexToRemove : [Int] = []
        let fm = FileManager()
        do {
            for i in indexSet {
                let tweakItem = tweakItems[i]
                try fm.removeItem(at: tweakItem.fileUrl)
                indexToRemove.append(i)
            }
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        if isRoot {
            for iToRemove in indexToRemove {
                sharedModel.tweakFolderNames.removeAll(where: { s in
                    return s == tweakItems[iToRemove].displayName
                })
            }
        }

        tweakItems.remove(atOffsets: IndexSet(indexToRemove))
    }

    func deleteTweakItem(tweakItem: LCTweakItem) {
        var indexToRemove : Int?
        let fm = FileManager()
        do {

            try fm.removeItem(at: tweakItem.fileUrl)
            indexToRemove = tweakItems.firstIndex(where: { s in
                return s == tweakItem
            })
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }

        guard let indexToRemove = indexToRemove else {
            return
        }
        tweakItems.remove(at: indexToRemove)
        if isRoot {
            sharedModel.tweakFolderNames.removeAll(where: { s in
                return s == tweakItem.displayName
            })
        }
    }
    
    private var activeAlertTitle: String {
        switch activeAlert {
        case .error: return "lc.common.error".loc
        case .newFolder: return "lc.common.enterNewFolderName".loc
        case .rename: return "lc.common.enterNewName".loc
        case nil: return ""
        }
    }

    /// V27: re-read this folder from disk (folders first, then name).
    /// Called on appear and after create/import so the list always
    /// matches what is actually on disk, including imports done
    /// inside a subfolder.
    func reloadItems() {
        let fm = FileManager()
        guard let files = try? fm.contentsOfDirectory(atPath: baseUrl.path) else {
            return
        }
        tweakItems = files.map { fileName in
            let fileUrl = baseUrl.appendingPathComponent(fileName)
            var isFolder: ObjCBool = false
            fm.fileExists(atPath: fileUrl.path, isDirectory: &isFolder)
            let isEnabled = !fileName.hasSuffix(LCTweakItem.disabledSuffix)
            let baseName = isEnabled ? fileName : String(fileName.dropLast(LCTweakItem.disabledSuffix.count))
            return LCTweakItem(
                fileUrl: fileUrl,
                isFolder: isFolder.boolValue,
                isFramework: isFolder.boolValue && baseName.hasSuffix(".framework"),
                isTweak: !isFolder.boolValue && baseName.hasSuffix(".dylib"),
                isEnabled: isEnabled)
        }.sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder && !$1.isFolder }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    func renameTweakItem(tweakItem: LCTweakItem, to rawName: String) {
        let newName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != tweakItem.displayName else {
            return
        }
        guard !newName.contains("/"), !newName.contains(":") else {
            errorInfo = "名字里不能带 / 或 :"
            errorShow = true
            return
        }

        let indexToRename = tweakItems.firstIndex(where: { s in
            return s == tweakItem
        })
        guard let indexToRename = indexToRename else {
            return
        }
        let newFileName = tweakItem.isEnabled ? newName : newName + LCTweakItem.disabledSuffix
        let newUrl = self.baseUrl.appendingPathComponent(newFileName)

        let fm = FileManager()
        do {
            try fm.moveItem(at: tweakItem.fileUrl, to: newUrl)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        tweakItems.remove(at: indexToRename)
        let newTweakItem = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: tweakItem.isEnabled)
        tweakItems.insert(newTweakItem, at: indexToRename)

        if isRoot {
            let indexToRename2 = sharedModel.tweakFolderNames.firstIndex(of: tweakItem.displayName)
            guard let indexToRename2 = indexToRename2 else {
                return
            }
            sharedModel.tweakFolderNames.remove(at: indexToRename2)
            sharedModel.tweakFolderNames.insert(newName, at: indexToRename2)

        }
    }
    
    func signAllTweaks() async {
        guard LCSharedUtils.certificatePassword() != nil else {
            errorInfo = "还没有导入签名证书：先在设置里导入证书（免 JIT 模式），模块会在客人启动时自动签名。"
            errorShow = true
            return
        }
        do {
            defer {
                isTweakSigning = false
            }
            
            try await LCUtils.signTweaks(tweakFolderUrl: self.baseUrl, force: true) { p in
                isTweakSigning = true
            }

        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }
    
    /// V27: wired end to end — native naming alert (above) → validate
    /// → create on disk → reload list → root folders also register in
    /// sharedModel.tweakFolderNames (per-app tweak-folder picker).
    /// Works at root and inside any subfolder; importing into the new
    /// folder is the same + import once you tap into it (baseUrl is
    /// that folder). Old code opened renameFileInput (wrong helper,
    /// wrong title) through the sheet-broken textFieldAlert path.
    func createNewFolder(named rawName: String) {
        let newName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        guard newName != ".", newName != "..",
              !newName.contains("/"), !newName.contains(":") else {
            errorInfo = "文件夹名不能是 . / ..，也不能带 / 或 :"
            errorShow = true
            return
        }
        let fm = FileManager()
        let dest = baseUrl.appendingPathComponent(newName)
        if fm.fileExists(atPath: dest.path) {
            errorInfo = "已经有同名的了：\(newName)"
            errorShow = true
            return
        }
        do {
            // base itself may not exist yet on a fresh install
            try fm.createDirectory(at: baseUrl, withIntermediateDirectories: true)
            try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        reloadItems()
        if isRoot, !sharedModel.tweakFolderNames.contains(newName) {
            sharedModel.tweakFolderNames.append(newName)
        }
        LCV22LogWrite("模块文件夹已新建：\(newName)（\(isRoot ? "全局" : baseUrl.lastPathComponent)）", category: .core)
    }
    
    func startInstallTweak(_ urls: [URL]) async {
        do {
            let fm = FileManager()
            var skipped: [String] = []
            for fileUrl in urls {
                if !fileUrl.isFileURL {
                    throw "lc.tweakView.notFileError %@".localizeWithFormat(fileUrl.lastPathComponent)
                }
                // V24: picker allows .data so .dylib is not greyed
                // out; only real patches/modules get in.
                let name = fileUrl.lastPathComponent
                let lower = name.lowercased()
                guard lower.hasSuffix(".dylib") || lower.hasSuffix(".framework") else {
                    skipped.append(name)
                    continue
                }
                let toPath = self.baseUrl.appendingPathComponent(name)
                if fm.fileExists(atPath: toPath.path) {
                    try fm.removeItem(at: toPath)
                }
                try fm.moveItem(at: fileUrl, to: toPath)
                LCParseMachO((toPath.path as NSString).utf8String, false) { path, header, _, _, _ in
                    LCPatchAddRPath(path, header);
                }
                var isFolder: ObjCBool = false
                fm.fileExists(atPath: toPath.path, isDirectory: &isFolder)
                let isFramework = isFolder.boolValue && lower.hasSuffix(".framework")
                let isTweak = !isFolder.boolValue && lower.hasSuffix(".dylib")
                tweakItems.removeAll { $0.fileUrl == toPath }
                tweakItems.append(LCTweakItem(fileUrl: toPath, isFolder: isFolder.boolValue, isFramework: isFramework, isTweak: isTweak, isEnabled: true))
                LCV22LogWrite("补丁/模块已导入：\(name)", category: .core)
            }
            reloadItems()
            if !skipped.isEmpty {
                errorInfo = "只支持 .dylib / .framework，已跳过：\(skipped.joined(separator: ", "))"
                errorShow = true
            }
            // Sign now when a certificate is present; otherwise
            // LCAppModel.signApp signs tweaks before guest launch
            // (same signTweaks path) once a cert exists.
            if LCSharedUtils.certificatePassword() != nil {
                isTweakSigning = true
                defer { isTweakSigning = false }
                try await LCUtils.signTweaks(tweakFolderUrl: self.baseUrl, force: false) { _ in }
                LCV22LogWrite("补丁/模块导入后签名完成", category: .core)
            } else {
                LCV22LogWrite("补丁/模块已导入，无证书暂未签名（客人启动时签）", category: .core)
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }
}

struct LCTweaksView: View {
    var body: some View {
        NavigationView {
            LCTweakFolderView(baseUrl: LCPath.tweakPath, isRoot: true)
        }
        .navigationViewStyle(StackNavigationViewStyle())

    }
}
