import SwiftUI

// 缝合怪 V55: 无入口卡已删（账号 / 服务器测试 / 编辑服务器 /
// 编辑清单服务器），只保留在用的 alert、导出证书与签名控制台。

/// 居中模态卡片类型
public enum CustomModalType: Identifiable, Equatable {
    case alert(title: String, message: String, isSuccess: Bool)
    case exportCertificate(callbackTemplate: String, appleID: String)
    case signingConsole(appName: String)

    public var id: String {
        switch self {
        case .alert(let t, let m, _): return "alert_\(t)_\(m)"
        case .exportCertificate(let cb, let a): return "exportCert_\(cb.hashValue)_\(a)"
        case .signingConsole(let a): return "signingConsole_\(a)"
        }
    }
}

/// 现代化居中模态卡片容器组件
public struct ModernModalHostView: View {
    @Binding var activeModal: CustomModalType?
    var onInstallToSpringboard: (() -> Void)?
    var onExportSignedIPA: ((URL) -> Void)?
    /// 缝合怪 V55: 控制台按 p12 本地 OTA 直装口径显示底部操作。
    var consoleIsCustomCertInstall: Bool

    public init(
        activeModal: Binding<CustomModalType?>,
        onInstallToSpringboard: (() -> Void)? = nil,
        onExportSignedIPA: ((URL) -> Void)? = nil,
        consoleIsCustomCertInstall: Bool = false
    ) {
        self._activeModal = activeModal
        self.onInstallToSpringboard = onInstallToSpringboard
        self.onExportSignedIPA = onExportSignedIPA
        self.consoleIsCustomCertInstall = consoleIsCustomCertInstall
    }

    public var body: some View {
        if let modal = activeModal {
            ZStack {
                // 1. 全屏柔和暗调遮罩 (轻触外围边缘即可收起)
                Color.black.opacity(0.48)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .onTapGesture {
                        if case .signingConsole = modal, AutoSignManager.shared.isProcessing {
                            return
                        }
                        dismiss()
                    }

                // 2. 居中卡片实体
                Group {
                    if case let .signingConsole(appName) = modal {
                        SigningConsoleCard(
                            appName: appName,
                            onDismiss: dismiss,
                            onInstallToSpringboard: {
                                onInstallToSpringboard?()
                            },
                            onExportIPA: { url in
                                dismiss()
                                onExportSignedIPA?(url)
                            },
                            isCustomCertInstall: consoleIsCustomCertInstall
                        )
                    } else {
                        VStack(spacing: 0) {
                            switch modal {
                            case let .alert(title, message, isSuccess):
                                NoticeCard(
                                    title: title,
                                    message: message,
                                    isSuccess: isSuccess,
                                    onDismiss: dismiss
                                )

                            case let .exportCertificate(callbackTemplate, appleID):
                                ExportCertificateCard(
                                    callbackTemplate: callbackTemplate,
                                    appleID: appleID,
                                    onDismiss: dismiss
                                )

                            case .signingConsole:
                                EmptyView()
                            }
                        }
                        .frame(maxWidth: 310)
                        .background(Color(UIColor.secondarySystemGroupedBackground))
                        .cornerRadius(18)
                        .shadow(color: Color.black.opacity(0.18), radius: 24, x: 0, y: 10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
                        )
                        .padding(.horizontal, 20)
                    }
                }
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            }
            .zIndex(999)
        }
    }

    private func dismiss() {
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
            activeModal = nil
        }
    }
}

// MARK: - 1. 通用提示卡片 (alert)

private struct NoticeCard: View {
    let title: String
    let message: String
    let isSuccess: Bool
    let onDismiss: () -> Void
    
    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(.primary)
                
                if !message.isEmpty {
                    Text(message)
                        .font(.system(size: 13.5))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.horizontal, 4)
                }
            }
            .padding(.top, 20)
            .padding(.horizontal, 16)
            
            Button(action: onDismiss) {
                Text("确定")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(isSuccess ? Color.accentColor : Color(UIColor.systemGray))
                    .cornerRadius(10)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
}

// MARK: - 通用键值显示小组件

private struct DetailRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary
    
    var body: some View {
        HStack(alignment: .center) {
            Text(label)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundColor(valueColor)
                .lineLimit(1)
        }
    }
}

// MARK: - 2. LiveContainer 免 JIT 开发者证书导出授权卡片

public struct ExportCertificateCard: View {
    let callbackTemplate: String
    let appleID: String
    var onDismiss: () -> Void
    
    @State private var isExporting: Bool = false
    @State private var statusMessage: String? = nil
    @State private var isError: Bool = false
    
