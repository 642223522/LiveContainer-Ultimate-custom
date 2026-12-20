//
//  LCAgentsView.swift
//  LiveContainerSwiftUI
//
//  Custom V12: 智能体聚合页签. WeChat-style: 聊天 / 智能体 / 设置.
//  Each member is an isolated persistent WKWebsiteDataStore
//  (iOS 17+ forIdentifier), so many accounts of many services stay
//  logged in side by side. We never store passwords — only the
//  sites' own login cookies inside each member's data store.
//  Deleting a member deletes its data store (login state gone).
//

import SwiftUI
import UIKit
import WebKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Model

struct LCAgentMember: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var platform: String
    var urlString: String
    var remark: String = ""
    var lastOpened: Date? = nil
    var lastTitle: String = ""
    var createdAt: Date = Date()

    var url: URL? { URL(string: urlString) }
    var displayName: String { remark.isEmpty ? name : "\(name) · \(remark)" }
    var initial: String { String(name.prefix(1)).uppercased() }
}

struct LCAgentPreset: Identifiable {
    var id: String { name }
    var name: String
    var platform: String
    var urlString: String
    var note: String
}

enum LCAgentPresets {
    static let all: [LCAgentPreset] = [
        .init(name: "Muse", platform: "Muse", urlString: "https://muse.ai", note: "邮箱验证码登录"),
        .init(name: "Gemini（古哥）", platform: "Gemini", urlString: "https://gemini.google.com", note: "Google 登录可能被拦"),
        .init(name: "ChatGPT", platform: "ChatGPT", urlString: "https://chatgpt.com", note: "邮箱登录可用"),
        .init(name: "Grok", platform: "Grok", urlString: "https://grok.com", note: "邮箱登录可用"),
        .init(name: "Perplexity", platform: "Perplexity", urlString: "https://www.perplexity.ai", note: "邮箱登录可用"),
        .init(name: "Claude", platform: "Claude", urlString: "https://claude.ai", note: "邮箱链接/验证码登录"),
        .init(name: "DeepSeek", platform: "DeepSeek", urlString: "https://chat.deepseek.com", note: "邮箱/手机号登录"),
        .init(name: "豆包", platform: "豆包", urlString: "https://www.doubao.com/chat/", note: "手机号登录"),
    ]
}

@MainActor
final class LCAgentsModel: ObservableObject {
    @Published var members: [LCAgentMember] = []
    private let storageKey = "LCAgentMembersV1"

    init() { load() }

    func load() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let items = try? JSONDecoder().decode([LCAgentMember].self, from: data) {
            members = items
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(members) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    @discardableResult
    func add(name: String, platform: String, urlString: String, remark: String = "") -> LCAgentMember? {
        var addr = urlString.trimmingCharacters(in: .whitespaces)
        if !addr.contains("://") { addr = "https://" + addr }
        guard URL(string: addr)?.host != nil else { return nil }
        let count = members.filter { $0.platform == platform }.count
        let member = LCAgentMember(
            name: name.trimmingCharacters(in: .whitespaces).isEmpty ? platform : name.trimmingCharacters(in: .whitespaces),
            platform: platform,
            urlString: addr,
            remark: remark.isEmpty && count > 0 ? "备用\(count)" : remark)
        members.append(member)
        save()
        return member
    }

    func update(_ member: LCAgentMember) {
        if let idx = members.firstIndex(where: { $0.id == member.id }) {
            members[idx] = member
            save()
        }
    }

    func touch(id: UUID, title: String?) {
        guard let idx = members.firstIndex(where: { $0.id == id }) else { return }
        members[idx].lastOpened = Date()
        if let title, !title.isEmpty { members[idx].lastTitle = title }
        save()
    }

    func delete(_ member: LCAgentMember) {
        members.removeAll { $0.id == member.id }
        save()
        // Deleting a member deletes its isolated login state.
        if #available(iOS 17.0, *) {
            WKWebsiteDataStore.remove(forIdentifier: member.id) { _ in }
        }
    }

    var chatSorted: [LCAgentMember] {
        members.sorted {
            ($0.lastOpened ?? $0.createdAt) > ($1.lastOpened ?? $1.createdAt)
        }
    }
}

// MARK: - Root tab

