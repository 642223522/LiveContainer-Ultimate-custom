//
//  LCHostSignViews.swift
//  缝合怪 V39 — ID 登录页（容器搜索栏右侧胶囊推入，不用 sheet，
//  登录过程逐步可见不跳回）。登录本体照 SideInstaller 新规则
//  （见 LCHostSignManager/LCAnisetteV3/LCGSAAuth 注释与
//  THIRD_PARTY_NOTICES 归属）。密码只进 SRP，不落盘不上传。
//  V43：手动刷新 / ID 签名安装接桌面签名流水线重签 + OTA
//  安装；已签列表读 LCDesktopSignRegistry。
//

import SwiftUI

/// 搜索栏右侧签名胶囊：未登录显示「登录」，已登录显示真实
/// 剩余天数（读 embedded.mobileprovision 到期，不编数；
/// 读不到到期显示「已登录」）。
struct LCHostSignCapsule: View {
    @ObservedObject private var sign = LCHostSignManager.shared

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
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Capsule().fill(Color(UIColor.secondarySystemBackground)))
            .foregroundColor(Color(UIColor.label))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(sign.isLoggedIn ? "签名剩余天数，点进 ID 页" : "登录 Apple ID")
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
    @ObservedObject private var ota = LCOtaInstaller.shared
    @State private var email = ""
    @State private var password = ""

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
            if let status = sign.statusText {
                Section {
                    HStack(spacing: 8) {
                        if sign.busy { ProgressView() }
                        Text(status).font(.subheadline)
                    }
                    if sign.pipelineStage != nil {
                        Button("取消", role: .cancel) { sign.cancelPipeline() }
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
            Section {
                if sign.isLoggedIn {
                    NavigationLink {
                        LCDeveloperPortalView()
                    } label: {
                        Label("开发者门户", systemImage: "hammer")
                    }
                    NavigationLink {
                        LCDevPermissionsView()
                    } label: {
                        Label("权限", systemImage: "lock.shield")
                    }
                    NavigationLink {
                        LCDevCertificatesView()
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
            }
            // V41：节点列表收进二级菜单，ID 页只留当前节点一行入口。
            Section {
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
        }
        .navigationTitle("Apple ID")
        .navigationBarTitleDisplayMode(.inline)
        // V42: 2FA 弹窗（先选发送方式，选完发码，弹窗内输码）。
        .sheet(item: Binding(
            get: { sign.twoFactorPrompt.map { LCTwoFactorSheetItem(prompt: $0) } },
            set: { if $0 == nil { sign.respondTwoFactor(.abort) } }
        )) { item in
            LCTwoFactorSheet(prompt: item.prompt) { response in
                sign.respondTwoFactor(response)
            }
            .interactiveDismissDisabled(true)
        }
        // V43: 手动刷新 OTA 安装窗（owner 门控，容器页另有一份；
        // 挂 background 节点避开与 2FA sheet 同 view 冲突）。
        .background(
            EmptyView().sheet(isPresented: Binding(
                get: { ota.isPresenting && ota.owner == .hostSign },
                set: { if !$0 { ota.finish() } }
            )) {
                LCOtaInstallSheet()
            }
        )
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
            Text("走公共 Anisette 节点（默认 iLoader，其次 jkcoxson，不用 Gnoix 官方节点）。身份被 Apple 拒绝（-29004）会自动换新身份重试，每台服务器最多 20 个、最多两台；试通的身份保存复用。")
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
            }
            .font(.subheadline)
            if let expiry = LCHostSignManager.hostProvisionExpiry() {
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

        Section(header: Text("已签应用")) {
            // V43: 读已签注册表（ID 签名安装/手动刷新时登记），
            // 不再写死一行。到期按描述文件到期算剩余天数。
            let signedApps = LCDesktopSignRegistry.load()
            if signedApps.isEmpty {
                Text("还没有通过 ID 签名安装或手动刷新签过的应用。容器页「+」里选「ID 签名安装」，或点下面手动刷新，签完会登记在这里。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(signedApps) { app in
                    HStack {
                        Image(systemName: "app.badge.checkmark")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                            Text(app.bundleID)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text(app.expiry.map {
                                "到期 \($0.formatted(date: .abbreviated, time: .shortened))（剩 \(max(0, Int(ceil($0.timeIntervalSinceNow / 86_400)))) 天）"
                            } ?? "到期未知")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("移除登记", role: .destructive) {
                            LCDesktopSignRegistry.remove(bundleID: app.bundleID)
                            // 触发列表重读（注册表在 defaults 里）。
                            sign.objectWillChange.send()
                        }
                    }
                }
            }
        }

        Section {
            Button {
                sign.startManualRefresh()
            } label: {
                Label("手动刷新签名", systemImage: "arrow.clockwise")
            }
            .disabled(sign.busy)
            Button("登出（清票据与身份）", role: .destructive) {
                sign.signOut()
            }
            .disabled(sign.busy)
        } footer: {
            Text("自动刷新不开，只手动：重签当前应用并 OTA 覆盖安装。登出清除会话票据、Anisette 身份与已导入的签名证书。")
        }
    }

}

/// V41 二级菜单：26 个内置节点 + 自定义，点进来才展开并检测健康。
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
            Text("公开清单 26 个节点（servers.sidestore.io 清单 22 个 + iLoader/StikStore 等），默认 iLoader → jkcoxson，健康活的优先、自动换活；Android ADI 节点（含 ani.sidestore.io 家族）Apple 会拒票据，默认不选，只能手动固定。自定义节点填地址保存，参与检测与轮换，左滑删除。身份重试最多两台服务器各 20 个。")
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
                        Text("选完才发送。受信任设备会弹出 Apple 的验证码窗口；短信/语音发到账号的受信任电话。")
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

// MARK: - 开发者门户 / 权限（V42 二级菜单）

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

    private var portal: LCDeveloperPortal? {
        LCHostSignManager.shared.session.map { LCDeveloperPortal(session: $0) }
    }

    func loadAll() async {
        guard let portal, !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders()
            teams = try await portal.listTeams(anisette: anisette)
            if teamID == nil || !teams.contains(where: { $0.id == teamID }) {
                teamID = teams.first?.id
            }
            guard let teamID else { return }
            async let appIDsTask = portal.listAppIDs(teamID: teamID, anisette: anisette)
            async let groupsTask = portal.listGroups(teamID: teamID, anisette: anisette)
            async let devicesTask = portal.listDevices(teamID: teamID, anisette: anisette)
            async let profilesTask = portal.listProfiles(teamID: teamID, anisette: anisette)
            async let certsTask = portal.listCertificates(teamID: teamID, anisette: anisette)
            appIDs = try await appIDsTask
            groups = (try? await groupsTask) ?? []
            devices = (try? await devicesTask) ?? []
            profiles = (try? await profilesTask) ?? []
            certs = (try? await certsTask) ?? []
        } catch {
            self.error = error.localizedDescription
        }
    }

    func perform(_ action: @escaping (LCDeveloperPortal, String, LCAnisetteHeaders) async throws -> Void) async {
        guard let portal, let teamID, !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders()
            try await action(portal, teamID, anisette)
        } catch {
            self.error = error.localizedDescription
            return
        }
        await loadAll()
    }
}

