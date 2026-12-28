//
//  LCOtaInstaller.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V67: p12 装桌面恢复 V55 小窗控制台形态。
//  V66 OTA 弹大白 sheet 界面用户不要——OTA 只后台
//  伺服，界面改居中小黑窗控制台（同 SigningConsoleCard
//  形态），不再弹大页。
//  缝合怪 V66: p12 装桌面改 OTA 直装，完全不用配对隧道。
//  V65 真机 p12 控制台卡配对隧道 40% 不动——p12 证书签
//  好的包装桌面本就不需要配对/回环/隧道，V54 起接进
//  配对通道是接错了。恢复 V19 的 semiLocal OTA（流量
//  版）：本机 127.0.0.1 HTTP 伺服已签 IPA，manifest 经
//  https://api.palera.in/genPlist 中继（Feather 式），
//  itms-services 直接弹系统安装窗。只需有网拉 manifest，
//  IPA 本体不出设备。V56 按用户令删掉的离线版
//  （backloop 信任证书）不带回。
//  单 sheet 宿主、拉满 100% 自动关，沿用 V19 修法。
//

import SwiftUI
import UIKit
import Network

final class LCOtaInstaller: ObservableObject {
    static let shared = LCOtaInstaller()

    @Published var isPresenting = false
    @Published var statusText = ""
    @Published var installPageURL: URL? = nil
    @Published var itmsURL: URL? = nil
    @Published var progress: Double = 0
    @Published var displayAppName = ""

    private var listener: NWListener?
    private var ipaURL: URL?
    private var bundleID = ""
    private var appName = ""
    private var version = ""
    private var token = ""
    private var port: UInt16 = 0
    private var servedBytes: Int64 = 0
    private var totalBytes: Int64 = 0
    private var sessionID = 0

    func startInstall(ipaURL: URL, bundleID: String,
                      appName: String, version: String) {
        stop()
        self.ipaURL = ipaURL
        self.bundleID = bundleID
        self.appName = appName.isEmpty ? bundleID : appName
        self.version = version.isEmpty ? "1.0" : version
        self.token = UUID().uuidString
            .replacingOccurrences(of: "-", with: "").lowercased()
        self.servedBytes = 0
        self.progress = 0
        self.displayAppName = self.appName
        self.statusText = "正在启动本地伺服…"
        self.totalBytes = (try? FileManager.default
            .attributesOfItem(atPath: ipaURL.path)[.size]
            as? NSNumber)?.int64Value ?? 0
        startServer()
    }

    func stop() {
        sessionID += 1
        listener?.cancel()
        listener = nil
        installPageURL = nil
        itmsURL = nil
    }

    /// 永久关闭：清呈现状态，防旧 true 让别的宿主重弹。
    func finish() {
        guard isPresenting || listener != nil else { return }
        isPresenting = false
        stop()
    }

    /// 直接弹系统安装窗（LCSign 式）。
    func triggerInstall() {
        guard let itmsURL else { return }
        UIApplication.shared.open(itmsURL, options: [:]) { [weak self] ok in
            DispatchQueue.main.async {
                if !ok {
                    self?.statusText = "系统没接住安装请求，点下面「用 Safari 打开」再试。"
                }
            }
        }
    }

    func openInSafari() {
        guard let installPageURL else { return }
        UIApplication.shared.open(installPageURL)
    }

