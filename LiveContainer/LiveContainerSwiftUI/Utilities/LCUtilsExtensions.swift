//
//  LCUtilsExtensions.swift
//  LiveContainer
//
//  Created by s s on 2026/3/20.
//

import LocalAuthentication

extension LCUtils {
    public static let appGroupUserDefault = UserDefaults.init(suiteName: LCSharedUtils.appGroupID()) ?? UserDefaults.standard
    
    public static func signTweaks(tweakFolderUrl: URL, force : Bool = false, progressHandler : ((Progress) -> Void)? = nil) async throws {
        guard LCSharedUtils.certificatePassword() != nil else {
            return
        }
        let fm = FileManager.default
        // a disabled folder is renamed to .disabled; skip it, it gets signed again once re-enabled
        if !fm.fileExists(atPath: tweakFolderUrl.path) {
            let disabledUrl = tweakFolderUrl.deletingLastPathComponent().appendingPathComponent(tweakFolderUrl.lastPathComponent + ".disabled")
            if fm.fileExists(atPath: disabledUrl.path) {
                return
            }
        }
        var isFolder :ObjCBool = false
        if(fm.fileExists(atPath: tweakFolderUrl.path, isDirectory: &isFolder) && !isFolder.boolValue) {
            return
        }
        
        // check if re-sign is needed
        // if signature is invalid, we need to re-sign. dylib and framework's main binary are supported
        let fileURLs = try fm.contentsOfDirectory(at: tweakFolderUrl, includingPropertiesForKeys: nil)

        var filesToSign: [URL] = []
        
        for fileURL in fileURLs {
            var fileURL = fileURL
            let attributes = try fm.attributesOfItem(atPath: fileURL.path)
            let fileType = attributes[.type] as? FileAttributeType
            if(fileType != FileAttributeType.typeDirectory && fileType != FileAttributeType.typeRegular) {
                continue
            }
            let name = fileURL.lastPathComponent
            let baseName = name.hasSuffix(".disabled") ? String(name.dropLast(".disabled".count)) : name
            if(fileType == FileAttributeType.typeDirectory) {
                if(!baseName.hasSuffix(".framework")) {
                    continue
                }
                guard let frameworkBundle = Bundle(url: fileURL), let executableURL = frameworkBundle.executableURL else {
                    continue
                }
                fileURL = executableURL
            } else if (fileType == FileAttributeType.typeRegular && !baseName.hasSuffix(".dylib")) {
                continue
            }

            if !force, checkCodeSignature((fileURL.path as NSString).utf8String) {
                continue;
            }
            
            filesToSign.append(fileURL)
        }
        
        if filesToSign.isEmpty {
            return
        }
        
        for fileURL in filesToSign {
            LCPatchAppBundleFixupARM64eSlice(fileURL)
        }
        
        try await withUnsafeThrowingContinuation({ c in
            let progress = signFiles(with: filesToSign) { success, error in
                if(success) {
                    c.resume()
                    return
                }
                
                guard let error else {
                    c.resume()
                    return
                }
                c.resume(throwing: error)
            }
            if let progress {
                progressHandler?(progress)
            }
        })
    }
        
