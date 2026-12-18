//
//  LCContainerHome.swift
//  LiveContainerSwiftUI
//
//  Custom v10: Gnoix-style container home pieces — categories, icon grid
//  cell, list card, sandbox settings hub. Native SwiftUI + system
//  controls only, no theme engine or resident assets.
//

import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Categories

final class LCCategoryManager: ObservableObject {
    static let shared = LCCategoryManager()

    static let presetCategories = ["社交", "游戏", "工具", "影音", "常用"]

    /// Custom v11: ALL categories (presets included) are deletable and
    /// renameable. The full ordered list persists under LCCategories;
    /// first run seeds presets + any v10 custom categories, assignments
    /// carry over untouched.
    @Published var categories: [String] {
        didSet {
            LCUtils.appGroupUserDefault.set(categories, forKey: "LCCategories")
        }
    }
    /// uniqueId (bundleId:relativeBundlePath) -> category name
    @Published var assignments: [String: String] {
        didSet {
            LCUtils.appGroupUserDefault.set(assignments, forKey: "LCAppCategories")
        }
    }

    private init() {
        if let stored = LCUtils.appGroupUserDefault.array(forKey: "LCCategories") as? [String] {
            categories = stored
        } else {
            let legacyCustom = LCUtils.appGroupUserDefault.array(forKey: "LCCustomCategories") as? [String] ?? []
            categories = Self.presetCategories + legacyCustom.filter { !Self.presetCategories.contains($0) }
        }
        assignments = LCUtils.appGroupUserDefault.dictionary(forKey: "LCAppCategories") as? [String: String] ?? [:]
    }

    var allCategories: [String] { categories }

    static func uniqueId(for app: LCAppModel) -> String? {
        guard let bundleId = app.appInfo.bundleIdentifier(),
              let relativePath = app.appInfo.relativeBundlePath else {
            return nil
        }
        return "\(bundleId):\(relativePath)"
    }

    func category(for app: LCAppModel) -> String? {
        guard let id = Self.uniqueId(for: app) else { return nil }
        return assignments[id]
    }

    func setCategory(_ category: String?, for app: LCAppModel) {
        guard let id = Self.uniqueId(for: app) else { return }
        if let category {
            assignments[id] = category
        } else {
            assignments.removeValue(forKey: id)
        }
    }

    func addCategory(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !categories.contains(trimmed) else { return }
        categories.append(trimmed)
    }

    /// Deleting a category never deletes apps; they fall back to
    /// uncategorized （全部）.
    func removeCategory(_ name: String) {
        categories.removeAll { $0 == name }
        assignments = assignments.filter { $0.value != name }
    }

    func renameCategory(_ oldName: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != oldName, !categories.contains(trimmed),
              let index = categories.firstIndex(of: oldName) else { return }
        categories[index] = trimmed
        assignments = assignments.mapValues { $0 == oldName ? trimmed : $0 }
    }
}

// MARK: - App size cache (for list cards)

final class LCAppSizeCache: ObservableObject {
    static let shared = LCAppSizeCache()
    @Published private(set) var sizes: [String: Int64] = [:]
    private var inFlight: Set<String> = []

    func sizeText(for app: LCAppModel) -> String {
        guard let id = LCCategoryManager.uniqueId(for: app) else { return "" }
        if let size = sizes[id] {
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        requestSize(for: app, id: id)
        return "…"
    }

    private func requestSize(for app: LCAppModel, id: String) {
        guard !inFlight.contains(id), let bundlePath = app.appInfo.bundlePath() else { return }
        inFlight.insert(id)
        DispatchQueue.global(qos: .utility).async {
            let size = Self.directorySize(at: URL(fileURLWithPath: bundlePath))
            DispatchQueue.main.async {
                self.inFlight.remove(id)
                self.sizes[id] = size
            }
        }
    }

    private static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }
}

// MARK: - Grid cell / list card


