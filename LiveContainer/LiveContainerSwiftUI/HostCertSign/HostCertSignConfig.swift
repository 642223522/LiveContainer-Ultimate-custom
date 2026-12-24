//
//  HostCertSignConfig.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V20: host port of lcCertSignApplyConfig /
//  lcCertSignFixIcons from
//  SideStorePatches/sidestore-6c257acf-certsign.patch.
//  Every project-config switch from LCCertSignView.package()
//  is handled here with guest-identical semantics unless a
//  comment says otherwise:
//
//    appName / bundleID      rename + localized strings,
//                            nested bundle-ID prefix replace
//    fileAccess              开启文件访问
//    fixFileImport           修复文件导入 (plist side; the
//                            FileImportFix.dylib half arrives
//                            as a plugin, see below)
//    removeJump              移除应用跳转
//    gameMode               游戏模式
//    minOS                   最低系统版本
//    removeWatch             移除 Watch
//    fixWhiteIcon            修复白色图标
//    fixDarkIcon             修复深色图标
//    plugins                 dylib copy (see directInject)
//    directInject            直接注入插件 (host build:
//                            copy only + warning, dylib load
//                            commands are NOT written; the
//                            guest patch's Mach-O injection
//                            was deliberately not ported)
//    injectFolder            注入文件夹 ("" = .app root)
//    injectMethod            @executable_path/@loader_path/@rpath
//    injectExtensions        同时注入扩展
//
//  removeEmbedded and compression are applied by the engine,
//  not here (guest order: removeEmbedded after signing).
//  仅修改配置 (config-only, no certificate) keeps the stale
//  _CodeSignature untouched, matching guest semantics: the
//  output installs into the container, desktop install is
//  rejected by the system, and the UI already says so.
//

import Foundation

enum HostCertSignConfig {

    struct Applied {
        var bundleID: String
        var warnings: [String]
    }

    static func apply(appURL: URL,
                      options: [String: Any],
                      config: [String: Any],
                      inbox: URL,
                      stripSignature: Bool) throws -> Applied {
        let fm = FileManager.default
        var warnings: [String] = []
        let infoURL = appURL.appendingPathComponent("Info.plist")
        guard var info = try readPlist(infoURL) else {
            throw HostCertSignError.message("IPA 内找不到 Info.plist")
        }
        let oldBundleID = info["CFBundleIdentifier"] as? String ?? ""
        var finalBundleID = oldBundleID

        if let appName = options["appName"] as? String, !appName.isEmpty {
            info["CFBundleDisplayName"] = appName
            info["CFBundleName"] = appName
        }
        if let bundleID = options["bundleID"] as? String, !bundleID.isEmpty {
            finalBundleID = bundleID
            info["CFBundleIdentifier"] = bundleID
        }
        if config["fileAccess"] as? Bool == true {
            info["UIFileSharingEnabled"] = true
            info["LSSupportsOpeningDocumentsInPlace"] = true
            info["UISupportsDocumentBrowser"] = true
        }
        if config["fixFileImport"] as? Bool == true {
            // Plist side of FileImportFix: declare document
            // browser support so the picker works in sideloaded
            // apps. The dylib side arrives as a plugin and,
            // host build, is copy-only (see directInject).
            info["UISupportsDocumentBrowser"] = true
            info["LSSupportsOpeningDocumentsInPlace"] = true
            info["UIFileSharingEnabled"] = true
        }
        if config["removeJump"] as? Bool == true {
            info.removeValue(forKey: "CFBundleURLTypes")
        }
        if config["gameMode"] as? Bool == true {
            info["GCSupportsGameMode"] = true
        }
        if let minOS = config["minOS"] as? String, !minOS.isEmpty {
            // Guest wrote the string verbatim. An invalid
            // MinimumOSVersion breaks install, so validate the
            // shape and skip with a warning instead.
            if isValidVersionString(minOS) {
                info["MinimumOSVersion"] = minOS
            } else {
                warnings.append("最低系统版本「\(minOS)」格式无效，已跳过（应为如 15.0）")
            }
        }
        if config["removeWatch"] as? Bool == true {
            try? fm.removeItem(at: appURL.appendingPathComponent("Watch"))
            try? fm.removeItem(at: appURL.appendingPathComponent("WatchPlaceholder"))
            try? fm.removeItem(at: appURL.appendingPathComponent("com.apple.WatchPlaceholder"))
        }
        if config["fixWhiteIcon"] as? Bool == true
            || config["fixDarkIcon"] as? Bool == true {
            fixIcons(appURL: appURL, info: &info,
                     dark: config["fixDarkIcon"] as? Bool == true)
        }
        try writePlist(info, to: infoURL)

        // Renamed app also in localized strings.
        if let appName = options["appName"] as? String, !appName.isEmpty,
           let items = try? fm.contentsOfDirectory(
               at: appURL, includingPropertiesForKeys: nil) {
            for item in items where item.pathExtension == "lproj" {
                let stringsURL = item.appendingPathComponent("InfoPlist.strings")
                if var strings = try? readPlist(stringsURL) {
                    strings["CFBundleDisplayName"] = appName
                    strings["CFBundleName"] = appName
                    try? writePlist(strings, to: stringsURL)
                }
            }
        }

        // Extensions / Watch apps: prefix-replace the bundle ID
        // so they stay under the main app, and strip stale
        // signatures when signing. Same scope as the guest
        // (direct children of PlugIns / Watch / Extensions).
        var nested: [URL] = []
        for sub in ["PlugIns", "Watch", "Extensions"] {
            let dir = appURL.appendingPathComponent(sub, isDirectory: true)
            if let items = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil) {
                nested.append(contentsOf: items.filter {
                    ["appex", "app"].contains($0.pathExtension.lowercased())
                })
            }
        }
        for bundle in nested {
            let nestedInfoURL = bundle.appendingPathComponent("Info.plist")
            if finalBundleID != oldBundleID, !oldBundleID.isEmpty,
               var nestedInfo = try readPlist(nestedInfoURL),
               let nestedID = nestedInfo["CFBundleIdentifier"] as? String,
               nestedID == oldBundleID || nestedID.hasPrefix(oldBundleID + ".") {
                nestedInfo["CFBundleIdentifier"] =
                    finalBundleID + nestedID.dropFirst(oldBundleID.count)
                try writePlist(nestedInfo, to: nestedInfoURL)
            }
            if stripSignature {
                try? fm.removeItem(at: bundle.appendingPathComponent("_CodeSignature"))
            }
        }
        if stripSignature {
            try? fm.removeItem(at: appURL.appendingPathComponent("_CodeSignature"))
        }

