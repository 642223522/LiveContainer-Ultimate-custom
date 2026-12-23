//
//  LCDirectChannel.swift
//  LiveContainerSwiftUI
//
//  Custom V18: classic-pairing direct channel （免回环直连） +
//  channel detection （通道检测）, modeled on iPadn v2.5.6's
//  安装设置 page (GPL-2.0, credited in release notes; code ours).
//  Direct = classic pairing file + ::ffff:<en0|bridge100>:62078
//  lockdownd via StikPairFFI/idevice. Wi-Fi uses en0, cellular
//  needs Personal Hotspot on (bridge100). Remote pairing keeps
//  the 10.7.0.1 loopback route. Both coexist; neither replaces
//  Surge reflect / OTA / AFC fallbacks.
//

import Darwin
import Foundation
import Network
import StikPairFFI

enum LCDirectChannel {
    struct InterfaceIPv4 {
        let name: String   // en0 / bridge100
        let ipv4: String
        var isHotspot: Bool { name == "bridge100" }
        var label: String { isHotspot ? "个人热点直连" : "Wi-Fi 直连" }
    }

    /// en0 (Wi-Fi) first, then bridge100 (Personal Hotspot).
    static func directInterfaces() -> [InterfaceIPv4] {
        var result: [InterfaceIPv4] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let name = String(cString: current.pointee.ifa_name)
            guard name == "en0" || name == "bridge100",
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                              &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ipv4 = String(cString: host)
            if !ipv4.isEmpty, !result.contains(where: { $0.name == name }) {
                result.append(InterfaceIPv4(name: name, ipv4: ipv4))
            }
        }
        return result.sorted { $0.name < $1.name }  // bridge100 < en0; fix below
            .sorted { ($0.isHotspot ? 1 : 0) < ($1.isHotspot ? 1 : 0) }
    }

    static var classicPairingURL: URL {
        LCPath.docPath.appendingPathComponent("SideStore", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("PairingFile_Lockdown.plist")
    }

    static var hasClassicPairing: Bool {
        FileManager.default.fileExists(atPath: classicPairingURL.path)
    }

    /// TCP probe with latency. Host may be IPv4 or ::ffff:<ipv4>.
    static func probe(host: String, port: UInt16, timeout: TimeInterval = 3) async -> (ok: Bool, ms: Int?, error: String?) {
        let start = Date()
        return await withCheckedContinuation { continuation in
            let conn = NWConnection(host: NWEndpoint.Host(host),
                                    port: NWEndpoint.Port(rawValue: port)!,
                                    using: .tcp)
            var finished = false
            let finish: (Bool, String?) -> Void = { ok, error in
                guard !finished else { return }
                finished = true
                conn.cancel()
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                continuation.resume(returning: (ok, ok ? ms : nil, error))
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true, nil)
                case .failed(let error):
                    finish(false, error.localizedDescription)
                case .waiting(let error):
                    finish(false, error.localizedDescription)
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(false, "超时")
            }
        }
    }

    /// Full classic-direct verification via lockdown (FFI).
    static func directCheck(interface: InterfaceIPv4) async -> (ok: Bool, detail: String) {
        guard hasClassicPairing else {
            return (false, "未导入经典配对文件")
        }
        let host = interface.ipv4
        let pairingPath = classicPairingURL.path
        return await Task.detached(priority: .userInitiated) {
            var version: UnsafeMutablePointer<CChar>?
            var error: UnsafeMutablePointer<CChar>?
            let rc = stikpair_direct_check(host, pairingPath, &version, &error)
            defer {
                if let version { stikpair_string_free(version) }
                if let error { stikpair_string_free(error) }
            }
            if rc == 0 {
                let v = version.map { String(cString: $0) } ?? ""
                return (true, "lockdownd 已连通 \(v)")
            }
            return (false, error.map { String(cString: $0) } ?? "直连失败")
        }.value
    }

    /// Install IPA to home screen over classic direct.
    static func directInstall(ipaURL: URL,
                              progress: @escaping @Sendable (UInt64) -> Void) async -> (ok: Bool, detail: String) {
        guard hasClassicPairing else {
            return (false, "未导入经典配对文件：先在配对页导入经典配对（电脑导出）")
        }
        guard let interface = directInterfaces().first else {
            return (false, "没有 Wi-Fi（en0）也没有个人热点（bridge100）：连 Wi-Fi，或流量下开个人热点再试")
        }
        let host = interface.ipv4
        let pairingPath = classicPairingURL.path
        let ipaPath = ipaURL.path
        final class Box: @unchecked Sendable {
            let progress: @Sendable (UInt64) -> Void
            init(_ p: @escaping @Sendable (UInt64) -> Void) { progress = p }
        }
        let box = Box(progress)
        return await Task.detached(priority: .userInitiated) {
            var error: UnsafeMutablePointer<CChar>?
            let rc = stikpair_direct_install(
                host, pairingPath, ipaPath,
                { ctx, percent in
                    guard let ctx else { return }
                    Unmanaged<Box>.fromOpaque(ctx).takeUnretainedValue().progress(percent)
                },
                Unmanaged.passUnretained(box).toOpaque(),
                &error)
            defer { if let error { stikpair_string_free(error) } }
            if rc == 0 {
                return (true, "已通过\(interface.label)安装到桌面")
            }
            return (false, error.map { String(cString: $0) } ?? "直连安装失败")
        }.value
    }
}
