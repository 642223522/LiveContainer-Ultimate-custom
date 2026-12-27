// LCGnoixJITBridge.swift — 缝合怪 V30
// Gnoix JIT 块与既有缝合怪状态之间的桥：
// ① 配对双槽（经典+远程，Keychain）合并成 Gnoix PairingFile，双槽保留互不覆盖；
// ② 自身 CS_DEBUGGED 检测（替代 Gnoix LCMachOHelper）；
// ③ ProcessInfo.gnoixHasTXM（抽自 Gnoix GnoixContainerManager.swift，AGPL-3.0，
//    commit 1568aed；修改：无，逐字保留判定逻辑）。
// 本文件只在用户点连接/挂载/带 JIT 启动时被调用，不做任何自动检测。

import Foundation
import Darwin

enum LCGnoixJITBridge {

    /// 双槽原始数据合并为一份 PairingFile：经典键（HostCertificate 等）+
    /// 远程键（identifier/public_key/private_key/alt_irk）同表，
    /// ensureConnected 按有无自动选 CoreDeviceProxy / RemotePairing 路由。
    /// 任一槽为空只用另一槽；两槽皆空或都认不出返回 nil。
    @MainActor
    static func currentPairingFile() -> PairingFile? {
        var merged: [String: Any] = [:]
        if let classic = LCPairingManager.shared.rawPairingData(for: .classic),
           let dict = plistDict(classic) {
            for (key, value) in dict { merged[key] = value }
        }
        if let remote = LCPairingManager.shared.rawPairingData(for: .remote),
           let dict = normalizedRemoteDict(remote) {
            for (key, value) in dict { merged[key] = value }
        }
        guard !merged.isEmpty,
              let data = try? PropertyListSerialization.data(
                fromPropertyList: merged, format: .xml, options: 0),
              let pairing = try? PairingFile.parse(from: data),
              pairing.hasValidCredentials else {
            return nil
        }
        return pairing
    }

    /// V46: 只认真 UDID 格式（25 位带横线 / 40 位 hex）。
    /// 远程配对只有 identifier（UUID），PairingFile.parse 会拿它
    /// 兜底 udid 字段——那不是 UDID，绝不能发给门户 deviceNumber
    /// （真机 resultCode=35）。扫双槽原始字典的 UDID 类字段 +
    /// 合并结果，格式不对一律当没有。
    @MainActor
    static func validDeviceUDID() -> String? {
        func valid(_ s: String?) -> String? {
            guard let s else { return nil }
            let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return PairingFile.isValidUDIDFormat(clean) &&
                clean.allSatisfy { $0.isHexDigit || $0 == "-" } ? clean : nil
        }
        for slot in [LCPairingChannel.classic, .remote] {
            guard let raw = LCPairingManager.shared.rawPairingData(for: slot),
                  let dict = plistDict(raw) ?? normalizedRemoteDict(raw) else { continue }
            for key in ["UDID", "UniqueDeviceID", "DeviceUDID", "DeviceID"] {
                if let hit = valid(dict[key] as? String) { return hit }
            }
        }
        return valid(currentPairingFile()?.udid)
    }