// Custom v28: small JIT badge on the icon for apps with
// 带 JIT 启动 (isJITNeeded) enabled in app settings.
struct LCJITIconBadge: View {
    var body: some View {
        Text("JIT")
            .font(.system(size: 8, weight: .heavy))
            .foregroundColor(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color(uiColor: UIColor(named: "JITBadgeColor") ?? .systemPurple)))
            .overlay(Capsule().stroke(Color(uiColor: UIColor.systemBackground), lineWidth: 1))
    }
}

struct LCAppGridCell: View {
    @ObservedObject var model: LCAppModel
    @ObservedObject private var wallpaper = LCWallpaperManager.shared
    @ObservedObject private var runningRegistry = LCRunningGuestRegistry.shared
    // Custom v12: alive in either multitask mode, not just launching.
    private var isRunning: Bool {
        model.isAppRunning || runningRegistry.isRunning(dataUUIDs: model.uiContainers.map(\.folderName))
    }
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false

    var body: some View {
        VStack(spacing: 6) {
            // Custom v11: running indicator (green dot + glow border,
            // Gnoix-style); model.isAppRunning is @Published, updates live.
            ZStack(alignment: .topTrailing) {
                if let icon = model.appInfo.iconIsDarkIcon(darkModeIcon) {
                    Image(uiImage: icon)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 62, height: 62)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                } else {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color(uiColor: UIColor.secondarySystemBackground))
                        .frame(width: 62, height: 62)
                        .overlay(
                            Image(systemName: "app")
                                .foregroundStyle(.secondary)
                        )
                }
                if isRunning {
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.green, lineWidth: 2)
                        .frame(width: 62, height: 62)
                        .shadow(color: Color.green.opacity(0.7), radius: 5)
                    Circle()
                        .fill(Color.green)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(uiColor: UIColor.systemBackground), lineWidth: 2))
                        .offset(x: 4, y: -4)
                }
                if model.uiIsJITNeeded && !model.uiIs32bit {
                    LCJITIconBadge()
                        .frame(width: 62, height: 62, alignment: .bottomTrailing)
                        .offset(x: 5, y: 5)
                }
            }
            HStack(spacing: 3) {
                if isRunning {
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                }
                Text(model.displayName)
                    .font(.system(size: 12))
                    .foregroundStyle(wallpaper.hasWallpaper ? Color.white : Color.primary)
                    .shadow(color: wallpaper.hasWallpaper ? Color.black.opacity(0.6) : Color.clear, radius: 2)
            }
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(height: 30, alignment: .top)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

struct LCAppListCard: View {
    @ObservedObject var model: LCAppModel
    @ObservedObject private var runningRegistry = LCRunningGuestRegistry.shared
    private var isRunning: Bool {
        model.isAppRunning || runningRegistry.isRunning(dataUUIDs: model.uiContainers.map(\.folderName))
    }
    @ObservedObject private var sizeCache = LCAppSizeCache.shared
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false
    let onLaunch: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .topTrailing) {
                if let icon = model.appInfo.iconIsDarkIcon(darkModeIcon) {
                    Image(uiImage: icon)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(uiColor: UIColor.secondarySystemBackground))
                        .frame(width: 54, height: 54)
                }
                if isRunning {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.green, lineWidth: 2)
                        .frame(width: 54, height: 54)
                        .shadow(color: Color.green.opacity(0.7), radius: 5)
                    Circle()
                        .fill(Color.green)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(uiColor: UIColor.systemBackground), lineWidth: 2))
                        .offset(x: 4, y: -4)
                }
                if model.uiIsJITNeeded && !model.uiIs32bit {
                    LCJITIconBadge()
                        .frame(width: 54, height: 54, alignment: .bottomTrailing)
                        .offset(x: 5, y: 5)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if isRunning {
                        Circle().fill(Color.green).frame(width: 7, height: 7)
                    }
                    Text(model.displayName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    if isRunning {
                        Text("运行中".loc)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.green)
                    }
                }
                Text("\(model.version) · \(model.bundleIdentifier)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(sizeCache.sizeText(for: model))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(action: onLaunch) {
                Text("启动".loc)
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 18)
                .fill(Color(uiColor: UIColor.secondarySystemBackground))
        )
        .contentShape(Rectangle())
    }
}


