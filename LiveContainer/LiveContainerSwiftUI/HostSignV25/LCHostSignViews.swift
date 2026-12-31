//
//  LCHostSignViews.swift
//  缝合怪 V39 — ID 登录页（容器搜索栏右侧胶囊推入，不用 sheet，
//  登录过程逐步可见不跳回）。登录本体照 SideInstaller 新规则
//  （见 LCHostSignManager/LCAnisetteV3/LCGSAAuth 注释与
//  THIRD_PARTY_NOTICES 归属）。密码只进 SRP，不落盘不上传。
//  V43：手动刷新 / ID 签名安装接桌面签名流水线重签 +
//  配对装机；已签列表读 LCDesktopSignRegistry。
//

import SwiftUI
import Security

/// 搜索栏右侧签名胶囊：未登录显示「登录」，已登录显示真实
/// 剩余天数（读 embedded.mobileprovision 到期，不编数；
/// 读不到到期显示「已登录」）。
struct LCHostSignCapsule: View {
    /// V104: 工具栏内紧凑形态（无自带胶囊底，靠工具栏胶囊）。
    var compact: Bool = false
    @ObservedObject private var sign = LCHostSignManager.shared
    @State private var pushIDPage = false
    @State private var handledCertLimitNonce = 0

    var body: some View {
        NavigationLink {
            LCHostSignView()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: sign.isLoggedIn ? "checkmark.seal" : "person.crop.circle")
                Text(capsuleText)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, compact ? 2 : 10)
            .padding(.vertical, compact ? 2 : 8)
            .background(compact ? Color.clear
                                : Color(UIColor.secondarySystemBackground),
                        in: Capsule())
            .foregroundColor(Color(UIColor.label))
        }
        .buttonStyle(.plain)
        .onAppear { sign.reloadSessionIfNeeded() }
        .accessibilityLabel(sign.isLoggedIn ? "签名剩余天数，点进 ID 页" : "登录 Apple ID")
        // V44: 证书满且不在 ID 页（容器页签名安装触发）时自动
        // 推 ID 页，ID 页再推证书页选吊销。
        .background(
            NavigationLink(isActive: $pushIDPage) {
                LCHostSignView()
            } label: { EmptyView() }
            .hidden()
        )
        .onChange(of: sign.certLimitNonce) { nonce in
            guard nonce != handledCertLimitNonce else { return }
            handledCertLimitNonce = nonce
            if sign.certLimitReached && !sign.idPageVisible {
                pushIDPage = true
            }
        }
    }

    private var capsuleText: String {
        guard sign.isLoggedIn else { return "登录" }
        if let days = sign.signingDaysRemaining {
            return "\(days) 天"
        }
        return "已登录"
    }
}

struct LCHostSignView: View {
    @ObservedObject private var sign = LCHostSignManager.shared
    @ObservedObject private var pool = LCAnisetteNodePool.shared
    // V43: 门户/权限/证书三页共享一个模型，切团队三页同步，
    // 不再每页各建一份各拉各的。
    @StateObject private var portalModel = LCDevPortalModel()
    @State private var email = ""
    @State private var password = ""
    @State private var pushCertPage = false
    @State private var handledCertLimitNonce = 0

