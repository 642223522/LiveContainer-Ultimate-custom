//
//  LCPerformanceJITCenterView.swift
//  LiveContainerSwiftUI
//
//  「性能与 JIT 中心」Diagnostics, Pairing/DDI Manager, Per-Game JIT Script Editor,
//  and Safe Resource Optimization Controls for LiveContainer 3.8.14 Ultimate.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct LCReportSheetPayload: Identifiable {
    let id = UUID()
    let text: String
}

struct LCPerformanceJITCenterView: View {
    @EnvironmentObject private var sharedModel: SharedModel

    @State private var snapshot = LCUltimateDiagnosticSnapshot.capture(includeVPNProbe: false)
    @State private var isBusy = false
    @State private var busyStatus = ""
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showAlert = false

    @State private var showPairingImporter = false
    @State private var reportSheetPayload: LCReportSheetPayload? = nil

    @AppStorage("LCJITEnablerType", store: LCUtils.appGroupUserDefault) var jitEnabler: JITEnablerType = LCEditionInfo.defaultJITEnabler
    @AppStorage("LCStikJITForceScript", store: LCUtils.appGroupUserDefault) var globalForceScript = false
    @AppStorage("LCSwitchAppWithoutAsking") var silentSwitchApp = false
    @AppStorage(LCLoopbackPolicy.storageKey, store: LCUtils.appGroupUserDefault) var loopbackPolicy: LCLoopbackPolicy = .autoLoopbackFirst
    @AppStorage(LCLoopbackPolicy.sideStoreAutoCheckKey, store: LCUtils.appGroupUserDefault) var sideStoreAutoCheckLoopback = true
    @AppStorage(LCCellularJITSettings.autoAirplaneKey, store: LCUtils.appGroupUserDefault) var cellularAutoAirplaneJIT = false
    @AppStorage(LCCellularJITSettings.shortcutNameKey, store: LCUtils.appGroupUserDefault) var cellularShortcutName = LCCellularJITSettings.defaultShortcutName
    @AppStorage(LCDDISourceMode.storageKey, store: LCUtils.appGroupUserDefault) var ddiSourceMode: LCDDISourceMode = .bundled
    @State private var autoReleaseBeforeLaunch = LCPerformanceOptimizer.isAutoReleaseBeforeLaunchEnabled

    var body: some View {
        Form {
            // MARK: Edition Summary
            Section {
                row("构建版本".loc, snapshot.editionName)
                row("LiveContainer 基础版本".loc, snapshot.appVersion)
                row("系统版本".loc, "iOS \(snapshot.iosVersion)")
                row("Bundle ID", snapshot.bundleID.isEmpty ? "未知".loc : snapshot.bundleID)
            } header: {
                Text("环境概览".loc)
            }

            // MARK: Performance & Memory Diagnostics
            Section {
                row("设备物理内存".loc, LCUltimateDiagnosticSnapshot.formatBytes(snapshot.physicalMemoryBytes))
                row("当前进程占用".loc, LCUltimateDiagnosticSnapshot.formatBytes(snapshot.footprintBytes))
                row("当前进程峰值".loc, LCUltimateDiagnosticSnapshot.formatBytes(snapshot.peakFootprintBytes))
                row("当前剩余可用内存".loc, LCUltimateDiagnosticSnapshot.formatBytes(snapshot.availableMemoryBytes))
                row("实测 Jetsam 总额估算".loc, LCUltimateDiagnosticSnapshot.formatBytes(snapshot.estimatedJetsamLimitBytes))
                row("设备温控状态".loc, snapshot.thermalLabel)
                row("系统游戏模式配置".loc, gameModeSummary)
                row("ProMotion 高刷配置".loc, proMotionSummary)
            } header: {
                Text("性能与内存诊断".loc)
            } footer: {
                Text("内存数值来自 Darwin task_vm_info 与 os_proc_available_memory 实测，不虚报扩容上限。高刷新率仅允许支持高刷的游戏按需使用，不强制锁 120 FPS。".loc)
            }

            // MARK: 3-Layer Memory Entitlement Audit
            Section {
                entitlementRow(
                    title: "Increased Memory Limit",
                    key: "increased-memory-limit",
                    signed: snapshot.signedIncreasedMemory,
                    profile: snapshot.profileStatus == "present" ? snapshot.profileIncreasedMemory : nil
                )
                entitlementRow(
                    title: "Extended Virtual Addressing",
                    key: "extended-virtual-addressing",
                    signed: snapshot.signedExtendedVA,
                    profile: snapshot.profileStatus == "present" ? snapshot.profileExtendedVA : nil
                )
                entitlementRow(
                    title: "Increased Debugging Memory Limit",
                    key: "increased-debugging-memory-limit",
                    signed: snapshot.signedIncreasedDebugMemory,
                    profile: snapshot.profileStatus == "present" ? snapshot.profileIncreasedDebugMemory : nil
                )
                entitlementRow(
                    title: "Get-Task-Allow (JIT 必需)".loc,
                    key: "get-task-allow",
                    signed: snapshot.signedGetTaskAllow,
                    profile: snapshot.profileStatus == "present" ? snapshot.profileGetTaskAllow : nil
                )
            } header: {
                Text("三项内存权限与签名核对".loc)
            } footer: {
                Text("严格区分「当前二进制签名权限 (SecTask)」与「描述文件 embedded.mobileprovision 实际授权」。其中 Extended Virtual Addressing 与 Increased Debugging Memory Limit 受苹果开发者门户政策限制，免费个人账号通常无法由苹果签发（SideStore 已启用请求并在被拒时自动回退以保证可安装；若改用 $99/年付费开发者账号重签将自动保留全部已授权项，免费账号下可正常运行 Increased Memory Limit + Get-Task-Allow）。".loc)
            }

            // MARK: JIT Diagnostics
            Section {
                row("当前 JIT 引擎".loc, jitEnabler.displayName)
                row("StikJIT 版本".loc, snapshot.stikJITVersion)
                row("当前进程 CS_DEBUGGED".loc, snapshot.csDebugged ? "已激活".loc : "未激活（启动 JIT 游戏时按需激活）".loc)
                row("TXM / SPTM 状态".loc, snapshot.txmLabel)
                row("当前网络环境".loc, snapshot.vpnProbeCompleted ? snapshot.loopbackProbe.networkSummaryText : "正在检测...".loc)
                row("10.7.0.1 本地回环".loc, vpnSummary)
                row("回环与 VPN 策略".loc, loopbackPolicy.shortName)
                row("流量自动飞行模式".loc, cellularAutoAirplaneJIT ? "已开启（\(cellularShortcutName.isEmpty ? LCCellularJITSettings.defaultShortcutName : cellularShortcutName)）" : "未开启".loc)
                row("配对文件状态".loc, snapshot.pairingStatus.summaryText)
                row("DDI 来源模式".loc, snapshot.ddiSourceMode.shortName)
                row("DDI 状态".loc, ddiSummary)
                row("辅助进程 (LiveProcess)".loc, snapshot.helperAvailable ? "可用（无需额外 App ID）".loc : "缺失（请保留扩展重新安装）".loc)
                row("最近一次 JIT 结果".loc, lastResultSummary)
                if !snapshot.guestTweakLoaderInit.isEmpty {
                    row("客体 TweakLoader".loc, snapshot.guestTweakLoaderInit)
                }
                if !snapshot.guestLastStikDebugIntercept.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最近客体 JIT 拦截".loc)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(snapshot.guestLastStikDebugIntercept)
                            .font(.caption2)
                            .foregroundColor(.blue)
                            .textSelection(.enabled)
                    }
                }
                if !snapshot.lastJITError.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最近一次错误".loc)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(snapshot.lastJITError)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
            } header: {
                Text("JIT 诊断".loc)
            }

