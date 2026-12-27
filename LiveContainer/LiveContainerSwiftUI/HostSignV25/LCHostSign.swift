// LCHostSign.swift — 缝合怪 V27 子任务B（登录换现成实现）
// 宿主 ID 登录/刷新状态机。Anisette 走 LCAnisetteV3（proven V3 协议），
// GSA 后端 LCGSAAuthBackend。红线：密码不落盘；票据只进 Keychain；
// 登出清全部票据；无 p12、无开发者工具。
// 诚实缺口：门户续签未接（见 LCGSAAuth.refresh 明说），refreshIfNeeded
// 只会把未接原因写进 lastError，不假装续签成功。

import Foundation

struct LCHostSession: Codable {
    let email: String
    let dsid: String
    let authToken: String        // 只存 Keychain
    let teamID: String?
    let certExpiry: Date?        // 当前签名证书到期，用于续签判断
}

enum LCHostSignError: LocalizedError {
    case backendNotWired
    case cancelled
    case environmentMismatch   // GSA -29004：换 Anisette 身份重试
    case server(String)
    var errorDescription: String? {
        switch self {
        case .backendNotWired: return "登录引擎尚未接入（合并时接）"
        case .cancelled: return "已取消"
        case .environmentMismatch:
            return "Apple 拒绝了当前设备身份（-29004），与账号密码无关"
        case .server(let msg): return msg
        }
    }
}

/// GSA 登录/续签后端接缝。实现方负责 SRP、2FA、证书/App ID 门户调用，
/// Anisette 头由调用方备好传入。2FA 回调：自动选首选方式后向 UI 要码。
protocol LCHostSignAuthBackend {
    /// V39 照 SideInstaller：-29004 是身份被拒，Apple 拒大多数新身份，
    /// 每台服务器最多试 20 个身份、最多两台公共服务器；试通的身份
    /// 与节点保存复用（adi.pb 留钥匙串、节点记 lastGood）。
    func signIn(email: String, password: String) async {
        guard !busy else { return }
        busy = true
        lastError = nil
        defer { busy = false; statusText = nil }
        let pool = LCAnisetteNodePool.shared
        let servers = Array(pool.candidates().prefix(2))
        var lastMismatch: Error?
        for (serverIndex, node) in servers.enumerated() {
            for identity in 1...20 {
                do {
                    statusText = "连接 \(node.name)（服务器 \(serverIndex + 1)/\(servers.count)，身份 \(identity)/20）…"
                    let anisette = try await LCAnisetteV3.shared.fetchHeaders(for: node)
                    statusText = "正在验证账号（\(node.name)）…"
                    let newSession = try await backend.signIn(
                        email: email, password: password, anisette: anisette,
                        twoFactorCode: { [weak self] in
                            await self?.requestTwoFactorCode()
                        })
                    persist(newSession)
                    hasStaleSessionPrompt = false
                    UserDefaults.standard.set(true, forKey: Self.seenKey)
                    LCV22LogWrite("ID 登录成功：\(newSession.email)（\(node.name)，身份 \(identity)）",
                                  category: .signing)
                    return
                } catch LCHostSignError.environmentMismatch {
                    lastMismatch = LCHostSignError.environmentMismatch
                    statusText = "身份被 Apple 拒绝（-29004），换新身份重试…"
                    LCV22LogWrite("ID 登录身份被拒 -29004：\(node.name) 身份 \(identity)/20，换身份",
                                  category: .signing, level: .warning)
                    LCAnisetteV3.shared.rotateIdentity(for: node)
                    continue
                } catch LCHostSignError.cancelled {
                    lastError = nil
                    return
                } catch {
                    lastError = error.localizedDescription
                    LCV22LogWrite("ID 登录失败：\(error.localizedDescription)",
                                  category: .signing, level: .error)
                    return
                }
            }
            pool.markBad(node)
        }
        lastError = "两台服务器各试了 20 个设备身份都被 Apple 拒绝（-29004），与账号密码无关。稍后再试或换节点。"
        _ = lastMismatch
        LCV22LogWrite("ID 登录失败：身份重试耗尽（2 服务器 × 20 身份）",
                      category: .signing, level: .error)
        // password 是值类型参数，函数返回即释放；全程不落盘、不上传
    }

    private func requestTwoFactorCode() async -> String? {
        statusText = "验证码已发送到受信任设备，请输入 6 位验证码"
        awaitingTwoFactor = true
        let code = await withCheckedContinuation { continuation in
            twoFactorContinuation = continuation
        }
        awaitingTwoFactor = false
        statusText = "正在校验验证码…"
        return code
    }

    func submitTwoFactorCode(_ code: String?) {
        twoFactorContinuation?.resume(returning: code)
        twoFactorContinuation = nil
    }

    /// 登出：删全部会话票据含钥匙串 adi.pb 身份（V39 规格）。
    func signOut() {
        LCKeychain.delete(account: Self.sessionAccount)
        LCAnisetteV3.shared.purgeIdentities(nodes: LCAnisetteNodePool.shared.allNodes)
        session = nil
        hasStaleSessionPrompt = false
        lastError = nil
        statusText = nil
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        LCV22LogWrite("ID 已登出，票据与身份已清除", category: .signing)
    }

    /// 宿主当前签名真实到期：读 embedded.mobileprovision 的
    /// ExpirationDate，不编数；无描述文件返回 nil。
    static func hostProvisionExpiry() -> Date? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else { return nil }
        let plistText = String(text[start.lowerBound..<end.upperBound])
        guard let plistData = plistText.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil) as? [String: Any] else {
            return nil
        }
        return plist["ExpirationDate"] as? Date
    }

    var signingDaysRemaining: Int? {
        guard let expiry = Self.hostProvisionExpiry() else { return nil }
        return max(0, Int(ceil(expiry.timeIntervalSinceNow / 86_400)))
    }

    var needsRefresh: Bool {
        guard let expiry = session?.certExpiry else { return isLoggedIn }
        return expiry.timeIntervalSinceNow < threshold.seconds
    }

    /// 手动刷新（自动刷新不擅自开）。门户步未接通时如实报错+日志。
    func refreshIfNeeded(force: Bool = false) async {
        guard let session, !busy, force || needsRefresh else { return }
        busy = true
        lastError = nil
        statusText = "正在刷新签名…"
        defer { busy = false; statusText = nil }
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders()
            let newExpiry = try await backend.refresh(session: session, anisette: anisette)
            let updated: LCHostSession
            updated = LCHostSession(email: session.email, dsid: session.dsid,
                                    authToken: session.authToken, teamID: session.teamID,
                                    certExpiry: newExpiry)
            persist(updated)
        } catch {
            lastError = error.localizedDescription
            LCV22LogWrite("ID 刷新未接通：\(error.localizedDescription)",
                          category: .signing, level: .warning)
        }
    }

    private func persist(_ newSession: LCHostSession) {
        session = newSession
        if let data = try? JSONEncoder().encode(newSession) {
            LCKeychain.write(data, account: Self.sessionAccount)
        }
    }
}