    var body: some View {
        List {
            if sign.hasStaleSessionPrompt {
                Section {
                    Text("检测到重装前残留的登录票据。要继续用这个账号，还是清除后重新登录？")
                        .font(.subheadline)
                    Button("继续使用残留票据") { sign.acceptStaleSession() }
                    Button("清除票据并登出", role: .destructive) { sign.signOut() }
                } header: {
                    Text("残留登录票据")
                }
            }
            if sign.isLoggedIn, let session = sign.session {
                loggedInSection(session)
            } else {
                loginSection
            }
            // V52: 刷新/安装流水线进度走小窗口弹窗，不在页内
            // 占块（页内状态块文字重叠）；登录等状态仍页内显示。
            if let status = sign.statusText, sign.pipelineStage == nil {
                Section {
                    HStack(spacing: 8) {
                        if sign.busy { ProgressView() }
                        Text(status).font(.subheadline)
                    }
                }
            }
            if let error = sign.lastError {
                Section {
                    Text(error)
                        .font(.subheadline)
                        .foregroundColor(.red)
                        .textSelection(.enabled)
                }
            }
            // V42：开发者门户与权限两个二级入口分开（照 SideInstaller）。
            // V86: 刷新记录从门户里拿出来，放门户上面（本地记录，
            // 未登录也能看）。
            Section {
                NavigationLink {
                    LCRefreshHistoryView()
                } label: {
                    Label("刷新记录", systemImage: "clock.arrow.circlepath")
                }
                if sign.isLoggedIn {
                    NavigationLink {
                        LCDeveloperPortalView(model: portalModel)
                    } label: {
                        Label("开发者门户", systemImage: "hammer")
                    }
                    NavigationLink {
                        LCDevPermissionsView(model: portalModel)
                    } label: {
                        Label("权限", systemImage: "lock.shield")
                    }
                    NavigationLink {
                        LCDevCertificatesView(model: portalModel)
                    } label: {
                        Label("证书", systemImage: "checkmark.seal")
                    }
                } else {
                    HStack {
                        Label("开发者门户", systemImage: "hammer")
                        Spacer()
                        Text("需先登录").font(.subheadline).foregroundColor(.secondary)
                    }
                    HStack {
                        Label("权限", systemImage: "lock.shield")
                        Spacer()
                        Text("需先登录").font(.subheadline).foregroundColor(.secondary)
                    }
                    HStack {
                        Label("证书", systemImage: "checkmark.seal")
                        Spacer()
                        Text("需先登录").font(.subheadline).foregroundColor(.secondary)
                    }
                }
                // V89: 节点入口放证书下面、快捷指令上面（用户定），
                // 不再沉在页底；未登录也能进（登录前先选直连节点）。
                NavigationLink {
                    LCAnisetteNodeListView()
                } label: {
                    HStack {
                        Label("Anisette 节点", systemImage: "server.rack")
                        Spacer()
                        Text(currentNodeLabel)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            }
            // V70：快捷指令与定时自动刷新入口。
            LCAutoRefreshSectionView()
            // V64：App Group 注入开关已删（用户定），ID 签名保留。
            // V45：免 JIT 模式块从设置页移入 ID 块，证书自动同步。
            LCJITLessSectionView()
        }
        .navigationTitle("Apple ID")
        .navigationBarTitleDisplayMode(.inline)
        // V44: 证书满自动跳证书二级页选吊销（每次触发只跳一次，
        // 从证书页返回不重复跳）。
        .background(
            NavigationLink(isActive: $pushCertPage) {
                LCDevCertificatesView(model: portalModel)
            } label: { EmptyView() }
            .hidden()
        )
        .onAppear {
            sign.idPageVisible = true
            sign.reloadLocalSignedApps()
            if sign.certLimitReached && sign.certLimitNonce != handledCertLimitNonce {
                handledCertLimitNonce = sign.certLimitNonce
                pushCertPage = true
            }
        }
        .onDisappear { sign.idPageVisible = false }
        // V52: 刷新进度小窗，步骤在窗内更新，完成自动关窗。
        .onChange(of: sign.pipelineStage) { stage in
            LCRefreshProgressPopup.shared.update(stage: stage) {
                sign.cancelPipeline()
            }
        }
        .cellularGuideSheet()
        .onChange(of: sign.certLimitNonce) { nonce in
            guard nonce != handledCertLimitNonce else { return }
            handledCertLimitNonce = nonce
            if sign.certLimitReached { pushCertPage = true }
        }
        // V42: 2FA 弹窗（先选发送方式，选完发码，弹窗内输码）。
        .sheet(item: Binding(
            get: { sign.twoFactorPrompt.map { LCTwoFactorSheetItem(prompt: $0) } },
            set: { if $0 == nil { sign.respondTwoFactor(.abort) } }
        )) { item in
            LCTwoFactorSheet(prompt: item.prompt) { response in
                sign.respondTwoFactor(response)
            }
            .interactiveDismissDisabled(true)
            .smallWindowSheet()
        }
    }

    private var currentNodeLabel: String {
        if let pinned = pool.pinnedURL {
            return pool.allNodes.first { $0.url == pinned }?.name ?? "已固定"
        }
        if let good = pool.lastGoodURL,
           let node = pool.allNodes.first(where: { $0.url == good }) {
            return "自动 · \(node.name)"
        }
        return "自动（iLoader 优先）"
    }

    // MARK: 未登录

    @ViewBuilder
    private var loginSection: some View {
        Section {
            TextField("Apple ID 邮箱", text: $email)
                .textContentType(.username)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
            SecureField("密码（只进 SRP，不保存）", text: $password)
                .textContentType(.password)
            if password.isEmpty, !sign.busy {
                Text("先输入密码才能登录。").font(.caption).foregroundColor(.secondary)
            }
            Button {
                let mail = email
                let pass = password
                Task {
                    await sign.signIn(email: mail, password: pass)
                    if sign.isLoggedIn { password = "" }
                }
            } label: {
                Label(sign.busy ? "登录中…" : "登录", systemImage: "person.crop.circle.badge.checkmark")
            }
            .disabled(sign.busy || email.isEmpty || password.isEmpty)
            if sign.busy {
                Button("取消登录", role: .cancel) { sign.cancelSignIn() }
            }
        } header: {
            Text("登录")
        } footer: {
            Text("公共 Anisette 节点，身份被拒会自动换新重试。")
        }
    }

    // MARK: 已登录

    @ViewBuilder
    private func loggedInSection(_ session: LCHostSession) -> some View {
        Section(header: Text("账号")) {
            HStack {
                Text("Apple ID").foregroundColor(.secondary)
                Spacer()
                Text(session.email)
                Button("登出", role: .destructive) { sign.signOut() }
                    .disabled(sign.busy)
            }
            .font(.subheadline)
            if let expiry = sign.currentSigningExpiry {
                HStack {
                    Text("当前签名到期").foregroundColor(.secondary)
                    Spacer()
                    Text("\(expiry.formatted(date: .abbreviated, time: .shortened))（剩 \(sign.signingDaysRemaining ?? 0) 天）")
                }
                .font(.subheadline)
            } else {
                Text("读不到当前签名到期（无 embedded.mobileprovision）。")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }

        Section {
            // 内容在下面 ForEach
        } header: {
            HStack {
                Text("本机已签应用")
                Spacer()
                Button {
                    sign.startManualRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(sign.busy)
                .accessibilityLabel("手动刷新签名")
            }
        }
        Section {
            // V47: 签名安装到本机的应用（缝合怪自身 + ID 签名
            // 安装装的），照 SideStore 刷新界面，每项剩几天；
            // 门户团队 App ID/描述文件在开发者门户页。
            if sign.localSignedApps.isEmpty {
                Text("本机还没有签名安装的应用。用容器页「+」里的「ID 签名安装」签一个。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            ForEach(sign.localSignedApps) { app in
                HStack {
                    if let iconData = app.iconData, let uiImage = UIImage(data: iconData) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .frame(width: 36, height: 36)
                            .cornerRadius(8)
                    } else {
                        Image(systemName: "app.badge.checkmark")
                            .frame(width: 36, height: 36)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                        Text(app.identifier)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(app.expiry.map {
                            "到期 \($0.formatted(date: .abbreviated, time: .shortened))"
                        } ?? "到期未知（读不到描述文件到期）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if let expiry = app.expiry {
                        Text("\(max(0, Int(ceil(expiry.timeIntervalSinceNow / 86_400)))) 天")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }

    }

}

/// V41 二级菜单：27 个内置节点（含国内直连兜底）+ 自定义，点进来才展开并检测健康。
struct LCAnisetteNodeListView: View {
    @ObservedObject private var pool = LCAnisetteNodePool.shared
    @State private var customName = ""
    @State private var customURL = ""

    var body: some View {
        List {
        Section {
            ForEach(pool.allNodes) { node in
                Button {
                    pool.pinnedURL = pool.pinnedURL == node.url ? nil : node.url
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(node.name).foregroundColor(.primary)
                            Text("\(node.libraryLabel) · \(node.url)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if let ms = pool.health[node.url] ?? nil {
                            Text("\(ms) ms").font(.caption).foregroundColor(.green)
                        } else if pool.health[node.url] != nil {
                            Text("不通").font(.caption).foregroundColor(.red)
                        }
                        if pool.pinnedURL == node.url {
                            Text("固定").font(.caption).foregroundColor(.accentColor)
                        } else if pool.lastGoodURL == node.url {
                            Text("上次成功").font(.caption).foregroundColor(.green)
                        }
                    }
                }
                .swipeActions {
                    if node.isCustom {
                        Button("删除", role: .destructive) { pool.removeCustom(node) }
                    }
                }
            }
            if pool.pinnedURL != nil {
                Button("恢复自动（iLoader 优先）") {
                    pool.pinnedURL = nil
                }
            }
            Button {
                Task { await pool.checkHealth() }
            } label: {
                Label(pool.healthChecking ? "检测中…" : "检测全部节点", systemImage: "waveform.path.ecg")
            }
            .disabled(pool.healthChecking)
            HStack {
                TextField("自定义节点地址（https://…）", text: $customURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
                Button("添加") {
                    pool.addCustom(name: customName, rawURL: customURL)
                    customName = ""; customURL = ""
                    Task { await pool.checkHealth() }
                }
                .disabled(customURL.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            TextField("自定义节点名字（可空）", text: $customName)
                .disableAutocorrection(true)
        } header: {
            Text("Anisette 节点")
        } footer: {
            Text("点一行固定该节点；国内直连节点不用开 VPN，自动模式排最后兜底；其余 Android ADI 节点默认不选。自定义节点左滑删除。")
        }
        }
        .task { await pool.checkHealth() }
        .navigationTitle("Anisette 节点")
        .navigationBarTitleDisplayMode(.inline)
    }
}


/// sheet(item:) 包装：prompt 内容变了（发码/报错）要换新弹窗状态。
private struct LCTwoFactorSheetItem: Identifiable {
    let prompt: LCTwoFactorPrompt
    var id: String {
        "\(prompt.sentDescription ?? "-")|\(prompt.lastError ?? "-")|\(prompt.numbers.map(\.id))"
    }
}

/// V42 2FA 弹窗，照 SideStore/SideInstaller 形态：先选验证码发到
/// 哪里（受信任设备 / 受信任电话短信 / 语音），选完才发码；发了
/// 之后弹窗内输 6 位码提交，可重发/换方式/取消。验证码只进内存。
private struct LCTwoFactorSheet: View {
    let prompt: LCTwoFactorPrompt
    let respond: (LCTwoFactorResponse) -> Void
    @State private var code = ""
    @FocusState private var codeFocused: Bool

    var body: some View {
        NavigationView {
            List {
                if let error = prompt.lastError {
                    Section {
                        Text(error).font(.subheadline).foregroundColor(.red)
                    }
                }
                if let sent = prompt.sentDescription {
                    Section {
                        Text("验证码已发送到\(sent)，输入 6 位验证码。")
                            .font(.subheadline)
                        TextField("6 位验证码", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .font(.title3.monospacedDigit())
                            .focused($codeFocused)
                            .onChange(of: code) { newValue in
                                code = String(newValue.filter(\.isNumber).prefix(6))
                            }
                        Button("提交验证码") {
                            respond(.submitCode(code))
                            code = ""
                        }
                        .disabled(code.count != 6)
                        Button("没收到，重新发送") { respond(.resend) }
                    } header: {
                        Text("输入验证码")
                    }
                    Section {
                        methodButtons
                    } header: {
                        Text("换个方式发送")
                    }
                } else {
                    Section {
                        methodButtons
                    } header: {
                        Text("验证码发到哪里")
                    } footer: {
                        Text("选完才发送。")
                    }
                }
                Section {
                    Button("取消登录", role: .destructive) { respond(.abort) }
                }
            }
            .navigationTitle("双重认证")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { if prompt.sentDescription != nil { codeFocused = true } }
        }
    }

    @ViewBuilder
    private var methodButtons: some View {
        Button {
            respond(.sendToDevices)
        } label: {
            Label("发送到受信任设备", systemImage: "iphone.and.arrow.forward")
        }
        ForEach(prompt.numbers) { number in
            if number.pushMode == "voice" {
                Button {
                    respond(.callNumber(numberID: number.id))
                } label: {
                    Label("语音播报到 \(number.label)", systemImage: "phone.arrow.up.right")
                }
            } else {
                Button {
                    respond(.sendSMS(numberID: number.id))
                } label: {
                    Label("短信发送到 \(number.label)", systemImage: "message")
                }
                Button {
                    respond(.callNumber(numberID: number.id))
                } label: {
                    Label("语音播报到 \(number.label)", systemImage: "phone.arrow.up.right")
                }
            }
        }
        if prompt.numbers.isEmpty {
            Text("没拿到受信任电话列表，只能发到受信任设备。")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}

// MARK: - 开发者门户 / 权限 / 证书（V42 二级菜单，V43 断线修复）

/// 本机当前签名证书信息：读 App Group 签名存储（签名引擎读那里，
/// 导出也以它为准），Team 走 LCUtils，序列号从 p12 里解出来与
/// 团队证书列表对照标记「本机在用」。解不出序列号就返回 nil，
/// 不猜。
private func LCCurrentCertInfo() -> (teamID: String?, serial: String?) {
    guard let data = LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData"),
          let password = LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword")
    else { return (nil, nil) }
    return (LCUtils.getCertTeamId(withKeyData: data, password: password),
            LCCertSerial(data: data, password: password))
}

private func LCCertSerial(data: Data, password: String) -> String? {
    let options = [kSecImportExportPassphrase as String: password] as CFDictionary
    var items: CFArray?
    guard SecPKCS12Import(data as CFData, options, &items) == errSecSuccess,
          let entries = items as? [[String: Any]],
          let identityRef = entries.first?[kSecImportItemIdentity as String]
    else { return nil }
    let identity = identityRef as! SecIdentity
    var certificate: SecCertificate?
    guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
          let certificate,
          let serialCF = SecCertificateCopySerialNumberData(certificate, nil)
    else { return nil }
    return (serialCF as Data).map { String(format: "%02X", $0) }.joined()
}

/// 序列号对照口径：只留十六进制位、大写、去前导零（门户返回的
/// serialNumber 与证书内序列号格式可能差前导零/大小写）。
private func LCNormalizedSerial(_ serial: String?) -> String? {
    guard let serial else { return nil }
    let hex = serial.uppercased().filter { $0.isHexDigit }
    let trimmed = String(hex.drop(while: { $0 == "0" }))
    return trimmed.isEmpty ? nil : trimmed
}

private func LCCertIsInUse(_ cert: LCDevCert, inUseSerial: String?) -> Bool {
    guard let mine = LCNormalizedSerial(inUseSerial),
          let theirs = LCNormalizedSerial(cert.serial) else { return false }
    return mine == theirs
}

@MainActor
final class LCDevPortalModel: ObservableObject {
    @Published var teams: [LCDevTeam] = []
    @Published var teamID: String?
    @Published var appIDs: [LCDevAppID] = []
    @Published var groups: [LCDevGroup] = []
    @Published var devices: [LCDevDevice] = []
    @Published var profiles: [LCDevProfile] = []
    @Published var certs: [LCDevCert] = []
    @Published var busy = false
    @Published var error: String?
    /// 成功提示（如描述文件到期），与 error 分开，刷新时清掉。
    @Published var notice: String?
    /// 至少跑完一次 loadAll（成功或失败），空状态文案靠它区分
    /// 「还没加载」和「加载完确实没有」。
    @Published var hasLoaded = false
    /// V46 缓存：拉一次缓存住，进页先显示缓存不重拉；手动刷新
    /// 才重拉，超过 10 分钟进页后台更新（不清空现有列表）。
    /// 在途请求挂在模型自己的 Task 上，页面跳转不取消它。
    private var lastLoadedAt: Date?
    private var loadTask: Task<Void, Never>?

    func loadIfNeeded() {
        if loadTask != nil { return }
        if hasLoaded, let last = lastLoadedAt,
           Date().timeIntervalSince(last) < 600 { return }
        loadTask = Task { [weak self] in
            await self?.loadAll(force: true)
            self?.loadTask = nil
        }
    }

    /// 取消类错误不弹给用户（页面跳转/任务取消不是真失败）。
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private var portal: LCDeveloperPortal? {
        LCHostSignManager.shared.session.map { LCDeveloperPortal(session: $0) }
    }

    /// 五张表各自独立加载：一张失败不连带其余，失败逐条汇总进
    /// error 显示，不再 try? 吞成 (0)。失败的表保留旧数据。
    func loadAll(force: Bool = false) async {
        if !force, hasLoaded { return }
        guard let portal else {
            error = "还没有登录会话，先回 ID 页登录再进门户。"
            hasLoaded = true
            return
        }
        guard !busy || force else { return }
        busy = true; error = nil; notice = nil
        // V76: 失败不写缓存时间。旧版 defer 无条件记
        // lastLoadedAt，没网点进来失败一次，10 分钟内
        // 再进页 loadIfNeeded 直接跳过、一直显示失败，
        // 有网了也不重试。团队拉到才算加载成功记时间；
        // 失败清掉，下次进页立刻重拉。
        var succeeded = false
        defer {
            busy = false; hasLoaded = true
            lastLoadedAt = succeeded ? Date() : nil
        }
        let anisette: LCAnisetteHeaders
        do {
            anisette = try await LCAnisetteV3.shared.fetchHeaders(sessionNodeURL: portal.session.anisetteNodeURL)
        } catch {
            if !Self.isCancellation(error) { self.error = "拿不到 Anisette 头，门户列表没加载：\(error.localizedDescription)" }
            return
        }
        do {
            teams = try await portal.listTeams(anisette: anisette)
            succeeded = true
        } catch {
            if !Self.isCancellation(error) { self.error = "团队列表加载失败：\(error.localizedDescription)" }
            return
        }
        if teamID == nil || !teams.contains(where: { $0.id == teamID }) {
            teamID = teams.first?.id
        }
        guard let teamID else {
            appIDs = []; groups = []; devices = []; profiles = []; certs = []
            error = "这个账号下没有开发者团队，门户里没有可管理的内容。免费账号一般会自动有一个个人团队；没有的话先在 SideStore 里登录一次，再回来刷新。"
            return
        }
        async let appIDsResult = capture { try await portal.listAppIDs(teamID: teamID, anisette: anisette) }
        async let groupsResult = capture { try await portal.listGroups(teamID: teamID, anisette: anisette) }
        async let devicesResult = capture { try await portal.listDevices(teamID: teamID, anisette: anisette) }
        async let profilesResult = capture { try await portal.listProfiles(teamID: teamID, anisette: anisette) }
        async let certsResult = capture { try await portal.listCertificates(teamID: teamID, anisette: anisette) }
        var failures: [String] = []
        switch await appIDsResult {
        case .success(let value): appIDs = value
        case .failure(let failure): failures.append("App IDs 加载失败：\(failure.localizedDescription)")
        }
        switch await groupsResult {
        case .success(let value): groups = value
        case .failure(let failure): failures.append("App Groups 加载失败：\(failure.localizedDescription)")
        }
        switch await devicesResult {
        case .success(let value): devices = value
        case .failure(let failure): if !Self.isCancellation(failure) { failures.append("设备列表加载失败：\(failure.localizedDescription)") }
        }
        switch await profilesResult {
        case .success(let value): profiles = value
        case .failure(let failure): if !Self.isCancellation(failure) { failures.append("描述文件列表加载失败：\(failure.localizedDescription)") }
        }
        switch await certsResult {
        case .success(let value): certs = value
        case .failure(let failure): if !Self.isCancellation(failure) { failures.append("证书列表加载失败：\(failure.localizedDescription)") }
        }
        if !failures.isEmpty {
            error = failures.joined(separator: "\n")
        }
    }

    nonisolated private func capture<T>(_ operation: @escaping () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await operation()) }
        catch { return .failure(error) }
    }

    /// 写操作：成功后先放 busy 再 loadAll 刷新列表（旧版 busy 还
    /// 占着就调 loadAll，被 guard 挡回去，写成功了列表也不动）。
    /// 回传成败，调用方成功后才清输入框。
    @discardableResult
    func perform(_ action: @escaping (LCDeveloperPortal, String, LCAnisetteHeaders) async throws -> Void) async -> Bool {
        guard let portal else {
            error = "还没有登录会话，先回 ID 页登录再操作。"
            return false
        }
        guard let teamID else {
            error = "还没有选中团队，先刷新拿到团队再操作。"
            return false
        }
        guard !busy else {
            error = "正在处理上一个操作，等它完成再试。"
            return false
        }
        busy = true; error = nil
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders(sessionNodeURL: portal.session.anisetteNodeURL)
            try await action(portal, teamID, anisette)
        } catch {
            if !Self.isCancellation(error) { self.error = error.localizedDescription }
            busy = false
            return false
        }
        busy = false
        await loadAll(force: true)
        return true
    }

    /// 描述文件注册/拉取入口：选 App ID 后调 downloadProfileExpiry
    /// 向门户注册/拉取，到期回显到 notice（门户没返回到期就如实说）。
    func registerProfile(for appID: LCDevAppID) async {
        guard !appID.id.isEmpty else {
            error = "这个 App ID 缺标识，不能生成描述文件。"
            return
        }
        var expiry: Date?? = nil
        let ok = await perform { portal, teamID, anisette in
            expiry = try await portal.downloadProfileExpiry(
                teamID: teamID, appIDID: appID.id, anisette: anisette)
        }
        guard ok else { return }
        if let expiryValue = expiry ?? nil {
            notice = "描述文件已注册/拉取（\(appID.identifier)），到期 \(expiryValue.formatted(date: .abbreviated, time: .omitted))。"
        } else {
            notice = "描述文件已注册/拉取（\(appID.identifier)），门户没返回到期时间。"
        }
    }
}

private struct LCDevTeamHeader: View {
    @ObservedObject var model: LCDevPortalModel
    var body: some View {
        Section {
            if model.teams.count > 1 {
                Picker("团队", selection: Binding(
                    get: { model.teamID ?? "" },
                    set: { model.teamID = $0; Task { await model.loadAll(force: true) } }
                )) {
                    ForEach(model.teams) { team in
                        Text(team.name).tag(team.id)
                    }
                }
                // 刷新/写操作进行中不许切团队，免得列表串队。
                .disabled(model.busy)
            } else if let team = model.teams.first {
                HStack {
                    Text(team.name)
                    Spacer()
                    Text(team.id).font(.caption).foregroundColor(.secondary)
                }
            } else if model.hasLoaded && !model.busy {
                Text("没有团队数据。账号可能没有开发者团队，或会话失效——回 ID 页重新登录后再刷新。")
                    .font(.subheadline).foregroundColor(.secondary)
            }
            Button {
                Task { await model.loadAll(force: true) }
            } label: {
                Label(model.busy ? "刷新中…" : "刷新", systemImage: "arrow.clockwise")
            }
            .disabled(model.busy)
            if let notice = model.notice {
                Text(notice).font(.subheadline).foregroundColor(.green)
                    .textSelection(.enabled)
            }
            if let error = model.error {
                Text(error).font(.subheadline).foregroundColor(.red)
                    .textSelection(.enabled)
            }
        }
    }
}

/// 开发者门户：App Groups / 设备 / 描述文件 / 证书（注册、删除先确认）。
/// model 由 ID 页 @StateObject 持有、三页共享，切团队三页同步。
struct LCDeveloperPortalView: View {
    @ObservedObject var model: LCDevPortalModel
    @State private var newGroupName = ""
    @State private var newGroupID = ""
    @State private var newDeviceName = ""
    @State private var newDeviceUDID = ""
    @State private var profileAppIDID = ""
    @State private var pendingDelete: (title: String, message: String, action: () -> Void)?

    private var selectedProfileAppID: LCDevAppID? {
        model.appIDs.first { !$0.id.isEmpty && $0.id == profileAppIDID }
    }

    var body: some View {
        let inUseSerial = LCCurrentCertInfo().serial
        return List {
            LCDevTeamHeader(model: model)
            // V47: 门户已签应用（团队 App IDs + 描述文件到期）
            // 从 ID 页移到开发者门户，左滑删 App ID（确认后果）；
            // 描述文件在下方一节也可删。
            Section(header: Text("已签应用（门户，\(model.appIDs.count)）")) {
                if model.appIDs.isEmpty {
                    Text(model.hasLoaded && !model.busy
                         ? "门户里还没有 App ID。"
                         : "正在从门户拉 App IDs…")
                        .font(.caption).foregroundColor(.secondary)
                }
                ForEach(Array(model.appIDs.enumerated()), id: \.offset) { _, appID in
                    let profile = model.profiles.first {
                        $0.appIDID == appID.id && !appID.id.isEmpty
                    }
                    let expiry = profile?.expiry ?? appID.expiry
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appID.name.isEmpty ? appID.identifier : appID.name)
                        Text(appID.identifier).font(.caption).foregroundColor(.secondary)
                        Text(expiry.map {
                            "到期 \($0.formatted(date: .abbreviated, time: .shortened))（剩 \(max(0, Int(ceil($0.timeIntervalSinceNow / 86_400)))) 天）"
                        } ?? "到期未知（门户没给描述文件到期）")
                            .font(.caption).foregroundColor(.secondary)
                        if appID.id.isEmpty {
                            Text("缺标识，不能删除").font(.caption).foregroundColor(.orange)
                        }
                    }
                    .swipeActions {
                        if !appID.id.isEmpty {
                            Button("删除", role: .destructive) {
                                pendingDelete = ("删除 App ID？",
                                    "删掉 \(appID.identifier) 后，用它签的 App 刷新时要重新注册，免费账号每周 App ID 名额有限；已装的 App 不受影响直到签名过期。确定删除？",
                                    { Task { await model.perform { portal, teamID, anisette in
                                        try await portal.deleteAppID(teamID: teamID, appIDID: appID.id, anisette: anisette)
                                    } } })
                            }
                        }
                    }
                }
            }
            Section(header: Text("App Groups（\(model.groups.count)）")) {
                ForEach(Array(model.groups.enumerated()), id: \.offset) { _, group in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name.isEmpty ? group.identifier : group.name)
                        Text(group.identifier).font(.caption).foregroundColor(.secondary)
                        if group.id.isEmpty {
                            Text("缺标识，不能删除").font(.caption).foregroundColor(.orange)
                        }
                    }
                    .swipeActions {
                        if !group.id.isEmpty {
                            Button("删除", role: .destructive) {
                                pendingDelete = ("删除 App Group？",
                                    "删掉 \(group.identifier) 后，用这个组的 App 共享数据会断开，描述文件也要重新生成。确定删除？",
                                    { Task { await model.perform { portal, teamID, anisette in
                                        try await portal.deleteGroup(teamID: teamID, groupID: group.id, anisette: anisette)
                                    } } })
                            }
                        }
                    }
                }
                TextField("新组名字（可空，自动生成）", text: $newGroupName)
                TextField("新组标识（group.xxx）", text: $newGroupID)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                Button("注册 App Group") {
                    let name = newGroupName
                    let id = newGroupID.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        if await model.perform({ portal, teamID, anisette in
                            try await portal.addGroup(teamID: teamID, name: name, identifier: id, anisette: anisette)
                        }) {
                            if newGroupName == name { newGroupName = "" }
                            if newGroupID.trimmingCharacters(in: .whitespacesAndNewlines) == id { newGroupID = "" }
                        }
                    }
                }
                .disabled(newGroupID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
            }
            Section(header: Text("设备（\(model.devices.count)）")) {
                ForEach(Array(model.devices.enumerated()), id: \.offset) { _, device in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        Text(device.udid).font(.caption).foregroundColor(.secondary)
                        if device.id.isEmpty {
                            Text("缺设备标识，不能删除（不会拿 UDID 冒充标识发送）")
                                .font(.caption).foregroundColor(.orange)
                        }
                    }
                    .swipeActions {
                        if !device.id.isEmpty {
                            Button("删除", role: .destructive) {
                                pendingDelete = ("删除设备？",
                                    "把 \(device.name) 从团队删掉后，这台设备上用免费签名装的 App 会失效；免费账号设备名额有限，删了不一定能马上加回。确定删除？",
                                    { Task { await model.perform { portal, teamID, anisette in
                                        try await portal.deleteDevice(teamID: teamID, deviceID: device.id, anisette: anisette)
                                    } } })
                            }
                        }
                    }
                }
                TextField("新设备名字（可空，自动生成）", text: $newDeviceName)
                TextField("新设备 UDID", text: $newDeviceUDID)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                Button("注册设备") {
                    let name = newDeviceName
                    let udid = newDeviceUDID.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        if await model.perform({ portal, teamID, anisette in
                            try await portal.addDevice(teamID: teamID, name: name, udid: udid, anisette: anisette)
                        }) {
                            if newDeviceName == name { newDeviceName = "" }
                            if newDeviceUDID.trimmingCharacters(in: .whitespacesAndNewlines) == udid { newDeviceUDID = "" }
                        }
                    }
                }
                .disabled(newDeviceUDID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
            }
            Section(header: Text("描述文件（\(model.profiles.count)）")) {
                ForEach(Array(model.profiles.enumerated()), id: \.offset) { _, profile in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name)
                        Text(profile.expiry.map { "到期 \($0.formatted(date: .abbreviated, time: .omitted))" } ?? profile.uuid)
                            .font(.caption).foregroundColor(.secondary)
                        if profile.id.isEmpty {
                            Text("缺标识，不能删除").font(.caption).foregroundColor(.orange)
                        }
                    }
                    .swipeActions {
                        if !profile.id.isEmpty {
                            Button("删除", role: .destructive) {
                                pendingDelete = ("删除描述文件？",
                                    "删掉后用它签的 App 下次刷新会重新生成；已装的 App 不受影响直到签名过期。确定删除？",
                                    { Task { await model.perform { portal, teamID, anisette in
                                        try await portal.deleteProfile(teamID: teamID, profileID: profile.id, anisette: anisette)
                                    } } })
                            }
                        }
                    }
                }
                if model.appIDs.filter({ !$0.id.isEmpty }).isEmpty {
                    Text("还没有可用的 App ID，先在「权限」页注册一个，再回来生成描述文件。")
                        .font(.caption).foregroundColor(.secondary)
                } else {
                    Picker("App ID", selection: $profileAppIDID) {
                        Text("选择 App ID").tag("")
                        ForEach(model.appIDs.filter { !$0.id.isEmpty }) { appID in
                            Text(appID.identifier).tag(appID.id)
                        }
                    }
                    .disabled(model.busy)
                    Button {
                        if let appID = selectedProfileAppID {
                            Task { await model.registerProfile(for: appID) }
                        }
                    } label: {
                        Label("注册/拉取描述文件", systemImage: "doc.badge.plus")
                    }
                    .disabled(model.busy || selectedProfileAppID == nil)
                    Text("选一个 App ID，向门户注册/拉取它的描述文件，到期时间显示在页面上方。")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            Section(header: Text("证书（\(model.certs.count)）")) {
                ForEach(model.certs) { cert in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(cert.name)
                            if LCCertIsInUse(cert, inUseSerial: inUseSerial) {
                                Text("本机在用").font(.caption).foregroundColor(.green)
                            }
                        }
                        Text([
                            cert.expiry.map { "到期 \($0.formatted(date: .abbreviated, time: .omitted))" },
                            cert.serial.map { "序列号 \($0)" },
                            cert.status,
                        ].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        .navigationTitle("开发者门户")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.loadIfNeeded() }
        .onChange(of: model.appIDs) { _ in
            if selectedProfileAppID == nil { profileAppIDID = "" }
        }
        .confirmationDialog(pendingDelete?.title ?? "",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) { pendingDelete?.action(); pendingDelete = nil }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(pendingDelete?.message ?? "")
        }
    }
}

/// 权限：团队 + 刷新 + App ID 列表，点进详情看/改 entitlements。
struct LCDevPermissionsView: View {
    @ObservedObject var model: LCDevPortalModel
    @State private var newName = ""
    @State private var newIdentifier = ""
    @State private var pendingDelete: LCDevAppID?

    var body: some View {
        List {
            LCDevTeamHeader(model: model)
            Section(header: Text("App IDs（\(model.appIDs.count)）")) {
                ForEach(Array(model.appIDs.enumerated()), id: \.offset) { _, appID in
                    NavigationLink {
                        LCDevAppIDDetailView(model: model, appID: appID)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(appID.name.isEmpty ? appID.identifier : appID.name)
                            Text(appID.identifier).font(.caption).foregroundColor(.secondary)
                            if appID.id.isEmpty {
                                Text("缺标识，不能删除/改权限").font(.caption).foregroundColor(.orange)
                            }
                        }
                    }
                    .swipeActions {
                        if !appID.id.isEmpty {
                            Button("删除", role: .destructive) { pendingDelete = appID }
                        }
                    }
                }
                TextField("新 App ID 名字（可空，自动生成）", text: $newName)
                TextField("新 App ID 标识（com.xxx）", text: $newIdentifier)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                Button("注册 App ID") {
                    let name = newName
                    let id = newIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        if await model.perform({ portal, teamID, anisette in
                            try await portal.addAppID(teamID: teamID, name: name, identifier: id, anisette: anisette)
                        }) {
                            if newName == name { newName = "" }
                            if newIdentifier.trimmingCharacters(in: .whitespacesAndNewlines) == id { newIdentifier = "" }
                        }
                    }
                }
                .disabled(newIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
            }
        }
        .navigationTitle("权限")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.loadIfNeeded() }
        .confirmationDialog("删除 App ID？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let appID = pendingDelete {
                    Task { await model.perform { portal, teamID, anisette in
                        try await portal.deleteAppID(teamID: teamID, appIDID: appID.id, anisette: anisette)
                    } }
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("删掉 \(pendingDelete?.identifier ?? "") 后，用它签的 App 刷新时要重新注册，免费账号每周 App ID 名额有限。确定删除？")
        }
    }
}

private struct LCDevAppIDDetailView: View {
    @ObservedObject var model: LCDevPortalModel
    let appID: LCDevAppID
    @State private var name: String

    init(model: LCDevPortalModel, appID: LCDevAppID) {
        self.model = model
        self.appID = appID
        _name = State(initialValue: appID.name)
    }

    private var current: LCDevAppID {
        model.appIDs.first { $0.id == appID.id } ?? appID
    }

    var body: some View {
        List {
            // 错误放页首，权限 footer 说的「上面显示」才对得上，
            // 改名/开关失败也不用滚到底才看见。
            if let error = model.error {
                Section {
                    Text(error).font(.subheadline).foregroundColor(.red)
                        .textSelection(.enabled)
                }
            }
            Section(header: Text("App ID")) {
                HStack {
                    Text("标识").foregroundColor(.secondary)
                    Spacer()
                    Text(current.identifier).textSelection(.enabled)
                }
                if current.id.isEmpty {
                    Text("缺标识，不能改名/改权限").font(.caption).foregroundColor(.orange)
                }
                HStack {
                    TextField("名字", text: $name)
                    Button("改名") {
                        let submitted = LCDeveloperPortal.normalizeName(name)
                        Task {
                            if await model.perform({ portal, teamID, anisette in
                                try await portal.updateAppID(teamID: teamID, appIDID: current.id,
                                                             extra: ["name": submitted], anisette: anisette)
                            }) {
                                name = submitted
                            }
                        }
                    }
                    .disabled(LCDeveloperPortal.normalizeName(name).isEmpty
                              || name == current.name || model.busy || current.id.isEmpty)
                }
                if let expiry = current.expiry {
                    HStack {
                        Text("到期").foregroundColor(.secondary)
                        Spacer()
                        Text(expiry.formatted(date: .abbreviated, time: .omitted))
                    }
                }
            }
            Section {
                ForEach(LCDevCapability.allCases, id: \.key) { capability in
                    Toggle(isOn: Binding(
                        get: { current.features[capability.key] ?? false },
                        set: { newValue in
                            Task { await model.perform { portal, teamID, anisette in
                                try await portal.updateAppID(
                                    teamID: teamID, appIDID: current.id,
                                    extra: [capability.key: newValue], anisette: anisette)
                            } }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(capability.label)
                            if let subtitle = capability.subtitle {
                                Text(subtitle).font(.caption).foregroundColor(.secondary)
                            }
                        }
                    }
                    .disabled(model.busy || current.id.isEmpty)
                }
            } header: {
                Text("权限")
            } footer: {
                Text("改完重新生成描述文件才生效。")
            }
            let unknownKeys = current.features.keys
                .filter { key in !LCDevCapability.allCases.contains { $0.key == key } }
                .sorted()
            if !unknownKeys.isEmpty {
                Section(header: Text("其他权限（只读）")) {
                    ForEach(unknownKeys, id: \.self) { key in
                        HStack {
                            Text(key).font(.caption)
                            Spacer()
                            Text((current.features[key] ?? false) ? "开" : "关")
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle(current.name.isEmpty ? "App ID" : current.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 证书（V42 二级菜单）：团队证书列表 + 本机当前签名证书
/// （导入 .p12 / 使用 SideStore 的证书 / 导出 / 吊销先确认）。
/// 存储口径与设置页导入一致：App Group 签名存储是签名引擎读的
/// 一份（导出以它为准），同时同步钥匙串两键；密码不进日志。
struct LCDevCertificatesView: View {
    @ObservedObject var model: LCDevPortalModel
    @ObservedObject private var sign = LCHostSignManager.shared
    @State private var importing = false
    @State private var pendingImport: Data?
    @State private var importPassword = ""
    @State private var showPasswordPrompt = false
    @State private var exportURL: URL?
    @State private var pendingRevoke: LCDevCert?
    @State private var pendingSideStoreCallback = false
    @State private var certRefreshTick = 0
    @State private var message: String?

    var body: some View {
        // tick 只为触发重读签名存储（导入后/SideStore 回传回来时）。
        let _ = certRefreshTick
        let certInfo = LCCurrentCertInfo()
        return List {
            LCDevTeamHeader(model: model)
            if sign.certLimitReached {
                Section {
                    Label("团队证书已满（当前 \(model.certs.count) 张），没法再生成新证书。",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text("本机没有可复用的私钥，只能吊销一张再生成。优先吊销标「咱们之前生成的」那张，别吊 SideStore 的——用被吊销证书签的 App 会立刻打不开。左滑吊销后会自动续上生成。")
                        .font(.subheadline).foregroundColor(.secondary)
                }
            }
            Section(header: Text("当前签名证书")) {
                if let teamID = certInfo.teamID {
                    HStack {
                        Label("本机证书（Team \(teamID)）", systemImage: "checkmark.seal.fill")
                        Spacer()
                        Text("使用中").font(.caption).foregroundColor(.green)
                    }
                    if let serial = certInfo.serial {
                        Text("序列号 \(serial)").font(.caption).foregroundColor(.secondary)
                    }
                    Button("导出证书（.p12）") { exportCurrentCert() }
                } else {
                    Text("本机还没有证书。登录后会自动生成，也可以手动点下面生成、导入 .p12，或使用 SideStore 的证书。")
                        .font(.subheadline).foregroundColor(.secondary)
                }
                Button {
                    Task {
                        if await sign.retryCertificateProvision() {
                            message = "证书已生成并设为当前签名证书。"
                            certRefreshTick += 1
                            await model.loadAll(force: true)
                        } else {
                            message = sign.lastError ?? "证书生成失败，看上面提示。"
                        }
                    }
                } label: {
                    Label(sign.busy ? "生成中…" : "自动生成证书", systemImage: "wand.and.stars")
                }
                .disabled(sign.busy || !sign.isLoggedIn)
                Button {
                    importing = true
                } label: {
                    Label("导入 .p12 证书", systemImage: "square.and.arrow.down")
                }
                Button {
                    importFromSideStore()
                } label: {
                    Label("使用 SideStore 的证书", systemImage: "arrow.down.doc")
                }
                if let message {
                    Text(message).font(.subheadline).foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            }
            Section(header: Text(teamCertsHeader),
                    footer: Text("左滑可吊销。证书满时吊销一张后会自动续上生成新证书。")) {
                ForEach(model.certs) { cert in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(cert.name)
                            if LCCertIsInUse(cert, inUseSerial: certInfo.serial) {
                                Text("本机在用").font(.caption).foregroundColor(.green)
                            }
                            // V50: 来源标清，满了引导吊咱们旧的，
                            // 不误吊 SideStore 的。
                            if cert.machineName == "FengHeGuai" {
                                Text("咱们之前生成的")
                                    .font(.caption).foregroundColor(.orange)
                            } else if cert.name.contains("SideStore")
                                        || (cert.machineName ?? "").contains("SideStore") {
                                Text("来源：SideStore")
                                    .font(.caption).foregroundColor(.secondary)
                            } else if let machine = cert.machineName {
                                Text("来源：\(machine)")
                                    .font(.caption).foregroundColor(.secondary)
                            } else {
                                Text("来源未知")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                        Text([
                            cert.expiry.map { "到期 \($0.formatted(date: .abbreviated, time: .omitted))" },
                            cert.serial.map { "序列号 \($0)" },
                            cert.status,
                        ].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundColor(.secondary)
                        if (cert.serial ?? "").isEmpty {
                            Text("缺序列号，不能吊销").font(.caption).foregroundColor(.orange)
                        }
                    }
                    .swipeActions {
                        if let serial = cert.serial, !serial.isEmpty {
                            Button("吊销", role: .destructive) { pendingRevoke = cert }
                        }
                    }
                }
            }
        }
        .navigationTitle("证书")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { model.loadIfNeeded() }
        .onAppear { certRefreshTick += 1 }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didBecomeActiveNotification)) { _ in
            certRefreshTick += 1
            if pendingSideStoreCallback {
                pendingSideStoreCallback = false
                if let teamID = LCCurrentCertInfo().teamID {
                    message = "已收到回传的证书，当前签名证书 Team \(teamID)。"
                } else {
                    message = "还没收到 SideStore 回传的证书。若刚在 SideStore 里取消了，点「使用 SideStore 的证书」重试；或在 SideStore 里导出 .p12 手动导入。"
                }
            }
        }
        .betterFileImporter(isPresented: $importing, types: [.p12], multiple: false, callback: { urls in
            guard let url = urls.first else {
                message = "没选到文件，重新选一次。"
                return
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                pendingImport = try Data(contentsOf: url)
                showPasswordPrompt = true
            } catch {
                message = "读不了选中的文件：\(error.localizedDescription)"
            }
        }, onDismiss: {
            importing = false
        })
        .alert("证书密码", isPresented: $showPasswordPrompt) {
            SecureField("p12 密码", text: $importPassword)
            Button("导入") { finishImport() }
            Button("取消", role: .cancel) { pendingImport = nil; importPassword = "" }
        } message: {
            Text("密码会存进钥匙串，同时写入 App Group 签名存储（签名引擎从那里读，与设置页导入同一口径），不进日志。")
        }
        .sheet(item: Binding(get: { exportURL.map { ExportItem(url: $0) } },
                             set: { if $0 == nil { exportURL = nil } })) { item in
            LCShareSheet(items: [item.url])
        }
        .confirmationDialog("吊销证书？",
                            isPresented: Binding(get: { pendingRevoke != nil },
                                                 set: { if !$0 { pendingRevoke = nil } }),
                            titleVisibility: .visible) {
            Button("吊销", role: .destructive) {
                if let cert = pendingRevoke, let serial = cert.serial, !serial.isEmpty {
                    Task {
                        let ok = await model.perform { portal, teamID, anisette in
                            try await portal.revokeCertificate(teamID: teamID, serial: serial, anisette: anisette)
                        }
                        // V44: 因证书满跳过来的，吊销后自动续上生成。
                        if ok && sign.certLimitReached {
                            if await sign.retryCertificateProvision() {
                                message = "已吊销，证书已自动生成并设为当前签名证书。"
                                certRefreshTick += 1
                                await model.loadAll(force: true)
                            } else {
                                message = sign.lastError ?? "吊销成功，但证书生成没续上，点「自动生成证书」重试。"
                            }
                        }
                    }
                }
                pendingRevoke = nil
            }
            Button("取消", role: .cancel) { pendingRevoke = nil }
        } message: {
            Text("吊销 \(pendingRevoke?.name ?? "") 后，用这张证书签的 App（包括 SideStore/缝合怪自己，如果用的是它）会立刻打不开，要重新签名。确定吊销？")
        }
    }

    /// 当前张数（门户给了上限就一并显示，没给不编）。
    private var teamCertsHeader: String {
        if let max = model.certs.compactMap({ $0.maxActiveCerts }).first {
            return "团队证书（\(model.certs.count)/\(max) 张）"
        }
        return "团队证书（\(model.certs.count) 张）"
    }

    private struct ExportItem: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private func finishImport() {
        defer { pendingImport = nil; importPassword = "" }
        guard let data = pendingImport else {
            message = "没有待导入的证书文件，重新选一次。"
            return
        }
        applyImportedCert(data: data, password: importPassword, source: "")
    }

    /// 使用 SideStore 的证书（照设置页 importCertificateFromSideStore）：
    /// 内置 SideStore 在时钥匙串直读；不在时走 sidestore:// 回调，
    /// 回传由设置页的 URL 处理写入签名存储，回来时本页重读回显。
    private func importFromSideStore() {
        if UserDefaults.sideStoreExist() {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: "signingCertificate",
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecAttrService as String: "com.kdt.livecontainer",
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            ]
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            guard status == errSecSuccess, let data = item as? Data else {
                message = status == errSecItemNotFound
                    ? "内置 SideStore 的钥匙串里没找到证书（可能还没在 SideStore 里登录签名）。先去 SideStore 里签一次，或导出 .p12 手动导入。"
                    : "读 SideStore 证书失败（Keychain 状态 \(status)）。"
                return
            }
            let passwordQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: "signingCertificatePassword",
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecAttrService as String: "com.kdt.livecontainer",
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            ]
            var passwordItem: CFTypeRef?
            var password = ""
            if SecItemCopyMatching(passwordQuery as CFDictionary, &passwordItem) == errSecSuccess,
               let passwordData = passwordItem as? Data,
               let decoded = String(data: passwordData, encoding: .utf8) {
                password = decoded
            }
            applyImportedCert(data: data, password: password, source: "SideStore ")
            return
        }
        guard let url = URL(string: "sidestore://certificate?callback_template=livecontainer%3A%2F%2Fcertificate%3Fcert%3D%24%28BASE64_CERT%29%26password%3D%24%28PASSWORD%29") else {
            message = "拼不出 SideStore 回调地址，没法打开 SideStore。"
            return
        }
        pendingSideStoreCallback = true
        message = "正在打开 SideStore，在那边确认后证书会回传回来。"
        Task {
            let opened = await UIApplication.shared.open(url)
            if !opened {
                pendingSideStoreCallback = false
                message = "打不开 SideStore（可能没装独立版 SideStore）。可以先在 SideStore 里导出 .p12，再用上面的「导入 .p12 证书」。"
            }
        }
    }

    /// 导入落盘统一口径：先验 Team 与本机一致（照设置页校验），
    /// 写签名存储 + LCAppGroupID，同步钥匙串两键并读回核对，
    /// 同步失败如实写 message（签名/导出都以签名存储为准）。
    private func applyImportedCert(data: Data, password: String, source: String) {
        guard let certTeam = LCUtils.getCertTeamId(withKeyData: data, password: password) else {
            message = "\(source)证书打不开：密码不对或文件不是有效的 .p12。"
            return
        }
        guard certTeam == LCSharedUtils.teamIdentifier() else {
            message = "\(source)证书 Team（\(certTeam)）与本机签名 Team（\(LCSharedUtils.teamIdentifier() ?? "读不到")）不一致，没导入。用它签的 App 在这台设备上装不了。"
            return
        }
        LCUtils.appGroupUserDefault.set(data, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(password, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")
        LCKeychain.write(data, account: "host.certificate.p12")
        LCKeychain.write(Data(password.utf8), account: "host.certificate.password")
        let keychainOK = LCKeychain.read(account: "host.certificate.p12") == data
            && LCKeychain.read(account: "host.certificate.password") == Data(password.utf8)
        message = keychainOK
            ? "\(source)证书已导入并设为当前签名证书（Team \(certTeam)）。"
            : "\(source)证书已写入签名存储并设为当前证书（Team \(certTeam)），但钥匙串同步读回不一致；签名照常走签名存储，导出也以签名存储为准。"
        certRefreshTick += 1
        LCV22LogWrite("证书页：已导入\(source.isEmpty ? "" : " SideStore")证书并设为当前证书", category: .signing)
    }

    private func exportCurrentCert() {
        // 导出以签名存储为准（设置页导入只写那里时也不会导出旧的），
        // 钥匙串只作兜底。
        guard let data = LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData")
                ?? LCKeychain.read(account: "host.certificate.p12") else {
            message = "没有可导出的证书。"
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("certificate.p12")
        do {
            try data.write(to: url, options: .atomic)
            exportURL = url
        } catch {
            message = "导出失败，写临时文件出错：\(error.localizedDescription)"
        }
    }
}

private struct LCShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - 免 JIT 模式（V45 从设置页移入 ID 块）

/// 免 JIT 证书与登录证书同一张：登录后自动生成/复用的证书由
/// LCCertProvisioner 同步进 LCCertificateData 存储，这里直接
/// 识别；手动导入别的证书入口保留在本块内。
struct LCJITLessSectionView: View {
    @State private var certificateDataFound = LCUtils.certificateData() != nil
    @State private var errorShow = false
    @State private var errorInfo = ""
    @StateObject private var importAlert = YesNoHelper()
    @StateObject private var removeAlert = YesNoHelper()
    @StateObject private var importFileAlert = AlertHelper<URL>()
    @StateObject private var importPasswordAlert = InputHelper()

    var body: some View {
        Section {
            HStack {
                Label("免 JIT 证书", systemImage: "checkmark.seal")
                Spacer()
                Text(certificateDataFound ? "已同步" : "未导入")
                    .font(.subheadline)
                    .foregroundColor(certificateDataFound ? .green : .secondary)
            }
            if certificateDataFound {
                Button(role: .destructive) {
                    Task { await removeCertificate() }
                } label: {
                    Label("lc.settings.removeCertificate".loc, systemImage: "trash")
                }
            }
            Button {
                Task { await importCertificate() }
            } label: {
                Label("lc.settings.importCertificate".loc, systemImage: "square.and.arrow.down")
            }
            NavigationLink {
                LCJITLessDiagnoseView()
            } label: {
                Label("lc.settings.jitlessDiagnose".loc, systemImage: "stethoscope")
            }
        } header: {
            Text("lc.settings.jitLess".loc)
        } footer: {
            Text("登录生成的证书自动同步到这里。")
        }
        .onAppear { certificateDataFound = LCUtils.certificateData() != nil }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
        } message: { Text(errorInfo) }
        .alert("lc.settings.importCertificate".loc, isPresented: $importAlert.show) {
            Button { importAlert.close(result: true) } label: { Text("lc.common.ok".loc) }
            Button("lc.common.cancel".loc, role: .cancel) { importAlert.close(result: false) }
        } message: { Text("lc.settings.importCertificateDesc".loc) }
        .alert("lc.settings.removeCertificate".loc, isPresented: $removeAlert.show) {
            Button(role: .destructive) { removeAlert.close(result: true) } label: { Text("lc.common.ok".loc) }
            Button("lc.common.cancel".loc, role: .cancel) { removeAlert.close(result: false) }
        } message: { Text("lc.settings.removeCertificateDesc".loc) }
        .betterFileImporter(isPresented: $importFileAlert.show, types: [.p12], multiple: false, callback: { fileUrls in
            importFileAlert.close(result: fileUrls[0])
        }, onDismiss: { importFileAlert.close(result: nil) })
        .textFieldAlert(
            isPresented: $importPasswordAlert.show,
            title: "lc.settings.importCertificateInputPassword".loc,
            text: $importPasswordAlert.initVal,
            placeholder: "",
            action: { newText in importPasswordAlert.close(result: newText) },
            actionCancel: { _ in
                importPasswordAlert.close(result: nil)
                importPasswordAlert.show = false
            })
    }

    private func importCertificate() async {
        guard let doImport = await importAlert.open(), doImport,
              let certificateURL = await importFileAlert.open(),
              let certificatePassword = await importPasswordAlert.open() else { return }
        let certificateData: Data
        do {
            certificateData = try Data(contentsOf: certificateURL)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
        guard let certTeamId = LCUtils.getCertTeamId(withKeyData: certificateData, password: certificatePassword),
              certTeamId == LCSharedUtils.teamIdentifier() else {
            errorInfo = "lc.settings.invalidCertError".loc
            errorShow = true
            return
        }
        LCCertProvisioner.syncToJITLessStorage(
            LCDevSigningIdentity(p12Data: certificateData, password: certificatePassword, teamID: certTeamId))
        certificateDataFound = true
    }

    private func removeCertificate() async {
        guard let doRemove = await removeAlert.open(), doRemove else { return }
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificateUpdateDate")
        certificateDataFound = false
        UserDefaults.standard.set(nil, forKey: "LCAppGroupID")
    }
}

/// V52: 刷新进度小窗口。V56 改自绘居中小卡片（原
/// UIAlertController 把转圈钉在底边 -52，压住取消按钮/
/// 阶段文字，位置必错）：标题、转圈居中、阶段文字、取消
/// 按钮自上而下约束排布，转圈不与任何元素重叠。阶段文字
/// 由 pipelineStage 实时更新（真实刷新阶段），完成
/// （stage 变 nil）自动关窗；取消按钮停流水线。
final class LCRefreshProgressPopup {
    static let shared = LCRefreshProgressPopup()
    private weak var card: LCRefreshProgressCardViewController?
    private var onCancel: (() -> Void)?

    func update(stage: String?, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        guard let stage else {
            card?.dismiss(animated: true)
            card = nil
            return
        }
        if let card, card.presentingViewController != nil {
            card.stageLabel.text = stage
            return
        }
        guard UIApplication.shared.applicationState == .active,
              let top = Self.topViewController(),
              top.presentedViewController == nil else { return }
        let controller = LCRefreshProgressCardViewController(stage: stage)
        controller.onCancel = { [weak self] in
            self?.card = nil
            self?.onCancel?()
        }
        controller.modalPresentationStyle = .overFullScreen
        controller.modalTransitionStyle = .crossDissolve
        card = controller
        top.present(controller, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow }
            ?? scenes.flatMap(\.windows).first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

private final class LCRefreshProgressCardViewController: UIViewController {
    let stageLabel = UILabel()
    var onCancel: (() -> Void)?
    private let initialStage: String

    init(stage: String) {
        initialStage = stage
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.35)

        let cardView = UIView()
        cardView.backgroundColor = .systemBackground
        cardView.layer.cornerRadius = 16
        cardView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cardView)

        let titleLabel = UILabel()
        titleLabel.text = "刷新签名"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.startAnimating()

        stageLabel.text = initialStage
        stageLabel.font = .preferredFont(forTextStyle: .subheadline)
        stageLabel.textColor = .secondaryLabel
        stageLabel.textAlignment = .center
        stageLabel.numberOfLines = 0

        let cancelButton = UIButton(type: .system)
        cancelButton.setTitle("取消", for: .normal)
        cancelButton.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true)
            self?.onCancel?()
        }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            titleLabel, spinner, stageLabel, cancelButton,
        ])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(stack)

        NSLayoutConstraint.activate([
            cardView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            cardView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            cardView.widthAnchor.constraint(
                lessThanOrEqualTo: view.widthAnchor, constant: -64),
            cardView.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
            stack.topAnchor.constraint(
                equalTo: cardView.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(
                equalTo: cardView.bottomAnchor, constant: -12),
            stack.leadingAnchor.constraint(
                equalTo: cardView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(
                equalTo: cardView.trailingAnchor, constant: -20),
            stageLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }
}

/// V52 刷新记录二级页：只列真刷新成功（描述文件换成功）。
struct LCRefreshHistoryView: View {
    @State private var records: [LCRefreshRecord] = []
    var body: some View {
        List {
            if records.isEmpty {
                Text("还没有刷新成功的记录。")
                    .font(.caption).foregroundColor(.secondary)
            }
            ForEach(records) { record in
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.appName)
                    Text(record.date.formatted(
                        date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundColor(.secondary)
                    Text(record.newExpiry.map {
                        "新到期 \($0.formatted(date: .abbreviated, time: .shortened))"
                    } ?? "新到期未知")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .navigationTitle("刷新记录")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { records = LCRefreshHistory.load() }
    }
}

/// V70: 快捷指令与定时自动刷新（ID 页一节）。
/// 两个指令都在系统「快捷指令」App 里搜「缝合怪」添加：
/// 一键续签=后台静默（Wi-Fi/自动化定时用）；流量刷新=
/// 前台自动开关蜂窝（没 Wi-Fi 手动用）。定时开关走系统后台
/// 任务择机唤起；整点准时靠快捷指令自动化，步骤写明。
struct LCAutoRefreshSectionView: View {
    @ObservedObject private var scheduler = LCAutoRefreshScheduler.shared
    @ObservedObject private var cellular = LCCellularRefreshCoordinator.shared
    @State private var trialNote: String?

    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(
                    bySettingHour: scheduler.hour,
                    minute: scheduler.minute, second: 0,
                    of: Date()) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents(
                    [.hour, .minute], from: date)
                scheduler.hour = c.hour ?? 6
                scheduler.minute = c.minute ?? 30
            })
    }

    var body: some View {
        Section {
            Toggle("定时自动刷新", isOn: $scheduler.enabled)
            if scheduler.enabled {
                DatePicker("每天时间", selection: timeBinding,
                           displayedComponents: .hourAndMinute)
                Text("下次：\(scheduler.nextFireDate.formatted(date: .abbreviated, time: .shortened)) 后系统择机唤起（iOS 后台任务不保证整点）。Wi-Fi 下静默刷；流量下不硬跑，发通知提醒用流量快捷指令。")
                    .font(.caption).foregroundColor(.secondary)
                if let last = scheduler.lastRun {
                    Text("上次触发：\(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundColor(.secondary)
                }
                Button {
                    Task {
                        let ok = await scheduler.runOnce()
                        trialNote = ok ? "试跑完成，已刷新一轮。"
                            : "试跑没刷成，看通知/日志里的真实原因。"
                    }
                } label: {
                    Label("现在试跑一轮", systemImage: "play.circle")
                }
                if let trialNote {
                    Text(trialNote).font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Button {
                if let url = URL(string: "shortcuts://") {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label("打开「快捷指令」添加", systemImage: "bolt.horizontal.circle")
            }
            Text("整点准时自动刷（推荐）：快捷指令 → 自动化 → + → 特定时间（选每天、立即运行）→ 添加操作搜「缝合怪一键续签」→ 完成。Wi-Fi 下后台静默刷，不用打开缝合怪。旧版建的续签指令已失效的，删掉按这个重加。")
                .font(.caption).foregroundColor(.secondary)
            Toggle("蜂窝网络刷新", isOn: $cellular.enabled)
            if cellular.enabled {
                HStack {
                    Text("开启流量快捷指令名")
                    Spacer()
                    TextField("开蜂窝", text: $cellular.turnOnName)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 140)
                }
                HStack {
                    Text("关闭流量快捷指令名")
                    Spacer()
                    TextField("关蜂窝", text: $cellular.turnOffName)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 140)
                }
                Text("没 Wi-Fi 用流量刷（照三合一里 Side 的蜂窝刷新）：先联网预下载描述文件 → 自动跳「\(cellular.turnOffName)」关蜂窝 → 回来注入 → 自动跳「\(cellular.turnOnName)」开蜂窝 → 回来报结果。不用手动开飞行。回环 VPN（Surge/LocalDevVPN）保持开着。")
                    .font(.caption).foregroundColor(.secondary)
                Text("两个快捷指令各两个动作：①设定蜂窝数据（开/关）②打开 URL \(LCCellularRefreshCoordinator.returnURLString)（用 Launch App 动作填这个地址也行）。旧指令第二个动作若是 sidestore:// 要改成这个，不然跳去 SideStore。名字和上面填的一致即可。")
                    .font(.caption).foregroundColor(.secondary)
            }
            Text("流量快捷指令：快捷指令里搜「缝合怪流量刷新签名」添加（可放桌面），运行后走上面自动开关蜂窝序列。后台「一键续签」在流量下会明说没刷并提醒用这个，不会静默失败。")
                .font(.caption).foregroundColor(.secondary)
        } header: {
            Text("快捷指令与自动刷新")
        }
    }
}
