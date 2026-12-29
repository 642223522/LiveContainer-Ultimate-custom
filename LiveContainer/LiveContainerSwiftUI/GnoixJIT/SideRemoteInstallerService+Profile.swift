// SideRemoteInstallerService+Profile.swift — 缝合怪 V79
// 自己的描述文件注入（misagent）：直注、VPN 通道重试、
// 兜底重试；蜂窝靠快捷指令开关序列，不搞断网卡点。
// 注入成功后清同 AppId 旧/过期描述文件。
import Foundation

extension SideRemoteInstallerService {
    public func installProvisioningProfile(profileData: Data, pairing: PairingFile, skipWaitForNetworkRestore: Bool = false) async throws {
        var lastError: Error? = nil
        do {
            try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
            return
        } catch {
            lastError = error
            disconnect()
            if let ffi = error as? FFIError, ffi.isInvalidService {
                throw ffi
            }
        }
        if LoopbackVPNManager.shared.is10_7_LoopbackActive {
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
                return
            } catch {
                lastError = error
                disconnect()
            }
        }
        do {
            try performInstallProvisioningProfile(profileData: profileData, pairing: pairing)
            return
        } catch {
            lastError = error
            disconnect()
        }
        if let err = lastError { throw err }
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
        if let plist = LCOwnRefresh.profilePlist(data: profileData) {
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
                        if let plist = LCOwnRefresh.profilePlist(data: existData) {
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
