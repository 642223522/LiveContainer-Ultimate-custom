//
//  HostPluginZip.swift
//  LiveContainerSwiftUI
//
//  Minimal ZIP reader for importing host plugins packaged as .zip
//  (a .lcplugin / .framework bundle zipped up, or the bundle's
//  contents zipped at the root). iOS has no public unzip API, so
//  this parses the central directory itself and inflates DEFLATE
//  entries with the Compression framework. Own implementation.
//
//  Deliberately narrow, and it fails loudly outside that scope:
//  stored + DEFLATE entries only, no encryption, no multi-disk,
//  no ZIP64 (a >4 GB host plugin is not a thing we accept).
//  Every entry is CRC32-checked, entry paths cannot escape the
//  destination (no absolute paths, no "..", no symlinks), and
//  entry-count / total-size caps stop zip bombs before writing.
//

import Compression
import Foundation

enum LCHostPluginZipError: LocalizedError {
    case notAZip(String)
    case unsupported(String)
    case corrupt(String)
    case unsafePath(String)
    case tooLarge(String)

    var errorDescription: String? {
        switch self {
        case .notAZip(let name):
            return "「\(name)」不是有效的 zip 文件"
        case .unsupported(let detail):
            return "不支持的 zip 格式：\(detail)"
        case .corrupt(let detail):
            return "zip 文件损坏：\(detail)"
        case .unsafePath(let path):
            return "zip 内含不安全路径，已拒绝：\(path)"
        case .tooLarge(let detail):
            return "zip 过大，已拒绝：\(detail)"
        }
    }
}

enum LCHostPluginZip {
    /// Hard caps. A host plugin bundle is a dylib + manifest;
    /// anything near these limits is not a plugin.
    static let maxZipBytes: Int64 = 512 * 1024 * 1024
    static let maxTotalUncompressedBytes: Int64 = 1024 * 1024 * 1024
    static let maxEntries = 10_000

    /// Extract `zipURL` into `destination` (created if needed).
    /// Throws without leaving a usable partial bundle behind is the
    /// caller's job: extract into a staging directory and only move
    /// the result into place after validation.
    static func extract(zipAt zipURL: URL, to destination: URL,
                        fileManager: FileManager = .default) throws {
        let attributes = try? fileManager.attributesOfItem(atPath: zipURL.path)
        if let size = (attributes?[.size] as? NSNumber)?.int64Value,
           size > maxZipBytes {
            throw LCHostPluginZipError.tooLarge(
                "压缩包 \(size) 字节，上限 \(maxZipBytes) 字节")
        }
        let data = try Data(contentsOf: zipURL, options: [.mappedIfSafe])
        let entries = try parseCentralDirectory(data, zipName: zipURL.lastPathComponent)
        guard entries.count <= maxEntries else {
            throw LCHostPluginZipError.tooLarge(
                "共 \(entries.count) 个条目，上限 \(maxEntries) 个")
        }
        let totalUncompressed = entries.reduce(Int64(0)) { $0 + Int64($1.uncompressedSize) }
        guard totalUncompressed <= maxTotalUncompressedBytes else {
            throw LCHostPluginZipError.tooLarge(
                "解压后 \(totalUncompressed) 字节，上限 \(maxTotalUncompressedBytes) 字节")
        }

        try fileManager.createDirectory(at: destination,
                                        withIntermediateDirectories: true)
        let destinationPath = destination.standardizedFileURL.path
        for entry in entries {
            let relativePath = try sanitizedRelativePath(entry.name)
            guard let relativePath = relativePath else { continue } // e.g. "./"
            let target = destination.appendingPathComponent(relativePath)
            // Belt and braces on top of component checks: the
            // resolved target must stay under the destination.
            guard target.standardizedFileURL.path.hasPrefix(destinationPath + "/") else {
                throw LCHostPluginZipError.unsafePath(entry.name)
            }
            if entry.isDirectory {
                try fileManager.createDirectory(at: target,
                                                withIntermediateDirectories: true)
                continue
            }
            let contents = try entryContents(entry, in: data)
            guard crc32(contents) == entry.crc32 else {
                throw LCHostPluginZipError.corrupt("条目 \(entry.name) CRC32 校验失败")
            }
            try fileManager.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try contents.write(to: target, options: [.atomic])
            // Preserve the unix mode (the plugin executable needs
            // its +x bit), minus setuid/setgid/sticky.
            let mode = entry.unixMode & 0o777
            if mode != 0 {
                try? fileManager.setAttributes(
                    [.posixPermissions: NSNumber(value: mode)],
                    ofItemAtPath: target.path)
            }
        }
    }

