
//  LCOtaInstaller.swift
//  LiveContainerSwiftUI
//
//  Custom V17: OTA local install for the p12 cert-sign tab.
//  Two modes, both serve the signed IPA from this device:
//  - semiLocal （流量版）: plain HTTP on 127.0.0.1, manifest plist
//    relayed via https://api.palera.in/genPlist (Feather-style).
//    Needs internet (cellular/Wi-Fi) only for the manifest fetch;
//    the IPA itself never leaves the device.
//  - offline （离线版）: HTTPS on 127.0.0.1 with the public
//    backloop.dev self-signed leaf certificate (*.backloop.dev
//    resolves to 127.0.0.1 in public DNS). The user installs the
//    trust profile once and enables full trust; after that it
//    works in airplane mode when Surge maps the host locally:
//      [Host]
//      ota.backloop.dev = 127.0.0.1
//    The certificate is a leaf (CA:FALSE), not a CA, so trusting
//    it cannot vouch for other hostnames. Its key is public by
//    design (backloop.dev/public); do not reuse it for anything
//    else. The previously published publicly-trusted backloop
//    certificate was revoked 2026-07-31 and is NOT used here.
//  Custom V18: install triggered directly via
//  UIApplication.open(itms-services://) — LCSign-style system
//  popup. V17's WKWebView link tap did nothing on device
//  (WKWebView blocks itms-services). Native retry button +
//  Safari fallback in the sheet. Server stays up until the
//  user dismisses the sheet or the IPA has been fully served.
//  缝合怪 V43: restored whole from 46c4b4a (V19) for the ID-sign
//  desktop install / manual refresh pipeline. Referenced symbols
//  are all system (SwiftUI/UIKit/Network/Security); nothing from
//  the removed cert-sign tab is needed. Adaptations: presentation
//  owner gating (container list vs ID page hosts, V19 lesson —
//  one sheet per owner, finish() clears permanently) and an
//  optional cleanup directory for the pipeline's temp IPA.
//  缝合怪 V48: OTA 降为 AFC/installation_proxy 装机失败时的
//  回退通道；startInstall 申请 beginBackgroundTask 保活本机
//  HTTP 服务（宿主退后台/被挂起服务即断是 V46 装不上的根源，
//  保活只能争取时间，装自己仍以 AFC 通道为准），manifest
//  路由与 IPA 拉取字节落盘日志（token 隐去）。
//  Custom V19: sheet re-presented repeatedly on device — every
//  output row (and settings) had its own .sheet + onReceive
//  $isPresenting, and isPresenting was never set back to false,
//  so dismissing one sheet let the next host present it again.
//  Now ONE sheet lives on LCCertSignView, finish() clears
//  isPresenting permanently, and a fully-served IPA (100%)
//  auto-dismisses after a short delay.
//

import SwiftUI
import UIKit
import Network
import Security

enum LCOtaMode {
    case semiLocal
    case offline
}

/// Which screen hosts the OTA sheet. The container list and the
/// ID page are in the same navigation stack; without an owner
/// both would try to present (V19 double-sheet bug).
enum LCOtaOwner {
    case appList
    case hostSign
}

final class LCOtaInstaller: ObservableObject {
    static let shared = LCOtaInstaller()

    @Published var isPresenting = false
    @Published var owner: LCOtaOwner = .appList
    @Published var statusText = ""
    @Published var installPageURL: URL? = nil
    @Published var itmsURL: URL? = nil

    private var listener: NWListener?
    private var ipaURL: URL?
    private var bundleID = ""
    private var appName = ""
    private var version = ""
    private var token = ""
    private var mode: LCOtaMode = .semiLocal
    private var port: UInt16 = 0
    private var servedBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    private var profileOnly = false
    private var sessionID = 0
    /// Pipeline temp directory holding the signed IPA; removed
    /// when the install session finishes (never a user file).
    private var cleanupDirectory: URL?
    /// V48: background-task keep-alive for the local HTTP server
    /// while the system pulls the IPA; ended in stop().
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var lastLoggedServedPct = -1

    static let offlineHost = "ota.backloop.dev"
    static let surgeHostLine = "ota.backloop.dev = 127.0.0.1"