struct LCAgentsView: View {
    @StateObject private var model = LCAgentsModel()
    @State private var section = 0
    @State private var openMember: LCAgentMember? = nil

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("", selection: $section) {
                    Text("聊天").tag(0)
                    Text("智能体").tag(1)
                    Text("设置").tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                switch section {
                case 0: chatList
                case 1: agentList
                default: settingsList
                }
            }
            .navigationTitle("智能体")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $openMember) { member in
                LCAgentWebSheet(member: member, model: model)
            }
        }
        .navigationViewStyle(.stack)
    }

    // WeChat chat-list style: avatar, name, last preview, time.
    private var chatList: some View {
        List {
            if model.members.isEmpty {
                Text("还没有智能体，去「设置」里添加")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.chatSorted) { member in
                Button { openMember = member } label: {
                    HStack(spacing: 12) {
                        avatar(member)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(member.displayName)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(timeText(member.lastOpened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Text(member.lastTitle.isEmpty ? member.platform : member.lastTitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.plain)
    }

    private var agentList: some View {
        List {
            if model.members.isEmpty {
                Text("还没有智能体，去「设置」里添加")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.members) { member in
                Button { openMember = member } label: {
                    HStack(spacing: 12) {
                        avatar(member)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(member.displayName).foregroundStyle(.primary)
                            Text("\(member.platform) · \(member.urlString)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .contextMenu {
                    Button {
                        _ = model.add(name: member.name, platform: member.platform, urlString: member.urlString)
                    } label: { Label("再加一个号", systemImage: "plus.square.on.square") }
                    Button(role: .destructive) {
                        model.delete(member)
                    } label: { Label("删除（清除登录态）", systemImage: "trash") }
                }
            }
            .onDelete { offsets in
                for idx in offsets { model.delete(model.members[idx]) }
            }
        }
        .listStyle(.plain)
    }

    private var settingsList: some View {
        LCAgentsSettingsView(model: model) { member in
            openMember = member
        }
    }

    private func avatar(_ member: LCAgentMember) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.accentColor.opacity(0.85))
                .frame(width: 48, height: 48)
            Text(member.initial)
                .font(.title3.bold())
                .foregroundStyle(.white)
        }
    }

    private func timeText(_ date: Date?) -> String {
        guard let date else { return "" }
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: date)
        }
        if cal.isDateInYesterday(date) { return "昨天" }
        let f = DateFormatter(); f.dateFormat = "M月d日"; return f.string(from: date)
    }
}

// MARK: - Settings / add

struct LCAgentsSettingsView: View {
    @ObservedObject var model: LCAgentsModel
    var onAdded: (LCAgentMember) -> Void
    @State private var customName = ""
    @State private var customURL = ""
    @State private var editing: LCAgentMember? = nil

    var body: some View {
        Form {
            Section {
                ForEach(LCAgentPresets.all) { preset in
                    Button {
                        if let member = model.add(name: preset.name, platform: preset.platform, urlString: preset.urlString) {
                            onAdded(member)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.name).foregroundStyle(.primary)
                                Text(preset.note).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "plus.circle")
                        }
                    }
                }
            } header: {
                Text("添加成员")
            } footer: {
                Text("每个号独立登录态，同站多号可同时登录。邮箱/验证码登录可用；「使用 Google 继续」可能被 Google 拦（Gemini 最难）。咱们不存密码。")
            }

            // Custom V13: no 外观主题/检查更新/AI交流群/Token赞助
            // items (user removed all four); theme follows the host
            // system appearance automatically.
            Section {
                Text("多账号隔离设计参考叠号（ldjx7/multi-agent-account-manager，Apache-2.0）。外观跟随缝合怪系统主题。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("自定义") {
                TextField("名字", text: $customName)
                TextField("网址 https://…", text: $customURL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                Button("添加自定义") {
                    let name = customName.trimmingCharacters(in: .whitespaces)
                    if let member = model.add(name: name.isEmpty ? "自定义" : name,
                                              platform: name.isEmpty ? "自定义" : name,
                                              urlString: customURL) {
                        customName = ""; customURL = ""
                        onAdded(member)
                    }
                }
                .disabled(customURL.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if !model.members.isEmpty {
                Section("已添加（改名/备注/删除）") {
                    ForEach(model.members) { member in
                        Button { editing = member } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(member.displayName).foregroundStyle(.primary)
                                    Text(member.platform).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "pencil").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets { model.delete(model.members[idx]) }
                    }
                }
            }
        }
        .sheet(item: $editing) { member in
            LCAgentEditSheet(member: member, model: model)
        }
    }
}

struct LCAgentEditSheet: View {
    @State var member: LCAgentMember
    @ObservedObject var model: LCAgentsModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                TextField("名字", text: $member.name)
                TextField("备注（主力/备用）", text: $member.remark)
                TextField("网址", text: $member.urlString)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Section {
                    Button("保存") {
                        model.update(member)
                        dismiss()
                    }
                    Button(role: .destructive) {
                        model.delete(member)
                        dismiss()
                    } label: {
                        Text("删除成员（清除登录态）")
                    }
                }
            }
            .navigationTitle("编辑成员")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - Web window

struct LCAgentWebSheet: View {
    let member: LCAgentMember
    @ObservedObject var model: LCAgentsModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var web = LCAgentWebController()

    var body: some View {
        NavigationView {
            LCAgentWebView(member: member, controller: web)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(member.displayName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("返回") { dismiss() }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button { web.goBack() } label: { Image(systemName: "chevron.left") }
                            .disabled(!web.canGoBack)
                        Button { web.reload() } label: { Image(systemName: "arrow.clockwise") }
                        if let file = web.lastDownload {
                            Button { web.share(file) } label: { Image(systemName: "square.and.arrow.up") }
                        }
                    }
                }
                .overlay(alignment: .top) {
                    if web.loading {
                        ProgressView(value: web.progress)
                            .progressViewStyle(.linear)
                    }
                }
                .alert("提示", isPresented: Binding(
                    get: { web.alertMessage != nil },
                    set: { if !$0 { web.alertMessage = nil } }
                )) {
                    Button("好") { web.alertMessage = nil }
                } message: {
                    Text(web.alertMessage ?? "")
                }
        }
        .navigationViewStyle(.stack)
        .onAppear { model.touch(id: member.id, title: nil) }
        .onChange(of: web.pageTitle) { title in
            model.touch(id: member.id, title: title)
        }
    }
}

@MainActor
final class LCAgentWebController: ObservableObject {
    @Published var loading = false
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var pageTitle = ""
    @Published var alertMessage: String? = nil
    @Published var lastDownload: URL? = nil
    weak var webView: WKWebView?

    func share(_ file: URL) {
        let vc = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
            ?? scenes.flatMap { $0.windows }.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        if let popover = vc.popoverPresentationController, let top {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        top?.present(vc, animated: true)
    }
    func goBack() { webView?.goBack() }
    func reload() { webView?.reload() }
}

struct LCAgentWebView: UIViewRepresentable {
    let member: LCAgentMember
    let controller: LCAgentWebController

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Isolated persistent login state per member (iOS 17+).
        if #available(iOS 17.0, *) {
            config.websiteDataStore = WKWebsiteDataStore(forIdentifier: member.id)
        }
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        if #available(iOS 14.0, *) {
            config.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        // Safari-like UA reduces embedded-webview login blocks.
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 27_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.2 Mobile/15E148 Safari/604.1"
        context.coordinator.webView = webView
        controller.webView = webView
        if let url = member.url {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate,
                             PHPickerViewControllerDelegate, UIDocumentPickerDelegate {
        let controller: LCAgentWebController
        weak var webView: WKWebView?
        private var openPanelCompletion: (([URL]?) -> Void)?
        private var downloadDestination: URL?

        init(controller: LCAgentWebController) { self.controller = controller }

        // MARK: Navigation / downloads

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
                return
            }
            // External schemes (tel:, mailto:, app links) go to system.
            if let url = navigationAction.request.url,
               let scheme = url.scheme?.lowercased(),
               !["http", "https", "about", "data", "blob"].contains(scheme) {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if !navigationResponse.canShowMIMEType {
                decisionHandler(.download)
            } else {
                decisionHandler(.allow)
            }
        }

        func webView(_ webView: WKWebView,
                     navigationAction: WKNavigationAction,
                     didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView,
                     navigationResponse: WKNavigationResponse,
                     didBecome download: WKDownload) {
            download.delegate = self
        }

        func download(_ download: WKDownload,
                      decideDestinationUsing response: URLResponse,
                      suggestedFilename: String,
                      completionHandler: @escaping (URL?) -> Void) {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AgentsDownloads", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var dest = dir.appendingPathComponent(suggestedFilename.isEmpty ? "download" : suggestedFilename)
            var n = 1
            while FileManager.default.fileExists(atPath: dest.path) {
                dest = dir.appendingPathComponent("\(n)-\(suggestedFilename)")
                n += 1
            }
            downloadDestination = dest
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            Task { @MainActor in
                controller.lastDownload = downloadDestination
                controller.alertMessage = "已下载：\(downloadDestination?.lastPathComponent ?? "")，点右上角分享可保存/发送"
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            Task { @MainActor in
                controller.alertMessage = "下载失败：\(error.localizedDescription)"
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in controller.loading = true }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                controller.loading = false
                controller.progress = 1
                controller.canGoBack = webView.canGoBack
                controller.pageTitle = webView.title ?? ""
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in
                controller.loading = false
                controller.alertMessage = "加载失败：\(error.localizedDescription)"
            }
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            // -999 cancelled / download handoff are not real failures.
            guard ns.code != NSURLErrorCancelled else { return }
            Task { @MainActor in
                controller.loading = false
                controller.alertMessage = "加载失败：\(error.localizedDescription)"
            }
        }

        // MARK: JS panels

        func webView(_ webView: WKWebView,
                     runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) {
            presentAlert(title: nil, message: message, actions: [("好", .default, nil)])
            completionHandler()
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) {
            presentAlert(title: nil, message: message, actions: [
                ("取消", .cancel, { completionHandler(false) }),
                ("好", .default, { completionHandler(true) }),
            ])
        }

        func webView(_ webView: WKWebView,
                     runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: "好", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text)
            })
            present(alert)
        }

        private func presentAlert(title: String?, message: String,
                                  actions: [(String, UIAlertAction.Style, (() -> Void)?)]) {
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            for (title, style, handler) in actions {
                alert.addAction(UIAlertAction(title: title, style: style) { _ in handler?() })
            }
            present(alert)
        }

        private func present(_ vc: UIViewController) {
            guard let presenter = Self.topViewController() else { return }
            if let popover = vc.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                            y: presenter.view.bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
            presenter.present(vc, animated: true)
        }

        private static func topViewController() -> UIViewController? {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
                ?? scenes.flatMap { $0.windows }.first
            var top = window?.rootViewController
            while let presented = top?.presentedViewController { top = presented }
            return top
        }

        // MARK: Camera / mic

        @available(iOS 15.0, *)
        func webView(_ webView: WKWebView,
                     requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo,
                     type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            // System still prompts for camera/mic via usage descriptions.
            decisionHandler(.grant)
        }

        // MARK: File upload (photo / video / file)

        @available(iOS 18.4, *)
        func webView(_ webView: WKWebView,
                     runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping ([URL]?) -> Void) {
            openPanelCompletion = completionHandler
            let sheet = UIAlertController(title: "选择要发送的内容", message: nil, preferredStyle: .actionSheet)
            sheet.addAction(UIAlertAction(title: "照片/视频", style: .default) { [weak self] _ in
                self?.presentPhotoPicker(allowsMultiple: parameters.allowsMultipleSelection)
            })
            sheet.addAction(UIAlertAction(title: "文件", style: .default) { [weak self] _ in
                self?.presentDocumentPicker(allowsMultiple: parameters.allowsMultipleSelection)
            })
            sheet.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in
                self?.finishOpenPanel(nil)
            })
            present(sheet)
        }

        private func presentPhotoPicker(allowsMultiple: Bool) {
            var config = PHPickerConfiguration(photoLibrary: .shared())
            config.filter = .any(of: [.images, .videos, .livePhotos])
            config.selectionLimit = allowsMultiple ? 0 : 1
            config.preferredAssetRepresentationMode = .current
            let picker = PHPickerViewController(configuration: config)
            picker.delegate = self
            present(picker)
        }

        private func presentDocumentPicker(allowsMultiple: Bool) {
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            picker.allowsMultipleSelection = allowsMultiple
            picker.delegate = self
            present(picker)
        }

        private func finishOpenPanel(_ urls: [URL]?) {
            openPanelCompletion?(urls)
            openPanelCompletion = nil
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else { finishOpenPanel(nil); return }
            let group = DispatchGroup()
            var urls: [URL] = []
            let lock = NSLock()
            for result in results {
                let provider = result.itemProvider
                let typeID = provider.registeredTypeIdentifiers.first ?? UTType.data.identifier
                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: typeID) { url, _ in
                    defer { group.leave() }
                    guard let url else { return }
                    // Copy out of the picker's temp location.
                    let dest = FileManager.default.temporaryDirectory
                        .appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
                    if (try? FileManager.default.copyItem(at: url, to: dest)) != nil {
                        lock.lock(); urls.append(dest); lock.unlock()
                    }
                }
            }
            group.notify(queue: .main) { [weak self] in
                self?.finishOpenPanel(urls.isEmpty ? nil : urls)
            }
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finishOpenPanel(urls.isEmpty ? nil : urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finishOpenPanel(nil)
        }
    }
}