private struct LCDevTeamHeader: View {
    @ObservedObject var model: LCDevPortalModel
    var body: some View {
        Section {
            if model.teams.count > 1 {
                Picker("团队", selection: Binding(
                    get: { model.teamID ?? "" },
                    set: { model.teamID = $0; Task { await model.loadAll() } }
                )) {
                    ForEach(model.teams) { team in
                        Text(team.name).tag(team.id)
                    }
                }
            } else if let team = model.teams.first {
                HStack {
                    Text(team.name)
                    Spacer()
                    Text(team.id).font(.caption).foregroundColor(.secondary)
                }
            }
            Button {
                Task { await model.loadAll() }
            } label: {
                Label(model.busy ? "刷新中…" : "刷新", systemImage: "arrow.clockwise")
            }
            .disabled(model.busy)
            if let error = model.error {
                Text(error).font(.subheadline).foregroundColor(.red)
                    .textSelection(.enabled)
            }
        }
    }
}

/// 开发者门户：App Groups / 设备 / 描述文件 / 证书（注册、删除先确认）。
struct LCDeveloperPortalView: View {
    @StateObject private var model = LCDevPortalModel()
    @State private var newGroupName = ""
    @State private var newGroupID = ""
    @State private var newDeviceName = ""
    @State private var newDeviceUDID = ""
    @State private var pendingDelete: (title: String, message: String, action: () -> Void)?