    public init(callbackTemplate: String, appleID: String, onDismiss: @escaping () -> Void) {
        self.callbackTemplate = callbackTemplate
        self.appleID = appleID
        self.onDismiss = onDismiss
    }
    
    public var body: some View {
        VStack(spacing: 16) {
            Text("LiveContainer 证书授权")
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(.primary)
                .padding(.top, 20)
            
            VStack(spacing: 8) {
                DetailRow(label: "开发者账号", value: appleID.isEmpty ? "当前账号" : appleID)
                Divider().opacity(0.3)
                DetailRow(label: "证书格式", value: "PKCS#12 (.p12)")
            }
            .padding(12)
            .background(Color(UIColor.tertiarySystemGroupedBackground))
            .cornerRadius(12)
            .padding(.horizontal, 16)
            
            if let msg = statusMessage {
                Text(msg)
                    .font(.system(size: 12))
                    .foregroundColor(isError ? .red : .green)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            }
            
            HStack(spacing: 10) {
                Button(action: onDismiss) {
                    Text("取消")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color(UIColor.tertiarySystemGroupedBackground))
                        .cornerRadius(10)
                }
                
                Button(action: performExportAndCallback) {
                    HStack(spacing: 6) {
                        if isExporting {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.8)
                        }
                        Text(isExporting ? "导出中..." : "授权导出")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(Color.accentColor)
                    .cornerRadius(10)
                }
                .disabled(isExporting)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }
    
    private func performExportAndCallback() {
        guard !isExporting else { return }
        isExporting = true
        statusMessage = "正在通过签名内核提取证书私钥..."
        isError = false
        
        Task {
            do {
                let certBase64: String
                let password: String
                
                // 1. 若本地沙盒已持久化合规免 JIT 证书，直接秒级复用
                if let cached = UserDefaults.standard.data(forKey: "LCCertificateData"),
                   cached.count >= 500 && cached.first == 0x30 {
                    certBase64 = cached.base64EncodedString()
                    let stored = GnoixContainerManager.loadJITLessCertificatePassword()
                    password = stored.isEmpty ? (UserDefaults.standard.string(forKey: "LCCertificatePassword") ?? "") : stored
                } else if let (kcData, kcPass) = GnoixContainerManager.searchKeychainForSigningCertificate() {
                    certBase64 = kcData.base64EncodedString()
                    password = kcPass
                } else {
                    // 2. 尝试从本地持久化的 SideSigner 导出
                    do {
                        let res = try await SigningBackendRegistry.shared.current.exportCertificateConfig(appleID: appleID)
                        certBase64 = res.certBase64
                        password = res.password
                    } catch {
                        throw NSError(domain: "GnoixExport", code: 404, userInfo: [NSLocalizedDescriptionKey: "本地未找到可导出的免 JIT 证书，请前往「容器 → 设置」登录 Apple ID 或导入独立 P12 证书。"])
                    }
                }
                
                var allowedChars = CharacterSet.urlQueryAllowed
                allowedChars.remove(charactersIn: ";/?:@&=+$, ")
                let encodedCert = certBase64.addingPercentEncoding(withAllowedCharacters: allowedChars) ?? certBase64
                
                var targetURLString = callbackTemplate
                if targetURLString.contains("$(BASE64_CERT)") {
                    targetURLString = targetURLString.replacingOccurrences(of: "$(BASE64_CERT)", with: encodedCert)
                    targetURLString = targetURLString.replacingOccurrences(of: "$(PASSWORD)", with: password)
                } else if !targetURLString.isEmpty {
                    let separator = targetURLString.contains("?") ? "&" : "?"
                    targetURLString += "\(separator)p12=\(encodedCert)&password=\(password)"
                }
                
                guard let callbackURL = URL(string: targetURLString) else {
                    await MainActor.run {
                        self.isExporting = false
                        self.isError = true
                        self.statusMessage = "生成回调 URL 格式异常"
                    }
                    return
                }
                
                await MainActor.run {
                    self.statusMessage = "证书已就绪，正在返回 LiveContainer..."
                    self.isError = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        UIApplication.shared.open(callbackURL, options: [:]) { success in
                            NSLog("[ExportCert] 回调 LiveContainer 结果: %d", success)
                            self.isExporting = false
                            self.onDismiss()
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.isExporting = false
                    self.isError = true
                    self.statusMessage = "导出失败: \(error.localizedDescription)"
                }
            }
        }
    }
}

/// 全能签同款极客风签名终端控制台黑窗口卡片
public struct SigningConsoleCard: View {
    @ObservedObject var manager = AutoSignManager.shared
    public let appName: String
    public var onDismiss: () -> Void
    public var onInstallToSpringboard: (() -> Void)?
    public var onExportIPA: ((URL) -> Void)?
    /// 缝合怪 V55: p12 证书页 OTA 安装也走本控制台；为 true 时
    /// 底部按本地 OTA 直装口径显示（不依赖 AutoSignManager 的
    /// 自定义证书槽状态）。
    public var isCustomCertInstall: Bool
    
    public init(
        appName: String,
        onDismiss: @escaping () -> Void,
        onInstallToSpringboard: (() -> Void)? = nil,
        onExportIPA: ((URL) -> Void)? = nil,
        isCustomCertInstall: Bool = false
    ) {
        self.appName = appName
        self.onDismiss = onDismiss
        self.onInstallToSpringboard = onInstallToSpringboard
        self.onExportIPA = onExportIPA
        self.isCustomCertInstall = isCustomCertInstall
    }
    
    public var body: some View {
        VStack(spacing: 0) {
            // 1. 仿 macOS Terminal 标题栏 (纯实色深黑灰，完全不透明)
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
                    manager.isProcessing = false
                    onDismiss()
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
            
            // 2. 当前应用与进度栏 (纯实色深黑背景，完全不透明)
            VStack(spacing: 8) {
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "cube.box.fill")
                            .font(.system(size: 13))
                            .foregroundColor(.green)
                        Text(manager.currentSigningAppName.isEmpty ? appName : manager.currentSigningAppName)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    if manager.isProcessing {
                        HStack(spacing: 4) {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .green))
                                .scaleEffect(0.65)
                            Text("\(Int(manager.progress * 100))%")
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(.green)
                        }
                    } else if manager.signingCompletedSuccessfully {
                        Text("100% · 就绪")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.green)
                    } else {
                        Text("已中断")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(.red)
                    }
                }
                
