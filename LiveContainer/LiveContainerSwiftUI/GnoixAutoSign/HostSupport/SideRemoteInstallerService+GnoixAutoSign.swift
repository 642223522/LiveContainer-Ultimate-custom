// SideRemoteInstallerService+GnoixAutoSign.swift — 缝合怪 V52
// Gnoix AutoSign 整搬补齐（AGPL-3.0）：描述文件安装/拉取、
// 卸载、容器数据备份恢复，照 Gnoix SideRemoteInstallerService 原文。
import Foundation

extension SideRemoteInstallerService {
    public func installProvisioningProfile(profileData: Data, pairing: PairingFile, skipWaitForNetworkRestore: Bool = false) async throws {
        var lastError: Error? = nil
        
        // 1. 常规快速尝试 (若处于 Wi-Fi，或本地 10.7.0.1 / WireGuard 隧道正处于活跃状态，毫秒级直接完成，绝不无故打扰用户)
        do {
            try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
            NSLog("[SideRemoteInstaller] 🎉 初次尝试直接注入成功！(本地通道活跃，无需断网)")
            return
        } catch {
            lastError = error
            disconnect()
            if let ffi = error as? FFIError, ffi.isInvalidService {
                NSLog("[SideRemoteInstaller] ⚡️ 检测到系统不支持该远程隧道服务 (InvalidService)，跳过 VPN 回环与断网重试，秒级降级至兼容通道")
                throw ffi
            }
            NSLog("[SideRemoteInstaller] 初次常规注入未直接通过: %@，准备切换自愈方案...", error.localizedDescription)
        }
        
        // 1.1 关键自愈：若当前检测到本地 VPN (10.7.0.1 / utun) 已处于活跃状态，
        // 初次失败通常是由于「先开 Gnoix 后开 VPN」导致的旧 Socket 重置，断开后立即使用 VPN 新通道快速重试一次！
        let isVPNActive = LoopbackVPNManager.shared.is10_7_LoopbackActive
        if isVPNActive {
            NSLog("[SideRemoteInstaller] ⚡️ 检测到本地 VPN 回环通道已激活，正在使用重置后的新通道极速重试注入...")
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
                NSLog("[SideRemoteInstaller] 🎉 VPN 回环通道重试直接注入成功！")
                return
            } catch {
                lastError = error
                NSLog("[SideRemoteInstaller] VPN 回环通道重试未通过: %@", error.localizedDescription)
                disconnect()
            }
        }
        