    // backloop.dev public self-signed leaf (see header). p12
    // password is not a secret; the key is published by design.
    private static let p12Base64 = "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"
    private static let certDERBase64 = "MIID8TCCAtmgAwIBAgIUe4WNTTcc+fWO3wC0QlYFJ2mdfs8wDQYJKoZIhvcNAQELBQAwczEXMBUGA1UEAwwOKi5iYWNrbG9vcC5kZXYxFTATBgNVBAoMDGJhY2tsb29wLmRldjFBMD8GA1UECww4UHVibGljIHNlbGYtc2lnbmVkIGNlcnRpZmljYXRlIGZvciBsb2NhbGhvc3QgZGV2ZWxvcG1lbnQwHhcNMjYwOTA3MDgyNzM5WhcNMzYwOTA0MDgyNzM5WjBzMRcwFQYDVQQDDA4qLmJhY2tsb29wLmRldjEVMBMGA1UECgwMYmFja2xvb3AuZGV2MUEwPwYDVQQLDDhQdWJsaWMgc2VsZi1zaWduZWQgY2VydGlmaWNhdGUgZm9yIGxvY2FsaG9zdCBkZXZlbG9wbWVudDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCCAQoCggEBAL4bUDFpGI9maOygqEt1ov5LuEhrD+2atjelKlOeku/nlvZQkEjALwzi4UELBynP9DbEfTnuOn4K8V3u0ZxrHkvAK+06fdd4/X2PXBokJOOiw7LafU69c6SVSmHNV6xKOd42/CUCgT5sZtxGd5dMgrRi2g5qpspBZTBoRGT7LflDf/3v1CovwVd07lJ0JLOByYmZ4ajMkEghQ2/APxHhmc18pmHucvodflZuuTITiowHm3ouMoRWmf1mW1VaOCTioPVh/J4xD9TJnqEiik2LCwyrORee+qiO+ENa0UGTGVZhPW/aj5axl/cJHbKWHUzhzwXRdi2qDyTvjmUR90kF9Z0CAwEAAaN9MHswDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCBaAwEwYDVR0lBAwwCgYIKwYBBQUHAwEwJwYDVR0RBCAwHoIOKi5iYWNrbG9vcC5kZXaCDGJhY2tsb29wLmRldjAdBgNVHQ4EFgQUrPhPzwijdRzeEV9OrQe8bTp5vpcwDQYJKoZIhvcNAQELBQADggEBAGdQbDK73yXB1HubEOKJjFlq168/Rw6qU4lijVEXvbfYEiOgP4Q5hWXlkQfBCuLD+BzaOSiilNygaaEXeS15vDPzaE0R/6h/GcZCHUGX3ZUlzjV9dMYhC1W3ZSo17s6Q7NCLWirdfCPHK2U7Yv4T62H12VBVNXODfkPdadMilUxiV5w7rS4Y93V7O5mVbzhkHO/g5Ejw96RiH3w6DOHq6YT7Il9cYm1x5Lqwh4mTDvysd3+nDeFvnYBbA7z66z0RnpDpTEbkSBbo4Qy8K/qNr3HTiCIxiX59rjd1gmSKb8F4rdpJbcFeXhPAD/daRTEVI5SuMIYzmGVx34AawIykBUA="

