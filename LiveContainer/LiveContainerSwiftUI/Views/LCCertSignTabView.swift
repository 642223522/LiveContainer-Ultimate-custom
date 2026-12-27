// LCCertSignTabView.swift — 缝合怪 V53
// p12 证书签名整块加回：底栏容器与设置中间「证书」tab。
// 导入 p12+描述文件+密码（只进签名引擎存储，密码不落
// 日志）、证书信息、待签项目（选 IPA 或源里「移到 p12」
// 送来）、签名安装到桌面走现有签名引擎+控制台小窗。
import SwiftUI
import UniformTypeIdentifiers

struct LCCertSignTabView: View {
    @ObservedObject private var autoSign = AutoSignManager.shared
    @State private var certInfo: AppleCertInfo?
    @State private var hasCert = false
    @State private var pickingP12 = false
    @State private var pickingProvision = false
    @State private var pickingIPA = false
    @State private var pendingP12Data: Data?
    @State private var pendingProvisionData: Data?
    @State private var password = ""
    @State private var message: String?
    @State private var projects: [String] =
        UserDefaults.standard.stringArray(forKey: "LCCertSignProjects") ?? []
    @State private var modal: CustomModalType?

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("证书")) {
                    if hasCert, let certInfo {
                        row("名称", certInfo.certificateName)
                        row("团队", certInfo.teamName ?? certInfo.teamID)
                        if let expiry = certInfo.expirationDate {
                            row("到期", expiry.formatted(
                                date: .abbreviated, time: .shortened))
                        }
                        Button("删除证书", role: .destructive) {
                            SigningEngine.shared.removeCustomCertificate()
                            refreshCert()
                        }
                    } else {
                        Text("还没有导入 p12 证书。")
                            .foregroundColor(.secondary)
                    }
                    Button {
                        pickingP12 = true
                    } label: {
                        Label(pendingP12Data == nil ? "选择 p12 文件" : "p12 已选，重新选",
                              systemImage: "doc.badge.plus")
                    }
                    Button {
                        pickingProvision = true
                    } label: {
                        Label(pendingProvisionData == nil ? "选择描述文件" : "描述文件已选，重新选",
                              systemImage: "doc.text")
                    }
                    SecureField("p12 密码", text: $password)
                    Button("导入证书") { importCert() }
                        .disabled(pendingP12Data == nil || pendingProvisionData == nil)
                }

                Section(header: Text("待签项目")) {
                    if projects.isEmpty {
                        Text("还没有项目，选 IPA 或在源里点「移到 p12」。")
                            .foregroundColor(.secondary)
                    }
                    ForEach(projects, id: \.self) { path in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: path).lastPathComponent)
                                    .lineLimit(1)
                                Text(FileManager.default.fileExists(atPath: path)
                                     ? "待签名" : "文件已不在")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("签名安装") { sign(path: path) }
                                .disabled(!hasCert
                                          || !FileManager.default.fileExists(atPath: path))
                        }
                    }
                    .onDelete { offsets in
                        projects.remove(atOffsets: offsets)
                        saveProjects()
                    }
                    Button {
                        pickingIPA = true
                    } label: {
                        Label("添加 IPA", systemImage: "plus")
                    }
                }
            }
            .navigationTitle("证书签名")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                refreshCert()
                projects = UserDefaults.standard.stringArray(
                    forKey: "LCCertSignProjects") ?? []
            }
            .onReceive(NotificationCenter.default.publisher(
                for: NSNotification.Name("LCCertSignAddProject"))) { note in
                if let url = note.object as? URL {
                    addProject(url)
                }
            }
            .betterFileImporter(isPresented: $pickingP12,
                                types: [.item], multiple: false,
                                callback: { urls in
                pendingP12Data = readScoped(urls[0])
            }, onDismiss: { pickingP12 = false })
            .betterFileImporter(isPresented: $pickingProvision,
                                types: [.item], multiple: false,
                                callback: { urls in
                pendingProvisionData = readScoped(urls[0])
            }, onDismiss: { pickingProvision = false })
            .betterFileImporter(isPresented: $pickingIPA,
                                types: [.ipa, .tipa], multiple: false,
                                callback: { urls in
                addProject(urls[0])
            }, onDismiss: { pickingIPA = false })
            .overlay {
                if modal != nil {
                    ModernModalHostView(activeModal: $modal, onLogoutAppleID: {})
                        .zIndex(996)
                }
            }
            .alert("证书签名", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } })) {
                Button("好", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundColor(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func refreshCert() {
        hasCert = SigningEngine.shared.hasCustomCertificate()
        certInfo = SigningEngine.shared.getCustomCertificateInfo()
    }

    private func readScoped(_ url: URL) -> Data? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try? Data(contentsOf: url)
    }

    private func importCert() {
        guard let p12 = pendingP12Data,
              let provision = pendingProvisionData else { return }
        do {
            _ = try SigningEngine.shared.saveCustomCertificate(
                p12Data: p12, password: password, provisionData: provision)
            password = ""
            pendingP12Data = nil
            pendingProvisionData = nil
            refreshCert()
            message = "证书已导入。"
            LCV22LogWrite("p12 证书已导入（证书 tab）", category: .signing)
        } catch {
            message = "导入失败：\(error.localizedDescription)"
        }
    }

    private func addProject(_ url: URL) {
        // 拷进沙盒待签目录，源下载的临时文件清掉也不丢项目。
        let dir = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LCCertSignProjects", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(url.lastPathComponent)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if url.path != dest.path {
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.copyItem(at: url, to: dest)
            } catch {
                message = "添加失败：\(error.localizedDescription)"
                return
            }
        }
        if !projects.contains(dest.path) {
            projects.append(dest.path)
            saveProjects()
        }
    }

    private func saveProjects() {
        UserDefaults.standard.set(projects, forKey: "LCCertSignProjects")
    }

    private func sign(path: String) {
        let url = URL(fileURLWithPath: path)
        let appName = (try? IPAParserService.shared.inspectIPA(at: url))?.appName
            ?? url.lastPathComponent
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            modal = .signingConsole(appName: appName)
        }
        Task {
            let res = await autoSign.installExternalIPA(
                url: url, signingRouteOverride: .customCertificate)
            if !res.success {
                await MainActor.run { message = res.message }
            }
        }
    }
}
