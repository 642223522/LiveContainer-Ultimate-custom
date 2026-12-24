//
//  HostCertSignZip.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V20: IPA zip writer for HostCertSignEngine, the
//  host replacement for the guest FileManager.zipAppBundle
//  (快速 = stored, 标准 = deflate; see
//  SideStorePatches/sidestore-6c257acf-certsign.patch).
//  Writes Payload/<App>.app/... and nothing else, mirroring
//  the guest pair: top-level iTunesMetadata.plist /
//  SwiftSupport from the source IPA are not carried over.
//
//  Deliberately dependency-free: CRC32 is table-driven here,
//  deflate is the system Compression framework's raw-deflate
//  stream (COMPRESSION_ZLIB, the same raw format
//  LCCertSignView's deb reader inflates). No ZIPFoundation,
//  no libarchive write side. Files are streamed in chunks
//  and the local header is patched in place afterwards, so
//  a multi-GB game IPA never sits in memory and no data
//  descriptor is emitted. ZIP64 extra fields are written
//  when a size, offset, or entry count needs them. Unix
//  mode (including the executable bit) and symlinks are
//  preserved; directory entries are written so empty
//  directories survive.
//
//  UNVERIFIED on device: no build or install test has run
//  against this writer yet (see README.md in this folder).
//

import Compression
import Foundation

enum HostCertSignZip {

    enum Compression {
        /// 快速: method 0, bytes copied as-is.
        case stored
        /// 标准: method 8, raw deflate. Incompressible files
        /// can come out slightly larger than stored; there is
        /// no per-file fallback because data is streamed
        /// straight into the archive.
        case deflate
    }

