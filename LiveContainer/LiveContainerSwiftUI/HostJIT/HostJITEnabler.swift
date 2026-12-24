//
//  HostJITEnabler.swift
//  LiveContainerSwiftUI / HostJIT
//
//  Built-in JIT enabler, host-side. This is a thin, typed wrapper around the
//  path that already works today:
//
//      LCAppListView.jitLaunch(...)                       (UI entry)
//        -> LCUtils.askForJIT / NSExtension.spawnStikJIT  (host)
//        -> StikJITHeadlessSpawner.m                      (payload + sandbox
//                                                          tokens + LiveProcess
//                                                          helper spawn)
//        -> StikJITHeadlessMain (main.m)                  (helper process)
//        -> StikJITWrapper (StikJITHeadless.swift)        (StikJIT.xcframework
//                                                          2.0.1: prepareDevice
//                                                          / enableJIT / DDI)
//
//  Nothing here talks to the StikDebug *app*: there is no dependency on
//  Frameworks/StikDebugApp.framework, on the builtinStikDebug guest, or on
//  syncPairingAndDDIForBuiltInStikDebug. The only StikDebug surface kept is
//  the external-app fallback (`stikdebug://enable-jit?...`, then
//  `stikjit://enable-jit?...`) for when the built-in path is unavailable
//  (Performance edition, iOS < 17.4, missing get-task-allow, helper spawn
//  failure) and the user actually has StikDebug installed standalone.
//
//  DDI comes from LCHostDDIManager (downloaded + cached under Application
//  Support) instead of the embedded BundledDDI payload. Until
//  StikJITHeadlessSpawner is rewired to accept the Application Support path
//  (see HostJIT/README.md), `prepareDDI` also bridges the cache into the
//  legacy SideStore/Documents/DMG/DDI location the spawner hardcodes.
//
//  iOS 15 safe. All blocking helper calls run on a global queue, mirroring
//  LCAppListView.jitLaunch(withPID:).
//

import Foundation
import UIKit

struct LCHostJITResult {
    let success: Bool
    /// User-facing message; empty on plain success.
    let message: String
    /// Machine stage, e.g. "ready", "pairing_missing", "external_fallback".
    let stage: String
    let logs: [String]
    let ddiMounted: Bool?
    let txmState: String?
    /// True when success means "handed off to the external StikDebug app",
    /// not "JIT is already enabled".
    let usedExternalFallback: Bool

    static func failure(_ message: String, stage: String) -> LCHostJITResult {
        LCHostJITResult(success: false, message: message, stage: stage,
                        logs: [], ddiMounted: nil, txmState: nil,
                        usedExternalFallback: false)
    }
}

enum LCHostJITEnabler {

    // MARK: Availability

    /// Built-in path compiled in (Ultimate edition) and OS new enough.
    static var isBuiltInAvailable: Bool {
        guard LCEditionInfo.hasBuiltInStikJIT else { return false }
        if #available(iOS 17.4, *) { return true }
        return false
    }

    /// Whether the current JIT-enabler setting should route through the
    /// built-in path. Same policy as LCUtils.shouldUseBuiltInStikJIT, kept
    /// here so callers do not need to reach into LCUtilsExtensions; the
    /// StikDebugBuiltIn case (8) now means "built-in" too — there is no
    /// separate built-in StikDebug guest anymore once StikDebugApp.framework
    /// is removed, and existing users' stored value must keep working.
    @MainActor
    static func shouldUseBuiltIn(for enabler: JITEnablerType) -> Bool {
        LCUtils.shouldUseBuiltInStikJIT(
            for: enabler,
            externalStikDebugInstalled: LCUtils.isExternalStikDebugInstalled())
    }

    @MainActor
    static var isExternalStikDebugInstalled: Bool {
        LCUtils.isExternalStikDebugInstalled()
    }

    // MARK: DDI

