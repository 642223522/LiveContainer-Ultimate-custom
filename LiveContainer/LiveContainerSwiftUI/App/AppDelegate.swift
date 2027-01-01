import UIKit
import SwiftUI
import Intents
import GnoixPluginKit
import Network

@objc class AppDelegate: UIResponder, UIApplicationDelegate {
        
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? ) -> Bool {
        LCV22LogWrite("缝合怪启动 \(LCUtils.getVersionInfo())，可用内存 \(String(format: "%.2f", Double(LCUtils.availableMemoryBytes()) / 1_000_000_000.0)) GB", category: .general)
        application.shortcutItems = nil
        // V70: 定时自动刷新后台任务注册（必须启动时注册，
        // 系统到点唤起才找得到 handler）；开关关着只注册不排程。
        MainActor.assumeIsolated { LCAutoRefreshScheduler.shared.register() }
        // V79: 内置 LCSwitcher 只留左右边缘手势唤出（无液态边框/悬浮珠）
        LCSwitcherEdgeSummoner.shared.install()
        // V105: 开发者服务桥接（定位插件经 PluginKit
        // 注册表请求宿主挂载 DDI），接已有 DDI 管理器。
        MainActor.assumeIsolated {
            GnoixDeveloperServicesRegistry.shared.provider =
                LCDeveloperServicesBridge.shared
        }
        // V107: 双槽配对同步到插件读的 SecureStore
        // 备份轨（定位插件找宿主配对凭证用）。
        Task { @MainActor in
            LCDeveloperServicesBridge.syncPairingBackupForPlugins()
        }
        // V74: V28 一次性残留清理已删——它的完成标记在
        // UserDefaults，换签名/沙盒后标记丢失会重跑并删掉
        // 现行 host.session，睡一觉覆盖安装登录就掉。
        // V60: 启动证书自愈（全来源配对校验、回写全部
        // 存储、Team 不符明说），客人/插件签名不再静默坏。
        // V61: 已登录再联网核对本地证书是否已被吊销
        // （序列号不在门户列表），死证书明说并清死配对。
        DispatchQueue.global(qos: .userInitiated).async {
            _ = LCCertProvisioner.healCertificateStorage()
            // V63: 联网死活校验只在真有网时跑且延后，
            // 飞行/无网启动绝不发网络请求、不与隧道装机
            // 抢通道（V62 流量飞行隧道连接失败后收紧）。
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in
                monitor.cancel()
                guard path.status == .satisfied else { return }
                DispatchQueue.global(qos: .utility)
                    .asyncAfter(deadline: .now() + 8) {
                        Task {
                            _ = await LCCertProvisioner
                                .verifyCertificateLivenessIfLoggedIn()
                        }
                    }
            }
            monitor.start(queue: DispatchQueue(
                label: "LCV63.liveness.path"))
        }
        // V31: 三合一保活恢复 — sync silent-audio keep-alive with the
        // saved preference.
        UserDefaults.standard.register(defaults: ["LCLaunchInMultitaskMode": true])
        Task { @MainActor in
            LCBackgroundKeepAliveManager.shared.syncWithPreference()
        }
        
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            // Fix launching app if user opens JIT waiting dialog and kills the app. Won't trigger normally.
            if DataManager.shared.model.isJITModalOpen {
                UserDefaults.standard.removeObject(forKey: "selected")
                UserDefaults.standard.removeObject(forKey: "selectedContainer")
            }
        }
        
        // allow new scene pop up as a new fullscreen window
        method_exchangeImplementations(
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.requestSceneSessionActivation(_ :userActivity:options:errorHandler:)))!,
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.hook_requestSceneSessionActivation(_:userActivity:options:errorHandler:)))!)

        // remove symbol caches if user upgraded iOS
        if let lastIOSBuildVersion = LCUtils.appGroupUserDefault.string(forKey: "LCLastIOSBuildVersion"),
           let currentVersion = UIDevice.current.buildVersion,
           lastIOSBuildVersion == currentVersion {
            
        } else {
            LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
            LCUtils.appGroupUserDefault.setValue(UIDevice.current.buildVersion, forKey: "LCLastIOSBuildVersion")
        }
        
        return true
    }
    
    // V39: 扩展方向仲裁（照 Gnoix AppDelegate）：模块声明的
    // 方向诉求优先（如视频全屏锁横屏），无诉求保持原有策略。
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        if let moduleMask = ShellOrientationArbiter.shared.resolvedOrientation(),
           moduleMask != .portrait {
            return moduleMask
        }
        if UIDevice.current.userInterfaceIdiom == .pad {
            return .all
        }
        return .allButUpsideDown
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        switch intent {
        case is ViewAppIntent: return ViewAppIntentHandler()
        default:
            return nil
        }
    }
}

class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject { // Make SceneDelegate conform ObservableObject
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        self.window = (scene as? UIWindowScene)?.keyWindow
    }
    
}


@objc extension UIApplication {
    
    func hook_requestSceneSessionActivation(
        _ sceneSession: UISceneSession?,
        userActivity: NSUserActivity?,
        options: UIScene.ActivationRequestOptions?,
        errorHandler: ((any Error) -> Void)? = nil
    ) {
        var newOptions = options
        if newOptions == nil {
            newOptions = UIScene.ActivationRequestOptions()
        }
        newOptions!._setRequestFullscreen(UIScreen.main.bounds == self.keyWindow!.bounds)
        self.hook_requestSceneSessionActivation(sceneSession, userActivity: userActivity, options: newOptions, errorHandler: errorHandler)
    }
    
}

public class ViewAppIntentHandler: NSObject, ViewAppIntentHandling
{
    public func provideAppOptionsCollection(for intent: ViewAppIntent, with completion: @escaping (INObjectCollection<LiveContainerSwiftUI.App>?, Error?) -> Void)
    {
        completion(INObjectCollection(items:[]), nil)
    }
}
