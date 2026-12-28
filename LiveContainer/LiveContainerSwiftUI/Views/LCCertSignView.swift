//
//  LCCertSignView.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V54: p12 证书签名整块恢复 V19 三合一版（项目/应用/
//  设置、插件注入、项目配置开关、证书详情、导出、装桌面/容器），
//  替换 V53 简化版。现底无内嵌 SideStore 客人，签名引擎换现底：
//  解包 -> 配置/注入（照 V19 客人逻辑移植到宿主）-> ZSignBridge
//  signAppFolder（项目选的证书）-> 打包进「应用」。装桌面回环
//  AFC/免回环直连改走现底配对安装通道，装容器走现容器导入
//  通知。证书和密码只存钥匙串，不落日志。
//  缝合怪 V56: p12 装桌面走 SigningConsoleCard 控制台小窗
//  + 配对通道装机（飞行模式真机可装），离线直装整套已删。
//

import SwiftUI
import UIKit
import Security
import UniformTypeIdentifiers
import Compression
import ZIPFoundation

extension Notification.Name {
    /// Store download dialog 移动到p12签名 hands an IPA over.
    static let LCCertSignImportIPA = Notification.Name("LCCertSignImportIPA")
}

// MARK: - Certificate model + keychain store

struct LCCertSignCertificate: Identifiable {
    var id: String
    var name: String
    var teamName: String
    var teamIdentifier: String
    var provisionName: String
    var provisionBundleID: String
    var provisionExpiry: Date?
    var certExpiry: Date?
    var p12Data: Data
    var provisionData: Data
    var password: String

    var isWildcard: Bool { provisionBundleID.contains("*") }
}

enum LCCertSignKeychain {
    private static let service = "com.kdt.livecontainer.certsign"

    private struct Stored: Codable {
        var name: String
        var teamName: String
        var teamIdentifier: String
        var provisionName: String
        var provisionBundleID: String
        var provisionExpiry: TimeInterval?
        var certExpiry: TimeInterval?
        var p12Base64: String
        var provisionBase64: String
        var password: String
    }

    // V56: p12 证书此前只存钥匙串，换签名 Team 覆盖安装
    // 后 access group 变、证书全丢。同步镜像进 LCKeychain
    // 三路（索引 + 每张一份），任一存活恢复并回写钥匙串。
    private static let indexAccount = "certsign.index"
    private static func mirrorAccount(_ id: String) -> String {
        "certsign.cert.\(id)"
    }

    private static func mirroredIDs() -> [String] {
        guard let data = LCKeychain.read(account: indexAccount),
              let ids = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return ids
    }

    private static func writeIndex(_ ids: [String]) {
        if let data = try? JSONEncoder().encode(ids) {
            LCKeychain.write(data, account: indexAccount)
        }
    }

    static func loadAll() -> [LCCertSignCertificate] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var byID: [String: Data] = [:]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let items = result as? [[String: Any]] {
            for item in items {
                if let account = item[kSecAttrAccount as String] as? String,
                   let data = item[kSecValueData as String] as? Data {
                    byID[account] = data
                }
            }
        }
        for id in mirroredIDs() where byID[id] == nil {
            if let data = LCKeychain.read(account: mirrorAccount(id)) {
                byID[id] = data
            }
        }
        // 任一存活即回写其余：钥匙串有的补镜像，镜像有的补钥匙串。
        var ids = mirroredIDs()
        for (id, data) in byID {
            if LCKeychain.read(account: mirrorAccount(id)) != data {
                LCKeychain.write(data, account: mirrorAccount(id))
            }
            if !ids.contains(id) { ids.append(id) }
            let q: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: id,
            ]
            SecItemDelete(q as CFDictionary)
            var add = q
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(add as CFDictionary, nil)
        }
        if ids != mirroredIDs() { writeIndex(ids) }
        return byID.compactMap { account, data in
            guard let stored = try? JSONDecoder().decode(Stored.self, from: data),
                  let p12 = Data(base64Encoded: stored.p12Base64),
                  let provision = Data(base64Encoded: stored.provisionBase64) else {
                return nil
            }
            return LCCertSignCertificate(
                id: account,
                name: stored.name,
                teamName: stored.teamName,
                teamIdentifier: stored.teamIdentifier,
                provisionName: stored.provisionName,
                provisionBundleID: stored.provisionBundleID,
                provisionExpiry: stored.provisionExpiry.map { Date(timeIntervalSince1970: $0) },
                certExpiry: stored.certExpiry.map { Date(timeIntervalSince1970: $0) },
                p12Data: p12,
                provisionData: provision,
                password: stored.password
            )
        }.sorted { $0.name < $1.name }
    }

    @discardableResult
    static func save(_ cert: LCCertSignCertificate) -> Bool {
        let stored = Stored(
            name: cert.name,
            teamName: cert.teamName,
            teamIdentifier: cert.teamIdentifier,
            provisionName: cert.provisionName,
            provisionBundleID: cert.provisionBundleID,
            provisionExpiry: cert.provisionExpiry?.timeIntervalSince1970,
            certExpiry: cert.certExpiry?.timeIntervalSince1970,
            p12Base64: cert.p12Data.base64EncodedString(),
            provisionBase64: cert.provisionData.base64EncodedString(),
            password: cert.password
        )
        guard let data = try? JSONEncoder().encode(stored) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: cert.id,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let keychainOK = SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        LCKeychain.write(data, account: mirrorAccount(cert.id))
        var ids = mirroredIDs()
        if !ids.contains(cert.id) {
            ids.append(cert.id)
            writeIndex(ids)
        }
        return keychainOK
            || LCKeychain.read(account: mirrorAccount(cert.id)) == data
    }

    static func delete(id: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
        SecItemDelete(query as CFDictionary)
        LCKeychain.delete(account: mirrorAccount(id))
        writeIndex(mirroredIDs().filter { $0 != id })
    }
}

// MARK: - mobileprovision parsing (host side, display only)

enum LCCertSignProvision {
    struct Info {
        var name: String
        var teamName: String
        var teamIdentifier: String
        var bundleID: String
        var expiry: Date?
        // Custom v34: full detail for 证书详情.
        var uuid: String = ""
        var creationDate: Date? = nil
        var platform: [String] = []
        var entitlements: [String: Any] = [:]
        var provisionedDevices: [String] = []
        var appIDName: String = ""
    }

    static func parse(_ data: Data) -> Info? {
        // CMS-signed plist: the XML plist sits inside the blob.
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else {
            return nil
        }
        let plistData = data[start.lowerBound..<end.upperBound]
        guard let object = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
              let dict = object as? [String: Any] else {
            return nil
        }
        let entitlements = dict["Entitlements"] as? [String: Any] ?? [:]
        var bundleID = ""
        if let appID = entitlements["application-identifier"] as? String,
           let dot = appID.firstIndex(of: ".") {
            bundleID = String(appID[appID.index(after: dot)...])
        }
        return Info(
            name: dict["Name"] as? String ?? "",
            teamName: dict["TeamName"] as? String ?? "",
            teamIdentifier: (dict["TeamIdentifier"] as? [String])?.first ?? "",
            bundleID: bundleID,
            expiry: dict["ExpirationDate"] as? Date,
            uuid: dict["UUID"] as? String ?? "",
            creationDate: dict["CreationDate"] as? Date,
            platform: dict["Platform"] as? [String] ?? [],
            entitlements: entitlements,
            provisionedDevices: dict["ProvisionedDevices"] as? [String] ?? [],
            appIDName: dict["AppIDName"] as? String ?? ""
        )
    }
}

// MARK: - IPA Info.plist peek (central directory, no full unzip)

enum LCCertSignIPAPeek {
    struct Info {
        var appName: String
        var bundleID: String
        var version: String
        // Custom v33: PlugIns/*.appex count (ID-install prompt).
        var extensionCount: Int = 0
    }

    static func peek(_ url: URL) -> Info? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 22 else { return nil }