    private static func authenticateUser(completion: @escaping (Bool, Error?) -> Void) {
        // Create a context for authentication
        let context = LAContext()
        var error: NSError?

        // Check if the device supports biometric authentication
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            // Determine the reason for the authentication request
            let reason = "lc.utils.requireAuthentication".loc

            // Evaluate the authentication policy
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, evaluationError in
                DispatchQueue.main.async {
                    if success {
                        // Authentication successful
                        completion(true, nil)
                    } else {
                        if let evaluationError = evaluationError as? LAError, evaluationError.code == LAError.userCancel || evaluationError.code == LAError.appCancel {
                            completion(false, nil)
                        } else {
                            // Authentication failed
                            completion(false, evaluationError)
                        }

                    }
                }
            }
        } else {
            // Biometric authentication is not available
            DispatchQueue.main.async {
                if let evaluationError = error as? LAError, evaluationError.code == LAError.passcodeNotSet {
                    // No passcode set, we also define this as successful Authentication
                    completion(true, nil)
                } else {
                    completion(false, error)
                }

            }
        }
    }
    
    public static func authenticateUser() async throws -> Bool {
        if DataManager.shared.model.isHiddenAppUnlocked {
            return true
        }
        
        var success = false
        var error : Error? = nil
        await withUnsafeContinuation { c in
            LCUtils.authenticateUser { success1, error1 in
                success = success1
                error = error1
                c.resume()
            }
        }
        if let error = error {
            throw error
        }
        if !success {
            return false
        }
        DispatchQueue.main.async {
            DataManager.shared.model.isHiddenAppUnlocked = true
        }
        return true
    }
    
    public static func getStoreName() -> String {
        switch LCUtils.store() {
        case .AltStore:
            return "AltStore"
        case .SideStore:
            return "SideStore"
        case .ADP:
            return "ADP"
        default:
            return "Unknown Store"
        }
    }
    
    public static func removeAppKeychain(dataUUID label: String) {
        [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity].forEach {
          let status = SecItemDelete([
            kSecClass as String: $0,
            "alis": label,
          ] as CFDictionary)
          if status != errSecSuccess && status != errSecItemNotFound {
              //Error while removing class $0
              NSLog("[LC] Failed to find keychain items: \(status)")
          }
        }
    }
    
    public static func forEachInstalledLC(isFree: Bool, block: (String, inout Bool) -> Void) {
        for scheme in LCSharedUtils.lcUrlSchemes() {
            if scheme == UserDefaults.lcAppUrlScheme() {
                continue
            }
            
            // Check if the app is installed
            guard let url = URL(string: "\(scheme)://"),
                  UIApplication.shared.canOpenURL(url) else {
                continue
            }
            
            // Check shared utility logic
            if isFree && LCSharedUtils.isLCScheme(inUse: scheme) {
                continue
            }
            
            var shouldBreak = false
            block(scheme, &shouldBreak)
            
            if shouldBreak {
                break
            }
        }
    }
    
    @MainActor
    public static func isExternalStikDebugInstalled() -> Bool {
        for scheme in ["stikdebug://", "stikjit://"] {
            if let url = URL(string: scheme), LCSharedUtils.isExternalAppAvailable(for: url) {
                return true
            }
        }
        return false
    }

    static func shouldUseBuiltInStikJIT(for enabler: JITEnablerType, externalStikDebugInstalled: Bool) -> Bool {
        if enabler == .StikJITHeadless || enabler == .StikDebugBuiltIn {
            return true
        }
        if LCEditionInfo.hasBuiltInStikJIT && (enabler == .StikJIT || enabler == .StikJITLC) && !externalStikDebugInstalled {
            return true
        }
        return false
    }

    public static func askForJIT(withScript script: String? = nil, appName: String? = nil, classicMode: UInt = 0, onServerMessage: ((String) -> Void)? = nil) async -> Bool {
        // if LiveContainer is installed by TrollStore
        let tsPath = "\(Bundle.main.bundlePath)/../_TrollStore"
        if (access((tsPath as NSString).utf8String, 0) == 0) {
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            return true
        }
        
        guard let groupUserDefaults = UserDefaults(suiteName: LCSharedUtils.appGroupID()) else {
            return false
        }
        let rawJITEnabler = groupUserDefaults.object(forKey: "LCJITEnablerType") != nil
            ? groupUserDefaults.integer(forKey: "LCJITEnablerType")
            : LCEditionInfo.defaultJITEnabler.rawValue
        guard let jitEnabler = JITEnablerType(rawValue: rawJITEnabler) else {
            return false
        }

        let externalScript = LCPerformanceOptimizer.externalJITScriptData(from: script)
        let externalStikDebugInstalled = await MainActor.run { isExternalStikDebugInstalled() }

        if shouldUseBuiltInStikJIT(for: jitEnabler, externalStikDebugInstalled: externalStikDebugInstalled) {
            await MainActor.run {
                LCLocalDevVPNCoordinator.shared.clearPendingLaunch()
            }
            guard LCEditionInfo.hasBuiltInStikJIT else {
                onServerMessage?("当前为 Performance 备用版，未内置 StikJIT。请安装 Ultimate 版或在设置中切换为外置 StikDebug。")
                return false
            }
            guard NSExtension.hasGetTaskAllowEntitlement() else {
                onServerMessage?("当前签名缺少 get-task-allow 权限，无法使用内置 StikJIT。请通过 SideStore 或开发者证书重签。")
                return false
            }
            let pairingStatus = LCPairingFileManager.inspectStatus()
            guard pairingStatus.isReadyForBuiltInStikJIT else {
                if pairingStatus.exists && pairingStatus.kind == .lockdown {
                    onServerMessage?("当前仅检测到旧版 Lockdown 配对文件，内置 StikJIT 2.0.1 需要 RemotePairing (iOS 27) 格式。请前往「设置 -> JIT -> iOS 27 本机无线自配对」免电脑一键生成。")
                } else {
                    onServerMessage?("配对文件无效或缺失：\(pairingStatus.summaryText)。请前往「设置 -> JIT -> iOS 27 本机无线自配对」一键生成，或在「性能与 JIT 中心」导入 RemotePairing 文件。")
                }
                return false
            }
            let policy = LCLoopbackPolicy.current
            let probe = await LCLocalDevVPNCoordinator.probeLoopbackAsync()
            let needLocalDevVPN: Bool
            switch policy {
            case .autoLoopbackFirst:
                needLocalDevVPN = !probe.isReachable
            case .proxyLoopbackOnly:
                needLocalDevVPN = false
            case .localDevVPNOnly:
                needLocalDevVPN = !probe.isLocalDevVPN
            }
            if needLocalDevVPN {
                if probe.isCellularOnly && LCCellularJITSettings.isAutoAirplaneEnabled {
                    let openedShortcut = await MainActor.run {
                        LCLocalDevVPNCoordinator.shared.requestRunCellularAirplaneShortcut(resumeClassicMode: classicMode)
                    }
                    if openedShortcut {
                        onServerMessage?("检测到当前为纯移动流量（无 Wi-Fi），正在调用快捷指令「\(LCCellularJITSettings.shortcutName)」自动切飞行模式并连接回环，回调后将立即启动游戏...")
                        return true
                    }
                }
                let openedVPN = await MainActor.run {
                    LCLocalDevVPNCoordinator.shared.requestConnectLocalDevVPN(resumeClassicMode: classicMode)
                }
                if openedVPN {
                    if probe.isCellularOnly {
                        onServerMessage?("检测到当前为纯移动流量（无 Wi-Fi），已拉起 LocalDevVPN；若流量下握手失败，可下拉控制中心短暂开启飞行模式，或在「性能与 JIT 中心」开启「流量自动飞行模式开 JIT（快捷指令联动）」。")
                    } else {
                        onServerMessage?("未检测到可用的 10.7.0.1 本地回环，正在调用 LocalDevVPN 兜底连接，返回后将立即启动游戏（无固定等待）...")
                    }
                    return true
                }
                onServerMessage?("未检测到可用的 10.7.0.1 本地回环（\(probe.summaryText)），且未安装 LocalDevVPN。请在代理软件中开启 10.7.0.1 本地回环，或安装并连接 LocalDevVPN 后重试。")
                return false
            }
            if policy == .proxyLoopbackOnly && !probe.isReachable {
                onServerMessage?("当前为「仅代理本地回环」模式，实测 \(probe.summaryText)，仍按策略直接尝试连接（未切换 VPN）...")
            }
            // Preflight DDI / RSD reachability in foreground UI before restarting LiveContainer into the game.
            let docPath = LCPath.docPath.path
            let preflight = await withCheckedContinuation { (continuation: CheckedContinuation<[String: Any], Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    let res = (NSExtension.runStikJITUtilityOperation("prepareDevice", docPath: docPath, timeout: 5.0) as? [String: Any]) ?? [:]
                    continuation.resume(returning: res)
                }
            }
            let ready = (preflight["success"] as? Bool) ?? false
            if !ready {
                let reason = (preflight["reason"] as? String) ?? (preflight["error"] as? String) ?? "未知原因"
                onServerMessage?("内置 StikJIT 启动前准备失败：\(reason)\n\n当前回环检测：\(probe.summaryText)\n请确认代理本地回环（10.7.0.1）或 LocalDevVPN 已连通、已完成「iOS 27 本机无线自配对」、且系统已开启「开发者模式」。")
                return false
            }
            await MainActor.run {
                UserDefaults.standard.set(true, forKey: "LCUseBuiltInStikJITForNextLaunch")
                LCPerformanceOptimizer.prepareForGuestLaunchIfEnabled()
                LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            }
            return true
        }
        
        if(jitEnabler == .SideJITServer){
            guard
                  let sideJITServerAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress"),
                  let deviceUDID = groupUserDefaults.string(forKey: "LCDeviceUDID"),
                  !sideJITServerAddress.isEmpty && !deviceUDID.isEmpty else {
                return false
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                let launchJITUrlStr = "\(sideJITServerAddress)/\(deviceUDID)/\(Bundle.main.bundleIdentifier ?? "")"
                guard let launchJITUrl = URL(string: launchJITUrlStr) else { return false }
                let session = URLSession.shared
                
                onServerMessage?("Contacting SideJITServer at \(sideJITServerAddress)...")
                let request = URLRequest(url: launchJITUrl)
                let (data, _) = try await session.data(for: request)
                onServerMessage?(String(decoding: data, as: UTF8.self))
                
            } catch {
                onServerMessage?("Failed to contact SideJITServer: \(error)")
            }
            
            return false
        } else if (jitEnabler == .JITStreamerEBLegacy) {
            var JITStresmerEBAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress") ?? ""
            if JITStresmerEBAddress.isEmpty {
                JITStresmerEBAddress = "http://[fd00::]:9172"
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                
                onServerMessage?("Contacting JitStreamer-EB server at \(JITStresmerEBAddress)...")
                
                let session = URLSession.shared
                let decoder = JSONDecoder()
                
                let mountStatusUrlStr = "\(JITStresmerEBAddress)/mount"
                guard let mountStatusUrl = URL(string: mountStatusUrlStr) else { return false }
                let mountRequest = URLRequest(url: mountStatusUrl)
                
                // check mount status
                onServerMessage?("Checking mount status...")
                let (mountData, _) = try await session.data(for: mountRequest)
                let mountResponseObj = try decoder.decode(JITStreamerEBMountResponse.self, from: mountData)
                guard mountResponseObj.ok else {
                    onServerMessage?(mountResponseObj.error ?? "Mounting failed with unknown error.")
                    return false
                }
                if mountResponseObj.mounting {
                    onServerMessage?("Your device is currently mounting the developer disk image. Leave your device on and connected. Once this finishes, you can run JitStreamer again.")
                    onServerMessage?("Check \(JITStresmerEBAddress)/mount_status for mounting status.")
                    if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/mount_status") {
                        await UIApplication.shared.open(mountStatusUrl)
                    }
                    return false
                }
                
                // open safari to use /launch_app api
                if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/launch_app/\(Bundle.main.bundleIdentifier!)") {
                    onServerMessage?("JIT acquisition will continue in the default browser.")
                    await UIApplication.shared.open(mountStatusUrl)
                }
                return false
                
                
            } catch {
                onServerMessage?("Failed to contact JitStreamer-EB server: \(error)")
            }
        } else if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
            guard let appName else { onServerMessage?("Unable to get App Name, Please try again."); return false }
            var launchURLStr = "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)"
            
            if let script = externalScript, !script.isEmpty {
                launchURLStr += "&script=\(script)"
            }
            
            if jitEnabler == .StosDebugLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stosdebug" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StosDebug is not installed in LiveContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StosDebug is installed in LiveContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stosdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free LiveContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                let launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another LiveContainer.")
                
                await UIApplication.shared.open(launchURL)
            } else {
                onServerMessage?("JIT acquisition will continue in StosDebug.")
                
                await UIApplication.shared.open(URL(string: launchURLStr)!)
            }
            
        } else if jitEnabler == .StikJIT || jitEnabler == .StikJITLC {
            var launchURLStr = "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)"

            if let script = externalScript, !script.isEmpty {
                launchURLStr += "&script-data=\(script)"
            }
            let launchURL : URL
            if jitEnabler == .StikJITLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stikjit" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StikDebug is not installed in LiveContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StikDebug is installed in LiveContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stikdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free LiveContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another LiveContainer.")
                
            } else {
                launchURL = URL(string: launchURLStr)!
                onServerMessage?("JIT acquisition will continue in StikDebug.")
            }
            await UIApplication.shared.open(launchURL)
        } else if jitEnabler == .SideStore {
            onServerMessage?("JIT acquisition will continue in SideStore.")
            let launchURL = URL(string: "sidestore://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)")!
            await UIApplication.shared.open(launchURL)
        }
        return false
    }

    static func moveFilesAtomicallyAfterPreflight(_ moves: [(URL, URL)]) throws {
        let fileManager = FileManager.default

        var seenSources = Set<URL>()
        var seenDestinations = Set<URL>()

        let normalizedMoves = moves.map { source, destination in
            (
                source.standardizedFileURL,
                destination.standardizedFileURL
            )
        }

        // MARK: - Preflight

        for (source, destination) in normalizedMoves {
            guard !source.path.isEmpty else {
                throw BatchMoveError.emptySource(source)
            }

            guard source != destination else {
                throw BatchMoveError.sourceEqualsDestination(source)
            }

            guard seenSources.insert(source).inserted else {
                throw BatchMoveError.duplicateSource(source)
            }
            
            guard fileManager.isWritableFile(atPath: source.deletingLastPathComponent().path) else {
                throw BatchMoveError.sourceParentIsNotWritable(source.deletingLastPathComponent())
            }

            guard seenDestinations.insert(destination).inserted else {
                throw BatchMoveError.duplicateDestination(destination)
            }

            var isDirectory: ObjCBool = false

            guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
                throw BatchMoveError.sourceDoesNotExist(source)
            }

            do {
                _ = try source.checkResourceIsReachable()
            } catch {
                throw BatchMoveError.sourceIsNotReachable(source, underlying: error)
            }

            guard !fileManager.fileExists(atPath: destination.path) else {
                throw BatchMoveError.destinationAlreadyExists(destination)
            }

            let parent = destination.deletingLastPathComponent()

            var parentIsDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory) else {
                throw BatchMoveError.destinationParentDoesNotExist(parent)
            }

            guard parentIsDirectory.boolValue else {
                throw BatchMoveError.destinationParentIsNotDirectory(parent)
            }

            guard fileManager.isWritableFile(atPath: parent.path) else {
                throw BatchMoveError.destinationParentIsNotWritable(parent)
            }

            if isDirectory.boolValue {
                let sourcePath = source.path.hasSuffix("/") ? source.path : source.path + "/"
                let destinationPath = destination.path.hasSuffix("/") ? destination.path : destination.path + "/"

                if destinationPath.hasPrefix(sourcePath) {
                    throw BatchMoveError.moveWouldPlaceDirectoryInsideItself(
                        source: source,
                        destination: destination
                    )
                }
            }
        }

        // MARK: - Execute only after all preflight checks pass

        for (source, destination) in normalizedMoves {
            do {
                try fileManager.moveItem(at: source, to: destination)
            } catch {
                throw BatchMoveError.moveFailed(
                    source: source,
                    destination: destination,
                    underlying: error
                )
            }
        }
    }
    
    static func openSideStore(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) {
        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: delegate)
        
        Task {
            try await sideStoreApp.runApp(bundleIdOverride: "builtinSideStore", urlStr: urlStr)
        }
    }

    static func openSideStoreWithLoopbackCheck(
        delegate: LCAppModelDelegate? = nil,
        autoRefreshAll: Bool = false,
        onStatusMessage: ((String) -> Void)? = nil
    ) {
        let targetURL = autoRefreshAll ? "sidestore://refreshall" : nil
        Task {
            let policy = LCLoopbackPolicy.current
            let probe = await LCLocalDevVPNCoordinator.probeLoopbackAsync()

            let canProceedDirectly: Bool
            switch policy {
            case .autoLoopbackFirst:
                canProceedDirectly = probe.isReachable
            case .proxyLoopbackOnly:
                canProceedDirectly = true
            case .localDevVPNOnly:
                canProceedDirectly = probe.isLocalDevVPN
            }

            if canProceedDirectly {
                await MainActor.run {
                    if policy == .proxyLoopbackOnly && !probe.isReachable {
                        onStatusMessage?("当前为「仅代理本地回环」模式（未切换 LocalDevVPN），检测到 \(probe.summaryText)，正直接进入内置 SideStore...")
                    } else if autoRefreshAll {
                        onStatusMessage?("\(probe.summaryText)，免切换 LocalDevVPN，正在一键刷新 SideStore...")
                    }
                    openSideStore(delegate: delegate, urlStr: targetURL)
                }
                return
            }

            if probe.isCellularOnly && LCCellularJITSettings.isAutoAirplaneEnabled {
                let openedShortcut = await MainActor.run {
                    LCLocalDevVPNCoordinator.shared.requestRunCellularAirplaneShortcut(resumeSideStoreURL: targetURL ?? "")
                }
                if openedShortcut {
                    await MainActor.run {
                        onStatusMessage?("检测到当前为纯移动流量，已自动调用快捷指令「\(LCCellularJITSettings.shortcutName)」切换飞行模式并连接回环，回调后自动进入内置 SideStore...")
                    }
                    return
                }
            }

            let openedFallback = await MainActor.run {
                LCLocalDevVPNCoordinator.shared.requestConnectLocalDevVPN(resumeSideStoreURL: targetURL ?? "")
            }
            if openedFallback {
                await MainActor.run {
                    onStatusMessage?(autoRefreshAll
                        ? "未检测到 10.7.0.1 本地回环，正在调用 LocalDevVPN 兜底连接，返回后自动一键刷新内置 SideStore..."
                        : "未检测到 10.7.0.1 本地回环，正在调用 LocalDevVPN 兜底连接，返回后自动打开内置 SideStore...")
                }
                return
            }

            await MainActor.run {
                if autoRefreshAll {
                    onStatusMessage?("未检测到 10.7.0.1 本地回环，且未安装 LocalDevVPN，仍为你打开内置 SideStore。如需自动刷新，请在代理软件开启 10.7.0.1 回环或安装 LocalDevVPN。")
                }
                openSideStore(delegate: delegate, urlStr: targetURL)
            }
        }
    }

    static func openStikDebug(delegate: LCAppModelDelegate? = nil, multitask: Bool? = nil, urlStr: String? = nil) {
        let stikDebugApp = LCAppModel(appInfo: BuiltInStikDebugAppInfo.shared, delegate: delegate)

        Task {
            try await stikDebugApp.runApp(multitask: multitask, bundleIdOverride: "builtinStikDebug", urlStr: urlStr)
        }
    }
}