    func startInstall(ipaURL: URL, bundleID: String, appName: String, version: String,
                      mode: LCOtaMode, owner: LCOtaOwner = .appList,
                      cleanupDirectory: URL? = nil) {
        stop()
        self.owner = owner
        self.cleanupDirectory = cleanupDirectory
        self.ipaURL = ipaURL
        self.bundleID = bundleID
        self.appName = appName.isEmpty ? bundleID : appName
        self.version = version.isEmpty ? "1.0" : version
        self.mode = mode
        self.profileOnly = false
        self.token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.servedBytes = 0
        self.lastLoggedServedPct = -1
        self.totalBytes = (try? FileManager.default.attributesOfItem(atPath: ipaURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        LCV22LogWrite("OTA 装机：启动本地服务（\(bundleID)，\(totalBytes / 1048576) MB）",
                      category: .signing)
        beginKeepAlive()
        startServer()
    }

    /// Serve only the trust profile so Safari can install it.
    func startProfileInstall() {
        stop()
        self.profileOnly = true
        self.mode = .semiLocal
        self.token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        startServer()
    }

    /// V48: 申请后台保活，争取系统拉完 IPA 前宿主不被挂起；
    /// 到期如实记日志（此时服务随时会断，安装大概率失败）。
    private func beginKeepAlive() {
        endKeepAlive()
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "LCOtaInstall") { [weak self] in
            LCV22LogWrite("OTA 装机：后台保活到期，本地服务即将被系统挂起",
                          category: .signing, level: .warning)
            self?.endKeepAlive()
        }
        LCV22LogWrite("OTA 装机：后台保活已申请（剩余约 \(Int(UIApplication.shared.backgroundTimeRemaining))s）",
                      category: .signing)
    }

    private func endKeepAlive() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    func stop() {
        if totalBytes > 0 {
            LCV22LogWrite("OTA 装机：会话结束，已拉取 \(servedBytes)/\(totalBytes) 字节",
                          category: .signing)
            totalBytes = 0
        }
        endKeepAlive()
        sessionID += 1
        listener?.cancel()
        listener = nil
        installPageURL = nil
        itmsURL = nil
        if let cleanupDirectory {
            try? FileManager.default.removeItem(at: cleanupDirectory)
            self.cleanupDirectory = nil
        }
    }

    /// V19: permanent dismiss — clears presentation so no host
    /// view can re-present the sheet from a stale true value.
    func finish() {
        guard isPresenting || listener != nil else { return }
        isPresenting = false
        stop()
    }

    /// V18: direct system install popup, no web page tap.
    func triggerInstall() {
        guard let itmsURL else { return }
        UIApplication.shared.open(itmsURL, options: [:]) { [weak self] ok in
            DispatchQueue.main.async {
                if !ok {
                    self?.statusText = "系统没接住安装请求，点下面「用 Safari 打开」再试，或换回环 AFC / 直连安装。"
                }
            }
        }
    }

    func openInSafari() {
        guard let installPageURL else { return }
        UIApplication.shared.open(installPageURL)
    }

    private func startServer() {
        let params: NWParameters
        if mode == .offline {
            guard let identity = Self.loadIdentity() else {
                statusText = "离线证书加载失败"
                isPresenting = true
                return
            }
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
            params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        } else {
            params = NWParameters.tcp
        }
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params) else {
            statusText = "本地服务启动失败"
            isPresenting = true
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let p = listener.port?.rawValue {
                    DispatchQueue.main.async {
                        self.port = p
                        self.onReady()
                    }
                }
            case .failed(let error):
                DispatchQueue.main.async {
                    self.statusText = "本地服务失败：\(error.localizedDescription)"
                    self.isPresenting = true
                    LCV22LogWrite("OTA 装机：本地服务失败：\(error.localizedDescription)",
                                  category: .signing, level: .error)
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener.start(queue: .global(qos: .userInitiated))
    }

    private func onReady() {
        if profileOnly {
            statusText = "在 Safari 打开后安装描述文件，再到 设置→通用→关于本机→证书信任设置 开启完全信任。"
            if let url = URL(string: "http://127.0.0.1:\(port)/\(token).mobileconfig") {
                UIApplication.shared.open(url)
            }
            isPresenting = true
            return
        }
        let scheme = mode == .offline ? "https" : "http"
        let host = mode == .offline ? Self.offlineHost : "127.0.0.1"
        installPageURL = URL(string: "\(scheme)://\(host):\(port)/install")
        let manifest = manifestURL()
        let encoded = manifest.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? manifest
        itmsURL = URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
        statusText = mode == .offline
            ? "离线安装：需已装信任描述文件并开启完全信任；飞行模式需 Surge 开着且 [Host] 有 \(Self.surgeHostLine)。系统弹窗点安装，别关缝合怪，等装完。"
            : "流量安装：系统弹窗点安装，别关缝合怪，等桌面图标装完再关这个页面。"
        // V48: manifest 路由落盘（token 隐去，不记完整 URL）。
        LCV22LogWrite(mode == .offline
            ? "OTA 装机：manifest 本机 HTTPS 服务（\(Self.offlineHost):\(port)），已触发 itms-services"
            : "OTA 装机：manifest 经 api.palera.in/genPlist 中转，IPA 本机 127.0.0.1:\(port) 服务，已触发 itms-services",
            category: .signing)
        isPresenting = true
        // Direct popup like LCSign; sheet stays for progress/retry.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.triggerInstall()
        }
    }

    private static func loadIdentity() -> sec_identity_t? {
        guard let data = Data(base64Encoded: p12Base64) else { return nil }
        let options: [String: Any] = [kSecImportExportPassphrase as String: "fengheguai"]
        var items: CFArray?
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let array = items as? [[String: Any]],
              let identity = array.first?[kSecImportItemIdentity as String] else {
            return nil
        }
        return sec_identity_create(identity as! SecIdentity)
    }

    static func trustProfileData() -> Data? {
        guard let cert = Data(base64Encoded: certDERBase64) else { return nil }
        let profile: [String: Any] = [
            "PayloadContent": [[
                "PayloadCertificateFileName": "backloop.cer",
                "PayloadContent": cert,
                "PayloadDescription": "缝合怪离线 OTA 安装信任证书（backloop.dev 自签叶证书）",
                "PayloadDisplayName": "缝合怪离线安装证书",
                "PayloadIdentifier": "com.kdt.livecontainer.ota.cert",
                "PayloadType": "com.apple.security.root",
                "PayloadUUID": "3F6A1C2E-8B4D-4E5F-9A0B-1C2D3E4F5A6B",
                "PayloadVersion": 1,
            ]],
            "PayloadDescription": "安装后到 设置→通用→关于本机→证书信任设置 开启完全信任，缝合怪才能离线 OTA 装到桌面。",
            "PayloadDisplayName": "缝合怪离线安装",
            "PayloadIdentifier": "com.kdt.livecontainer.ota",
            "PayloadOrganization": "缝合怪",
            "PayloadRemovalDisallowed": false,
            "PayloadType": "Configuration",
            "PayloadUUID": "7A8B9C0D-1E2F-4A3B-8C4D-5E6F7A8B9C0D",
            "PayloadVersion": 1,
        ]
        return try? PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
    }

    // MARK: HTTP handling

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        var buffer = Data()
        func receive() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
                guard let self else { conn.cancel(); return }
                if let data { buffer.append(data) }
                if buffer.range(of: Data("\r\n\r\n".utf8)) != nil || isComplete || error != nil {
                    self.respond(conn, request: buffer)
                } else {
                    receive()
                }
            }
        }
        receive()
    }

    private func respond(_ conn: NWConnection, request: Data) {
        let text = String(decoding: request, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").components(separatedBy: " ")
        let path = parts.count > 1 ? parts[1] : "/"
        var rangeHeader: String? = nil
        for line in lines where line.lowercased().hasPrefix("range:") {
            rangeHeader = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        }

        if path == "/install" {
            send(conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(installHTML().utf8))
        } else if path == "/\(token).plist" {
            LCV22LogWrite("OTA 装机：系统已拉取 manifest plist", category: .signing)
            send(conn, status: "200 OK", contentType: "text/xml", body: manifestData())
        } else if path == "/\(token).ipa" {
            LCV22LogWrite("OTA 装机：系统开始拉取 IPA\(rangeHeader.map { "（Range: \($0)）" } ?? "")",
                          category: .signing)
            serveIPA(conn, rangeHeader: rangeHeader)
        } else if path == "/\(token).mobileconfig" {
            if let profile = Self.trustProfileData() {
                send(conn, status: "200 OK", contentType: "application/x-apple-aspen-config", body: profile)
            } else {
                send(conn, status: "500 Internal Server Error", contentType: "text/plain", body: Data())
            }
        } else {
            send(conn, status: "404 Not Found", contentType: "text/plain", body: Data())
        }
    }

    private func manifestURL() -> String {
        if mode == .offline {
            return "https://\(Self.offlineHost):\(port)/\(token).plist"
        }
        var comps = URLComponents(string: "https://api.palera.in/genPlist")!
        comps.queryItems = [
            URLQueryItem(name: "bundleid", value: bundleID),
            URLQueryItem(name: "name", value: appName),
            URLQueryItem(name: "version", value: version),
            URLQueryItem(name: "fetchurl", value: "http://127.0.0.1:\(port)/\(token).ipa"),
        ]
        return comps.url!.absoluteString
    }

    private func installHTML() -> String {
        let manifest = manifestURL()
        let itms = "itms-services://?action=download-manifest&url=\(manifest.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? manifest)"
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>安装</title></head>
        <body style="font-family:-apple-system;text-align:center;padding-top:20vh">
        <h2>\(appName)</h2>
        <p><a href="\(itms)" style="font-size:22px">点这里安装到桌面</a></p>
        <p style="color:#888">系统弹窗点安装后，别关缝合怪，等装完。</p>
        <script>setTimeout(function(){location.href="\(itms)";},600);</script>
        </body></html>
        """
    }

    private func manifestData() -> Data {
        let manifest: [String: Any] = [
            "items": [[
                "assets": [[
                    "kind": "software-package",
                    "url": "https://\(Self.offlineHost):\(port)/\(token).ipa",
                ]],
                "metadata": [
                    "bundle-identifier": bundleID,
                    "bundle-version": version,
                    "kind": "software",
                    "title": appName,
                ],
            ]],
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)) ?? Data()
    }

    private func serveIPA(_ conn: NWConnection, rangeHeader: String?) {
        guard let ipaURL,
              let handle = try? FileHandle(forReadingFrom: ipaURL) else {
            send(conn, status: "404 Not Found", contentType: "text/plain", body: Data())
            return
        }
        let size = totalBytes
        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        if let rangeHeader, rangeHeader.hasPrefix("bytes=") {
            let spec = String(rangeHeader.dropFirst(6))
            let bounds = spec.components(separatedBy: "-")
            if bounds.count == 2 {
                if let s = Int64(bounds[0]) { start = s; partial = true }
                if let e = Int64(bounds[1]), e >= start { end = min(e, size - 1); partial = true }
            }
        }
        let length = max(0, end - start + 1)
        var header = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: application/octet-stream\r\n"
        header += "Content-Length: \(length)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        if partial { header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        header += "Connection: close\r\n\r\n"
        conn.send(content: Data(header.utf8), completion: .contentProcessed { _ in })
        try? handle.seek(toOffset: UInt64(start))
        var remaining = length
        func sendChunk() {
            if remaining <= 0 {
                try? handle.close()
                conn.cancel()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.servedBytes += length
                    if self.totalBytes > 0 {
                        let pct = min(100, Int(self.servedBytes * 100 / self.totalBytes))
                        // V48: 拉取字节落盘，每 25% 一条。
                        if pct >= 100 || pct >= self.lastLoggedServedPct + 25 {
                            self.lastLoggedServedPct = pct
                            LCV22LogWrite("OTA 装机：系统已拉取 \(pct)%（\(self.servedBytes)/\(self.totalBytes) 字节）",
                                          category: .signing)
                        }
                        if pct >= 100 {
                            self.statusText = "系统已拉取 100%，安装中，页面马上自动关闭。"
                            let sid = self.sessionID
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                                guard let self, self.sessionID == sid else { return }
                                self.finish()
                            }
                        } else {
                            self.statusText = "系统已拉取 \(pct)%（\(self.servedBytes / 1048576)/\(self.totalBytes / 1048576) MB），别关缝合怪，等桌面装完。"
                        }
                    }
                }
                return
            }
            let chunk = handle.readData(ofLength: Int(min(remaining, 262144)))
            if chunk.isEmpty {
                try? handle.close()
                conn.cancel()
                return
            }
            remaining -= Int64(chunk.count)
            conn.send(content: chunk, completion: .contentProcessed { error in
                if error != nil {
                    try? handle.close()
                    conn.cancel()
                } else {
                    sendChunk()
                }
            })
        }
        sendChunk()
    }

    private func send(_ conn: NWConnection, status: String, contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var data = Data(header.utf8)
        data.append(body)
        conn.send(content: data, completion: .contentProcessed { _ in conn.cancel() })
    }
}

// MARK: - Sheet UI

struct LCOtaInstallSheet: View {
    @ObservedObject var installer = LCOtaInstaller.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                Image(systemName: "arrow.down.app")
                    .font(.system(size: 44))
                    .foregroundStyle(.blue)
                Text(installer.statusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                if installer.itmsURL != nil {
                    Button {
                        installer.triggerInstall()
                    } label: {
                        Label("安装到桌面", systemImage: "arrow.down.app.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.horizontal)
                    Button("没弹窗？用 Safari 打开") {
                        installer.openInSafari()
                    }
                    .font(.subheadline)
                } else {
                    ProgressView()
                }
                Spacer()
            }
            .padding(.top, 32)
            .navigationTitle("OTA 安装到桌面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        installer.finish()
                        dismiss()
                    }
                }
            }
        }
        .interactiveDismissDisabled(true)
    }
}