        // End of central directory record (last 64KB + 22).
        let tailLength = min(fileSize, 65557)
        try? handle.seek(toOffset: fileSize - tailLength)
        guard let tail = try? handle.read(upToCount: Int(tailLength)), tail.count >= 22 else { return nil }
        var eocdOffset: Int? = nil
        var i = tail.count - 22
        while i >= 0 {
            if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset else { return nil }
        func u16(_ offset: Int) -> Int { Int(tail[offset]) | (Int(tail[offset + 1]) << 8) }
        func u32(_ offset: Int) -> UInt64 {
            UInt64(tail[offset]) | (UInt64(tail[offset + 1]) << 8) |
            (UInt64(tail[offset + 2]) << 16) | (UInt64(tail[offset + 3]) << 24)
        }
        let entryCount = u16(eocd + 10)
        let cdOffset = u32(eocd + 16)
        guard entryCount > 0, cdOffset < fileSize else { return nil }

        try? handle.seek(toOffset: cdOffset)
        guard let cd = try? handle.read(upToCount: Int(min(fileSize - cdOffset, 16 * 1024 * 1024))) else { return nil }
        func cdU16(_ offset: Int) -> Int { Int(cd[offset]) | (Int(cd[offset + 1]) << 8) }
        func cdU32(_ offset: Int) -> UInt64 {
            UInt64(cd[offset]) | (UInt64(cd[offset + 1]) << 8) |
            (UInt64(cd[offset + 2]) << 16) | (UInt64(cd[offset + 3]) << 24)
        }

        var pos = 0
        var extensionNames = Set<String>()
        var found: (method: Int, compressed: UInt64, uncompressed: UInt64, localOffset: UInt64)? = nil
        for _ in 0..<entryCount {
            guard pos + 46 <= cd.count,
                  cd[pos] == 0x50, cd[pos + 1] == 0x4B, cd[pos + 2] == 0x01, cd[pos + 3] == 0x02 else { break }
            let method = cdU16(pos + 10)
            let compressed = cdU32(pos + 20)
            let uncompressed = cdU32(pos + 24)
            let nameLength = cdU16(pos + 28)
            let extraLength = cdU16(pos + 30)
            let commentLength = cdU16(pos + 32)
            let localOffset = cdU32(pos + 42)
            let nameStart = pos + 46
            guard nameStart + nameLength <= cd.count else { break }
            let name = String(decoding: cd[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            // Payload/<App>.app/Info.plist exactly (not nested).
            let parts = name.split(separator: "/")
            if parts.count == 3, parts[0] == "Payload",
               parts[1].hasSuffix(".app"), parts[2] == "Info.plist" {
                found = (method, compressed, uncompressed, localOffset)
            }
            // Custom v33: count Payload/<App>.app/PlugIns/<X>.appex
            if parts.count >= 5, parts[0] == "Payload",
               parts[1].hasSuffix(".app"), parts[2] == "PlugIns",
               parts[3].hasSuffix(".appex") {
                extensionNames.insert(String(parts[3]))
            }
            pos = nameStart + nameLength + extraLength + commentLength
        }
        guard let entry = found, entry.uncompressed > 0, entry.uncompressed < 4 * 1024 * 1024 else { return nil }

        try? handle.seek(toOffset: entry.localOffset)
        guard let local = try? handle.read(upToCount: 30), local.count == 30,
              local[0] == 0x50, local[1] == 0x4B, local[2] == 0x03, local[3] == 0x04 else { return nil }
        let localName = Int(local[26]) | (Int(local[27]) << 8)
        let localExtra = Int(local[28]) | (Int(local[29]) << 8)
        try? handle.seek(toOffset: entry.localOffset + 30 + UInt64(localName + localExtra))
        guard let payload = try? handle.read(upToCount: Int(entry.compressed)),
              payload.count == Int(entry.compressed) else { return nil }

        let plistData: Data?
        if entry.method == 0 {
            plistData = payload
        } else if entry.method == 8 {
            plistData = inflate(payload, expected: Int(entry.uncompressed))
        } else {
            plistData = nil
        }
        guard let plistData,
              let object = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
              let dict = object as? [String: Any] else { return nil }
        return Info(
            appName: (dict["CFBundleDisplayName"] as? String) ?? (dict["CFBundleName"] as? String) ?? "",
            bundleID: dict["CFBundleIdentifier"] as? String ?? "",
            version: dict["CFBundleShortVersionString"] as? String ?? "",
            extensionCount: extensionNames.count
        )
    }

    private static func inflate(_ data: Data, expected: Int) -> Data? {
        var output = Data(count: expected)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_decode_buffer(dstBase, expected, srcBase, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expected else { return nil }
        return output
    }
}

// MARK: - App icon extraction (Custom V5, loose PNG only)
//
// 项目/应用 rows show the real app icon when the IPA ships a
// loose icon PNG in the .app root (AppIcon*.png or the names
// declared in Info.plist CFBundleIcons). V3/V4 rendered icons
// through the private IconServices generateIcon path on a
// scratch bundle; that hard-crashed the app on device (the
// @try/@catch wrapper cannot catch a hard crash / OOM inside
// IconServices), so V5 removes IconServices from cert icons
// entirely: no Assets.car, no scratch .app, no temp bundle.
// Apps with asset-catalog-only icons keep the letter tile.
//
// Safety rules (icon extraction must never crash the tab):
//   - runs only on a background serial queue, never main;
//   - reads only the zip central directory + Info.plist
//     (<=1MB) + candidate root PNG entries (<=2MB each,
//     at most 8 candidates), never the whole IPA into RAM;
//   - validates PNG signature, decodes with UIImage, caps
//     pixel dimensions, downscales to <=180px, caches PNG;
//   - .failed marker written BEFORE the attempt, removed on
//     success, so a bad IPA is never retried.

enum LCCertSignIconExtractor {
    private static let maxEntryBytes: UInt64 = 2 * 1024 * 1024
    private static let maxPlistBytes: UInt64 = 1024 * 1024
    private static let maxCandidates = 8
    private static let maxCacheBytes = 2 * 1024 * 1024

    private struct Entry {
        var name: String          // file name inside .app root
        var method: Int
        var compressed: UInt64
        var uncompressed: UInt64
        var localOffset: UInt64
    }

    /// Extract + cache the loose icon PNG from an IPA.
    /// Background queue only. False = keep the letter tile.
    @discardableResult
    static func extractIcon(from ipa: URL, to cacheURL: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: ipa) else { return false }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 22 else { return false }

        // End of central directory (last 64KB + 22).
        let tailLength = min(fileSize, 65557)
        try? handle.seek(toOffset: fileSize - tailLength)
        guard let tail = try? handle.read(upToCount: Int(tailLength)),
              tail.count >= 22 else { return false }
        var eocdOffset: Int? = nil
        var i = tail.count - 22
        while i >= 0 {
            if tail[i] == 0x50, tail[i + 1] == 0x4B,
               tail[i + 2] == 0x05, tail[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset, eocd + 22 <= tail.count else { return false }
        func u16(_ o: Int) -> Int { Int(tail[o]) | (Int(tail[o + 1]) << 8) }
        func u32(_ o: Int) -> UInt64 {
            UInt64(tail[o]) | (UInt64(tail[o + 1]) << 8) |
            (UInt64(tail[o + 2]) << 16) | (UInt64(tail[o + 3]) << 24)
        }
        let entryCount = u16(eocd + 10)
        let cdOffset = u32(eocd + 16)
        let cdSize = u32(eocd + 12)
        guard entryCount > 0, entryCount != 0xFFFF,
              cdOffset < fileSize, cdSize > 0,
              cdSize <= 32 * 1024 * 1024,
              cdOffset + cdSize <= fileSize else { return false }
        try? handle.seek(toOffset: cdOffset)
        guard let cd = try? handle.read(upToCount: Int(cdSize)),
              cd.count == Int(cdSize) else { return false }
        func cdU16(_ o: Int) -> Int { Int(cd[o]) | (Int(cd[o + 1]) << 8) }
        func cdU32(_ o: Int) -> UInt64 {
            UInt64(cd[o]) | (UInt64(cd[o + 1]) << 8) |
            (UInt64(cd[o + 2]) << 16) | (UInt64(cd[o + 3]) << 24)
        }

        var appName: String? = nil
        var plistEntry: Entry? = nil
        var pngEntries: [Entry] = []
        var pos = 0
        for _ in 0..<entryCount {
            guard pos + 46 <= cd.count,
                  cd[pos] == 0x50, cd[pos + 1] == 0x4B,
                  cd[pos + 2] == 0x01, cd[pos + 3] == 0x02 else { break }
            let method = cdU16(pos + 10)
            let compressed = cdU32(pos + 20)
            let uncompressed = cdU32(pos + 24)
            let nameLength = cdU16(pos + 28)
            let extraLength = cdU16(pos + 30)
            let commentLength = cdU16(pos + 32)
            let localOffset = cdU32(pos + 42)
            let nameStart = pos + 46
            guard nameStart + nameLength <= cd.count else { break }
            let name = String(decoding: cd[nameStart..<(nameStart + nameLength)],
                              as: UTF8.self)
            pos = nameStart + nameLength + extraLength + commentLength
            guard method == 0 || method == 8,
                  compressed != 0xFFFF_FFFF, uncompressed != 0xFFFF_FFFF,
                  localOffset != 0xFFFF_FFFF, localOffset < fileSize else { continue }
            let parts = name.split(separator: "/").map(String.init)
            guard parts.count == 3, parts[0] == "Payload",
                  parts[1].hasSuffix(".app") else { continue }
            if appName == nil { appName = parts[1] }
            guard parts[1] == appName else { continue }
            let file = parts[2]
            let entry = Entry(name: file, method: method,
                              compressed: compressed,
                              uncompressed: uncompressed,
                              localOffset: localOffset)
            if file == "Info.plist" {
                if uncompressed > 0, uncompressed <= maxPlistBytes,
                   compressed <= maxPlistBytes {
                    plistEntry = entry
                }
            } else if file.lowercased().hasSuffix(".png"),
                      uncompressed > 0, uncompressed <= maxEntryBytes,
                      compressed > 0, compressed <= maxEntryBytes {
                pngEntries.append(entry)
            }
        }
        guard !pngEntries.isEmpty else { return false }

        // Declared icon names first, then any *icon*.png.
        var declared: [String] = []
        if let plistEntry, let data = readEntry(handle, plistEntry),
           let object = try? PropertyListSerialization.propertyList(
               from: data, options: [], format: nil),
           let plist = object as? [String: Any] {
            declared = declaredIconNames(plist).map { $0.lowercased() }
        }
        func isDeclared(_ entry: Entry) -> Bool {
            let base = (entry.name as NSString)
                .deletingPathExtension.lowercased()
            return declared.contains {
                base == $0 || base.hasPrefix($0 + "@")
                    || base.hasPrefix($0 + "~")
            }
        }
        var candidates = pngEntries.filter(isDeclared)
        if candidates.isEmpty {
            candidates = pngEntries.filter {
                $0.name.lowercased().contains("icon")
            }
        }
        // Largest first (best resolution), capped count.
        candidates.sort { $0.uncompressed > $1.uncompressed }
        candidates = Array(candidates.prefix(maxCandidates))
        guard !candidates.isEmpty else { return false }

        for entry in candidates {
            guard let data = readEntry(handle, entry),
                  isPNG(data),
                  let image = UIImage(data: data) else { continue }
            let px = pixelSize(image)
            guard px.width >= 60, px.height >= 60,
                  px.width <= 2048, px.height <= 2048 else { continue }
            guard let png = downscaled(image).pngData(),
                  png.count <= maxCacheBytes else { continue }
            try? FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            return (try? png.write(to: cacheURL, options: .atomic)) != nil
        }
        return false
    }

    /// Read one zip entry (size already capped by caller).
    private static func readEntry(_ handle: FileHandle,
                                  _ entry: Entry) -> Data? {
        try? handle.seek(toOffset: entry.localOffset)
        guard let local = try? handle.read(upToCount: 30),
              local.count == 30,
              local[0] == 0x50, local[1] == 0x4B,
              local[2] == 0x03, local[3] == 0x04 else { return nil }
        let localName = Int(local[26]) | (Int(local[27]) << 8)
        let localExtra = Int(local[28]) | (Int(local[29]) << 8)
        try? handle.seek(toOffset: entry.localOffset + 30
                         + UInt64(localName + localExtra))
        // Chunked read so a lying header cannot force one huge
        // allocation; total is capped by entry.compressed.
        var payload = Data()
        payload.reserveCapacity(Int(entry.compressed))
        var remaining = Int(entry.compressed)
        while remaining > 0 {
            guard let chunk = try? handle.read(
                      upToCount: min(remaining, 256 * 1024)),
                  !chunk.isEmpty else { return nil }
            payload.append(chunk)
            remaining -= chunk.count
        }
        if entry.method == 0 {
            return payload.count == Int(entry.uncompressed)
                ? payload : nil
        }
        return inflate(payload, expected: Int(entry.uncompressed))
    }

    private static func isPNG(_ data: Data) -> Bool {
        // Standard PNG signature; CgBI-optimized PNGs keep it too.
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47,
                                  0x0D, 0x0A, 0x1A, 0x0A]
        return data.count > signature.count
            && Array(data.prefix(signature.count)) == signature
    }

    private static func declaredIconNames(_ plist: [String: Any]) -> [String] {
        var names: [String] = []
        if let icons = plist["CFBundleIcons"] as? [String: Any],
           let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
           let files = primary["CFBundleIconFiles"] as? [String] {
            names += files
        }
        if let files = plist["CFBundleIconFiles"] as? [String] {
            names += files
        }
        if let file = plist["CFBundleIconFile"] as? String {
            names.append(file)
        }
        return names.map {
            $0.hasSuffix(".png") ? String($0.dropLast(4)) : $0
        }
    }

    private static func pixelSize(_ image: UIImage) -> (width: Int, height: Int) {
        if let cg = image.cgImage {
            return (cg.width, cg.height)
        }
        return (Int(image.size.width * image.scale),
                Int(image.size.height * image.scale))
    }

    /// Downscale to at most 180px on the longest side.
    private static func downscaled(_ image: UIImage) -> UIImage {
        let px = pixelSize(image)
        let longest = max(px.width, px.height)
        guard longest > 180, px.width > 0, px.height > 0 else { return image }
        let ratio = 180.0 / Double(longest)
        let size = CGSize(width: Double(px.width) * ratio,
                          height: Double(px.height) * ratio)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    private static func inflate(_ data: Data, expected: Int) -> Data? {
        guard expected > 0 else { return nil }
        var output = Data(count: expected)
        let written = output.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.baseAddress?
                        .assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?
                        .assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_decode_buffer(
                    dstBase, expected, srcBase, data.count,
                    nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expected else { return nil }
        return output
    }
}

// MARK: - Persistent projects / outputs (Custom v33)
//
// LCSign-style layout: 项目 (imported IPAs, kept across launches,
// multiple at once) -> 项目详情 (edit / inject / config / sign)
// -> 应用 (signed or config-only outputs, kept) -> install to
// desktop or container, share/export, delete. 设置 holds the
// certificate import/manage/detail. Floating pill switches the
// three sections, mirroring the container tab's floating buttons.

struct LCCertSignProject: Identifiable, Codable {
    var id: String
    var fileName: String
    var appName: String
    var bundleID: String
    var version: String
    var addedAt: TimeInterval
    // Edits / config (persisted per project)
    var editName: String = ""
    var editBundleID: String = ""
    var outputTIPA: Bool = false
    var plugins: [String] = []
    var fileAccess: Bool = false
    var removeJump: Bool = false
    var directInject: Bool = true
    var removeWatch: Bool = false
    var removeEmbedded: Bool = false
    var newPluginFirst: Bool = false
    var gameMode: Bool = false
    var minOS: String = ""
    var fixWhiteIcon: Bool = false
    var fixDarkIcon: Bool = false
    var fixFileImport: Bool = false
    var entitlementsFile: String = ""
    var certID: String? = nil
}

struct LCCertSignOutput: Identifiable, Codable {
    var id: String
    var fileName: String
    var appName: String
    var bundleID: String
    var version: String
    var createdAt: TimeInterval
    var certName: String  // "" = 仅修改配置（不签名）
    var sourceProjectID: String
}

enum LCCertSignStore {
    static var root: URL {
        LCPath.docPath.appendingPathComponent("CertSign", isDirectory: true)
    }
    static var projectsDir: URL { root.appendingPathComponent("Projects", isDirectory: true) }
    static var outputsDir: URL { root.appendingPathComponent("Outputs", isDirectory: true) }

    static func projectDir(_ id: String) -> URL {
        projectsDir.appendingPathComponent(id, isDirectory: true)
    }
    static func projectIPA(_ project: LCCertSignProject) -> URL {
        projectDir(project.id).appendingPathComponent(project.fileName)
    }
    static func projectPluginsDir(_ id: String) -> URL {
        projectDir(id).appendingPathComponent("Plugins", isDirectory: true)
    }
    static func outputURL(_ output: LCCertSignOutput) -> URL {
        outputsDir.appendingPathComponent(output.fileName)
    }
    // Custom V3: cached real app icons.
    static func projectIconURL(_ project: LCCertSignProject) -> URL {
        projectDir(project.id).appendingPathComponent("icon.png")
    }
    static func outputIconURL(_ output: LCCertSignOutput) -> URL {
        outputsDir.appendingPathComponent("\(output.id)-icon.png")
    }

    static func loadProjects() -> [LCCertSignProject] {
        loadMetas(in: projectsDir, metaName: "meta.json")
            .sorted { $0.addedAt > $1.addedAt }
    }
    static func loadOutputs() -> [LCCertSignOutput] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: outputsDir, includingPropertiesForKeys: nil) else { return [] }
        return items.filter { $0.pathExtension == "json" }
            .compactMap { url -> LCCertSignOutput? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(LCCertSignOutput.self, from: data)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }
    private static func loadMetas(in dir: URL, metaName: String) -> [LCCertSignProject] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return [] }
        return items.compactMap { sub -> LCCertSignProject? in
            let meta = sub.appendingPathComponent(metaName)
            guard let data = try? Data(contentsOf: meta) else { return nil }
            return try? JSONDecoder().decode(LCCertSignProject.self, from: data)
        }
    }
    static func saveProject(_ project: LCCertSignProject) {
        let dir = projectDir(project.id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(project) {
            try? data.write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
        }
    }
    static func saveOutput(_ output: LCCertSignOutput) {
        try? FileManager.default.createDirectory(at: outputsDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(output) {
            try? data.write(to: outputsDir.appendingPathComponent("\(output.id).json"), options: .atomic)
        }
    }
    static func deleteProject(_ project: LCCertSignProject) {
        try? FileManager.default.removeItem(at: projectDir(project.id))
    }
    static func deleteOutput(_ output: LCCertSignOutput) {
        try? FileManager.default.removeItem(at: outputURL(output))
        try? FileManager.default.removeItem(at: outputIconURL(output))
        try? FileManager.default.removeItem(
            at: URL(fileURLWithPath: outputIconURL(output).path + ".failed"))
        try? FileManager.default.removeItem(at: outputsDir.appendingPathComponent("\(output.id).json"))
    }
    static func fileSizeText(_ url: URL) -> String {
        guard let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value else {
            return ""
        }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

// MARK: - Model

@MainActor
final class LCCertSignModel: ObservableObject {
    enum Section: String, CaseIterable {
        case projects = "项目"
        case apps = "应用"
        case settings = "设置"
        var icon: String {
            switch self {
            case .projects: return "shippingbox"
            case .apps: return "square.grid.2x2"
            case .settings: return "gearshape"
            }
        }
    }

    @Published var section: Section = .projects
    @Published var certificates: [LCCertSignCertificate] = []
    @Published var projects: [LCCertSignProject] = []
    @Published var outputs: [LCCertSignOutput] = []
    @Published var stage: String? = nil
    @Published var resultMessage: String? = nil
    // 缝合怪 V56: 装桌面控制台小窗状态（与 ID 签名共用
    // SigningConsoleCard，状态走 AutoSignManager 控制台字段）。
    @Published var consoleModal: CustomModalType? = nil
    private var pendingConsoleOutput: LCCertSignOutput? = nil
    /// 控制台「导出已签名 IPA」回调用（导出仍走「应用」原分享路径）。
    var pendingConsoleOutputForExport: LCCertSignOutput? { pendingConsoleOutput }
    // Custom v34: DEB 自动附加 toggle + copy toast.
    @Published var debAutoAttach: Bool = UserDefaults.standard.object(forKey: "LCCertSignDebAutoAttach") as? Bool ?? true {
        didSet { UserDefaults.standard.set(debAutoAttach, forKey: "LCCertSignDebAutoAttach") }
    }
    @Published var debPlugins: [LCCertSignDebPlugin] = []
    // Custom v34: global 签名配置 (defaults for new projects).
    @Published var globalCompression: String = {
        // Custom v35: 最高 removed; migrate stored value.
        let stored = UserDefaults.standard.string(forKey: "LCCertSignCompression") ?? "快速"
        return stored == "标准" ? "标准" : "快速"
    }() {
        didSet { UserDefaults.standard.set(globalCompression, forKey: "LCCertSignCompression") }
    }
    @Published var globalInstallAfterSign: Bool = UserDefaults.standard.bool(forKey: "LCCertSignInstallAfterSign") {
        didSet { UserDefaults.standard.set(globalInstallAfterSign, forKey: "LCCertSignInstallAfterSign") }
    }
    @Published var globalInjectExtensions: Bool = UserDefaults.standard.bool(forKey: "LCCertSignInjectExtensions") {
        didSet { UserDefaults.standard.set(globalInjectExtensions, forKey: "LCCertSignInjectExtensions") }
    }
    @Published var globalInjectMethod: String = UserDefaults.standard.string(forKey: "LCCertSignInjectMethod") ?? "@executable_path" {
        didSet { UserDefaults.standard.set(globalInjectMethod, forKey: "LCCertSignInjectMethod") }
    }
    @Published var globalInjectFolder: String = UserDefaults.standard.string(forKey: "LCCertSignInjectFolder") ?? "Frameworks" {
        didSet { UserDefaults.standard.set(globalInjectFolder, forKey: "LCCertSignInjectFolder") }
    }
    @Published var globalRemoveJump: Bool = UserDefaults.standard.bool(forKey: "LCCertSignDefaultRemoveJump") {
        didSet { UserDefaults.standard.set(globalRemoveJump, forKey: "LCCertSignDefaultRemoveJump") }
    }
    @Published var globalFixWhiteIcon: Bool = UserDefaults.standard.bool(forKey: "LCCertSignDefaultFixWhite") {
        didSet { UserDefaults.standard.set(globalFixWhiteIcon, forKey: "LCCertSignDefaultFixWhite") }
    }
    @Published var globalFixDarkIcon: Bool = UserDefaults.standard.bool(forKey: "LCCertSignDefaultFixDark") {
        didSet { UserDefaults.standard.set(globalFixDarkIcon, forKey: "LCCertSignDefaultFixDark") }
    }
    @Published var globalDeleteAfterInstall: Bool = UserDefaults.standard.bool(forKey: "LCCertSignDeleteAfterInstall") {
        didSet { UserDefaults.standard.set(globalDeleteAfterInstall, forKey: "LCCertSignDeleteAfterInstall") }
    }
    @Published var toast: String? = nil
    // Custom V3: bumped when an icon cache lands, rows reload.
    @Published var iconVersion: Int = 0

    func showToast(_ text: String) {
        toast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if self.toast == text { self.toast = nil }
        }
    }

    var isBusy: Bool { stage != nil }

    func reloadAll() {
        certificates = LCCertSignKeychain.loadAll()
        // V5: only publish when the id set actually changed, so
        // repeated reloadAll() (onAppear + deep-link) cannot
        // flicker the project count/list.
        let loadedProjects = LCCertSignStore.loadProjects()
        if loadedProjects.map(\.id) != projects.map(\.id) {
            projects = loadedProjects
        }
        let loadedOutputs = LCCertSignStore.loadOutputs()
        if loadedOutputs.map(\.id) != outputs.map(\.id) {
            outputs = loadedOutputs
        }
        debPlugins = LCCertSignDebStore.loadAll()
        adoptV53ProjectsIfNeeded()
        adoptStoreInboxIfNeeded()
        adoptLegacyProjectIfNeeded()
        ensureIcons()
    }

    // Custom V5: one icon backfill pass at a time, entirely
    // on a background serial queue. Marker is versioned
    // (.failed-v5) so V4 crash markers do not block the new
    // loose-PNG extractor from trying once.
    private var iconJobsInFlight = false

    /// Backfill loose-PNG icons for projects/outputs that have
    /// none cached yet. The .failed-v5 marker is written
    /// BEFORE each attempt and removed on success, so a bad
    /// IPA is never retried. Nothing here runs on the main
    /// thread except the final iconVersion bump.
    func ensureIcons() {
        guard !iconJobsInFlight else { return }
        let fm = FileManager.default
        func needsIcon(_ cache: URL) -> Bool {
            // Drop stale V4 markers; V5 method gets one try.
            try? fm.removeItem(atPath: cache.path + ".failed")
            if fm.fileExists(atPath: cache.path + ".failed-v5") {
                return false
            }
            guard fm.fileExists(atPath: cache.path) else { return true }
            let size = ((try? fm.attributesOfItem(atPath: cache.path))?[.size]
                as? NSNumber)?.intValue ?? 0
            return size <= 0 || size > 2 * 1024 * 1024
        }
        var jobs: [(ipa: URL, cache: URL)] = []
        for project in LCCertSignStore.loadProjects() {
            let cache = LCCertSignStore.projectIconURL(project)
            if needsIcon(cache) {
                jobs.append((LCCertSignStore.projectIPA(project), cache))
            }
        }
        for output in LCCertSignStore.loadOutputs() {
            let cache = LCCertSignStore.outputIconURL(output)
            if needsIcon(cache) {
                jobs.append((LCCertSignStore.outputURL(output), cache))
            }
        }
        guard !jobs.isEmpty else { return }
        iconJobsInFlight = true
        Task.detached(priority: .utility) { [weak self] in
            var landed = false
            for job in jobs {
                let marker = URL(
                    fileURLWithPath: job.cache.path + ".failed-v5")
                try? FileManager.default.createDirectory(
                    at: marker.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try? Data().write(to: marker)
                let ok = LCCertSignIconExtractor.extractIcon(
                    from: job.ipa, to: job.cache)
                if ok {
                    try? FileManager.default.removeItem(at: marker)
                    landed = true
                }
            }
            // Clean V3/V4 scratch leftovers once.
            try? FileManager.default.removeItem(
                at: LCPath.docPath.appendingPathComponent(
                    "CertSignIconTmp", isDirectory: true))
            await MainActor.run {
                guard let self else { return }
                self.iconJobsInFlight = false
                if landed { self.iconVersion += 1 }
            }
        }
    }

    func reloadCertificates() {
        certificates = LCCertSignKeychain.loadAll()
    }

    /// Import an IPA file as a persistent project (copy in).
    @discardableResult
    func importProject(from url: URL) -> LCCertSignProject? {
        let fm = FileManager.default
        let id = UUID().uuidString
        let dir = LCCertSignStore.projectDir(id)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let destination = dir.appendingPathComponent(url.lastPathComponent)
            try fm.copyItem(at: url, to: destination)
            let info = LCCertSignIPAPeek.peek(destination)
            var project = LCCertSignProject(
                id: id,
                fileName: url.lastPathComponent,
                appName: info?.appName ?? url.deletingPathExtension().lastPathComponent,
                bundleID: info?.bundleID ?? "",
                version: info?.version ?? "",
                addedAt: Date().timeIntervalSince1970
            )
            project.editName = project.appName
            project.editBundleID = project.bundleID
            project.removeJump = globalRemoveJump
            project.fixWhiteIcon = globalFixWhiteIcon
            project.fixDarkIcon = globalFixDarkIcon
            if certificates.count == 1 {
                project.certID = certificates[0].id
            }
            LCCertSignStore.saveProject(project)
            if debAutoAttach {
                attachDebPlugins(to: &project)
                LCCertSignStore.saveProject(project)
            }
            projects = LCCertSignStore.loadProjects()
            ensureIcons()
            return project
        } catch {
            resultMessage = "导入失败：\(error.localizedDescription)"
            return nil
        }
    }

    // MARK: DEB 自动附加 (Custom v34)

    /// Copy matching deb dylibs into the project plugin list.
    func attachDebPlugins(to project: inout LCCertSignProject) {
        let fm = FileManager.default
        for deb in LCCertSignDebStore.loadAll() where deb.matches(bundleID: project.bundleID) {
            let source = LCCertSignDebStore.dylibURL(deb)
            guard fm.fileExists(atPath: source.path),
                  !project.plugins.contains(deb.dylibName) else { continue }
            let dir = LCCertSignStore.projectPluginsDir(project.id)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let destination = dir.appendingPathComponent(deb.dylibName)
            try? fm.removeItem(at: destination)
            if (try? fm.copyItem(at: source, to: destination)) != nil {
                project.plugins.append(deb.dylibName)
            }
        }
    }

    func importDeb(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let imported = try LCCertSignDebStore.importDeb(at: url)
            debPlugins = LCCertSignDebStore.loadAll()
            var attached = 0
            if debAutoAttach {
                for var project in projects {
                    let before = project.plugins.count
                    attachDebPlugins(to: &project)
                    if project.plugins.count > before {
                        attached += 1
                        updateProject(project)
                    }
                }
            }
            resultMessage = "DEB 导入完成：\(imported.map { $0.dylibName }.joined(separator: "、"))"
                + (attached > 0 ? "，已自动附加到 \(attached) 个项目" : "")
        } catch {
            resultMessage = "DEB 导入失败：\(error.localizedDescription)"
        }
    }

    func deleteDebPlugin(_ deb: LCCertSignDebPlugin) {
        LCCertSignDebStore.delete(deb)
        debPlugins = LCCertSignDebStore.loadAll()
    }

    /// Store hand-over: every IPA in Documents/CertSignInbox
    /// becomes a project (moved in, kept).
    func adoptStoreInboxIfNeeded() {
        let inbox = LCPath.docPath.appendingPathComponent("CertSignInbox", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: nil), !items.isEmpty else { return }
        for item in items where ["ipa", "tipa"].contains(item.pathExtension.lowercased()) {
            if importProject(from: item) != nil {
                try? FileManager.default.removeItem(at: item)
            }
        }
        section = .projects
    }

    /// V53 简化版待签项目（Documents/LCCertSignProjects +
    /// UserDefaults 表）收编为 V19 项目，源「移到 p12」也落
    /// 那里；收编后清表删副本，不重复导入。
    func adoptV53ProjectsIfNeeded() {
        let paths = UserDefaults.standard.stringArray(
            forKey: "LCCertSignProjects") ?? []
        guard !paths.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: "LCCertSignProjects")
        var adopted = false
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else { continue }
            if importProject(from: url) != nil {
                try? FileManager.default.removeItem(at: url)
                adopted = true
            }
        }
        if adopted { section = .projects }
    }

    /// v32 kept a single project in CertSignProject/; adopt it.
    private func adoptLegacyProjectIfNeeded() {
        let legacy = LCPath.docPath.appendingPathComponent("CertSignProject", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: legacy, includingPropertiesForKeys: nil), !items.isEmpty else { return }
        for item in items where ["ipa", "tipa"].contains(item.pathExtension.lowercased()) {
            if importProject(from: item) != nil {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    func updateProject(_ project: LCCertSignProject) {
        LCCertSignStore.saveProject(project)
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        }
    }

    func deleteProject(_ project: LCCertSignProject) {
        LCCertSignStore.deleteProject(project)
        projects = LCCertSignStore.loadProjects()
    }

    func deleteOutput(_ output: LCCertSignOutput) {
        LCCertSignStore.deleteOutput(output)
        outputs = LCCertSignStore.loadOutputs()
    }

    // MARK: Sign / package

    /// 修改并打包：现底引擎（解包/配置/注入/ZSign/打包），
    /// 结果保留在「应用」。Returns true on success.
    func package(project: LCCertSignProject) async -> Bool {
        guard !isBusy else { return false }
        let projectURL = LCCertSignStore.projectIPA(project)
        let fm = FileManager.default
        guard fm.fileExists(atPath: projectURL.path) else {
            resultMessage = "项目文件不存在，可能已被删除"
            return false
        }
        if let size = ((try? fm.attributesOfItem(atPath: projectURL.path))?[.size] as? NSNumber)?.int64Value,
           let available = try? projectURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
               .volumeAvailableCapacityForImportantUsage,
           available < size * 3 {
            resultMessage = "存储空间不足：签名大约需要 IPA 大小的 3 倍可用空间"
            return false
        }
        let cert = certificates.first { $0.id == project.certID }
        let ext = project.outputTIPA ? "tipa" : "ipa"
        let base = projectURL.deletingPathExtension().lastPathComponent
        let outputName = "\(base)-signed.\(ext)"

        stage = "准备文件…"
        defer { stage = nil }

        // 插件文件（项目 Plugins/ + 可选 FileImportFix.dylib）
        var pluginURLs: [URL] = project.plugins.compactMap { name in
            let url = LCCertSignStore.projectPluginsDir(project.id)
                .appendingPathComponent(name)
            return fm.fileExists(atPath: url.path) ? url : nil
        }
        if project.fixFileImport,
           let fixURL = Bundle.main.url(forResource: "FileImportFix", withExtension: "dylib"),
           !pluginURLs.contains(where: { $0.lastPathComponent == "FileImportFix.dylib" }) {
            pluginURLs.append(fixURL)
        }
        let config = LCCertSignEngine.Config(
            appName: (!project.editName.isEmpty && project.editName != project.appName)
                ? project.editName : nil,
            bundleID: (!project.editBundleID.isEmpty && project.editBundleID != project.bundleID)
                ? project.editBundleID : nil,
            fileAccess: project.fileAccess,
            removeJump: project.removeJump,
            directInject: project.directInject,
            removeWatch: project.removeWatch,
            removeEmbedded: project.removeEmbedded,
            gameMode: project.gameMode,
            minOS: project.minOS,
            fixWhiteIcon: project.fixWhiteIcon,
            fixDarkIcon: project.fixDarkIcon,
            fixFileImport: project.fixFileImport,
            injectExtensions: globalInjectExtensions,
            injectMethod: globalInjectMethod,
            injectFolder: globalInjectFolder,
            compressionStandard: globalCompression == "标准")
        let certSnapshot = cert
        let stageCallback: @Sendable (String) -> Void = { [weak self] text in
            Task { @MainActor in self?.stage = text }
        }
        do {
            let packed = try await Task.detached(priority: .userInitiated) {
                try LCCertSignEngine.package(
                    ipaURL: projectURL,
                    outputName: outputName,
                    config: config,
                    plugins: pluginURLs,
                    cert: certSnapshot,
                    progress: stageCallback)
            }.value
            defer { try? fm.removeItem(at: packed.url) }
            // Keep in 应用 (persistent).
            try fm.createDirectory(at: LCCertSignStore.outputsDir, withIntermediateDirectories: true)
            let outputID = UUID().uuidString
            var keptName = outputName
            var keptURL = LCCertSignStore.outputsDir.appendingPathComponent(keptName)
            if fm.fileExists(atPath: keptURL.path) {
                let stamp = Int(Date().timeIntervalSince1970)
                keptName = "\(base)-signed-\(stamp).\(ext)"
                keptURL = LCCertSignStore.outputsDir.appendingPathComponent(keptName)
            }
            try fm.moveItem(at: packed.url, to: keptURL)
            let info = LCCertSignIPAPeek.peek(keptURL)
            let record = LCCertSignOutput(
                id: outputID,
                fileName: keptName,
                appName: info?.appName ?? project.editName,
                bundleID: packed.bundleID.isEmpty
                    ? (info?.bundleID ?? project.editBundleID) : packed.bundleID,
                version: info?.version ?? project.version,
                createdAt: Date().timeIntervalSince1970,
                certName: cert?.name ?? "",
                sourceProjectID: project.id
            )
            LCCertSignStore.saveOutput(record)
            outputs = LCCertSignStore.loadOutputs()
            section = .apps
            var message = cert == nil
                ? "修改完成，已放进「应用」。仅修改配置（不签名）装到桌面会被系统拒绝，装到容器没问题。"
                : "签名完成，已放进「应用」。"
            if !project.entitlementsFile.isEmpty, cert != nil {
                message += "\n注意：现签名引擎不支持自定义 Entitlements 合并，这次打包没有合并 \(project.entitlementsFile)。"
            }
            resultMessage = message
            if globalInstallAfterSign, cert != nil {
                await installOutputToDesktop(record)
            }
            return true
        } catch {
            resultMessage = "失败：\(error.localizedDescription)"
            return false
        }
    }

    // MARK: Output actions

    /// 装桌面（回环 AFC）：现底配对安装通道（已签好的包直接装，
    /// 不重签）。需要配对文件 + 回环/隧道在线。
    func installOutputToDesktop(_ output: LCCertSignOutput) async {
        await installOutputViaPairing(output, label: "回环 AFC")
    }

    /// 装桌面（免回环直连）：现底无经典配对直连 FFI，改走同一
    /// 配对安装通道（通道由现底按配对类型自动选）。
    func installOutputDirect(_ output: LCCertSignOutput) async {
        await installOutputViaPairing(output, label: "配对通道")
    }

    private func installOutputViaPairing(_ output: LCCertSignOutput, label: String) async {
        guard !isBusy else { return }
        // V57: 蜂窝先小窗提示确认走飞行流程，Wi-Fi 直接走。
        guard await LCCellularGuide.shared.prepareIfNeeded(
            action: "p12 证书签名安装到桌面") else {
            resultMessage = "已取消安装到桌面（蜂窝模式引导未完成）。"
            return
        }
        let url = LCCertSignStore.outputURL(output)
        guard FileManager.default.fileExists(atPath: url.path) else {
            resultMessage = "文件不存在，可能已被删除"
            return
        }
        guard let pairing = AutoSignManager.shared.pairingFile else {
            resultMessage = "安装到桌面失败：还没有配对文件。先到 ID 签名页完成配对。"
            return
        }
        stage = "安装到桌面（\(label)）…"
        defer { stage = nil }
        do {
            try await SideRemoteInstallerService.shared.installIPA(
                packageURL: url,
                bundleID: output.bundleID,
                pairingFile: pairing
            ) { [weak self] status, _ in
                Task { @MainActor in self?.stage = status }
            }
            resultMessage = "已安装到桌面：\(output.bundleID)"
            if globalDeleteAfterInstall {
                deleteOutput(output)
            }
        } catch {
            resultMessage = "安装到桌面失败：\(error.localizedDescription)（需要回环 VPN/隧道在线）"
        }
    }

    /// 装桌面（控制台）：控制台小窗 + 配对通道装机，与 ID
    /// 签名同一条装机调用（SideRemoteInstallerService），
    /// 飞行模式下回环/隧道在线即可装。
    @MainActor
    func installOutputConsole(_ output: LCCertSignOutput) {
        let url = LCCertSignStore.outputURL(output)
        guard FileManager.default.fileExists(atPath: url.path) else {
            resultMessage = "文件不存在，可能已被删除"
            return
        }
        // V57: 蜂窝先小窗提示确认走飞行流程（开飞行→开隧道
        // 建连持有→关飞行只验存活），确认完成才开控制台；
        // Wi-Fi 直接走不弹窗。p12 保持自己的通道。
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await LCCellularGuide.shared.prepareIfNeeded(
                action: "p12 证书签名安装到桌面") else {
                resultMessage = "已取消安装到桌面（蜂窝模式引导未完成）。"
                return
            }
            beginConsoleInstall(output, url: url)
        }
    }

    @MainActor
    private func beginConsoleInstall(
        _ output: LCCertSignOutput, url: URL) {
        pendingConsoleOutput = output
        let manager = AutoSignManager.shared
        manager.signingLogs = []
        manager.currentSigningAppName = output.appName.isEmpty ? output.fileName : output.appName
        manager.isProcessing = true
        manager.progress = 0.1
        manager.statusMessage = "正在准备安装到桌面…"
        manager.signingCompletedSuccessfully = false
        manager.lastSignedPackageURL = url
        manager.lastSignedApp = nil
        manager.logSigning("p12 证书签名产物：\(output.fileName)")
        if !output.bundleID.isEmpty {
            manager.logSigning("Bundle ID：\(output.bundleID)\(output.version.isEmpty ? "" : " · v\(output.version)")")
        }
        consoleModal = .signingConsole(appName: manager.currentSigningAppName)
        // 控制台先上屏，再开始配对装机，进度回控制台。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.triggerPendingConsoleInstall()
        }
    }

    /// 控制台底部「写入桌面」/ 首次自动触发共用。
    /// V57: 每次触发先过流量引导（蜂窝小窗确认飞行流程，
    /// Wi-Fi/已持有连接直接放行），再走 p12 自己的装机。
    @MainActor
    func triggerPendingConsoleInstall() {
        Task { @MainActor [weak self] in
            guard let self, pendingConsoleOutput != nil else { return }
            guard await LCCellularGuide.shared.prepareIfNeeded(
                action: "p12 证书签名安装到桌面") else {
                let manager = AutoSignManager.shared
                manager.isProcessing = false
                manager.progress = 0
                manager.statusMessage = "已取消安装到桌面"
                manager.logSigning("已取消安装到桌面（蜂窝模式引导未完成）")
                return
            }
            performPendingConsoleInstall()
        }
    }

    @MainActor
    private func performPendingConsoleInstall() {
        guard let output = pendingConsoleOutput else { return }
        let manager = AutoSignManager.shared
        guard let pairing = manager.pairingFile else {
            manager.isProcessing = false
            manager.signingCompletedSuccessfully = false
            manager.progress = 0
            manager.statusMessage = "还没有配对文件"
            manager.logSigning("❌ 还没有配对文件。先到 ID 签名页完成配对，再回来装桌面。")
            return
        }
        manager.isProcessing = true
        manager.progress = 0.3
        manager.statusMessage = "正在通过配对通道安装到桌面…"
        manager.logSigning("正在通过配对通道写入桌面…")
        let url = LCCertSignStore.outputURL(output)
        Task { @MainActor [weak self] in
            do {
                try await SideRemoteInstallerService.shared.installIPA(
                    packageURL: url,
                    bundleID: output.bundleID,
                    pairingFile: pairing
                ) { status, progress in
                    Task { @MainActor in
                        manager.statusMessage = status
                        manager.progress = 0.3 + progress * 0.7
                    }
                }
                manager.isProcessing = false
                manager.signingCompletedSuccessfully = true
                manager.progress = 1.0
                manager.statusMessage = "已安装到桌面"
                manager.logSigning("✔ 已安装到桌面：\(output.bundleID)")
                if self?.globalDeleteAfterInstall == true {
                    self?.deleteOutput(output)
                    manager.logSigning("已按设置删除「应用」里的签名产物。")
                }
            } catch {
                manager.isProcessing = false
                manager.signingCompletedSuccessfully = false
                manager.progress = 0
                manager.statusMessage = "安装到桌面失败"
                manager.logSigning("❌ 安装到桌面失败：\(error.localizedDescription)（需要回环 VPN/隧道在线）")
            }
        }
    }

    func installOutputToContainer(_ output: LCCertSignOutput) {
        let fm = FileManager.default
        // Custom v34: resolve the real file (meta may point at a
        // renamed/missing name); search Outputs as fallback.
        var url = LCCertSignStore.outputURL(output)
        if !fm.fileExists(atPath: url.path) {
            let items = (try? fm.contentsOfDirectory(
                at: LCCertSignStore.outputsDir, includingPropertiesForKeys: nil)) ?? []
            if let found = items.first(where: {
                ["ipa", "tipa"].contains($0.pathExtension.lowercased())
                    && $0.lastPathComponent.contains(
                        (output.fileName as NSString).deletingPathExtension)
            }) {
                url = found
            }
        }
        guard fm.fileExists(atPath: url.path) else {
            outputs = LCCertSignStore.loadOutputs()
            resultMessage = "文件不存在：\(output.fileName)，可能已被删除。已刷新「应用」列表。"
            return
        }
        // V54: 现底无 pendingContainerInstallURL，走现容器导入
        // 入口（InstallAppNotification -> LCAppListView
        // installFromUrl）。不拷文件：installFromUrl 只删
        // Documents/Inbox 里的文件，「应用」里这份安全。
        // 现入口无完成回调，安装后自动删除无法等装完再删，
        // 故装容器不执行自动删除（保留在「应用」手动删）。
        NotificationCenter.default.post(
            name: NSNotification.InstallAppNotification,
            object: ["url": url])
        resultMessage = "已送到容器安装，切到「容器」页看进度。\(globalDeleteAfterInstall ? "装容器不自动删除，「应用」里这份还在。" : "")"
    }

    func shareOutput(_ output: LCCertSignOutput) {
        let url = LCCertSignStore.outputURL(output)
        guard FileManager.default.fileExists(atPath: url.path) else {
            resultMessage = "文件不存在，可能已被删除"
            return
        }
        // Custom v33: save picker must appear; report after it
        // finishes, with the kept location either way.
        LCExportPresenter.export(urls: [url]) { picked in
            Task { @MainActor in
                if picked != nil {
                    self.resultMessage = "已保存到你选的位置。\n「应用」里这份还在：文件 App → LiveContainer → CertSign → Outputs → \(output.fileName)"
                } else {
                    self.resultMessage = "这份在：文件 App → LiveContainer → CertSign → Outputs → \(output.fileName)"
                }
            }
        }
    }
}

// MARK: - View

struct LCCertSignView: View {
    @StateObject private var model = LCCertSignModel()
    @EnvironmentObject private var sharedModel: SharedModel
    @State private var choosingIPA = false

    var body: some View {
        NavigationView {
            // Custom V2: system toolbar (Liquid Glass grouping on
            // iOS 26, same as 容器/模块 pages) instead of the
            // hand-drawn capsule. 项目/应用/设置/+ are native
            // topBarTrailing items: right side, adaptive to
            // narrow/wide screens, never covering content.
            Group {
                switch model.section {
                case .projects:
                    projectsList
                case .apps:
                    appsList
                case .settings:
                    LCCertSignSettingsView(model: model)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("证书签名")
            .toolbar {
                // Custom V7 (user 2026-12-18 23:08): each
                // section is its OWN topBarTrailing item, like
                // the 模块 page — the system then puts them in
                // the top-right edge rail under the battery
                // instead of a floating mid-screen capsule
                // (V6 overlay). + is always present too, so
                // the group never shifts 4 -> 3.
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        choosingIPA = true
                    } label: {
                        Label("导入 IPA", systemImage: "plus")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("导入 IPA")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    sectionButton(.projects)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    sectionButton(.apps)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    sectionButton(.settings)
                }
            }
            .overlay(alignment: .bottom) {
                if let toast = model.toast {
                    Text(toast)
                        .font(.subheadline)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color(uiColor: .secondarySystemBackground)))
                        .shadow(radius: 6)
                        .padding(.bottom, 28)
                }
            }
            .overlay {
                if let stage = model.stage {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(stage)
                            .font(.subheadline)
                    }
                    .padding(24)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Color(uiColor: .secondarySystemBackground)))
                    .shadow(radius: 8)
                }
            }
            .betterFileImporter(isPresented: $choosingIPA, types: [.ipa, .tipa], multiple: true, callback: { urls in
                for url in urls {
                    model.importProject(from: url)
                }
                if !urls.isEmpty {
                    model.section = .projects
                }
            }, onDismiss: {
                choosingIPA = false
            })
            .alert("证书签名", isPresented: Binding(
                get: { model.resultMessage != nil },
                set: { if !$0 { model.resultMessage = nil } }
            )) {
                Button("好") { model.resultMessage = nil }
            } message: {
                Text(model.resultMessage ?? "")
            }
            .onAppear {
                model.reloadAll()
            }
            .onReceive(NotificationCenter.default.publisher(for: .LCCertSignImportIPA)) { _ in
                model.reloadAll()
                model.section = .projects
            }
            .onReceive(NotificationCenter.default.publisher(
                for: NSNotification.Name("LCCertSignAddProject"))) { _ in
                // 源「移到 p12」落 V53 待签表，收编成项目。
                model.reloadAll()
                model.section = .projects
            }
            .onChange(of: sharedModel.deepLink) { link in
                // Custom V2: livecontainer://cert-sign from the
                // share extension; inbox IPA becomes a project.
                guard link?.host?.lowercased() == "cert-sign" else { return }
                sharedModel.deepLink = nil
                model.reloadAll()
                model.section = .projects
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .overlay {
            // 缝合怪 V56: 装桌面控制台小窗（唯一宿主，挂
            // NavigationView 外层盖住导航栏，与容器页控制台一致）
            if model.consoleModal != nil {
                ModernModalHostView(
                    activeModal: $model.consoleModal,
                    onInstallToSpringboard: { model.triggerPendingConsoleInstall() },
                    onExportSignedIPA: { _ in
                        if let output = model.pendingConsoleOutputForExport {
                            model.shareOutput(output)
                        }
                    }
                )
                .zIndex(996)
                .transition(.opacity.combined(with: .scale(scale: 0.94)))
            }
        }
    }