    private static func plistDict(_ raw: Data) -> [String: Any]? {
        if let plist = try? PropertyListSerialization.propertyList(
            from: raw, options: [], format: nil) as? [String: Any] {
            return plist
        }
        if let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] {
            return json
        }
        return nil
    }

    /// 远程配对各家键名不一（camelCase/snake_case、Data/base64/hex、嵌套
    /// remotePairing），归一成 identifier/public_key/private_key/alt_irk。
    /// （沿用 V28/V29 LCRSDJIT.normalizePairing 的识别逻辑，改输出字典。）
    private static func normalizedRemoteDict(_ raw: Data) -> [String: Any]? {
        var root: Any?
        if let plist = try? PropertyListSerialization.propertyList(
            from: raw, options: [], format: nil) {
            root = plist
        } else if let json = try? JSONSerialization.jsonObject(with: raw) {
            root = json
        }
        guard let root, let dict = findPairingDict(root, depth: 0) else {
            // 认不出嵌套结构时，若本身是 plist 字典就原样交给合并表
            return plistDict(raw)
        }
        func value(_ names: [String]) -> Any? {
            for name in names where dict[name] != nil { return dict[name] }
            return nil
        }
        var out: [String: Any] = [:]
        if let identifier = value(["identifier"]) as? String {
            out["identifier"] = identifier
        }
        if let pub = dataValue(value(["public_key", "publicKey"])) {
            out["public_key"] = pub
        }
        if let priv = dataValue(value(["private_key", "privateKey"])) {
            out["private_key"] = priv
        }
        if let alt = dataValue(value(["alt_irk", "altIrk", "altIRK"])) {
            out["alt_irk"] = alt
        }
        // 同表可能还带经典键，一并保留（不覆盖已归一的远程键）
        for (key, value) in dict where out[key] == nil {
            out[key] = value
        }
        return out.isEmpty ? nil : out
    }

    private static func findPairingDict(_ value: Any, depth: Int) -> [String: Any]? {
        guard depth <= 4 else { return nil }
        if let dict = value as? [String: Any] {
            let keys = Set(dict.keys)
            if keys.contains("identifier"),
               keys.contains("privateKey") || keys.contains("private_key")
                || keys.contains("publicKey") || keys.contains("public_key") {
                return dict
            }
            for child in dict.values {
                if let hit = findPairingDict(child, depth: depth + 1) { return hit }
            }
        } else if let dict = value as? NSDictionary {
            var converted: [String: Any] = [:]
            for (k, v) in dict { if let k = k as? String { converted[k] = v } }
            return findPairingDict(converted, depth: depth)
        } else if let array = value as? [Any] {
            for child in array {
                if let hit = findPairingDict(child, depth: depth + 1) { return hit }
            }
        }
        return nil
    }

    private static func dataValue(_ value: Any?) -> Data? {
        if let data = value as? Data { return data }
        if let string = value as? String {
            if let data = Data(base64Encoded: string) { return data }
            let hex = string.filter { $0.isHexDigit }
            if hex.count % 2 == 0, !hex.isEmpty {
                var data = Data()
                var index = hex.startIndex
                while index < hex.endIndex {
                    let next = hex.index(index, offsetBy: 2)
                    if let byte = UInt8(hex[index..<next], radix: 16) {
                        data.append(byte)
                    } else { return nil }
                    index = next
                }
                return data
            }
        }
        return nil
    }

    // MARK: - 自身 JIT 状态

    /// csops 查 CS_DEBUGGED（同 LCBootstrap checkJITEnabled 口径）。
    static func isSelfJITEnabled() -> Bool {
        var flags: UInt32 = 0
        let result = withUnsafeMutablePointer(to: &flags) { ptr in
            lc_csops(getpid(), 0, ptr, MemoryLayout<UInt32>.size)
        }
        return result == 0 && (flags & 0x1000_0000) != 0 // CS_DEBUGGED
    }
}

@_silgen_name("csops")
private func lc_csops(_ pid: pid_t, _ ops: UInt32,
                      _ useraddr: UnsafeMutableRawPointer?,
                      _ usersize: Int) -> Int32

// MARK: - TXM 判定（Gnoix GnoixContainerManager.swift 抽取，AGPL-3.0）

public extension ProcessInfo {
    /// 精确判定当前真机硬件是否启用 TXM (Trusted Execution Monitor)，对齐 StikDebug ProcessInfo+TXM：
    /// - iOS < 26：无 TXM；
    /// - iOS 26：iPhone14,2+ / iPad14,5+ 启用 TXM（iPhone 13/SE3/老 iPad 等 A15 及以下仅需单次 vAttach+D 激活 CS_DEBUGGED）；
    /// - iOS 27+：除 iPad8,11 / iPad8,12 外均启用 TXM。
    var gnoixHasTXM: Bool {
        let majorVersion = operatingSystemVersion.majorVersion
        guard majorVersion >= 26 else { return false }

        var systemInfo = utsname()
        uname(&systemInfo)
        let hardware = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }

        if majorVersion >= 27 {
            return hardware != "iPad8,11" && hardware != "iPad8,12"
        }

        let parseVersion: (_ prefix: String) -> (Int, Int)? = { prefix in
            guard hardware.hasPrefix(prefix) else { return nil }
            let rest = hardware.dropFirst(prefix.count)
            let parts = rest.split(separator: ",", maxSplits: 1)
            guard parts.count == 2,
                  let hwMajor = Int(parts[0]),
                  let hwMinor = Int(parts[1]) else {
                return nil
            }
            return (hwMajor, hwMinor)
        }

        if let ver = parseVersion("iPad") {
            return ver >= (14, 5)
        }
        if let ver = parseVersion("iPhone") {
            return ver >= (14, 2)
        }
        return false
    }
}
