// LCDDIManager.swift — 缝合怪 V25（待合并）
// DDI 拉取到本地（⚡️页）：按系统选变体，从 doronz88/DeveloperDiskImage
// 开源镜像下载到 Application Support 并缓存。咱们此前没内置 DDI、靠外部
// StikDebug；本模块让宿主自己拉。挂载需经典配对+RSD，LCDDIMounter 是接缝：
// 未配对时只下载不挂载，UI 明说，不假装已挂载。

import Foundation

enum LCDDIVariant: String {
    case personalized = "Xcode_iOS_DDI_Personalized"
    case cryptex = "Xcode_iOS_DDI_Cryptex"

    var displayName: String {
        self == .cryptex ? "Cryptex DDI" : "Personalized DDI"
    }
    var requiredFiles: [String] {
        switch self {
        case .personalized:
            return ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"]
        case .cryptex:
            return ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache",
                    "Image.dmg.cryptex_info", "Image.dmg.root_hash"]
        }
    }
    /// iOS 26.4+（含 27）用 Cryptex，之前 Personalized。
    static func forCurrentDevice() -> LCDDIVariant {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return (v.majorVersion > 26 || (v.majorVersion == 26 && v.minorVersion >= 4))
            ? .cryptex : .personalized
    }
}

enum LCDDIState: Equatable {
    case idle
    case notDownloaded
    case downloading(file: String, index: Int, total: Int)
    case downloaded          // 已拉到本地，未挂载
    case mounting
    case mounted
    case failed(String)

    var label: String {
        switch self {
        case .idle: return "检测中"
        case .notDownloaded: return "未拉取"
        case .downloading(let file, let i, let total): return "拉取中 \(i)/\(total)：\(file)"
        case .downloaded: return "已拉到本地"
        case .mounting: return "挂载中"
        case .mounted: return "已挂载"
        case .failed(let msg): return msg
        }
    }
}

/// 挂载接缝：实现方用经典配对 + RSD 通道挂载（image_mounter / cryptexd）。
protocol LCDDIMounter {
    func isMounted(variant: LCDDIVariant) async throws -> Bool
    func mount(variant: LCDDIVariant, assetsDir: URL) async throws
}

@MainActor
final class LCDDIManager: ObservableObject {
    static let shared = LCDDIManager()

    @Published private(set) var state: LCDDIState = .idle
    let variant = LCDDIVariant.forCurrentDevice()
    /// 合并时注入真挂载器；nil = 无配对通道，只拉取。
    var mounter: LCDDIMounter?

    private init() { refreshState() }

    var assetsDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Fengheguai/DDI/\(variant.rawValue)",
                                           isDirectory: true)
    }

    var isDownloaded: Bool {
        variant.requiredFiles.allSatisfy {
            isValidAsset(assetsDir.appendingPathComponent($0), filename: $0)
        }
    }

    var cachedBytes: Int64 {
        variant.requiredFiles.reduce(0) { sum, name in
            let attrs = try? FileManager.default.attributesOfItem(
                atPath: assetsDir.appendingPathComponent(name).path)
            return sum + ((attrs?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    func refreshState() {
        if case .downloading = state { return }
        state = isDownloaded ? .downloaded : .notDownloaded
    }

    /// 拉取到本地：已有有效文件跳过；双源（GitHub raw → jsDelivr）兜底。
    func download() async {
        if case .downloading = state { return }
        do {
            try FileManager.default.createDirectory(at: assetsDir,
                                                    withIntermediateDirectories: true)
            let files = variant.requiredFiles
            for (index, name) in files.enumerated() {
                let dest = assetsDir.appendingPathComponent(name)
                if isValidAsset(dest, filename: name) { continue }
                state = .downloading(file: name, index: index + 1, total: files.count)
                try await downloadAsset(name: name, to: dest)
            }
            guard isDownloaded else {
                state = .failed("DDI 文件校验失败")
                return
            }
            state = .downloaded
            await mountIfPossible()
        } catch {
            state = .failed("拉取失败：\(error.localizedDescription)")
        }
    }

    /// 有挂载器（已配对）才挂；没有就停在「已拉到本地」。
    func mountIfPossible() async {
        guard isDownloaded, let mounter else { return }
        state = .mounting
        do {
            if try await mounter.isMounted(variant: variant) {
                state = .mounted
                return
            }
            try await mounter.mount(variant: variant, assetsDir: assetsDir)
            state = .mounted
        } catch {
            state = .failed("挂载失败：\(error.localizedDescription)（文件已在本地）")
        }
    }

    func markMountedExternally() { state = .mounted }

    func deleteCache() {
        try? FileManager.default.removeItem(at: assetsDir)
        state = .notDownloaded
    }

    // MARK: - 下载

    private func downloadAsset(name: String, to dest: URL) async throws {
        let path = "PersonalizedImages/\(variant.rawValue)/\(name)"
        let candidates = [
            "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/\(path)",
            "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/\(path)",
        ]
        var lastError: Error?
        for candidate in candidates {
            guard let url = URL(string: candidate) else { continue }
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 60
                let (tempURL, response) = try await URLSession.shared.download(for: request)
                defer { try? FileManager.default.removeItem(at: tempURL) }
                guard let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode) else {
                    throw NSError(domain: "LCDDI", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "\(name) 下载响应异常"])
                }
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tempURL, to: dest)
                guard isValidAsset(dest, filename: name) else {
                    throw NSError(domain: "LCDDI", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: "\(name) 大小异常"])
                }
                return
            } catch { lastError = error }
        }
        throw lastError ?? NSError(domain: "LCDDI", code: 3, userInfo: [
            NSLocalizedDescriptionKey: "\(name) 两个源都失败"])
    }

    private func isValidAsset(_ url: URL, filename: String) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        // Image.dmg 是大文件（约 20MB 量级），其余是小文件；只做下限防截断
        return filename == "Image.dmg" ? size > 1_000_000 : size > 0
    }
}
