//
//  SideStore.swift
//  SideStoreSupport
//
//  Created by s s on 2025/7/20.
//

import Foundation
import AppIntents
import UserNotifications

/// Custom V11: AppIntent perform() must throw an error Shortcuts
/// can serialize. A bare NSError from the XPC refresh path gave
/// LNPerformActionErrorCodeMalformedResponse on device. Mirror
/// the guest's IntentError (CustomLocalizedStringResourceConvertible).
@available(iOS 16.0, *)
final class LCIntentError: NSError, CustomLocalizedStringResourceConvertible, @unchecked Sendable {
    var localizedStringResource: LocalizedStringResource {
        "\(self.localizedDescription)"
    }
    init(_ error: Error) {
        let nsError = error as NSError
        super.init(domain: nsError.domain, code: nsError.code, userInfo: nsError.userInfo)
    }
    required init?(coder: NSCoder) { super.init(coder: coder) }
}

struct LCIntentTimeout: Error {}

@available(iOS 17.0, *)
func performIntentRefresh(identifier: String, mangledTypeName: String, intentProgress: Progress) async throws {
    intentProgress.totalUnitCount = 100
    if UserDefaults.isSideStore() {
        try await SideStoreIntentCaller.shared.callRefreshIntent(mangledTypeName: mangledTypeName)
    } else {
        RefreshHandler.shared.progress = intentProgress
        try await RefreshHandler.shared.startRefresh(identifier: identifier, mangledName: mangledTypeName)
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsWidgetIntent: AppIntent, ProgressReportingIntent
{
    public static var title: LocalizedStringResource { "Refresh Apps via Widget" }
    public static var isDiscoverable: Bool { false } // Don't show in Shortcuts or Spotlight.
    
    public init() {}
    
    public func perform() async throws -> some IntentResult
    {
        do {
            try await performIntentRefresh(identifier: "RefreshAllAppsWidgetIntent", mangledTypeName: "9SideStore26RefreshAllAppsWidgetIntentV", intentProgress: progress)
        } catch {
            throw LCIntentError(error)
        }
        return .result()
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    public static let intentClassName = "RefreshAllIntent"
    
    public static var title: LocalizedStringResource = "Refresh All Apps"
    public static var description = IntentDescription("Refreshes your sideloaded apps to prevent them from expiring.")
    
    public init() {}
    
    public static var parameterSummary: some ParameterSummary {
        Summary("Refresh All Apps")
    }
    
    public static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "Refresh All Apps",
                subtitle: ""
            )
        }
    }
    
    public func perform() async throws -> some IntentResult & ProvidesDialog
    {
        do {
            // Custom V11: like the guest intent, ask to continue
            // in foreground near the Shortcuts background limit
            // instead of dying with a malformed response.
            let deadline: ContinuousClock.Instant = .now + .seconds(27)
            try await withThrowingTaskGroup(of: Void.self) { taskGroup in
                taskGroup.addTask {
                    try await performIntentRefresh(identifier: "RefreshAllIntent", mangledTypeName: "9SideStore20RefreshAllAppsIntentV", intentProgress: progress)
                }
                taskGroup.addTask {
                    try await Task.sleep(until: deadline)
                    throw LCIntentTimeout()
                }
                do {
                    for try await _ in taskGroup.prefix(1) {
                        taskGroup.cancelAll()
                        break
                    }
                } catch is LCIntentTimeout {
                    try await self.requestToContinueInForeground()
                }
            }
        } catch {
            throw LCIntentError(error)
        }
        return .result(dialog: "All apps have been refreshed.")
    }
    
}


/// Custom v21: host entry point for headless embedded-SideStore
/// sign-in. Password transits local XPC only; never logged here.
/// Custom v30: signed-apps snapshot + ID-sign install through the
/// embedded SideStore core. Same account/cert pool as guest UI.
public enum LCSideStoreAppsClient {
    public static func fetchSignedAppsJSON() async throws -> String {
        try await RefreshHandler.shared.startFetchSignedApps()
    }