// MARK: - Container wallpaper (Custom V2)

/// 容器页壁纸： image persisted in Documents, downscaled on
/// import. Shared singleton so settings and the container page
/// stay in sync live.
final class LCWallpaperManager: ObservableObject {
    static let shared = LCWallpaperManager()
    @Published private(set) var image: UIImage?

    private var fileURL: URL {
        LCPath.docPath.appendingPathComponent("ContainerWallpaper.jpg")
    }

    private init() {
        image = UIImage(contentsOfFile: fileURL.path)
    }

    var hasWallpaper: Bool { image != nil }

    func setWallpaper(from picked: UIImage) {
        let maxDimension: CGFloat = 2048
        let size = picked.size
        let scale = min(1, maxDimension / max(size.width, size.height))
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: target)
        let resized = renderer.image { _ in
            picked.draw(in: CGRect(origin: .zero, size: target))
        }
        guard let data = resized.jpegData(compressionQuality: 0.85) else { return }
        try? data.write(to: fileURL, options: .atomic)
        image = resized
    }

    func setWallpaper(fromFile url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let picked = UIImage(data: data) else { return }
        setWallpaper(from: picked)
    }

    func clearWallpaper() {
        try? FileManager.default.removeItem(at: fileURL)
        image = nil
    }
}

/// Full-bleed wallpaper behind the container grid/list, with a
/// slight dim so icon labels stay readable.
struct LCContainerWallpaperBackground: View {
    @ObservedObject private var manager = LCWallpaperManager.shared

    var body: some View {
        if let image = manager.image {
            GeometryReader { geometry in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                    .overlay(Color.black.opacity(0.18))
            }
            .ignoresSafeArea()
        }
    }
}

// MARK: - Category chip

struct LCCategoryChip: View {
    let title: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(
                    Capsule().fill(selected
                        ? Color(uiColor: UIColor.label)
                        : Color(uiColor: UIColor.secondarySystemBackground))
                )
                .foregroundColor(selected
                    ? Color(uiColor: UIColor.systemBackground)
                    : Color(uiColor: UIColor.label))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Category management sheet

struct LCCategoryManageView: View {
    @ObservedObject private var manager = LCCategoryManager.shared
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss
    @State private var newCategoryName = ""
    @State private var renameTarget: String? = nil
    @State private var renameText = ""