    /// Ensures a validated DDI cache exists (downloading if needed) and
    /// bridges it into the legacy spawner location. Call before
    /// prepareDevice / enableJIT / guest launch; cheap when already cached.
    static func prepareDDI(forceRedownload: Bool = false,
                           progress: LCHostDDIManager.ProgressHandler? = nil) async throws -> LCHostDDIStatus {
        let status = try await LCHostDDIManager.shared.ensureDDI(
            forceRedownload: forceRedownload, progress: progress)
        // Bridge off the caller's thread: this copies tens of MB on first run.
        let docPath = LCPath.docPath
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try LCHostDDIManager.shared.installIntoLegacySideStoreDMG(docPath: docPath)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        return status
    }

    // MARK: Preflight (prepareDevice)

    /// Host-side preflight equivalent to the built-in branch of
    /// LCUtils.askForJIT: edition/OS gate, get-task-allow, pairing file,
    /// DDI cache, then StikJIT prepareDevice (reachability + DDI mount)
    /// through the existing helper. Loopback/VPN policy (LocalDevVPN,
    /// cellular airplane shortcut) deliberately stays with the caller —
    /// see LCUtils.askForJIT / LCLocalDevVPNCoordinator.
    static func preflight(ensureDDI: Bool = true,
                          timeout: TimeInterval = 5.0,
                          ddiProgress: LCHostDDIManager.ProgressHandler? = nil) async -> LCHostJITResult {
        if let gate = builtInGateFailure() { return gate }

        guard NSExtension.hasGetTaskAllowEntitlement() else {
            return .failure("当前签名缺少 get-task-allow 权限，无法使用内置 StikJIT。请通过 SideStore 或开发者证书重签。",
                            stage: "missing_get_task_allow")
        }

        let pairing = LCPairingFileManager.inspectStatus()
        guard pairing.isReadyForBuiltInStikJIT else {
            if pairing.exists && pairing.kind == .lockdown {
                return .failure("当前仅检测到旧版 Lockdown 配对文件，内置 StikJIT 2.0.1 需要 RemotePairing (iOS 27) 格式。请前往「设置 -> JIT -> iOS 27 本机无线自配对」免电脑一键生成。",
                                stage: "pairing_lockdown_only")
            }
            return .failure("配对文件无效或缺失：\(pairing.summaryText)。请前往「设置 -> JIT -> iOS 27 本机无线自配对」一键生成，或在「性能与 JIT 中心」导入 RemotePairing 文件。",
                            stage: "pairing_missing")
        }

        if ensureDDI {
            do {
                _ = try await prepareDDI(progress: ddiProgress)
            } catch {
                return .failure("DDI 准备失败：\(error.localizedDescription)",
                                stage: "ddi_download_failed")
            }
        }

        let dict = await runUtilityOperation("prepareDevice", timeout: timeout)
        return result(fromUtilityDict: dict, successStage: "ready")
    }

    /// DDI mount status only (no download, no mount attempt).
    static func checkDDIStatus(timeout: TimeInterval = 5.0) async -> LCHostJITResult {
        if let gate = builtInGateFailure() { return gate }
        let dict = await runUtilityOperation("checkDDI", timeout: timeout)
        return result(fromUtilityDict: dict, successStage: "checked")
    }

    /// Clears the host DDI cache and asks the helper to reset its cached DDI
    /// state (StikJIT.resetCachedDDI + MountMethod removal). The next
    /// preflight re-downloads.
    static func resetDDI() async -> LCHostJITResult {
        do {
            try LCHostDDIManager.shared.clearCache()
        } catch {
            return .failure(error.localizedDescription, stage: "ddi_clear_failed")
        }
        if isBuiltInAvailable {
            let dict = await runUtilityOperation("resetDDI", timeout: 5.0)
            return result(fromUtilityDict: dict, successStage: "reset")
        }
        return LCHostJITResult(success: true, message: "", stage: "reset",
                               logs: [], ddiMounted: false, txmState: nil,
                               usedExternalFallback: false)
    }

    // MARK: Enable JIT for a running PID