    private func startServer() {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: "127.0.0.1", port: .any)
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
        installPageURL = URL(string: "http://127.0.0.1:\(port)/install")
        let manifest = manifestURL()
        let encoded = manifest.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? manifest
        itmsURL = URL(string:
            "itms-services://?action=download-manifest&url=\(encoded)")
        statusText = "系统弹窗点安装，别关缝合怪，等桌面图标装完。"
        isPresenting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.triggerInstall()
        }
    }

    private func manifestURL() -> String {
        var comps = URLComponents(string: "https://api.palera.in/genPlist")!
        comps.queryItems = [
            URLQueryItem(name: "bundleid", value: bundleID),
            URLQueryItem(name: "name", value: appName),
            URLQueryItem(name: "version", value: version),
            URLQueryItem(name: "fetchurl",
                         value: "http://127.0.0.1:\(port)/\(token).ipa"),
        ]
        return comps.url!.absoluteString
    }

    // MARK: HTTP handling

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInitiated))
        var buffer = Data()
        func receive() {
            conn.receive(minimumIncompleteLength: 1,
                         maximumLength: 16384) { [weak self] data, _, isComplete, error in
                guard let self else { conn.cancel(); return }
                if let data { buffer.append(data) }
                if buffer.range(of: Data("\r\n\r\n".utf8)) != nil
                    || isComplete || error != nil {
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
            rangeHeader = String(line.dropFirst(6))
                .trimmingCharacters(in: .whitespaces)
        }
        if path == "/install" {
            send(conn, status: "200 OK",
                 contentType: "text/html; charset=utf-8",
                 body: Data(installHTML().utf8))
        } else if path == "/\(token).ipa" {
            serveIPA(conn, rangeHeader: rangeHeader)
        } else {
            send(conn, status: "404 Not Found",
                 contentType: "text/plain", body: Data())
        }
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

    private func serveIPA(_ conn: NWConnection, rangeHeader: String?) {
        guard let ipaURL,
              let handle = try? FileHandle(forReadingFrom: ipaURL) else {
            send(conn, status: "404 Not Found",
                 contentType: "text/plain", body: Data())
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
                if let e = Int64(bounds[1]), e >= start {
                    end = min(e, size - 1); partial = true
                }
            }
        }
        let length = max(0, end - start + 1)
        var header = partial
            ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: application/octet-stream\r\n"
        header += "Content-Length: \(length)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        if partial {
            header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n"
        }
        header += "Connection: close\r\n\r\n"
        conn.send(content: Data(header.utf8),
                  completion: .contentProcessed { _ in })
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
                        let pct = min(100, Int(
                            self.servedBytes * 100 / self.totalBytes))
                        self.progress = Double(pct) / 100.0
                        if pct >= 100 {
                            self.statusText = "系统已拉取 100%，安装中，页面马上自动关闭。"
                            let sid = self.sessionID
                            DispatchQueue.main.asyncAfter(
                                deadline: .now() + 2.5) { [weak self] in
                                guard let self, self.sessionID == sid
                                else { return }
                                self.finish()
                            }
                        } else {
                            self.statusText = "系统已拉取 \(pct)%（\(self.servedBytes / 1048576)/\(self.totalBytes / 1048576) MB），别关缝合怪，等桌面装完。"
                        }
                    }
                }
                return
            }
            let chunk = handle.readData(
                ofLength: Int(min(remaining, 262144)))
            if chunk.isEmpty {
                try? handle.close()
                conn.cancel()
                return
            }
            remaining -= Int64(chunk.count)
            conn.send(content: chunk,
                      completion: .contentProcessed { error in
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

    private func send(_ conn: NWConnection, status: String,
                      contentType: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var data = Data(header.utf8)
        data.append(body)
        conn.send(content: data,
                  completion: .contentProcessed { _ in conn.cancel() })
    }
}

// MARK: - 小窗控制台 UI（V67，V55 形态）

/// 居中小黑窗控制台：OTA 只后台伺服，不弹大白页。
struct LCOtaConsoleOverlay: View {
    @ObservedObject var installer = LCOtaInstaller.shared

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 10, height: 10)
                        Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 10, height: 10)
                        Circle().fill(Color(red: 0.15, green: 0.79, blue: 0.25)).frame(width: 10, height: 10)
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Image(systemName: "terminal.fill")
                            .font(.system(size: 11))
                            .foregroundColor(.green)
                        Text("控制台")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                    Spacer()
                    Button {
                        installer.finish()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(Color(white: 0.6))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color(red: 0.11, green: 0.11, blue: 0.12))

                Divider().background(Color(white: 0.2))

                VStack(spacing: 8) {
                    HStack {
                        HStack(spacing: 6) {
                            Image(systemName: "cube.box.fill")
                                .font(.system(size: 13))
                                .foregroundColor(.green)
                            Text(installer.displayAppName.isEmpty
                                 ? "安装到桌面" : installer.displayAppName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                        }
                        Spacer()
                        Text(installer.progress >= 1.0
                             ? "100% · 就绪"
                             : "\(Int(installer.progress * 100))%")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.green)
                    }
                    ProgressView(value: installer.progress, total: 1.0)
                        .progressViewStyle(LinearProgressViewStyle(tint: .green))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(red: 0.07, green: 0.07, blue: 0.08))

                Divider().background(Color(white: 0.18))

                HStack(alignment: .top, spacing: 5) {
                    Text(">")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundColor(.teal)
                    Text(installer.statusText.isEmpty
                         ? "正在准备…" : installer.statusText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 64, alignment: .topLeading)
                .background(Color.black)

                Divider().background(Color(white: 0.2))

                VStack(spacing: 8) {
                    if installer.itmsURL != nil {
                        Button {
                            installer.triggerInstall()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.app.fill")
                                    .font(.system(size: 13, weight: .bold))
                                Text("安装到桌面")
                                    .font(.system(size: 13.5, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                        }
                        .buttonStyle(PlainButtonStyle())
                        Button("没弹窗？用 Safari 打开") {
                            installer.openInSafari()
                        }
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(Color(white: 0.65))
                    } else {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .padding(.vertical, 6)
                    }
                    Button("完成并关闭控制台") {
                        installer.finish()
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(Color(white: 0.65))
                    .padding(.vertical, 3)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color(red: 0.11, green: 0.11, blue: 0.12))
            }
            .frame(width: min(UIScreen.main.bounds.width - 32, 380))
            .background(Color(red: 0.08, green: 0.08, blue: 0.09))
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .stroke(Color.white.opacity(0.18), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.65), radius: 28, x: 0, y: 12)
        }
    }
}
