// LCHostSign.swift — 缝合怪 V27 子任务B（登录换现成实现）
// 宿主 ID 登录/刷新状态机。Anisette 走 LCAnisetteV3（proven V3 协议），
// GSA 后端 LCGSAAuthBackend。红线：密码不落盘；票据只进 Keychain；
// 登出清全部票据与已导入证书；签名身份走证书页导入的 p12。
// V43：手动刷新与 ID 签名安装接同一桌面签名流水线
// （LCDesktopSignPipeline：门户 ensure → 重签 → OTA 安装）；
// 失败原因写进 lastError，不假装成功。

import Foundation

struct LCHostSession: Codable {
    let email: String
    let dsid: String
    let authToken: String        // 只存 Keychain
    let teamID: String?
    let certExpiry: Date?        // 当前签名证书到期，用于续签判断
    /// V42 门户：spd 里的 sk/c，apptokens 换 xcode.auth 票据要用。
    /// 只存 Keychain；旧会话没有这两项时门户会提示重新登录。
    var sessionKey: Data? = nil
    var sessionCookie: Data? = nil
}

enum LCHostSignError: LocalizedError {
    case backendNotWired
    case cancelled
    case environmentMismatch   // GSA -29004：换 Anisette 身份重试
    case needsResync(String)   // hsc 434：同身份 resync 后重试
    case certificateLimitReached  // 门户 7460：证书满，跳证书页选吊销
    case server(String)
    var errorDescription: String? {
        switch self {
        case .backendNotWired: return "登录引擎尚未接入（合并时接）"
        case .cancelled: return "已取消"
        case .environmentMismatch:
            return "Apple 拒绝了当前设备身份（-29004），与账号密码无关"
        case .needsResync: return "Apple 要求 Anisette resync（hsc 434）"
        case .certificateLimitReached:
            return "团队证书已满（门户上限），没法再生成新证书。去「证书」页选一张吊销，吊销后会自动续上生成。"
        case .server(let msg): return msg
        }
    }
}

/// V42 照 SideInstaller/isideload 上游 2FA 形态：需要验证码时先弹窗
/// 让用户选发送方式（受信任设备 / 受信任电话短信或语音），选完才发码，
/// 弹窗内输码提交；可重发/换方式/取消。回调每步调一次，带当前状态。
struct LCTrustedNumber: Identifiable, Equatable {
    let id: Int
    let label: String        // Apple 返回的打码号码，如 ••• ••• 1234
    let pushMode: String     // sms / voice（座机为 voice）
}

struct LCTwoFactorPrompt: Equatable {
    var numbers: [LCTrustedNumber] = []
    /// 码已发到哪里（nil = 还没发，先选方式）。
    var sentDescription: String?
    var lastError: String?
}

enum LCTwoFactorResponse {
    case submitCode(String)
    case sendToDevices
    case sendSMS(numberID: Int)
    case callNumber(numberID: Int)
    case resend
    case abort
}

/// GSA 登录/续签后端接缝。实现方负责 SRP、2FA、证书/App ID 门户调用，
/// Anisette 头由调用方备好传入。
protocol LCHostSignAuthBackend {
    func signIn(email: String, password: String,
                anisette: LCAnisetteHeaders,
                twoFactorPrompt: @escaping (LCTwoFactorPrompt) async -> LCTwoFactorResponse) async throws -> LCHostSession
    /// 用已有票据续签宿主自身（刷新签名）：门户 ensure → 宿主
    /// 副本重签 → OTA 覆盖安装。progress 报阶段；返回新到期
    /// 与实际团队（回填 session.teamID）。
    func refresh(session: LCHostSession,
                 anisette: LCAnisetteHeaders,
                 progress: @escaping LCStageProgress) async throws -> LCRefreshOutcome
}