                ProgressView(value: manager.progress, total: 1.0)
                    .progressViewStyle(LinearProgressViewStyle(tint: manager.signingCompletedSuccessfully ? .green : .accentColor))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(red: 0.07, green: 0.07, blue: 0.08))
            
            Divider().background(Color(white: 0.18))
            
            // 3. 核心控制台黑窗口 (Terminal Body - 纯黑实色背景，完全不透明)
            VStack(alignment: .leading, spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            if manager.signingLogs.isEmpty {
                                HStack(spacing: 6) {
                                    Text(">")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundColor(.green)
                                    Text("正在启动签名引擎与解析容器...")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.85))
                                }
                            } else {
                                ForEach(Array(manager.signingLogs.enumerated()), id: \.offset) { idx, log in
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
                    .onChange(of: manager.signingLogs.count) { _ in
                        withAnimation {
                            proxy.scrollTo("terminal_bottom", anchor: .bottom)
                        }
                    }
                }
            }
            .frame(height: 220)
            .background(Color.black)
            
            Divider().background(Color(white: 0.2))
            
            // 4. 底部操作区 (纯实色黑灰背景，完全不透明)
            VStack(spacing: 8) {
                if manager.isProcessing {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.7)
                            Text(manager.statusMessage)
                                .font(.system(size: 12))
                                .foregroundColor(Color(white: 0.8))
                                .lineLimit(1)
                        }
                        
                        Button(action: {
                            manager.isProcessing = false
                            onDismiss()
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
                } else if manager.signingCompletedSuccessfully {
                    // 签名成功操作组
                    let isLastSignCustomCert: Bool = {
                        if isCustomCertInstall { return true }
                        if let app = manager.lastSignedApp {
                            return manager.signingRoute(for: app) == .customCertificate
                        }
                        return manager.hasCustomCertificate
                    }()
                    HStack(spacing: 10) {
                        if let url = manager.lastSignedPackageURL {
                            Button(action: {
                                onExportIPA?(url)
                            }) {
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
                        
                        Button(action: {
                            onInstallToSpringboard?()
                        }) {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.app.fill")
                                    .font(.system(size: 13, weight: .bold))
                                Text(isLastSignCustomCert ? "本地 OTA 直装" : "写入桌面")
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
                    
                    if isLastSignCustomCert {
                        Button(action: {
                            OTAInstallerService.shared.openSafariInstallPage()
                        }) {
                            HStack(spacing: 5) {
                                Image(systemName: "safari.fill")
                                    .font(.system(size: 12))
                                Text("若未弹出安装确认，点击在 Safari 中打开安装页")
                                    .font(.system(size: 12, weight: .medium))
                            }
                            .foregroundColor(Color.accentColor)
                            .padding(.top, 2)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                    
                    Button(action: onDismiss) {
                        Text("完成并关闭控制台")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(Color(white: 0.65))
                            .padding(.vertical, 3)
                    }
                    .buttonStyle(PlainButtonStyle())
                } else {
                    // 签名失败
                    Button(action: onDismiss) {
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


