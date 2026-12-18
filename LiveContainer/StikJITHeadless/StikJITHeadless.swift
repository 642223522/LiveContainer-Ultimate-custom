//
//  StikJITHeadless.swift
//  StikJITHeadless
//
//  Upgraded for LiveContainer 3.8.14 Ultimate with StikJIT.xcframework 2.0.1.
//  Runs all synchronous StikJIT operations on a single serial background queue
//  and returns structured, sanitized diagnostics without leaking pairing data.
//

import Foundation
import StikJIT

@available(iOS 17.4, *)
@objc(StikJITWrapper)
public final class StikJITWrapper: NSObject {
    public static let frameworkVersion = "2.0.1"

    /// StikJIT APIs are synchronous and blocking; per StikJIT INTEGRATION.md,
    /// serialize all work on one dedicated background queue.
    private static let serialQueue = DispatchQueue(
        label: "com.kdt.livecontainer.stikjit.serial",
        qos: .userInitiated
    )

    private static func stageName(_ stage: StikJIT.PreparationStage) -> String {
        switch stage {
        case .checkingReachability:
            return "checking_reachability"
        case .checkingDDI:
            return "checking_ddi"
        case .downloadingDDI(let fraction, let status):
            let pct = Int((fraction * 100.0).rounded())
            return "downloading_ddi (\(pct)%: \(status))"
        case .mountingDDI(let fraction):
            let pct = Int((fraction * 100.0).rounded())
            return "mounting_ddi (\(pct)%)"
        case .verifyingDDI:
            return "verifying_ddi"
        case .ready:
            return "ready"
        }
    }

    private static func txmStateString(_ value: Bool?) -> String {
        guard let value else { return "unknown" }
        return value ? "present" : "not_present"
    }

    private static func sanitizeLogLine(_ line: String) -> String {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count > 240 {
            s = String(s.prefix(240)) + "..."
        }
        // Guard against accidental PEM/base64 certificate dumps in third-party logs
        if s.contains("BEGIN CERTIFICATE") || s.contains("BEGIN PRIVATE KEY") || s.contains("HostPrivateKey") {
            return "[redacted sensitive line]"
        }
        return s
    }

    /// Attach-and-detach script for standard JIT apps (no TXM brk loop needed),
    /// matching StikDebug's behavior when no custom script is assigned.
    private static let attachOnlyScriptBase64: String = {
        let js = """
        const pid = get_pid();
        log(`pid = ${pid}`);
        const attachResponse = send_command(`vAttach;${pid.toString(16)}`);
        log(`attach_response = ${attachResponse}`);
        if (!attachResponse || attachResponse.startsWith('E')) {
            try { send_command('D'); } catch (_) {}
            throw new Error(`vAttach failed: ${attachResponse || 'empty response'}`);
        }
        const detachResponse = send_command('D');
        log(`detach_response = ${detachResponse}`);
        """
        return Data(js.utf8).base64EncodedString()
    }()