/// 占位后端：合并前明确报错，不假装登录成功。
struct LCUnwiredAuthBackend: LCHostSignAuthBackend {
    func signIn(email: String, password: String, anisette: LCAnisetteHeaders,
                twoFactorPrompt: @escaping (LCTwoFactorPrompt) async -> LCTwoFactorResponse) async throws -> LCHostSession {
        throw LCHostSignError.backendNotWired
    }
    func refresh(session: LCHostSession, anisette: LCAnisetteHeaders,
                 progress: @escaping LCStageProgress) async throws -> LCRefreshOutcome {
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
    /// V39: 登录/刷新过程可见状态（界面不跳回，逐步显示）。
    @Published private(set) var statusText: String?
    /// V42: 非 nil 时 ID 页弹 2FA 窗口（选发送方式/输码）。
    @Published private(set) var twoFactorPrompt: LCTwoFactorPrompt?
    private var cancelRequested = false
    func cancelSignIn() { cancelRequested = true; respondTwoFactor(.abort) }
    /// V43: ID 签名安装/手动刷新流水线阶段（非 nil 时容器页
    /// 弹进度窗、ID 页状态区显示）；owner 决定哪个页面呈现。
    /// V44: 证书满（7460）标志 + 触发计数。界面监听 nonce 跳
    /// 证书二级页选吊销；吊销后 retryCertificateProvision 成功
    /// 才清标志。idPageVisible 决定由 ID 页还是容器胶囊负责跳。
    @Published private(set) var certLimitReached = false
    @Published private(set) var certLimitNonce = 0
    var idPageVisible = false
    func raiseCertLimit() {
        certLimitReached = true
        certLimitNonce += 1
        LCV22LogWrite("证书已满（7460），跳证书页选吊销", category: .signing, level: .warning)
    }
    /// V46: 门户已签应用（App IDs+描述文件合并），ID 页进入时拉。
    @Published private(set) var portalSignedApps: [LCPortalSignedApp] = []
    @Published private(set) var portalSignedAppsLoading = false
    @Published private(set) var portalSignedAppsError: String?
    @Published private(set) var pipelineStage: String?
    @Published private(set) var pipelineOwner: LCOtaOwner = .hostSign
    private var pipelineTask: Task<Void, Never>?
    func cancelPipeline() { pipelineTask?.cancel() }
    private var twoFactorContinuation: CheckedContinuation<LCTwoFactorResponse, Never>?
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

    /// V39 照 SideInstaller：-29004 是身份被拒，Apple 拒大多数新身份，
    /// 每台服务器最多试 20 个身份、最多两台公共服务器；试通的身份
    /// 与节点保存复用（adi.pb 留钥匙串、节点记 lastGood）。
    func signIn(email: String, password: String) async {
        guard !busy else { return }
        busy = true
        lastError = nil
        defer { busy = false; statusText = nil }
        cancelRequested = false
        let pool = LCAnisetteNodePool.shared
        // 错误分流（V40）：只有真 -29004 换身份；节点连不上换下一台
        // （不占身份名额）；密码错/账号/网络等其它错误立即停并报真实
        // 错误。最多两台服务器各 20 个身份（上游口径），可取消。
        var exhaustedServers = 0
        var triedIdentities = 0
        for node in pool.candidates() {
            if exhaustedServers >= 2 { break }
            var identity = 0
            var resynced = false
            while identity < 20 {
                if cancelRequested {
                    lastError = nil
                    statusText = nil
                    LCV22LogWrite("ID 登录已取消（已试 \(triedIdentities) 个身份）", category: .signing)
                    return
                }
                identity += 1
                do {
                    statusText = "连接 \(node.name)（身份 \(identity)/20，已试 \(triedIdentities) 个）…"
                    var anisette = try await LCAnisetteV3.shared.fetchHeaders(for: node)
                    while true {
                        do {
                            statusText = "正在验证账号（\(node.name)，身份 \(identity)/20）…"
                            let newSession = try await backend.signIn(
                                email: email, password: password, anisette: anisette,
                                twoFactorPrompt: { [weak self] prompt in
                                    await self?.presentTwoFactorPrompt(prompt) ?? .abort
                                })
                            persist(newSession)
                            hasStaleSessionPrompt = false
                            UserDefaults.standard.set(true, forKey: Self.seenKey)
                            pool.markGood(node)
                            LCV22LogWrite("ID 登录成功（\(node.name)，身份 \(identity)）",
                                          category: .signing)
                            // V44: 登录后自动确保证书（复用/生成）；
                            // 证书满跳证书页选吊销，其余失败如实报，
                            // 不推翻已成功的登录。
                            await ensureCertificateAfterLogin(
                                session: newSession, anisette: anisette)
                            return
                        } catch LCHostSignError.needsResync(let sim) where !resynced {
                            resynced = true
                            statusText = "Apple 要求 resync（hsc 434），同身份重试…"
                            LCV22LogWrite("ID 登录 hsc 434 resync：\(node.name) 身份 \(identity)",
                                          category: .signing, level: .warning)
                            anisette = try await LCAnisetteV3.shared.resyncHeaders(for: node, sim: sim)
                            continue
                        }
                    }
                } catch LCHostSignError.environmentMismatch {
                    triedIdentities += 1
                    statusText = "身份被 Apple 拒绝（-29004，已试 \(triedIdentities) 个），换新身份…"
                    LCV22LogWrite("ID 登录身份被拒 ec=-29004：\(node.name) 身份 \(identity)/20，换身份",
                                  category: .signing, level: .warning)
                    LCAnisetteV3.shared.rotateIdentity(for: node)
                    continue
                } catch LCHostSignError.cancelled {
                    lastError = nil
                    return
                } catch let error as LCAnisetteError {
                    // 节点自身故障：换下一台，不轮身份、不误报密码问题。
                    LCV22LogWrite("ID 登录节点故障：\(node.name) \(error.localizedDescription)，换节点",
                                  category: .signing, level: .warning)
                    pool.markBad(node)
                    break
                } catch {
                    lastError = error.localizedDescription
                    LCV22LogWrite("ID 登录失败（已试 \(triedIdentities) 个身份）：\(error.localizedDescription)",
                                  category: .signing, level: .error)
                    return
                }
            }
            if identity >= 20 { exhaustedServers += 1; pool.markBad(node) }
        }
        lastError = "已试 \(triedIdentities) 个设备身份都被 Apple 拒绝（-29004），与账号密码无关。稍后再试或在下面换节点。"
        LCV22LogWrite("ID 登录失败：身份重试耗尽（共 \(triedIdentities) 个身份）",
                      category: .signing, level: .error)
        // password 是值类型参数，函数返回即释放；全程不落盘、不上传
    }

    /// V44 登录后自动确保证书：选团队（session.teamID 优先，
    /// 没有取第一个并回填）→ LCCertProvisioner。证书满置标志
    /// 跳证书页；其余失败写 lastError，登录本身保持成功。
    private func ensureCertificateAfterLogin(session newSession: LCHostSession,
                                             anisette: LCAnisetteHeaders) async {
        statusText = "登录成功，正在确保证书…"
        do {
            let portal = LCDeveloperPortal(session: newSession)
            let teams = try await portal.listTeams(anisette: anisette)
            guard let team = teams.first(where: { $0.id == newSession.teamID }) ?? teams.first
            else {
                lastError = "登录成功，但门户里没有团队，没法生成证书。免费账号一般会自动有个人团队，稍后在「证书」页刷新看看。"
                return
            }
            _ = try await LCCertProvisioner.ensureIdentity(
                session: newSession, portal: portal, team: team, anisette: anisette,
                progress: { [weak self] stage in self?.statusText = stage })
            certLimitReached = false
            if newSession.teamID != team.id {
                persist(LCHostSession(
                    email: newSession.email, dsid: newSession.dsid,
                    authToken: newSession.authToken, teamID: team.id,
                    certExpiry: newSession.certExpiry,
                    sessionKey: newSession.sessionKey,
                    sessionCookie: newSession.sessionCookie))
            }
            statusText = "登录成功，证书已就绪。"
        } catch LCHostSignError.certificateLimitReached {
            lastError = LCHostSignError.certificateLimitReached.errorDescription
            raiseCertLimit()
        } catch {
            lastError = "登录成功，但证书自动生成失败：\(error.localizedDescription)"
            LCV22LogWrite("登录后证书确保失败：\(error.localizedDescription)",
                          category: .signing, level: .warning)
        }
    }

    /// V44 证书页吊销一张后自动续上生成；也供证书页手动
    /// 「自动生成证书」按钮用。成功清 certLimitReached。
    @discardableResult
    func retryCertificateProvision() async -> Bool {
        guard let session, !busy else { return false }
        busy = true
        defer { busy = false; statusText = nil }
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders()
            let portal = LCDeveloperPortal(session: session)
            let teams = try await portal.listTeams(anisette: anisette)
            guard let team = teams.first(where: { $0.id == session.teamID }) ?? teams.first
            else {
                lastError = "门户里没有团队，没法生成证书。"
                return false
            }
            _ = try await LCCertProvisioner.ensureIdentity(
                session: session, portal: portal, team: team, anisette: anisette,
                progress: { [weak self] stage in self?.statusText = stage })
            certLimitReached = false
            lastError = nil
            statusText = "证书已生成。"
            LCV22LogWrite("证书自动生成已完成（吊销后续上/手动触发）", category: .signing)
            return true
        } catch LCHostSignError.certificateLimitReached {
            lastError = LCHostSignError.certificateLimitReached.errorDescription
            raiseCertLimit()
            return false
        } catch {
            lastError = "证书生成失败：\(error.localizedDescription)"
            LCV22LogWrite("证书自动生成失败：\(error.localizedDescription)",
                          category: .signing, level: .warning)
            return false
        }
    }

