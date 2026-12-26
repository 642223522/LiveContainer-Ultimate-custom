// LCHostSignViews.swift — 缝合怪 V25（待合并）
// 设置「签名与证书」区（照 Gnoix 截图结构，自写 UI）+ ⚡️页 DDI 区。
// 不含：导入独立 P12 证书、开发者工具（用户划掉）。

import SwiftUI

/// 设置页签名段。合并时放进「多任务与沙盒 / 签名与证书」双段切换的签名段。
struct LCHostSignSettingsSection: View {
    @ObservedObject private var sign = LCHostSignManager.shared
    @ObservedObject private var pool = LCAnisetteNodePool.shared
    @State private var showLogin = false
    @State private var showNodes = false
    @State private var showShortcutGuide = false

    var body: some View {
        Section {
            // Apple ID 账号
            Button { if !sign.isLoggedIn { showLogin = true } } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple ID 账号").foregroundStyle(.primary)
                        Text(sign.session?.email ?? "未登录")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(sign.isLoggedIn ? "已登录" : "登录")
                        .font(.footnote)
                        .foregroundStyle(sign.isLoggedIn ? .blue : .secondary)
                }
            }
            if sign.isLoggedIn {
                Button("立即续签") {
                    Task { await sign.refreshIfNeeded(force: true) }
                }
                Button("退出登录", role: .destructive) { sign.signOut() }
            }

            // 设备配对凭证（状态位，合并时接现有配对逻辑）
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("设备配对凭证")
                    Text("端内直装、同步与内置 JIT 必需")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text("未配对").font(.footnote).foregroundStyle(.secondary)
            }

            // Anisette 节点：只公共节点，自动换活
            Button { showNodes = true } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Anisette 节点").foregroundStyle(.primary)
                        Text(pool.pinnedURL ?? "自动换活节点（公共节点）")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            // 本机通道（状态位）
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("本机通道")
                    Text("Wi-Fi / 热点自动免 VPN 直连，纯蜂窝回退回环")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            // 自动续签阈值
            Picker("自动续签阈值", selection: $sign.threshold) {
                ForEach(LCRefreshThreshold.allCases) { Text($0.label).tag($0) }
            }

            // 快捷指令自动续签指引
            Button { showShortcutGuide = true } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("快捷指令自动续签指引").foregroundStyle(.primary)
                        Text("配置系统自动化，后台定时无感防掉签")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("签名与证书")
        } footer: {
            if let error = sign.lastError {
                Text(error).foregroundStyle(.red)
            }
        }
        .sheet(isPresented: $showLogin) { LCHostLoginView() }
        .sheet(isPresented: $showNodes) { LCAnisetteNodePickerView() }
        .sheet(isPresented: $showShortcutGuide) { LCShortcutGuideView() }
        .alert("检测到旧登录", isPresented: $sign.hasStaleSessionPrompt) {
            Button("继续使用") { sign.acceptStaleSession() }
            Button("清除", role: .destructive) { sign.signOut() }
        } message: {
            Text("重装后钥匙串里还留着上次的登录票据。要继续用还是清除？")
        }
    }
}

struct LCHostLoginView: View {
    @ObservedObject private var sign = LCHostSignManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var codeContinuation: CheckedContinuation<String?, Never>?
    @State private var showCodePrompt = false
    @State private var code = ""

    var body: some View {
        NavigationView {
            Form {
                TextField("Apple ID 邮箱", text: $email)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                SecureField("密码（不保存）", text: $password)
                if let error = sign.lastError {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
            }
            .navigationTitle("登录 Apple ID")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(sign.busy ? "登录中…" : "登录") {
                        Task {
                            await sign.signIn(email: email, password: password) {
                                await withCheckedContinuation { cont in
                                    Task { @MainActor in
                                        codeContinuation = cont
                                        showCodePrompt = true
                                    }
                                }
                            }
                            password = ""
                            if sign.isLoggedIn { dismiss() }
                        }
                    }
                    .disabled(sign.busy || email.isEmpty || password.isEmpty)
                }
            }
            .alert("双重认证", isPresented: $showCodePrompt) {
                TextField("6 位验证码", text: $code).keyboardType(.numberPad)
                Button("确定") {
                    codeContinuation?.resume(returning: code)
                    codeContinuation = nil
                    code = ""
                }
                Button("取消", role: .cancel) {
                    codeContinuation?.resume(returning: nil)
                    codeContinuation = nil
                }
            }
        }
    }
}

struct LCAnisetteNodePickerView: View {
    @ObservedObject private var pool = LCAnisetteNodePool.shared
    @State private var newName = ""
    @State private var newURL = ""

    var body: some View {
        NavigationView {
            List {
                Section {
                    Button {
                        pool.pinnedURL = nil
                    } label: {
                        HStack {
                            Text("自动换活节点").foregroundStyle(.primary)
                            Spacer()
                            if pool.pinnedURL == nil {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                    }
                } footer: {
                    Text("只用公共节点，不含任何官方节点。挂了自动换下一个。")
                }
                Section("公共节点") {
                    ForEach(pool.allNodes) { node in
                        HStack {
                            Button {
                                pool.pinnedURL = node.url
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(node.name).foregroundStyle(.primary)
                                    Text(node.url).font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if pool.lastGoodURL == node.url {
                                Text("上次可用").font(.caption).foregroundStyle(.green)
                            }
                            if pool.pinnedURL == node.url {
                                Image(systemName: "checkmark").foregroundStyle(.blue)
                            }
                        }
                        .swipeActions {
                            if node.isCustom {
                                Button("删除", role: .destructive) {
                                    pool.removeCustom(node)
                                }
                            }
                        }
                    }
                }
                Section("自加节点") {
                    TextField("名称（可空）", text: $newName)
                    TextField("地址，如 anisette.example.com", text: $newURL)
                        .textInputAutocapitalization(.never)
                    Button("添加") {
                        pool.addCustom(name: newName, rawURL: newURL)
                        newName = ""; newURL = ""
                    }
                    .disabled(newURL.isEmpty)
                }
            }
            .navigationTitle("Anisette 节点")
        }
    }
}

struct LCShortcutGuideView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
        List {
            Section {
                Text("1. 打开「快捷指令」→ 自动化 → 新建个人自动化")
                Text("2. 选「特定时间」，设每天固定时间")
                Text("3. 添加动作：打开缝合怪（触发自动续签检查）")
                Text("4. 关闭「运行前询问」")
            } header: {
                Text("后台定时续签")
            } footer: {
                Text("续签是否执行按「自动续签阈值」判断。")
            }
        }
        .navigationTitle("快捷指令自动续签指引")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

/// ⚡️页 DDI 区：拉取到本地开。合并时放启动器选择下方。
struct LCDDISection: View {
    @ObservedObject private var ddi = LCDDIManager.shared

    var body: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("JIT 开发者镜像 (DDI)")
                    Text("\(ddi.variant.displayName) · 拉取到本地")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text(ddi.state.label)
                    .font(.footnote)
                    .foregroundStyle(ddi.state == .mounted ? .green : .secondary)
            }
            if ddi.isDownloaded {
                Text("本地缓存 \(ByteCountFormatter.string(fromByteCount: ddi.cachedBytes, countStyle: .file))")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("删除本地 DDI", role: .destructive) { ddi.deleteCache() }
            } else {
                Button("拉取 DDI 到本地") {
                    Task { await ddi.download() }
                }
            }
        } header: {
            Text("开发者镜像")
        } footer: {
            Text("拉取后存本机。挂载需要设备配对；未配对时只拉取、不挂载。")
        }
        .onAppear { ddi.refreshState() }
    }
}
