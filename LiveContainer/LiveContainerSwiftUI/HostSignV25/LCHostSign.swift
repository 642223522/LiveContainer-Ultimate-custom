// LCHostSign.swift — 缝合怪 V27 子任务B（登录换现成实现）
// 宿主 ID 登录/刷新状态机。Anisette 走 LCAnisetteV3（proven V3 协议），
// GSA 后端 LCGSAAuthBackend。红线：密码不落盘；票据只进 Keychain；
// 登出清全部票据与已导入证书；签名身份走证书页导入的 p12。
// V52：手动刷新与 ID 签名安装全走自有链（V79），
// 咱们旧 ensure 桌面流水线已删；失败写 lastError。

import BackgroundTasks
import Combine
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
    /// V53: 登录试通的 Anisette 节点。apptokens 换票必须同
    /// 节点同身份，换节点身份 apptokens 报 -22411 登录像掉了。
    var anisetteNodeURL: String? = nil
    /// V75: 登录时的 Anisette identifier。apptokens 票据绑
    /// 登录身份，identifier 漂移（沙盒 defaults 与钥匙串
    /// 镜像不一致、覆盖安装换沙盒）就 ec=-22411 看着像
    /// 登录掉了。记进会话，门户换票前对不上就恢复它。
    var anisetteIdentifier: String? = nil
    /// V78: 静默重登材料。别家（SideStore/Gnoix）靠存密码
    /// 静默重登保登录；咱们不存密码，只存 SRP 派生钥匙
    /// P=PBKDF2(密码,salt,i)（32 字节，存 Keychain 三路
    /// 镜像同票据）。P 不是密码、反推不出密码，只能对本
    /// 账号跑 GSA SRP 换新票据；salt/i/sp 一并记，服务器
    /// 参数变了（改密码）就停用、如实要手动重登。
    /// GsIdmsToken 本身几小时就过期（apptokens -22411），
    /// 不静默重登登录必然掉——V74-V77 只保身份保不住票。
    var srpDerivedKey: Data? = nil
    var srpSalt: Data? = nil
    var srpIterations: Int? = nil
    var srpProtocol: String? = nil
    /// 登录时输入的账号原样（email 字段可能是 acname，
    /// SRP 的 u/M1 必须用输入原样）。
    var loginAccount: String? = nil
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
    /// V78: 用存下的 SRP 派生钥匙静默重登换新票据
    /// （不存密码、不过 2FA 弹窗；服务器再要 2FA 就失败
    /// 如实报，不硬闯）。
    func reauthenticate(session: LCHostSession,
                        anisette: LCAnisetteHeaders) async throws -> LCHostSession
}

