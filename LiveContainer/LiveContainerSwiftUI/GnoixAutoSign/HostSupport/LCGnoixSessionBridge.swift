// LCGnoixSessionBridge.swift — 缝合怪 V52
// ID 签名安装/刷新全走 Gnoix AutoSign 原链；咱们 ID 页登录的
// 会话与双槽配对在调用前同步进 Gnoix 存储，免二次登录。
// 密码不存、不传；只同步已有票据与配对。
import Foundation
import GnoixPluginKit

@MainActor
enum LCGnoixSessionBridge {
    static func syncFromHostSign() {
        let manager = AutoSignManager.shared
        if let session = LCHostSignManager.shared.session {
            SecureStore.set(session.authToken, for: "gnoix_apple_session_token")
            SecureStore.set(session.dsid, for: "gnoix_apple_dsid")
            SecureStore.set(session.email, for: "gnoix_apple_id")
            if let sk = session.sessionKey {
                SecureStore.set(sk.base64EncodedString(),
                                for: "gnoix_apple_session_sk")
            }
            if let c = session.sessionCookie {
                SecureStore.set(c.base64EncodedString(),
                                for: "gnoix_apple_session_c")
            }
            if manager.config.appleID != session.email {
                manager.config.appleID = session.email
                manager.saveConfig()
            }
            manager.isLoggedInApple = true
        }
        if let pairing = LCGnoixJITBridge.currentPairingFile() {
            manager.pairingFile = pairing
        }
    }
}