    // Custom V7: one section button per toolbar item (see
    // toolbar above); selected section accent-highlighted.
    private func sectionButton(_ section: LCCertSignModel.Section) -> some View {
        Button {
            model.section = section
        } label: {
            Label(section.rawValue, systemImage: section.icon)
                .labelStyle(.iconOnly)
        }
        .foregroundStyle(model.section == section ? Color.accentColor : Color.primary)
        .accessibilityLabel(section.rawValue)
    }

    private var projectsList: some View {
        List {
            Section {
                if model.projects.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("还没有项目")
                            .foregroundStyle(.secondary)
                        Text("点右上角 + 导入 IPA，或者在商店下载完成后选「移动到p12签名」。导入的项目会保留着，重开软件还在。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(model.projects) { project in
                    NavigationLink {
                        LCCertSignProjectDetailView(model: model, projectID: project.id)
                    } label: {
                        HStack(spacing: 12) {
                            LCCertSignAppIconView(name: project.appName, iconURL: LCCertSignStore.projectIconURL(project), iconVersion: model.iconVersion)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(project.appName.isEmpty ? project.fileName : project.appName)
                                    .lineLimit(1)
                                Text(projectSubtitle(project))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets {
                        model.deleteProject(model.projects[index])
                    }
                }
            } header: {
                Text("项目（\(model.projects.count)）")
            }
        }
        .listStyle(.insetGrouped)
    }

    private func projectSubtitle(_ project: LCCertSignProject) -> String {
        var parts: [String] = []
        if !project.version.isEmpty { parts.append("v\(project.version)") }
        let size = LCCertSignStore.fileSizeText(LCCertSignStore.projectIPA(project))
        if !size.isEmpty { parts.append(size) }
        if !project.bundleID.isEmpty { parts.append(project.bundleID) }
        return parts.joined(separator: " · ")
    }

    private var appsList: some View {
        List {
            Section {
                if model.outputs.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("还没有签好的应用")
                            .foregroundStyle(.secondary)
                        Text("在「项目」里点进一个 IPA，选好证书点「修改并打包」，签好的会放这里保留着。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(model.outputs) { output in
                    LCCertSignOutputRow(model: model, output: output)
                }
                .onDelete { offsets in
                    for index in offsets {
                        model.deleteOutput(model.outputs[index])
                    }
                }
            } header: {
                Text("应用（\(model.outputs.count)）")
            }
        }
        .listStyle(.insetGrouped)
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let days = Int(ceil(date.timeIntervalSinceNow / 86400))
        return "\(formatter.string(from: date))（\(days) 天）"
    }
}

/// Custom V3: real cached icon, letter tile as fallback.
private struct LCCertSignAppIconView: View {
    let name: String
    let iconURL: URL
    // Changing value re-renders body (re-reads cache file)
    // without resetting row identity like .id() did.
    var iconVersion: Int = 0
    var body: some View {
        // V4: never decode an oversized/corrupt cache file.
        let cacheSize = ((try? FileManager.default.attributesOfItem(
            atPath: iconURL.path))?[.size] as? NSNumber)?.intValue ?? 0
        if cacheSize > 0, cacheSize <= 2 * 1024 * 1024,
           let image = UIImage(contentsOfFile: iconURL.path) {
            Image(uiImage: image)
                .resizable()
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            appIconPlaceholder(name: name)
        }
    }
}

private func appIconPlaceholder(name: String) -> some View {
    ZStack {
        RoundedRectangle(cornerRadius: 10)
            .fill(Color.accentColor.opacity(0.25))
            .frame(width: 44, height: 44)
        Text(String(name.prefix(1)).uppercased())
            .font(.headline)
            .foregroundStyle(Color.accentColor)
    }
}

// MARK: - Output row （应用）

struct LCCertSignOutputRow: View {
    @ObservedObject var model: LCCertSignModel
    let output: LCCertSignOutput
    @State private var showInstallDestination = false

    var body: some View {
        HStack(spacing: 12) {
            LCCertSignAppIconView(name: output.appName, iconURL: LCCertSignStore.outputIconURL(output), iconVersion: model.iconVersion)
            VStack(alignment: .leading, spacing: 3) {
                Text(output.appName.isEmpty ? output.fileName : output.appName)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Menu {
                Button {
                    showInstallDestination = true
                } label: {
                    Label("安装", systemImage: "arrow.down.app")
                }
                Button {
                    model.shareOutput(output)
                } label: {
                    Label("分享 / 导出保存", systemImage: "square.and.arrow.up")
                }
                Button {
                    if model.importProject(from: LCCertSignStore.outputURL(output)) != nil {
                        model.section = .projects
                        model.resultMessage = "已作为新项目放进「项目」，点进去重新签名。"
                    }
                } label: {
                    Label("重新签名", systemImage: "arrow.triangle.2.circlepath")
                }
                Button(role: .destructive) {
                    model.deleteOutput(output)
                } label: {
                    Label("删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
            }
        }
        .confirmationDialog("安装到哪里？", isPresented: $showInstallDestination, titleVisibility: .visible) {
            Button("安装到桌面（控制台）") {
                model.installOutputConsole(output)
            }
            Button("安装到桌面（免回环直连）") {
                Task { await model.installOutputDirect(output) }
            }
            Button("安装到桌面（回环 AFC）") {
                Task { await model.installOutputToDesktop(output) }
            }
            Button("安装到容器") {
                model.installOutputToContainer(output)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(output.certName.isEmpty
                 ? "这份是仅修改配置（不签名），装到桌面会被系统拒绝，装到容器没问题。"
                 : "控制台：小窗显示装机进度，走配对安装通道，需要配对文件和回环/隧道在线，飞行模式下也能装。免回环直连/回环 AFC：同一配对通道直接装。")
        }
    }

    private var subtitle: String {
        var parts: [String] = []
        if !output.version.isEmpty { parts.append("v\(output.version)") }
        let size = LCCertSignStore.fileSizeText(LCCertSignStore.outputURL(output))
        if !size.isEmpty { parts.append(size) }
        parts.append(output.certName.isEmpty ? "仅修改配置" : "证书：\(output.certName)")
        if !output.bundleID.isEmpty { parts.append(output.bundleID) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Project detail

struct LCCertSignProjectDetailView: View {
    @ObservedObject var model: LCCertSignModel
    let projectID: String
    @State private var project: LCCertSignProject? = nil
    @State private var choosingPlugin = false
    @State private var choosingEntitlements = false
    @State private var showMoreMenu = false

    var body: some View {
        List {
            if let project {
                headerSection(project)
                pluginSection(project)
                configSection(project)
                certificateSection(project)
                packageSection(project)
            } else {
                Text("项目不存在")
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationBarHidden(false)
        .navigationTitle("项目详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if let cert = selectedCert, !cert.isWildcard {
                        Button("使用证书的 Bundle ID") {
                            update { $0.editBundleID = cert.provisionBundleID }
                        }
                    }
                } label: {
                    Text("选择")
                }
            }
        }
        .betterFileImporter(isPresented: $choosingPlugin, types: [.dylib], multiple: true, callback: { urls in
            addPlugins(urls)
        }, onDismiss: {
            choosingPlugin = false
        })
        .betterFileImporter(isPresented: $choosingEntitlements,
                            types: [UTType(filenameExtension: "entitlements") ?? .data,
                                    UTType(filenameExtension: "plist") ?? .data],
                            multiple: false, callback: { urls in
            guard let url = urls.first, let current = project else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            let destination = LCCertSignStore.projectDir(current.id)
                .appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: destination)
            if (try? FileManager.default.copyItem(at: url, to: destination)) != nil {
                update { $0.entitlementsFile = url.lastPathComponent }
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }, onDismiss: {
            choosingEntitlements = false
        })
        .onAppear {
            project = model.projects.first { $0.id == projectID }
                ?? LCCertSignStore.loadProjects().first { $0.id == projectID }
        }
    }

    private var selectedCert: LCCertSignCertificate? {
        guard let project else { return nil }
        return model.certificates.first { $0.id == project.certID }
    }

    private func update(_ mutate: (inout LCCertSignProject) -> Void) {
        guard var current = project else { return }
        mutate(&current)
        project = current
        model.updateProject(current)
    }

    private func headerSection(_ project: LCCertSignProject) -> some View {
        Section {
            HStack(spacing: 12) {
                LCCertSignAppIconView(name: project.appName, iconURL: LCCertSignStore.projectIconURL(project), iconVersion: model.iconVersion)
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.appName.isEmpty ? project.fileName : project.appName)
                        .font(.headline)
                        .lineLimit(1)
                    Text("\(project.version.isEmpty ? "" : "v\(project.version) · ")\(LCCertSignStore.fileSizeText(LCCertSignStore.projectIPA(project)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(project.fileName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            HStack {
                Text("应用名称")
                Spacer()
                TextField("保持原样", text: Binding(
                    get: { self.project?.editName ?? "" },
                    set: { value in update { $0.editName = value } }
                ))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
            }
            HStack {
                Text("Bundle ID")
                Spacer()
                TextField("保持原样", text: Binding(
                    get: { self.project?.editBundleID ?? "" },
                    set: { value in update { $0.editBundleID = value } }
                ))
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            }
            if let cert = selectedCert, !cert.isWildcard {
                Button("使用证书的 Bundle ID") {
                    update { $0.editBundleID = cert.provisionBundleID }
                }
            }
            HStack {
                Text("输出格式")
                Spacer()
                Picker("", selection: Binding(
                    get: { self.project?.outputTIPA ?? false },
                    set: { value in update { $0.outputTIPA = value } }
                )) {
                    Text("IPA").tag(false)
                    Text("TIPA").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
            }
        }
    }

    private func pluginSection(_ project: LCCertSignProject) -> some View {
        Section {
            if project.plugins.isEmpty {
                Text("还没有插件。点添加选 .dylib，打包时直接注入主程序。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(project.plugins.enumerated()), id: \.offset) { index, name in
                HStack {
                    Image(systemName: "puzzlepiece.extension")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name)
                            .lineLimit(1)
                        // Custom v34: show the injection path.
                        Text("@executable_path/Frameworks/\(name)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button {
                        movePlugin(from: index, to: index - 1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .disabled(index == 0)
                    .buttonStyle(.borderless)
                    Button {
                        movePlugin(from: index, to: index + 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .disabled(index == project.plugins.count - 1)
                    .buttonStyle(.borderless)
                    Button(role: .destructive) {
                        removePlugin(at: index)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button {
                choosingPlugin = true
            } label: {
                Label("添加插件", systemImage: "plus")
            }
        } header: {
            Text("已注入插件")
        }
    }

    private func addPlugins(_ urls: [URL]) {
        guard let project else { return }
        let fm = FileManager.default
        let dir = LCCertSignStore.projectPluginsDir(project.id)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var names: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            let destination = dir.appendingPathComponent(url.lastPathComponent)
            try? fm.removeItem(at: destination)
            if (try? fm.copyItem(at: url, to: destination)) != nil {
                names.append(url.lastPathComponent)
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        guard !names.isEmpty else { return }
        update { current in
            if current.newPluginFirst {
                current.plugins = names + current.plugins.filter { !names.contains($0) }
            } else {
                current.plugins += names.filter { !current.plugins.contains($0) }
            }
        }
    }

    private func removePlugin(at index: Int) {
        guard let project, project.plugins.indices.contains(index) else { return }
        let name = project.plugins[index]
        try? FileManager.default.removeItem(
            at: LCCertSignStore.projectPluginsDir(project.id).appendingPathComponent(name))
        update { $0.plugins.remove(at: index) }
    }

    private func movePlugin(from: Int, to: Int) {
        guard let project,
              project.plugins.indices.contains(from),
              project.plugins.indices.contains(to) else { return }
        update { $0.plugins.swapAt(from, to) }
    }

    private func configSection(_ project: LCCertSignProject) -> some View {
        Section("项目配置") {
            configToggle("开启文件访问", "在文件 App 直接访问应用文档",
                         get: { self.project?.fileAccess ?? false },
                         set: { value in update { $0.fileAccess = value } })
            configToggle("移除应用跳转", "移除跳转配置，避免抢占应用跳转",
                         get: { self.project?.removeJump ?? false },
                         set: { value in update { $0.removeJump = value } })
            configToggle("直接注入插件", "写入主程序，不经过 LoadControl",
                         get: { self.project?.directInject ?? true },
                         set: { value in update { $0.directInject = value } })
            configToggle("移除 Watch", "删除 Watch App 与 WatchPlaceholder",
                         get: { self.project?.removeWatch ?? false },
                         set: { value in update { $0.removeWatch = value } })
            configToggle("移除 Embedded", "不写入 embedded.mobileprovision",
                         get: { self.project?.removeEmbedded ?? false },
                         set: { value in update { $0.removeEmbedded = value } })
            configToggle("新插件放在最前", "仅影响新导入的插件",
                         get: { self.project?.newPluginFirst ?? false },
                         set: { value in update { $0.newPluginFirst = value } })
            configToggle("游戏模式", "声明支持游戏模式",
                         get: { self.project?.gameMode ?? false },
                         set: { value in update { $0.gameMode = value } })
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("最低系统版本")
                    Text("修改应用声明的最低版本，空=保持原样")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                TextField("保持原样", text: Binding(
                    get: { self.project?.minOS ?? "" },
                    set: { value in update { $0.minOS = value } }
                ))
                .multilineTextAlignment(.trailing)
                .frame(width: 90)
                .keyboardType(.decimalPad)
            }
            configToggle("修复白色图标", "重写图标引用，修复图标变白色",
                         get: { self.project?.fixWhiteIcon ?? false },
                         set: { value in update { $0.fixWhiteIcon = value } })
            configToggle("修复深色图标", "恢复 iOS 18 自动深浅色切换",
                         get: { self.project?.fixDarkIcon ?? false },
                         set: { value in update { $0.fixDarkIcon = value } })
            configToggle("修复文件导入", "补文档浏览器声明，修复自签名 App 文件选择器没反应",
                         get: { self.project?.fixFileImport ?? false },
                         set: { value in update { $0.fixFileImport = value } })
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Entitlements")
                    Text("仅在证书签名时生效，描述文件授权的项才合并")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let name = self.project?.entitlementsFile, !name.isEmpty {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Button(role: .destructive) {
                        if let current = self.project {
                            try? FileManager.default.removeItem(
                                at: LCCertSignStore.projectDir(current.id).appendingPathComponent(name))
                        }
                        update { $0.entitlementsFile = "" }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                } else {
                    Button("导入") { choosingEntitlements = true }
                }
            }
        }
    }

    private func configToggle(_ title: String, _ subtitle: String,
                              get: @escaping () -> Bool,
                              set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: get, set: set)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func certificateSection(_ project: LCCertSignProject) -> some View {
        Section("签名证书") {
            Menu {
                Button {
                    update { $0.certID = nil }
                } label: {
                    if project.certID == nil {
                        Label("仅修改配置（不签名）", systemImage: "checkmark")
                    } else {
                        Text("仅修改配置（不签名）")
                    }
                }
                ForEach(model.certificates) { cert in
                    Button {
                        update { $0.certID = cert.id }
                    } label: {
                        if project.certID == cert.id {
                            Label(cert.name, systemImage: "checkmark")
                        } else {
                            Text(cert.name)
                        }
                    }
                }
            } label: {
                HStack {
                    Text(selectedCert?.name ?? "仅修改配置（不签名）")
                        .foregroundStyle(.primary)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if model.certificates.isEmpty {
                Text("还没有证书，去右边悬浮按键「设置」里导入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func packageSection(_ project: LCCertSignProject) -> some View {
        Section {
            Button {
                Task { await model.package(project: project) }
            } label: {
                Label("修改并打包", systemImage: "hammer")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isBusy)
        } footer: {
            Text("打包好的放进「应用」，在那里安装到桌面/容器、分享导出。证书和密码只存在这台手机的钥匙串里。")
        }
    }
}

// MARK: - Settings （证书导入/管理/详情）

struct LCCertSignSettingsView: View {
    @ObservedObject var model: LCCertSignModel
    @State private var choosingP12 = false
    @State private var choosingProvision = false
    @State private var p12Data: Data? = nil
    @State private var p12Name: String = ""
    @State private var provisionData: Data? = nil
    @State private var provisionName: String = ""
    @State private var password: String = ""
    @State private var certName: String = ""
    @State private var errorMessage: String? = nil
    @State private var choosingDeb = false
    // Custom v37: default collapsed (user ask).
    @State private var certBlockExpanded = false

    var body: some View {
        List {
            // Custom v35: 导入证书 + 当前证书 whole block folds
            // together under one arrow header.
            Section {
                if certBlockExpanded {
                Button {
                    choosingP12 = true
                } label: {
                    HStack {
                        Text("p12 证书文件")
                        Spacer()
                        Text(p12Name.isEmpty ? "选择" : p12Name)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Button {
                    choosingProvision = true
                } label: {
                    HStack {
                        Text("描述文件")
                        Spacer()
                        Text(provisionName.isEmpty ? "选择" : provisionName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                SecureField("证书密码", text: $password)
                TextField("证书名称（可空）", text: $certName)
                    .autocorrectionDisabled()
                Button("导入") { importCertificate() }
                    .disabled(p12Data == nil || provisionData == nil)
                Text("当前证书\(model.certificates.first.map { "：\($0.name)" } ?? "")")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    if model.certificates.isEmpty {
                        Text("还没有证书")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.certificates) { cert in
                        NavigationLink {
                            LCCertSignCertDetailFullView(model: model, certID: cert.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(cert.name)
                                Text("\(cert.teamName) · \(cert.isWildcard ? "通配符 \(cert.provisionBundleID)" : cert.provisionBundleID)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let expiry = cert.provisionExpiry {
                                    Text("描述文件到期 \(LCCertSignView.dateText(expiry))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            LCCertSignKeychain.delete(id: model.certificates[index].id)
                        }
                        model.reloadCertificates()
                    }
                }
            } header: {
                Button {
                    withAnimation { certBlockExpanded.toggle() }
                } label: {
                    HStack {
                        Text("证书\(model.certificates.first.map { "：\($0.name)" } ?? "")")
                        Spacer()
                        Image(systemName: certBlockExpanded ? "chevron.up" : "chevron.down")
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            Section("签名配置") {
                Picker("压缩级别", selection: $model.globalCompression) {
                    Text("快速").tag("快速")
                    Text("标准").tag("标准")
                }
                Toggle("签名完成安装", isOn: $model.globalInstallAfterSign)
                Toggle("直接注入插件（同时注入扩展）", isOn: $model.globalInjectExtensions)
                Picker("默认注入方式", selection: $model.globalInjectMethod) {
                    Text("@executable_path").tag("@executable_path")
                    Text("@loader_path").tag("@loader_path")
                    Text("@rpath").tag("@rpath")
                }
                Picker("注入文件夹", selection: $model.globalInjectFolder) {
                    Text("Frameworks").tag("Frameworks")
                    Text("根目录").tag("")
                }
                Toggle("移除应用跳转", isOn: $model.globalRemoveJump)
                Toggle("修复白色图标", isOn: $model.globalFixWhiteIcon)
                Toggle("修复深色图标", isOn: $model.globalFixDarkIcon)
                Toggle("安装后自动删除", isOn: $model.globalDeleteAfterInstall)
                Text("以上是新项目的默认值。压缩级别：快速不压缩打包最快，标准压缩后文件更小、打包稍慢。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("插件") {
                Toggle(isOn: $model.debAutoAttach) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("DEB 自动附加")
                        Text("按插件的匹配规则附加到对应项目")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    choosingDeb = true
                } label: {
                    Label("导入 DEB 插件", systemImage: "plus")
                }
                ForEach(model.debPlugins) { deb in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(deb.dylibName)
                        Text(deb.filterBundles.isEmpty
                             ? "匹配：全部应用"
                             : "匹配：\(deb.filterBundles.joined(separator: "、"))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("@executable_path/Frameworks/\(deb.dylibName)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    for index in offsets {
                        model.deleteDebPlugin(model.debPlugins[index])
                    }
                }
            }
            Section {
                Text("证书和密码只存在这台手机的钥匙串里，不上传、不记录。买的共享证书可能被苹果吊销，签名成功也可能装不上。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .betterFileImporter(isPresented: $choosingP12,
                            types: [UTType(filenameExtension: "p12") ?? .data],
                            multiple: false, callback: { urls in
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            p12Data = try? Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            p12Name = url.lastPathComponent
        }, onDismiss: { choosingP12 = false })
        .betterFileImporter(isPresented: $choosingProvision,
                            types: [UTType(filenameExtension: "mobileprovision") ?? .data],
                            multiple: false, callback: { urls in
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            provisionData = try? Data(contentsOf: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            provisionName = url.lastPathComponent
        }, onDismiss: { choosingProvision = false })
        .betterFileImporter(isPresented: $choosingDeb,
                            types: [UTType(filenameExtension: "deb") ?? .data],
                            multiple: true, callback: { urls in
            for url in urls {
                model.importDeb(from: url)
            }
        }, onDismiss: { choosingDeb = false })
        .alert("导入证书", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .onAppear {
            model.reloadCertificates()
        }
    }

    private func importCertificate() {
        guard let p12Data, let provisionData else { return }
        guard let provision = LCCertSignProvision.parse(provisionData) else {
            errorMessage = "描述文件解析失败，确认选的是 .mobileprovision 文件"
            return
        }
        // V54: 现底无 SideStoreSupport，用现签名引擎验 p12。
        guard ZSignBridge.verifyP12Data(p12Data, password: password) else {
            errorMessage = "p12 解析失败，密码可能不对"
            return
        }
        let certExpiry = ZSignBridge.getCertExpirationDate(
            fromP12Data: p12Data, password: password)
        let name = certName.isEmpty
            ? (provision.teamName.isEmpty ? provision.name : provision.teamName)
            : certName
        let cert = LCCertSignCertificate(
            id: UUID().uuidString,
            name: name,
            teamName: provision.teamName,
            teamIdentifier: provision.teamIdentifier,
            provisionName: provision.name,
            provisionBundleID: provision.bundleID,
            provisionExpiry: provision.expiry,
            certExpiry: certExpiry,
            p12Data: p12Data,
            provisionData: provisionData,
            password: password
        )
        guard LCCertSignKeychain.save(cert) else {
            errorMessage = "存入钥匙串失败"
            return
        }
        // 同步一份到现底自定义证书存储，ID 签名页的 p12 通道
        // 也能用这张证书（失败不挡证书页本身）。
        _ = try? SigningEngine.shared.saveCustomCertificate(
            p12Data: p12Data, password: password, provisionData: provisionData)
        model.reloadCertificates()
        self.p12Data = nil
        self.provisionData = nil
        p12Name = ""
        provisionName = ""
        password = ""
        certName = ""
    }
}

struct LCCertSignCertDetailView: View {
    @ObservedObject var model: LCCertSignModel
    let certID: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if let cert = model.certificates.first(where: { $0.id == certID }) {
                Section("证书详情") {
                    detailRow("名称", cert.name)
                    detailRow("团队", cert.teamName.isEmpty ? cert.teamIdentifier : "\(cert.teamName)（\(cert.teamIdentifier)）")
                    detailRow("描述文件", cert.provisionName)
                    detailRow("Bundle ID", cert.isWildcard ? "通配符 \(cert.provisionBundleID)" : cert.provisionBundleID)
                    if let expiry = cert.provisionExpiry {
                        detailRow("描述文件到期", LCCertSignView.dateText(expiry))
                    }
                    if let expiry = cert.certExpiry {
                        detailRow("证书到期", LCCertSignView.dateText(expiry))
                    }
                }
                Section {
                    Button("删除证书", role: .destructive) {
                        LCCertSignKeychain.delete(id: cert.id)
                        model.reloadCertificates()
                        dismiss()
                    }
                }
            } else {
                Text("证书不存在")
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationBarHidden(false)
        .navigationTitle("证书详情")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

// MARK: - Certificate detail (Custom v34, LCSign-style full detail)

extension LCCertSignCertDetailView {
    // Replaced body lives in LCCertSignCertDetailFullView below.
}

struct LCCertSignCertDetailFullView: View {
    @ObservedObject var model: LCCertSignModel
    let certID: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if let cert = model.certificates.first(where: { $0.id == certID }) {
                let p12 = LCCertSignP12Info.parse(cert.p12Data, password: cert.password)
                let provision = LCCertSignProvision.parse(cert.provisionData)
                Section("证书信息") {
                    copyRow("名称", p12?.subject.isEmpty == false ? p12!.subject : cert.name)
                    copyRow("团队", cert.teamName)
                    copyRow("团队 ID", cert.teamIdentifier)
                    if let serial = p12?.serial, !serial.isEmpty {
                        copyRow("序列号", serial)
                    }
                    if let issuer = p12?.issuer, !issuer.isEmpty {
                        copyRow("颁发者", issuer)
                    }
                    if let expiry = cert.certExpiry {
                        copyRow("证书到期", LCCertSignView.dateText(expiry))
                    }
                }
                Section("描述文件") {
                    copyRow("名称", cert.provisionName)
                    if let uuid = provision?.uuid, !uuid.isEmpty {
                        copyRow("UUID", uuid)
                    }
                    copyRow("Bundle ID", cert.isWildcard ? "通配符 \(cert.provisionBundleID)" : cert.provisionBundleID)
                    if let appIDName = provision?.appIDName, !appIDName.isEmpty {
                        copyRow("App ID 名称", appIDName)
                    }
                    if let created = provision?.creationDate {
                        copyRow("创建时间", LCCertSignView.dateText(created))
                    }
                    if let expiry = cert.provisionExpiry {
                        copyRow("描述文件到期", LCCertSignView.dateText(expiry))
                    }
                    if let platform = provision?.platform, !platform.isEmpty {
                        copyRow("平台", platform.joined(separator: "、"))
                    }
                }
                if let entitlements = provision?.entitlements, !entitlements.isEmpty {
                    Section("权限能力") {
                        ForEach(entitlements.keys.sorted(), id: \.self) { key in
                            entitlementRow(key, Self.entitlementValue(entitlements[key]))
                        }
                    }
                }
                if let devices = provision?.provisionedDevices, !devices.isEmpty {
                    Section("设备 UDID（\(devices.count)）") {
                        ForEach(devices, id: \.self) { udid in
                            copyRow("UDID", udid)
                        }
                    }
                }
                Section {
                    Button("删除证书", role: .destructive) {
                        LCCertSignKeychain.delete(id: cert.id)
                        model.reloadCertificates()
                        dismiss()
                    }
                }
            } else {
                Text("证书不存在")
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationBarHidden(false)
        .navigationTitle("证书详情")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Text(toast)
                    .font(.subheadline)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color(uiColor: .secondarySystemBackground)))
                    .shadow(radius: 6)
                    .padding(.bottom, 28)
            }
        }
    }


    // Custom v36: 权限能力显示名跟随系统语言 — Chinese name
    // when the system language is Chinese, English otherwise;
    // raw key stays as small secondary text. Unknown keys
    // fall back to the raw key alone.
    static func entitlementDisplayName(_ key: String) -> String? {
        guard let pair = entitlementNames[key] else { return nil }
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
        return chinese ? pair.0 : pair.1
    }

    private static let entitlementNames: [String: (String, String)] = [
        "application-identifier": ("应用标识", "Application Identifier"),
        "com.apple.developer.team-identifier": ("团队标识", "Team Identifier"),
        "team-identifier": ("团队标识", "Team Identifier"),
        "get-task-allow": ("允许调试附加", "Get Task Allow"),
        "aps-environment": ("推送环境", "Push Notifications Environment"),
        "com.apple.developer.aps-environment": ("推送环境", "Push Notifications Environment"),
        "keychain-access-groups": ("钥匙串访问组", "Keychain Access Groups"),
        "com.apple.security.application-groups": ("应用组", "App Groups"),
        "associated-domains": ("关联域名", "Associated Domains"),
        "com.apple.developer.associated-domains": ("关联域名", "Associated Domains"),
        "com.apple.developer.increased-memory-limit": ("提高内存上限", "Increased Memory Limit"),
        "com.apple.developer.kernel.extended-virtual-addressing": ("扩展虚拟寻址", "Extended Virtual Addressing"),
        "com.apple.developer.kernel.increased-debugging-memory-limit": ("提高调试内存上限", "Increased Debugging Memory Limit"),
        "com.apple.developer.networking.networkextension": ("网络扩展", "Network Extensions"),
        "com.apple.developer.networking.vpn.api": ("VPN 配置", "VPN Configuration"),
        "com.apple.developer.networking.multipath": ("多路径连接", "Multipath"),
        "com.apple.developer.networking.wifi-info": ("Wi-Fi 信息", "Access Wi-Fi Information"),
        "com.apple.developer.networking.HotspotConfiguration": ("热点配置", "Hotspot Configuration"),
        "com.apple.developer.ubiquity-kvstore-identifier": ("iCloud 键值存储", "iCloud Key-Value Store"),
        "com.apple.developer.icloud-container-identifiers": ("iCloud 容器", "iCloud Containers"),
        "com.apple.developer.icloud-services": ("iCloud 服务", "iCloud Services"),
        "com.apple.developer.default-data-protection": ("数据保护等级", "Data Protection"),
        "com.apple.developer.healthkit": ("健康 HealthKit", "HealthKit"),
        "com.apple.developer.healthkit.access": ("健康数据访问", "HealthKit Access"),
        "com.apple.developer.homekit": ("HomeKit 智能家居", "HomeKit"),
        "com.apple.developer.siri": ("Siri 语音助手", "Siri"),
        "com.apple.developer.in-app-payments": ("Apple Pay", "Apple Pay"),
        "com.apple.developer.pass-type-identifiers": ("钱包通行证", "Wallet Passes"),
        "com.apple.developer.maps": ("地图 Maps", "Maps"),
        "com.apple.developer.carplay-audio": ("CarPlay 音频", "CarPlay Audio"),
        "com.apple.developer.carplay-maps": ("CarPlay 地图", "CarPlay Maps"),
        "com.apple.developer.carplay-messaging": ("CarPlay 消息", "CarPlay Messaging"),
        "com.apple.developer.carplay-voip-calling": ("CarPlay 通话", "CarPlay VoIP Calling"),
        "com.apple.developer.usernotifications.communication": ("通讯通知", "Communication Notifications"),
        "com.apple.developer.usernotifications.time-sensitive": ("时效性通知", "Time Sensitive Notifications"),
        "com.apple.developer.usernotifications.critical-alerts": ("紧急通知", "Critical Alerts"),
        "com.apple.developer.applesignin": ("通过 Apple 登录", "Sign in with Apple"),
        "com.apple.developer.authentication-services.autofill-credential-provider": ("自动填充凭据", "AutoFill Credential Provider"),
        "com.apple.developer.family-controls": ("家庭控制", "Family Controls"),
        "com.apple.developer.devicecheck.appattest-environment": ("App Attest 环境", "App Attest Environment"),
        "com.apple.developer.game-center": ("Game Center", "Game Center"),
        "com.apple.developer.group-session": ("同播共享", "Group Activities"),
        "com.apple.developer.media-device-discovery-extension": ("媒体设备发现", "Media Device Discovery"),
        "com.apple.developer.accessibility.screen-reader": ("旁白屏幕阅读", "VoiceOver Screen Reader"),
        "com.apple.developer.accessibility.voice-control": ("语音控制", "Voice Control"),
        "com.apple.developer.sensitivecontentanalysis.client": ("敏感内容分析", "Sensitive Content Analysis"),
        "com.apple.developer.classkit-environment": ("ClassKit 环境", "ClassKit Environment"),
        "com.apple.developer.coremedia.hls.low-latency": ("低延迟直播", "Low-Latency HLS"),
        "com.apple.developer.proximity-reader.payment.acceptance": ("近场收款", "Tap to Pay"),
        "com.apple.developer.nfc.readersession.formats": ("NFC 读取", "NFC Tag Reading"),
        "com.apple.developer.nfc.readersession.iso7816.select-identifiers": ("NFC ISO7816", "NFC ISO7816"),
        "com.apple.developer.nfc.readersession.felica.systemcodes": ("NFC FeliCa", "NFC FeliCa"),
        "com.apple.developer.bluetooth.system-extension-install": ("蓝牙系统扩展", "Bluetooth System Extension"),
        "com.apple.developer.driverkit": ("DriverKit 驱动", "DriverKit"),
        "com.apple.developer.driverkit.transport.usb": ("DriverKit USB", "DriverKit USB"),
        "com.apple.developer.system-extension.install": ("系统扩展安装", "System Extension Install"),
        "com.apple.security.automation.apple-events": ("Apple Events 自动化", "Apple Events"),
        "com.apple.security.app-sandbox": ("应用沙盒", "App Sandbox"),
        "com.apple.security.network.client": ("出站网络连接", "Outgoing Network Connections"),
        "com.apple.security.network.server": ("入站网络连接", "Incoming Network Connections"),
        "com.apple.security.files.user-selected.read-write": ("用户选定文件读写", "User Selected File Read/Write"),
        "com.apple.security.files.user-selected.read-only": ("用户选定文件只读", "User Selected File Read Only"),
        "com.apple.security.personal-information.location": ("位置信息", "Location"),
        "com.apple.security.personal-information.addressbook": ("通讯录", "Contacts"),
        "com.apple.security.personal-information.calendars": ("日历", "Calendars"),
        "com.apple.security.personal-information.photos-library": ("照片图库", "Photos Library"),
        "com.apple.security.device.camera": ("摄像头", "Camera"),
        "com.apple.security.device.microphone": ("麦克风", "Microphone"),
        "com.apple.security.device.audio-input": ("音频输入", "Audio Input"),
        "com.apple.security.device.bluetooth": ("蓝牙", "Bluetooth"),
        "com.apple.security.device.usb": ("USB 设备", "USB"),
        "com.apple.security.device.print": ("打印", "Printing"),
        "com.apple.security.cs.allow-jit": ("允许 JIT", "Allow JIT"),
        "com.apple.security.cs.allow-unsigned-executable-memory": ("允许未签名可执行内存", "Allow Unsigned Executable Memory"),
        "com.apple.security.cs.disable-library-validation": ("禁用库验证", "Disable Library Validation"),
        "com.apple.security.cs.disable-executable-page-protection": ("禁用可执行页保护", "Disable Executable Page Protection"),
        "com.apple.security.cs.debugger": ("调试器", "Debugger"),
        "com.apple.developer.storekit.external-purchase": ("外部购买", "External Purchase"),
        "com.apple.developer.storekit.external-purchase-link": ("外部购买链接", "External Purchase Link"),
        "com.apple.developer.on-demand-install-capable": ("按需安装", "On Demand Install Capable"),
        "com.apple.developer.web-browser": ("默认浏览器", "Default Web Browser"),
        "com.apple.developer.mail-client": ("默认邮件客户端", "Default Mail Client"),
        "com.apple.developer.push-to-talk": ("对讲机 Push to Talk", "Push to Talk"),
        "com.apple.developer.live-activities": ("实时活动", "Live Activities"),
        "com.apple.developer.dynamic-island": ("灵动岛", "Dynamic Island"),
        "com.apple.developer.background-tasks": ("后台任务", "Background Tasks"),
        "com.apple.developer.device-information.user-assigned-device-name": ("用户设定的设备名", "User Assigned Device Name"),
        "com.apple.developer.managed-app-distribution.install-ui": ("受管应用分发", "Managed App Distribution"),
        "com.apple.developer.parent-application-identifiers": ("父应用标识", "Parent Application Identifiers"),
        "com.apple.developer.embedded-app-identifier": ("内嵌应用标识", "Embedded App Identifier"),
        "com.apple.developer.app-management": ("应用管理", "App Management"),
        "beta-reports-active": ("TestFlight 测试报告", "Beta Reports Active"),
        "com.apple.developer.beta-reports-active": ("TestFlight 测试报告", "Beta Reports Active"),
        "com.apple.developer.arkit": ("ARKit 增强现实", "ARKit"),
        "com.apple.developer.weatherkit": ("WeatherKit 天气", "WeatherKit"),
        "com.apple.developer.music.persistent-token": ("MusicKit 持久令牌", "MusicKit Persistent Token"),
        "com.apple.developer.shazamkit": ("ShazamKit 听歌识曲", "ShazamKit"),
        "com.apple.developer.spatial-audio.profile-access": ("空间音频配置", "Spatial Audio Profile Access"),
        "com.apple.developer.visionkit": ("VisionKit", "VisionKit"),
        "com.apple.developer.matter.allow-setup-payload": ("Matter 配网", "Matter Setup Payload"),
        "com.apple.developer.managed-device-name": ("受管设备名", "Managed Device Name"),
        "com.apple.developer.trial": ("试用资格", "Trial"),
    ]

    private func entitlementRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                if let name = Self.entitlementDisplayName(key) {
                    Text(name)
                    Text(key)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text(key)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
            Button {
                UIPasteboard.general.string = value
                model.showToast("已复制")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("复制\(key)")
        }
        .font(.subheadline)
        .contextMenu {
            Button {
                UIPasteboard.general.string = value
                model.showToast("已复制")
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
        }
    }

    static func entitlementValue(_ value: Any?) -> String {
        switch value {
        case let bool as Bool:
            return bool ? "true" : "false"
        case let string as String:
            return string
        case let array as [Any]:
            return array.map { entitlementValue($0) }.joined(separator: "、")
        case let dict as [String: Any]:
            return dict.keys.sorted().map { "\($0)=\(entitlementValue(dict[$0]))" }
                .joined(separator: "、")
        case let number as NSNumber:
            return number.stringValue
        default:
            return String(describing: value ?? "")
        }
    }

    private func copyRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
            Button {
                UIPasteboard.general.string = value
                model.showToast("已复制")
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("复制\(title)")
        }
        .font(.subheadline)
        .contextMenu {
            Button {
                UIPasteboard.general.string = value
                model.showToast("已复制")
            } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
        }
    }
}

// MARK: - p12 certificate fields (host, display only)

enum LCCertSignP12Info {
    struct Info {
        var subject: String = ""
        var issuer: String = ""
        var serial: String = ""
    }

    static func parse(_ data: Data, password: String) -> Info? {
        let options = [kSecImportExportPassphrase as String: password]
        var items: CFArray?
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let array = items as? [[String: Any]],
              let identity = array.first?[kSecImportItemIdentity as String] else {
            return nil
        }
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity as! SecIdentity, &certificate) == errSecSuccess,
              let certificate else {
            return nil
        }
        var info = Info()
        info.subject = SecCertificateCopySubjectSummary(certificate) as String? ?? ""
        if let serialData = SecCertificateCopySerialNumberData(certificate, nil) as Data? {
            info.serial = serialData.map { String(format: "%02X", $0) }.joined()
        }
        // Issuer summary via normalized issuer sequence CN scan.
        if let issuerData = SecCertificateCopyNormalizedIssuerSequence(certificate) as Data? {
            info.issuer = extractCommonName(fromDER: issuerData)
        }
        return info
    }

    /// Minimal DER walk: find the last UTF8/Printable string after
    /// the CN OID (55 04 03) in an X.501 Name sequence.
    private static func extractCommonName(fromDER data: Data) -> String {
        let bytes = [UInt8](data)
        var result = ""
        var index = 0
        while index + 4 < bytes.count {
            if bytes[index] == 0x06, bytes[index + 1] == 0x03,
               bytes[index + 2] == 0x55, bytes[index + 3] == 0x04,
               bytes[index + 4] == 0x03 {
                var pos = index + 5
                guard pos + 2 <= bytes.count else { break }
                let tag = bytes[pos]
                pos += 1
                var length = Int(bytes[pos])
                pos += 1
                if length & 0x80 != 0 {
                    let count = length & 0x7F
                    length = 0
                    for _ in 0..<count where pos < bytes.count {
                        length = (length << 8) | Int(bytes[pos])
                        pos += 1
                    }
                }
                if (tag == 0x0C || tag == 0x13 || tag == 0x16),
                   pos + length <= bytes.count {
                    result = String(decoding: bytes[pos..<(pos + length)], as: UTF8.self)
                }
                index = pos + length
            } else {
                index += 1
            }
        }
        return result
    }
}

// MARK: - DEB plugins (Custom v34)

struct LCCertSignDebPlugin: Identifiable, Codable {
    var id: String
    var dylibName: String
    var filterBundles: [String]
    var debName: String

    func matches(bundleID: String) -> Bool {
        if filterBundles.isEmpty { return true }
        return filterBundles.contains { rule in
            rule == bundleID
                || (rule.hasSuffix("*") && bundleID.hasPrefix(String(rule.dropLast())))
                || bundleID.hasPrefix(rule + ".")
        }
    }
}

enum LCCertSignDebStore {
    static var dir: URL {
        LCCertSignStore.root.appendingPathComponent("DebPlugins", isDirectory: true)
    }

    static func dylibURL(_ deb: LCCertSignDebPlugin) -> URL {
        dir.appendingPathComponent(deb.id, isDirectory: true)
            .appendingPathComponent(deb.dylibName)
    }

    static func loadAll() -> [LCCertSignDebPlugin] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return [] }
        return items.compactMap { sub -> LCCertSignDebPlugin? in
            guard let data = try? Data(contentsOf: sub.appendingPathComponent("meta.json")) else {
                return nil
            }
            return try? JSONDecoder().decode(LCCertSignDebPlugin.self, from: data)
        }.sorted { $0.dylibName < $1.dylibName }
    }

    static func delete(_ deb: LCCertSignDebPlugin) {
        try? FileManager.default.removeItem(
            at: dir.appendingPathComponent(deb.id, isDirectory: true))
    }

    /// Parse a .deb (ar archive -> data.tar.*), extract
    /// MobileSubstrate dylibs + filter plists, store them.
    static func importDeb(at url: URL) throws -> [LCCertSignDebPlugin] {
        let data = try Data(contentsOf: url)
        let members = try arMembers(data)
        guard let dataTar = members.first(where: { $0.name.hasPrefix("data.tar") }) else {
            throw NSError(domain: "LCCertSignDeb", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "deb 里找不到 data.tar"])
        }
        let tarData = try decompress(dataTar.data, memberName: dataTar.name)
        let files = tarFiles(tarData)
        var filters: [String: [String]] = [:]
        var dylibs: [(name: String, data: Data)] = []
        for file in files {
            let lower = file.name.lowercased()
            guard lower.contains("mobilesubstrate/dynamiclibraries/") else { continue }
            if lower.hasSuffix(".dylib") {
                dylibs.append(((file.name as NSString).lastPathComponent, file.data))
            } else if lower.hasSuffix(".plist") {
                let base = ((file.name as NSString).lastPathComponent as NSString)
                    .deletingPathExtension
                if let object = try? PropertyListSerialization.propertyList(
                    from: file.data, options: [], format: nil),
                   let dict = object as? [String: Any],
                   let filter = dict["Filter"] as? [String: Any],
                   let bundles = filter["Bundles"] as? [String] {
                    filters[base] = bundles
                }
            }
        }
        guard !dylibs.isEmpty else {
            throw NSError(domain: "LCCertSignDeb", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "deb 里没有 MobileSubstrate 插件 dylib"])
        }
        let fm = FileManager.default
        var imported: [LCCertSignDebPlugin] = []
        for dylib in dylibs {
            let base = (dylib.name as NSString).deletingPathExtension
            let deb = LCCertSignDebPlugin(
                id: UUID().uuidString,
                dylibName: dylib.name,
                filterBundles: filters[base] ?? [],
                debName: url.lastPathComponent
            )
            let sub = dir.appendingPathComponent(deb.id, isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            try dylib.data.write(to: sub.appendingPathComponent(dylib.name), options: .atomic)
            if let meta = try? JSONEncoder().encode(deb) {
                try? meta.write(to: sub.appendingPathComponent("meta.json"), options: .atomic)
            }
            imported.append(deb)
        }
        return imported
    }

    private static func arMembers(_ data: Data) throws -> [(name: String, data: Data)] {
        let bytes = [UInt8](data)
        guard bytes.count > 8,
              String(decoding: bytes[0..<8], as: UTF8.self) == "!<arch>\n" else {
            throw NSError(domain: "LCCertSignDeb", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "不是有效的 deb 文件"])
        }
        var members: [(String, Data)] = []
        var pos = 8
        while pos + 60 <= bytes.count {
            let header = bytes[pos..<(pos + 60)]
            let name = String(decoding: header[0..<16], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "/", with: "")
            let sizeText = String(decoding: header[48..<58], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard let size = Int(sizeText), pos + 60 + size <= bytes.count else { break }
            members.append((name, Data(bytes[(pos + 60)..<(pos + 60 + size)])))
            pos += 60 + size + (size % 2)
        }
        return members
    }

    private static func decompress(_ data: Data, memberName: String) throws -> Data {
        if memberName.hasSuffix(".tar") { return data }
        let algorithm: compression_algorithm
        if memberName.hasSuffix(".gz") {
            algorithm = COMPRESSION_ZLIB
        } else if memberName.hasSuffix(".xz") || memberName.hasSuffix(".lzma") {
            algorithm = COMPRESSION_LZMA
        } else {
            throw NSError(domain: "LCCertSignDeb", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "不支持的 deb 压缩格式：\(memberName)"])
        }
        // gzip wrapper: skip header, raw deflate via zlib stream.
        var payload = data
        if memberName.hasSuffix(".gz"), data.count > 18 {
            payload = data.subdata(in: 10..<(data.count - 8))
        }
        var capacity = max(data.count * 8, 1 << 20)
        for _ in 0..<6 {
            var output = Data(count: capacity)
            let written = output.withUnsafeMutableBytes { dst -> Int in
                payload.withUnsafeBytes { src -> Int in
                    guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return 0
                    }
                    return compression_decode_buffer(
                        dstBase, capacity, srcBase, payload.count, nil, algorithm)
                }
            }
            if written > 0, written < capacity {
                output.count = written
                return output
            }
            capacity *= 4
        }
        throw NSError(domain: "LCCertSignDeb", code: 5,
                      userInfo: [NSLocalizedDescriptionKey: "deb 解压失败"])
    }

    private static func tarFiles(_ data: Data) -> [(name: String, data: Data)] {
        let bytes = [UInt8](data)
        var files: [(String, Data)] = []
        var pos = 0
        var longName: String? = nil
        while pos + 512 <= bytes.count {
            let header = bytes[pos..<(pos + 512)]
            if header.allSatisfy({ $0 == 0 }) { break }
            var name = String(decoding: header[0..<100].prefix { $0 != 0 }, as: UTF8.self)
            let prefix = String(decoding: header[345..<500].prefix { $0 != 0 }, as: UTF8.self)
            if !prefix.isEmpty { name = prefix + "/" + name }
            let sizeText = String(decoding: header[124..<136], as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: " \0"))
            let size = Int(sizeText, radix: 8) ?? 0
            let type = header[156]
            let bodyStart = pos + 512
            guard bodyStart + size <= bytes.count else { break }
            let body = Data(bytes[bodyStart..<(bodyStart + size)])
            if type == UInt8(ascii: "L") {
                longName = String(decoding: body.prefix { $0 != 0 }, as: UTF8.self)
            } else if type == UInt8(ascii: "0") || type == 0 {
                files.append((longName ?? name, body))
                longName = nil
            }
            pos = bodyStart + ((size + 511) / 512) * 512
        }
        return files
    }
}
