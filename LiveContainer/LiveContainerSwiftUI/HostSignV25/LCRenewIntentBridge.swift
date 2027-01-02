import Foundation

/// V108: 快捷指令 Intent 定义在主程序 target（系统只认
/// 主程序/扩展登记的指令，框架里的指令搜不到），主程序
/// 不链接本框架（客人进程不能被 dyld 预载），perform 时
/// dlopen 本框架后按类名动态调用这里。刷新链本身不动。
@objc(LCRenewIntentBridge)
public final class LCRenewIntentBridge: NSObject {

    /// phase: 0=full, 1=preFetchOnly, 2=injectOnly
    @objc public static func renew(
        phase: NSNumber,
        completion: @escaping (Bool, NSString, Int) -> Void
    ) {
        let phaseValue = phase.intValue
        // 蜂窝下后台指令跳不了开关蜂窝快捷指令，明说并
        // 发通知，引导用前台「缝合怪流量刷新签名」指令。
        if phaseValue == 0 && CellularNetworkChecker.shared.isNoWiFi {
            let msg = "现在是流量，后台一键续签没法自动开关蜂窝，本次没刷新。请运行「缝合怪流量刷新签名」快捷指令（会打开缝合怪自动跳「关蜂窝/开蜂窝」），或连 Wi-Fi 后再跑这个指令。"
            LCOwnNotify.send(
                title: "缝合怪一键续签等你确认", body: msg)
            completion(false, msg as NSString, 0)
            return
        }
        let ownPhase: LCOwnRefreshPhase
        switch phaseValue {
        case 1: ownPhase = .preFetchOnly
        case 2: ownPhase = .injectOnly
        default: ownPhase = .full
        }
        Task { @MainActor in
            let (success, message, count) = await LCOwnRefresh.renewAll(
                phase: ownPhase) { _ in }
            completion(success, message as NSString, count)
        }
    }

    /// V110: 经典模式客人进程自 attach。LCBootstrap 在
    /// guest main 前 dlopen 本框架后按类名调用；attach
    /// 本进程置 CS_DEBUGGED，客人随后同 pid 跑 main。
    @objc public static func attachSelfJIT(
        completion: @escaping (Bool, NSString) -> Void
    ) {
        Task { @MainActor in
            let ok = await LCRSDJITManager.shared.attach(
                pid: Int(getpid()))
            completion(
                ok,
                (ok ? "客人进程 JIT 已 attach"
                    : "客人进程 JIT attach 失败：\(LCRSDJITManager.shared.state.label)")
                    as NSString)
        }
    }

    @objc public static func cellularRefresh(
        completion: @escaping (NSString) -> Void
    ) {
        Task { @MainActor in
            let result = await LCHostSignManager.shared.refreshViaShortcut()
            completion(result.message as NSString)
        }
    }
}
