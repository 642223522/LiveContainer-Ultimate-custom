//
//  LCCertSignEngine.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V54: p12 证书签名打包引擎（宿主侧）。V19 在内嵌
//  SideStore 客人里用 SideSign 签；现底无客人，改为宿主直跑：
//  解包 IPA -> 应用项目配置（名称/Bundle ID/开关/插件注入，
//  逻辑照 V19 客人 certSign 移植）-> ZSignBridge.signAppFolder
//  用项目选的证书签名 -> 打包回 IPA。仅修改配置（不签名）
//  跳过签名。密码只进 ZSign 调用，不落日志。
//

import Foundation
import ZIPFoundation

enum LCCertSignEngine {
    struct Config {
        var appName: String?
        var bundleID: String?
        var fileAccess: Bool
        var removeJump: Bool
        var directInject: Bool
        var removeWatch: Bool
        var removeEmbedded: Bool
        var gameMode: Bool
        var minOS: String
        var fixWhiteIcon: Bool
        var fixDarkIcon: Bool
        var fixFileImport: Bool
        var injectExtensions: Bool
        var injectMethod: String
        var injectFolder: String
        var compressionStandard: Bool
    }

    /// 打包一个项目 IPA，返回临时目录里的成品 URL（调用方
    /// 负责移走/删除）与最终 Bundle ID。
    static func package(ipaURL: URL,
                        outputName: String,
                        config: Config,
                        plugins: [URL],
                        cert: LCCertSignCertificate?,
                        progress: @escaping @Sendable (String) -> Void)
        throws -> (url: URL, bundleID: String) {
        let fm = FileManager.default
        let work = fm.temporaryDirectory
            .appendingPathComponent("LCCertSignWork-\(UUID().uuidString)",
                                    isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        progress("解包 IPA…")
        let extractDir = work.appendingPathComponent("extract", isDirectory: true)
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
        try fm.unzipItem(at: ipaURL, to: extractDir)
        let payload = extractDir.appendingPathComponent("Payload", isDirectory: true)
        guard let appName = (try? fm.contentsOfDirectory(atPath: payload.path))?
            .first(where: { $0.hasSuffix(".app") }) else {
            throw NSError(domain: "LCCertSign", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "IPA 里找不到 Payload/*.app"])
        }
        let appURL = payload.appendingPathComponent(appName, isDirectory: true)

        progress("修改配置…")
        let finalBundleID = try applyConfig(
            appURL: appURL, config: config, plugins: plugins,
            stripSignature: cert != nil)

        if let cert {
            progress("证书签名中…")
            // 递归清旧 _CodeSignature，ZSign 重封。
            if let enumerator = fm.enumerator(
                at: appURL, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]) {
                var sigURLs: [URL] = []
                for case let itemURL as URL in enumerator
                where itemURL.lastPathComponent == "_CodeSignature" {
                    sigURLs.append(itemURL)
                }
                for sigURL in sigURLs { try? fm.removeItem(at: sigURL) }
            }
            try cert.provisionData.write(
                to: appURL.appendingPathComponent("embedded.mobileprovision"),
                options: .atomic)
            // 凭证只落临时目录，签完即删。
            let credsDir = work.appendingPathComponent("creds", isDirectory: true)
            try fm.createDirectory(at: credsDir, withIntermediateDirectories: true)
            let p12URL = credsDir.appendingPathComponent("cert.p12")
            let provisionURL = credsDir.appendingPathComponent("cert.mobileprovision")
            try cert.p12Data.write(to: p12URL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try cert.provisionData.write(to: provisionURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            defer { try? fm.removeItem(at: credsDir) }
            try ZSignBridge.signAppFolder(
                appURL.path,
                p12Path: p12URL.path,
                password: cert.password,
                provisionPath: provisionURL.path,
                bundleId: finalBundleID.isEmpty ? nil : finalBundleID)
        }

        if config.removeEmbedded {
            try? fm.removeItem(
                at: appURL.appendingPathComponent("embedded.mobileprovision"))
        }

        progress("打包 IPA…")
        let outputURL = fm.temporaryDirectory
            .appendingPathComponent("LCCertSignOut-\(UUID().uuidString)",
                                    isDirectory: true)
            .appendingPathComponent(outputName)
        try fm.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        // 快速 = 不压缩，标准 = deflate（照 V19）。
        try fm.zipItem(at: extractDir, to: outputURL, shouldKeepParent: false,
                       compressionMethod: config.compressionStandard ? .deflate : .none)
        return (outputURL, finalBundleID)
    }

    // MARK: - 配置应用（照 V19 客人 lcCertSignApplyConfig 移植）

    private static func applyConfig(appURL: URL, config: Config,
                                    plugins: [URL],
                                    stripSignature: Bool) throws -> String {
        let fm = FileManager.default
        let infoURL = appURL.appendingPathComponent("Info.plist")
        guard var info = try readPlist(infoURL) else {
            throw NSError(domain: "LCCertSign", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "IPA 内找不到 Info.plist"])
        }
        let oldBundleID = info["CFBundleIdentifier"] as? String ?? ""
        var finalBundleID = oldBundleID

        if let appName = config.appName, !appName.isEmpty {
            info["CFBundleDisplayName"] = appName
            info["CFBundleName"] = appName
        }
        if let bundleID = config.bundleID, !bundleID.isEmpty {
            finalBundleID = bundleID
            info["CFBundleIdentifier"] = bundleID
        }
        if config.fileAccess {
            info["UIFileSharingEnabled"] = true
            info["LSSupportsOpeningDocumentsInPlace"] = true
            info["UISupportsDocumentBrowser"] = true
        }
        if config.fixFileImport {
            info["UISupportsDocumentBrowser"] = true
            info["LSSupportsOpeningDocumentsInPlace"] = true
            info["UIFileSharingEnabled"] = true
        }
        if config.removeJump {
            info.removeValue(forKey: "CFBundleURLTypes")
        }
        if config.gameMode {
            info["GCSupportsGameMode"] = true
        }
        if !config.minOS.isEmpty {
            info["MinimumOSVersion"] = config.minOS
        }
        if config.removeWatch {
            try? fm.removeItem(at: appURL.appendingPathComponent("Watch"))
            try? fm.removeItem(at: appURL.appendingPathComponent("WatchPlaceholder"))
            try? fm.removeItem(at: appURL.appendingPathComponent("com.apple.WatchPlaceholder"))
        }
        if config.fixWhiteIcon || config.fixDarkIcon {
            fixIcons(appURL: appURL, info: &info, dark: config.fixDarkIcon)
        }
        try writePlist(info, to: infoURL)

        if let appName = config.appName, !appName.isEmpty,
           let items = try? fm.contentsOfDirectory(at: appURL, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "lproj" {
                let stringsURL = item.appendingPathComponent("InfoPlist.strings")
                if var strings = try? readPlist(stringsURL) {
                    strings["CFBundleDisplayName"] = appName
                    strings["CFBundleName"] = appName
                    try? writePlist(strings, to: stringsURL)
                }
            }
        }

        // 扩展 / Watch：Bundle ID 前缀替换，剥旧签名。
        var nested: [URL] = []
        for sub in ["PlugIns", "Watch", "Extensions"] {
            let dir = appURL.appendingPathComponent(sub, isDirectory: true)
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                nested.append(contentsOf: items.filter {
                    ["appex", "app"].contains($0.pathExtension.lowercased())
                })
            }
        }
        for bundle in nested {
            let nestedInfoURL = bundle.appendingPathComponent("Info.plist")
            if finalBundleID != oldBundleID, !oldBundleID.isEmpty,
               var nestedInfo = try? readPlist(nestedInfoURL),
               let nestedID = nestedInfo["CFBundleIdentifier"] as? String,
               nestedID == oldBundleID || nestedID.hasPrefix(oldBundleID + ".") {
                nestedInfo["CFBundleIdentifier"] =
                    finalBundleID + nestedID.dropFirst(oldBundleID.count)
                try? writePlist(nestedInfo, to: nestedInfoURL)
            }
            if stripSignature {
                try? fm.removeItem(at: bundle.appendingPathComponent("_CodeSignature"))
            }
        }
        if stripSignature {
            try? fm.removeItem(at: appURL.appendingPathComponent("_CodeSignature"))
        }