    private static func postAttachedNotification(for pid: Int32) {
        let name = CFNotificationName("com.kdt.livecontainer.stikjit.attached.\(pid)" as CFString)
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name, nil, nil, true)
    }

    private static func wrapInteractiveScriptSource(_ rawSource: String, hasTXM: Bool) -> StikJIT.Script {
        var body = rawSource
        if body.hasPrefix("\u{FEFF}") {
            body.removeFirst()
        }
        let hasTXMJS = hasTXM ? "true" : "false"
        let shim = """
        if (typeof hasTXM !== 'function') {
            globalThis.hasTXM = function() { return \(hasTXMJS); };
        }
        if (typeof resume_app !== 'function') {
            globalThis.resume_app = function() { return "OK"; };
        }
        if (typeof take_screenshot !== 'function') {
            globalThis.take_screenshot = function() { return ""; };
        }
        (function() {
            const __lcOrigSend = send_command;
            const __lcOrigPrepare = (typeof prepare_memory_region === 'function') ? prepare_memory_region : null;
            let __lcAttachedNotified = false;
            let __lcSawVAttach = false;
            if (__lcOrigPrepare) {
                globalThis.prepare_memory_region = function(addr, len) {
                    const a = (typeof addr === 'bigint') ? Number(addr) : addr;
                    const l = (typeof len === 'bigint') ? Number(len) : len;
                    const res = __lcOrigPrepare(a, l);
                    if (typeof res !== 'string' || res.length === 0) {
                        throw new Error('prepare_memory_region returned empty response');
                    }
                    return res;
                };
            }
            globalThis.send_command = function(cmd) {
                const res = __lcOrigSend(cmd);
                if (typeof cmd === 'string') {
                    const __trimmedCmd = cmd.trim();
                    const __lowerCmd = __trimmedCmd.toLowerCase();
                    if (__lowerCmd.indexOf('vattach;') === 0) {
                        __lcSawVAttach = true;
                        if (typeof res !== 'string' || res.length === 0 || /^E[0-9a-fA-F]{2}(?:[;,].*)?$/.test(res)) {
                            throw new Error('vAttach failed: ' + (res || 'empty response'));
                        }
                        if (!__lcAttachedNotified) {
                            __lcAttachedNotified = true;
                            log('__LC_ATTACHED_OK__');
                        }
                    } else if (__trimmedCmd === 'c' || __lowerCmd.indexOf('vcont;') === 0) {
                        if (!__lcAttachedNotified && !__lcSawVAttach) {
                            __lcAttachedNotified = true;
                            log('__LC_ATTACHED_OK__');
                        }
                        if (typeof res !== 'string' || res.length === 0) {
                            throw new Error('Debug connection closed on ' + __trimmedCmd);
                        }
                        if (/^[WX][0-9a-fA-F]{2}/.test(res)) {
                            log('Target exited: ' + res);
                            throw new Error('Target process exited (' + res + ')');
                        }
                        if (/^E[0-9a-fA-F]{2}(?:[;,].*)?$/.test(res)) {
                            throw new Error('Debugserver error on ' + __trimmedCmd + ': ' + res);
                        }
                    }
                }
                return res;
            };
        })();

        """
        let combined = shim + body
        return .customBase64(Data(combined.utf8).base64EncodedString())
    }

    private final class InteractiveTraceRecorder {
        private let defaults: UserDefaults?
        private let pid: Int32
        private let scriptLabel: String
        private let hasTXM: Bool
        private let startedAt: Int64
        private var status: String = "starting"
        private var signalCount: Int = 0
        private var brkCount: Int = 0
        private var blessedCount: Int = 0
        private var lastError: String = ""
        private var logs: [String] = []
        private var lastFlushTime: CFAbsoluteTime = 0

        init(appGroupID: String?, pid: Int32, scriptLabel: String, hasTXM: Bool) {
            if let gid = appGroupID, !gid.isEmpty, gid != "Unknown" {
                self.defaults = UserDefaults(suiteName: gid)
            } else {
                self.defaults = nil
            }
            self.pid = pid
            self.scriptLabel = scriptLabel
            self.hasTXM = hasTXM
            self.startedAt = Int64(Date().timeIntervalSince1970)
            flush(force: true)
        }

        func record(line: String, important: Bool = false) {
            let clean = StikJITWrapper.sanitizeLogLine(line)
            guard !clean.isEmpty else { return }
            let lower = clean.lowercased()
            var isKeyEvent = important
            if lower.hasPrefix("handling signal") || lower.hasPrefix("handling breakpoint") {
                signalCount += 1
                isKeyEvent = true
            } else if lower.contains("brk immediate:") {
                brkCount += 1
                isKeyEvent = true
            } else if lower.contains("blessed ") || lower.contains("preparejitpageresponse") || lower.contains("allocated jit page") {
                if lower.contains("blessed ") {
                    blessedCount += 1
                }
                isKeyEvent = true
            } else if lower.contains("attach_response")
                || lower.contains("error")
                || lower.contains("failed")
                || lower.contains("skipping")
                || lower.contains("continuing with signal")
                || lower.contains("invoking command")
                || lower.contains("unknown command")
                || lower.contains("target exited")
                || lower.contains("putx0response") {
                isKeyEvent = true
            }
            if logs.count >= 25 {
                logs.removeFirst()
            }
            logs.append(clean)
            flush(force: isKeyEvent)
        }

        func setStatus(_ newStatus: String, error: String = "") {
            status = newStatus
            if !error.isEmpty {
                lastError = StikJITWrapper.sanitizeLogLine(error)
            }
            flush(force: true)
        }

        private func flush(force: Bool) {
            guard let defaults else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if !force && (now - lastFlushTime) < 0.2 {
                return
            }
            lastFlushTime = now
            defaults.set([
                "pid": Int(pid),
                "status": status,
                "script": scriptLabel,
                "hasTXM": hasTXM,
                "startedAt": startedAt,
                "updatedAt": Int64(Date().timeIntervalSince1970),
                "signalCount": signalCount,
                "brkCount": brkCount,
                "blessedCount": blessedCount,
                "lastError": lastError,
                "logs": logs,
            ] as [String: Any], forKey: "LCUltimateInteractiveJITTrace")
            defaults.synchronize()
        }
    }

    private static func resolveScript(_ scriptJs: String?, forceScript: Bool, hasTXM: Bool) -> (script: StikJIT.Script, isInteractive: Bool) {
        let raw = scriptJs?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty {
            if forceScript {
                if let src = resolveBundledScriptSource(named: "universal.js") {
                    return (wrapInteractiveScriptSource(src, hasTXM: hasTXM), true)
                }
                return (.universal, true)
            }
            return (.customBase64(attachOnlyScriptBase64), false)
        }
        switch raw.lowercased() {
        case "/frameworks/stikjit.framework/universal.js", "universal.js", "universal":
            if let src = resolveBundledScriptSource(named: "universal.js") {
                return (wrapInteractiveScriptSource(src, hasTXM: hasTXM), true)
            }
            return (.universal, true)
        case "/frameworks/stikjit.framework/legacy.js", "legacy.js", "legacy":
            if let src = resolveBundledScriptSource(named: "legacy.js") {
                return (wrapInteractiveScriptSource(src, hasTXM: hasTXM), true)
            }
            return (.legacy, true)
        case "/geode.js", "geode.js", "geode", "/frameworks/stikdebugapp.framework/geode.js":
            if let src = resolveBundledScriptSource(named: "Geode.js") {
                return (wrapInteractiveScriptSource(src, hasTXM: hasTXM), true)
            }
            return (.universal, true)
        case "/macios.js", "macios.js", "macios", "/frameworks/stikdebugapp.framework/macios.js":
            if let src = resolveBundledScriptSource(named: "maciOS.js") {
                return (wrapInteractiveScriptSource(src, hasTXM: hasTXM), true)
            }
            return (.universal, true)
        default:
            if raw.hasPrefix("/"), FileManager.default.fileExists(atPath: raw),
               let src = try? String(contentsOfFile: raw, encoding: .utf8), !src.isEmpty {
                return (wrapInteractiveScriptSource(src, hasTXM: hasTXM), true)
            }
            if let decodedData = Data(base64Encoded: raw, options: .ignoreUnknownCharacters),
               let src = String(data: decodedData, encoding: .utf8), !src.isEmpty {
                return (wrapInteractiveScriptSource(src, hasTXM: hasTXM), true)
            }
            return (.customBase64(raw), true)
        }
    }

    private static func resolveBundledScriptSource(named fileName: String) -> String? {
        let fm = FileManager.default
        let baseURL = Bundle.main.bundleURL
        let candidates = [
            baseURL.appendingPathComponent(fileName),
            baseURL.appendingPathComponent("../../\(fileName)").standardizedFileURL,
            baseURL.appendingPathComponent("../../Frameworks/StikJIT.framework/\(fileName)").standardizedFileURL,
            baseURL.appendingPathComponent("Frameworks/StikJIT.framework/\(fileName)"),
            baseURL.appendingPathComponent("../../Frameworks/StikDebugApp.framework/\(fileName)").standardizedFileURL,
            baseURL.appendingPathComponent("Frameworks/StikDebugApp.framework/\(fileName)"),
        ]
        for url in candidates where fm.fileExists(atPath: url.path) {
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private static func cachedDDISummary(at paths: DDIPaths) -> [String: Any] {
        let fm = FileManager.default
        let fiveFiles = [
            paths.imagePath,
            paths.trustcachePath,
            paths.manifestPath,
            paths.cryptexInfoPath,
            paths.rootHashPath,
        ]
        let present = fiveFiles.filter { fm.fileExists(atPath: $0) }
        return [
            "cachedCount": present.count,
            "hasPersonalized3": fm.fileExists(atPath: paths.imagePath)
                && fm.fileExists(atPath: paths.trustcachePath)
                && fm.fileExists(atPath: paths.manifestPath),
            "hasCryptex5": present.count == 5,
        ]
    }

    @objc(enableJITWith:timeout:pairingFile:ddiPath:scriptJs:forceScript:appGroupID:)
    public static func enableJIT(
        with pid: Int32,
        timeout: TimeInterval,
        pairingFile: URL,
        ddiPath: URL,
        scriptJs: String?,
        forceScript: Bool,
        appGroupID: String?
    ) -> NSDictionary {
        return serialQueue.sync {
            let ddiPaths = DDIPaths.default(in: ddiPath)
            let effectiveTimeout = timeout > 0 ? timeout : 5.0
            let config = StikJIT.Configuration(connectionTimeout: effectiveTimeout)

            var lastStage = "init"
            var logs: [String] = []
            var didNotifyAttach = false
            let appendLog: (String) -> Void = { msg in
                let clean = sanitizeLogLine(msg)
                guard !clean.isEmpty else { return }
                if logs.count >= 40 {
                    logs.removeFirst()
                }
                logs.append(clean)
            }

            let trimmedInput = scriptJs?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let wantsInteractive = !trimmedInput.isEmpty || forceScript
            var resolvedTXM: Bool
            if let knownTXM = StikJIT.isTXMPresent {
                resolvedTXM = knownTXM
            } else if wantsInteractive {
                // Resolve real TXM/SPTM presence before wrapping interactive scripts so universal.js / legacy.js
                // never receive a false hasTXM() == false on iOS 26/27 TXM devices in a fresh LiveProcess.
                let readiness = StikJIT.prepareDevice(
                    pairingFile: pairingFile,
                    paths: ddiPaths,
                    configuration: config
                ) { stage in
                    let name = stageName(stage)
                    lastStage = name
                    appendLog("[stage] \(name)")
                }
                switch readiness {
                case .ready(let secState):
                    let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
                    resolvedTXM = secState.isTXMPresent ?? StikJIT.isTXMPresent ?? (osMajor >= 26)
                case .unreachable(let reason):
                    appendLog("[error] \(reason)")
                    return [
                        "success": false,
                        "error": reason,
                        "stage": lastStage,
                        "scriptMode": "interactive_script",
                        "txmState": txmStateString(StikJIT.isTXMPresent),
                        "ddiMounted": false,
                        "ddiCache": cachedDDISummary(at: ddiPaths),
                        "version": frameworkVersion,
                        "logs": logs,
                    ]
                case .preparationFailed(let reason):
                    appendLog("[error] \(reason)")
                    return [
                        "success": false,
                        "error": reason,
                        "stage": lastStage,
                        "scriptMode": "interactive_script",
                        "txmState": txmStateString(StikJIT.isTXMPresent),
                        "ddiMounted": false,
                        "ddiCache": cachedDDISummary(at: ddiPaths),
                        "version": frameworkVersion,
                        "logs": logs,
                    ]
                }
            } else {
                let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
                resolvedTXM = osMajor >= 26
            }

            let resolved = resolveScript(scriptJs, forceScript: forceScript, hasTXM: resolvedTXM)
            let scriptLabel = trimmedInput.count > 64 ? "b64(\(trimmedInput.count))" : (trimmedInput.isEmpty ? (resolved.isInteractive ? "universal.js" : "attach_only") : trimmedInput)
            let trace = resolved.isInteractive ? InteractiveTraceRecorder(appGroupID: appGroupID, pid: pid, scriptLabel: scriptLabel, hasTXM: resolvedTXM) : nil

            do {
                try StikJIT.enableJIT(
                    targetPID: pid,
                    pairingFile: pairingFile,
                    ddiPaths: ddiPaths,
                    configuration: config,
                    script: resolved.script,
                    forceScript: resolved.isInteractive ? true : false,
                    preparationProgress: { stage in
                        let name = stageName(stage)
                        lastStage = name
                        appendLog("[stage] \(name)")
                        trace?.record(line: "[stage] \(name)")
                    },
                    progress: { line in
                        if resolved.isInteractive && !didNotifyAttach {
                            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                            let lower = trimmed.lowercased()
                            let isAttachSignal = (trimmed == "__LC_ATTACHED_OK__")
                                || (trimmed.hasPrefix("attach_response = ")
                                    && !trimmed.hasPrefix("attach_response = E")
                                    && trimmed != "attach_response =")
                                || lower.contains("attached to pid")
                                || lower.contains("waiting for brk")
                                || lower.contains("waiting for breakpoint")
                            if isAttachSignal {
                                didNotifyAttach = true
                                trace?.setStatus("attached_running")
                                postAttachedNotification(for: pid)
                                if trimmed == "__LC_ATTACHED_OK__" {
                                    return
                                }
                            }
                        }
                        appendLog(line)
                        trace?.record(line: line)
                    }
                )
                trace?.setStatus("completed")
                return [
                    "success": true,
                    "error": "",
                    "stage": "completed",
                    "scriptMode": resolved.isInteractive ? "interactive_script" : "attach_only",
                    "txmState": txmStateString(StikJIT.isTXMPresent),
                    "ddiMounted": true,
                    "ddiCache": cachedDDISummary(at: ddiPaths),
                    "version": frameworkVersion,
                    "logs": logs,
                ]
            } catch {
                let errDesc = error.localizedDescription
                appendLog("[error] \(errDesc)")
                trace?.record(line: "[error] \(errDesc)", important: true)
                trace?.setStatus("error", error: errDesc)
                return [
                    "success": false,
                    "error": errDesc,
                    "stage": lastStage,
                    "scriptMode": resolved.isInteractive ? "interactive_script" : "attach_only",
                    "txmState": txmStateString(StikJIT.isTXMPresent),
                    "ddiMounted": false,
                    "ddiCache": cachedDDISummary(at: ddiPaths),
                    "version": frameworkVersion,
                    "logs": logs,
                ]
            }
        }
    }

    @objc(prepareDeviceWithTimeout:pairingFile:ddiPath:)
    public static func prepareDevice(
        timeout: TimeInterval,
        pairingFile: URL,
        ddiPath: URL
    ) -> NSDictionary {
        return serialQueue.sync {
            let ddiPaths = DDIPaths.default(in: ddiPath)
            let effectiveTimeout = timeout > 0 ? timeout : 5.0
            let config = StikJIT.Configuration(connectionTimeout: effectiveTimeout)

            var lastStage = "init"
            var logs: [String] = []
            let readiness = StikJIT.prepareDevice(
                pairingFile: pairingFile,
                paths: ddiPaths,
                configuration: config
            ) { stage in
                let name = stageName(stage)
                lastStage = name
                if logs.count >= 40 { logs.removeFirst() }
                logs.append("[stage] \(name)")
            }

            switch readiness {
            case .ready(let secState):
                return [
                    "success": true,
                    "readiness": "ready",
                    "reason": "",
                    "stage": "ready",
                    "txmState": txmStateString(secState.isTXMPresent ?? StikJIT.isTXMPresent),
                    "ddiMounted": true,
                    "ddiCache": cachedDDISummary(at: ddiPaths),
                    "version": frameworkVersion,
                    "logs": logs,
                ]
            case .unreachable(let reason):
                return [
                    "success": false,
                    "readiness": "unreachable",
                    "reason": reason,
                    "error": reason,
                    "stage": lastStage,
                    "txmState": txmStateString(StikJIT.isTXMPresent),
                    "ddiMounted": false,
                    "ddiCache": cachedDDISummary(at: ddiPaths),
                    "version": frameworkVersion,
                    "logs": logs,
                ]
            case .preparationFailed(let reason):
                return [
                    "success": false,
                    "readiness": "failed",
                    "reason": reason,
                    "error": reason,
                    "stage": lastStage,
                    "txmState": txmStateString(StikJIT.isTXMPresent),
                    "ddiMounted": false,
                    "ddiCache": cachedDDISummary(at: ddiPaths),
                    "version": frameworkVersion,
                    "logs": logs,
                ]
            }
        }
    }

    @objc(checkDDIStatusWithTimeout:pairingFile:ddiPath:)
    public static func checkDDIStatus(
        timeout: TimeInterval,
        pairingFile: URL,
        ddiPath: URL
    ) -> NSDictionary {
        return serialQueue.sync {
            let ddiPaths = DDIPaths.default(in: ddiPath)
            let effectiveTimeout = timeout > 0 ? timeout : 5.0
            let config = StikJIT.Configuration(connectionTimeout: effectiveTimeout)
            let cache = cachedDDISummary(at: ddiPaths)
            do {
                let mounted = try StikJIT.isDDIMounted(pairingFile: pairingFile, configuration: config)
                return [
                    "success": true,
                    "ddiMounted": mounted,
                    "ddiCache": cache,
                    "txmState": txmStateString(StikJIT.isTXMPresent),
                    "version": frameworkVersion,
                    "error": "",
                ]
            } catch {
                return [
                    "success": false,
                    "ddiMounted": false,
                    "ddiCache": cache,
                    "txmState": txmStateString(StikJIT.isTXMPresent),
                    "version": frameworkVersion,
                    "error": error.localizedDescription,
                ]
            }
        }
    }

    @objc(resetCachedDDIWithDdiPath:)
    public static func resetCachedDDI(ddiPath: URL) -> NSDictionary {
        return serialQueue.sync {
            let ddiPaths = DDIPaths.default(in: ddiPath)
            do {
                try StikJIT.resetCachedDDI(at: ddiPaths)
                let markerURL = URL(fileURLWithPath: ddiPaths.manifestPath)
                    .deletingLastPathComponent()
                    .appendingPathComponent("MountMethod")
                if FileManager.default.fileExists(atPath: markerURL.path) {
                    try? FileManager.default.removeItem(at: markerURL)
                }
                return [
                    "success": true,
                    "error": "",
                    "ddiCache": cachedDDISummary(at: ddiPaths),
                    "version": frameworkVersion,
                ]
            } catch {
                return [
                    "success": false,
                    "error": error.localizedDescription,
                    "ddiCache": cachedDDISummary(at: ddiPaths),
                    "version": frameworkVersion,
                ]
            }
        }
    }

    private final class OnlineDownloadBox: @unchecked Sendable {
        let lock = NSLock()
        var error: Error?
        var logs: [String] = []
        func append(_ line: String) {
            lock.lock()
            defer { lock.unlock() }
            if logs.count >= 40 { logs.removeFirst() }
            logs.append(line)
        }
    }

    @objc(downloadDDIWithDdiPath:forceRedownload:)
    public static func downloadDDI(ddiPath: URL, forceRedownload: Bool) -> NSDictionary {
        return serialQueue.sync {
            let ddiPaths = DDIPaths.default(in: ddiPath)
            let box = OnlineDownloadBox()
            let sem = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                defer { sem.signal() }
                do {
                    if forceRedownload {
                        try? StikJIT.resetCachedDDI(at: ddiPaths)
                        try await DeveloperDiskImageService.shared.download(to: ddiPaths) { fraction, status in
                            let pct = Int((fraction * 100.0).rounded())
                            box.append("[download] \(pct)%: \(status)")
                        }
                    } else {
                        try await DeveloperDiskImageService.shared.downloadIfNeeded(to: ddiPaths) { fraction, status in
                            let pct = Int((fraction * 100.0).rounded())
                            box.append("[download] \(pct)%: \(status)")
                        }
                    }
                    let osVer = ProcessInfo.processInfo.operatingSystemVersion
                    let usesCryptex = osVer.majorVersion > 26 || (osVer.majorVersion == 26 && osVer.minorVersion >= 4)
                    let markerURL = URL(fileURLWithPath: ddiPaths.manifestPath)
                        .deletingLastPathComponent()
                        .appendingPathComponent("MountMethod")
                    try? (usesCryptex ? "cryptex" : "personalized").write(to: markerURL, atomically: true, encoding: .utf8)
                } catch {
                    box.lock.lock()
                    box.error = error
                    box.lock.unlock()
                    box.append("[error] \(error.localizedDescription)")
                }
            }
            sem.wait()

            box.lock.lock()
            let err = box.error
            let logs = box.logs
            box.lock.unlock()

            if let err {
                return [
                    "success": false,
                    "error": err.localizedDescription,
                    "stage": "downloading_ddi",
                    "ddiCache": cachedDDISummary(at: ddiPaths),
                    "version": frameworkVersion,
                    "logs": logs,
                ]
            }
            return [
                "success": true,
                "error": "",
                "stage": "downloaded_ddi",
                "ddiCache": cachedDDISummary(at: ddiPaths),
                "version": frameworkVersion,
                "logs": logs,
            ]
        }
    }
}
