import AppIntents
import Darwin
import Foundation

// V108: 一键续签/流量刷新 Intent 必须定义在主程序
// target，系统快捷指令才搜得到（之前定义在
// LiveContainerSwiftUI 框架里，Metadata 只进框架包，
// 主程序没登记，搜缝合怪只有 Launch App）。
// 主程序不链接该框架（客人进程不能被 dyld 预载），
// perform 时 dlopen 后按类名动态调 LCRenewIntentBridge，
// 刷新链本身在框架里不动。

private enum LCRenewBridge {
    static func bridgeClass() -> NSObject.Type? {
        _ = dlopen(
            "@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI",
            RTLD_LAZY)
        return NSClassFromString("LCRenewIntentBridge") as? NSObject.Type
    }

    static func renew(phase: Int) async -> (Bool, String, Int) {
        guard let cls = bridgeClass() else {
            return (false, "缝合怪刷新模块没加载，先打开一次缝合怪再试。", 0)
        }
        return await withCheckedContinuation { cont in
            let block: @convention(block) (Bool, NSString, Int) -> Void = {
                success, message, count in
                cont.resume(returning: (success, message as String, count))
            }
            _ = cls.perform(
                Selector(("renewWithPhase:completion:")),
                with: NSNumber(value: phase),
                with: block)
        }
    }

    static func cellularRefresh() async -> String {
        guard let cls = bridgeClass() else {
            return "缝合怪刷新模块没加载，先打开一次缝合怪再试。"
        }
        return await withCheckedContinuation { cont in
            let block: @convention(block) (NSString) -> Void = { message in
                cont.resume(returning: message as String)
            }
            _ = cls.perform(
                Selector(("cellularRefreshWithCompletion:")),
                with: block)
        }
    }
}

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
/// 在系统「快捷指令」App 中出现，自动化触发时后台
/// 静默运行，无需打开缝合怪。
@available(iOS 16.0, *)
public struct FengheguaiRenewAppsIntent: AppIntent {
    public static var title: LocalizedStringResource = "缝合怪一键续签全部已安装应用"

    public static var description = IntentDescription(
        "在系统后台直接静默刷新并续签缝合怪全部已安装应用的证书，延长 7 天有效期。支持筛选阶段实现免 Wi-Fi 全自动断网卡点续签。"
    )

    /// 后台完全静默执行，绝不跳转到 App 前台。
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
        let phaseValue: Int
        switch phase {
        case .full: phaseValue = 0
        case .preFetchOnly: phaseValue = 1
        case .injectOnly: phaseValue = 2
        }
        let (success, message, count) = await LCRenewBridge.renew(
            phase: phaseValue)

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

/// 流量快捷指令刷新（前台 Intent）：打开缝合怪走自动
/// 开关蜂窝序列，Wi-Fi 下直接刷。跑完整轮才返回结果。
@available(iOS 16.0, *)
public struct FengheguaiCellularRefreshIntent: AppIntent {
    public static var title: LocalizedStringResource = "缝合怪流量刷新签名"

    public static var description = IntentDescription(
        "打开缝合怪刷新签名：流量下自动跳「关蜂窝/开蜂窝」快捷指令开关蜂窝刷新，Wi-Fi 下直接刷。适合没 Wi-Fi 时手动跑或放桌面/控制中心。"
    )

    /// 必须前台，要自动跳开关蜂窝快捷指令并等回跳。
    public static var openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        let message = await LCRenewBridge.cellularRefresh()
        return .result(dialog: IntentDialog(stringLiteral: message))
    }
}

/// 快捷指令系统级注册器：让「快捷指令」App 搜得到
/// 缝合怪的两个动作。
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