        // Dylib plugins. Copy into the inject folder only.
        // The guest appended LC_LOAD_DYLIB to the main
        // executable (and extensions) when directInject was
        // on; that Mach-O load-command injection is
        // deliberately NOT ported to the host engine, so
        // directInject on now means copy + an explicit
        // warning per plugin that it will not auto-load.
        // directInject off keeps guest semantics: copy only,
        // no warning, no LoadControl loader in this build.
        var pluginNames = options["plugins"] as? [String] ?? []
        // Host advantage: FileImportFix.dylib ships in the host
        // bundle, so if fixFileImport is on but the UI copy is
        // missing from the inbox, fall back to the bundled copy
        // instead of silently shipping plist-only.
        if config["fixFileImport"] as? Bool == true,
           !pluginNames.contains("FileImportFix.dylib") {
            pluginNames.append("FileImportFix.dylib")
        }
        if !pluginNames.isEmpty {
            let injectFolder = config["injectFolder"] as? String ?? "Frameworks"
            let injectMethod = config["injectMethod"] as? String ?? "@executable_path"
            let destinationDir = injectFolder.isEmpty
                ? appURL
                : appURL.appendingPathComponent(injectFolder, isDirectory: true)
            try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)
            let directInject = config["directInject"] as? Bool ?? true
            for name in pluginNames {
                let fileName = (name as NSString).lastPathComponent
                var source = inbox.appendingPathComponent(fileName)
                if !fm.fileExists(atPath: source.path),
                   fileName == "FileImportFix.dylib",
                   let bundled = Bundle.main.url(
                       forResource: "FileImportFix", withExtension: "dylib") {
                    source = bundled
                }
                guard fm.fileExists(atPath: source.path) else {
                    // Guest skipped silently; surface it.
                    warnings.append("插件不存在，已跳过：\(fileName)")
                    continue
                }
                let destination = destinationDir.appendingPathComponent(fileName)
                try? fm.removeItem(at: destination)
                try fm.copyItem(at: source, to: destination)
                if directInject {
                    // Copy-only + warning: no load command is
                    // written to the main executable or any
                    // extension (injectExtensions included),
                    // so the plugin will not auto-load. The
                    // intended load path is named so the user
                    // can see what the guest would have done.
                    let relative = injectFolder.isEmpty
                        ? fileName
                        : "\(injectFolder)/\(fileName)"
                    var warning = "直接注入未实现（宿主版）：插件 \(fileName) "
                        + "已拷贝到 \(relative)，未写入加载命令"
                        + "（\(injectMethod)/\(relative)），不会自动加载"
                    if config["injectExtensions"] as? Bool == true {
                        warning += "；同时注入扩展同样未执行"
                    }
                    if fileName == "FileImportFix.dylib" {
                        warning += "；修复文件导入只剩 plist 部分生效"
                    }
                    warnings.append(warning)
                }
            }
        }
        return Applied(bundleID: finalBundleID, warnings: warnings)
    }

    // MARK: - Icons

    /// Icon reference repair, ported from the guest: point
    /// CFBundleIcons at icon files that actually exist
    /// (white-icon cause: CFBundleIconName into a
    /// missing/renamed asset catalog, or alternate icons
    /// referencing deleted files). Dark: register an existing
    /// *Dark* icon file as an alternate when present. This
    /// cannot synthesize a dark variant from Assets.car; apps
    /// whose icons live only in the asset catalog are
    /// unchanged apart from the CFBundleIconName guard.
    private static func fixIcons(appURL: URL,
                                 info: inout [String: Any],
                                 dark: Bool) {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(
            at: appURL, includingPropertiesForKeys: nil)) ?? []
        let pngs = items.filter { $0.pathExtension.lowercased() == "png" }
        let iconPNGs = pngs.filter {
            let name = $0.lastPathComponent.lowercased()
            return name.contains("appicon") || name.contains("icon")
        }
        let hasAssets = fm.fileExists(
            atPath: appURL.appendingPathComponent("Assets.car").path)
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
        // Drop alternate icons whose files are gone.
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

    // MARK: - Plist helpers

    static func readPlist(_ url: URL) throws -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let object = try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil)
        return object as? [String: Any]
    }

    static func writePlist(_ dict: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: url, options: .atomic)
    }

    private static func isValidVersionString(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isNumber }
        }
    }
}