        // 2. 交互式感知弹窗方案：若处于未连接 Wi-Fi (纯蜂窝) 环境且常规注入未通，无条件启动断网卡点引导流程！
        if CellularNetworkChecker.shared.isNoWiFi {
            NSLog("[SideRemoteInstaller] 📱 纯蜂窝免 Wi-Fi 环境系统监听休眠，启动交互式断网感知注入流程...")
            
            await MainActor.run {
                AutoSignManager.shared.cellularGlitchStep = .waitingForTurnOff
                AutoSignManager.shared.statusMessage = "📱 请下拉控制中心轻点关闭「蜂窝网络」，App 会自动感知断网并注入..."
            }
            
            // 实时感知等待用户下拉控制中心关闭蜂窝网络 (零快捷指令跳转，100% 保持前台)
            let didTurnOff = await CellularNetworkChecker.shared.waitForCellularToTurnOff(timeoutSeconds: 40.0)
            let isGlitchActive = await MainActor.run { AutoSignManager.shared.cellularGlitchStep != .idle }
            
            if didTurnOff && isGlitchActive {
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .capturingHandshake
                    AutoSignManager.shared.statusMessage = "⚡️ 已检测到断网，正在趁系统网络切换缝隙注入描述文件..."
                }
                
                // 留出 0.8 秒让 iOS 内核调度本地虚拟网卡路由
                try? await Task.sleep(nanoseconds: 800_000_000)
                
                self.disconnect()
                do {
                    try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
                    NSLog("[SideRemoteInstaller] 🎉🎉 交互式断网卡点注入成功！")
                    
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .waitingForTurnOn
                        AutoSignManager.shared.statusMessage = "🎉 描述文件已成功注入！请在控制中心重新打开「蜂窝网络」恢复上网。"
                    }
                    
                    if !skipWaitForNetworkRestore {
                        // 异步等待用户重新开启蜂窝网络（或超时自动完成）
                        _ = await CellularNetworkChecker.shared.waitForNetworkToRestore(timeoutSeconds: 25.0)
                    }
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .idle
                    }
                    return
                } catch {
                    lastError = error
                    NSLog("[SideRemoteInstaller] 交互式断网注入失败: %@", error.localizedDescription)
                    await MainActor.run {
                        AutoSignManager.shared.cellularGlitchStep = .idle
                    }
                }
            } else {
                NSLog("[SideRemoteInstaller] 等待关闭蜂窝网络超时或用户已取消")
                await MainActor.run {
                    AutoSignManager.shared.cellularGlitchStep = .idle
                }
            }
        }
        
        // 3. 最终常规重试一次 (若网络刚恢复或处于 Wi-Fi)
        do {
            try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
            NSLog("[SideRemoteInstaller] 🎉 兜底注入成功！")
            return
        } catch {
            lastError = error
            disconnect()
        }
        
        if let err = lastError {
            throw err
        }
    }

    private func performInstallProvisioningProfile(profileData: Data, pairing: PairingFile) throws {
        // 1. 若具备 Classic Lockdown 凭证，优先走原生 IDevice Lockdown 62078 直连（内核 TCP，~50ms），
        //    彻底避开 CoreDeviceProxy 用户态 jktcp 栈在 misagent 写入时的 18s 超时，也不干扰 TXMDebugger 的 RSD 隧道。
        //    最多尝试 2 次：首次复用/按需新建 heartbeat，若因旧心跳失效被系统挂断（early eof），则强制重建心跳后重试一次。
        if pairing.hasLockdownCredentials, let lockdownMisagentFn = SideFFI.misagentConnect {
            for attempt in 1...2 {
                let forceRefresh = (attempt == 2)
                do {
                    NSLog("[SideRemoteInstaller] 正在通过原生 Lockdown 62078 建立 misagent 会话%@...",
                          forceRefresh ? "（强制刷新心跳重试）" : "")
                    let provider = try createLockdownProvider(pairing: pairing, forceRefreshHeartbeat: forceRefresh)
                    defer { SideFFI.ideviceProviderFree(provider) }

                    var lockdownClient: OpaquePointer?
                    if let connErr = ffiError(lockdownMisagentFn(provider, &lockdownClient), "无法通过原生 Lockdown 建立 misagent 会话") {
                        throw connErr
                    }
                    guard let validClient = lockdownClient else {
                        throw fail("原生 Lockdown misagent 句柄为空")
                    }
                    defer { _ = SideFFI.misagentClientFree?(validClient) }

                    try installProfileUsingMisagentClient(validClient, profileData: profileData, pairing: pairing, channelLabel: "Lockdown") {
                        var cc: OpaquePointer? = nil
                        if lockdownMisagentFn(provider, &cc) == nil {
                            return cc
                        }
                        return nil
                    }
                    return
                } catch {
                    if attempt == 1 {
                        NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 misagent 首次未就绪 (%@)，尝试刷新心跳重试...", error.localizedDescription)
                    } else {
                        NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 misagent 未就绪 (%@)，回退 RSD misagent...", error.localizedDescription)
                    }
                }
            }
        }

        // 2. 回退 RSD misagent（或纯 RemotePairing 凭证直走此分支）
        NSLog("[SideRemoteInstaller] 正在通过 RSD 建立 misagent 会话...")
        let client = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "misagent") { adapter, handshake, outClient in
            SideFFI.misagentConnectRsd?(adapter, handshake, outClient)
        }
        guard let adapter = self.adapter, let handshake = self.handshake else {
            _ = SideFFI.misagentClientFree?(client)
            throw fail("RemotePairing CDTunnel 隧道未建立")
        }
        defer { _ = SideFFI.misagentClientFree?(client) }

        try installProfileUsingMisagentClient(client, profileData: profileData, pairing: pairing, channelLabel: "RSD") {
            var cc: OpaquePointer? = nil
            if SideFFI.misagentConnectRsd?(adapter, handshake, &cc) == nil {
                return cc
            }
            return nil
        }
    }

    public func fetchInstalledProfiles(pairing: PairingFile) async throws -> [Data] {
        NSLog("[SideRemoteInstaller] 正在连接 misagent 服务读取设备描述文件列表...")
        var lockdownProvider: OpaquePointer?
        var resolvedClient: OpaquePointer? = nil
        defer {
            if let c = resolvedClient {
                _ = SideFFI.misagentClientFree?(c)
            }
            if let p = lockdownProvider {
                SideFFI.ideviceProviderFree(p)
            }
        }

        // 优先原生 Lockdown 62078 直连（~50ms），失败再回退 RSD
        if pairing.hasLockdownCredentials, let lockdownMisagentFn = SideFFI.misagentConnect {
            var candidateProvider: OpaquePointer? = nil
            do {
                let provider = try createLockdownProvider(pairing: pairing)
                candidateProvider = provider
                var lc: OpaquePointer?
                if let err = ffiError(lockdownMisagentFn(provider, &lc), "Lockdown misagent 连接失败") {
                    throw err
                }
                guard let valid = lc else {
                    throw fail("Lockdown misagent 句柄为空")
                }
                lockdownProvider = provider
                candidateProvider = nil
                resolvedClient = valid
            } catch {
                if let candidateProvider {
                    SideFFI.ideviceProviderFree(candidateProvider)
                }
                NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 读取描述文件未就绪 (%@)，回退 RSD...", error.localizedDescription)
            }
        }

        if resolvedClient == nil {
            resolvedClient = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "misagent") { adapter, handshake, outClient in
                SideFFI.misagentConnectRsd?(adapter, handshake, outClient)
            }
        }

        guard let client = resolvedClient else {
            throw fail("无法建立 misagent 会话")
        }
        
        var outProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>? = nil
        var outLens: UnsafeMutablePointer<Int>? = nil
        var count: Int = 0
        
        let copyErr = SideFFI.misagentCopyAll?(client, &outProfiles, &outLens, &count)
        try check(copyErr, "misagent_copy_all 获取描述文件列表失败")
        
        guard count > 0, let profiles = outProfiles, let lens = outLens else {
            NSLog("[SideRemoteInstaller] 设备未返回任何已安装的描述文件")
            return []
        }
        defer {
            SideFFI.misagentFreeProfiles?(profiles, lens, count)
        }
        
        var results: [Data] = []
        for i in 0..<count {
            if let p = profiles[i] {
                let len = lens[i]
                if len > 0 {
                    let data = Data(bytes: p, count: len)
                    results.append(data)
                }
            }
        }
        NSLog("[SideRemoteInstaller] 🎉 成功从真机设备读取到 %d 个 Provisioning Profiles", results.count)
        return results
    }

    public func uninstallApp(bundleID: String, pairing: PairingFile) async throws {
        NSLog("[SideRemoteInstaller] 正在连接 installation_proxy 服务准备卸载应用: %@", bundleID)
        var lockdownProvider: OpaquePointer?
        var resolvedIP: OpaquePointer? = nil
        var usedLockdown = false
        defer {
            if let ip = resolvedIP {
                _ = SideFFI.installationProxyClientFree(ip)
            }
            if let p = lockdownProvider {
                SideFFI.ideviceProviderFree(p)
            }
        }

        // 优先原生 Lockdown 62078 直连（避免 jktcp 用户态栈卡死）
        if pairing.hasLockdownCredentials, let ipLockdownFn = SideFFI.installationProxyConnect {
            var candidateProvider: OpaquePointer? = nil
            do {
                let provider = try createLockdownProvider(pairing: pairing)
                candidateProvider = provider
                var lcIP: OpaquePointer?
                if let err = ffiError(ipLockdownFn(provider, &lcIP), "Lockdown installation_proxy 连接失败") {
                    throw err
                }
                guard let valid = lcIP else {
                    throw fail("Lockdown installation_proxy 句柄为空")
                }
                lockdownProvider = provider
                candidateProvider = nil
                resolvedIP = valid
                usedLockdown = true
            } catch {
                if let candidateProvider {
                    SideFFI.ideviceProviderFree(candidateProvider)
                }
                NSLog("[SideRemoteInstaller] 原生 Lockdown 62078 卸载连接未就绪 (%@)，回退 RSD...", error.localizedDescription)
            }
        }

        if resolvedIP == nil {
            resolvedIP = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "installation_proxy") { adapter, handshake, outClient in
                SideFFI.installationProxyConnectRsd(adapter, handshake, outClient)
            }
        }

        guard let ip = resolvedIP else {
            throw fail("无法建立 installation_proxy 会话")
        }

        guard let uninstallFn = SideFFI.installationProxyUninstall else {
            throw fail("底层 IDevice 框架中未找到 installation_proxy_uninstall 符号")
        }
        
        NSLog("[SideRemoteInstaller] 🚀 正在调用 installation_proxy_uninstall 彻底卸载应用: %@ (Lockdown模式=%d)", bundleID, usedLockdown ? 1 : 0)
        let uninstErr = bundleID.withCString { bId in
            uninstallFn(ip, bId, nil)
        }
        try check(uninstErr, "桌面卸载应用失败 (\(bundleID))")
        NSLog("[SideRemoteInstaller] 🎉 设备已成功卸载应用: %@", bundleID)
        
        // 辅助步骤：清理该应用对应的 Provisioning Profile，释放配额
        do {
            var client: OpaquePointer?
            let connectOK: Bool
            if usedLockdown, let provider = lockdownProvider, let lockdownMisagentFn = SideFFI.misagentConnect {
                connectOK = (lockdownMisagentFn(provider, &client) == nil)
            } else if let adapter = self.adapter, let handshake = self.handshake {
                connectOK = (SideFFI.misagentConnectRsd?(adapter, handshake, &client) == nil)
            } else {
                connectOK = false
            }
            if connectOK, let client = client {
                defer { _ = SideFFI.misagentClientFree?(client) }
                if let removeFn = SideFFI.misagentRemove {
                    let profiles = try await fetchInstalledProfiles(pairing: pairing)
                    for pData in profiles {
                        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(pData),
                           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
                            let ent = plist["Entitlements"] as? [String: Any]
                            let appID = ent?["application-identifier"] as? String ?? ""
                            let uuid = plist["UUID"] as? String ?? ""
                            if (appID.hasSuffix(".\(bundleID)") || appID == bundleID) && !uuid.isEmpty {
                                NSLog("[SideRemoteInstaller] 正在同步清理残留描述文件 UUID: %@", uuid)
                                _ = uuid.withCString { removeFn(client, $0) }
                            }
                        }
                    }
                }
            }
        } catch {
            NSLog("[SideRemoteInstaller] 清理残留 profile 警告: %@", error.localizedDescription)
        }
    }

    private func openAppContainerAFC(bundleID: String, pairing: PairingFile) throws -> (afc: OpaquePointer, isFullContainer: Bool) {
        guard let haConnectFn = SideFFI.houseArrestConnectRsd,
              let vendContainerFn = SideFFI.houseArrestVendContainer,
              let vendDocumentsFn = SideFFI.houseArrestVendDocuments else {
            throw fail("底层 IDevice 框架缺少 house_arrest 符号")
        }

        // 1. 优先 VendContainer（所有自签开发证书应用均支持，可完整读写 Documents + Library）
        let haClient1 = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "house_arrest") { adapter, handshake, outClient in
            haConnectFn(adapter, handshake, outClient)
        }
        var afcPtr: OpaquePointer?
        let err1 = bundleID.withCString { bId in
            vendContainerFn(haClient1, bId, &afcPtr)
        }
        if err1 == nil, let afc = afcPtr {
            return (afc, true)
        }
        if let err1 {
            _ = ffiError(err1, "house_arrest_vend_container(\(bundleID))")
        }

        // 2. 回退 VendDocuments（仅访问 Documents，需新建连接因为前一次 vend 已消耗/关闭原流）
        let haClient2 = try connectSubServiceWithAutoHeal(pairing: pairing, serviceName: "house_arrest") { adapter, handshake, outClient in
            haConnectFn(adapter, handshake, outClient)
        }
        var docAfcPtr: OpaquePointer?
        let err2 = bundleID.withCString { bId in
            vendDocumentsFn(haClient2, bId, &docAfcPtr)
        }
        if err2 == nil, let afc = docAfcPtr {
            return (afc, false)
        }
        try check(err2, "无法挂载应用沙盒容器 (\(bundleID))")
        throw fail("无法挂载应用沙盒容器 (\(bundleID))")
    }

    public func backupAppContainerData(bundleID: String, to destinationDir: URL, pairing: PairingFile) async throws -> Int {
        guard let listFn = SideFFI.afcListDirectory,
              let statFn = SideFFI.afcGetFileInfo,
              let statFreeFn = SideFFI.afcFileInfoFree,
              let readEntireFn = SideFFI.afcFileReadEntire,
              let readFreeFn = SideFFI.afcFileReadDataFree,
              let strFreeFn = SideFFI.ideviceStringFree,
              let sliceFreeFn = SideFFI.ideviceOuterSliceFree else {
            throw fail("底层 IDevice 框架缺少 AFC 读取符号")
        }

        let (afc, isFullContainer) = try openAppContainerAFC(bundleID: bundleID, pairing: pairing)
        defer { SideFFI.clientFree(afc) }

        let fm = FileManager.default
        try? fm.removeItem(at: destinationDir)
        try fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        let skippedPaths: Set<String> = [
            "/Library/Caches",
            "/Library/SplashBoard",
            "/Library/Snapshots",
            "/Library/Saved Application State",
            "/tmp",
            "/SystemData"
        ]

        var backedUpCount = 0

        func listDir(_ remotePath: String) -> [String] {
            var rawEntries: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
            var count: Int = 0
            let err = remotePath.withCString { p in
                listFn(afc, p, &rawEntries, &count)
            }
            if let err {
                _ = ffiError(err, "afc_list_directory(\(remotePath))")
                return []
            }
            guard let rawEntries, count > 0 else { return [] }
            defer {
                for i in 0..<count {
                    if let s = rawEntries[i] { strFreeFn(s) }
                }
                sliceFreeFn(UnsafeMutableRawPointer(rawEntries), count)
            }
            var names: [String] = []
            names.reserveCapacity(count)
            for i in 0..<count {
                if let s = rawEntries[i] {
                    let name = String(cString: s)
                    if name != "." && name != ".." {
                        names.append(name)
                    }
                }
            }
            return names
        }

        func statPath(_ remotePath: String) -> (isDir: Bool, isRegularFile: Bool, size: Int)? {
            var info = SideFFI.RawAfcFileInfo()
            let err: UnsafeMutablePointer<IdeviceFfiError>? = withUnsafeMutablePointer(to: &info) { ptr in
                remotePath.withCString { p in
                    statFn(afc, p, UnsafeMutableRawPointer(ptr))
                }
            }
            if let err {
                _ = ffiError(err, "afc_get_file_info(\(remotePath))")
                return nil
            }
            defer {
                withUnsafeMutablePointer(to: &info) { ptr in
                    statFreeFn(UnsafeMutableRawPointer(ptr))
                }
            }
            let ifmt = info.st_ifmt.map { String(cString: $0) } ?? ""
            return (ifmt == "S_IFDIR", ifmt == "S_IFREG", Int(info.size))
        }

        func downloadRecursive(remoteDir: String, localDir: URL, depth: Int) {
            guard depth <= 16 else { return }
            if skippedPaths.contains(remoteDir) { return }
            try? fm.createDirectory(at: localDir, withIntermediateDirectories: true)

            for name in listDir(remoteDir) {
                let remoteChild = remoteDir == "/" ? "/\(name)" : "\(remoteDir)/\(name)"
                if skippedPaths.contains(remoteChild) { continue }
                let localChild = localDir.appendingPathComponent(name)
                guard let st = statPath(remoteChild) else { continue }
                if st.isDir {
                    downloadRecursive(remoteDir: remoteChild, localDir: localChild, depth: depth + 1)
                } else if st.isRegularFile {
                    // 跳过超过 200MB 的超大单文件防止内存峰值过高
                    guard st.size <= 200 * 1024 * 1024 else { continue }
                    var fileHandle: OpaquePointer?
                    let openErr = remoteChild.withCString { p in
                        SideFFI.fileOpen(afc, p, AfcRdOnly, &fileHandle)
                    }
                    if let openErr {
                        _ = ffiError(openErr, "afc_file_open(\(remoteChild))")
                        continue
                    }
                    guard let fh = fileHandle else { continue }
                    defer { _ = SideFFI.fileClose(fh) }

                    var dataPtr: UnsafeMutablePointer<UInt8>?
                    var dataLen: Int = 0
                    let readErr = readEntireFn(fh, &dataPtr, &dataLen)
                    if let readErr {
                        _ = ffiError(readErr, "afc_file_read_entire(\(remoteChild))")
                        continue
                    }
                    defer {
                        if let dataPtr { readFreeFn(dataPtr, dataLen) }
                    }
                    let fileData: Data = (dataPtr != nil && dataLen > 0)
                        ? Data(bytes: dataPtr!, count: dataLen)
                        : Data()
                    do {
                        try fileData.write(to: localChild, options: .atomic)
                        backedUpCount += 1
                    } catch {
                        NSLog("[SideRemoteInstaller] 写入备份文件失败 %@: %@", localChild.path, error.localizedDescription)
                    }
                }
            }
        }

        let rootsToBackup = isFullContainer ? ["/Documents", "/Library"] : ["/Documents"]
        for root in rootsToBackup {
            if statPath(root)?.isDir == true {
                let relName = String(root.dropFirst()) // "Documents" / "Library"
                downloadRecursive(remoteDir: root, localDir: destinationDir.appendingPathComponent(relName), depth: 0)
            }
        }

        NSLog("[SideRemoteInstaller] ✅ 已备份应用《%@》沙盒数据 (%d 个文件, fullContainer=%@)", bundleID, backedUpCount, isFullContainer ? "YES" : "NO")
        return backedUpCount
    }

    public func restoreAppContainerData(bundleID: String, from sourceDir: URL, pairing: PairingFile) async throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceDir.path) else { return 0 }

        let (afc, isFullContainer) = try openAppContainerAFC(bundleID: bundleID, pairing: pairing)
        defer { SideFFI.clientFree(afc) }

        var restoredCount = 0
        let chunkSize = 512 * 1024

        func uploadRecursive(localDir: URL, remoteDir: String) {
            _ = remoteDir.withCString { SideFFI.makeDirectory(afc, $0) }
            guard let items = try? fm.contentsOfDirectory(at: localDir, includingPropertiesForKeys: [.isDirectoryKey], options: []) else {
                return
            }
            for itemURL in items {
                let name = itemURL.lastPathComponent
                let remoteChild = "\(remoteDir)/\(name)"
                let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    uploadRecursive(localDir: itemURL, remoteDir: remoteChild)
                } else {
                    guard let data = try? Data(contentsOf: itemURL) else { continue }
                    var fileHandle: OpaquePointer?
                    let openErr = remoteChild.withCString { p in
                        SideFFI.fileOpen(afc, p, AfcWrOnly, &fileHandle)
                    }
                    if let openErr {
                        _ = ffiError(openErr, "afc_file_open_write(\(remoteChild))")
                        continue
                    }
                    guard let fh = fileHandle else { continue }
                    defer { _ = SideFFI.fileClose(fh) }

                    var offset = 0
                    var writeOK = true
                    while offset < data.count {
                        let end = min(offset + chunkSize, data.count)
                        let sub = data[offset..<end]
                        let wErr = sub.withUnsafeBytes { rawBuf -> UnsafeMutablePointer<IdeviceFfiError>? in
                            guard let base = rawBuf.baseAddress else { return nil }
                            return SideFFI.fileWrite(fh, base, sub.count)
                        }
                        if let wErr {
                            _ = ffiError(wErr, "afc_file_write(\(remoteChild))")
                            writeOK = false
                            break
                        }
                        offset = end
                    }
                    if writeOK {
                        restoredCount += 1
                    }
                }
            }
        }

        let rootsToRestore = isFullContainer ? ["Documents", "Library"] : ["Documents"]
        for rootName in rootsToRestore {
            let localRoot = sourceDir.appendingPathComponent(rootName)
            if fm.fileExists(atPath: localRoot.path) {
                uploadRecursive(localDir: localRoot, remoteDir: "/\(rootName)")
            }
        }

        NSLog("[SideRemoteInstaller] ✅ 已还原应用《%@》沙盒数据 (%d 个文件, fullContainer=%@)", bundleID, restoredCount, isFullContainer ? "YES" : "NO")
        return restoredCount
    }

    private func installProfileUsingMisagentClient(
        _ client: OpaquePointer,
        profileData: Data,
        pairing: PairingFile,
        channelLabel: String,
        reconnectCleanClient: () -> OpaquePointer?
    ) throws {
        // 解析描述文件元数据与设备白名单（仅解析一次，供日志与安装后清理复用）
        var targetUUID: String? = nil
        var targetAppId: String? = nil
        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(profileData),
           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
            let devs = plist["ProvisionedDevices"] as? [String] ?? []
            let uuid = plist["UUID"] as? String ?? "未知"
            let appID = (plist["Entitlements"] as? [String: Any])?["application-identifier"] as? String ?? "未知"
            let certs = plist["DeveloperCertificates"] as? [Data] ?? []
            targetUUID = plist["UUID"] as? String
            targetAppId = (plist["Entitlements"] as? [String: Any])?["application-identifier"] as? String
            NSLog("[SideRemoteInstaller] 准备注入描述文件 (%@): UUID=%@, AppID=%@, 包含证书数=%ld, 包含授权设备数=%ld", channelLabel, uuid, appID, certs.count, devs.count)
            if !devs.isEmpty && !devs.contains(where: { $0.caseInsensitiveCompare(pairing.udid) == .orderedSame }) {
                NSLog("[SideRemoteInstaller] ⚠️ 严重警告：待注入描述文件的设备白名单中不包含当前真机设备 (UDID: %@)！这会导致系统拒绝安装并报 0xe8008015", pairing.udid)
            }
        }

        // 第一步：先直接注入新描述文件；失败则立刻抛出，绝不删除设备上当前可用的旧描述文件。
        NSLog("[SideRemoteInstaller] %@ misagent 会话就绪，正在注入 7 天描述文件 (大小: %d 字节)...", channelLabel, profileData.count)
        guard let installFn = SideFFI.misagentInstall else {
            throw fail("底层 IDevice 框架中未找到 misagent_install 符号")
        }

        let installErr = profileData.withUnsafeBytes { rawBuf -> UnsafeMutablePointer<IdeviceFfiError>? in
            guard let baseAddress = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }
            return installFn(client, baseAddress, profileData.count)
        }

        try check(installErr, "misagent 描述文件安装失败")
        NSLog("[SideRemoteInstaller] 🎉 7 天描述文件成功通过 %@ misagent 注入 iOS 系统！", channelLabel)

        // 第二步（善后）：仅在新描述文件安装成功后，清理同 AppId 的旧描述文件与过期描述文件。
        // 严格跳过 targetUUID，避免误删刚安装好的新描述文件；清理失败仅记录警告，不影响已成功的注入结果。
        if let removeFn = SideFFI.misagentRemove {
            var cleanClient: OpaquePointer? = nil
            let cleanupClient: OpaquePointer
            if let cc = reconnectCleanClient() {
                cleanClient = cc
                cleanupClient = cc
            } else {
                NSLog("[SideRemoteInstaller] ⚠️ 后置清理未能建立独立 misagent 会话，复用当前会话尝试清理旧描述文件")
                cleanupClient = client
            }
            defer {
                if let cc = cleanClient {
                    _ = SideFFI.misagentClientFree?(cc)
                }
            }

            var outProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>? = nil
            var outLens: UnsafeMutablePointer<Int>? = nil
            var count: Int = 0
            let copyErr = SideFFI.misagentCopyAll?(cleanupClient, &outProfiles, &outLens, &count)
            if copyErr == nil, count > 0, let profiles = outProfiles, let lens = outLens {
                defer { SideFFI.misagentFreeProfiles?(profiles, lens, count) }
                for i in 0..<count {
                    if let p = profiles[i], lens[i] > 0 {
                        let existData = Data(bytes: p, count: lens[i])
                        if let plistData = SigningEngine.shared.extractPlistFromMobileProvision(existData),
                           let plist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any] {
                            let existUUID = plist["UUID"] as? String ?? ""
                            // 严格跳过刚安装的新描述文件
                            if existUUID.isEmpty || (targetUUID != nil && existUUID == targetUUID!) {
                                continue
                            }
                            let expDate = plist["ExpirationDate"] as? Date
                            let isExpired = expDate != nil && expDate! < Date()

                            var isSameAppId = false
                            if let targetAppId = targetAppId,
                               let ent = plist["Entitlements"] as? [String: Any],
                               let existAppId = ent["application-identifier"] as? String,
                               existAppId == targetAppId {
                                isSameAppId = true
                            }

                            if isSameAppId || isExpired {
                                NSLog("[SideRemoteInstaller] 安装后清理旧/过期描述文件 UUID: %@ (同AppId: %d, 已过期: %d)",
                                      existUUID, isSameAppId ? 1 : 0, isExpired ? 1 : 0)
                                if let rmErr = ffiError(removeFn(cleanupClient, existUUID.cString(using: .utf8)), "移除旧描述文件失败") {
                                    NSLog("[SideRemoteInstaller] ⚠️ 清理旧描述文件 %@ 失败（不影响已注入的新描述文件）: %@", existUUID, rmErr.description)
                                }
                            }
                        }
                    }
                }
            } else if let err = ffiError(copyErr, "枚举旧描述文件失败") {
                NSLog("[SideRemoteInstaller] ⚠️ 后置清理枚举描述文件失败（不影响已注入的新描述文件）: %@", err.description)
            }
        }
    }
}
