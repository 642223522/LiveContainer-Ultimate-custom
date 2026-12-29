// LCOwnConsole.swift — 缝合怪 V79
// 自己的签名控制台：状态对象 + 居中小黑窗。形态/动画
// 照用户验通的那版（遮罩淡入、卡片 spring 缩放、日志
// 自动滚底、处理中点遮罩不关），实现全自写，不依赖
// 已删的 AutoSign 整块。取消是真取消（取消流水线
// Task），不再假取消。

import SwiftUI

enum LCSigningRoute: Equatable {
    case appleID
    case customCertificate
    var title: String {
        switch self {
        case .appleID: return "Apple ID 签名"
        case .customCertificate: return "p12 证书签名"
        }
    }
}

struct LCLastSignedApp: Equatable {
    var bundleID: String
    var appName: String
    var version: String
}

@MainActor
final class LCOwnConsole: ObservableObject {
    static let shared = LCOwnConsole()

    @Published var isProcessing = false
    @Published var progress: Double = 0
    @Published var statusMessage = ""
    @Published var signingLogs: [String] = []
    @Published var currentSigningAppName = ""
    @Published var signingCompletedSuccessfully = false
    @Published var lastSignedPackageURL: URL?
    @Published var lastSignedApp: LCLastSignedApp?
    /// 控制台是否展示（居中小窗）。
    @Published var isPresented = false
    /// 证书满/复用决策提示（ID 页证书页处理，不自动吊销）。
    @Published var certLimitReached = false

    private var pipelineTask: Task<Void, Never>?

    func begin(appName: String) {
        isProcessing = true
        progress = 0.05
        statusMessage = "正在准备…"
        signingLogs = [">>> [缝合怪 Signer] 正在初始化签名引擎..."]
        currentSigningAppName = appName
        signingCompletedSuccessfully = false
        lastSignedPackageURL = nil
        lastSignedApp = nil
        certLimitReached = false
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            isPresented = true
        }
    }

    func log(_ message: String) {
        signingLogs.append(message)
        LCV22LogWrite(message, category: .signing)
    }

    func stage(_ message: String, progress newProgress: Double? = nil) {
        statusMessage = message
        if let newProgress { progress = newProgress }
        log(">>> \(message)")
    }

    func succeed(message: String) {
        isProcessing = false
        progress = 1.0
        signingCompletedSuccessfully = true
        statusMessage = message
        log(">>> ✔ \(message)")
    }

    func fail(message: String) {
        isProcessing = false
        signingCompletedSuccessfully = false
        statusMessage = message
        log(">>> ❌ \(message)")
    }

    func setPipelineTask(_ task: Task<Void, Never>) {
        pipelineTask = task
    }

    func cancelPipeline() {
        pipelineTask?.cancel()
        pipelineTask = nil
        if isProcessing {
            isProcessing = false
            signingCompletedSuccessfully = false
            statusMessage = "已取消"
            log(">>> 已取消任务")
        }
    }

    func dismiss() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            isPresented = false
        }
    }
}

/// 居中控制台宿主：遮罩 + 卡片，动画照旧。
struct LCOwnConsoleHostView: View {
    @ObservedObject var console = LCOwnConsole.shared
    var onInstallToSpringboard: (() -> Void)?
    var onExportSignedIPA: ((URL) -> Void)?

    var body: some View {
        if console.isPresented {
            ZStack {
                Color.black.opacity(0.48)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .onTapGesture {
                        if console.isProcessing { return }
                        console.dismiss()
                    }
                LCOwnConsoleCard(
                    onInstallToSpringboard: onInstallToSpringboard,
                    onExportIPA: { url in
                        console.dismiss()
                        onExportSignedIPA?(url)
                    })
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
            .zIndex(999)
        }
    }
}

struct LCOwnConsoleCard: View {
    @ObservedObject var console = LCOwnConsole.shared
    var onInstallToSpringboard: (() -> Void)?
    var onExportIPA: ((URL) -> Void)?

    var body: some View {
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
                Button(action: {
                    console.cancelPipeline()
                    console.dismiss()
                }) {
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
                        Text(console.currentSigningAppName.isEmpty
                             ? "缝合怪" : console.currentSigningAppName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    Spacer()
                    if console.isProcessing {
                        HStack(spacing: 4) {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .green))
                                .scaleEffect(0.65)
                            Text("\(Int(console.progress * 100))%")
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(.green)
                        }
                    } else if console.signingCompletedSuccessfully {
                        Text("100% · 就绪")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.green)
                    } else {
                        Text("已中断")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.red)
                    }
                }
                ProgressView(value: console.progress, total: 1.0)
                    .progressViewStyle(LinearProgressViewStyle(
                        tint: console.signingCompletedSuccessfully ? .green : .accentColor))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(red: 0.07, green: 0.07, blue: 0.08))

            Divider().background(Color(white: 0.18))

            VStack(alignment: .leading, spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            if console.signingLogs.isEmpty {
                                HStack(spacing: 6) {
                                    Text(">")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundColor(.green)
                                    Text("正在启动签名引擎与解析容器...")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.85))
                                }
                            } else {
                                ForEach(Array(console.signingLogs.enumerated()), id: \.offset) { _, log in
                                    HStack(alignment: .top, spacing: 5) {
                                        Text(">")
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundColor(log.contains("✔") || log.contains("成功") ? .green : (log.contains("❌") ? .red : .teal))
                                        Text(log)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundColor(log.contains("✔") || log.contains("成功") ? .green : (log.contains("❌") ? .red : .white))
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Color.clear.frame(height: 1).id("terminal_bottom")
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: console.signingLogs.count) { _ in
                        withAnimation {
                            proxy.scrollTo("terminal_bottom", anchor: .bottom)
                        }
                    }
                }
            }
            .frame(height: 220)
            .background(Color.black)

            Divider().background(Color(white: 0.2))

            VStack(spacing: 8) {
                if console.isProcessing {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.7)
                            Text(console.statusMessage)
                                .font(.system(size: 12))
                                .foregroundColor(Color(white: 0.8))
                                .lineLimit(1)
                        }
                        Button(action: {
                            console.cancelPipeline()
                            console.dismiss()
                        }) {
                            Text("取消任务")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundColor(Color(red: 1.0, green: 0.45, blue: 0.45))
                                .padding(.vertical, 5)
                                .padding(.horizontal, 18)
                                .background(Color(red: 0.22, green: 0.16, blue: 0.16))
                                .cornerRadius(8)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                } else if console.signingCompletedSuccessfully {
                    HStack(spacing: 10) {
                        if let url = console.lastSignedPackageURL {
                            Button(action: { onExportIPA?(url) }) {
                                HStack(spacing: 6) {
                                    Image(systemName: "square.and.arrow.up.fill")
                                        .font(.system(size: 13, weight: .bold))
                                    Text("导出已签名 IPA")
                                        .font(.system(size: 13.5, weight: .bold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(Color.accentColor)
                                .foregroundColor(.white)
                                .cornerRadius(10)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                        Button(action: { onInstallToSpringboard?() }) {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.app.fill")
                                    .font(.system(size: 13, weight: .bold))
                                Text("写入桌面")
                                    .font(.system(size: 13.5, weight: .bold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    Button(action: { console.dismiss() }) {
                        Text("完成并关闭控制台")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(Color(white: 0.65))
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(PlainButtonStyle())
                } else {
                    Button(action: { console.dismiss() }) {
                        Text("关闭控制台")
                            .font(.system(size: 13.5, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color(red: 0.22, green: 0.22, blue: 0.24))
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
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