            // MARK: Quick Actions
            Section {
                if isBusy {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(busyStatus)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                }

                NavigationLink {
                    LCLazyNavigationDestination {
                        LCLoopbackProxyGuideView()
                    }
                } label: {
                    Label("本地回环检测与代理共存 / 流量指南".loc, systemImage: "network.badge.shield.half.filled")
                }

                Toggle("纯流量自动飞行模式开 JIT（快捷指令联动）".loc, isOn: $cellularAutoAirplaneJIT)

                NavigationLink {
                    LCLazyNavigationDestination {
                        LCCellularAirplaneShortcutView()
                    }
                } label: {
                    Label("配置流量自动飞行模式快捷指令".loc, systemImage: "airplane.circle.fill")
                }

                Picker("本地回环与 VPN 策略".loc, selection: $loopbackPolicy) {
                    ForEach(LCLoopbackPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }

                if UserDefaults.sideStoreExist() {
                    Toggle("打开 SideStore 前自动检测回环（不通则用 LocalDevVPN 兜底）".loc, isOn: $sideStoreAutoCheckLoopback)
                }

                if UserDefaults.stikDebugExist() {
                    Button("打开内置 StikDebug 3.3.0（多任务浮窗）".loc) {
                        LCUtils.openStikDebug(multitask: true)
                    }
                    Button("打开内置 StikDebug 3.3.0（单任务独占）".loc) {
                        LCUtils.openStikDebug(multitask: false)
                    }
                }

                if LCEditionInfo.hasBuiltInStikJIT {
                    Picker("DDI 来源模式".loc, selection: $ddiSourceMode) {
                        ForEach(LCDDISourceMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .onChange(of: ddiSourceMode) { newMode in
                        if newMode == .bundled {
                            seedBundledDDINow(forceOverwrite: false, silent: true)
                        } else {
                            refreshSnapshotAsync()
                        }
                    }

                    Button("测试内置 JIT / 检查并准备 DDI".loc) {
                        runHelperUtility(operation: "prepareDevice", label: "正在通过 LiveProcess 检测回环 / 配对 / DDI 与 TXM...".loc)
                    }
                    .disabled(isBusy)

                    Button("检查 DDI 挂载状态".loc) {
                        runHelperUtility(operation: "checkDDI", label: "正在查询设备 DDI 挂载状态...".loc)
                    }
                    .disabled(isBusy)

                    Button("使用 / 恢复内置离线 DDI（免下载）".loc) {
                        seedBundledDDINow(forceOverwrite: true, silent: false)
                    }
                    .disabled(isBusy || !snapshot.ddiBundledAvailable)

                    Button("单独在线下载最新 DDI（GitHub）".loc) {
                        runHelperUtility(operation: "downloadDDI", label: "正在从 GitHub 在线下载当前系统对应的最新 DDI（约 17 MB）...".loc)
                    }
                    .disabled(isBusy)

                    Button("重置 DDI 缓存".loc, role: .destructive) {
                        runHelperUtility(operation: "resetDDI", label: "正在清除本地 DDI 缓存文件...".loc)
                    }
                    .disabled(isBusy)
                }

                if snapshot.localDevVPNInstalled {
                    Button(snapshot.loopbackProbe.isLocalDevVPN ? "重连 LocalDevVPN（瞬时回调）".loc : "一键开启 LocalDevVPN（瞬时回调）".loc) {
                        _ = LCLocalDevVPNCoordinator.shared.requestConnectLocalDevVPN(resumeClassicMode: nil)
                    }
                    if snapshot.loopbackProbe.isLocalDevVPN {
                        Button("一键断开 LocalDevVPN".loc, role: .destructive) {
                            _ = LCLocalDevVPNCoordinator.shared.requestDisconnectLocalDevVPN()
                        }
                    }
                }

                Button("刷新并检查内存权限".loc) {
                    Task {
                        let fresh = await LCUltimateDiagnosticSnapshot.captureAsync(includeVPNProbe: true)
                        await MainActor.run {
                            self.snapshot = fresh
                            self.presentInfo(
                                title: "权限与内存核对完成".loc,
                                message: "物理内存：\(LCUltimateDiagnosticSnapshot.formatBytes(fresh.physicalMemoryBytes))\n"
                                    + "当前占用：\(LCUltimateDiagnosticSnapshot.formatBytes(fresh.footprintBytes))\n"
                                    + "剩余可用：\(LCUltimateDiagnosticSnapshot.formatBytes(fresh.availableMemoryBytes))\n"
                                    + "Increased Memory Limit：签名=\(fresh.signedIncreasedMemory ? "有".loc : "无".loc) / 描述文件=\(self.profileBoolText(fresh.profileIncreasedMemory))\n"
                                    + "Extended Virtual Addressing：签名=\(fresh.signedExtendedVA ? "有".loc : "无".loc) / 描述文件=\(self.profileBoolText(fresh.profileExtendedVA))\n"
                                    + "Increased Debugging Memory：签名=\(fresh.signedIncreasedDebugMemory ? "有".loc : "无".loc) / 描述文件=\(self.profileBoolText(fresh.profileIncreasedDebugMemory))"
                            )
                        }
                    }
                }

                // Pairing file actions
                NavigationLink {
                    LCLazyNavigationDestination {
                        LCOnDevicePairingView()
                    }
                } label: {
                    Label("iOS 27 本机无线自配对（免电脑）".loc, systemImage: "iphone.radiowaves.left.and.right")
                        .font(.headline)
                }

                Button("导入 / 更换配对文件 (.plist / .mobiledevicepairing)".loc) {
                    showPairingImporter = true
                }
                if snapshot.pairingStatus.sideStorePairingExists {
                    Button("一键复用内置 SideStore 配对文件".loc) {
                        do {
                            let kind = try LCPairingFileManager.copyFromBuiltInSideStore()
                            refreshSnapshotAsync()
                            presentInfo(title: "复用成功".loc, message: "已从内置 SideStore 复制配对文件（格式：\(kind.rawValue)）至 Documents/StikJIT/pairingFile.plist。")
                        } catch {
                            presentInfo(title: "操作失败".loc, message: error.localizedDescription)
                        }
                    }
                }
                if FileManager.default.fileExists(atPath: LCPairingFileManager.stikJITPairingURL.path) {
                    if #available(iOS 16.0, *) {
                        ShareLink(item: LCPairingFileManager.stikJITPairingURL) {
                            Label("导出 / 分享当前配对文件（可导入 LocalDevVPN）".loc, systemImage: "square.and.arrow.up")
                        }
                    }
                    Button("删除已导入的 StikJIT 配对文件".loc, role: .destructive) {
                        do {
                            try LCPairingFileManager.removeStikJITPairingFile()
                            refreshSnapshotAsync()
                            presentInfo(title: "已删除".loc, message: "已移除 Documents/StikJIT/pairingFile.plist 并重置就绪状态。".loc)
                        } catch {
                            presentInfo(title: "删除失败".loc, message: error.localizedDescription)
                        }
                    }
                }

                NavigationLink {
                    LCLazyNavigationDestination {
                        LCJITScriptsManagerView()
                    }
                } label: {
                    Text("管理各游戏 JIT 脚本".loc)
                }

                Button("清理可安全释放的启动器缓存".loc) {
                    let result = LCPerformanceOptimizer.releaseLauncherResources(clearTemporaryFiles: true)
                    refreshSnapshotAsync()
                    presentInfo(
                        title: "缓存已清理".loc,
                        message: "清理前内存占用：\(LCUltimateDiagnosticSnapshot.formatBytes(result.beforeBytes))\n清理后内存占用：\(LCUltimateDiagnosticSnapshot.formatBytes(result.afterBytes))\n（仅清理启动器图片/网络缓存与临时文件，不触碰游戏存档与模组。）"
                    )
                }

                Picker("切换 JIT 引擎".loc, selection: $jitEnabler) {
                    ForEach(JITEnablerType.availableCases) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                }

                if LCEditionInfo.hasBuiltInStikJIT {
                    Toggle("全局强制执行 JIT 脚本 (Force Script)".loc, isOn: $globalForceScript)
                }

                Button("导出脱敏诊断日志".loc) {
                    if snapshot.vpnProbeCompleted {
                        reportSheetPayload = LCReportSheetPayload(text: snapshot.sanitizedReportText())
                    } else {
                        Task {
                            let fresh = await LCUltimateDiagnosticSnapshot.captureAsync(includeVPNProbe: true)
                            await MainActor.run {
                                self.snapshot = fresh
                                self.reportSheetPayload = LCReportSheetPayload(text: fresh.sanitizedReportText())
                            }
                        }
                    }
                }
            } header: {
                Text("诊断与管理操作".loc)
            }

            // MARK: Safe Performance & Single-Task Switching
            Section {
                Toggle("游戏启动前自动释放启动器缓存".loc, isOn: $autoReleaseBeforeLaunch)
                    .onChange(of: autoReleaseBeforeLaunch) { newVal in
                        LCPerformanceOptimizer.isAutoReleaseBeforeLaunchEnabled = newVal
                    }

                Toggle("单任务快速切换游戏（不弹窗确认）".loc, isOn: $silentSwitchApp)
            } header: {
                Text("安全性能与单任务切换".loc)
            } footer: {
                Text("开启「单任务快速切换游戏」后，通过快捷方式从游戏 A 切往游戏 B 将直接结束旧游戏并启动新游戏。风险提示：若旧游戏尚未完成存档写入，直接切换可能导致未保存进度丢失，请按需开启。".loc)
            }
        }
        .navigationTitle("性能与 JIT 中心".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            Task {
                let fresh = await LCUltimateDiagnosticSnapshot.captureAsync(includeVPNProbe: true)
                await MainActor.run {
                    self.snapshot = fresh
                    if self.ddiSourceMode == .bundled && fresh.ddiBundledAvailable && fresh.ddiCachedFilesCount < fresh.ddiRequiredFilesCount && !self.isBusy {
                        self.seedBundledDDINow(forceOverwrite: false, silent: true)
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $showPairingImporter,
            allowedContentTypes: [.propertyList, .xml, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    let kind = try LCPairingFileManager.importPairingFile(from: url)
                    refreshSnapshotAsync()
                    let extraHint = kind == .lockdown
                        ? "\n\n注意：该文件为旧版 Lockdown 格式，StikJIT 2.0.1 需要 RemotePairing 格式，建议在上方使用「iOS 27 本机无线自配对」重新生成。"
                        : ""
                    presentInfo(title: "配对文件导入成功".loc, message: "识别格式：\(kind.rawValue)\n已保存至本地 Documents/StikJIT/pairingFile.plist（绝不上传或记录密钥）。\(extraHint)")
                } catch {
                    presentInfo(title: "配对文件无效".loc, message: error.localizedDescription)
                }
            case .failure(let error):
                presentInfo(title: "导入失败".loc, message: error.localizedDescription)
            }
        }
        .alert(alertTitle, isPresented: $showAlert) {
            Button("确定".loc, role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
        .sheet(item: $reportSheetPayload) { payload in
            LCSanitizedReportSheet(reportText: payload.text)
        }
    }

    private var gameModeSummary: String {
        let ok = snapshot.lsSupportsGameMode && snapshot.gcSupportsGameMode && snapshot.appCategoryType == "public.app-category.games"
        return ok
            ? "已配置 (LS+GC=true, games)"
            : "部分缺失 (LS=\(snapshot.lsSupportsGameMode), GC=\(snapshot.gcSupportsGameMode), cat=\(snapshot.appCategoryType))"
    }

    private var proMotionSummary: String {
        "\(snapshot.caDisableMinFrameDuration ? "已启用".loc : "未配置".loc) · 屏幕上限 \(snapshot.maxScreenFPS) Hz"
    }

    private func refreshSnapshotAsync(includeVPNProbe: Bool = true) {
        Task {
            let fresh = await LCUltimateDiagnosticSnapshot.captureAsync(includeVPNProbe: includeVPNProbe)
            await MainActor.run {
                self.snapshot = fresh
            }
        }
    }

    private var vpnSummary: String {
        if !snapshot.vpnProbeCompleted {
            return "正在检测 10.7.0.1 本地回环...".loc
        }
        let probe = snapshot.loopbackProbe
        if probe.isReachable {
            return probe.summaryText
        }
        if snapshot.localDevVPNInstalled {
            return "\(probe.summaryText)（LocalDevVPN 已安装可兜底）"
        }
        return "\(probe.summaryText)（未安装 LocalDevVPN）"
    }

    private func triggerOneTapSideStoreRefresh() {
        isBusy = true
        busyStatus = "正在实测 10.7.0.1 本地回环（UDP + TCP lockdownd）..."
        LCUtils.openSideStoreWithLoopbackCheck(autoRefreshAll: true) { msg in
            self.isBusy = false
            self.busyStatus = ""
            self.refreshSnapshotAsync()
            if msg.contains("未安装 LocalDevVPN") || msg.contains("仅代理本地回环") {
                self.presentInfo(title: "本地回环与 SideStore".loc, message: msg)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if self.isBusy {
                self.isBusy = false
                self.busyStatus = ""
            }
        }
    }

    private var ddiSummary: String {
        let mountPart: String
        if let mounted = snapshot.lastJITDDIMounted {
            mountPart = mounted ? "已挂载".loc : "未挂载".loc
        } else {
            mountPart = "未检测"
        }
        let suiteTag = snapshot.ddiUsesCryptex ? "Cryptex" : "Personalized"
        let bundledTag = snapshot.ddiBundledAvailable ? "内置可用".loc : "无内置包".loc
        return "\(mountPart) · 缓存 \(snapshot.ddiCachedFilesCount)/\(snapshot.ddiRequiredFilesCount)（\(suiteTag) · \(bundledTag)）"
    }

    private var lastResultSummary: String {
        guard let ok = snapshot.lastJITSuccess else {
            return "尚无记录".loc
        }
        return ok ? "成功 (\(snapshot.lastJITStage))" : "失败 (\(snapshot.lastJITStage))"
    }

    private func profileBoolText(_ val: Bool) -> String {
        snapshot.profileStatus == "present" ? (val ? "已授权".loc : "未授权".loc) : "未知".loc
    }

    @ViewBuilder
    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder
    private func entitlementRow(title: String, key: String, signed: Bool, profile: Bool?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline)
            Text("com.apple.developer.kernel.\(key)".replacingOccurrences(of: "com.apple.developer.kernel.get-task-allow", with: "get-task-allow"))
                .font(.caption2)
                .foregroundColor(.secondary)
            HStack(spacing: 12) {
                Label("签名：\(signed ? "已包含".loc : "无".loc)", systemImage: signed ? "checkmark.circle.fill" : "minus.circle")
                    .font(.caption)
                    .foregroundColor(signed ? .green : .secondary)
                if let profile {
                    Label("描述文件：\(profile ? "已授权".loc : "未授权".loc)", systemImage: profile ? "checkmark.shield.fill" : "xmark.shield")
                        .font(.caption)
                        .foregroundColor(profile ? .green : .orange)
                } else {
                    Label("描述文件：未知".loc, systemImage: "questionmark.circle")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func presentInfo(title: String, message: String) {
        alertTitle = title
        alertMessage = message
        showAlert = true
    }

    private func runHelperUtility(operation: String, label: String) {
        isBusy = true
        busyStatus = label
        let docPath = LCPath.docPath.path
        DispatchQueue.global(qos: .userInitiated).async {
            let result = (NSExtension.runStikJITUtilityOperation(operation, docPath: docPath, timeout: 5.0) as? [String: Any]) ?? [:]
            Task {
                let fresh = await LCUltimateDiagnosticSnapshot.captureAsync(includeVPNProbe: true)
                await MainActor.run {
                    self.isBusy = false
                    self.busyStatus = ""
                    self.snapshot = fresh

                    let ok = (result["success"] as? Bool) ?? false
                    let readiness = (result["readiness"] as? String) ?? ""
                    let reason = (result["reason"] as? String) ?? (result["error"] as? String) ?? ""
                    let txm = (result["txmState"] as? String) ?? "unknown"
                    let mounted = (result["ddiMounted"] as? Bool) ?? false

                    if operation == "prepareDevice" {
                        if readiness == "ready" || ok {
                            self.presentInfo(
                                title: "内置 StikJIT 环境就绪".loc,
                                message: "10.7.0.1 本地回环连通正常（\(fresh.loopbackProbe.summaryText)），DDI 已挂载。\nTXM/SPTM 状态：\(txm)\nStikJIT 版本：\(LCEditionInfo.stikJITVersion)"
                            )
                        } else if readiness == "unreachable" {
                            self.presentInfo(
                                title: "设备暂不可达 (Unreachable)".loc,
                                message: "未能连接到 10.7.0.1 RSD 隧道：\n\(reason)\n\n请确认代理本地回环（10.7.0.1）或 LocalDevVPN 已开启，且系统已开启开发者模式。"
                            )
                        } else {
                            self.presentInfo(
                                title: "准备未完成".loc,
                                message: reason.isEmpty ? "未知错误".loc : reason
                            )
                        }
                    } else if operation == "checkDDI" {
                        if ok {
                            self.presentInfo(
                                title: "DDI 状态检测结果".loc,
                                message: "DDI 挂载状态：\(mounted ? "已挂载".loc : "未挂载".loc)\nTXM/SPTM：\(txm)"
                            )
                        } else {
                            self.presentInfo(title: "DDI 检测失败".loc, message: reason.isEmpty ? "无法连接设备或配对文件不可用".loc : reason)
                        }
                    } else if operation == "downloadDDI" {
                        if ok {
                            self.ddiSourceMode = .online
                            self.presentInfo(
                                title: "在线 DDI 下载完成".loc,
                                message: "已从 GitHub 下载并写入当前系统对应的最新 DDI（本地缓存 \(fresh.ddiCachedFilesCount)/\(fresh.ddiRequiredFilesCount) 个文件），来源模式已切换为「在线下载」。\n\n如需切回离线包，随时可点击「使用 / 恢复内置离线 DDI」。"
                            )
                        } else {
                            self.presentInfo(
                                title: "在线 DDI 下载失败".loc,
                                message: "\(reason.isEmpty ? "无法连接 GitHub 下载 DDI".loc : reason)\n\n可直接点击「使用 / 恢复内置离线 DDI（免下载）」继续使用内置 DDI。"
                            )
                        }
                    } else if operation == "resetDDI" {
                        if ok {
                            let nextHint = self.ddiSourceMode == .bundled
                                ? "当前为「内置离线 DDI」模式，下次准备或启动 JIT 时将自动秒速恢复内置离线 DDI（无需下载）。"
                                : "当前为「在线下载」模式，下次准备或点击「单独在线下载最新 DDI」时将从 GitHub 重新下载。".loc
                            self.presentInfo(title: "DDI 缓存已重置".loc, message: "已清除本地缓存文件。\n\(nextHint)")
                        } else {
                            self.presentInfo(title: "重置失败".loc, message: reason)
                        }
                    }
                }
            }
        }
    }

    private func seedBundledDDINow(forceOverwrite: Bool, silent: Bool) {
        isBusy = true
        busyStatus = "正在释放内置离线 DDI 到本地缓存..."
        let docPath = LCPath.docPath.path
        DispatchQueue.global(qos: .userInitiated).async {
            let res = (NSExtension.seedBundledDDIIfNeeded(withDocPath: docPath, forceOverwrite: forceOverwrite) as? [String: Any]) ?? [:]
            let ok = (res["success"] as? Bool) ?? false
            Task {
                let fresh = await LCUltimateDiagnosticSnapshot.captureAsync(includeVPNProbe: true)
                await MainActor.run {
                    self.isBusy = false
                    self.busyStatus = ""
                    if ok && forceOverwrite {
                        self.ddiSourceMode = .bundled
                    }
                    self.snapshot = fresh
                    if !silent {
                        if ok {
                            let suite = (res["suite"] as? String) ?? LCPairingFileManager.expectedDDISuiteName
                            let count = (res["fileCount"] as? Int) ?? fresh.ddiCachedFilesCount
                            self.presentInfo(
                                title: "内置离线 DDI 已就绪".loc,
                                message: "已将安装包自带的 \(suite)（\(count) 个文件）写入本地缓存并同步给内置 StikJIT / StikDebug，无需从 GitHub 下载。\n\n注：重启设备后首次挂载 DDI 时，iOS 仍会向苹果官方 TSS 服务器请求几 KB 的一次性签名票据。"
                            )
                        } else {
                            let err = (res["error"] as? String) ?? "未知错误"
                            self.presentInfo(title: "恢复内置 DDI 失败".loc, message: err)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Per-Game JIT Script Manager & In-App Editor

struct LCJITScriptsManagerView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @State private var editingApp: LCAppModel?

    var body: some View {
        List {
            Section {
                Text("可为每款游戏单独选择 universal.js（推荐，兼容 iOS 26/27 TXM）、legacy.js，或导入/在线编辑自定义脚本。不强制所有游戏共用同一脚本。".loc)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("已安装应用与游戏".loc) {
                ForEach(sharedModel.apps, id: \.self) { app in
                    Button {
                        editingApp = app
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.appInfo.displayName())
                                    .foregroundColor(.primary)
                                Text(scriptSummary(for: app))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            if app.uiIsJITNeeded {
                                Text("JIT")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.18))
                                    .cornerRadius(4)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("各游戏 JIT 脚本管理".loc)
        .sheet(item: $editingApp) { app in
            LCAppJITScriptEditorSheet(model: app)
        }
    }

    private func scriptSummary(for app: LCAppModel) -> String {
        guard let raw = app.jitLaunchScriptJs, !raw.isEmpty else {
            return "无脚本 (推荐·仅激活 JIT，或按 StikDebug 自动匹配)".loc
        }
        if raw == "auto" {
            return "自动匹配 (按 StikDebug 规则)".loc
        }
        if raw == "/Frameworks/StikJIT.framework/universal.js" {
            return "内置：universal.js".loc
        }
        if raw == "/Frameworks/StikJIT.framework/legacy.js" {
            return "内置：legacy.js".loc
        }
        if raw == "/Geode.js" {
            return "内置：Geode.js".loc
        }
        if raw == "/maciOS.js" {
            return "内置：maciOS.js".loc
        }
        return "自定义脚本（Base64，\(raw.count) 字符）"
    }
}

struct LCAppJITScriptEditorSheet: View {
    @ObservedObject var model: LCAppModel
    @Environment(\.dismiss) private var dismiss

    @State private var mode: ScriptMode = .none
    @State private var customSource: String = ""
    @State private var showFileImporter = false
    @State private var errorMsg = ""
    @State private var showError = false

    enum ScriptMode: String, CaseIterable, Identifiable {
        case none = "无脚本 (推荐·普通游戏仅激活 JIT)"
        case auto = "自动匹配 (StikDebug 自动脚本表)"
        case universal = "universal.js (MeloNX/LiveExec32 等)"
        case geode = "Geode.js (几何冲刺 Geode)"
        case legacy = "legacy.js (DolphiniOS/UTM/Flycast)"
        case macios = "maciOS.js (maciOS)"
        case custom = "自定义脚本 (.js)"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationView {
            Form {
                Section("基本开关".loc) {
                    Toggle("启动时启用 JIT (isJITNeeded)".loc, isOn: $model.uiIsJITNeeded)
                    Picker("脚本模式".loc, selection: $mode) {
                        ForEach(ScriptMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                }

                if mode == .custom {
                    Section {
                        Button("从文件导入 .js 脚本".loc) {
                            showFileImporter = true
                        }
                        TextEditor(text: $customSource)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 220)
                    } header: {
                        Text("自定义脚本内容（保存时自动 Base64 编码）".loc)
                    }
                }

                Section {
                    Button("恢复默认（无脚本·仅激活 JIT）".loc, role: .destructive) {
                        mode = .none
                        customSource = ""
                        model.jitLaunchScriptJs = nil
                    }
                }
            }
            .navigationTitle(model.appInfo.displayName())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消".loc) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存".loc) { saveAndClose() }
                }
            }
            .onAppear { loadCurrent() }
            .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.javaScript, .plainText], allowsMultipleSelection: false) { res in
                switch res {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    do {
                        customSource = try String(contentsOf: url, encoding: .utf8)
                    } catch {
                        errorMsg = "读取脚本失败：\(error.localizedDescription)"
                        showError = true
                    }
                case .failure(let err):
                    errorMsg = err.localizedDescription
                    showError = true
                }
            }
            .alert("脚本错误".loc, isPresented: $showError) {
                Button("确定".loc, role: .cancel) {}
            } message: {
                Text(errorMsg)
            }
        }
    }

    private func loadCurrent() {
        let raw = model.jitLaunchScriptJs ?? ""
        if raw.isEmpty {
            mode = .none
        } else if raw == "auto" {
            mode = .auto
        } else if raw == "/Frameworks/StikJIT.framework/universal.js" {
            mode = .universal
        } else if raw == "/Frameworks/StikJIT.framework/legacy.js" {
            mode = .legacy
        } else if raw == "/Geode.js" {
            mode = .geode
        } else if raw == "/maciOS.js" {
            mode = .macios
        } else {
            mode = .custom
            if let data = Data(base64Encoded: raw), let decoded = String(data: data, encoding: .utf8) {
                customSource = decoded
            } else {
                customSource = raw
            }
        }
    }

    private func saveAndClose() {
        switch mode {
        case .none:
            model.jitLaunchScriptJs = nil
        case .auto:
            model.jitLaunchScriptJs = "auto"
        case .universal:
            model.jitLaunchScriptJs = "/Frameworks/StikJIT.framework/universal.js"
        case .geode:
            model.jitLaunchScriptJs = "/Geode.js"
        case .legacy:
            model.jitLaunchScriptJs = "/Frameworks/StikJIT.framework/legacy.js"
        case .macios:
            model.jitLaunchScriptJs = "/maciOS.js"
        case .custom:
            let trimmed = customSource.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                errorMsg = "自定义脚本内容不能为空，请导入或输入脚本，或切换为无脚本。"
                showError = true
                return
            }
            model.jitLaunchScriptJs = Data(trimmed.utf8).base64EncodedString()
        }
        dismiss()
    }
}

// MARK: - iOS 27 On-Device Wireless Self-Pairing View

struct LCOnDevicePairingView: View {
    @ObservedObject private var controller = LCOnDevicePairingController.shared
    @State private var currentStatus: LCPairingFileStatus? = nil

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("当前配对状态".loc)
                    Spacer()
                    if let currentStatus {
                        Text(currentStatus.summaryText)
                            .font(.caption)
                            .foregroundColor(currentStatus.isReadyForBuiltInStikJIT ? .green : .orange)
                            .multilineTextAlignment(.trailing)
                    } else {
                        Text("检测中...".loc)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                HStack {
                    Text("系统版本".loc)
                    Spacer()
                    Text("iOS \(UIDevice.current.systemVersion)")
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("当前状态".loc)
            } footer: {
                Text("基于 iOS 27 原生无线开发者配对协议（_remotepairing-pairable-host._tcp），无需连接电脑，直接在本机生成 RemotePairing 配对文件供内置 StikJIT 2.0.1 与内置 SideStore 使用。".loc)
            }

            Section {
                phaseCard
            } header: {
                Text("配对进度与操作".loc)
            }

            Section {
                Toggle("配对完成后自动同步到内置 SideStore".loc, isOn: $controller.syncToBuiltInSideStore)
                    .disabled(controller.isRunning)
                Toggle("后台静音保活（推荐开启，切往设置不断连）".loc, isOn: $controller.keepAliveAudio)
                    .disabled(controller.isRunning)
                Toggle("后台定位保活（可选备用）".loc, isOn: $controller.keepAliveLocation)
                    .disabled(controller.isRunning)
            } header: {
                Text("保活与同步选项".loc)
            } footer: {
                Text("iOS 27 会同时启动灵动岛 / 后台继续任务，并在连接后通过系统通知推送 6 位验证码；开启后台静音保活可进一步防止切去系统设置时被挂起。".loc)
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("1. 确保 iPhone 已连接 Wi-Fi，且系统「设置 -> 隐私与安全性 -> 开发者模式」已开启。".loc)
                    Text("2. 点击上方「开始本机无线自配对」，允许「本地网络」与「通知」权限。".loc)
                    Text("3. 切到系统「设置 -> 隐私与安全性 -> 开发者模式」，拉到底部点击「与 LiveContainer 配对 / Pair with LiveContainer」。".loc)
                    Text("4. 顶部通知或灵动岛会立即弹出 6 位配对码，在系统设置中输入该配对码。".loc)
                    Text("5. 收到「本机自配对完成」通知后返回本页，文件已自动写入内置 StikJIT；如需导入 LocalDevVPN，点击「导出 / 分享配对文件」即可。".loc)
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.vertical, 4)
            } header: {
                Text("iOS 27 手机端自配对步骤".loc)
            }
        }
        .navigationTitle("iOS 27 本机自配对".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshPairingStatusAsync()
        }
        .onChange(of: controller.phase) { _ in
            refreshPairingStatusAsync()
        }
    }

    private func refreshPairingStatusAsync() {
        DispatchQueue.global(qos: .userInitiated).async {
            let status = LCPairingFileManager.inspectStatus()
            DispatchQueue.main.async {
                self.currentStatus = status
            }
        }
    }

    @ViewBuilder
    private var phaseCard: some View {
        switch controller.phase {
        case .idle:
            Button {
                controller.start()
            } label: {
                HStack {
                    Spacer()
                    Label("开始本机无线自配对".loc, systemImage: "play.circle.fill")
                        .font(.headline)
                    Spacer()
                }
                .padding(.vertical, 6)
            }

        case .requestingPermission:
            HStack(spacing: 12) {
                ProgressView()
                Text("正在请求本地网络与通知权限，请在系统弹窗中点击允许...".loc)
                    .font(.subheadline)
            }
            Button("取消配对".loc, role: .destructive) {
                controller.cancel()
            }

        case .waitingForDevice(let port):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在本机广播无线配对服务...".loc)
                        .font(.headline)
                }
                Text(port > 0
                    ? "监听端口：\(port)（已发布 _remotepairing-pairable-host._tcp）\n请现在前往系统「设置 -> 隐私与安全性 -> 开发者模式」点击「与 LiveContainer 配对」。"
                    : "正在初始化本机监听端口，请稍候...".loc)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)

            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Label("前往系统设置".loc, systemImage: "gear")
            }

            Button("取消配对".loc, role: .destructive) {
                controller.cancel()
            }

        case .showPin(let pin):
            VStack(alignment: .center, spacing: 8) {
                Text("请在系统设置输入此 6 位配对码".loc)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Text(pin)
                    .font(.system(size: 38, weight: .bold, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity)
                Text("验证码已同步发送至顶部系统通知与灵动岛，可直接切回系统设置输入。".loc)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.vertical, 8)

            Button("取消配对".loc, role: .destructive) {
                controller.cancel()
            }

        case .success(let info):
            VStack(alignment: .leading, spacing: 6) {
                Label("本机无线自配对成功！".loc, systemImage: "checkmark.seal.fill")
                    .font(.headline)
                    .foregroundColor(.green)
                Text("设备：\(info.deviceName) (\(info.deviceModel))")
                    .font(.subheadline)
                Text(info.syncedSideStore
                    ? "已自动保存为 RemotePairing 文件至内置 StikJIT，并同步至内置 SideStore。"
                    : "已自动保存为 RemotePairing 文件至内置 StikJIT。".loc)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)

            if #available(iOS 16.0, *) {
                ShareLink(item: LCPairingFileManager.stikJITPairingURL) {
                    Label("导出 / 分享配对文件（可导入 LocalDevVPN）".loc, systemImage: "square.and.arrow.up")
                }
            }

            Button("重新发起自配对".loc) {
                controller.reset()
                controller.start()
            }

        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Label("自配对未完成".loc, systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundColor(.red)
                Text(message)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)

            Button("重新尝试本机自配对".loc) {
                controller.reset()
                controller.start()
            }
        }
    }
}

// MARK: - Sanitized Diagnostic Report Export Sheet

struct LCSanitizedReportSheet: View {
    let reportText: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationView {
            ScrollView {
                Text(reportText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .navigationTitle("脱敏诊断日志".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭".loc) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copied ? "已复制".loc : "复制".loc) {
                        UIPasteboard.general.string = reportText
                        copied = true
                    }
                }
            }
        }
    }
}

// MARK: - Local Loopback Probe, Proxy Coexistence & Cellular Data Guide

struct LCLoopbackProxyGuideView: View {
    @AppStorage(LCLoopbackPolicy.storageKey, store: LCUtils.appGroupUserDefault)
    private var loopbackPolicy: LCLoopbackPolicy = .autoLoopbackFirst

    @AppStorage(LCLoopbackPolicy.sideStoreAutoCheckKey, store: LCUtils.appGroupUserDefault)
    private var sideStoreAutoCheckLoopback = true

    @AppStorage(LCCellularJITSettings.autoAirplaneKey, store: LCUtils.appGroupUserDefault)
    private var cellularAutoAirplaneJIT = false

    @State private var probe: LCLoopbackProbeResult?
    @State private var isProbing = false
    @State private var copiedTag: String?
    @State private var alertMessage = ""
    @State private var showAlert = false

    private let shadowrocketRawURL = "https://cdn.jsdelivr.net/gh/123huaiyy/LiveContainer-Ultimate@main/loopback-overrides/shadowrocket-loopback.sgmodule"
    private let surgeRawURL = "https://cdn.jsdelivr.net/gh/123huaiyy/LiveContainer-Ultimate@main/loopback-overrides/surge-loopback.sgmodule"
    private let loonRawURL = "https://cdn.jsdelivr.net/gh/123huaiyy/LiveContainer-Ultimate@main/loopback-overrides/loon-loopback.lpx"
    private let clashRawURL = "https://cdn.jsdelivr.net/gh/123huaiyy/LiveContainer-Ultimate@main/loopback-overrides/clashmi-mihomo-loopback.yaml"
    private let stashRawURL = "https://cdn.jsdelivr.net/gh/123huaiyy/LiveContainer-Ultimate@main/loopback-overrides/stash-loopback.stoverride"

    private let shadowrocketSnippet = """
    #!name=LiveContainer / SideStore 本地回环 (10.7.0.1)
    #!desc=启用 10.7.0.1/32 TUN 包含路由与本地反射（需 Shadowrocket 2.2.91+；导入后在「配置 -> 模块」开启并重连代理，或直接在「设置 -> 其它」打开「包含路由 10.7.0.1/32」）。
    #!system=ios

    [General]
    ipv6-vif = disabled
    tun-included-routes = %INSERT% 10.7.0.1/32

    [IP Rewrite]
    10.7.0.1 = reflect
    """

    private let surgeSnippet = """
    #!name=LiveContainer / SideStore 本地回环 (10.7.0.1)
    #!desc=仅启用 10.7.0.1 本地回环反射（需 Surge iOS 5.23.0+ 并开启 VIF/增强模式），绝不影响原有节点与翻墙分流规则。
    #!requirement=CORE_VERSION>=6010000 && SYSTEM=='iOS'

    [General]
    ipv6-vif = disabled
    tun-included-routes = %INSERT% 10.7.0.1/32

    [IP Rewrite]
    10.7.0.1 = reflect
    """

    private let loonSnippet = """
    #!name=LiveContainer / SideStore 本地回环 (10.7.0.1)
    #!desc=仅启用 10.7.0.1 本地回环反射（需 Loon 3.5.3 Build 1007+），绝不影响原有节点与翻墙分流规则。
    #!loon_version=3.5.3(1007)
    #!system=iOS

    [General]
    ipv6-vif = off
    include-tun = 10.7.0.1/32

    [IP Rewrite]
    10.7.0.1 = reflect
    """

    private let clashSnippet = """
    # ClashMi / Mihomo 最小增量覆写（不覆盖原节点与分流）
    # 导入后需在「我的配置 -> 当前订阅 -> 编辑配置」中勾选启用，并重连 VPN
    tun:
      loopback-address:
        - 10.7.0.1
    """

    private let stashSnippet = """
    name: 'LiveContainer / SideStore 本地回环 (10.7.0.1)'
    desc: '追加 TUN 10.7.0.1 本地回环、关闭隧道 IPv6 并直连 10.7.0.1/32（导入启用后需断开重连 Stash）。'

    ipv6: false
    tun:
      enable: true
      loopback-address:
        - 10.7.0.1
    rules:
      - IP-CIDR,10.7.0.1/32,DIRECT,no-resolve
    """

    private func isAppInstalled(scheme: String) -> Bool {
        guard let url = URL(string: "\(scheme)://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    private func openOverrideScheme(schemePrefix: String, rawURL: String, fallbackAppName: String, postStepsHint: String) {
        let encoded = LCURLQueryEncoder.encodeValue(rawURL)
        guard let targetURL = URL(string: "\(schemePrefix)\(encoded)") else { return }
        if UIApplication.shared.canOpenURL(targetURL) {
            UIApplication.shared.open(targetURL)
        } else {
            UIPasteboard.general.string = rawURL
            alertMessage = "未检测到已安装 \(fallbackAppName)，已自动复制覆写链接到剪贴板。\n\n\(postStepsHint)"
            showAlert = true
        }
    }

    private func openRawScheme(_ urlString: String) {
        guard let url = URL(string: urlString), UIApplication.shared.canOpenURL(url) else { return }
        UIApplication.shared.open(url)
    }

    private func localOverrideFileURL(filename: String, content: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try? content.data(using: .utf8)?.write(to: url, options: .atomic)
        return url
    }

    var body: some View {
        Form {
            // MARK: Live 5-Item Probe
            Section {
                if isProbing {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在实测 10.7.0.1 本地回环（UDP + TCP 闭环 / lockdownd）...".loc)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                } else if let probe {
                    probeRow(
                        title: "当前网络环境".loc,
                        value: probe.networkSummaryText,
                        ok: !probe.isCellularOnly
                    )
                    probeRow(
                        title: "活动隧道网卡 / 路由 IP".loc,
                        value: probe.interfaceName.isEmpty && probe.localIP.isEmpty
                            ? "未检测到 utun"
                            : "\(probe.interfaceName.isEmpty ? "utun" : probe.interfaceName) / \(probe.localIP.isEmpty ? "未知".loc : probe.localIP)",
                        ok: probe.anyUtunActive || probe.isReachable
                    )
                    probeRow(
                        title: "UDP 10.7.0.1 源目交换回环".loc,
                        value: probe.udpOK ? "实测通过".loc : "未响应".loc,
                        ok: probe.udpOK
                    )
                    probeRow(
                        title: "TCP 10.7.0.1 本地回环".loc,
                        value: probe.tcpLockdownOK
                            ? "实测闭环 + lockdownd 握手成功"
                            : (probe.tcpSelfEchoOK ? "实测 TCP 闭环通过 (零误报)".loc : "未响应".loc),
                        ok: probe.tcpOK
                    )
                    probeRow(
                        title: "综合判定".loc,
                        value: probe.summaryText,
                        ok: probe.isReachable
                    )
                }

                Button {
                    runProbe()
                } label: {
                    Label("立即重新检测本地回环".loc, systemImage: "waveform.path.ecg")
                }
                .disabled(isProbing)

                if UserDefaults.sideStoreExist() {
                    Button {
                        LCUtils.openSideStoreWithLoopbackCheck(autoRefreshAll: true) { msg in
                            if msg.contains("未安装 LocalDevVPN") || msg.contains("仅代理本地回环") {
                                alertMessage = msg
                                showAlert = true
                            }
                        }
                    } label: {
                        Label("一键检测回环并刷新内置 SideStore".loc, systemImage: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.headline)
                    }
                    .disabled(isProbing)
                }

                if LCLocalDevVPNCoordinator.shared.isLocalDevVPNInstalled {
                    Button {
                        _ = LCLocalDevVPNCoordinator.shared.requestConnectLocalDevVPN(resumeClassicMode: nil)
                    } label: {
                        Label("一键开启 / 重连 LocalDevVPN（兜底）".loc, systemImage: "shield.lefthalf.filled")
                    }
                    if probe?.isLocalDevVPN == true {
                        Button(role: .destructive) {
                            _ = LCLocalDevVPNCoordinator.shared.requestDisconnectLocalDevVPN()
                        } label: {
                            Label("一键断开 LocalDevVPN".loc, systemImage: "shield.slash")
                        }
                    }
                }
            } header: {
                Text("实时本地回环检测（10.7.0.1）".loc)
            } footer: {
                Text("同时实测 UDP 回环、TCP 10.7.0.1 随机凭证自环闭环（支持 Stash 自带回环/Surge/Loon/小火箭/ClashMi/Karing，零误报）与 TCP 62078 lockdownd 握手。只要本页出现绿勾，续签和开 JIT 均会自动免切 LocalDevVPN。".loc)
            }

            // MARK: Policy Selection
            Section {
                Picker("工作策略".loc, selection: $loopbackPolicy) {
                    ForEach(LCLoopbackPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                if UserDefaults.sideStoreExist() {
                    Toggle("进入 SideStore 前自动检测回环".loc, isOn: $sideStoreAutoCheckLoopback)
                }
                Toggle("纯流量自动飞行模式开 JIT（快捷指令联动）".loc, isOn: $cellularAutoAirplaneJIT)
                NavigationLink {
                    LCLazyNavigationDestination {
                        LCCellularAirplaneShortcutView()
                    }
                } label: {
                    Label("配置流量自动飞行模式快捷指令".loc, systemImage: "airplane.circle.fill")
                }
            } header: {
                Text("回环、LocalDevVPN 与流量策略".loc)
            } footer: {
                Text("推荐保持「自动：本地回环优先，LocalDevVPN 兜底」。开启「纯流量自动飞行模式开 JIT」后，检测到无 Wi-Fi 且为蜂窝流量时将自动触发系统快捷指令切飞行模式开回环，免去每次手动下拉控制中心。".loc)
            }

            // MARK: One-Tap Non-Destructive Proxy Loopback Overrides
            Section {
                VStack(alignment: .leading, spacing: 5) {
                    Text("生效必看 4 步（此前“写了没效果”几乎都卡在这几步）：".loc)
                        .font(.caption.bold())
                    Text("① 一键导入已切换为 jsDelivr CDN 加速链接（国内直连也可下载）；若仍因网络波动下载失败，点右侧分享图标（↗）可直接离线发送文件给对应代理 App 导入。".loc)
                    Text("② 导入后务必在代理软件里「勾选启用」该模块/覆写（ClashMi 还需在当前订阅的「编辑配置」里勾选绑定）。".loc)
                    Text("③ 必须彻底断开并重新连接一次代理（Stash 若已开启自带回环，无需装覆写，直接点上方检测即可识别）。".loc)
                    Text("④ 回到本页点「立即重新检测」，看到 UDP 或 TCP 本地回环变绿勾才算成功。".loc)
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.vertical, 2)

                // 1. Shadowrocket (2.2.91+) - Both Native Switch & One-Tap Module
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Shadowrocket（小火箭 2.2.91+）".loc)
                            .font(.subheadline.bold())
                        if isAppInstalled(scheme: "shadowrocket") {
                            Text("已安装".loc)
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.18))
                                .foregroundColor(.green)
                                .cornerRadius(4)
                        }
                        Spacer()
                    }
                    Text("最稳做法（免模块）：打开小火箭「设置 -> 其它 -> 包含路由 10.7.0.1/32」并重连代理即可原生反射 10.7.0.1；也可点下方一键写入 .sgmodule 模块并在「配置 -> 模块」开启。".loc)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    HStack(spacing: 8) {
                        Button {
                            openOverrideScheme(
                                schemePrefix: "shadowrocket://install?module=",
                                rawURL: shadowrocketRawURL,
                                fallbackAppName: "Shadowrocket（小火箭）",
                                postStepsHint: "在小火箭「配置 -> 模块 -> 右上角 +」粘贴链接导入并启用，或在「设置 -> 其它」直接开启「包含路由 10.7.0.1/32」，然后重连代理。"
                            )
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "bolt.fill")
                                    .font(.caption2.bold())
                                Text("一键写入小火箭模块".loc)
                                    .font(.caption.bold())
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)

                        Button {
                            UIPasteboard.general.string = shadowrocketRawURL
                            copiedTag = "url_sr"
                        } label: {
                            Text(copiedTag == "url_sr" ? "已复制".loc : "复制链接".loc)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)

                        if #available(iOS 16.0, *) {
                            ShareLink(item: localOverrideFileURL(filename: "shadowrocket-loopback.sgmodule", content: shadowrocketSnippet)) {
                                Image(systemName: "square.and.arrow.up")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    HStack(spacing: 8) {
                        Button(copiedTag == "sr_cidr" ? "已复制 10.7.0.1/32".loc : "复制 10.7.0.1/32".loc) {
                            UIPasteboard.general.string = "10.7.0.1/32"
                            copiedTag = "sr_cidr"
                        }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        if isAppInstalled(scheme: "shadowrocket") {
                            Button("启动小火箭 VPN".loc) {
                                openRawScheme("shadowrocket://connect")
                            }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 4)

                // 2. Surge iOS 5.23.0+
                oneTapOverrideCard(
                    tag: "surge",
                    appName: "Surge（iOS 5.23.0+ · 需开 VIF/增强模式）",
                    installed: isAppInstalled(scheme: "surge"),
                    note: "5.22 及更早版本不支持 reflect，已加入 CORE_VERSION 校验；安装后在模块页启用并重连。",
                    actionTitle: "一键安装 Surge 模块",
                    rawURL: surgeRawURL,
                    exportFilename: "surge-loopback.sgmodule",
                    exportContent: surgeSnippet,
                    quickConnectTitle: isAppInstalled(scheme: "surge") ? "启动 Surge".loc : nil,
                    quickConnectScheme: "surge:///start"
                ) {
                    openOverrideScheme(
                        schemePrefix: "surge:///install-module?url=",
                        rawURL: surgeRawURL,
                        fallbackAppName: "Surge",
                        postStepsHint: "请在 Surge 5.23.0+ 的模块页粘贴链接安装并开启，然后重连 Surge。"
                    )
                }

                // 3. Loon 3.5.3 (Build 1007+)
                oneTapOverrideCard(
                    tag: "loon",
                    appName: "Loon（3.5.3 Build 1007+ · .lpx 插件）",
                    installed: isAppInstalled(scheme: "loon"),
                    note: "需 Loon Build 1007 及以上，安装后在插件列表启用并重连 VPN。",
                    actionTitle: "一键安装 Loon 插件",
                    rawURL: loonRawURL,
                    exportFilename: "loon-loopback.lpx",
                    exportContent: loonSnippet,
                    quickConnectTitle: isAppInstalled(scheme: "loon") ? "启动 Loon".loc : nil,
                    quickConnectScheme: "loon://on"
                ) {
                    openOverrideScheme(
                        schemePrefix: "loon://import?plugin=",
                        rawURL: loonRawURL,
                        fallbackAppName: "Loon",
                        postStepsHint: "请在 Loon Build 1007+ 的插件页粘贴链接导入并启用，然后重连 Loon。"
                    )
                }

                // 4. ClashMi / Mihomo
                oneTapOverrideCard(
                    tag: "clashmi",
                    appName: "ClashMi / Mihomo（最小覆写 .yaml）",
                    installed: isAppInstalled(scheme: "clashmi") || isAppInstalled(scheme: "clash"),
                    note: "关键步骤：在 ClashMi「核心设置 -> 覆写」导入后，必须再到「我的配置 -> 当前订阅 -> 编辑配置」里勾选启用本覆写，最后断开重连 VPN！",
                    actionTitle: isAppInstalled(scheme: "clashmi") ? "复制链接并打开 ClashMi".loc : "导入 Clash 覆写".loc,
                    rawURL: clashRawURL,
                    exportFilename: "clashmi-mihomo-loopback.yaml",
                    exportContent: clashSnippet,
                    quickConnectTitle: nil,
                    quickConnectScheme: nil
                ) {
                    if isAppInstalled(scheme: "clashmi") {
                        UIPasteboard.general.string = clashRawURL
                        copiedTag = "url_clashmi"
                        alertMessage = "已复制 ClashMi 最小覆写链接到剪贴板！\n\n请按两步操作（缺一步都会没效果）：\n1. 打开 ClashMi -> 核心设置 -> 覆写 -> 剪贴板导入；\n2. 返回「我的配置」-> 点击当前订阅右侧「...」-> 编辑配置 -> 勾选启用刚导入的覆写 -> 断开并重连 VPN。"
                        showAlert = true
                        openRawScheme("clashmi://")
                    } else {
                        openOverrideScheme(
                            schemePrefix: "clash://install-override?url=",
                            rawURL: clashRawURL,
                            fallbackAppName: "ClashMi / Clash",
                            postStepsHint: "在 ClashMi「核心设置 -> 覆写」粘贴链接导入，并在当前订阅的「编辑配置」中勾选启用，然后断开重连 VPN。"
                        )
                    }
                }

                // 5. Stash
                oneTapOverrideCard(
                    tag: "stash",
                    appName: "Stash（自带回环直连 / 一键覆写 .stoverride）",
                    installed: isAppInstalled(scheme: "stash"),
                    note: "若 Stash 已开启自带本地回环，无需额外覆写，直接点上方「立即重新检测」即可自动识别免切 LocalDevVPN；若需覆写，现已切换 jsDelivr CDN 加速下载（也可点右侧分享图标离线导入 .stoverride）。",
                    actionTitle: "一键导入 Stash 覆写",
                    rawURL: stashRawURL,
                    exportFilename: "stash-loopback.stoverride",
                    exportContent: stashSnippet,
                    quickConnectTitle: isAppInstalled(scheme: "stash") ? "启动 Stash".loc : nil,
                    quickConnectScheme: "stash://start"
                ) {
                    openOverrideScheme(
                        schemePrefix: "stash://install-override?url=",
                        rawURL: stashRawURL,
                        fallbackAppName: "Stash",
                        postStepsHint: "请在 Stash 的覆写页面粘贴链接导入并启用，然后断开重连 Stash。"
                    )
                }

                // 6. Karing
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Karing（原生 TUN 回环）".loc)
                            .font(.subheadline.bold())
                        if isAppInstalled(scheme: "karing") {
                            Text("已安装".loc)
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.18))
                                .foregroundColor(.green)
                                .cornerRadius(4)
                        }
                        Spacer()
                        Button(copiedTag == "karing_ip" ? "已复制".loc : "复制 10.7.0.1".loc) {
                            UIPasteboard.general.string = "10.7.0.1"
                            copiedTag = "karing_ip"
                        }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Text("在 Karing 的 TUN 设置中关闭精简模式，填入 Loopback Address：10.7.0.1（Stack 推荐 gvisor），断开重连代理即可。".loc)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if isAppInstalled(scheme: "karing") {
                        Button {
                            openRawScheme("karing://")
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.up.forward.app")
                                    .font(.caption2.bold())
                                Text("打开 Karing 配置".loc)
                                    .font(.caption.bold())
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("一键覆写回环配置（不影响原代理翻墙）".loc)
            } footer: {
                Text("说明：一键导入链接已默认走 jsDelivr CDN 加速（国内直连可下载）；若仍因网络波动下载失败，直接点每张卡片右侧的「分享图标」即可离线发送配置文件到对应代理 App 导入。".loc)
            }

            // MARK: Manual Snippets & Other Proxies
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Quantumult X / 其它代理说明".loc)
                        .font(.subheadline.bold())
                    Text("若使用的代理不支持三层 10.7.0.1 回环反射（或旧版软件未更新），保持默认策略「自动：本地回环优先，LocalDevVPN 兜底」即可——仅在启动 JIT 游戏或续签的一两秒自动拉起 LocalDevVPN，进游戏拿到 JIT 后随时可切回日常代理，不会掉 JIT。".loc)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)

                snippetCard(
                    tag: "sr_manual",
                    title: "Shadowrocket / Surge 手动模块片段".loc,
                    desc: "小火箭 2.2.91+（更推荐直接在「设置 -> 其它」开「包含路由 10.7.0.1/32」）与 Surge 5.23+ 通用：".loc,
                    code: shadowrocketSnippet
                )

                snippetCard(
                    tag: "loon_manual",
                    title: "Loon (Build 1007+) 手动插件片段".loc,
                    desc: "在 Loon 新建本地插件粘贴以下内容，启用后重连：".loc,
                    code: loonSnippet
                )

                snippetCard(
                    tag: "clash_manual",
                    title: "ClashMi / Mihomo 手动覆写片段".loc,
                    desc: "导入后别忘了在当前订阅的「编辑配置」中勾选启用本覆写：".loc,
                    code: clashSnippet
                )

                snippetCard(
                    tag: "stash_manual",
                    title: "Stash 手动覆写片段 (.stoverride)".loc,
                    desc: "如 Stash 未开启自带回环且在线下载不便，可在 Stash 新建本地覆写粘贴以下内容，启用后重连：".loc,
                    code: stashSnippet
                )
            } header: {
                Text("手动配置片段与兼容说明".loc)
            } footer: {
                Text("通过代理回环刷新 SideStore 时，请确保苹果认证域名（gsa.apple.com、developerservices2.apple.com）和所选 Anisette 服务器在代理分流中可正常访问。".loc)
            }

            // MARK: Cellular Data (No Wi-Fi) Guide
            Section {
                NavigationLink {
                    LCLazyNavigationDestination {
                        LCCellularAirplaneShortcutView()
                    }
                } label: {
                    Label("配置「纯流量自动飞行模式开 JIT」（推荐）".loc, systemImage: "airplane.circle.fill")
                        .font(.headline)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("为什么纯蜂窝流量（无 Wi-Fi）下 LocalDevVPN 常需要开飞行模式？".loc)
                        .font(.subheadline.bold())
                    Text("iOS 的无线调试服务（lockdownd / remoted）与本地回环路由在纯蜂窝状态下容易被移动数据接口（pdp_ip0）抢占或拦截；开启飞行模式可瞬间切断蜂窝路由干扰，让 10.7.0.1 隧道立刻握手成功。".loc)
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Text("3 种实测可用方案：".loc)
                        .font(.subheadline.bold())
                        .padding(.top, 4)
                    Text("1. 流量自动飞行模式开 JIT（最省事）：点击上方入口配置 3 步系统「快捷指令」，以后纯流量点游戏时会自动切飞行模式 + 连 LocalDevVPN + 跳回秒开 JIT，进游戏后再关飞行模式即可恢复流量。".loc)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("2. 内置 SideStore「蜂窝网络刷新」：打开内置 SideStore -> 设置 -> 高级设置 -> 用户自定义 (User Customizations) -> 蜂窝网络刷新 (Cellular Refresh)，按提示配置系统快捷指令即可在无 Wi-Fi 时续签。".loc)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("3. 借用热点：连接另一台手机或随身 Wi-Fi 的热点，即可 100% 满足 iOS 的 Wi-Fi 接口校验。".loc)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            } header: {
                Text("纯流量（无 Wi-Fi）自动开 JIT 与说明".loc)
            }
        }
        .navigationTitle("本地回环与代理指南".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            runProbe()
        }
        .alert("提示".loc, isPresented: $showAlert) {
            Button("确定".loc, role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    private func runProbe() {
        isProbing = true
        Task {
            let result = await LCLocalDevVPNCoordinator.probeLoopbackAsync()
            await MainActor.run {
                self.probe = result
                self.isProbing = false
            }
        }
    }

    @ViewBuilder
    private func probeRow(title: String, value: String, ok: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundColor(ok ? .green : .orange)
            Text(title)
            Spacer()
            Text(value)
                .font(.caption)
                .foregroundColor(ok ? .green : .secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder
    private func oneTapOverrideCard(
        tag: String,
        appName: String,
        installed: Bool,
        note: String,
        actionTitle: String,
        rawURL: String,
        exportFilename: String,
        exportContent: String,
        quickConnectTitle: String?,
        quickConnectScheme: String?,
        onImportTap: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(appName)
                    .font(.subheadline.bold())
                if installed {
                    Text("已安装".loc)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.18))
                        .foregroundColor(.green)
                        .cornerRadius(4)
                }
                Spacer()
            }

            Text(note)
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(spacing: 8) {
                Button {
                    onImportTap()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "bolt.fill")
                            .font(.caption2.bold())
                        Text(actionTitle)
                            .font(.caption.bold())
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)

                Button {
                    UIPasteboard.general.string = rawURL
                    copiedTag = "url_\(tag)"
                } label: {
                    Text(copiedTag == "url_\(tag)" ? "已复制".loc : "复制链接".loc)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)

                if #available(iOS 16.0, *) {
                    ShareLink(item: localOverrideFileURL(filename: exportFilename, content: exportContent)) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if let quickConnectTitle, let quickConnectScheme {
                Button(quickConnectTitle) {
                    openRawScheme(quickConnectScheme)
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func snippetCard(tag: String, title: String, desc: String, code: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline.bold())
                Spacer()
                Button(copiedTag == tag ? "已复制".loc : "复制配置".loc) {
                    UIPasteboard.general.string = code
                    copiedTag = tag
                }
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Text(desc)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(code)
                .font(.system(.caption2, design: .monospaced))
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(UIColor.secondarySystemBackground))
                .cornerRadius(6)
                .textSelection(.enabled)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Cellular Auto-Airplane-Mode JIT Shortcut Configuration View

struct LCCellularAirplaneShortcutView: View {
    @AppStorage(LCCellularJITSettings.autoAirplaneKey, store: LCUtils.appGroupUserDefault)
    private var autoAirplaneEnabled = false

    @AppStorage(LCCellularJITSettings.shortcutNameKey, store: LCUtils.appGroupUserDefault)
    private var shortcutName = LCCellularJITSettings.defaultShortcutName

    @State private var probe: LCLoopbackProbeResult?
    @State private var isProbing = false
    @State private var copiedTag: String?
    @State private var alertMessage = ""
    @State private var showAlert = false

    private var effectiveShortcutName: String {
        let trimmed = shortcutName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? LCCellularJITSettings.defaultShortcutName : trimmed
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("当前网络状态".loc)
                    Spacer()
                    Text(isProbing ? "检测中...".loc : (probe?.networkSummaryText ?? "未知"))
                        .font(.caption)
                        .foregroundColor(probe?.isCellularOnly == true ? .orange : .green)
                }
                HStack {
                    Text("10.7.0.1 回环状态".loc)
                    Spacer()
                    Text(isProbing ? "检测中...".loc : (probe?.summaryText ?? "未知"))
                        .font(.caption)
                        .foregroundColor(probe?.isReachable == true ? .green : .secondary)
                        .multilineTextAlignment(.trailing)
                }
                Button("刷新网络与回环状态".loc) {
                    refreshProbe()
                }
                .disabled(isProbing)
            } header: {
                Text("实时网络检测".loc)
            } footer: {
                Text("仅在检测到「纯蜂窝流量（无 Wi-Fi）」且 10.7.0.1 回环未通时才会自动走飞行模式快捷指令；连着 Wi-Fi 时继续直接走原 LocalDevVPN 秒连流程，零打扰。".loc)
            }

            Section {
                Toggle("检测到纯流量时自动走飞行模式开 JIT".loc, isOn: $autoAirplaneEnabled)

                HStack {
                    Text("快捷指令名称".loc)
                    TextField(LCCellularJITSettings.defaultShortcutName, text: $shortcutName)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                }

                Button {
                    UIPasteboard.general.string = effectiveShortcutName
                    copiedTag = "name"
                } label: {
                    Label(copiedTag == "name" ? "已复制指令名称：\(effectiveShortcutName)" : "复制指令名称（\(effectiveShortcutName)）", systemImage: "doc.on.doc")
                }

                Button {
                    let ok = LCLocalDevVPNCoordinator.shared.requestRunCellularAirplaneShortcut(
                        resumeClassicMode: nil,
                        customName: effectiveShortcutName
                    )
                    if !ok {
                        alertMessage = "无法打开系统「快捷指令」App，请确认系统自带的「快捷指令」未被卸载。"
                        showAlert = true
                    }
                } label: {
                    Label("立即测试运行该快捷指令".loc, systemImage: "play.circle.fill")
                        .font(.headline)
                }

                Button {
                    if let url = URL(string: "shortcuts://") {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("打开系统「快捷指令」App 新建指令".loc, systemImage: "arrow.up.forward.app")
                }
            } header: {
                Text("自动联动开关与名称".loc)
            } footer: {
                Text("由于 iOS 沙盒禁止任何第三方 App 直接改系统飞行模式，但苹果自带「快捷指令」有系统特权可直接开关飞行模式；建好下面 3 步指令后即可实现纯流量一键全自动开 JIT。".loc)
            }

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("方案 A（3 步极简·推荐）：先切飞行模式 → 再连 LocalDevVPN 秒回调".loc)
                        .font(.subheadline.bold())
                    Text("在系统「快捷指令」新建一条指令，命名为「\(effectiveShortcutName)」，依次添加以下 3 个动作：")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("1.「设定飞行模式」→ 将飞行模式设为【打开】".loc)
                        .font(.caption)
                    Text("2.「等待」→ 1 秒".loc)
                        .font(.caption)
                    Text("3.「打开 URL」→ 粘贴下方 LocalDevVPN 回调链接（LocalDevVPN 连通后会自动跳回 LiveContainer 秒开 JIT 并启动游戏）".loc)
                        .font(.caption)

                    copyBar(
                        tag: "localdev_cb",
                        label: "复制 LocalDevVPN 回调链接".loc,
                        value: LCCellularJITSettings.localDevEnableCallbackURLString
                    )
                }
                .padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 8) {
                    Text("方案 B（备选顺序）：先开 LocalDevVPN → 再切飞行模式 → 回调本软件".loc)
                        .font(.subheadline.bold())
                    Text("如果你的设备习惯先连 LocalDevVPN 再开飞行模式，则按以下 5 步编排：".loc)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("1.「打开 URL」→ localdevvpn://enable（或选 LocalDevVPN 的「连接」动作）".loc)
                        .font(.caption)
                    Text("2.「等待」→ 1 秒".loc)
                        .font(.caption)
                    Text("3.「设定飞行模式」→ 将飞行模式设为【打开】".loc)
                        .font(.caption)
                    Text("4.「等待」→ 1 秒".loc)
                        .font(.caption)
                    Text("5.「打开 URL」→ 粘贴下方 LiveContainer 回调链接".loc)
                        .font(.caption)

                    copyBar(
                        tag: "lc_cb",
                        label: "复制 LiveContainer 回调链接".loc,
                        value: LCCellularJITSettings.callbackURLString
                    )
                }
                .padding(.vertical, 4)
            } header: {
                Text("一次性配置步骤（约 30 秒）".loc)
            } footer: {
                Text("提示：游戏启动并拿到 JIT 后，随时下拉控制中心关闭飞行模式即可恢复 5G/4G 流量（已激活 JIT 的进程关闭飞行模式不会掉 JIT）。两种顺序本软件均原生兼容，返回时会自动轮询等待回环就绪（最长 2.4 秒，就绪即秒启）。".loc)
            }
        }
        .navigationTitle("流量自动飞行模式开 JIT".loc)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshProbe()
        }
        .alert("提示".loc, isPresented: $showAlert) {
            Button("确定".loc, role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    private func refreshProbe() {
        isProbing = true
        Task {
            let result = await LCLocalDevVPNCoordinator.probeLoopbackAsync()
            await MainActor.run {
                self.probe = result
                self.isProbing = false
            }
        }
    }

    @ViewBuilder
    private func copyBar(tag: String, label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value)
                .font(.system(.caption2, design: .monospaced))
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(UIColor.secondarySystemBackground))
                .cornerRadius(6)
                .textSelection(.enabled)
            Button {
                UIPasteboard.general.string = value
                copiedTag = tag
            } label: {
                Label(copiedTag == tag ? "已复制到剪贴板".loc : label, systemImage: "doc.on.doc")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}
