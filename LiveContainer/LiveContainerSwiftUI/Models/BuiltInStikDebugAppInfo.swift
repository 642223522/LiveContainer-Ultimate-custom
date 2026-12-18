//
//  BuiltInStikDebugAppInfo.swift
//  LiveContainer
//
//  Provides metadata and icon caching for the embedded StikDebug 3.3.0 app
//  bundled inside Frameworks/StikDebugApp.framework (zero extra App IDs).
//

import Foundation
import UIKit

final class BuiltInStikDebugAppInfo: LCAppInfo {
    static let shared = BuiltInStikDebugAppInfo()

    private override init() {
        super.init(bundlePath: Bundle.main.bundleURL.appendingPathComponent("Frameworks/StikDebugApp.framework").path)
    }

    override func iconIsDarkIcon(_ isDarkIcon: Bool) -> UIImage! {
        if isDarkIcon {
            if let cachedIconDark {
                return cachedIconDark
            }
        } else {
            if let cachedIcon {
                return cachedIcon
            }
        }
        guard let iconCacheUrl = ensureAndGetIconCacheFolder() else {
            return nil
        }

        let cachedIconURL = iconCacheUrl.appendingPathComponent(
            isDarkIcon ? "LCStikDebugIconDark.png" : "LCStikDebugIconLight.png"
        )

        if FileManager.default.fileExists(atPath: cachedIconURL.path),
           let ans = UIImage(contentsOfFile: cachedIconURL.path) {
            return ans
        }

        let ans = UIImage.generateIcon(
            forBundleURL: URL(fileURLWithPath: bundlePath()),
            style: isDarkIcon ? .Dark : .Light,
            hasBorder: true
        )
        if let ans {
            saveCGImage(ans.cgImage, cachedIconURL)
        }

        if isDarkIcon {
            cachedIconDark = ans
        } else {
            cachedIcon = ans
        }
        return ans
    }

    override var lastLaunched: Date! {
        get { nil }
        set {}
    }

    private func ensureAndGetIconCacheFolder() -> URL? {
        let directory = LCPath.docPath
            .appendingPathComponent("StikDebugApp/Library/Caches", isDirectory: true)
            .appendingPathComponent("BuiltInStikDebugIconCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory
    }
}