    /// Custom v33: extensionChoice = AppExtensionCustomization
    /// raw value from the host prompt ("" = guest default).
    /// Returns true when install was submitted to the system but
    /// the completion callback never came (self-overwrite: iOS
    /// finishes replacing LC only after LC exits).
    @discardableResult
    public static func installIPA(fileName: String,
                                  extensionChoice: String = "",
                                  progress: @escaping (Double) -> Void = { _ in }) async throws -> Bool {
        try await RefreshHandler.shared.startInstallIPA(fileName: fileName,
                                                        extensionChoice: extensionChoice,
                                                        progress: progress)
    }

    /// Custom v31: set Anisette node via guest UserDefaults;
    /// returns the guest's effective value after the set.
    public static func setAnisetteURL(_ url: String) async throws -> String {
        try await RefreshHandler.shared.startSetAnisetteURL(url)
    }

    /// Custom v32: p12 certificate signing in the guest. Options
    /// JSON carries inbox file names + edits + action; the
    /// certificate password transits local XPC once, never logged.
    /// Returns the guest result JSON string.
    public static func certSign(optionsJSON: String,
                                progress: @escaping (String) -> Void = { _ in }) async throws -> String {
        try await RefreshHandler.shared.startCertSign(optionsJSON: optionsJSON, progress: progress)
    }
}

public enum LCHeadlessSignInClient {
    public static func signIn(email: String,
                              password: String,
                              verificationCode: @escaping (String) async -> String?,
                              twoFactorMethod: @escaping (String) async -> String?,
                              progress: @escaping (String) -> Void = { _ in }) async throws {
        try await RefreshHandler.shared.startSignIn(email: email,
                                                    password: password,
                                                    verificationCode: verificationCode,
                                                    twoFactorMethod: twoFactorMethod,
                                                    progress: progress)
    }
}

class RefreshHandler: NSObject, RefreshServer {
    var c: UnsafeContinuation<(), any Error>? = nil
    var signInContinuation: UnsafeContinuation<(), any Error>? = nil
    var verificationCodeHandler: ((String) async -> String?)? = nil
    var twoFactorMethodHandler: ((String) async -> String?)? = nil
    var signInProgressHandler: ((String) -> Void)? = nil
    /// Custom v24: set once the guest facade entry reports in.
    /// v23 diagnostics: hang sat between guest "解析无头入口" and
    /// facade entry, likely a wedged reused guest process.
    var signInGuestEntered = false
    let signInLock = NSLock()
    var launchContinuation: UnsafeContinuation<(), any Error>? = nil
    // Custom v30
    var signedAppsContinuation: UnsafeContinuation<String, any Error>? = nil
    var anisetteContinuation: UnsafeContinuation<String, any Error>? = nil
    var installContinuation: UnsafeContinuation<Bool, any Error>? = nil
    var installProgressHandler: ((Double) -> Void)? = nil
    // Custom v33: >=98% watchdog (self-overwrite completion hang).
    var installNearDoneWorkItem: DispatchWorkItem? = nil
    // Custom v32
    var certSignContinuation: UnsafeContinuation<String, any Error>? = nil
    var certSignProgressHandler: ((String) -> Void)? = nil
    var progress: Progress? = nil
    var listener: NSXPCListener? = nil
    var sideStorePid: Int32 = 0
    var client: RefreshClient? = nil
    var ext: NSExtension? = nil
    
    static var shared = RefreshHandler()
    
    func startRefresh(identifier: String, mangledName: String) async throws {
        if sideStorePid <= 0 || getpgid(sideStorePid) <= 0, let c {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore quit unexpectedly"]))
            self.c = nil
        }
        
        if c != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Another refresh task is in progress."])
        }