    private func presentTwoFactorPrompt(_ prompt: LCTwoFactorPrompt) async -> LCTwoFactorResponse {
        statusText = prompt.sentDescription.map { "验证码已发送到\($0)，在弹窗里输入" }
            ?? "需要双重认证，在弹窗里选验证码发到哪里"
        twoFactorPrompt = prompt
        let response = await withCheckedContinuation { continuation in
            twoFactorContinuation = continuation
        }
        twoFactorPrompt = nil
        statusText = "处理双重认证…"
        return response
    }

    func respondTwoFactor(_ response: LCTwoFactorResponse) {
        twoFactorContinuation?.resume(returning: response)
        twoFactorContinuation = nil
        twoFactorPrompt = nil
    }

    /// 登出：删全部会话票据含钥匙串 adi.pb 身份（V39 规格），
    /// V43 连带清已导入签名证书（host.certificate.* 与
    /// LCCertificateData/Password/UpdateDate，含 standard
    /// defaults 里设置页写的那份密码），不留可继续签名的私钥。
    func signOut() {
        LCKeychain.delete(account: Self.sessionAccount)
        LCKeychain.delete(account: "host.certificate.p12")
        LCKeychain.delete(account: "host.certificate.password")
        LCCertProvisioner.purgeGeneratedKeys()
        certLimitReached = false
        for key in ["LCCertificateData", "LCCertificatePassword", "LCCertificateUpdateDate"] {
            LCUtils.appGroupUserDefault.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        LCAnisetteV3.shared.purgeIdentities(nodes: LCAnisetteNodePool.shared.allNodes)
        session = nil
        hasStaleSessionPrompt = false
        lastError = nil
        statusText = nil
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        LCV22LogWrite("ID 已登出，票据、身份与已导入证书已清除", category: .signing)
    }

    /// 宿主 embedded.mobileprovision 解析出的 plist 字典。
    nonisolated static func hostProvisionPlist() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>") else { return nil }
        let plistText = String(text[start.lowerBound..<end.upperBound])
        guard let plistData = plistText.data(using: .utf8) else { return nil }
        return try? PropertyListSerialization.propertyList(
            from: plistData, options: [], format: nil) as? [String: Any]
    }