    var body: some View {
        List {
            LCDevTeamHeader(model: model)
            Section(header: Text("App Groups（\(model.groups.count)）")) {
                ForEach(model.groups) { group in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name.isEmpty ? group.identifier : group.name)
                        Text(group.identifier).font(.caption).foregroundColor(.secondary)
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) {
                            pendingDelete = ("删除 App Group？",
                                "删掉 \(group.identifier) 后，用这个组的 App 共享数据会断开，描述文件也要重新生成。确定删除？",
                                { Task { await model.perform { portal, teamID, anisette in
                                    try await portal.deleteGroup(teamID: teamID, groupID: group.id, anisette: anisette)
                                } } })
                        }
                    }
                }
                TextField("新组名字", text: $newGroupName)
                TextField("新组标识（group.xxx）", text: $newGroupID)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                Button("注册 App Group") {
                    let name = newGroupName, id = newGroupID
                    newGroupName = ""; newGroupID = ""
                    Task { await model.perform { portal, teamID, anisette in
                        try await portal.addGroup(teamID: teamID, name: name, identifier: id, anisette: anisette)
                    } }
                }
                .disabled(newGroupID.isEmpty || model.busy)
            }
            Section(header: Text("设备（\(model.devices.count)）")) {
                ForEach(model.devices) { device in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        Text(device.udid).font(.caption).foregroundColor(.secondary)
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) {
                            pendingDelete = ("删除设备？",
                                "把 \(device.name) 从团队删掉后，这台设备上用免费签名装的 App 会失效；免费账号设备名额有限，删了不一定能马上加回。确定删除？",
                                { Task { await model.perform { portal, teamID, anisette in
                                    try await portal.deleteDevice(teamID: teamID, deviceID: device.id, anisette: anisette)
                                } } })
                        }
                    }
                }
                TextField("新设备名字", text: $newDeviceName)
                TextField("新设备 UDID", text: $newDeviceUDID)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                Button("注册设备") {
                    let name = newDeviceName, udid = newDeviceUDID
                    newDeviceName = ""; newDeviceUDID = ""
                    Task { await model.perform { portal, teamID, anisette in
                        try await portal.addDevice(teamID: teamID, name: name, udid: udid, anisette: anisette)
                    } }
                }
                .disabled(newDeviceUDID.isEmpty || model.busy)
            }
            Section(header: Text("描述文件（\(model.profiles.count)）")) {
                ForEach(model.profiles) { profile in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name)
                        Text(profile.expiry.map { "到期 \($0.formatted(date: .abbreviated, time: .omitted))" } ?? profile.uuid)
                            .font(.caption).foregroundColor(.secondary)
                    }
                    .swipeActions {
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
            Section(header: Text("证书（\(model.certs.count)）")) {
                ForEach(model.certs) { cert in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cert.name)
                        Text(cert.expiry.map { "到期 \($0.formatted(date: .abbreviated, time: .omitted))" } ?? (cert.status ?? ""))
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
        }
        .navigationTitle("开发者门户")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadAll() }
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
    @StateObject private var model = LCDevPortalModel()
    @State private var newName = ""
    @State private var newIdentifier = ""
    @State private var pendingDelete: LCDevAppID?

    var body: some View {
        List {
            LCDevTeamHeader(model: model)
            Section(header: Text("App IDs（\(model.appIDs.count)）")) {
                ForEach(model.appIDs) { appID in
                    NavigationLink {
                        LCDevAppIDDetailView(model: model, appID: appID)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(appID.name.isEmpty ? appID.identifier : appID.name)
                            Text(appID.identifier).font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .swipeActions {
                        Button("删除", role: .destructive) { pendingDelete = appID }
                    }
                }
                TextField("新 App ID 名字", text: $newName)
                TextField("新 App ID 标识（com.xxx）", text: $newIdentifier)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                Button("注册 App ID") {
                    let name = newName, id = newIdentifier
                    newName = ""; newIdentifier = ""
                    Task { await model.perform { portal, teamID, anisette in
                        try await portal.addAppID(teamID: teamID, name: name, identifier: id, anisette: anisette)
                    } }
                }
                .disabled(newIdentifier.isEmpty || model.busy)
            }
        }
        .navigationTitle("权限")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadAll() }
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
            Section(header: Text("App ID")) {
                HStack {
                    Text("标识").foregroundColor(.secondary)
                    Spacer()
                    Text(current.identifier).textSelection(.enabled)
                }
                HStack {
                    TextField("名字", text: $name)
                    Button("改名") {
                        let newName = name
                        Task { await model.perform { portal, teamID, anisette in
                            try await portal.updateAppID(teamID: teamID, appIDID: current.id,
                                                         extra: ["name": newName], anisette: anisette)
                        } }
                    }
                    .disabled(name.isEmpty || name == current.name || model.busy)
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
                    Toggle(capability.label, isOn: Binding(
                        get: { current.features[capability.key] ?? false },
                        set: { newValue in
                            Task { await model.perform { portal, teamID, anisette in
                                try await portal.updateAppID(
                                    teamID: teamID, appIDID: current.id,
                                    extra: [capability.key: newValue], anisette: anisette)
                            } }
                        }
                    ))
                    .disabled(model.busy)
                }
            } header: {
                Text("权限")
            } footer: {
                Text("开关走门户 updateAppId；免费账号有些权限 Apple 不给开，开了报错会在上面显示。改完描述文件要重新生成才生效。")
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
            if let error = model.error {
                Section {
                    Text(error).font(.subheadline).foregroundColor(.red)
                }
            }
        }
        .navigationTitle(current.name.isEmpty ? "App ID" : current.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 证书（V42 二级菜单）：团队证书列表 + 本机当前签名证书
/// （导入 .p12 / 使用 SideStore 的证书 / 导出 / 吊销先确认）。
/// 私钥只进钥匙串（导入同时写现有免 JIT 证书存储供签名引擎读，
/// 与设置页导入同一口径）；导出由用户在分享面板选去向；
/// 日志不记证书内容/密码。
struct LCDevCertificatesView: View {
    @StateObject private var model = LCDevPortalModel()
    @State private var importing = false
    @State private var pendingImport: Data?
    @State private var importPassword = ""
    @State private var showPasswordPrompt = false
    @State private var exportURL: URL?
    @State private var pendingRevoke: LCDevCert?
    @State private var message: String?

    private var currentCertTeamID: String? {
        guard let data = LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData"),
              let password = LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword")
        else { return nil }
        return LCUtils.getCertTeamId(withKeyData: data, password: password)
    }

    var body: some View {
        List {
            LCDevTeamHeader(model: model)
            Section(header: Text("当前签名证书")) {
                if let teamID = currentCertTeamID {
                    HStack {
                        Label("本机证书（Team \(teamID)）", systemImage: "checkmark.seal.fill")
                        Spacer()
                        Text("使用中").font(.caption).foregroundColor(.green)
                    }
                    Button("导出证书（.p12）") { exportCurrentCert() }
                } else {
                    Text("本机还没有导入证书。导入 .p12，或在 SideStore 里导出它的证书再导入这里使用。")
                        .font(.subheadline).foregroundColor(.secondary)
                }
                Button {
                    importing = true
                } label: {
                    Label("导入 .p12 证书", systemImage: "square.and.arrow.down")
                }
                if let message {
                    Text(message).font(.subheadline).foregroundColor(.secondary)
                }
            }
            Section(header: Text("团队证书（\(model.certs.count)）")) {
                ForEach(model.certs) { cert in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(cert.name)
                            if cert.machineName != nil || cert.name.contains("SideStore") {
                                Text("来源：\(cert.machineName ?? "SideStore")")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                        }
                        Text([
                            cert.expiry.map { "到期 \($0.formatted(date: .abbreviated, time: .omitted))" },
                            cert.serial.map { "序列号 \($0)" },
                            cert.status,
                        ].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundColor(.secondary)
                    }
                    .swipeActions {
                        if cert.serial != nil {
                            Button("吊销", role: .destructive) { pendingRevoke = cert }
                        }
                    }
                }
            }
        }
        .navigationTitle("证书")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.loadAll() }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.p12]) { result in
            if case .success(let url) = result,
               let data = try? Data(contentsOf: url) {
                pendingImport = data
                showPasswordPrompt = true
            }
        }
        .alert("证书密码", isPresented: $showPasswordPrompt) {
            SecureField("p12 密码", text: $importPassword)
            Button("导入") { finishImport() }
            Button("取消", role: .cancel) { pendingImport = nil; importPassword = "" }
        } message: {
            Text("密码只存钥匙串，不进日志。")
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
                if let cert = pendingRevoke, let serial = cert.serial {
                    Task { await model.perform { portal, teamID, anisette in
                        try await portal.revokeCertificate(teamID: teamID, serial: serial, anisette: anisette)
                    } }
                }
                pendingRevoke = nil
            }
            Button("取消", role: .cancel) { pendingRevoke = nil }
        } message: {
            Text("吊销 \(pendingRevoke?.name ?? "") 后，用这张证书签的 App（包括 SideStore/缝合怪自己，如果用的是它）会立刻打不开，要重新签名。确定吊销？")
        }
    }

    private struct ExportItem: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    private func finishImport() {
        defer { pendingImport = nil; importPassword = "" }
        guard let data = pendingImport else { return }
        guard LCUtils.getCertTeamId(withKeyData: data, password: importPassword) != nil else {
            message = "证书打不开：密码不对或文件不是有效的 .p12。"
            return
        }
        // 私钥进钥匙串；同时写现有免 JIT 证书存储（签名引擎读那里，
        // 与设置页导入同一口径）。
        LCKeychain.write(data, account: "host.certificate.p12")
        LCKeychain.write(Data(importPassword.utf8), account: "host.certificate.password")
        LCUtils.appGroupUserDefault.set(data, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(importPassword, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        message = "证书已导入并设为当前签名证书。"
        LCV22LogWrite("证书页：已导入 p12 并设为当前证书", category: .signing)
    }

    private func exportCurrentCert() {
        guard let data = LCKeychain.read(account: "host.certificate.p12")
                ?? LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData") else {
            message = "没有可导出的证书。"
            return
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("certificate.p12")
        try? data.write(to: url)
        exportURL = url
    }
}

private struct LCShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