    /// Zips `appURL` as Payload/<App>.app/... into
    /// `outputURL`, replacing any existing file. On error
    /// the partial output is removed and the error rethrown.
    static func zipAppBundle(appURL: URL,
                             to outputURL: URL,
                             compression: Compression) throws {
        let fm = FileManager.default
        let entries = try collectEntries(appURL: appURL)
        try fm.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }
        guard fm.createFile(atPath: outputURL.path, contents: nil) else {
            throw HostCertSignError.message(
                "无法创建输出文件：\(outputURL.lastPathComponent)")
        }
        do {
            let handle = try FileHandle(forWritingTo: outputURL)
            defer { try? handle.close() }
            var records: [CentralRecord] = []
            records.reserveCapacity(entries.count)
            for entry in entries {
                records.append(try writeEntry(
                    entry, compression: compression, to: handle))
            }
            try writeCentralDirectory(records, to: handle)
        } catch {
            try? fm.removeItem(at: outputURL)
            throw error
        }
    }

    // MARK: - Entry collection

    private struct Entry {
        /// Archive name, "/" separated, directories end in "/".
        var name: String
        var url: URL
        var isDirectory: Bool
        var isSymlink: Bool
        var fileSize: UInt64
        var modificationDate: Date?
        /// Unix mode including file type, for external attrs.
        var unixMode: UInt32
    }

    private static func collectEntries(appURL: URL) throws -> [Entry] {
        let fm = FileManager.default
        let appName = appURL.lastPathComponent
        guard appName.hasSuffix(".app") else {
            throw HostCertSignError.message("打包对象不是 .app：\(appName)")
        }
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey,
        ]
        func makeEntry(name: String, url: URL) -> Entry? {
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isSymlink = values?.isSymbolicLink ?? false
            let isDirectory = !isSymlink && (values?.isDirectory ?? false)
            let isRegular = values?.isRegularFile ?? false
            // Sockets, fifos, devices: not representable in a
            // zip and never part of a valid .app; skip them
            // rather than failing the whole package.
            guard isSymlink || isDirectory || isRegular else { return nil }
            let permissions = ((try? fm.attributesOfItem(atPath: url.path))?[.posixPermissions]
                as? NSNumber)?.uint32Value
            let mode: UInt32
            if isSymlink {
                mode = 0o120777
            } else if isDirectory {
                mode = 0o040000 | ((permissions ?? 0o755) & 0o7777)
            } else {
                mode = 0o100000 | ((permissions ?? 0o644) & 0o7777)
            }
            return Entry(
                name: isDirectory && !name.hasSuffix("/") ? name + "/" : name,
                url: url,
                isDirectory: isDirectory,
                isSymlink: isSymlink,
                fileSize: UInt64(max(values?.fileSize ?? 0, 0)),
                modificationDate: values?.contentModificationDate,
                unixMode: mode)
        }

        guard let app = makeEntry(name: "Payload/\(appName)", url: appURL),
              app.isDirectory else {
            throw HostCertSignError.message("打包对象不存在或不是目录：\(appName)")
        }
        var entries: [Entry] = [
            // Payload/ itself: borrow the .app's date.
            Entry(name: "Payload/", url: appURL, isDirectory: true,
                  isSymlink: false, fileSize: 0,
                  modificationDate: app.modificationDate,
                  unixMode: 0o040755),
            app,
        ]

        let baseComponents = appURL.standardizedFileURL.pathComponents
        var children: [Entry] = []
        if let enumerator = fm.enumerator(
            at: appURL, includingPropertiesForKeys: keys, options: []) {
            for case let url as URL in enumerator {
                let components = url.standardizedFileURL.pathComponents
                guard components.count > baseComponents.count,
                      Array(components.prefix(baseComponents.count)) == baseComponents
                else { continue }
                let relative = components.dropFirst(baseComponents.count)
                    .joined(separator: "/")
                if let entry = makeEntry(
                    name: "Payload/\(appName)/\(relative)", url: url) {
                    children.append(entry)
                }
            }
        }
        // Deterministic order; a directory sorts before its
        // contents because its name is a prefix of theirs.
        children.sort { $0.name < $1.name }
        entries.append(contentsOf: children)
        return entries
    }

    // MARK: - Local entries

    private struct CentralRecord {
        var name: Data
        var method: UInt16
        var crc: UInt32
        var compressedSize: UInt64
        var uncompressedSize: UInt64
        var localHeaderOffset: UInt64
        var dosTime: UInt16
        var dosDate: UInt16
        var externalAttributes: UInt32
        var versionNeeded: UInt16
    }

    private static let zip64Threshold: UInt64 = 0xFFFF_FFFF
    /// Deflate can expand incompressible data by roughly
    /// 5 bytes per 64 KB block, so a file just under 4 GB
    /// can cross the limit compressed. Decide ZIP64 with a
    /// margin well above that expansion.
    private static let zip64LocalThreshold: UInt64 = 0xFF00_0000

    private static func writeEntry(_ entry: Entry,
                                   compression: Compression,
                                   to handle: FileHandle) throws -> CentralRecord {
        let nameData = Data(entry.name.utf8)
        let (dosTime, dosDate) = dosDateTime(entry.modificationDate)
        let offset = try handle.offset()

        // Method decision up front: directories, symlinks,
        // and empty files are always stored.
        let useDeflate = compression == .deflate
            && !entry.isDirectory && !entry.isSymlink && entry.fileSize > 0
        let method: UInt16 = useDeflate ? 8 : 0
        let needsZip64 = entry.fileSize >= zip64LocalThreshold
            || offset >= zip64LocalThreshold
        let versionNeeded: UInt16 = needsZip64 ? 45 : (useDeflate ? 20 : 10)

        // Local header with placeholder CRC/sizes, patched
        // after the data is streamed (the output is a regular
        // seekable file, so no data descriptor is needed).
        var header = Data()
        header.appendLE(UInt32(0x0403_4B50))       // local file header
        header.appendLE(versionNeeded)
        header.appendLE(UInt16(0x0800))            // UTF-8 names
        header.appendLE(method)
        header.appendLE(dosTime)
        header.appendLE(dosDate)
        header.appendLE(UInt32(0))                 // CRC, patched
        header.appendLE(needsZip64 ? UInt32(0xFFFF_FFFF) : UInt32(0))
        header.appendLE(needsZip64 ? UInt32(0xFFFF_FFFF) : UInt32(0))
        header.appendLE(UInt16(nameData.count))
        header.appendLE(UInt16(needsZip64 ? 20 : 0))  // extra length
        header.append(nameData)
        if needsZip64 {
            header.appendLE(UInt16(0x0001))        // ZIP64 extra
            header.appendLE(UInt16(16))
            header.appendLE(UInt64(0))             // uncompressed, patched
            header.appendLE(UInt64(0))             // compressed, patched
        }
        try handle.write(contentsOf: header)

        var crc = CRC32()
        var uncompressed: UInt64 = 0
        var compressed: UInt64 = 0
        if entry.isDirectory {
            // No data.
        } else if entry.isSymlink {
            let target = try FileManager.default
                .destinationOfSymbolicLink(atPath: entry.url.path)
            let data = Data(target.utf8)
            crc.update(data)
            uncompressed = UInt64(data.count)
            compressed = uncompressed
            try handle.write(contentsOf: data)
        } else if useDeflate {
            (uncompressed, compressed) = try deflateFile(
                entry.url, crc: &crc, to: handle)
        } else {
            (uncompressed, compressed) = try copyFile(
                entry.url, crc: &crc, to: handle)
        }

        // Patch CRC + sizes into the local header, then seek
        // back to the end of the entry data.
        let dataEnd = try handle.offset()
        try handle.seek(toOffset: offset + 14)
        var patch = Data()
        patch.appendLE(crc.value)
        patch.appendLE(needsZip64 ? UInt32(0xFFFF_FFFF)
                                  : UInt32(truncatingIfNeeded: compressed))
        patch.appendLE(needsZip64 ? UInt32(0xFFFF_FFFF)
                                  : UInt32(truncatingIfNeeded: uncompressed))
        try handle.write(contentsOf: patch)
        if needsZip64 {
            try handle.seek(toOffset: offset + 30 + UInt64(nameData.count) + 4)
            var extra = Data()
            extra.appendLE(uncompressed)
            extra.appendLE(compressed)
            try handle.write(contentsOf: extra)
        }
        try handle.seek(toOffset: dataEnd)

        return CentralRecord(
            name: nameData, method: method, crc: crc.value,
            compressedSize: compressed, uncompressedSize: uncompressed,
            localHeaderOffset: offset, dosTime: dosTime, dosDate: dosDate,
            externalAttributes: entry.unixMode << 16,
            versionNeeded: versionNeeded)
    }

    private static func copyFile(_ url: URL,
                                 crc: inout CRC32,
                                 to handle: FileHandle) throws -> (UInt64, UInt64) {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var total: UInt64 = 0
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            crc.update(chunk)
            total += UInt64(chunk.count)
            try handle.write(contentsOf: chunk)
        }
        return (total, total)
    }

    /// Raw-deflate streams the file through the Compression
    /// framework. COMPRESSION_ZLIB is the raw DEFLATE format
    /// zip method 8 expects (no zlib header/trailer), the
    /// same assumption LCCertSignView's deb reader makes.
    private static func deflateFile(_ url: URL,
                                    crc: inout CRC32,
                                    to handle: FileHandle) throws -> (UInt64, UInt64) {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }

        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(
            stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
            == COMPRESSION_STATUS_OK else {
            throw HostCertSignError.message("deflate 初始化失败：\(url.lastPathComponent)")
        }
        defer { compression_stream_destroy(stream) }

        var uncompressed: UInt64 = 0
        var compressed: UInt64 = 0
        let outputCapacity = 256 << 10
        var output = Data(count: outputCapacity)

        // Runs the stream until it stops producing output.
        // With finalize set, runs until COMPRESSION_STATUS_END.
        func pump(finalize: Bool) throws {
            while true {
                if !finalize, stream.pointee.src_size == 0 { return }
                var status = COMPRESSION_STATUS_OK
                var produced = 0
                output.withUnsafeMutableBytes { raw in
                    stream.pointee.dst_ptr =
                        raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    stream.pointee.dst_size = outputCapacity
                    // COMPRESSION_STREAM_FINALIZE == 0x0001.
                    let flags = compression_stream_flags(rawValue: finalize ? 1 : 0)
                    status = compression_stream_process(stream, flags)
                    produced = outputCapacity - stream.pointee.dst_size
                }
                if produced > 0 {
                    try handle.write(contentsOf: output.prefix(produced))
                    compressed += UInt64(produced)
                }
                if finalize {
                    if status == COMPRESSION_STATUS_END { return }
                    guard status == COMPRESSION_STATUS_OK else {
                        throw HostCertSignError.message(
                            "deflate 压缩失败：\(url.lastPathComponent)")
                    }
                } else {
                    guard status == COMPRESSION_STATUS_OK else {
                        throw HostCertSignError.message(
                            "deflate 压缩失败：\(url.lastPathComponent)")
                    }
                    if produced == 0, stream.pointee.src_size > 0 {
                        // No progress with input pending: treat
                        // as failure instead of spinning.
                        throw HostCertSignError.message(
                            "deflate 压缩无进展：\(url.lastPathComponent)")
                    }
                }
            }
        }

        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            crc.update(chunk)
            uncompressed += UInt64(chunk.count)
            // src_ptr must stay valid while pumping, so pump
            // inside withUnsafeBytes. pump is throwing and
            // withUnsafeBytes rethrows, which Swift allows.
            try chunk.withUnsafeBytes { raw in
                stream.pointee.src_ptr =
                    raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                stream.pointee.src_size = chunk.count
                try pump(finalize: false)
            }
        }
        stream.pointee.src_size = 0
        try pump(finalize: true)
        return (uncompressed, compressed)
    }

    // MARK: - Central directory

    private static func writeCentralDirectory(
        _ records: [CentralRecord], to handle: FileHandle) throws {
        let centralOffset = try handle.offset()
        for record in records {
            // ZIP64 extra carries, in order, only the fields
            // that overflow their 32-bit central slots.
            var extra = Data()
            var extraValues: [UInt64] = []
            if record.uncompressedSize >= zip64Threshold {
                extraValues.append(record.uncompressedSize)
            }
            if record.compressedSize >= zip64Threshold {
                extraValues.append(record.compressedSize)
            }
            if record.localHeaderOffset >= zip64Threshold {
                extraValues.append(record.localHeaderOffset)
            }
            if !extraValues.isEmpty {
                extra.appendLE(UInt16(0x0001))
                extra.appendLE(UInt16(extraValues.count * 8))
                for value in extraValues { extra.appendLE(value) }
            }
            let versionNeeded = extraValues.isEmpty
                ? record.versionNeeded : max(record.versionNeeded, 45)

            var central = Data()
            central.appendLE(UInt32(0x0201_4B50))  // central directory
            central.appendLE(UInt16((3 << 8) | 45))  // made by: Unix, 4.5
            central.appendLE(versionNeeded)
            central.appendLE(UInt16(0x0800))       // UTF-8 names
            central.appendLE(record.method)
            central.appendLE(record.dosTime)
            central.appendLE(record.dosDate)
            central.appendLE(record.crc)
            central.appendLE(record.compressedSize >= zip64Threshold
                ? UInt32(0xFFFF_FFFF)
                : UInt32(truncatingIfNeeded: record.compressedSize))
            central.appendLE(record.uncompressedSize >= zip64Threshold
                ? UInt32(0xFFFF_FFFF)
                : UInt32(truncatingIfNeeded: record.uncompressedSize))
            central.appendLE(UInt16(record.name.count))
            central.appendLE(UInt16(extra.count))
            central.appendLE(UInt16(0))            // comment length
            central.appendLE(UInt16(0))            // disk number start
            central.appendLE(UInt16(0))            // internal attributes
            central.appendLE(record.externalAttributes)
            central.appendLE(record.localHeaderOffset >= zip64Threshold
                ? UInt32(0xFFFF_FFFF)
                : UInt32(truncatingIfNeeded: record.localHeaderOffset))
            central.append(record.name)
            central.append(extra)
            try handle.write(contentsOf: central)
        }
        let centralSize = try handle.offset() - centralOffset
        let count = UInt64(records.count)
        let needsZip64End = count >= 0xFFFF
            || centralOffset >= zip64Threshold
            || centralSize >= zip64Threshold

        if needsZip64End {
            let zip64EndOffset = try handle.offset()
            var zip64End = Data()
            zip64End.appendLE(UInt32(0x0606_4B50))  // ZIP64 EOCD
            zip64End.appendLE(UInt64(44))           // size of remainder
            zip64End.appendLE(UInt16((3 << 8) | 45))
            zip64End.appendLE(UInt16(45))
            zip64End.appendLE(UInt32(0))            // this disk
            zip64End.appendLE(UInt32(0))            // central disk
            zip64End.appendLE(count)
            zip64End.appendLE(count)
            zip64End.appendLE(centralSize)
            zip64End.appendLE(centralOffset)
            try handle.write(contentsOf: zip64End)

            var locator = Data()
            locator.appendLE(UInt32(0x0706_4B50))   // ZIP64 locator
            locator.appendLE(UInt32(0))
            locator.appendLE(zip64EndOffset)
            locator.appendLE(UInt32(1))             // total disks
            try handle.write(contentsOf: locator)
        }

        var end = Data()
        end.appendLE(UInt32(0x0605_4B50))           // EOCD
        end.appendLE(UInt16(0))
        end.appendLE(UInt16(0))
        end.appendLE(count >= 0xFFFF ? UInt16(0xFFFF)
                                     : UInt16(truncatingIfNeeded: count))
        end.appendLE(count >= 0xFFFF ? UInt16(0xFFFF)
                                     : UInt16(truncatingIfNeeded: count))
        end.appendLE(centralSize >= zip64Threshold
            ? UInt32(0xFFFF_FFFF)
            : UInt32(truncatingIfNeeded: centralSize))
        end.appendLE(centralOffset >= zip64Threshold
            ? UInt32(0xFFFF_FFFF)
            : UInt32(truncatingIfNeeded: centralOffset))
        end.appendLE(UInt16(0))                     // comment length
        try handle.write(contentsOf: end)
    }

    // MARK: - CRC32 + DOS time

    /// Standard zip CRC-32 (IEEE, reflected, poly
    /// 0xEDB88320), table generated once.
    private struct CRC32 {
        private static let table: [UInt32] = (0..<256).map { index in
            var value = UInt32(index)
            for _ in 0..<8 {
                value = value & 1 != 0
                    ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
            }
            return value
        }
        private var state: UInt32 = 0xFFFF_FFFF
        var value: UInt32 { state ^ 0xFFFF_FFFF }
        mutating func update(_ data: Data) {
            var current = state
            for byte in data {
                current = Self.table[Int((current ^ UInt32(byte)) & 0xFF)]
                    ^ (current >> 8)
            }
            state = current
        }
    }

    private static func dosDateTime(_ date: Date?) -> (UInt16, UInt16) {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date ?? Date())
        let year = min(max(components.year ?? 1980, 1980), 2107)
        let dosDate = UInt16(
            ((year - 1980) << 9)
            | ((components.month ?? 1) << 5)
            | (components.day ?? 1))
        let dosTime = UInt16(
            ((components.hour ?? 0) << 11)
            | ((components.minute ?? 0) << 5)
            | ((components.second ?? 0) / 2))
        return (dosTime, dosDate)
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }
    mutating func appendLE(_ value: UInt32) {
        appendLE(UInt16(truncatingIfNeeded: value))
        appendLE(UInt16(truncatingIfNeeded: value >> 16))
    }
    mutating func appendLE(_ value: UInt64) {
        appendLE(UInt32(truncatingIfNeeded: value))
        appendLE(UInt32(truncatingIfNeeded: value >> 32))
    }
}
