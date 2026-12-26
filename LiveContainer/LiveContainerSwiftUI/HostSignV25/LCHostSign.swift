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
    case server(String)
    var errorDescription: String? {
        switch self {
        case .backendNotWired: return "登录引擎尚未接入（合并时接）"
        case .cancelled: return "已取消"
        case .server(let msg): return msg
        }
    }
}

/// GSA 登录/续签后端接缝。实现方负责 SRP、2FA、证书/App ID 门户调用，
/// Anisette 头由调用方备好传入。2FA 回调：自动选首选方式后向 UI 要码。
protocol LCHostSignAuthBackend {
    func signIn(email: String, password: String,
                anisette: LCAnisetteHeaders,
                twoFactorCode: @escaping () async -> String?) async throws -> LCHostSession
    /// 用已有票据续签宿主自身（刷新签名），返回新到期时间。
    func refresh(session: LCHostSession,
                 anisette: LCAnisetteHeaders) async throws -> Date
}

/// 占位后端：合并前明确报错，不假装登录成功。
struct LCUnwiredAuthBackend: LCHostSignAuthBackend {
    func signIn(email: String, password: String, anisette: LCAnisetteHeaders,
                twoFactorCode: @escaping () async -> String?) async throws -> LCHostSession {
        throw LCHostSignError.backendNotWired
    }
    func refresh(session: LCHostSession, anisette: LCAnisetteHeaders) async throws -> Date {
        throw LCHostSignError.backendNotWired
    }
}

enum LCRefreshThreshold: String, CaseIterable, Identifiable {
    case always, oneDay, threeDays
    var id: String { rawValue }
    var label: String {
        switch self {
        case .always: return "每次都续"
        case .oneDay: return "剩 1 天"
        case .threeDays: return "剩 3 天"
        }
    }
    var seconds: TimeInterval {
        switch self {
        case .always: return .infinity
        case .oneDay: return 86_400
        case .threeDays: return 259_200
        }
    }
}

@MainActor
final class LCHostSignManager: ObservableObject {
    static let shared = LCHostSignManager()

    @Published private(set) var session: LCHostSession?
    @Published private(set) var busy = false
    @Published var lastError: String?
    /// 重装后 Keychain 残留的旧票据：首次启动提示用户选继续/清除（修 V20）。
    @Published var hasStaleSessionPrompt = false
    @Published var threshold: LCRefreshThreshold {
        didSet { UserDefaults.standard.set(threshold.rawValue, forKey: Self.thresholdKey) }
    }

    var backend: LCHostSignAuthBackend = LCGSAAuthBackend()

    private static let sessionAccount = "host.session"
    private static let seenKey = "LCV25HostSign.seenInstall"
    private static let thresholdKey = "LCV25HostSign.threshold"

    private init() {
        threshold = LCRefreshThreshold(
            rawValue: UserDefaults.standard.string(forKey: Self.thresholdKey) ?? "") ?? .always
        if let data = LCKeychain.read(account: Self.sessionAccount),
           let decoded = try? JSONDecoder().decode(LCHostSession.self, from: data) {
            session = decoded
            // 本次安装第一次见到旧票据 → 提示，而不是默默已登录。
            // seen 只在用户作出选择后落盘（accept/signOut/signIn 成功），
            // 否则提示还没选就杀进程，下次启动会默默已登录。
            if !UserDefaults.standard.bool(forKey: Self.seenKey) {
                hasStaleSessionPrompt = true
            }
        } else {
            UserDefaults.standard.set(true, forKey: Self.seenKey)
        }
    }

    var isLoggedIn: Bool { session != nil }

    func acceptStaleSession() {
        hasStaleSessionPrompt = false
        UserDefaults.standard.set(true, forKey: Self.seenKey)
    }

    func signIn(email: String, password: String,
                twoFactorCode: @escaping () async -> String?) async {
        guard !busy else { return }
        busy = true
        lastError = nil
        defer { busy = false }
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders()
            let newSession = try await backend.signIn(
                email: email, password: password,
                anisette: anisette, twoFactorCode: twoFactorCode)
            persist(newSession)
            hasStaleSessionPrompt = false
            UserDefaults.standard.set(true, forKey: Self.seenKey)
        } catch LCHostSignError.cancelled {
            lastError = nil   // 用户主动取消不算错误，不在设置页挂红字
        } catch {
            lastError = error.localizedDescription
        }
        // password 是值类型参数，函数返回即释放；全程不落盘
    }

    /// 登出：删全部会话票据。adi.pb 保留（设备身份，删了要重新激活）。
    func signOut() {
        LCKeychain.delete(account: Self.sessionAccount)
        session = nil
        hasStaleSessionPrompt = false
        lastError = nil
        UserDefaults.standard.set(true, forKey: Self.seenKey)
    }

    var needsRefresh: Bool {
        guard let expiry = session?.certExpiry else { return isLoggedIn }
        return expiry.timeIntervalSinceNow < threshold.seconds
    }

    func refreshIfNeeded(force: Bool = false) async {
        guard let session, !busy, force || needsRefresh else { return }
        busy = true
        lastError = nil
        defer { busy = false }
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
        }
    }

    private func persist(_ newSession: LCHostSession) {
        session = newSession
        if let data = try? JSONEncoder().encode(newSession) {
            LCKeychain.write(data, account: Self.sessionAccount)
        }
    }
}