    /// Enables JIT on an already-running guest PID through the built-in
    /// helper — the typed equivalent of the built-in branch of
    /// LCAppListView.jitLaunch(withPID:withScript:appName:).
    ///
    /// - Parameters:
    ///   - script: per-app script setting exactly as stored in
    ///     `jitLaunchScriptJs` ("" / "auto" / "/Frameworks/StikJIT.framework/
    ///     universal.js" / base64 / path). Resolution mirrors jitLaunch:
    ///     auto-match via NSExtension.autoStikDebugScript, TXM devices fall
    ///     back to universal.js, otherwise attach-only.
    ///   - scriptCandidates: names to try for auto-matching, in order
    ///     (display name, bundle dir name, bundle id, CFBundleName,
    ///     CFBundleExecutable — same list jitLaunch builds).
    ///   - allowExternalFallback: on built-in failure, hand off to the
    ///     external StikDebug app via stikdebug:// if installed.
    @MainActor
    static func enableJIT(pid: Int,
                          script: String? = nil,
                          appName: String,
                          scriptCandidates: [String] = [],
                          forceScript: Bool? = nil,
                          allowExternalFallback: Bool = true) async -> LCHostJITResult {
        let defaults = LCUtils.appGroupUserDefault
        let resolvedForce = forceScript ?? defaults.bool(forKey: "LCStikJITForceScript")

        if isBuiltInAvailable {
            // Make sure the DDI the helper will mount is the downloaded one.
            // Failure here is not fatal by itself: the helper may still have
            // a usable legacy cache, and its own error is more specific.
            _ = try? await prepareDDI()

            let resolvedScript = resolveScript(script,
                                               appName: appName,
                                               candidates: scriptCandidates)
            let hostScheme = LCUtils.appUrlScheme() ?? "livecontainer"
            let docPath = LCPath.docPath.path
            let errorText: String? = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let err = NSExtension.spawnStikJIT(
                        withHostURLScheme: hostScheme,
                        docPath: docPath,
                        script: resolvedScript,
                        forceScript: resolvedForce,
                        targetPID: pid_t(pid))
                    continuation.resume(returning: err)
                }
            }
            if let errorText = errorText, !errorText.isEmpty {
                if allowExternalFallback,
                   await openExternalStikDebug(pid: pid, script: script) {
                    return LCHostJITResult(
                        success: true,
                        message: "内置 StikJIT 失败（\(errorText)），已转交外置 StikDebug。",
                        stage: "external_fallback", logs: [errorText],
                        ddiMounted: nil, txmState: nil, usedExternalFallback: true)
                }
                return .failure(errorText, stage: "enable_jit_failed")
            }
            return LCHostJITResult(success: true, message: "", stage: "completed",
                                   logs: [], ddiMounted: true, txmState: nil,
                                   usedExternalFallback: false)
        }

        if allowExternalFallback, await openExternalStikDebug(pid: pid, script: script) {
            return LCHostJITResult(success: true, message: "JIT acquisition will continue in StikDebug.",
                                   stage: "external_fallback", logs: [],
                                   ddiMounted: nil, txmState: nil,
                                   usedExternalFallback: true)
        }
        return .failure("当前为 Performance 备用版，未内置 StikJIT，且未检测到外置 StikDebug。请安装 Ultimate 版或外置 StikDebug。",
                        stage: "disabled_in_edition")
    }

    /// Classic-mode guest launch preparation: preflight, then arm the
    /// existing "use built-in StikJIT for next launch" flag the bootstrap
    /// already understands. The caller performs the actual guest launch
    /// (LCSharedUtils.launchToGuestApp(withClassicMode:)) exactly as
    /// LCUtils.askForJIT does today, after its loopback/VPN policy checks.
    static func prepareForGuestLaunch(timeout: TimeInterval = 5.0,
                                      ddiProgress: LCHostDDIManager.ProgressHandler? = nil) async -> LCHostJITResult {
        let result = await preflight(timeout: timeout, ddiProgress: ddiProgress)
        if result.success {
            await MainActor.run {
                UserDefaults.standard.set(true, forKey: "LCUseBuiltInStikJITForNextLaunch")
                LCPerformanceOptimizer.prepareForGuestLaunchIfEnabled()
            }
        }
        return result
    }

    // MARK: External StikDebug fallback (kept, standalone app only)

    /// Opens the external StikDebug app. Prefers `stikdebug://`, falls back
    /// to `stikjit://` (both are in LSApplicationQueriesSchemes). This is the
    /// only remaining StikDebug dependency and it is to the user's separately
    /// installed app — never to an embedded StikDebugApp.framework guest.
    @MainActor
    @discardableResult
    static func openExternalStikDebug(pid: Int? = nil, script: String? = nil) async -> Bool {
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        var query = "bundle-id=\(LCURLQueryEncoder.encodeValue(bundleID))"
        if let pid = pid {
            query += "&pid=\(pid)"
        }
        if let data = LCPerformanceOptimizer.externalJITScriptData(from: script), !data.isEmpty {
            query += "&script-data=\(LCURLQueryEncoder.encodeValue(data))"
        }
        for scheme in ["stikdebug", "stikjit"] {
            guard let url = URL(string: "\(scheme)://enable-jit?\(query)"),
                  UIApplication.shared.canOpenURL(url) else { continue }
            return await UIApplication.shared.open(url)
        }
        return false
    }

    // MARK: Internals

    private static func builtInGateFailure() -> LCHostJITResult? {
        guard LCEditionInfo.hasBuiltInStikJIT else {
            return .failure("当前为 Performance 备用版，未内置 StikJIT。请安装 Ultimate 版或在设置中切换为外置 StikDebug。",
                            stage: "disabled_in_edition")
        }
        guard isBuiltInAvailable else {
            return .failure("内置 StikJIT 需要 iOS 17.4 或更高版本。",
                            stage: "unsupported_ios")
        }
        return nil
    }

    private static func resolveScript(_ script: String?,
                                      appName: String,
                                      candidates: [String]) -> String {
        let raw = script ?? ""
        guard raw == "auto" || raw.isEmpty else { return raw }
        var names = candidates
        if !names.contains(appName) { names.insert(appName, at: 0) }
        for name in names where !name.isEmpty {
            if let matched = NSExtension.autoStikDebugScript(forAppName: name),
               !matched.isEmpty {
                return matched
            }
        }
        // TXM devices need the interactive universal.js loop; non-TXM
        // attach-only is handled inside StikJITWrapper when script is empty.
        // (jitLaunch additionally skips this for the pure StikJITHeadless
        // enabler; callers that care can pass an explicit script.)
        if NSExtension.isTXMDevice() {
            return "/Frameworks/StikJIT.framework/universal.js"
        }
        return ""
    }

    private static func runUtilityOperation(_ operation: String,
                                            timeout: TimeInterval) async -> [String: Any] {
        let docPath = LCPath.docPath.path
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let res = (NSExtension.runStikJITUtilityOperation(
                    operation, docPath: docPath, timeout: timeout) as? [String: Any]) ?? [:]
                continuation.resume(returning: res)
            }
        }
    }

    private static func result(fromUtilityDict dict: [String: Any],
                               successStage: String) -> LCHostJITResult {
        let success = (dict["success"] as? Bool) ?? false
        let logs = (dict["logs"] as? [String]) ?? []
        let stage = (dict["stage"] as? String) ?? (success ? successStage : "failed")
        let reason = (dict["reason"] as? String) ?? (dict["error"] as? String) ?? ""
        return LCHostJITResult(
            success: success,
            message: success ? "" : (reason.isEmpty ? "内置 StikJIT 操作失败（\(stage)）。" : reason),
            stage: stage,
            logs: logs,
            ddiMounted: (dict["ddiMounted"] as? NSNumber)?.boolValue,
            txmState: dict["txmState"] as? String,
            usedExternalFallback: false)
    }
}
