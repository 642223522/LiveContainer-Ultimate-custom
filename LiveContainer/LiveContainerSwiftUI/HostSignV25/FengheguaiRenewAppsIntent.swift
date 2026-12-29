import AppIntents
import Foundation

/// 续签执行阶段枚举 (支持快捷指令参数化筛选)
@available(iOS 16.0, *)
public enum RenewExecutionPhase: String, AppEnum, Sendable {
    case full = "full"
    case preFetchOnly = "preFetchOnly"
    case injectOnly = "injectOnly"
    
    public static var typeDisplayRepresentation: TypeDisplayRepresentation = "续签阶段"
    
    public static var caseDisplayRepresentations: [RenewExecutionPhase: DisplayRepresentation] = [
        .full: DisplayRepresentation(
            title: "完整一键续签 (默认)",
            subtitle: "联网申请并自动注入，适合 Wi-Fi 或常规使用"
        ),
        .preFetchOnly: DisplayRepresentation(
            title: "第一步：仅联网预下载描述文件",
            subtitle: "免 Wi-Fi 续签前段，保持蜂窝流量开启时使用"
        ),
        .injectOnly: DisplayRepresentation(
            title: "第二步：仅离线卡点注入描述文件",
            subtitle: "免 Wi-Fi 续签后段，在关闭蜂窝流量后断网注入"
        )
    ]
}

/// 缝合怪快捷指令后台一键续签 Intent (iOS 16+)
/// 作用：在系统「快捷指令」App 中出现该指令，点击或自动化触发时在后台静默运行，无需打开缝合怪！
/// 缝合怪 V55: 标识已改缝合怪口径（FengheguaiRenewAppsIntent），
/// 旧快捷指令/自动化需重新添加本指令。
@available(iOS 16.0, *)
public struct FengheguaiRenewAppsIntent: AppIntent {
    public static var title: LocalizedStringResource = "缝合怪一键续签全部已安装应用"

    public static var description = IntentDescription(
        "在系统后台直接静默刷新并续签缝合怪全部已安装应用的证书，延长 7 天有效期。支持筛选阶段实现免 Wi-Fi 全自动断网卡点续签。"
    )
    
    /// 核心参数：设为 false，确保指令在后台完全静默执行，绝不跳转到 App 前台！
    public static var openAppWhenRun: Bool = false
    
    @Parameter(
        title: "执行阶段",
        description: "选择续签模式：默认完整一键续签；可切换为第一步（联网预下载）或第二步（离线断网注入）",
        default: .full
    )
    public var phase: RenewExecutionPhase
    
    public static var parameterSummary: some ParameterSummary {
        Summary("使用 \(\.$phase) 续签缝合怪全部已安装应用")
    }
    
    public init() {
        self.phase = .full
    }
    
    public init(phase: RenewExecutionPhase) {
        self.phase = phase
    }
    
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        // 蜂窝下后台指令跳不了开关蜂窝快捷指令，
        // 以前只回一句通道失败看着像静默没刷。现在明说
        // 并发通知，引导用前台「缝合怪流量刷新签名」指令
        // （自动跳「关蜂窝/开蜂窝」开关蜂窝序列）。
        if phase == .full && CellularNetworkChecker.shared.isNoWiFi {
            let msg = "现在是流量，后台一键续签没法自动开关蜂窝，本次没刷新。请运行「缝合怪流量刷新签名」快捷指令（会打开缝合怪自动跳「关蜂窝/开蜂窝」），或连 Wi-Fi 后再跑这个指令。"
            LCOwnNotify.send(
                title: "缝合怪一键续签等你确认", body: msg)
            return .result(dialog: IntentDialog(stringLiteral: msg))
        }
        let ownPhase: LCOwnRefreshPhase
        switch phase {
        case .full: ownPhase = .full
        case .preFetchOnly: ownPhase = .preFetchOnly
        case .injectOnly: ownPhase = .injectOnly
        }
        let (success, message, count) = await LCOwnRefresh.renewAll(
            phase: ownPhase) { _ in }
        
        let dialogText: String
        if success {
            switch phase {
            case .full:
                dialogText = count > 1 
                    ? "缝合怪已在后台成功续签 \(count) 个应用！有效期已延长 7 天。"
                    : "缝合怪已在后台成功续签！有效期已延长 7 天。"
            case .preFetchOnly:
                dialogText = "已成功为 \(count) 个应用联网预下载最新 7 天描述文件！请关闭蜂窝数据后继续执行第二步。"
            case .injectOnly:
                dialogText = "🎉 已成功趁隙将 7 天描述文件注入 \(count) 个应用！可重新恢复蜂窝数据。"
            }
        } else {
            dialogText = message
        }
        
        return .result(dialog: IntentDialog(stringLiteral: dialogText))
    }
}

/// 流量快捷指令刷新（前台 Intent）。
/// V71 照三合一内嵌 Side 蜂窝刷新：预下载描述文件 →
/// 自动跳「关蜂窝」→ 回来注入 → 自动跳「开蜂窝」→
/// 回来报结果；Wi-Fi 下直接刷不弹窗。与 ID 页手动
/// 刷新同一条链，去重/证书口径不变，p12 入口不走
/// 这条。跑完整轮才返回真实结果。
@available(iOS 16.0, *)
public struct FengheguaiCellularRefreshIntent: AppIntent {
    public static var title: LocalizedStringResource = "缝合怪流量刷新签名"

    public static var description = IntentDescription(
        "打开缝合怪刷新签名：流量下自动跳「关蜂窝/开蜂窝」快捷指令开关蜂窝刷新，Wi-Fi 下直接刷。适合没 Wi-Fi 时手动跑或放桌面/控制中心。"
    )

    /// 核心：必须前台，要自动跳开关蜂窝快捷指令并等回跳。
    public static var openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        let result = await LCHostSignManager.shared.refreshViaShortcut()
        return .result(dialog: IntentDialog(stringLiteral: result.message))
    }
}

/// 缝合怪快捷指令系统级注册器：
/// 让系统的「快捷指令」App 自动识别并在 App 列表/搜索中出现《缝合怪》及其快捷操作
@available(iOS 16.0, *)
public struct FengheguaiShortcutsProvider: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: FengheguaiRenewAppsIntent(),
            phrases: [
                "使用 \(.applicationName) 续签全部应用",
                "\(.applicationName) 一键续签",
                "续签 \(.applicationName) 已安装应用",
                "一键续签全部应用 \(.applicationName)"
            ],
            shortTitle: "缝合怪一键续签",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: FengheguaiCellularRefreshIntent(),
            phrases: [
                "\(.applicationName) 流量刷新签名",
                "用流量刷新 \(.applicationName) 签名"
            ],
            shortTitle: "缝合怪流量刷新",
            systemImageName: "antenna.radiowaves.left.and.right"
        )
    }
    
    public static var shortcutTileColor: ShortcutTileColor {
        .blue
    }
}
