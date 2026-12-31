//
//  LCV23ContainerHome.swift
//  缝合怪 V23 — 容器主页回到 V19 样子：图标网格单元 / 列表卡 /
//  运行中绿点绿框 / JIT 角标 / 排序胶囊 / 全部·共享·本地 chips。
//  视觉与指标照 V19 LCContainerHome（62pt 图标、54pt 列表卡、
//  label 胶囊 chips），壁纸沿用 V22 LCV22Wallpaper。
//

import SwiftUI
import UIKit

// MARK: - App size cache (list cards, V19)

final class LCV23AppSizeCache: ObservableObject {
    static let shared = LCV23AppSizeCache()
    @Published private(set) var sizes: [String: Int64] = [:]
    private var inFlight: Set<String> = []

    func sizeText(for app: LCAppModel) -> String {
        guard let id = app.appInfo.relativeBundlePath else { return "" }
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

// MARK: - JIT badge (V19)

struct LCV23JITIconBadge: View {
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

// MARK: - Dynamic color (设置「动态颜色」开关的消费方)

/// app 主色：先读 appInfo.cachedColor/cachedColorDark，缺失按旧
/// LCAppBanner 的 1×1 平均色算法（hue 保真、brightness 抬到
/// 0.3、近黑低饱和回退 systemRed）算并回填缓存。无图标返回 nil，
/// 调用方回退现状色。只在 dynamicColors 开时调用，关时零计算。
enum LCV23DynamicColor {
    static func mainColor(model: LCAppModel, darkModeIcon: Bool) -> UIColor? {
        let appInfo = model.appInfo
        if darkModeIcon, let cached = appInfo.cachedColorDark { return cached }
        if !darkModeIcon, let cached = appInfo.cachedColor { return cached }
        guard let icon = appInfo.iconIsDarkIcon(darkModeIcon),
              let cgImage = icon.cgImage else { return nil }
        var pixelData = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &pixelData, width: 1, height: 1,
            bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let average = UIColor(red: CGFloat(pixelData[0]) / 255,
                              green: CGFloat(pixelData[1]) / 255,
                              blue: CGFloat(pixelData[2]) / 255, alpha: 1)
        var hue: CGFloat = 0, saturation: CGFloat = 0
        var brightness: CGFloat = 0, alpha: CGFloat = 0
        average.getHue(&hue, saturation: &saturation,
                       brightness: &brightness, alpha: &alpha)
        let color = (brightness < 0.1 && saturation < 0.1)
            ? UIColor.systemRed
            : UIColor(hue: hue, saturation: saturation,
                      brightness: max(brightness, 0.3), alpha: 1)
        if darkModeIcon { appInfo.cachedColorDark = color }
        else { appInfo.cachedColor = color }
        return color
    }
}

// MARK: - Grid cell (V19)

struct LCV23AppGridCell: View {
    @ObservedObject var model: LCAppModel
    @ObservedObject private var runningGuests = LCRunningGuestRegistry.shared
    @ObservedObject private var wallpaper = LCV22Wallpaper.shared

    /// V96: 运行中框持久——读客人存活登记表，不读启动中标志
    /// isAppRunning（启动完就复位，框只闪一下）。
    /// V97: dataUUID 是 ObjC 无标注 NSString*（Swift 隐式解包），
    /// 没设 LCDataUUID 的应用是 nil，直接塞数组渲染即崩（V96 闪退）。
    /// 先落 Optional 再拼，nil 跳过。
    private var isRunning: Bool {
        if model.isAppRunning { return true }
        var ids = model.uiContainers.map(\.folderName)
        let uuid: String? = model.appInfo.dataUUID
        if let uuid { ids.append(uuid) }
        return runningGuests.isRunning(dataUUIDs: ids)
    }
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false

    var body: some View {
        VStack(spacing: 4) { // V96 上下间隔缩小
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
                        .stroke(Color.yellow, lineWidth: 2)
                        .frame(width: 62, height: 62)
                        .shadow(color: Color.yellow.opacity(0.7), radius: 5)
                    Circle()
                        .fill(Color.green)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(uiColor: UIColor.systemBackground), lineWidth: 2))
                        .offset(x: 4, y: -4)
                }
                if model.uiIsJITNeeded && !model.uiIs32bit {
                    LCV23JITIconBadge()
                        .frame(width: 62, height: 62, alignment: .bottomTrailing)
                        .offset(x: 5, y: 5)
                }
            }
            HStack(spacing: 3) {
                if isRunning {
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                }
                Text(model.containerDisplayName)
                    .font(.system(size: 12))
                    .foregroundStyle(wallpaper.hasWallpaper ? Color.white : Color.primary)
                    .shadow(color: wallpaper.hasWallpaper ? Color.black.opacity(0.6) : Color.clear, radius: 2)
            }
            .lineLimit(1)
            .multilineTextAlignment(.center)
            .frame(height: 16, alignment: .top) // V96
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

// MARK: - List card (V19)

struct LCV23AppListCard: View {
    @ObservedObject var model: LCAppModel
    @ObservedObject private var runningGuests = LCRunningGuestRegistry.shared
    @ObservedObject private var sizeCache = LCV23AppSizeCache.shared

    /// V96: 同网格——运行中框读客人存活登记表，持久显示。
    /// V97: dataUUID 可为 nil（见网格单元注释），先落 Optional。
    private var isRunning: Bool {
        if model.isAppRunning { return true }
        var ids = model.uiContainers.map(\.folderName)
        let uuid: String? = model.appInfo.dataUUID
        if let uuid { ids.append(uuid) }
        return runningGuests.isRunning(dataUUIDs: ids)
    }
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false
    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) private var dynamicColors = true
    let onLaunch: () -> Void

    /// 开=主色（卡底 0.3 透明、启动按钮实染）；关/无图标=nil 走现状。
    private var mainColor: Color? {
        guard dynamicColors,
              let main = LCV23DynamicColor.mainColor(model: model, darkModeIcon: darkModeIcon)
        else { return nil }
        return Color(uiColor: main)
    }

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
                        .stroke(Color.yellow, lineWidth: 2)
                        .frame(width: 54, height: 54)
                        .shadow(color: Color.yellow.opacity(0.7), radius: 5)
                    Circle()
                        .fill(Color.green)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(uiColor: UIColor.systemBackground), lineWidth: 2))
                        .offset(x: 4, y: -4)
                }
                if model.uiIsJITNeeded && !model.uiIs32bit {
                    LCV23JITIconBadge()
                        .frame(width: 54, height: 54, alignment: .bottomTrailing)
                        .offset(x: 5, y: 5)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if isRunning {
                        Circle().fill(Color.green).frame(width: 7, height: 7)
                    }
                    Text(model.containerDisplayName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    if isRunning {
                        Text("运行中")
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
                Text("启动")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(mainColor != nil ? Color.white : Color.accentColor)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(mainColor ?? Color.accentColor.opacity(0.15)))
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 18)
                .fill(mainColor?.opacity(0.3)
                      ?? Color(uiColor: UIColor.secondarySystemBackground))
        )
        .contentShape(Rectangle())
    }
}
