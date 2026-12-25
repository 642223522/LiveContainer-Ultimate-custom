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

// MARK: - Grid cell (V19)

struct LCV23AppGridCell: View {
    @ObservedObject var model: LCAppModel
    @ObservedObject private var wallpaper = LCV22Wallpaper.shared
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false

    var body: some View {
        VStack(spacing: 6) {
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
                if model.isAppRunning {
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
                    LCV23JITIconBadge()
                        .frame(width: 62, height: 62, alignment: .bottomTrailing)
                        .offset(x: 5, y: 5)
                }
            }
            HStack(spacing: 3) {
                if model.isAppRunning {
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

// MARK: - List card (V19)

struct LCV23AppListCard: View {
    @ObservedObject var model: LCAppModel
    @ObservedObject private var sizeCache = LCV23AppSizeCache.shared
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
                if model.isAppRunning {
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
                    LCV23JITIconBadge()
                        .frame(width: 54, height: 54, alignment: .bottomTrailing)
                        .offset(x: 5, y: 5)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if model.isAppRunning {
                        Circle().fill(Color.green).frame(width: 7, height: 7)
                    }
                    Text(model.displayName)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1)
                    if model.isAppRunning {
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

// MARK: - Scope chip (V19 label capsule)

struct LCV23ScopeChip: View {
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