    /// 宿主当前签名真实到期：读 ExpirationDate，不编数。
    nonisolated static func hostProvisionExpiry() -> Date? {
        hostProvisionPlist()?["ExpirationDate"] as? Date
    }

    /// V46: 本机真 UDID——当前描述文件 ProvisionedDevices 里
    /// 就是装机时注册的真 UDID（SideInstaller/SideStore 签的
    /// 都带）。只认 UDID 格式，不拿别的标识冒充。
    nonisolated static func hostProvisionUDID() -> String? {
        let devices = hostProvisionPlist()?["ProvisionedDevices"] as? [String] ?? []
        return devices.first {
            PairingFile.isValidUDIDFormat($0) && $0.allSatisfy { $0.isHexDigit || $0 == "-" }
        }
    }

    /// 当前描述文件所属团队（判断本机是否已注册在该团队）。
    nonisolated static func hostProvisionTeamID() -> String? {
        (hostProvisionPlist()?["TeamIdentifier"] as? [String])?.first
    }

    /// V46: 登录后从门户拉团队 App IDs + 描述文件列已签应用，
    /// 与本机注册表合并（同 identifier 注册表名字/到期优先）。
    /// 拉不到如实报错，不假空。
    func loadPortalSignedApps() async {
        guard let session, !portalSignedAppsLoading else { return }
        portalSignedAppsLoading = true
        defer { portalSignedAppsLoading = false }
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders()
            let portal = LCDeveloperPortal(session: session)
            let teams = try await portal.listTeams(anisette: anisette)
            guard let team = teams.first(where: { $0.id == session.teamID }) ?? teams.first else {
                throw LCHostSignError.server("门户里没有团队，拉不到已签应用")
            }
            async let appIDsTask = portal.listAppIDs(teamID: team.id, anisette: anisette)
            async let profilesTask = portal.listProfiles(teamID: team.id, anisette: anisette)
            let appIDs = try await appIDsTask
            let profiles = try await profilesTask
            let registry = LCDesktopSignRegistry.load()
            portalSignedApps = appIDs.map { appID in
                let profile = profiles.first { $0.appIDID == appID.id && !appID.id.isEmpty }
                let local = registry.first {
                    $0.appIDIdentifier == appID.identifier || $0.bundleID == appID.identifier
                }
                return LCPortalSignedApp(
                    name: local?.name ?? (appID.name.isEmpty ? appID.identifier : appID.name),
                    identifier: appID.identifier,
                    expiry: (local?.expiry ?? nil) ?? profile?.expiry ?? appID.expiry,
                    isLocal: local != nil)
            }.sorted { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }
            portalSignedAppsError = nil
            LCV22LogWrite("门户已签应用拉取完成：App ID \(appIDs.count) 个，描述文件 \(profiles.count) 个",
                          category: .signing)
        } catch {
            portalSignedAppsError = "已签应用拉取失败：\(error.localizedDescription)"
            LCV22LogWrite("门户已签应用拉取失败：\(error.localizedDescription)",
                          category: .signing, level: .warning)
        }
    }

    var signingDaysRemaining: Int? {
        guard let expiry = Self.hostProvisionExpiry() else { return nil }
        return max(0, Int(ceil(expiry.timeIntervalSinceNow / 86_400)))
    }

    var needsRefresh: Bool {
        guard let expiry = session?.certExpiry else { return isLoggedIn }
        return expiry.timeIntervalSinceNow < threshold.seconds
    }

    /// ID 页「手动刷新签名」入口：存 Task 供取消按钮用。
    func startManualRefresh() {
        guard !busy else { return }
        pipelineTask = Task { [weak self] in
            guard await LCCellularGuide.shared.prepareIfNeeded(action: "手动刷新签名") else {
                self?.pipelineTask = nil
                return
            }
            await self?.refreshIfNeeded(force: true)
            self?.pipelineTask = nil
        }
    }

    func refreshIfNeeded(force: Bool = false) async {
        guard let session, !busy, force || needsRefresh else { return }
        busy = true
        lastError = nil
        pipelineOwner = .hostSign
        statusText = "正在刷新签名…"
        pipelineStage = statusText
        defer { busy = false; statusText = nil; pipelineStage = nil }
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders()
            let outcome = try await backend.refresh(
                session: session, anisette: anisette,
                progress: { [weak self] stage in
                    self?.statusText = stage
                    self?.pipelineStage = stage
                })
            // 回写保留 sessionKey/sessionCookie（旧版回写丢了
            // 门户票据材料，刷新一次门户就废），团队回填实际值。
            let updated = LCHostSession(
                email: session.email, dsid: session.dsid,
                authToken: session.authToken,
                teamID: outcome.teamID ?? session.teamID,
                certExpiry: outcome.expiry ?? session.certExpiry,
                sessionKey: session.sessionKey,
                sessionCookie: session.sessionCookie)
            persist(updated)
            LCV22LogWrite("ID 手动刷新已交给系统安装，到期 \(outcome.expiry.map { "\($0)" } ?? "未知")",
                          category: .signing)
        } catch LCHostSignError.certificateLimitReached {
            lastError = LCHostSignError.certificateLimitReached.errorDescription
            raiseCertLimit()
        } catch LCHostSignError.cancelled {
            lastError = nil
            LCV22LogWrite("ID 手动刷新已取消", category: .signing)
        } catch {
            lastError = error.localizedDescription
            LCV22LogWrite("ID 手动刷新失败：\(error.localizedDescription)",
                          category: .signing, level: .warning)
        }
    }

    /// V43 ID 签名安装入口（容器页 + 菜单选 IPA 后调用）：同一
    /// 流水线，identifier 加团队后缀。进度走 pipelineStage
    /// （容器页进度窗），失败写 lastError 由调用方弹窗。
    func installIPAForDesktop(at url: URL) {
        guard let session, !busy else { return }
        busy = true
        lastError = nil
        pipelineOwner = .appList
        statusText = "正在准备 ID 签名安装…"
        // pipelineStage 等蜂窝引导过完再设，免得容器页进度窗
        // 与引导窗两个 sheet 互相吞呈现。
        pipelineTask = Task { [weak self] in
            guard let self else { return }
            guard await LCCellularGuide.shared.prepareIfNeeded(action: "ID 签名安装") else {
                self.busy = false
                self.statusText = nil
                self.pipelineStage = nil
                self.pipelineTask = nil
                return
            }
            defer {
                self.busy = false
                self.statusText = nil
                self.pipelineStage = nil
                self.pipelineTask = nil
            }
            self.pipelineStage = self.statusText
            do {
                let anisette = try await LCAnisetteV3.shared.fetchHeaders()
                let result = try await LCDesktopSignPipeline.installIPA(
                    at: url, session: session, anisette: anisette,
                    progress: { [weak self] stage in
                        self?.statusText = stage
                        self?.pipelineStage = stage
                    })
                if session.teamID != result.teamID {
                    self.persist(LCHostSession(
                        email: session.email, dsid: session.dsid,
                        authToken: session.authToken, teamID: result.teamID,
                        certExpiry: session.certExpiry,
                        sessionKey: session.sessionKey,
                        sessionCookie: session.sessionCookie))
                }
                LCV22LogWrite("ID 签名安装已交给系统安装：\(result.appName)（\(result.bundleID)）",
                              category: .signing)
            } catch LCHostSignError.certificateLimitReached {
                self.lastError = LCHostSignError.certificateLimitReached.errorDescription
                self.raiseCertLimit()
            } catch LCHostSignError.cancelled {
                self.lastError = nil
                LCV22LogWrite("ID 签名安装已取消", category: .signing)
            } catch {
                self.lastError = error.localizedDescription
                LCV22LogWrite("ID 签名安装失败：\(error.localizedDescription)",
                              category: .signing, level: .error)
            }
        }
    }

    private func persist(_ newSession: LCHostSession) {
        session = newSession
        if let data = try? JSONEncoder().encode(newSession) {
            LCKeychain.write(data, account: Self.sessionAccount)
        }
    }
}