/// 占位后端：合并前明确报错，不假装登录成功。
struct LCUnwiredAuthBackend: LCHostSignAuthBackend {
    func signIn(email: String, password: String, anisette: LCAnisetteHeaders,
                twoFactorPrompt: @escaping (LCTwoFactorPrompt) async -> LCTwoFactorResponse) async throws -> LCHostSession {
        throw LCHostSignError.backendNotWired
    }
    func reauthenticate(session: LCHostSession,
                        anisette: LCAnisetteHeaders) async throws -> LCHostSession {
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
    /// V47: 本机已签应用（缝合怪自身 + ID 签名安装注册表），
    /// ID 页显示，照 SideStore 刷新界面；门户团队列表在开发者
    /// 门户页，不再混进这里。appex 并到主应用不单独占行。
    @Published private(set) var localSignedApps: [LCPortalSignedApp] = []
    @Published private(set) var pipelineStage: String?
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
            // V74: 登录留住——覆盖安装/换签名后旧票据直接继续用，
            // 不再弹残留票据选择（误点清除就是登出）。
            UserDefaults.standard.set(true, forKey: Self.seenKey)
        } else if let recovered = LCOwnTicketStore.persistedSession() {
            // V74/V79: 长效票据恢复会话，派生钥匙一并恢复。
            session = recovered
            if let data = try? JSONEncoder().encode(recovered) {
                LCKeychain.write(data, account: Self.sessionAccount)
            }
            UserDefaults.standard.set(true, forKey: Self.seenKey)
            LCV22LogWrite("登录会话已从长效票据恢复，免重登",
                          category: .signing)
        } else {
            UserDefaults.standard.set(true, forKey: Self.seenKey)
        }
    }

    var isLoggedIn: Bool { session != nil }

    /// V74: 登录不是真掉、是会话没拉出来——init 只拉一次，
    /// 后台/锁屏时钥匙串与沙盒镜像读不到就把 nil 缓存到底，
    /// 前台看着像登出（票据其实还在，退出重登直接激活）。
    /// 胶囊/ID 页出现时重试拉取：host.session 三路镜像优先，
    /// 没有再从长效票据重建回写。
    func reloadSessionIfNeeded() {
        guard session == nil, !busy else { return }
        if let data = LCKeychain.read(account: Self.sessionAccount),
           let decoded = try? JSONDecoder().decode(
               LCHostSession.self, from: data) {
            session = decoded
            UserDefaults.standard.set(true, forKey: Self.seenKey)
            LCV22LogWrite("登录会话重试拉取成功", category: .signing)
            return
        }
        if let recovered = LCOwnTicketStore.persistedSession() {
            session = recovered
            if let data = try? JSONEncoder().encode(recovered) {
                LCKeychain.write(data, account: Self.sessionAccount)
            }
            UserDefaults.standard.set(true, forKey: Self.seenKey)
            LCV22LogWrite("登录会话已从长效票据恢复，免重登",
                          category: .signing)
        }
    }

    /// V75: 门户换票在别的节点成功（原节点身份被拒
    /// -22411）→ 把会话节点更新到能用的节点并落盘，
    /// 下次直接走它，不再每回先撞 -22411。
    func adoptRecoveredAnisetteNode(_ url: String, dsid: String) {
        guard var current = session, current.dsid == dsid,
              current.anisetteNodeURL != url else { return }
        current.anisetteNodeURL = url
        current.anisetteIdentifier =
            LCAnisetteV3.shared.identifier.uuidString
        persist(current)
        // V79: 换票试通的节点+身份同步记为试通身份，
        // 登出重登直接先用它，不再从随机身份试起。
        LCAnisetteV3.shared.recordProvenIdentity(
            identifier: current.anisetteIdentifier ?? "",
            nodeURL: url,
            nodeName: LCAnisetteNodePool.shared.allNodes
                .first { $0.url == url }?.name
                ?? URL(string: url)?.host ?? "未知节点")
        LCV22LogWrite("门户票据已在其它节点换通，会话节点已更新",
                      category: .signing)
    }

    /// V75: 旧会话没记登录身份（V74 及以前登录的）→
    /// 门户换票成功时把当前节点+身份补记进会话落盘，
    /// 之后漂移能恢复，不用等下次重登才有绑定。
    func backfillAnisetteBinding(nodeURL: String, dsid: String) {
        guard var current = session, current.dsid == dsid,
              current.anisetteIdentifier == nil else { return }
        if current.anisetteNodeURL == nil {
            current.anisetteNodeURL = nodeURL
        }
        current.anisetteIdentifier =
            LCAnisetteV3.shared.identifier.uuidString
        persist(current)
        // V79: 补记的绑定同样是换票试通的，记为试通
        // 身份供登出重登先用。
        let provenURL = current.anisetteNodeURL ?? nodeURL
        LCAnisetteV3.shared.recordProvenIdentity(
            identifier: current.anisetteIdentifier ?? "",
            nodeURL: provenURL,
            nodeName: LCAnisetteNodePool.shared.allNodes
                .first { $0.url == provenURL }?.name
                ?? URL(string: provenURL)?.host ?? "未知节点")
        LCV22LogWrite("登录身份绑定已补记（节点+identifier）",
                      category: .signing)
    }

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
        // V79: 有试通身份记录且其 adi_pb 还在，先恢复
        // identifier、试通节点排第一，别每次从当前
        // 随机/漂移身份试起。手动固定了别的节点时尊重
        // 固定、不恢复；固定正好是试通节点才恢复。
        // adi_pb 不在了记录已失效，清掉免得日后拿别的
        // 身份的 adi 配试通 identifier。试通节点不在
        // 自动候选（Android ADI/自定义已删）时不恢复、
        // 记录保留，用户固定它时还能用。
        var nodes = pool.candidates()
        let anisetteV3 = LCAnisetteV3.shared
        if let proven = anisetteV3.provenIdentity {
            let provenNode = pool.allNodes
                .first { $0.url == proven.nodeURL }
            if !anisetteV3.hasStoredIdentity(
                forNodeURL: proven.nodeURL) {
                anisetteV3.clearProvenIdentity(
                    nodeName: provenNode?.name)
            } else if let pinned = pool.pinnedURL {
                if pinned == proven.nodeURL {
                    anisetteV3.restoreProvenIdentity(
                        nodeName: provenNode?.name
                            ?? URL(string: pinned)?.host
                            ?? "未知节点")
                } else {
                    LCV22LogWrite(
                        "已手动固定节点，尊重固定，本次不恢复试通身份",
                        category: .signing)
                }
            } else if let provenNode, provenNode.autoEligible {
                anisetteV3.restoreProvenIdentity(
                    nodeName: provenNode.name)
                // 显式登录试通节点恒第一：冷却中也排最前
                // （节点真连不上只是换下一台，不轮身份）。
                nodes.removeAll { $0.url == provenNode.url }
                nodes.insert(provenNode, at: 0)
            } else {
                LCV22LogWrite(
                    "试通节点不在自动候选，本次不恢复试通身份",
                    category: .signing, level: .warning)
            }
        }
        for node in nodes {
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
                            var newSession = try await backend.signIn(
                                email: email, password: password, anisette: anisette,
                                twoFactorPrompt: { [weak self] prompt in
                                    await self?.presentTwoFactorPrompt(prompt) ?? .abort
                                })
                            newSession.anisetteNodeURL = node.url
                            newSession.anisetteIdentifier =
                                LCAnisetteV3.shared.identifier.uuidString
                            persist(newSession)
                            hasStaleSessionPrompt = false
                            UserDefaults.standard.set(true, forKey: Self.seenKey)
                            pool.markGood(node)
                            // V79: 成功身份独立记录，登出/
                            // 轮换后重登先恢复它先试。
                            LCAnisetteV3.shared
                                .recordProvenIdentity(node: node)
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
                var updated = newSession
                updated = LCHostSession(
                    email: updated.email, dsid: updated.dsid,
                    authToken: updated.authToken, teamID: team.id,
                    certExpiry: updated.certExpiry,
                    sessionKey: updated.sessionKey,
                    sessionCookie: updated.sessionCookie,
                    anisetteNodeURL: updated.anisetteNodeURL,
                    anisetteIdentifier: updated.anisetteIdentifier,
                    srpDerivedKey: updated.srpDerivedKey,
                    srpSalt: updated.srpSalt,
                    srpIterations: updated.srpIterations,
                    srpProtocol: updated.srpProtocol,
                    loginAccount: updated.loginAccount)
                persist(updated)
            }
            statusText = "登录成功，证书已就绪。"
        } catch LCHostSignError.certificateLimitReached {
            statusText = nil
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
            let anisette = try await LCAnisetteV3.shared.fetchHeaders(sessionNodeURL: session.anisetteNodeURL)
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
            statusText = nil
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

    /// V59: 复用失败是否值得再点一次（票据/网络类临时
    /// 错误 true；真无匹配私钥 false，弹窗不再给复用按钮，
    /// 明说导入备份，绝不死循环）。
    var lastReuseCanRetry = false

    /// 只复用已有证书（全来源私钥/p12 匹配），绝不吊销。
    @discardableResult
    func reuseExistingCertificate() async -> Bool {
        guard let session, !busy else {
            lastReuseCanRetry = true
            return false
        }
        busy = true
        defer { busy = false; statusText = nil }
        do {
            statusText = "正在复用已有证书…"
            let anisette = try await LCAnisetteV3.shared.fetchHeaders(sessionNodeURL: session.anisetteNodeURL)
            let portal = LCDeveloperPortal(session: session)
            let teams = try await portal.listTeams(anisette: anisette)
            guard let team = teams.first(where: { $0.id == session.teamID }) ?? teams.first else {
                lastError = "门户里没有团队。"
                lastReuseCanRetry = true
                return false
            }
            let result = try await LCCertProvisioner.reuseOnlyIdentity(
                portal: portal, team: team, anisette: anisette)
            guard result.identity != nil else {
                lastError = result.reason
                lastReuseCanRetry = false
                return false
            }
            certLimitReached = false
            lastError = nil
            statusText = "已复用已有证书。"
            return true
        } catch {
            // apptokens 非零/网络类：真实错误落日志，可重试一次，
            // 但弹窗只弹一次（见容器页 alert 处理）。
            lastError = "复用已有证书失败：\(error.localizedDescription)。不会吊销之前的证书。"
            lastReuseCanRetry = true
            LCV22LogWrite("复用已有证书失败：\(error.localizedDescription)",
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

    /// V78: 票据过期（apptokens -22411）静默重登。
    /// 同一身份同节点用派生钥匙跑 SRP 换新票据落盘+
    /// 同步签名链；10 分钟内只试一次防风控/死循环；
    /// 没存钥匙（旧版登录的）返回 nil，老老实实要重登
    /// 一次，之后就有钥匙了。并发合并成一趟。
    private var reauthTask: Task<LCHostSession?, Never>?
    private var lastReauthAttempt: Date?
    func reauthenticateIfPossible() async -> LCHostSession? {
        // 节流先判：静默重登内部验票若再撞 -22411 会
        // 回到这里，join 自己那趟任务就是死锁。
        if let last = lastReauthAttempt,
           Date().timeIntervalSince(last) < 600 { return nil }
        if let reauthTask { return await reauthTask.value }
        guard let current = session,
              current.srpDerivedKey != nil,
              !(current.loginAccount ?? "").isEmpty else { return nil }
        lastReauthAttempt = Date()
        let task = Task<LCHostSession?, Never> { [weak self] in
            guard let self else { return nil }
            defer { self.reauthTask = nil }
            do {
                let anisette = try await LCAnisetteV3.shared
                    .fetchHeaders(sessionNodeURL: current.anisetteNodeURL)
                var fresh = try await self.backend.reauthenticate(
                    session: current, anisette: anisette)
                fresh.anisetteNodeURL = anisette.node.url
                fresh.anisetteIdentifier =
                    LCAnisetteV3.shared.identifier.uuidString
                // 团队/证书到期沿用旧会话，不推翻已确保证书。
                fresh = LCHostSession(
                    email: fresh.email, dsid: fresh.dsid,
                    authToken: fresh.authToken,
                    teamID: current.teamID ?? fresh.teamID,
                    certExpiry: current.certExpiry,
                    sessionKey: fresh.sessionKey,
                    sessionCookie: fresh.sessionCookie,
                    anisetteNodeURL: fresh.anisetteNodeURL,
                    anisetteIdentifier: fresh.anisetteIdentifier,
                    srpDerivedKey: fresh.srpDerivedKey,
                    srpSalt: fresh.srpSalt,
                    srpIterations: fresh.srpIterations,
                    srpProtocol: fresh.srpProtocol,
                    loginAccount: fresh.loginAccount)
                self.persist(fresh)
                // V79: 静默重登同样是登录试通，更新试通
                // 身份记录（节点可能已切换）。
                LCAnisetteV3.shared.recordProvenIdentity(
                    node: anisette.node)
                LCV22LogWrite("票据过期已静默重登换新票（派生钥匙，未存密码）",
                              category: .signing)
                return fresh
            } catch {
                LCV22LogWrite("静默重登失败（票据保留）：\(error.localizedDescription)",
                              category: .signing, level: .warning)
                return nil
            }
        }
        reauthTask = task
        return await task.value
    }

    /// 登出：只删会话票据。V50 修：证书 p12 与生成私钥必须保留
    /// （同试通身份口径）——V43 登出连带清证书私钥，导致每次
    /// 重登都生成新私钥、新申请一张证书，免费团队 2 张很快满。
    /// 保留后重登先复用本机证书/私钥匹配门户证书，不占名额。
    func signOut() {
        LCKeychain.delete(account: Self.sessionAccount)
        // V56: 签名链票据（SecureStore + Vault 长效票据）一并
        // 清，只清票据：试通身份 adi.pb、证书与生成私钥保留
        // （既有口径）。此前只清宿主会话，签名链还留着已登出
        // 账号的票据能继续刷新。
        LCOwnTicketStore.clear()
        certLimitReached = false
        // V49 用户定：登出不清试通身份（adi.pb 保留），重登先用
        // 保存的身份，身份真失效（-29004）才轮换。只清票据。
        session = nil
        hasStaleSessionPrompt = false
        lastError = nil
        statusText = nil
        UserDefaults.standard.set(true, forKey: Self.seenKey)
        LCV22LogWrite("ID 已登出，票据已清除（试通身份与签名证书私钥保留，重登复用）", category: .signing)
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

    /// V84: 本机装没装这个 bundleID（LSApplicationProxy
    /// 运行时查，私有类不硬链接）。nil=查不了，保留显示。
    nonisolated static func isAppInstalled(bundleID: String) -> Bool? {
        guard let cls = NSClassFromString("LSApplicationProxy")
            as? NSObject.Type else { return nil }
        let sel = NSSelectorFromString("applicationProxyForIdentifier:")
        guard cls.responds(to: sel),
              let proxy = cls.perform(sel, with: bundleID)?
                .takeUnretainedValue() as? NSObject else {
            return false
        }
        if proxy.responds(to: NSSelectorFromString("isInstalled")),
           let installed = proxy.value(forKey: "isInstalled") as? Bool {
            return installed
        }
        return proxy.value(forKey: "bundleURL") != nil
    }

    /// V47: 本机已签应用 = 缝合怪自身（读当前描述文件到期）
    /// + ID 签名安装/手动刷新注册表。扩展 appex（bundleID 是
    /// 另一行 bundleID 加后缀）并到主应用，不单独占行。
    func reloadLocalSignedApps() {
        let hostBundleID = Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
        let hostName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "缝合怪"
        var rows: [LCPortalSignedApp] = [LCPortalSignedApp(
            name: hostName, identifier: hostBundleID,
            expiry: [Self.hostProvisionExpiry(),
                     UserDefaults.standard.object(forKey: "LCRefreshedProfileExpiry") as? Date,
                     session?.certExpiry].compactMap { $0 }.max(),
            isLocal: true,
            iconData: nil)]
        let registry = LCDesktopSignRegistry.load()
        let installed = LCOwnInstalledRegistry.load()
        for entry in registry {
            // V84: 本机已签只显示 ID 签的。p12 旧记录
            // 两道筛：安装注册表记的通道是 p12，或到期
            // 离签名日超过 10 天（ID 签只有 7 天）。
            if let match = installed.first(where: {
                $0.bundleID.caseInsensitiveCompare(entry.bundleID)
                    == .orderedSame
            }), LCOwnInstalledRegistry.route(for: match)
                == .customCertificate {
                LCDesktopSignRegistry.remove(bundleID: entry.bundleID)
                continue
            }
            if let expiry = entry.expiry,
               expiry.timeIntervalSince(entry.signedAt) > 10 * 86400 {
                LCDesktopSignRegistry.remove(bundleID: entry.bundleID)
                continue
            }
            // V84: 应用已删就消失——查本机装没装，
            // 没装清注册表不再显示（查不到类时保留）。
            if entry.bundleID != hostBundleID,
               Self.isAppInstalled(bundleID: entry.bundleID) == false {
                LCDesktopSignRegistry.remove(bundleID: entry.bundleID)
                continue
            }
            if entry.bundleID == hostBundleID
                || entry.originalBundleID == "com.kdt.livecontainer" { continue }
            // appex 行：bundleID 以另一注册行/宿主 bundleID 为前缀
            let isAppex = registry.contains {
                $0.bundleID != entry.bundleID
                    && entry.bundleID.hasPrefix($0.bundleID + ".")
            } || entry.bundleID.hasPrefix(hostBundleID + ".")
            if isAppex { continue }
            rows.append(LCPortalSignedApp(
                name: entry.name, identifier: entry.bundleID,
                expiry: entry.expiry, isLocal: true,
                iconData: entry.iconData))
        }
        localSignedApps = rows.sorted {
            ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture)
        }
    }

    /// V58: 当前签名到期取旧描述文件与刷新新到期较晚者。
    var currentSigningExpiry: Date? {
        [Self.hostProvisionExpiry(),
         UserDefaults.standard.object(forKey: "LCRefreshedProfileExpiry") as? Date]
            .compactMap { $0 }.max()
    }

    var signingDaysRemaining: Int? {
        // V50 只换描述文件刷新后 bundle 内文件还是旧的，新到期
        // 在 LCRefreshedProfileExpiry，取较晚者天数立即更新。
        let refreshed = UserDefaults.standard.object(
            forKey: "LCRefreshedProfileExpiry") as? Date
        guard let expiry = [Self.hostProvisionExpiry(), refreshed, session?.certExpiry]
            .compactMap({ $0 }).max() else { return nil }
        return max(0, Int(ceil(expiry.timeIntervalSinceNow / 86_400)))
    }

    var needsRefresh: Bool {
        guard let expiry = session?.certExpiry else { return isLoggedIn }
        return expiry.timeIntervalSinceNow < threshold.seconds
    }

    /// ID 页「手动刷新签名」入口：存 Task 供取消按钮用。
    /// V71: 纯流量照三合一内嵌 Side 自动开关蜂窝序列
    /// （预下载→跳「关蜂窝」→回来注入→跳「开蜂窝」→
    /// 回来报结果），不再手动开飞行小窗；Wi-Fi 直接刷。
    func startManualRefresh() {
        // V69: 刷新进行中连点不另起一轮，pipelineTask 先占位。
        guard !busy, pipelineTask == nil else { return }
        pipelineTask = Task { [weak self] in
            guard let self else { return }
            if LCCellularRefreshCoordinator.shared
                .shouldUseCellularSequence {
                _ = await self.refreshCellularViaShortcuts()
            } else {
                await self.refreshIfNeeded(force: true)
            }
            self.pipelineTask = nil
        }
    }

    /// 流量快捷指令入口（前台 Intent 调用）：与手动刷新
    /// 同一条链——纯流量走自动开关蜂窝序列，Wi-Fi 直接
    /// 刷不弹窗；等整轮跑完把真实结果回给快捷指令。
    func refreshViaShortcut() async -> (success: Bool, message: String) {
        guard session != nil else {
            return (false, "还没登录 Apple ID。打开缝合怪，点容器右上角 ⚡️ 前面的「登录」登录后再试。")
        }
        guard !busy, pipelineTask == nil else {
            return (false, "已有刷新/签名任务在跑，等它跑完再试。")
        }
        if LCCellularRefreshCoordinator.shared.shouldUseCellularSequence {
            return await refreshCellularViaShortcuts()
        }
        await refreshIfNeeded(force: true)
        if let error = lastError { return (false, error) }
        return (true, statusText ?? "刷新完成。")
    }

    /// V71 流量刷新全序列（照三合一内嵌 Side）：
    /// ① 蜂窝开着联网预下载描述文件；② 自动跳
    /// 「关蜂窝」快捷指令；③ 回跳回来趁蜂窝关着注入；
    /// ④ 自动跳「开蜂窝」；⑤ 回来报真实结果。
    /// 注入成败都恢复蜂窝；预下载失败不跳指令。
    func refreshCellularViaShortcuts() async -> (success: Bool, message: String) {
        guard session != nil else {
            return (false, "还没登录 Apple ID，登录后再试。")
        }
        guard !busy else {
            return (false, "已有刷新/签名任务在跑，等它跑完再试。")
        }
        busy = true
        lastError = nil
        statusText = "正在刷新签名（流量）…"
        defer { busy = false; pipelineStage = nil }
        let coordinator = LCCellularRefreshCoordinator.shared
        // ① 联网预下载（蜂窝还开着，不碰隧道）。
        pipelineStage = "流量刷新第 1 步：联网预下载描述文件…"
        let pre = await LCOwnRefresh.renewAll(phase: .preFetchOnly) { [weak self] in
            self?.pipelineStage = $0
        }
        guard pre.success else {
            coordinator.clearPendingPhase()
            lastError = "刷新失败（预下载）：\(pre.message)"
            statusText = nil
            LCV22LogWrite(lastError!, category: .signing, level: .warning)
            return (false, lastError!)
        }

        // ② 自动跳「关蜂窝」，等回跳。
        pipelineStage = "预下载完成，自动跳快捷指令「\(coordinator.turnOffName)」关蜂窝…"
        guard await coordinator.turnCellularOff() else {
            coordinator.clearPendingPhase()
            lastError = "没等到「\(coordinator.turnOffName)」回跳，蜂窝没关上，本次没注入。检查快捷指令：名字要和 ID 页填的一致，两个动作——设定蜂窝数据→关、打开 URL \(LCCellularRefreshCoordinator.returnURLString)。回环 VPN（Surge/LocalDevVPN）也要开着。"
            statusText = nil
            LCV22LogWrite(lastError!, category: .signing, level: .warning)
            return (false, lastError!)
        }

        // ③ 回来了，蜂窝关着注入；④ 无论成败跳「开蜂窝」恢复。
        let inject = await injectPrefetchedProfiles()
        pipelineStage = "注入\(inject.success ? "完成" : "没成")，自动跳快捷指令「\(coordinator.turnOnName)」开蜂窝…"
        let restored = await coordinator.turnCellularOn()
        coordinator.clearPendingPhase()
        return finishCellularRefresh(inject: inject, restored: restored)
    }

    /// 跳指令期间进程被杀、回跳冷启动续跑：关蜂窝已
    /// 回来就续注入+恢复；开蜂窝已回来只报恢复。
    func resumeCellularRefresh(
        after phase: LCCellularRefreshCoordinator.Phase) async {
        let coordinator = LCCellularRefreshCoordinator.shared
        switch phase {
        case .awaitingOnReturn:
            coordinator.clearPendingPhase()
            statusText = "流量刷新：蜂窝已恢复。"
            LCV22LogWrite("流量刷新：冷启动回跳，蜂窝已恢复",
                          category: .signing)
        case .awaitingOffReturn:
            guard session != nil, !busy else {
                coordinator.clearPendingPhase()
                return
            }
            busy = true
            lastError = nil
            statusText = "正在刷新签名（流量）…"
            defer { busy = false; pipelineStage = nil }
            pipelineStage = "已回跳，趁蜂窝关着注入描述文件…"
            let inject = await injectPrefetchedProfiles()
            pipelineStage = "注入\(inject.success ? "完成" : "没成")，自动跳快捷指令「\(coordinator.turnOnName)」开蜂窝…"
            let restored = await coordinator.turnCellularOn()
            coordinator.clearPendingPhase()
            _ = finishCellularRefresh(inject: inject, restored: restored)
        }
    }

    private func injectPrefetchedProfiles() async
        -> (success: Bool, message: String, renewedCount: Int) {
        pipelineStage = "已回跳，趁蜂窝关着注入描述文件…"
        return await LCOwnRefresh.renewAll(phase: .injectOnly) { [weak self] in
            self?.pipelineStage = $0
        }
    }

    private func finishCellularRefresh(
        inject: (success: Bool, message: String, renewedCount: Int),
        restored: Bool) -> (success: Bool, message: String) {
        let restoreNote = restored
            ? "" : "蜂窝没自动恢复，请手动打开蜂窝数据。"
        if inject.success && inject.renewedCount > 0 {
            reloadLocalSignedApps()
            let expiryText = currentSigningExpiry.map {
                "，到期 \($0.formatted(date: .abbreviated, time: .shortened))（剩 \(signingDaysRemaining ?? 0) 天）"
            } ?? ""
            statusText = "刷新成功\(expiryText)"
            lastError = restored ? nil : restoreNote
            LCRefreshHistory.record(
                appName: "缝合怪",
                bundleID: Bundle.main.bundleIdentifier
                    ?? "com.kdt.livecontainer",
                newExpiry: currentSigningExpiry)
            LCV22LogWrite("流量刷新完成（注入 \(inject.renewedCount) 个，蜂窝恢复=\(restored)）",
                          category: .signing)
            return (true, statusText! + restoreNote)
        }
        statusText = nil
        lastError = "刷新失败（注入）：\(inject.message)" + restoreNote
        LCV22LogWrite(lastError!, category: .signing, level: .warning)
        return (false, lastError!)
    }

    func refreshIfNeeded(force: Bool = false) async {
        guard let session, !busy, force || needsRefresh else { return }
        busy = true
        lastError = nil
        statusText = "正在刷新签名…"
        // V69: 起始阶段只报一次真实顺序（同步会话→本轮
        // 共几个→逐个），不再「刷新签名→同步→刷新签名」
        // 来回跳看着像重跑。
        pipelineStage = "正在同步登录会话…"
        defer { busy = false; pipelineStage = nil }
        do {
            let result = await LCOwnRefresh.renewAll(phase: .full) { [weak self] in
                self?.pipelineStage = $0
            }
            if result.success && result.renewedCount > 0 {
                reloadLocalSignedApps()
                let expiryText = currentSigningExpiry.map {
                    "，到期 \($0.formatted(date: .abbreviated, time: .shortened))（剩 \(signingDaysRemaining ?? 0) 天）"
                } ?? ""
                statusText = "刷新成功\(expiryText)"
                lastError = nil
                LCRefreshHistory.record(
                    appName: "缝合怪",
                    bundleID: Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer",
                    newExpiry: currentSigningExpiry)
                LCV22LogWrite("ID 手动刷新完成（续签 \(result.renewedCount) 个）",
                              category: .signing)
            } else if result.success {
                statusText = result.message
                LCV22LogWrite("ID 手动刷新：\(result.message)", category: .signing)
            } else {
                statusText = nil
                lastError = "刷新失败：\(result.message)"
                LCV22LogWrite("ID 手动刷新失败：\(result.message)",
                              category: .signing, level: .warning)
            }
        } catch LCHostSignError.certificateLimitReached {
            statusText = nil
            lastError = LCHostSignError.certificateLimitReached.errorDescription
            raiseCertLimit()
        } catch LCHostSignError.cancelled {
            statusText = nil
            lastError = nil
            LCV22LogWrite("ID 手动刷新已取消", category: .signing)
        } catch {
            statusText = nil
            lastError = "刷新失败：\(error.localizedDescription)"
            LCV22LogWrite("ID 手动刷新失败：\(error.localizedDescription)",
                          category: .signing, level: .warning)
        }
    }

    private func persist(_ newSession: LCHostSession) {
        session = newSession
        if let data = try? JSONEncoder().encode(newSession) {
            LCKeychain.write(data, account: Self.sessionAccount)
        }
        LCOwnTicketStore.save(session: newSession)
    }
}

/// V70: 定时自动刷新（ID 页「快捷指令与自动刷新」开关+时间）。
/// 系统后台任务到点附近唤起：Wi-Fi/隧道通就静默刷一轮
/// （与后台一键续签同一条链、同一去重/证书口径）；蜂窝
/// 下后台没法跳开关蜂窝快捷指令，绝不静默失败——发通知让用户点
/// 「缝合怪流量刷新签名」快捷指令或进 ID 页手动刷。
/// 说明：iOS 后台任务是系统择机唤起（earliestBeginDate
/// 之后），不保证整点；要整点准时用快捷指令「自动化 →
/// 特定时间 → 立即运行 → 缝合怪一键续签」（ID 页有步骤）。
@MainActor
final class LCAutoRefreshScheduler: ObservableObject {
    static let shared = LCAutoRefreshScheduler()
    static let taskID = "com.kdt.livecontainer.bgtask.autorefresh"

    private static let enabledKey = "LCV70AutoRefresh.enabled"
    private static let hourKey = "LCV70AutoRefresh.hour"
    private static let minuteKey = "LCV70AutoRefresh.minute"
    private static let lastRunKey = "LCV70AutoRefresh.lastRun"

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            if enabled { scheduleNext() } else {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID)
            }
        }
    }
    @Published var hour: Int {
        didSet { UserDefaults.standard.set(hour, forKey: Self.hourKey); if enabled { scheduleNext() } }
    }
    @Published var minute: Int {
        didSet { UserDefaults.standard.set(minute, forKey: Self.minuteKey); if enabled { scheduleNext() } }
    }
    @Published private(set) var lastRun: Date?

    private init() {
        let d = UserDefaults.standard
        enabled = d.bool(forKey: Self.enabledKey)
        hour = d.object(forKey: Self.hourKey) as? Int ?? 6
        minute = d.object(forKey: Self.minuteKey) as? Int ?? 30
        lastRun = d.object(forKey: Self.lastRunKey) as? Date
    }

    /// AppDelegate 启动时调（didFinishLaunching 内注册，
    /// 否则系统唤起时找不到 handler）。
    func register() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskID, using: nil
        ) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false); return
            }
            Task { @MainActor in
                await LCAutoRefreshScheduler.shared.handle(refreshTask)
            }
        }
        if enabled { scheduleNext() }
    }

    /// 下一个设定时刻（今天已过则明天）。
    var nextFireDate: Date {
        let cal = Calendar.current
        let today = cal.date(bySettingHour: hour, minute: minute,
                             second: 0, of: Date()) ?? Date()
        return today > Date() ? today
            : cal.date(byAdding: .day, value: 1, to: today) ?? today
    }

    func scheduleNext() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID)
        let request = BGAppRefreshTaskRequest(identifier: Self.taskID)
        request.earliestBeginDate = nextFireDate
        do {
            try BGTaskScheduler.shared.submit(request)
            LCV22LogWrite("定时自动刷新已排：\(nextFireDate.formatted(date: .abbreviated, time: .shortened)) 后系统择机唤起",
                          category: .signing)
        } catch {
            LCV22LogWrite("定时自动刷新排程失败：\(error.localizedDescription)",
                          category: .signing, level: .warning)
        }
    }

    private func handle(_ task: BGAppRefreshTask) async {
        scheduleNext()  // 先排明天，本轮成败都不丢下一轮
        let work = Task { @MainActor in await runOnce() }
        task.expirationHandler = { work.cancel() }
        let ok = await work.value
        task.setTaskCompleted(success: ok)
    }

    /// 到点跑一轮。返回是否真刷成功（系统据此调后续唤起频率）。
    @discardableResult
    func runOnce() async -> Bool {
        lastRun = Date()
        UserDefaults.standard.set(lastRun, forKey: Self.lastRunKey)
        guard LCHostSignManager.shared.isLoggedIn else {
            LCOwnNotify.send(
                title: "缝合怪定时刷新没跑",
                body: "还没登录 Apple ID，打开缝合怪登录后再等下一轮。")
            return false
        }
        // 蜂窝：后台跳不了开关蜂窝快捷指令，明说不静默。
        if CellularNetworkChecker.shared.isNoWiFi {
            LCOwnNotify.send(
                title: "缝合怪定时刷新等你确认",
                body: "现在是流量，后台没法自动开关蜂窝。点「缝合怪流量刷新签名」快捷指令，或连 Wi-Fi 后进 ID 页手动刷。")
            LCV22LogWrite("定时自动刷新：蜂窝下不静默跑，已发通知等流量快捷指令",
                          category: .signing, level: .warning)
            return false
        }
        let result = await LCOwnRefresh.renewAll(phase: .full) { _ in }
        LCV22LogWrite("定时自动刷新完成：success=\(result.success) renewed=\(result.renewedCount) \(result.message)",
                      category: .signing,
                      level: result.success ? .info : .warning)
        if !result.success {
            LCOwnNotify.send(
                title: "缝合怪定时刷新失败", body: result.message)
        }
        return result.success
    }
}