    var body: some View {
        NavigationView {
            List {
                Section {
                    ForEach(manager.allCategories, id: \.self) { category in
                        HStack {
                            Text(category)
                            Spacer()
                            Button {
                                renameTarget = category
                                renameText = category
                            } label: {
                                Image(systemName: "pencil")
                            }
                            .buttonStyle(.plain)
                            Button(role: .destructive) {
                                manager.removeCategory(category)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    HStack {
                        TextField("新分类名称".loc, text: $newCategoryName)
                        Button("添加".loc) {
                            manager.addCategory(newCategoryName)
                            newCategoryName = ""
                        }
                        .disabled(newCategoryName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                } header: {
                    Text("沙盒分类".loc)
                }

                Section {
                    ForEach(sharedModel.apps, id: \.self) { app in
                        HStack {
                            Text(app.displayName)
                                .lineLimit(1)
                            Spacer()
                            Menu {
                                Button("未分类".loc) {
                                    manager.setCategory(nil, for: app)
                                }
                                ForEach(manager.allCategories, id: \.self) { category in
                                    Button {
                                        manager.setCategory(category, for: app)
                                    } label: {
                                        if manager.category(for: app) == category {
                                            Label(category, systemImage: "checkmark")
                                        } else {
                                            Text(category)
                                        }
                                    }
                                }
                            } label: {
                                Text(manager.category(for: app) ?? "未分类".loc)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("应用归类".loc)
                }
            }
            .alert("重命名分类".loc, isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("新分类名称".loc, text: $renameText)
                Button("lc.common.cancel".loc, role: .cancel) { renameTarget = nil }
                Button("保存".loc) {
                    if let target = renameTarget {
                        manager.renameCategory(target, to: renameText)
                    }
                    renameTarget = nil
                }
            }
            .navigationTitle("分类管理".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) { dismiss() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

// MARK: - Container settings hub （容器设置， Custom V2 renamed from 沙盒设置）

struct LCSandboxSettingsView: View {
    @ObservedObject private var wallpaper = LCWallpaperManager.shared
    @State private var choosingWallpaperPhoto = false
    @State private var choosingWallpaperFile = false

    var body: some View {
        Form {
            Section {
                if let image = wallpaper.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 140)
                        .frame(maxWidth: .infinity)
                        .clipped()
                        .cornerRadius(12)
                        .listRowInsets(EdgeInsets())
                }
                Button {
                    choosingWallpaperPhoto = true
                } label: {
                    Label("选择壁纸".loc, systemImage: "photo.on.rectangle")
                }
                Button {
                    choosingWallpaperFile = true
                } label: {
                    Label("从文件选择壁纸".loc, systemImage: "folder")
                }
                if wallpaper.hasWallpaper {
                    Button(role: .destructive) {
                        wallpaper.clearWallpaper()
                    } label: {
                        Label("恢复默认背景".loc, systemImage: "arrow.counterclockwise")
                    }
                }
            } header: {
                Text("容器壁纸".loc)
            } footer: {
                Text("壁纸显示在容器页背景，图标浮在上面，跟手机桌面一样。".loc)
            }

            Section {
                NavigationLink {
                    LCLazyNavigationDestination {
                        LCBackgroundDisplaySettingsView()
                    }
                } label: {
                    Label("后台与显示".loc, systemImage: "bolt.heart")
                }
                if #available(iOS 16.1, *) {
                    NavigationLink {
                        LCLazyNavigationDestination {
                            LCMultitaskSettingView()
                        }
                    } label: {
                        Label("多任务与小窗".loc, systemImage: "macwindow")
                    }
                }
                NavigationLink {
                    LCLazyNavigationDestination {
                        LCGameSettingsView()
                    }
                } label: {
                    Label("游戏设置".loc, systemImage: "gamecontroller")
                }
            } header: {
                Text("容器设置".loc)
            }
        }
        .navigationTitle("容器设置".loc)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $choosingWallpaperPhoto) {
            LCWallpaperPhotoPicker { picked in
                wallpaper.setWallpaper(from: picked)
            }
        }
        .betterFileImporter(isPresented: $choosingWallpaperFile, types: [.image], multiple: false, callback: { urls in
            if let url = urls.first {
                wallpaper.setWallpaper(fromFile: url)
            }
        }, onDismiss: {
            choosingWallpaperFile = false
        })
    }
}


/// PHPicker wrapper (iOS 14+, no PhotosPicker availability
/// dance against the iOS 15 deployment target).
struct LCWallpaperPhotoPicker: UIViewControllerRepresentable {
    let onPick: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, dismiss: { dismiss() })
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (UIImage) -> Void
        let dismiss: () -> Void

        init(onPick: @escaping (UIImage) -> Void, dismiss: @escaping () -> Void) {
            self.onPick = onPick
            self.dismiss = dismiss
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            dismiss()
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else { return }
            provider.loadObject(ofClass: UIImage.self) { object, _ in
                guard let image = object as? UIImage else { return }
                DispatchQueue.main.async { self.onPick(image) }
            }
        }
    }
}