    // MARK: - Central directory parsing

    private struct Entry {
        var name: String
        var method: UInt16
        var crc32: UInt32
        var compressedSize: Int
        var uncompressedSize: Int
        var localHeaderOffset: Int
        var unixMode: Int
        var isDirectory: Bool { name.hasSuffix("/") }
    }

    private static func parseCentralDirectory(_ data: Data, zipName: String) throws -> [Entry] {
        // End Of Central Directory record: signature 0x06054b50,
        // searched from the end (comment can be up to 64 KB).
        let eocdSignature: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        guard data.count >= 22 else { throw LCHostPluginZipError.notAZip(zipName) }
        let searchStart = max(0, data.count - 22 - 65_535)
        var eocdOffset: Int?
        var cursor = data.count - 22
        while cursor >= searchStart {
            if Array(data[cursor..<(cursor + 4)]) == eocdSignature {
                let commentLength = Int(readUInt16(data, at: cursor + 20))
                if cursor + 22 + commentLength == data.count {
                    eocdOffset = cursor
                    break
                }
            }
            cursor -= 1
        }
        guard let eocd = eocdOffset else { throw LCHostPluginZipError.notAZip(zipName) }

        let diskNumber = readUInt16(data, at: eocd + 4)
        let centralDisk = readUInt16(data, at: eocd + 6)
        let entryCount = Int(readUInt16(data, at: eocd + 10))
        let centralSize = readUInt32(data, at: eocd + 12)
        let centralOffset = readUInt32(data, at: eocd + 16)
        guard diskNumber == 0, centralDisk == 0 else {
            throw LCHostPluginZipError.unsupported("多磁盘分卷 zip")
        }
        guard entryCount != 0xFFFF, centralSize != 0xFFFF_FFFF,
              centralOffset != 0xFFFF_FFFF else {
            throw LCHostPluginZipError.unsupported("ZIP64")
        }
        guard Int(centralOffset) + Int(centralSize) <= data.count else {
            throw LCHostPluginZipError.corrupt("中央目录超出文件范围")
        }

        var entries: [Entry] = []
        var offset = Int(centralOffset)
        for _ in 0..<entryCount {
            guard offset + 46 <= data.count,
                  readUInt32(data, at: offset) == 0x0201_4B50 else {
                throw LCHostPluginZipError.corrupt("中央目录条目签名不符")
            }
            let flags = readUInt16(data, at: offset + 8)
            let method = readUInt16(data, at: offset + 10)
            let crc = readUInt32(data, at: offset + 16)
            let compressedSize = readUInt32(data, at: offset + 20)
            let uncompressedSize = readUInt32(data, at: offset + 24)
            let nameLength = Int(readUInt16(data, at: offset + 28))
            let extraLength = Int(readUInt16(data, at: offset + 30))
            let commentLength = Int(readUInt16(data, at: offset + 32))
            let externalAttributes = readUInt32(data, at: offset + 38)
            let localOffset = readUInt32(data, at: offset + 42)
            let nameStart = offset + 46
            guard nameStart + nameLength + extraLength + commentLength <= data.count else {
                throw LCHostPluginZipError.corrupt("中央目录条目超出文件范围")
            }
            let nameData = data[nameStart..<(nameStart + nameLength)]
            // Bit 11 of the flags marks UTF-8 names; otherwise the
            // spec says CP437, but plugin zips in the wild are
            // UTF-8 or plain ASCII either way.
            let name = String(bytes: nameData, encoding: .utf8)
                ?? String(bytes: nameData, encoding: .isoLatin1)
                ?? ""
            offset = nameStart + nameLength + extraLength + commentLength

            guard flags & 0x0001 == 0 else {
                throw LCHostPluginZipError.unsupported("加密条目 \(name)")
            }
            guard compressedSize != 0xFFFF_FFFF, uncompressedSize != 0xFFFF_FFFF,
                  localOffset != 0xFFFF_FFFF else {
                throw LCHostPluginZipError.unsupported("ZIP64 条目 \(name)")
            }
            guard method == 0 || method == 8 else {
                throw LCHostPluginZipError.unsupported(
                    "压缩方法 \(method)（条目 \(name)），只支持 stored / DEFLATE")
            }
            let unixMode = Int(externalAttributes >> 16)
            if unixMode & 0o170000 == 0o120000 {
                throw LCHostPluginZipError.unsafePath("\(name)（符号链接）")
            }
            entries.append(Entry(
                name: name, method: method, crc32: crc,
                compressedSize: Int(compressedSize),
                uncompressedSize: Int(uncompressedSize),
                localHeaderOffset: Int(localOffset),
                unixMode: unixMode))
        }
        return entries
    }