        try await ensureSideStoreLaunched()
        guard let client else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 未就绪，请打开内嵌 SideStore 刷新"])
        }
        // Custom V11: store the continuation BEFORE dispatching.
        // A fast guest reply (empty refresh) used to call
        // finish() while c was still nil, losing the result and
        // hanging/malforming the Shortcuts intent.
        try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<(), any Error>) in
            self.c = continuation
            client.refreshAllApps(withIdentifier: identifier, mangledTypeName: mangledName)
            DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
                guard let self, let pending = self.c else { return }
                self.c = nil
                pending.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "刷新超时（10 分钟无响应）"]))
            }
        }
    }

    // Custom v21: shared LiveProcess launch for refresh and sign-in.
    func ensureSideStoreLaunched() async throws {
        if listener == nil {
            guard let listener = startAnonymousListener(self) else {
                return
            }
            self.listener = listener
        }
        guard let listener = self.listener else {
            return
        }

        // launch SideStore if it's not running
        if (sideStorePid <= 0 || getpgid(sideStorePid) <= 0) && launchContinuation == nil {
            let lcHome = String(cString:getenv("LC_HOME_PATH"))
            let sideStoreHomeURL = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/SideStore")
            let bookmarkData = bookmarkForURL(sideStoreHomeURL)!

            // start LiveProcess
            let extensionItem = NSExtensionItem()
            extensionItem.userInfo = [
                "selected": "builtinSideStore",
                "bookmarks": [bookmarkData],
                "endpoint": listener.endpoint
            ]

            guard let liveProcessURL = UserDefaults.lcMainBundle().builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex"),
                  let liveProcessBundle = Bundle(url: liveProcessURL)
            else {
                NSLog("Unable to locate LiveProcess bundle")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to locate LiveProcess bundle. To use the Refresh All Apps shortcut, reinstall LiveContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use PlumeImpactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension."])
            }
            
            var ext : NSExtension?
            do {
                ext = try NSExtension(identifier: liveProcessBundle.bundleIdentifier)
            } catch {
                NSLog("Failed to start extension \(error)")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to start extension \(error). To use the Refresh All Apps shortcut, reinstall LiveContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use Impactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension."])
            }
            guard let ext else {
                return
            }
            self.ext = ext
            
            ext.setRequestInterruptionBlock { uuid in
                self.c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore quit unexpectedly"]))
                self.c = nil
                self.resumeSignIn(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore quit unexpectedly"]))
                self.sideStorePid = 0
                self.launchContinuation = nil
            }
            
            let uuid = await ext.beginRequest(withInputItems: [extensionItem])
            sideStorePid = ext.pid(forRequestIdentifier: uuid)
            
            try await withUnsafeThrowingContinuation { c in
                self.launchContinuation = c
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    if let c = self.launchContinuation {
                        c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Built-in SideStore failed to start in reasonable time"]))
                        self.launchContinuation = nil
                        ext._kill(9)
                    }
                }
            }
        }
    }

    // Custom v21: headless sign-in through the embedded SideStore
    // core. Password transits local XPC only; never logged here.
    func startSignIn(email: String,
                     password: String,
                     verificationCode: @escaping (String) async -> String?,
                     twoFactorMethod: @escaping (String) async -> String?,
                     progress: @escaping (String) -> Void = { _ in }) async throws {
        signInProgressHandler = progress
        progress("宿主：检查任务锁")
        // Custom v22: a stale continuation from a dead guest must not
        // block retry forever.
        if signInContinuation != nil, sideStorePid <= 0 || getpgid(sideStorePid) <= 0 {
            resumeSignIn(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 已退出，请重试"]))
        }
        if c != nil || signInContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "已有刷新或登录任务在进行中"])
        }
        progress("宿主：启动内嵌 SideStore 客人")
        try await ensureSideStoreLaunched()
        progress("宿主：客人已启动，等待 XPC 通道")
        guard let client else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 未就绪，请打开内嵌 SideStore 登录"])
        }
        verificationCodeHandler = verificationCode
        twoFactorMethodHandler = twoFactorMethod
        defer { verificationCodeHandler = nil; twoFactorMethodHandler = nil; signInProgressHandler = nil }
        progress("宿主：XPC 通道就绪，发送登录请求")
        try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<(), any Error>) in
            signInLock.lock()
            signInContinuation = continuation
            signInLock.unlock()
            // Store the continuation before dispatching so an
            // immediate failure reply cannot be lost.
            signInGuestEntered = false
            client.signIn(withEmail: email, password: password)
            // Custom v24: if the guest facade entry never reports
            // within 25s, the reused guest is wedged at entry.
            // Kill it, relaunch fresh, resend once.
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in
                guard let self, self.signInContinuation != nil, !self.signInGuestEntered else { return }
                self.signInProgressHandler?("宿主：客人入口无响应，重启客人重试一次")
                self.ext?._kill(9)
                self.sideStorePid = 0
                self.client = nil
                Task { [weak self] in
                    guard let self, self.signInContinuation != nil else { return }
                    do {
                        try await self.ensureSideStoreLaunched()
                        guard self.signInContinuation != nil, let client = self.client else { return }
                        self.signInProgressHandler?("宿主：客人已重启，重新发送登录请求")
                        client.signIn(withEmail: email, password: password)
                    } catch {
                        self.resumeSignIn(throwing: error)
                    }
                }
            }
            // Custom v22: hard 180s timeout (chooser + code entry included). Fresh login needing 2FA
            // hung forever on device (no prompt, no failure, lock
            // stuck). On timeout kill the guest so its operation
            // cannot wedge the next attempt, then release the lock.
            DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self] in
                guard let self, self.signInContinuation != nil else { return }
                self.ext?._kill(9)
                self.sideStorePid = 0
                self.resumeSignIn(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "登录超时（180 秒无响应），请重试；若仍失败，打开内嵌 SideStore 登录"]))
            }
        }
    }

    func resumeSignIn(throwing error: Error?) {
        signInLock.lock()
        let continuation = signInContinuation
        signInContinuation = nil
        signInLock.unlock()
        guard let continuation else { return }
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    func sign(inProgress stage: String) {
        if stage.contains("无头登录入口已进入") || stage.contains("登录核心") || stage.contains("数据库上下文") {
            signInGuestEntered = true
        }
        signInProgressHandler?(stage)
    }

    func requestVerificationCode(withPrompt prompt: String, reply: @escaping (String?) -> Void) {
        signInProgressHandler?("宿主：收到验证码请求，准备弹窗")
        guard let verificationCodeHandler else {
            reply(nil)
            return
        }
        Task {
            reply(await verificationCodeHandler(prompt))
        }
    }

    func requestTwoFactorMethod(withOptions optionsJSON: String, reply: @escaping (String?) -> Void) {
        signInProgressHandler?("宿主：收到接收方式请求（v23 应已自动选择）")
        guard let twoFactorMethodHandler else {
            reply(nil)
            return
        }
        Task {
            reply(await twoFactorMethodHandler(optionsJSON))
        }
    }

    func sign(inFinished error: String?) {
        signInProgressHandler?(error == nil ? "宿主：客人回报登录完成" : "宿主：客人回报登录失败")
        if let error {
            resumeSignIn(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
        } else {
            resumeSignIn(throwing: nil)
        }
    }

    func updateProgress(_ value: Double) {
        progress?.completedUnitCount = Int64(value*100)
    }
    
    func finish(_ error: String?) {
        if let error {
            c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
            c = nil
        } else {
            c?.resume()
            c = nil
        }
    }
    
    func onConnection(_ connection: NSXPCConnection!) {
        connection.remoteObjectInterface = NSXPCInterface(with: RefreshClient.self)
        client = connection.remoteObjectProxy as? RefreshClient
    }
    
    func finishedLaunching() {
        launchContinuation?.resume()
        launchContinuation = nil
    }

    func add(_ request: UNNotificationRequest) {
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("Failed to add SideStore notification: \(error)")
            }
        }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    // Custom v30: signed-apps snapshot (read-only guest query).
    func startFetchSignedApps() async throws -> String {
        if signedAppsContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "已有查询在进行中"])
        }
        try await ensureSideStoreLaunched()
        guard let client else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 未就绪"])
        }
        return try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<String, any Error>) in
            signedAppsContinuation = continuation
            client.fetchSignedApps()
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self, let pending = self.signedAppsContinuation else { return }
                self.signedAppsContinuation = nil
                pending.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "查询已签软件超时"]))
            }
        }
    }

    func signedAppsResult(_ json: String?) {
        guard let continuation = signedAppsContinuation else { return }
        signedAppsContinuation = nil
        if let json {
            continuation.resume(returning: json)
        } else {
            continuation.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 缺少已签查询入口"]))
        }
    }

    // Custom v30: ID-sign install. File must already sit in guest
    // Documents/LCInstallInbox (host copies it there).
    func startInstallIPA(fileName: String, extensionChoice: String,
                         progress: @escaping (Double) -> Void) async throws -> Bool {
        if c != nil || signInContinuation != nil || installContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "已有刷新、登录或安装任务在进行中"])
        }
        try await ensureSideStoreLaunched()
        guard let client else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 未就绪，请打开内嵌 SideStore 安装"])
        }
        installProgressHandler = progress
        defer { installProgressHandler = nil }
        return try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<Bool, any Error>) in
            installContinuation = continuation
            client.installIPA(withFileName: fileName, extensionChoice: extensionChoice)
            DispatchQueue.main.asyncAfter(deadline: .now() + 900) { [weak self] in
                guard let self, let pending = self.installContinuation else { return }
                self.installContinuation = nil
                pending.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "ID 签名安装超时（15 分钟无响应），请打开内嵌 SideStore 查看"]))
            }
        }
    }

    // Custom v31: Anisette node set through guest defaults.
    func startSetAnisetteURL(_ url: String) async throws -> String {
        if anisetteContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "已有节点切换在进行中"])
        }
        try await ensureSideStoreLaunched()
        guard let client else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 未就绪"])
        }
        return try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<String, any Error>) in
            anisetteContinuation = continuation
            client.setAnisetteURL(url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self, let pending = self.anisetteContinuation else { return }
                self.anisetteContinuation = nil
                pending.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "切换节点超时"]))
            }
        }
    }

    func anisetteURLSet(_ url: String?) {
        guard let continuation = anisetteContinuation else { return }
        anisetteContinuation = nil
        if let url, !url.isEmpty {
            continuation.resume(returning: url)
        } else {
            continuation.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 缺少节点设置入口"]))
        }
    }

    func installProgress(_ value: Double) {
        installProgressHandler?(value)
        // Custom v33: at >=98% the IPA is with installd; if the
        // completion callback does not arrive in 90s (installing
        // over the running LC itself: iOS waits for LC to exit),
        // finish as "submitted to system" instead of spinning
        // until the 15-minute timeout.
        if value >= 0.98, installContinuation != nil, installNearDoneWorkItem == nil {
            let item = DispatchWorkItem { [weak self] in
                guard let self, let pending = self.installContinuation else { return }
                self.installContinuation = nil
                self.installNearDoneWorkItem = nil
                pending.resume(returning: true)
            }
            installNearDoneWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 90, execute: item)
        }
    }

    func installFinished(_ error: String?) {
        guard let continuation = installContinuation else { return }
        installContinuation = nil
        installNearDoneWorkItem?.cancel()
        installNearDoneWorkItem = nil
        if let error {
            continuation.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
        } else {
            continuation.resume(returning: false)
        }
    }

    // Custom v32: p12 certificate signing. Files must already sit
    // in guest Documents/LCCertSignInbox (host copies them there);
    // signed output lands in guest Documents/LCCertSignOutbox.
    func startCertSign(optionsJSON: String, progress: @escaping (String) -> Void) async throws -> String {
        if c != nil || signInContinuation != nil || installContinuation != nil || certSignContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "已有刷新、登录、安装或签名任务在进行中"])
        }
        try await ensureSideStoreLaunched()
        guard let client else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 未就绪"])
        }
        certSignProgressHandler = progress
        defer { certSignProgressHandler = nil }
        return try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<String, any Error>) in
            certSignContinuation = continuation
            client.certSign(withOptionsJSON: optionsJSON)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1800) { [weak self] in
                guard let self, let pending = self.certSignContinuation else { return }
                self.certSignContinuation = nil
                pending.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "证书签名超时（30 分钟无响应）"]))
            }
        }
    }

    func certSignProgress(_ stage: String) {
        certSignProgressHandler?(stage)
    }

    func certSignFinished(_ resultJSON: String?) {
        guard let continuation = certSignContinuation else { return }
        certSignContinuation = nil
        if let resultJSON {
            continuation.resume(returning: resultJSON)
        } else {
            continuation.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "内嵌 SideStore 缺少证书签名入口"]))
        }
    }
}
