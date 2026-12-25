//
//  LCV22UI.swift
//  缝合怪 V22 (LC 3.8.16 base) — container UI, Gnoix-style look.
//
//  Self-contained: wallpaper store + background + settings, container
//  header (title/count/search/scope chips), language picker + bundle
//  helper. iOS 15 baseline; PhotosPicker is used on iOS 16+ with a
//  PHPicker fallback below that. No private APIs, no upstream types.
//

import Combine
import PhotosUI
import SwiftUI
import UIKit

// MARK: - Wallpaper store

/// Shared wallpaper state. Use `.shared` everywhere (background and
/// settings must observe the same instance or they will diverge).
/// Small values live in UserDefaults; the custom photo is one JPEG in
/// Application Support.
final class LCV22Wallpaper: ObservableObject {
    static let shared = LCV22Wallpaper()

    enum Preset: String, CaseIterable, Identifiable {
        case none, midnight, ocean, forest, sunset, graphite, customPhoto

        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: return "无（系统背景）"
            case .midnight: return "午夜"
            case .ocean: return "海洋"
            case .forest: return "森林"
            case .sunset: return "落日"
            case .graphite: return "石墨"
            case .customPhoto: return "自定义照片"
            }
        }

        /// Gradient stops for built-in presets; `.none` / `.customPhoto`
        /// render through other paths and return an empty list.
        var gradientColors: [Color] {
            switch self {
            case .none, .customPhoto: return []
            case .midnight:
                return [Color(red: 0.05, green: 0.07, blue: 0.20),
                        Color(red: 0.16, green: 0.10, blue: 0.35)]
            case .ocean:
                return [Color(red: 0.02, green: 0.25, blue: 0.45),
                        Color(red: 0.05, green: 0.55, blue: 0.65)]
            case .forest:
                return [Color(red: 0.04, green: 0.22, blue: 0.14),
                        Color(red: 0.12, green: 0.42, blue: 0.25)]
            case .sunset:
                return [Color(red: 0.45, green: 0.12, blue: 0.30),
                        Color(red: 0.90, green: 0.45, blue: 0.20)]
            case .graphite:
                return [Color(red: 0.10, green: 0.10, blue: 0.12),
                        Color(red: 0.28, green: 0.28, blue: 0.32)]
            }
        }
    }

    private enum Keys {
        static let preset = "LCV22WallpaperPreset"
        static let dim = "LCV22WallpaperDim"
    }

    private let defaults: UserDefaults

    @Published var preset: Preset {
        didSet { defaults.set(preset.rawValue, forKey: Keys.preset) }
    }

    /// 0 = wallpaper fully visible; clamped to 0...0.8 for legibility.
    @Published var dim: Double {
        didSet {
            let clamped = min(max(dim, 0), 0.8)
            if clamped != dim {
                dim = clamped
                return
            }
            defaults.set(dim, forKey: Keys.dim)
        }
    }

    @Published private(set) var customImage: UIImage?
    @Published private(set) var errorMessage: String?

    var hasWallpaper: Bool {
        switch preset {
        case .none: return false
        case .customPhoto: return customImage != nil
        default: return true
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.preset = defaults.string(forKey: Keys.preset)
            .flatMap(Preset.init(rawValue:)) ?? .none
        let storedDim = defaults.object(forKey: Keys.dim) as? Double
        self.dim = min(max(storedDim ?? 0.25, 0), 0.8)
        self.customImage = Self.loadCustomImage()
        // Selected photo gone (data cleared etc.) → system background,
        // not a blank screen. didSet does not fire during init.
        if preset == .customPhoto && customImage == nil {
            preset = .none
            defaults.set(Preset.none.rawValue, forKey: Keys.preset)
        }
    }

    // MARK: Custom photo file

    /// `Application Support/LCV22/wallpaper.jpg`
    static var customImageFileURL: URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("LCV22", isDirectory: true)
            .appendingPathComponent("wallpaper.jpg")
    }

    private static func loadCustomImage() -> UIImage? {
        guard let url = customImageFileURL,
              let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    /// Save a picked photo (re-encoded JPEG, longest side ≤ 2048) and
    /// select it as the wallpaper.
    func setCustomPhoto(_ image: UIImage) {
        let prepared = Self.downscaled(image, maxDimension: 2048)
        guard let data = prepared.jpegData(compressionQuality: 0.85),
              let url = Self.customImageFileURL else {
            errorMessage = "壁纸保存失败：无法编码图片。"
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
            customImage = prepared
            preset = .customPhoto
            errorMessage = nil
        } catch {
            errorMessage = "壁纸保存失败：\(error.localizedDescription)"
        }
    }

    func removeCustomPhoto() {
        if let url = Self.customImageFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        customImage = nil
        if preset == .customPhoto { preset = .none }
        errorMessage = nil
    }

    private static func downscaled(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let target = CGSize(width: size.width * scale, height: size.height * scale)
        return UIGraphicsImageRenderer(size: target).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

// MARK: - Wallpaper background

/// Full-bleed back layer for the container list. Renders the plain
/// system background when no wallpaper is selected, so it can always
/// be installed via `.background(LCV22WallpaperBackground())`.
struct LCV22WallpaperBackground: View {
    @ObservedObject var wallpaper: LCV22Wallpaper
    /// Full-screen use ignores the safe area; embedded previews must not.
    var expandsToSafeAreaEdges: Bool

    init(wallpaper: LCV22Wallpaper = .shared,
         expandsToSafeAreaEdges: Bool = true) {
        self._wallpaper = ObservedObject(wrappedValue: wallpaper)
        self.expandsToSafeAreaEdges = expandsToSafeAreaEdges
    }

    var body: some View {
        Group {
            if expandsToSafeAreaEdges {
                sized.ignoresSafeArea()
            } else {
                sized
            }
        }
        .accessibilityHidden(true)
    }

    private var sized: some View {
        GeometryReader { geo in
            ZStack {
                Color(UIColor.systemBackground)
                switch wallpaper.preset {
                case .none:
                    EmptyView()
                case .customPhoto:
                    if let image = wallpaper.customImage {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                    }
                default:
                    LinearGradient(colors: wallpaper.preset.gradientColors,
                                   startPoint: .topLeading,
                                   endPoint: .bottomTrailing)
                }
                if wallpaper.hasWallpaper {
                    Color.black.opacity(wallpaper.dim)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
    }
}

// MARK: - Wallpaper settings

/// Push from LC设置 (or present in a NavigationView as a sheet).
struct LCV22WallpaperSettingsView: View {
    @ObservedObject var wallpaper: LCV22Wallpaper
    @State private var isPickingPhoto = false

    init(wallpaper: LCV22Wallpaper = .shared) {
        self._wallpaper = ObservedObject(wrappedValue: wallpaper)
    }

    var body: some View {
        List {
            previewSection
            presetSection
            customPhotoSection
            if wallpaper.hasWallpaper { dimSection }
            if let error = wallpaper.errorMessage {
                Section {
                    Text(error).font(.footnote).foregroundColor(.red)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("容器壁纸")
        .navigationBarTitleDisplayMode(.inline)
        // iOS 15 fallback picker; iOS 16+ uses PhotosPicker inline below.
        .sheet(isPresented: $isPickingPhoto) {
            LCV22PHPicker { image in
                if let image { wallpaper.setCustomPhoto(image) }
            }
            .ignoresSafeArea()
        }
    }

    private var previewSection: some View {
        Section {
            ZStack {
                LCV22WallpaperBackground(wallpaper: wallpaper,
                                         expandsToSafeAreaEdges: false)
                VStack(spacing: 6) {
                    Image(systemName: "square.grid.2x2").font(.title2)
                    Text("容器预览").font(.subheadline.weight(.semibold))
                }
                .foregroundColor(wallpaper.hasWallpaper ? .white : .secondary)
            }
            .frame(height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
        }
    }

    private var presetSection: some View {
        Section(header: Text("预设")) {
            ForEach(LCV22Wallpaper.Preset.allCases.filter { $0 != .customPhoto }) { preset in
                Button {
                    wallpaper.preset = preset
                } label: {
                    LCV22WallpaperRow(title: preset.title,
                                      isSelected: wallpaper.preset == preset) {
                        presetSwatch(for: preset)
                    }
                }
                .accessibilityAddTraits(wallpaper.preset == preset ? [.isSelected] : [])
            }
        }
    }

    private var customPhotoSection: some View {
        Section(header: Text("自定义")) {
            if #available(iOS 16, *) {
                LCV22PhotosPickerButton(onPick: { wallpaper.setCustomPhoto($0) }) {
                    customPhotoRow
                }
            } else {
                Button {
                    isPickingPhoto = true
                } label: {
                    customPhotoRow
                }
            }
            if wallpaper.customImage != nil {
                Button(role: .destructive) {
                    wallpaper.removeCustomPhoto()
                } label: {
                    Text("移除自定义照片")
                }
            }
        }
    }

    private var customPhotoRow: some View {
        LCV22WallpaperRow(
            title: wallpaper.customImage == nil ? "从相册选取照片" : "更换照片",
            isSelected: wallpaper.preset == .customPhoto) {
                customSwatch
            }
    }

    private var dimSection: some View {
        Section(header: Text("压暗"),
                footer: Text("压暗壁纸可以让应用名称更清楚。")) {
            HStack(spacing: 12) {
                Image(systemName: "sun.min").foregroundColor(.secondary)
                Slider(value: $wallpaper.dim, in: 0...0.8)
                    .accessibilityLabel("壁纸压暗程度")
                Image(systemName: "sun.max").foregroundColor(.secondary)
            }
        }
    }

    // MARK: Swatches

    @ViewBuilder
    private func presetSwatch(for preset: LCV22Wallpaper.Preset) -> some View {
        if preset == .none {
            swatch(Color(UIColor.secondarySystemBackground),
                   systemImage: "slash.circle")
        } else {
            swatch(LinearGradient(colors: preset.gradientColors,
                                  startPoint: .topLeading,
                                  endPoint: .bottomTrailing))
        }
    }

    @ViewBuilder
    private var customSwatch: some View {
        if let image = wallpaper.customImage {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 44, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        } else {
            swatch(Color(UIColor.secondarySystemBackground), systemImage: "photo")
        }
    }

    private func swatch<S: ShapeStyle>(_ style: S,
                                       systemImage: String? = nil) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(style)
            .frame(width: 44, height: 32)
            .overlay {
                if let systemImage {
                    Image(systemName: systemImage).foregroundColor(.secondary)
                }
            }
    }
}

private struct LCV22WallpaperRow<Swatch: View>: View {
    let title: String
    let isSelected: Bool
    @ViewBuilder let swatch: () -> Swatch

    var body: some View {
        HStack(spacing: 12) {
            swatch()
            Text(title).foregroundColor(.primary)
            Spacer()
            if isSelected {
                Image(systemName: "checkmark").foregroundColor(.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Photo pickers

/// iOS 16+ SwiftUI PhotosPicker, isolated in an availability-gated
/// type so no iOS 16 symbol leaks into iOS 15 code paths.
@available(iOS 16, *)
private struct LCV22PhotosPickerButton<Label: View>: View {
    let onPick: (UIImage) -> Void
    @ViewBuilder let label: () -> Label
    @State private var item: PhotosPickerItem?

    init(onPick: @escaping (UIImage) -> Void,
         @ViewBuilder label: @escaping () -> Label) {
        self.onPick = onPick
        self.label = label
    }

    var body: some View {
        PhotosPicker(selection: $item, matching: .images) {
            label()
        }
        .onChange(of: item) { newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let image = UIImage(data: data) {
                    await MainActor.run { onPick(image) }
                }
            }
        }
    }
}

/// iOS 15 fallback: PHPicker (iOS 14+), no photo-library permission needed.
private struct LCV22PHPicker: UIViewControllerRepresentable {
    let onPick: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController,
                                context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPick: (UIImage?) -> Void
        init(onPick: @escaping (UIImage?) -> Void) { self.onPick = onPick }

        func picker(_ picker: PHPickerViewController,
                    didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else {
                onPick(nil)
                return
            }
            provider.loadObject(ofClass: UIImage.self) { [onPick] object, _ in
                DispatchQueue.main.async { onPick(object as? UIImage) }
            }
        }
    }
}

// MARK: - Container header

/// Scope chips shown under the container search field.
enum LCV22ContainerScope: String, CaseIterable, Identifiable {
    case all, shared, local

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return LCV23T("全部", "全部", "All")
        case .shared: return LCV23T("共享", "共享", "Shared")
        case .local: return LCV23T("本地", "本地", "Local")
        }
    }
}

/// Gnoix-style header: 容器 title + app count, search field, and
/// 全部 / 共享 / 本地 chips. Content-area UI only; navigation-bar
/// actions stay system ToolbarItems at the call site.
struct LCV22ContainerHeaderView: View {
    let totalCount: Int
    let sharedCount: Int
    let localCount: Int
    @Binding var query: String
    @Binding var scope: LCV22ContainerScope
    /// True when a wallpaper sits behind the header; switches text and
    /// field fills to light-on-dark variants for legibility.
    var onWallpaper: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(LCV23T("容器", "容器", "Container"))
                    .font(.largeTitle.bold())
                    .foregroundColor(onWallpaper ? .white : .primary)
                    .lineLimit(1)
                Text(LCV23T("共 \(totalCount) 个应用", "共 \(totalCount) 個應用程式", "\(totalCount) apps"))
                    .font(.subheadline)
                    .foregroundColor(onWallpaper ? Color.white.opacity(0.85) : .secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)

            searchField

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(LCV22ContainerScope.allCases) { item in
                        chip(for: item)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(onWallpaper ? Color.white.opacity(0.85) : .secondary)
                .accessibilityHidden(true)
            TextField(LCV23T("搜索应用", "搜尋應用程式", "Search apps"), text: $query)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .submitLabel(.search)
                .foregroundColor(onWallpaper ? .white : .primary)
                .accessibilityLabel("搜索应用")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(onWallpaper ? Color.white.opacity(0.85) : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(onWallpaper ? Color.white.opacity(0.18)
                                  : Color(UIColor.secondarySystemBackground)))
    }

    private func count(for scope: LCV22ContainerScope) -> Int {
        switch scope {
        case .all: return totalCount
        case .shared: return sharedCount
        case .local: return localCount
        }
    }

    private func chip(for item: LCV22ContainerScope) -> some View {
        let isSelected = scope == item
        return Button {
            scope = item
        } label: {
            HStack(spacing: 5) {
                Text(item.title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                Text("\(count(for: item))").font(.caption).opacity(0.75)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 7)
            .foregroundColor(isSelected || onWallpaper ? .white : .primary)
            .background(
                Capsule(style: .continuous)
                    .fill(isSelected ? Color.accentColor
                                     : onWallpaper ? Color.white.opacity(0.18)
                                                   : Color(UIColor.secondarySystemBackground)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(item.title)，\(count(for: item)) 个应用")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

// MARK: - Language

/// In-app language override. Raw values double as `.lproj` names
/// (`zh_CN` / `zh_TW` / `en`); `.system` means no override.
enum LCV22Language: String, CaseIterable, Identifiable {
    case system
    case zhCN = "zh_CN"
    case zhTW = "zh_TW"
    case en

    static let defaultsKey = "LCV22Language"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .zhCN: return "简体中文"
        case .zhTW: return "繁體中文"
        case .en: return "English"
        }
    }

    static var current: LCV22Language {
        get {
            UserDefaults.standard.string(forKey: defaultsKey)
                .flatMap(LCV22Language.init(rawValue:)) ?? .system
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            // V23 truly global: AppleLanguages drives system/SwiftUI
            // localized strings on next launch; .loc/LCV23T apply now.
            switch newValue {
            case .system:
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            case .zhCN:
                UserDefaults.standard.set(["zh-Hans", "zh_CN", "en"], forKey: "AppleLanguages")
            case .zhTW:
                UserDefaults.standard.set(["zh-Hant", "zh_TW", "en"], forKey: "AppleLanguages")
            case .en:
                UserDefaults.standard.set(["en"], forKey: "AppleLanguages")
            }
        }
    }

    /// Compiled Localizable.strings live in zh-Hans/zh-Hant.lproj,
    /// not zh_CN/zh_TW (those only carry InfoPlist.strings) — the
    /// V22 picker therefore silently fell back to the system.
    var lprojCandidates: [String] {
        switch self {
        case .system: return []
        case .zhCN: return ["zh-Hans", "zh_CN"]
        case .zhTW: return ["zh-Hant", "zh_TW", "zh_HK"]
        case .en: return ["en"]
        }
    }

    /// Effective UI language incl. follow-system resolution.
    var effective: LCV22Language {
        guard self == .system else { return self }
        let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
        if preferred.hasPrefix("zh") {
            return (preferred.contains("hant") || preferred.contains("-tw")
                    || preferred.contains("-hk") || preferred.contains("-mo")) ? .zhTW : .zhCN
        }
        return .en
    }

    /// Bundle for the forced language's `.lproj`, or nil when following
    /// the system (callers then fall back to `NSLocalizedString`) or
    /// when the `.lproj` is missing from the app bundle.
    static func currentBundle() -> Bundle? {
        let language = current
        guard language != .system else { return nil }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = bundleCache[language.rawValue] { return cached }
        guard let path = language.lprojCandidates.lazy.compactMap({
                  Bundle.main.path(forResource: $0, ofType: "lproj")
              }).first,
              let bundle = Bundle(path: path) else { return nil }
        bundleCache[language.rawValue] = bundle
        return bundle
    }

    private static var bundleCache: [String: Bundle] = [:]
    private static let cacheLock = NSLock()
}

/// V23 hardcoded-string localization for our own UI (strings that
/// are not in Localizable.xcstrings): 简 / 繁 / EN, follow-system
/// resolved. Stock LC strings go through String.loc + AppleLanguages.
func LCV23T(_ zhHans: String, _ zhHant: String, _ en: String) -> String {
    switch LCV22Language.current.effective {
    case .zhCN: return zhHans
    case .zhTW: return zhHant
    case .en, .system: return en
    }
}

/// Language picker; push from LC设置. Selection persists immediately
/// under `LCV22Language`; already-rendered system-localized text may
/// need an app restart to fully switch.
struct LCV22LanguageView: View {
    @State private var selection = LCV22Language.current

    init() {}

    var body: some View {
        List {
            Section(footer: Text(LCV23T("已选语言立即应用到容器/设置/源/JIT；系统控件文案重启应用后完全生效。", "已選語言立即套用到容器/設定/來源/JIT；系統控制項文案重新啟動應用程式後完全生效。", "Applies immediately to container/settings/sources/JIT; system-control text fully applies after relaunch."))) {
                ForEach(LCV22Language.allCases) { language in
                    Button {
                        selection = language
                        LCV22Language.current = language
                    } label: {
                        HStack {
                            Text(language.title).foregroundColor(.primary)
                            Spacer()
                            if selection == language {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selection == language ? [.isSelected] : [])
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("语言设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - V22 custom lightning icon + JIT page
struct LCV22BoltIcon: View {
    var isReachable: Bool = true
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            Path { p in
                p.move(to: CGPoint(x: w*0.62, y: 0))
                p.addLine(to: CGPoint(x: w*0.18, y: h*0.58))
                p.addLine(to: CGPoint(x: w*0.44, y: h*0.58))
                p.addLine(to: CGPoint(x: w*0.34, y: h))
                p.addLine(to: CGPoint(x: w*0.84, y: h*0.40))
                p.addLine(to: CGPoint(x: w*0.56, y: h*0.40))
                p.closeSubpath()
            }
            .fill(LinearGradient(colors: isReachable ? [Color.yellow, Color.orange] : [Color.gray.opacity(0.5), Color.gray.opacity(0.35)], startPoint: .top, endPoint: .bottom))
            .shadow(color: isReachable ? Color.orange.opacity(0.8) : Color.clear, radius: isReachable ? 6 : 0, x: 0, y: 1)
            .opacity(isReachable ? 1 : 0.55)
        }
        .accessibilityLabel("JIT")
    }
}

struct LCV22JITPageView: View {
    @AppStorage("LCJITEnablerType", store: LCUtils.appGroupUserDefault) private var jitEnabler: JITEnablerType = .BuiltInScript
    var body: some View {
        Form {
            Section {
                Picker("JIT 启动器", selection: $jitEnabler) {
                    ForEach(JITEnablerType.allCases) { type in
                        Text(type.displayName).tag(type)
                    }
                }
            } header: { Text("JIT") }
            Section {
                NavigationLink { LCV22JITScriptsView() } label: { Text("JIT 脚本（Ultimate / Gnoix / 自定义）") }
                NavigationLink { LCTweaksView() } label: { Text("补丁") }
            } footer: {
                Text("脚本在客人启动时以 script-data 交给 StikDebug，attach 到客人进程执行；不是进程内真 JIT。⚡️ 发光表示本机能唤起 StikDebug/StikJIT。")
            }
        }
        .navigationTitle("JIT")
        .navigationBarTitleDisplayMode(.inline)
    }
}