    private static func entryContents(_ entry: Entry, in data: Data) throws -> Data {
        // Sizes/CRC come from the central directory (the local
        // header's copies may be zero when a data descriptor is
        // used); only the name/extra lengths are read locally to
        // find where the compressed bytes start.
        let offset = entry.localHeaderOffset
        guard offset + 30 <= data.count,
              readUInt32(data, at: offset) == 0x0403_4B50 else {
            throw LCHostPluginZipError.corrupt("条目 \(entry.name) 本地头签名不符")
        }
        let nameLength = Int(readUInt16(data, at: offset + 26))
        let extraLength = Int(readUInt16(data, at: offset + 28))
        let dataStart = offset + 30 + nameLength + extraLength
        let dataEnd = dataStart + entry.compressedSize
        guard dataStart >= 0, dataEnd <= data.count else {
            throw LCHostPluginZipError.corrupt("条目 \(entry.name) 数据超出文件范围")
        }
        let compressed = data[dataStart..<dataEnd]
        switch entry.method {
        case 0:
            guard compressed.count == entry.uncompressedSize else {
                throw LCHostPluginZipError.corrupt("条目 \(entry.name) 大小不符")
            }
            return Data(compressed)
        case 8:
            return try inflate(compressed,
                               expectedSize: entry.uncompressedSize,
                               entryName: entry.name)
        default:
            throw LCHostPluginZipError.unsupported("压缩方法 \(entry.method)")
        }
    }

    private static func inflate(_ compressed: Data, expectedSize: Int,
                                entryName: String) throws -> Data {
        if expectedSize == 0 { return Data() }
        var output = [UInt8](repeating: 0, count: expectedSize)
        let written: Int = compressed.withUnsafeBytes { source in
            guard let sourceBase = source.baseAddress else { return 0 }
            return output.withUnsafeMutableBufferPointer { destination in
                guard let destinationBase = destination.baseAddress else { return 0 }
                // COMPRESSION_ZLIB is the raw DEFLATE stream ZIP uses.
                return compression_decode_buffer(
                    destinationBase, expectedSize,
                    sourceBase.assumingMemoryBound(to: UInt8.self),
                    compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == expectedSize else {
            throw LCHostPluginZipError.corrupt(
                "条目 \(entryName) 解压失败（得到 \(written)/\(expectedSize) 字节）")
        }
        return Data(output)
    }

    // MARK: - Path safety

    /// Returns a safe relative path, or nil for entries that name
    /// the destination itself ("./"). Throws on anything that
    /// could escape: absolute paths, "..", backslash separators.
    private static func sanitizedRelativePath(_ name: String) throws -> String? {
        guard !name.hasPrefix("/"), !name.contains("\\") else {
            throw LCHostPluginZipError.unsafePath(name)
        }
        let components = name.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0 != "." }
        guard !components.contains("..") else {
            throw LCHostPluginZipError.unsafePath(name)
        }
        if components.isEmpty { return nil }
        // macOS Finder zips carry __MACOSX/._* resource-fork
        // sidecars; they are not part of the plugin bundle.
        if components.first == "__MACOSX"
            || components.last?.hasPrefix("._") == true {
            return nil
        }
        return components.joined(separator: "/")
    }

    // MARK: - Little-endian readers / CRC32

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
        }
        return crc
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}
