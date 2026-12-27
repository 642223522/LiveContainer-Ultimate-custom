//
//  LCHostSignViews.swift
//  缝合怪 V39 — ID 登录页（容器搜索栏右侧胶囊推入，不用 sheet，
//  登录过程逐步可见不跳回）。登录本体照 SideInstaller 新规则
//  （见 LCHostSignManager/LCAnisetteV3/LCGSAAuth 注释与
//  THIRD_PARTY_NOTICES 归属）。密码只进 SRP，不落盘不上传。
//  门户续签步未接通：手动刷新如实报错，不假装成功。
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
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        List {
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
            HStack {
                Image(systemName: "app.badge.checkmark")
                VStack(alignment: .leading, spacing: 2) {
                    Text("缝合怪（本机）")
                    Text(sign.signingDaysRemaining.map { "剩余 \($0) 天" } ?? "到期未知")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            Text("门户已签应用列表与续签（apptokens 换票+证书/描述文件+重签安装）尚未接通，刷新会如实报错，不会假装成功。")
                .font(.caption)
                .foregroundColor(.secondary)
        }

        Section {
            Button {
                Task { await sign.refreshIfNeeded(force: true) }
            } label: {
                Label("手动刷新签名", systemImage: "arrow.clockwise")
            }
            .disabled(sign.busy)
            Button("登出（清票据与身份）", role: .destructive) {
                sign.signOut()
            }
            .disabled(sign.busy)
        } footer: {
            Text("自动刷新不开，只手动。登出清除钥匙串里的会话票据与 Anisette 身份。")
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
        NavigationStack {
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
        .presentationDetents([.medium, .large])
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
