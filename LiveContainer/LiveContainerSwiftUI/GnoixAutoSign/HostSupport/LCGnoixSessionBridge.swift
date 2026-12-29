// LCGnoixSessionBridge.swift — 缝合怪 V53
// 咱们 ID 页登录会话/团队/配对真正接入 Gnoix 签名链：
// 票据登记进 AppleAuthService 长效票据存储并回读验证，
// 同步结果落盘日志（不记任何票据内容）。密码不存、不传。
import Foundation
import GnoixPluginKit

@MainActor
enum LCGnoixSessionBridge {
    @discardableResult
    static func syncFromHostSign() -> Bool {
        let manager = AutoSignManager.shared
        guard let session = LCHostSignManager.shared.session else {
            LCV22LogWrite("缝合怪 会话同步：缝合怪未登录，无会话可同步",
                          category: .signing, level: .warning)
            return false
        }
        let adopted = AppleAuthService.shared.adoptHostSession(
            appleID: session.email, dsid: session.dsid,
            idmsToken: session.authToken,
            sessionKey: session.sessionKey,
            identityCookie: session.sessionCookie,
            anisetteNodeURL: session.anisetteNodeURL,
            anisetteIdentifier: session.anisetteIdentifier)
        if manager.config.appleID != session.email {
            manager.config.appleID = session.email
        }
        // Anisette 节点跟咱们登录用的节点走，身份一致，
        // 避免 Gnoix 默认节点身份不同 apptokens -22411。
        if let nodeURL = session.anisetteNodeURL, !nodeURL.isEmpty {
            manager.config.anisetteServerURL = nodeURL
            // V54: 身份固定远程节点同登录身份，端内/混合
            // 身份与登录票据不匹配会刷新断连接。
            manager.config.anisetteMode = .remoteOnly
        }
        manager.saveConfig()
        if let teamID = session.teamID, !teamID.isEmpty {
            SecureStore.set(teamID, for: "gnoix_apple_team_id")
            UserDefaults.standard.set(teamID, forKey: "gnoix_apple_team_id")
            manager.certInfo.teamID = teamID
        }
        manager.isLoggedInApple = adopted
        UserDefaults.standard.set(adopted, forKey: "gnoix_is_logged_in_apple")
        var pairingOK = false
        if let pairing = LCGnoixJITBridge.currentPairingFile() {
            pairingOK = manager.savePairingFile(pairing)
            if !pairingOK { manager.pairingFile = pairing }
        }
        let certPresent = LCKeychain.read(account: "host.certificate.p12") != nil
        LCV22LogWrite(
            "缝合怪 会话同步：票据\(adopted ? "已登记并回读验证" : "登记后回读失败")"
            + "，团队\(session.teamID == nil ? "无" : "已同步")"
            + "，配对\(pairingOK ? "已同步" : "无/未落盘")"
            + "，本机证书\(certPresent ? "有" : "无")",
            category: .signing,
            level: adopted ? .info : .warning)
        return adopted
    }
}