        // 插件注入：拷进注入文件夹；直接注入再给主程序追加
        // LC_LOAD_DYLIB（关 = 只拷不注入，照 V19）。
        if !plugins.isEmpty {
            let frameworks = config.injectFolder.isEmpty
                ? appURL
                : appURL.appendingPathComponent(config.injectFolder, isDirectory: true)
            try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
            let executableName = info["CFBundleExecutable"] as? String ?? ""
            for source in plugins {
                let name = source.lastPathComponent
                let destination = frameworks.appendingPathComponent(name)
                try? fm.removeItem(at: destination)
                try fm.copyItem(at: source, to: destination)
                if config.directInject, !executableName.isEmpty {
                    let relative = config.injectFolder.isEmpty
                        ? name : "\(config.injectFolder)/\(name)"
                    try injectDylib(
                        executable: appURL.appendingPathComponent(executableName),
                        loadPath: "\(config.injectMethod)/\(relative)")
                    if config.injectExtensions {
                        for bundle in nested {
                            guard let nestedInfo = try? readPlist(
                                    bundle.appendingPathComponent("Info.plist")),
                                  let nestedExec = nestedInfo["CFBundleExecutable"] as? String,
                                  !nestedExec.isEmpty else { continue }
                            try? injectDylib(
                                executable: bundle.appendingPathComponent(nestedExec),
                                loadPath: "@executable_path/../../\(relative)")
                        }
                    }
                }
            }
        }
        return finalBundleID
    }

    /// 给每个 64 位切片追加 LC_LOAD_DYLIB（照 V19 客人实现）。
    private static func injectDylib(executable: URL, loadPath: String) throws {
        var bytes = [UInt8](try Data(contentsOf: executable))
        func u32le(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | (UInt32(bytes[offset + 1]) << 8) |
            (UInt32(bytes[offset + 2]) << 16) | (UInt32(bytes[offset + 3]) << 24)
        }
        func u32be(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16) |
            (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
        }
        func put32le(_ offset: Int, _ value: UInt32) {
            bytes[offset] = UInt8(value & 0xff)
            bytes[offset + 1] = UInt8((value >> 8) & 0xff)
            bytes[offset + 2] = UInt8((value >> 16) & 0xff)
            bytes[offset + 3] = UInt8((value >> 24) & 0xff)
        }
        guard bytes.count > 32 else {
            throw NSError(domain: "LCCertSign", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "主程序文件太小，无法注入插件"])
        }
        var slices: [Int] = []
        if u32be(0) == 0xCAFEBABE {
            let count = Int(u32be(4))
            for index in 0..<count {
                let entry = 8 + index * 20
                guard entry + 20 <= bytes.count else { break }
                slices.append(Int(u32be(entry + 8)))
            }
        } else {
            slices = [0]
        }
        let pathBytes = [UInt8](loadPath.utf8)
        let cmdSize = (24 + pathBytes.count + 1 + 7) & ~7
        for slice in slices {
            guard slice + 32 <= bytes.count, u32le(slice) == 0xFEEDFACF else { continue }
            let ncmds = Int(u32le(slice + 16))
            let sizeofcmds = Int(u32le(slice + 20))
            var pos = slice + 32
            var firstSectionOffset = Int.max
            var alreadyLoaded = false
            for _ in 0..<ncmds {
                guard pos + 8 <= bytes.count else { break }
                let cmd = u32le(pos)
                let size = Int(u32le(pos + 4))
                guard size >= 8, pos + size <= bytes.count else { break }
                if cmd == 0x19, size >= 72 {  // LC_SEGMENT_64
                    let nsects = Int(u32le(pos + 64))
                    for section in 0..<nsects {
                        let sectionPos = pos + 72 + section * 80
                        guard sectionPos + 80 <= pos + size else { break }
                        let offset = Int(u32le(sectionPos + 48))
                        if offset > 0 {
                            firstSectionOffset = min(firstSectionOffset, slice + offset)
                        }
                    }
                }
                if [0xC, 0x18, 0x1F, 0x80000018].contains(cmd), size >= 24 {
                    let nameOffset = Int(u32le(pos + 8))
                    if nameOffset < size {
                        let nameStart = pos + nameOffset
                        let nameEnd = min(pos + size, bytes.count)
                        let existing = String(
                            decoding: bytes[nameStart..<nameEnd].prefix { $0 != 0 },
                            as: UTF8.self)
                        if existing == loadPath { alreadyLoaded = true }
                    }
                }
                pos += size
            }
            if alreadyLoaded { continue }
            let insertPos = slice + 32 + sizeofcmds
            guard firstSectionOffset == Int.max
                    || insertPos + cmdSize <= firstSectionOffset else {
                throw NSError(domain: "LCCertSign", code: 3,
                              userInfo: [NSLocalizedDescriptionKey:
                                "主程序没有注入空间，插件 \((loadPath as NSString).lastPathComponent) 注入失败"])
            }
            for index in 0..<cmdSize { bytes[insertPos + index] = 0 }
            put32le(insertPos, 0xC)  // LC_LOAD_DYLIB
            put32le(insertPos + 4, UInt32(cmdSize))
            put32le(insertPos + 8, 24)
            put32le(insertPos + 12, 2)
            put32le(insertPos + 16, 0x10000)
            put32le(insertPos + 20, 0x10000)
            for (index, byte) in pathBytes.enumerated() {
                bytes[insertPos + 24 + index] = byte
            }
            put32le(slice + 16, UInt32(ncmds + 1))
            put32le(slice + 20, UInt32(sizeofcmds + cmdSize))
        }
        try Data(bytes).write(to: executable, options: .atomic)
    }

    /// 图标引用修复（照 V19 客人实现）。
    private static func fixIcons(appURL: URL, info: inout [String: Any], dark: Bool) {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: appURL, includingPropertiesForKeys: nil)) ?? []
        let pngs = items.filter { $0.pathExtension.lowercased() == "png" }
        let iconPNGs = pngs.filter {
            let name = $0.lastPathComponent.lowercased()
            return name.contains("appicon") || name.contains("icon")
        }
        let hasAssets = fm.fileExists(atPath: appURL.appendingPathComponent("Assets.car").path)
        var icons = info["CFBundleIcons"] as? [String: Any] ?? [:]
        var primary = icons["CFBundlePrimaryIcon"] as? [String: Any] ?? [:]
        if !hasAssets {
            primary.removeValue(forKey: "CFBundleIconName")
        }
        let primaryFiles = iconPNGs
            .filter { !$0.lastPathComponent.lowercased().contains("dark") }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
        if !primaryFiles.isEmpty {
            primary["CFBundleIconFiles"] = primaryFiles
        }
        icons["CFBundlePrimaryIcon"] = primary
        if var alternates = icons["CFBundleAlternateIcons"] as? [String: Any] {
            let existing = Set(pngs.map { $0.deletingPathExtension().lastPathComponent })
            for (key, value) in alternates {
                let files = (value as? [String: Any])?["CFBundleIconFiles"] as? [String] ?? []
                if !files.isEmpty, files.allSatisfy({ !existing.contains($0) }) {
                    alternates.removeValue(forKey: key)
                }
            }
            icons["CFBundleAlternateIcons"] = alternates
        }
        if dark {
            let darkFiles = iconPNGs
                .filter { $0.lastPathComponent.lowercased().contains("dark") }
                .map { $0.deletingPathExtension().lastPathComponent }
                .sorted()
            if !darkFiles.isEmpty {
                var alternates = icons["CFBundleAlternateIcons"] as? [String: Any] ?? [:]
                alternates["DarkIcon"] = ["CFBundleIconFiles": darkFiles]
                icons["CFBundleAlternateIcons"] = alternates
            }
        }
        info["CFBundleIcons"] = icons
    }

    private static func readPlist(_ url: URL) throws -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let object = try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil)
        return object as? [String: Any]
    }

    private static func writePlist(_ dict: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }
}
