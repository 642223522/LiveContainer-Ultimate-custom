// LCGSAAuth.swift — 缝合怪 V27 子任务B（登录换现成实现）
// Apple GSA（GrandSlam）SRP-6a 登录后端。SRP 数学与 V26 相同（corecrypto
// 口径本就与 proven 实现一致，V26 真机失败不在 SRP 而在 Anisette 激活，
// 见 LCAnisetteV3.swift）；本版按 proven 口径补：np 协商证明校验、cpd 白名单
// （bootstrap/icscrec/pbe/prkgen/svct/loc + anisette 四项 + device-id）、
// 请求头 locale/timezone 与 AltSign 一致、Anisette 走 LCAnisetteV3。
// 协议参照：SideStore/AltStore（AGPL，仅参照帧/字段口径）、nab138/isideload
// （MIT）、corecrypto SRP 公开约定；未复制任何源码。公开协议口径：
//   POST gsa.apple.com/grandslam/GsService2，plist init/complete；
//   s2k / s2k_fo 先 SHA-256（s2k_fo 取小写 hex）再 PBKDF2-HMAC-SHA256；
//   2048-bit RFC 5054 组，g = 2，SHA-256 全程；
//   corecrypto 约定：x 不含用户名 x = H(salt ‖ H(":" ‖ P))，M1 含 H(用户名)，
//   N/g/A/B/S 全部 PAD 到 256 字节，salt 按服务器原样字节哈希（不经整数往返）；
//   spd 用 HMAC-SHA256(K, "extra data key:" / "extra data iv:") 派生 AES-256-CBC 解密；
//   2FA（V42 全形态）：GET /auth 读受信任号码，弹窗先选发送方式；
//   设备码 GET /auth/verify/trusteddevice + GET GsService2/validate 带
//   security-code 头；电话码 PUT /auth/verify/phone + POST
//   /auth/verify/phone/securitycode（mode sms/voice）。
// 红线：密码不落盘、不进日志；本文件不写 Keychain（会话由 LCHostSignManager 存）。
// V42 门户已接（team/证书/App ID/设备/描述文件）；V52 刷新/签名安装
// 全走自有链（V79），本文件只留登录。
// 未接：assignApplicationGroup（端点不可考证，不猜，见门户段注释）。
// 未真机验证：modpow 优先 SecKey RSA raw（失败回退自写 BigUInt），cpd/请求头细节、
// au/hsc 位置、validate 后重登口径均按公开协议写，合并首测须对真服务器验。

import CommonCrypto

// CommonCrypto 的 GCM 一次性解密在 Swift 里没暴露，手动声明符号。
@_silgen_name("CCCryptorGCMOneshotDecrypt")
private func CCCryptorGCMOneshotDecrypt(
    _ alg: CCAlgorithm,
    _ key: UnsafeRawPointer?, _ keyLength: Int,
    _ iv: UnsafeRawPointer?, _ ivLength: Int,
    _ aData: UnsafeRawPointer?, _ aDataLength: Int,
    _ dataIn: UnsafeRawPointer?, _ dataInLength: Int,
    _ dataOut: UnsafeMutableRawPointer?,
    _ tag: UnsafeMutableRawPointer?, _ tagLength: Int
) -> Int32
import Foundation
import Security

struct LCGSAAuthBackend: LCHostSignAuthBackend {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config)
    }

    // MARK: - LCHostSignAuthBackend

    func signIn(email: String, password: String,
                anisette: LCAnisetteHeaders,
                twoFactorPrompt: @escaping (LCTwoFactorPrompt) async -> LCTwoFactorResponse) async throws -> LCHostSession {
        // V41 照上游 isideload：邮箱原样用（只去空白，不小写化）——
        // u 字段与 M1 里的 H(用户名) 都按用户输入的大小写，上游不做
        // lowercase，咱们也不做，免得和服务器登记口径不一致。
        let account = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !account.isEmpty, !password.isEmpty else {
            throw LCHostSignError.server("邮箱和密码不能为空")
        }

        let first = try await performSRP(account: account, password: password, anisette: anisette)
        guard first.needsTwoFactor else {
            try await verifyAppToken(session: first.session, anisette: anisette)
            return first.session
        }

        // V42 照上游状态机 + 用户要求先选后发：弹窗选发送方式
        // （受信任设备/受信任电话短信/语音），选完才发码，弹窗输码；
        // 码错/没收到可重发或换方式，每步都是一次弹窗回调，上限 30 步。
        // au 口径照上游 state_after_proof：trustedDeviceSecondaryAuth=
        // 设备码，secondaryAuth=短信（不指号码），hsc 409 无 au=Apple
        // 已推送设备码（直接输码），其余 au=未知方式让用户选。
        var numbers = await loadTrustedNumbers(session: first.session, fallback: anisette)
        var prompt = LCTwoFactorPrompt(numbers: numbers)
        if first.au == nil {
            // hsc 409：码已在路上，不用再发，直接输码（也可换方式重发）。
            prompt.sentDescription = "受信任设备"
        }
        var sentMethod: LCTwoFactorMethod?
        var lastAnisette = anisette
        var steps = 0
        while true {
            steps += 1
            guard steps <= 30 else {
                throw LCHostSignError.server("双重认证尝试次数太多，已停止，请重新登录")
            }
            let response = await twoFactorPrompt(prompt)
            prompt.lastError = nil
            switch response {
            case .abort:
                throw LCHostSignError.cancelled
            case .submitCode(let rawCode):
                let code = rawCode.filter { ("0"..."9").contains($0) }
                guard code.count == 6, let method = sentMethod ?? (first.au == nil ? .device : nil) else {
                    prompt.lastError = "先选验证码发到哪里，收到 6 位码再提交"
                    continue
                }
                lastAnisette = await freshAnisette(fallback: lastAnisette)
                do {
                    try await verifyTwoFactorCode(code, method: method,
                                                  session: first.session, anisette: lastAnisette)
                } catch LCHostSignError.server(let message) where message.contains("ec=-21669") {
                    // 码错/过期照上游留在输码步重试，不打回重登。
                    prompt.lastError = "验证码不正确或已过期，重新输入或重发"
                    LCV22LogWrite("ID 登录 2FA 阶段：码校验失败 ec=-21669，留在输码步", category: .signing, level: .warning)
                    continue
                }
                LCV22LogWrite("ID 登录 2FA 阶段：码校验通过（\(method.logLabel)）", category: .signing)
                // V53 照 isideload/Gnoix：validate 后必须二次
                // SRP 拿干净票据并验 apptokens 能换才算登录
                // 成功；退回 2FA 前票据正是 apptokens -22411
                // 登录像掉了的根源，绝不落盘坏票据。
                var lastError: Error?
                for attempt in 1...3 {
                    let reloginAnisette = await freshAnisette(fallback: lastAnisette)
                    do {
                        let second = try await performSRP(
                            account: account, password: password,
                            anisette: reloginAnisette)
                        guard !second.needsTwoFactor else {
                            throw LCHostSignError.server("双重认证后仍要求二次验证")
                        }
                        try await verifyAppToken(session: second.session,
                                                 anisette: reloginAnisette)
                        return second.session
                    } catch {
                        lastError = error
                        LCV22LogWrite("ID 登录二次 SRP 第 \(attempt) 次未通：\(error.localizedDescription)",
                                      category: .signing, level: .warning)
                    }
                }
                throw LCHostSignError.server(
                    "验证码已通过，但登录票据没拿到（\(lastError?.localizedDescription ?? "未知")），重新登录一次")
            case .sendToDevices, .resend where sentMethod == .device || sentMethod == nil:
                lastAnisette = await freshAnisette(fallback: lastAnisette)
                let outcome = try await sendDeviceCode(session: first.session, anisette: lastAnisette)
                sentMethod = .device
                prompt.sentDescription = "受信任设备"
                if let outcome { prompt.lastError = outcome }
            case .sendSMS(let numberID), .callNumber(let numberID):
                let voice: Bool
                if case .callNumber = response { voice = true } else { voice = false }
                lastAnisette = await freshAnisette(fallback: lastAnisette)
                let result = try await sendPhoneCode(numberID: numberID, voice: voice,
                                                     session: first.session, anisette: lastAnisette)
                switch result {
                case .sent(let id):
                    sentMethod = voice ? .voice(id) : .sms(id)
                    let label = numbers.first { $0.id == id }?.label ?? "受信任电话"
                    prompt.sentDescription = voice ? "\(label)（语音播报）" : "\(label)（短信）"
                case .refusedUseDevices(let message):
                    // Apple 裸 403 拒发电话码，照上游改发受信任设备。
                    prompt.lastError = message
                    lastAnisette = await freshAnisette(fallback: lastAnisette)
                    _ = try await sendDeviceCode(session: first.session, anisette: lastAnisette)
                    sentMethod = .device
                    prompt.sentDescription = "受信任设备"
                case .chooseAgain(let message, let updatedNumbers):
                    if !updatedNumbers.isEmpty { numbers = updatedNumbers; prompt.numbers = numbers }
                    prompt.lastError = message
                    prompt.sentDescription = nil
                    sentMethod = nil
                case .enterExistingCode(let id, let message):
                    sentMethod = voice ? .voice(id) : .sms(id)
                    prompt.sentDescription = numbers.first { $0.id == id }?.label ?? "受信任电话"
                    prompt.lastError = message
                }
            case .resend:
                // 已选电话方式时重发走同一号码。
                guard let method = sentMethod else { continue }
                switch method {
                case .device:
                    lastAnisette = await freshAnisette(fallback: lastAnisette)
                    _ = try await sendDeviceCode(session: first.session, anisette: lastAnisette)
                case .sms(let id), .voice(let id):
                    let voice = method.isVoice
                    lastAnisette = await freshAnisette(fallback: lastAnisette)
                    let result = try await sendPhoneCode(numberID: id, voice: voice,
                                                         session: first.session, anisette: lastAnisette)
                    if case .chooseAgain(let message, let updated) = result {
                        if !updated.isEmpty { numbers = updated; prompt.numbers = numbers }
                        prompt.lastError = message
                        prompt.sentDescription = nil
                        sentMethod = nil
                    }
                }
            }
        }
    }

    /// V78: 派生钥匙静默重登。同身份同节点跑 SRP，
    /// 服务器参数（salt/i/sp）与存下不一致说明改过
    /// 密码，停用如实失败；再要 2FA 也失败不弹窗
    /// （静默路径绝不偷偷发码）。
    func reauthenticate(session: LCHostSession,
                        anisette: LCAnisetteHeaders) async throws -> LCHostSession {
        guard let account = session.loginAccount, !account.isEmpty,
              let key = session.srpDerivedKey, key.count == 32 else {
            throw LCHostSignError.server("没有静默重登材料，手动重新登录一次即可")
        }
        let result = try await performSRP(
            account: account, password: "", anisette: anisette,
            derivedKeyOverride: key,
            expectedSalt: session.srpSalt,
            expectedIterations: session.srpIterations,
            expectedProtocol: session.srpProtocol)
        guard !result.needsTwoFactor else {
            throw LCHostSignError.server("静默重登被要求二次验证，手动重新登录一次")
        }
        try await verifyAppToken(session: result.session, anisette: anisette)
        return result.session
    }

    /// 登录收尾验票：apptokens 能换出 xcode.auth 才算真登录
    /// （照 Gnoix 长效票据/SideStore 登录后立即用票口径）。
    private func verifyAppToken(session: LCHostSession,
                                anisette: LCAnisetteHeaders) async throws {
        let portal = LCDeveloperPortal(session: session)
        _ = try await portal.listTeams(anisette: anisette)
        LCV22LogWrite("ID 登录验票通过（apptokens+listTeams）", category: .signing)
    }

    // MARK: - SRP init / complete

    private struct SRPResult {
        let session: LCHostSession
        let au: String?
        let needsTwoFactor: Bool
    }

    private func performSRP(account: String, password: String,
                            anisette: LCAnisetteHeaders,
                            derivedKeyOverride: Data? = nil,
                            expectedSalt: Data? = nil,
                            expectedIterations: Int? = nil,
                            expectedProtocol: String? = nil) async throws -> SRPResult {
        let n = LCGSABigUInt.rfc5054_2048

        // a：32 字节随机，最高位与最低位置 1（奇数便于 SecKey RSA raw，见 LCGSAModPow）。
        var aBytes = try LCGSACrypto.randomBytes(32)
        aBytes[0] |= 0x80
        aBytes[31] |= 0x01
        let a = LCGSABigUInt(bigEndian: Data(aBytes))
        let publicA = LCGSAModPow.modPow(base: LCGSABigUInt(2), exponent: a, modulus: n)
        let padA = publicA.bigEndianData(paddedTo: 256)

        let initResponse = try await postGsService(request: [
            "A2k": padA,
            "cpd": cpd(anisette),
            "o": "init",
            "ps": ["s2k", "s2k_fo"],
            "u": account,
        ], anisette: anisette)
        try checkStatus(initResponse, context: "GSA init")

        guard let salt = initResponse["s"] as? Data, !salt.isEmpty,
              let iterations = intValue(initResponse["i"]), (1...1_000_000).contains(iterations),
              let protocolName = initResponse["sp"] as? String,
              let serverBData = initResponse["B"] as? Data,
              !serverBData.isEmpty, serverBData.count <= 256,
              let cookie = stringValue(initResponse["c"]), !cookie.isEmpty else {
            throw LCHostSignError.server("GSA init 返回不完整（缺 s/i/sp/B/c 或迭代数异常）")
        }
        let serverB = LCGSABigUInt(bigEndian: serverBData)
        let bModN = serverB.remainder(dividingBy: n)
        guard !bModN.isZero else {
            throw LCHostSignError.server("GSA init 返回的 B 模 N 为 0，拒绝继续")
        }

        if let expectedSalt, expectedSalt != salt
            || (expectedIterations != nil && expectedIterations != iterations)
            || (expectedProtocol != nil && expectedProtocol != protocolName) {
            throw LCHostSignError.server("账号密码已变更，静默重登材料失效，手动重新登录一次")
        }
        let derived = try derivedKeyOverride
            ?? derivePassword(password, salt: salt,
                              iterations: iterations, protocolName: protocolName)

        // x = H(salt ‖ H(":" ‖ P))，用户名不进 x（corecrypto noUsernameInX）。
        let x = LCGSABigUInt(bigEndian: LCGSACrypto.sha256([
            salt, LCGSACrypto.sha256([Data(":".utf8), derived]),
        ]))

        let padN = n.bigEndianData(paddedTo: 256)
        let padG = LCGSABigUInt(2).bigEndianData(paddedTo: 256)
        let padB = serverB.bigEndianData(paddedTo: 256)

        let k = LCGSABigUInt(bigEndian: LCGSACrypto.sha256([padN, padG]))
        let uData = LCGSACrypto.sha256([padA, padB])
        let u = LCGSABigUInt(bigEndian: uData)
        guard !u.isZero else {
            throw LCHostSignError.server("SRP u 为 0，拒绝继续")
        }

        // S = (B - k·g^x)^(a + u·x) mod N，K = H(PAD(S))
        let gx = LCGSAModPow.modPow(base: LCGSABigUInt(2), exponent: x, modulus: n)
        let kgx = k.multiplied(by: gx).remainder(dividingBy: n)
        let base = bModN >= kgx ? bModN.subtracting(kgx)
                                 : bModN.adding(n).subtracting(kgx)
        guard !base.isZero else {
            throw LCHostSignError.server("SRP S 底数为 0，拒绝继续")
        }
        let exponent = a.adding(u.multiplied(by: x))
        let sharedS = LCGSAModPow.modPow(base: base, exponent: exponent, modulus: n)
        let sessionKey = LCGSACrypto.sha256([sharedS.bigEndianData(paddedTo: 256)])

        // M1 = H((H(PAD(N)) xor H(PAD(g))) ‖ H(用户名) ‖ salt ‖ PAD(A) ‖ PAD(B) ‖ K)
        let hashN = LCGSACrypto.sha256([padN])
        let hashG = LCGSACrypto.sha256([padG])
        let xor = Data(zip(hashN, hashG).map { $0 ^ $1 })
        let m1 = LCGSACrypto.sha256([
            xor, LCGSACrypto.sha256([Data(account.utf8)]), salt, padA, padB, sessionKey,
        ])

        let complete = try await postGsService(request: [
            "M1": m1,
            "c": cookie,
            "cpd": cpd(anisette),
            "o": "complete",
            "u": account,
        ], anisette: anisette)

        // 2FA 时 Status 里带 au / hsc=409，ec 口径不一；先看 spd，再判状态。
        guard let spd = complete["spd"] as? Data, !spd.isEmpty else {
            try checkStatus(complete, context: "GSA 登录")
            throw LCHostSignError.server("GSA 登录返回缺少 spd")
        }

        // M2 = H(PAD(A) ‖ M1 ‖ K)，照上游 isideload 必验（verify_server）：
        // 这是服务器证明，过了即身份+密码+SRP 全对。V40 真机走到 np
        // 报错说明 M2 已过、登录其实已通，卡在咱们自加的 np 校验。
        guard let m2 = complete["M2"] as? Data, m2.count == 32 else {
            throw LCHostSignError.server("身份已过、密码已验，但 Apple 返回缺少服务器证明 M2，登录没完成")
        }
        let expectedM2 = LCGSACrypto.sha256([padA, m1, sessionKey])
        guard LCGSACrypto.constantTimeEqual(m2, expectedM2) else {
            LCV22LogWrite("ID 登录阶段：M2 服务器证明校验失败（身份已过，卡在账号验证）", category: .signing)
            throw LCHostSignError.server("身份已过，但服务器证明 M2 对不上（账号验证没完成），不是密码问题，稍后再试")
        }
        LCV22LogWrite("ID 登录阶段：M2 服务器证明已过（sp=\(protocolName)，np \(complete["np"] == nil ? "无" : "有，不校验")）", category: .signing)

        // np 协商证明：上游 isideload 不校验 np，只验 M2。咱们 V27 按
        // 猜的 transcript 公式硬验，V40 真机 StikStore 第 2 身份在此误报
        // 「np 校验失败」把已通的登录打回去。V41 照上游去掉 np 硬校验，
        // 只记日志有无；防降级靠 M2+spd 解密，不靠猜公式。

        let spdDict = try decryptSPD(spd, sessionKey: sessionKey)
        guard let dsid = stringValue(spdDict["adsid"]), !dsid.isEmpty,
              let token = spdDict["GsIdmsToken"] as? String, !token.isEmpty else {
            throw LCHostSignError.server("GSA spd 缺少 adsid / GsIdmsToken")
        }

        let status = complete["Status"] as? [String: Any]
        let au = (status?["au"] as? String) ?? (complete["au"] as? String)
            ?? (spdDict["au"] as? String)
        let needsTwoFactor = au != nil || intValue(status?["hsc"]) == 409
        if !needsTwoFactor {
            try checkStatus(complete, context: "GSA 登录")
        }

        let accountName = (spdDict["acname"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return SRPResult(
            session: LCHostSession(email: accountName ?? account, dsid: dsid,
                                   authToken: token, teamID: nil, certExpiry: nil,
                                   sessionKey: spdDict["sk"] as? Data,
                                   sessionCookie: spdDict["c"] as? Data,
                                   srpDerivedKey: derived,
                                   srpSalt: salt,
                                   srpIterations: iterations,
                                   srpProtocol: protocolName,
                                   loginAccount: account),
            au: au, needsTwoFactor: needsTwoFactor)
    }

    private func derivePassword(_ password: String, salt: Data,
                                iterations: Int, protocolName: String) throws -> Data {
        let passwordHash = LCGSACrypto.sha256([Data(password.utf8)])
        let material: Data
        switch protocolName {
        case "s2k":
            material = passwordHash
        case "s2k_fo":
            material = Data(LCGSACrypto.hexLower(passwordHash).utf8)
        default:
            throw LCHostSignError.server("GSA 返回不支持的协议 \(protocolName)")
        }
        return try LCGSACrypto.pbkdf2(password: material, salt: salt,
                                      iterations: iterations, keyLength: 32)
    }

    private func decryptSPD(_ spd: Data, sessionKey: Data) throws -> [String: Any] {
        let key = LCGSACrypto.hmacSHA256(key: sessionKey, data: Data("extra data key:".utf8))
        let iv = LCGSACrypto.hmacSHA256(key: sessionKey, data: Data("extra data iv:".utf8))
            .prefix(16)
        let plain = try LCGSACrypto.aesCBCDecrypt(data: spd, key: key, iv: Data(iv))
        guard let dict = (try? PropertyListSerialization.propertyList(
                from: plain, options: [], format: nil)) as? [String: Any] else {
            throw LCHostSignError.server("GSA spd 解密后非 plist（会话密钥口径可能不对）")
        }
        return dict
    }

    // MARK: - 2FA（V42 照上游 isideload：设备/短信/语音全形态）

    private enum LCTwoFactorMethod: Equatable {
        case device
        case sms(Int)
        case voice(Int)
        var isVoice: Bool { if case .voice = self { return true }; return false }
        var logLabel: String {
            switch self {
            case .device: return "受信任设备"
            case .sms: return "短信"
            case .voice: return "语音"
            }
        }
    }

    private enum PhoneSendResult {
        case sent(Int)
        case refusedUseDevices(String)
        case chooseAgain(String, [LCTrustedNumber])
        case enterExistingCode(Int, String)
    }

    private func identityToken(_ session: LCHostSession) -> String {
        Data("\(session.dsid):\(session.authToken)".utf8).base64EncodedString()
    }

    /// 上游 build_2fa_headers：Anisette 头全套（MD/MD-M/MD-LU/Device-Id/
    /// RINFO）+ X-Apple-Identity-Token；base 头 client_info/UA/Xcode/
    /// App-Info。旧版只带 client_info/UA+身份，比上游少一截。
    private func apply2FAHeaders(_ request: inout URLRequest, session: LCHostSession,
                                 anisette: LCAnisetteHeaders, json: Bool) {
        applyHeaders(&request, anisette: anisette)
        request.setValue("14.2 (14C18)", forHTTPHeaderField: "X-Xcode-Version")
        request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
        if json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        for (key, value) in anisette.values where key.hasPrefix("X-Apple") || key.hasPrefix("X-Mme") {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue(identityToken(session), forHTTPHeaderField: "X-Apple-Identity-Token")
    }

    /// 上游 get_trusted_numbers：GET gsa.apple.com/auth 读
    /// trustedPhoneNumbers。失败不致命（设备码不用号码），返回空。
    private func loadTrustedNumbers(session: LCHostSession,
                                    fallback: LCAnisetteHeaders) async -> [LCTrustedNumber] {
        let anisette = await freshAnisette(fallback: fallback)
        guard let url = URL(string: "https://gsa.apple.com/auth") else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        apply2FAHeaders(&request, session: session, anisette: anisette, json: true)
        guard let (data, http) = try? await send(request),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = json["trustedPhoneNumbers"] as? [[String: Any]] else {
            LCV22LogWrite("ID 登录 2FA 阶段：受信任号码列表没拿到（只剩设备码可选）", category: .signing, level: .warning)
            return []
        }
        let numbers = raw.compactMap { item -> LCTrustedNumber? in
            guard let id = intValue(item["id"]) else { return nil }
            return LCTrustedNumber(
                id: id,
                label: (item["numberWithDialCode"] as? String) ?? "受信任电话",
                pushMode: (item["pushMode"] as? String) ?? "sms")
        }
        LCV22LogWrite("ID 登录 2FA 阶段：拿到 \(numbers.count) 个受信任号码（HTTP \(http.statusCode)）", category: .signing)
        return numbers
    }

    /// 上游 send_trusted_device_2fa：GET /auth/verify/trusteddevice。
    /// 裸 403（无 serviceErrors）= Apple 拒这个客户端确认发送，但码
    /// 可能已推送，照上游仍让用户输码并明说未确认。
    /// 返回非 nil = 给弹窗的提示文案。
    private func sendDeviceCode(session: LCHostSession,
                                anisette: LCAnisetteHeaders) async throws -> String? {
        guard let url = URL(string: "https://gsa.apple.com/auth/verify/trusteddevice") else {
            throw LCHostSignError.server("GSA 地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        apply2FAHeaders(&request, session: session, anisette: anisette, json: false)
        let (data, http) = try await send(request)
        if http.statusCode == 403, parseServiceError(data) == nil {
            LCV22LogWrite("ID 登录 2FA 阶段：设备码请求被裸 403 拒，仍让用户输码", category: .signing, level: .warning)
            return "Apple 没确认已发送到受信任设备。收到码就输入；没收到换个方式。"
        }
        guard (200...299).contains(http.statusCode) else {
            LCV22LogWrite("ID 登录 2FA 阶段：设备码请求失败 HTTP \(http.statusCode)", category: .signing, level: .warning)
            return "发送到受信任设备没成功（HTTP \(http.statusCode)），可重试或换个方式。"
        }
        LCV22LogWrite("ID 登录 2FA 阶段：设备码已请求", category: .signing)
        return nil
    }

    /// 上游 send_sms_2fa：PUT /auth/verify/phone {phoneNumber:{id},mode}。
    private func sendPhoneCode(numberID: Int, voice: Bool, session: LCHostSession,
                               anisette: LCAnisetteHeaders) async throws -> PhoneSendResult {
        guard let url = URL(string: "https://gsa.apple.com/auth/verify/phone") else {
            throw LCHostSignError.server("GSA 地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.timeoutInterval = 30
        apply2FAHeaders(&request, session: session, anisette: anisette, json: true)
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "phoneNumber": ["id": numberID],
            "mode": voice ? "voice" : "sms",
        ])
        let (data, http) = try await send(request)
        if (200...299).contains(http.statusCode) {
            LCV22LogWrite("ID 登录 2FA 阶段：电话码已请求（\(voice ? "语音" : "短信")）", category: .signing)
            return .sent(numberID)
        }
        if http.statusCode == 403, parseServiceError(data) == nil {
            LCV22LogWrite("ID 登录 2FA 阶段：电话码被裸 403 拒，改发受信任设备", category: .signing, level: .warning)
            return .refusedUseDevices("Apple 不肯给这次登录发短信/语音码，已改发到你的 Apple 设备。")
        }
        if let serviceError = parseServiceError(data) {
            LCV22LogWrite("ID 登录 2FA 阶段：电话码发送被拒 ec=\(serviceError.code)", category: .signing, level: .warning)
            if serviceError.code == "-22979" || serviceError.code == "-22981" {
                // 拒发新码但上一条还有效，照上游直接输已有码。
                return .enterExistingCode(numberID, "\(serviceError.message)（ec=\(serviceError.code)），输入上一条码。")
            }
            return .chooseAgain("\(serviceError.message)（ec=\(serviceError.code)），换个方式试试。", [])
        }
        if http.statusCode == 412,
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let challengeNumber = json["trustedPhoneNumber"] as? [String: Any],
           let challengeID = intValue(challengeNumber["id"]) {
            // Apple 已有进行中的挑战：是同一号码就直接输码，是别的
            // 号码就把 Apple 的号码列表带回弹窗让用户重选（上游 #32）。
            let raw = (json["trustedPhoneNumbers"] as? [[String: Any]]) ?? []
            let numbers = raw.compactMap { item -> LCTrustedNumber? in
                guard let id = intValue(item["id"]) else { return nil }
                return LCTrustedNumber(id: id,
                                       label: (item["numberWithDialCode"] as? String) ?? "受信任电话",
                                       pushMode: (item["pushMode"] as? String) ?? "sms")
            }
            if challengeID == numberID {
                return .enterExistingCode(numberID, "验证码已经在路上了，输入收到的 6 位码。")
            }
            return .chooseAgain("Apple 的验证码发到了另一个号码，重新选发送方式。", numbers)
        }
        LCV22LogWrite("ID 登录 2FA 阶段：电话码请求失败 HTTP \(http.statusCode)", category: .signing, level: .warning)
        return .chooseAgain("发送验证码失败（HTTP \(http.statusCode)），换个方式试试。", [])
    }

    /// 设备码：GET GsService2/validate 带 security-code 头（上游
    /// verify_trusted_device_2fa）。电话码：POST
    /// /auth/verify/phone/securitycode {securityCode:{code},
    /// phoneNumber:{id},mode}（上游 verify_sms_2fa）。
    /// 码错 ec=-21669 抛带 ec 的 server 错误，调用方留在输码步。
    private func verifyTwoFactorCode(_ code: String, method: LCTwoFactorMethod,
                                     session: LCHostSession,
                                     anisette: LCAnisetteHeaders) async throws {
        switch method {
        case .device:
            guard let url = URL(string: "https://gsa.apple.com/grandslam/GsService2/validate") else {
                throw LCHostSignError.server("GSA 地址无效")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 30
            apply2FAHeaders(&request, session: session, anisette: anisette, json: false)
            request.setValue(code, forHTTPHeaderField: "security-code")
            let (data, http) = try await send(request)
            if let plist = (try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil)) as? [String: Any] {
                let response = (plist["Response"] as? [String: Any]) ?? plist
                if let status = response["Status"] as? [String: Any],
                   let ec = intValue(status["ec"]), ec != 0 {
                    let em = status["em"] as? String
                    throw LCHostSignError.server(
                        em.map { "双重认证校验失败：\($0)（ec=\(ec)）" }
                            ?? "双重认证校验失败（ec=\(ec)）")
                }
            }
            guard (200...299).contains(http.statusCode) else {
                throw LCHostSignError.server("双重认证校验失败（HTTP \(http.statusCode)）")
            }
        case .sms(let id), .voice(let id):
            guard let url = URL(string: "https://gsa.apple.com/auth/verify/phone/securitycode") else {
                throw LCHostSignError.server("GSA 地址无效")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 30
            apply2FAHeaders(&request, session: session, anisette: anisette, json: true)
            request.httpBody = try? JSONSerialization.data(withJSONObject: [
                "securityCode": ["code": code],
                "phoneNumber": ["id": id],
                "mode": method.isVoice ? "voice" : "sms",
            ])
            let (data, http) = try await send(request)
            guard (200...299).contains(http.statusCode) else {
                if let serviceError = parseServiceError(data) {
                    throw LCHostSignError.server(
                        "双重认证校验失败：\(serviceError.message)（ec=\(serviceError.code)）")
                }
                throw LCHostSignError.server("双重认证校验失败（HTTP \(http.statusCode)）")
            }
        }
    }

    private func parseServiceError(_ data: Data) -> (code: String, message: String)? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let first = (json["serviceErrors"] as? [[String: Any]])?.first else { return nil }
        let code = (first["code"] as? String) ?? intValue(first["code"]).map(String.init) ?? "unknown"
        let message = (first["message"] as? String) ?? (first["title"] as? String) ?? "Apple 拒绝了请求"
        return (code, message)
    }

    // MARK: - HTTP / plist / 头

    private func postGsService(request: [String: Any],
                               anisette: LCAnisetteHeaders) async throws -> [String: Any] {
        guard let url = URL(string: "https://gsa.apple.com/grandslam/GsService2") else {
            throw LCHostSignError.server("GSA 地址无效")
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 30
        applyHeaders(&urlRequest, anisette: anisette)
        // V39 照 SideInstaller/isideload：init/complete 必须报 App 名，
        // 2026-12-25 起不报名的 init 一律回 -20970（不查账号）。
        urlRequest.setValue(Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer",
                            forHTTPHeaderField: "X-Apple-I-Client-Bundle-Id")
        urlRequest.setValue("LiveContainer", forHTTPHeaderField: "X-Apple-Client-App-Name")
        urlRequest.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        urlRequest.setValue("14.2 (14C18)", forHTTPHeaderField: "X-Xcode-Version")
        urlRequest.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
        let body: [String: Any] = ["Header": ["Version": "1.0.1"], "Request": request]
        do {
            urlRequest.httpBody = try PropertyListSerialization.data(
                fromPropertyList: body, format: .xml, options: 0)
        } catch {
            throw LCHostSignError.server("GSA 请求打包失败")
        }

        let (data, http) = try await send(urlRequest)
        guard let plist = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any] else {
            throw LCHostSignError.server("GSA 返回非 plist（HTTP \(http.statusCode)）")
        }
        let response = (plist["Response"] as? [String: Any]) ?? plist
        if !(200...299).contains(http.statusCode) {
            try checkStatus(response, context: "GSA")   // 有 ec/em 时优先报它
            throw LCHostSignError.server("GSA 返回 HTTP \(http.statusCode)")
        }
        return response
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw LCHostSignError.server("GSA 无 HTTP 响应")
            }
            return (data, http)
        } catch let error as LCHostSignError {
            throw error
        } catch {
            throw LCHostSignError.server("网络错误：\(error.localizedDescription)")
        }
    }

    private func applyHeaders(_ request: inout URLRequest, anisette: LCAnisetteHeaders) {
        // V40 照上游 isideload：GSA 请求头只有 client_info/user_agent
        // (+ base 的 Xcode/App-Info)，Anisette 数据只进 cpd，不进请求头；
        // 不报本机 locale/时区/时间——上报的是 Mac，环境字段自相矛盾
        // 正是 -29004「possible environment mismatch」的嫌疑面。
        request.setValue(anisette.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(anisette.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
    }

    private func cpd(_ anisette: LCAnisetteHeaders) -> [String: Any] {
        // V40 逐字照上游 get_client_provided_data：字符串 "true"/"false"、
        // loc 固定 en_US、只带 Device-Id/MD/MD-M 三项（旧版布尔值+
        // 本机 loc+MD-LU/RINFO/SRL-NO 全是与上游的差异，40 连拒先对齐）。
        var cpd: [String: Any] = [
            "bootstrap": "true",
            "icscrec": "true",
            "loc": "en_US",
            "pbe": "false",
            "prkgen": "true",
            "svct": "iCloud",
        ]
        for key in ["X-Mme-Device-Id", "X-Apple-I-MD", "X-Apple-I-MD-M"] {
            if let value = anisette.values[key] { cpd[key] = value }
        }
        return cpd
    }

    private func freshAnisette(fallback: LCAnisetteHeaders) async -> LCAnisetteHeaders {
        // V53: 固定原节点刷新头，换节点身份票据 -22411。
        (try? await LCAnisetteV3.shared.fetchHeaders(for: fallback.node)) ?? fallback
    }

    private func checkStatus(_ response: [String: Any], context: String) throws {
        guard let status = response["Status"] as? [String: Any] else { return }
        // hsc 434 = 要 Anisette resync（上游 resync_sim），同身份重试不换。
        if intValue(status["hsc"]) == 434 {
            let sim = (status["X-Apple-I-MD-DATA"] as? String)
                ?? (status["X-Apple-I-MD-DATA"] as? Data)?.base64EncodedString()
            if let sim, !sim.isEmpty { throw LCHostSignError.needsResync(sim) }
        }
        guard let ec = intValue(status["ec"]), ec != 0 else { return }
        // -29004 = 身份被拒（换身份重试，见 LCHostSignManager）
        if ec == -29004 { throw LCHostSignError.environmentMismatch }
        if ec == -20970 {
            throw LCHostSignError.server(
                "Apple 在检查密码之前拒绝了登录（-20970）。先核对邮箱没输错；没错多半是 Apple 侧问题，反复试可能锁账号，稍后再试。")
        }
        let em = status["em"] as? String
        throw LCHostSignError.server(
            em.map { "\(context)失败：\($0)（ec=\(ec)）" } ?? "\(context)失败（ec=\(ec)）")
    }

    private func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    private func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        if let data = value as? Data { return String(data: data, encoding: .utf8) }
        return nil
    }

    private static func iso8601Now() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: Date())
    }
}

// MARK: - CommonCrypto 薄封装

private enum LCGSACrypto {
    static func sha256(_ parts: [Data]) -> Data {
        var all = Data()
        for part in parts { all.append(part) }
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        // 空输入时给一个非空缓冲、长度传 0，避免 nil 指针。
        let input = all.isEmpty ? Data([0]) : all
        input.withUnsafeBytes { raw in
            _ = CC_SHA256(raw.baseAddress, CC_LONG(all.count), &digest)
        }
        return Data(digest)
    }

    static func hmacSHA256(key: Data, data: Data) -> Data {
        var mac = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        key.withUnsafeBytes { keyBytes in
            data.withUnsafeBytes { dataBytes in
                CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256),
                       keyBytes.baseAddress, key.count,
                       dataBytes.baseAddress, data.count, &mac)
            }
        }
        return Data(mac)
    }

    static func pbkdf2(password: Data, salt: Data, iterations: Int, keyLength: Int) throws -> Data {
        var derived = [UInt8](repeating: 0, count: keyLength)
        let status: Int32 = password.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     passwordBytes.bindMemory(to: CChar.self).baseAddress,
                                     password.count,
                                     saltBytes.bindMemory(to: UInt8.self).baseAddress,
                                     salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                     UInt32(iterations), &derived, keyLength)
            }
        }
        guard status == kCCSuccess else {
            throw LCHostSignError.server("PBKDF2 失败（\(status)）")
        }
        return Data(derived)
    }

    /// apptokens et：AES-256-GCM，头 "XYZ" 作 AAD、其后 16 字节 nonce、
    /// 末尾 16 字节 tag（上游 decrypt_gcm 同口径）。
    static func aesGCMDecryptXYZ(data: Data, key: Data) throws -> Data {
        guard data.count > 3 + 16 + 16, data.prefix(3) == Data("XYZ".utf8) else {
            throw LCHostSignError.server("门户票据格式不对（et 头不是 XYZ）")
        }
        let nonce = data.subdata(in: 3..<19)
        let cipherAndTag = data.subdata(in: 19..<data.count)
        let cipher = cipherAndTag.prefix(cipherAndTag.count - 16)
        let tag = cipherAndTag.suffix(16)
        var output = [UInt8](repeating: 0, count: cipher.count)
        var tagOut = [UInt8](tag)
        let status: Int32 = key.withUnsafeBytes { keyBytes in
            nonce.withUnsafeBytes { nonceBytes in
                cipher.withUnsafeBytes { cipherBytes in
                    output.withUnsafeMutableBytes { outputBytes in
                        CCCryptorGCMOneshotDecrypt(
                            CCAlgorithm(kCCAlgorithmAES),
                            keyBytes.baseAddress, key.count,
                            nonceBytes.baseAddress, nonce.count,
                            Data("XYZ".utf8).withUnsafeBytes { $0.baseAddress }, 3,
                            cipherBytes.baseAddress, cipher.count,
                            outputBytes.baseAddress,
                            &tagOut, tagOut.count)
                    }
                }
            }
        }
        guard status == Int32(kCCSuccess) else {
            throw LCHostSignError.server("门户票据 GCM 解密失败（status=\(status)）")
        }
        return Data(output)
    }

    static func aesCBCDecrypt(data: Data, key: Data, iv: Data) throws -> Data {
        var output = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var written = 0
        let status: Int32 = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                data.withUnsafeBytes { dataBytes in
                    output.withUnsafeMutableBytes { outputBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count,
                                ivBytes.baseAddress,
                                dataBytes.baseAddress, data.count,
                                outputBytes.baseAddress, outputBytes.count, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw LCHostSignError.server("spd AES 解密失败（\(status)）")
        }
        return Data(output.prefix(written))
    }

    static func randomBytes(_ count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw LCHostSignError.server("安全随机数生成失败")
        }
        return bytes
    }

    static func hexLower(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) { diff |= a ^ b }
        return diff == 0
    }
}

// MARK: - BigUInt（够 SRP 用：加减乘、取模、比较）

private struct LCGSABigUInt: Comparable, Equatable {
    /// 小端 32 位 limb，已归一化（无高位零 limb）；零 = 空数组。
    private var limbs: [UInt32]

    static let zero = LCGSABigUInt(limbs: [])

    /// RFC 5054 附录 A 2048-bit 组素数 N。
    static let rfc5054_2048 = LCGSABigUInt.fromHex(
        "AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050"
        + "A37329CBB4A099ED8193E0757767A13DD52312AB4B03310DCD7F48A9DA04FD50"
        + "E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B8"
        + "55F97993EC975EEAA80D740ADBF4FF747359D041D5C33EA71D281E446B14773B"
        + "CA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748"
        + "544523B524B0D57D5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6"
        + "AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6"
        + "94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73")

    init(limbs: [UInt32]) {
        var trimmed = limbs
        while trimmed.last == 0 { trimmed.removeLast() }
        self.limbs = trimmed
    }

    init(_ value: UInt32) {
        self.init(limbs: value == 0 ? [] : [value])
    }

    init(bigEndian data: Data) {
        var result = LCGSABigUInt.zero
        for byte in data {
            result = result.shiftedLeft(byBits: 8).adding(LCGSABigUInt(UInt32(byte)))
        }
        self = result
    }

    private static func fromHex(_ hex: String) -> LCGSABigUInt {
        func nibble(_ character: Character) -> UInt8 {
            switch character {
            case "0"..."9": return UInt8(character.unicodeScalars.first!.value - 48)
            case "a"..."f": return UInt8(character.unicodeScalars.first!.value - 87)
            case "A"..."F": return UInt8(character.unicodeScalars.first!.value - 55)
            default: return 0
            }
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var iterator = hex.makeIterator()
        while let high = iterator.next(), let low = iterator.next() {
            bytes.append(nibble(high) << 4 | nibble(low))
        }
        return LCGSABigUInt(bigEndian: Data(bytes))
    }

    var isZero: Bool { limbs.isEmpty }
    var isEven: Bool { (limbs.first ?? 0) & 1 == 0 }

    var bitLength: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(_ index: Int) -> Bool {
        let limb = index / 32
        guard limb < limbs.count else { return false }
        return (limbs[limb] >> (index % 32)) & 1 == 1
    }

    static func < (lhs: LCGSABigUInt, rhs: LCGSABigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count { return lhs.limbs.count < rhs.limbs.count }
        var i = lhs.limbs.count - 1
        while i >= 0 {
            if lhs.limbs[i] != rhs.limbs[i] { return lhs.limbs[i] < rhs.limbs[i] }
            i -= 1
        }
        return false
    }

    func adding(_ other: LCGSABigUInt) -> LCGSABigUInt {
        var out: [UInt32] = []
        out.reserveCapacity(max(limbs.count, other.limbs.count) + 1)
        var carry: UInt64 = 0
        for i in 0..<max(limbs.count, other.limbs.count) {
            let sum = UInt64(i < limbs.count ? limbs[i] : 0)
                + UInt64(i < other.limbs.count ? other.limbs[i] : 0) + carry
            out.append(UInt32(truncatingIfNeeded: sum))
            carry = sum >> 32
        }
        if carry > 0 { out.append(UInt32(carry)) }
        return LCGSABigUInt(limbs: out)
    }

    /// 要求 self >= other。
    func subtracting(_ other: LCGSABigUInt) -> LCGSABigUInt {
        precondition(self >= other)
        var out: [UInt32] = []
        out.reserveCapacity(limbs.count)
        var borrow: UInt64 = 0
        for i in limbs.indices {
            let sub = UInt64(i < other.limbs.count ? other.limbs[i] : 0) + borrow
            let current = UInt64(limbs[i])
            if current >= sub {
                out.append(UInt32(current - sub))
                borrow = 0
            } else {
                out.append(UInt32(truncatingIfNeeded: (UInt64(1) << 32) + current - sub))
                borrow = 1
            }
        }
        return LCGSABigUInt(limbs: out)
    }

    func subtractingSmall(_ value: UInt32) -> LCGSABigUInt {
        subtracting(LCGSABigUInt(value))
    }

    func shiftedLeft(byBits bits: Int) -> LCGSABigUInt {
        guard !isZero else { return .zero }
        let limbShift = bits / 32
        let bitShift = bits % 32
        var out = [UInt32](repeating: 0, count: limbShift)
        var carry: UInt32 = 0
        for limb in limbs {
            if bitShift == 0 {
                out.append(limb)
            } else {
                out.append((limb << bitShift) | carry)
                carry = limb >> (32 - bitShift)
            }
        }
        if carry > 0 { out.append(carry) }
        return LCGSABigUInt(limbs: out)
    }

    func multiplied(by other: LCGSABigUInt) -> LCGSABigUInt {
        guard !isZero, !other.isZero else { return .zero }
        var out = [UInt32](repeating: 0, count: limbs.count + other.limbs.count + 1)
        for i in limbs.indices {
            var carry: UInt64 = 0
            for j in other.limbs.indices {
                let index = i + j
                let sum = UInt64(out[index]) + UInt64(limbs[i]) * UInt64(other.limbs[j]) + carry
                out[index] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
            }
            var index = i + other.limbs.count
            while carry > 0 {
                let sum = UInt64(out[index]) + carry
                out[index] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
                index += 1
            }
        }
        return LCGSABigUInt(limbs: out)
    }

    /// 二进制长除取模：逐位移入余数，够减就减。mulmod = multiplied + 本函数。
    func remainder(dividingBy modulus: LCGSABigUInt) -> LCGSABigUInt {
        precondition(!modulus.isZero)
        guard self >= modulus else { return self }
        var remainder = LCGSABigUInt.zero
        var i = bitLength - 1
        while i >= 0 {
            remainder.shiftLeftByOneInPlace()
            if bit(i) {
                if remainder.limbs.isEmpty {
                    remainder.limbs = [1]
                } else {
                    remainder.limbs[0] |= 1
                }
            }
            if remainder >= modulus {
                remainder.subtractInPlace(modulus)
            }
            i -= 1
        }
        return remainder
    }

    private mutating func shiftLeftByOneInPlace() {
        var carry: UInt32 = 0
        for i in limbs.indices {
            let newCarry = limbs[i] >> 31
            limbs[i] = (limbs[i] << 1) | carry
            carry = newCarry
        }
        if carry > 0 { limbs.append(carry) }
    }

    /// 要求 self >= other。
    private mutating func subtractInPlace(_ other: LCGSABigUInt) {
        var borrow: UInt64 = 0
        for i in limbs.indices {
            let sub = UInt64(i < other.limbs.count ? other.limbs[i] : 0) + borrow
            let current = UInt64(limbs[i])
            if current >= sub {
                limbs[i] = UInt32(current - sub)
                borrow = 0
            } else {
                limbs[i] = UInt32(truncatingIfNeeded: (UInt64(1) << 32) + current - sub)
                borrow = 1
            }
        }
        while limbs.last == 0 { limbs.removeLast() }
    }

    func bigEndianData(paddedTo length: Int? = nil) -> Data {
        var bytes: [UInt8] = []
        for limb in limbs.reversed() {
            bytes.append(UInt8(truncatingIfNeeded: limb >> 24))
            bytes.append(UInt8(truncatingIfNeeded: limb >> 16))
            bytes.append(UInt8(truncatingIfNeeded: limb >> 8))
            bytes.append(UInt8(truncatingIfNeeded: limb))
        }
        while bytes.count > 1, bytes.first == 0 { bytes.removeFirst() }
        if bytes.isEmpty { bytes = [0] }
        if let length, bytes.count < length {
            bytes = [UInt8](repeating: 0, count: length - bytes.count) + bytes
        }
        return Data(bytes)
    }
}

// MARK: - modpow（SecKey RSA raw 优先，BigUInt 回退）

private enum LCGSAModPow {
    static func modPow(base: LCGSABigUInt, exponent: LCGSABigUInt,
                       modulus: LCGSABigUInt) -> LCGSABigUInt {
        if exponent.isZero {
            return LCGSABigUInt(1).remainder(dividingBy: modulus)
        }
        let baseMod = base.remainder(dividingBy: modulus)
        if baseMod.isZero || baseMod == LCGSABigUInt(1) { return baseMod }
        if exponent.bitLength <= 16 {
            return bigUIntModPow(base: baseMod, exponent: exponent, modulus: modulus)
        }
        // RSA 公钥指数须为奇数：偶指数拆成 (exp-1) 次幂再乘一次底数。
        if exponent.isEven {
            let odd = modPow(base: baseMod, exponent: exponent.subtractingSmall(1),
                             modulus: modulus)
            return odd.multiplied(by: baseMod).remainder(dividingBy: modulus)
        }
        if let result = rsaRawModPow(base: baseMod, exponent: exponent, modulus: modulus) {
            return result
        }
        return bigUIntModPow(base: baseMod, exponent: exponent, modulus: modulus)
    }

    /// 平方乘 + 二进制 divmod mulmod。正确但慢，只作 SecKey 不可用时的回退。
    private static func bigUIntModPow(base: LCGSABigUInt, exponent: LCGSABigUInt,
                                      modulus: LCGSABigUInt) -> LCGSABigUInt {
        var result = LCGSABigUInt(1)
        var i = exponent.bitLength - 1
        while i >= 0 {
            result = result.multiplied(by: result).remainder(dividingBy: modulus)
            if exponent.bit(i) {
                result = result.multiplied(by: base).remainder(dividingBy: modulus)
            }
            i -= 1
        }
        return result
    }

    /// 把 (modulus, exponent) 拼成 DER RSAPublicKey 喂 SecKey，rsaEncryptionRaw
    /// 即 base^exponent mod modulus。Security 框架可能拒绝素数模数/大指数，
    /// 任一步失败返回 nil 走 BigUInt 回退，不把登录卡死在这里。
    private static func rsaRawModPow(base: LCGSABigUInt, exponent: LCGSABigUInt,
                                     modulus: LCGSABigUInt) -> LCGSABigUInt? {
        let der = derSequence(derInteger(modulus.bigEndianData())
                              + derInteger(exponent.bigEndianData()))
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var createError: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(der) as CFData,
                                             attributes as CFDictionary,
                                             &createError) else { return nil }
        guard SecKeyIsAlgorithmSupported(key, .encrypt, .rsaEncryptionRaw) else { return nil }
        var encryptError: Unmanaged<CFError>?
        guard let output = SecKeyCreateEncryptedData(
                key, .rsaEncryptionRaw,
                base.bigEndianData(paddedTo: 256) as CFData,
                &encryptError) else { return nil }
        let result = LCGSABigUInt(bigEndian: output as Data)
        guard result < modulus else { return nil }
        return result
    }

    private static func derLength(_ length: Int) -> [UInt8] {
        if length < 128 { return [UInt8(length)] }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xff), at: 0)
            value >>= 8
        }
        return [UInt8(0x80 | bytes.count)] + bytes
    }

    private static func derInteger(_ bigEndian: Data) -> [UInt8] {
        var bytes = [UInt8](bigEndian)
        while bytes.count > 1, bytes.first == 0 { bytes.removeFirst() }
        if let first = bytes.first, first & 0x80 != 0 { bytes.insert(0, at: 0) }
        return [0x02] + derLength(bytes.count) + bytes
    }

    private static func derSequence(_ body: [UInt8]) -> [UInt8] {
        [0x30] + derLength(body.count) + body
    }
}

// MARK: - 开发者门户（V42，照 isideload dev/* 上游口径）
//
// apptokens 换 com.apple.gs.xcode.auth 票据（checksum=HMAC(sk,
// "apptokens"+dsid+app)，et 为 AES-256-GCM：头 "XYZ" 作 AAD、
// 16 字节 nonce），再走 developerservices2 QH65B2 plist 接口：
// listTeams / listAppIds / addAppId / updateAppId / deleteAppId /
// listApplicationGroups / addApplicationGroup / listDevices /
// addDevice / listProvisioningProfiles /
// downloadTeamProvisioningProfile / listAllDevelopmentCerts。
// 头：Anisette 全套 + X-Apple-GS-Token + X-Apple-I-Identity-Id；
// 体：clientId XABBG36SBA / protocolVersion QH65B2 / requestId /
// userLocale en_US。票据不进日志。

struct LCDevTeam: Identifiable, Equatable {
    let id: String
    let name: String
    let type: String?
}
struct LCDevAppID: Identifiable, Equatable {
    let id: String            // appIdId
    let identifier: String
    let name: String
    let expiry: Date?
    let features: [String: Bool]
}
struct LCDevGroup: Identifiable, Equatable {
    let id: String            // applicationGroup
    let identifier: String
    let name: String
}
struct LCDevDevice: Identifiable, Equatable {
    let id: String            // deviceId 或 deviceNumber
    let name: String
    let udid: String
    let status: String?
}
struct LCDevProfile: Identifiable, Equatable {
    let id: String            // provisioningProfileId
    let name: String
    let uuid: String
    let expiry: Date?
    let status: String?
    /// V46: 关联的 appIdId（门户给了才有，已签列表合并到期用）。
    var appIDID: String? = nil
}
struct LCDevCert: Identifiable, Equatable {
    let id: String
    let name: String
    let expiry: Date?
    let status: String?
    var serial: String? = nil
    var machineName: String? = nil
    /// V44: 证书本体 DER（certContent），自动生成复用匹配要用。
    var certContent: Data? = nil
    /// V44: certificateType.maxActiveCerts（门户给的上限，可能没有）。
    var maxActiveCerts: Int? = nil
}

/// V43: downloadTeamProvisioningProfile 拉回的完整描述文件。
/// data 是原始 .mobileprovision（CMS 签名 plist），entitlements
/// 是从中解析出的 Entitlements 字典（签名时逐字用它，不自造
/// 权限，保证 ⊆ 描述文件），expiry 为 ExpirationDate。
struct LCDevDownloadedProfile {
    let data: Data
    let entitlements: [String: Any]
    let expiry: Date?
    let uuid: String?
    let teamID: String?
    /// application-identifier 去掉团队前缀后的 bundle ID。
    let bundleID: String?
}

/// App ID 权限开关（features 键照 Apple 门户口径；未知键只读展示）。
enum LCDevCapability: CaseIterable {
    case appGroups, iCloud, push, associatedDomains, healthKit, homeKit,
         wirelessAccessory, dataProtection, interAppAudio, passbook,
         vpn, networkExtensions, multipath, hotspot, nfc, personalVPN,
         increasedMemoryLimit, extendedVirtualAddressing, increasedDebuggingMemoryLimit
    var key: String {
        switch self {
        case .appGroups: return "APG3427HIY"
        case .iCloud: return "com.apple.developer.icloud-services"
        case .push: return "push"
        case .associatedDomains: return "com.apple.developer.associated-domains"
        case .healthKit: return "healthKit"
        case .homeKit: return "homeKit"
        case .wirelessAccessory: return "wirelessAccessoryConfiguration"
        case .dataProtection: return "dataProtection"
        case .interAppAudio: return "interAppAudio"
        case .passbook: return "passbook"
        case .vpn: return "vpnConfiguration"
        case .networkExtensions: return "com.apple.developer.networking.networkextension"
        case .multipath: return "com.apple.developer.networking.multipath"
        case .hotspot: return "com.apple.developer.networking.HotspotConfiguration"
        case .nfc: return "com.apple.developer.nfc.readersession.formats"
        case .personalVPN: return "com.apple.developer.networking.vpn.api"
        case .increasedMemoryLimit: return "INCREASED_MEMORY_LIMIT"
        case .extendedVirtualAddressing: return "EXTENDED_VIRTUAL_ADDRESSING"
        case .increasedDebuggingMemoryLimit: return "INCREASED_DEBUGGING_MEMORY_LIMIT"
        }
    }
    /// 英文原名副标题（内存三项门户口径名，其余 nil）。
    var subtitle: String? {
        switch self {
        case .increasedMemoryLimit: return "Increased Memory Limit"
        case .extendedVirtualAddressing: return "Extended Virtual Addressing"
        case .increasedDebuggingMemoryLimit: return "Increased Debugging Memory Limit"
        default: return nil
        }
    }
    var label: String {
        switch self {
        case .appGroups: return "App Groups"
        case .iCloud: return "iCloud"
        case .push: return "推送通知"
        case .associatedDomains: return "Associated Domains"
        case .healthKit: return "HealthKit"
        case .homeKit: return "HomeKit"
        case .wirelessAccessory: return "无线配件配置"
        case .dataProtection: return "数据保护"
        case .interAppAudio: return "Inter-App Audio"
        case .passbook: return "Wallet"
        case .vpn: return "VPN 配置"
        case .networkExtensions: return "Network Extensions"
        case .multipath: return "Multipath"
        case .hotspot: return "Hotspot Configuration"
        case .nfc: return "NFC 标签读取"
        case .personalVPN: return "Personal VPN"
        case .increasedMemoryLimit: return "提高内存上限"
        case .extendedVirtualAddressing: return "扩展虚拟寻址"
        case .increasedDebuggingMemoryLimit: return "提高调试内存上限"
        }
    }
}

struct LCDeveloperPortal {
    let session: LCHostSession
    private let urlSession: URLSession

    init(session: LCHostSession) {
        self.session = session
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        urlSession = URLSession(configuration: config)
    }

    // MARK: 票据

    /// V54: 签名链刷新票据走门户同一通道（同节点同身份
    /// apptokens），不再走另一套身份刷新断连接。
    func freshAppToken() async throws -> String {
        let anisette = try await LCAnisetteV3.shared.fetchHeaders(
            sessionNodeURL: session.anisetteNodeURL)
        return try await appToken(anisette: anisette)
    }

    /// V59: apptokens 票据缓存（同 dsid+节点 8 分钟）。
    /// 旧版每个 devRequest 都换一次票：刷新主应用+两扩展、
    /// 复用 listTeams+listCertificates，每步跑二三次且
    /// apptokens 非零概率叠加。缓存后一轮只换一次；
    /// 门户报 1100 时失效缓存重换一次（见 devRequest）。
    private static var tokenCache: (key: String, token: String, at: Date)?
    private static let tokenCacheLock = NSLock()
    private var tokenCacheKey: String {
        session.dsid + "|" + (session.anisetteNodeURL ?? "")
    }
    private func cachedAppToken() -> String? {
        Self.tokenCacheLock.lock()
        defer { Self.tokenCacheLock.unlock() }
        guard let cache = Self.tokenCache, cache.key == tokenCacheKey,
              Date().timeIntervalSince(cache.at) < 480 else { return nil }
        return cache.token
    }
    private func storeAppToken(_ token: String) {
        Self.tokenCacheLock.lock()
        Self.tokenCache = (tokenCacheKey, token, Date())
        Self.tokenCacheLock.unlock()
    }
    private func invalidateAppToken() {
        Self.tokenCacheLock.lock()
        if Self.tokenCache?.key == tokenCacheKey { Self.tokenCache = nil }
        Self.tokenCacheLock.unlock()
    }

    private func appToken(anisette: LCAnisetteHeaders) async throws -> String {
        if let cached = cachedAppToken() { return cached }
        // V75: 当前身份与登录身份不一致先恢复登录身份再
        // 取头换票（票据绑登录身份，漂移即 -22411）。
        var anisette = anisette
        if let bound = session.anisetteIdentifier, !bound.isEmpty,
           LCAnisetteV3.shared.identifier.uuidString != bound {
            LCAnisetteV3.shared.restoreIdentifier(bound)
            if let refetched = try? await LCAnisetteV3.shared
                .fetchHeaders(sessionNodeURL: session.anisetteNodeURL) {
                anisette = refetched
            }
        }
        do {
            let token = try await appTokenOnce(anisette: anisette)
            storeAppToken(token)
            if anisette.node.url != session.anisetteNodeURL {
                // V76: 登录节点超时切到别的节点且换票成功 →
                // 会话节点更新落盘，下次直接走活节点，
                // 不再每回先等登录节点超时。
                let dsid = session.dsid
                let url = anisette.node.url
                await MainActor.run {
                    LCHostSignManager.shared
                        .adoptRecoveredAnisetteNode(url, dsid: dsid)
                }
            } else if session.anisetteIdentifier == nil {
                let dsid = session.dsid
                let url = anisette.node.url
                await MainActor.run {
                    LCHostSignManager.shared
                        .backfillAnisetteBinding(nodeURL: url, dsid: dsid)
                }
            }
            return token
        } catch let error as LCHostSignError {
            // V53: -22411 先同节点刷新 Anisette 头重试一次，
            // 不直接判登录掉了；重试仍拒才如实报。
            guard case .server(let msg) = error, msg.contains("-22411") else {
                throw error
            }
            LCV22LogWrite("门户票据 -22411，同节点刷新头重试一次",
                          category: .signing, level: .warning)
            do {
                let fresh = try await LCAnisetteV3.shared.fetchHeaders(for: anisette.node, allowProvisioning: false)
                let token = try await appTokenOnce(anisette: fresh)
                storeAppToken(token)
                return token
            } catch let retryError as LCHostSignError {
                guard case .server(let retryMsg) = retryError,
                      retryMsg.contains("-22411") else {
                    throw retryError
                }
            }
            // V77: 同节点仍 -22411 只试同 ADI 库且已有
            // adi_pb 的节点（同一套身份，isideload 槽位
            // 口径）；跨库试错/重新 provisioning 会换
            // 机器把票据彻底弄丢，旧版正是这样。全拒
            // 如实报，会话与票据原样保留不登出。
            let pool = await LCAnisetteNodePool.shared
            var tried = 0
            let loginAdi = LCAnisetteV3.shared.storedAdi(for: anisette.node)
            for node in await pool.candidates()
            where node.url != anisette.node.url && tried < 6
                && node.library == anisette.node.library {
                tried += 1
                guard let headers = try? await LCAnisetteV3.shared
                    .fetchHeaders(for: node, allowProvisioning: false,
                                  adiOverride: loginAdi),
                      let token = try? await appTokenOnce(anisette: headers)
                else { continue }
                storeAppToken(token)
                let dsid = session.dsid
                let url = node.url
                await MainActor.run {
                    LCHostSignManager.shared
                        .adoptRecoveredAnisetteNode(url, dsid: dsid)
                }
                LCV22LogWrite("门户票据 -22411 已在其它节点换通",
                              category: .signing)
                return token
            }
            // V78: 同身份同库全拒 = 票据真过期（几小时
            // 寿命，别家靠存密码静默重登保住）。用派生
            // 钥匙静默重登换新票再换一次；没材料/失败
            // 才如实报 -22411，票据与身份原样保留。
            if let fresh = await LCHostSignManager.shared
                .reauthenticateIfPossible() {
                let headers = try await LCAnisetteV3.shared
                    .fetchHeaders(sessionNodeURL: fresh.anisetteNodeURL)
                let token = try await LCDeveloperPortal(session: fresh)
                    .appTokenOnce(anisette: headers)
                storeAppToken(token)
                return token
            }
            throw error
        }
    }

    private func appTokenOnce(anisette: LCAnisetteHeaders) async throws -> String {
        guard let sk = session.sessionKey, let cookie = session.sessionCookie else {
            throw LCHostSignError.server("当前登录会话没有门户票据材料（旧版登录的），登出重新登录一次即可")
        }
        let app = "com.apple.gs.xcode.auth"
        var checksumInput = Data("apptokens".utf8)
        checksumInput.append(Data(session.dsid.utf8))
        checksumInput.append(Data(app.utf8))
        let checksum = LCGSACrypto.hmacSHA256(key: sk, data: checksumInput)
        guard let url = URL(string: "https://gsa.apple.com/grandslam/GsService2") else {
            throw LCHostSignError.server("GSA 地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(anisette.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(anisette.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue("14.2 (14C18)", forHTTPHeaderField: "X-Xcode-Version")
        request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
        var cpd: [String: Any] = ["bootstrap": "true", "icscrec": "true", "loc": "en_US",
                                  "pbe": "false", "prkgen": "true", "svct": "iCloud"]
        for key in ["X-Mme-Device-Id", "X-Apple-I-MD", "X-Apple-I-MD-M"] {
            if let value = anisette.values[key] { cpd[key] = value }
        }
        let body: [String: Any] = ["Header": ["Version": "1.0.1"], "Request": [
            "app": [app], "c": cookie, "checksum": checksum, "cpd": cpd,
            "o": "apptokens", "u": session.dsid, "t": session.authToken,
        ]]
        request.httpBody = try? PropertyListSerialization.data(
            fromPropertyList: body, format: .xml, options: 0)
        let (data, http) = try await send(request)
        guard let plist = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any] else {
            throw LCHostSignError.server("apptokens 返回非 plist（HTTP \(http.statusCode)）")
        }
        let response = (plist["Response"] as? [String: Any]) ?? plist
        if let status = response["Status"] as? [String: Any],
           let ec = (status["ec"] as? NSNumber)?.intValue, ec != 0 {
            throw LCHostSignError.server("门户票据换取失败（ec=\(ec)），可能要重新登录")
        }
        guard let et = response["et"] as? Data else {
            throw LCHostSignError.server("apptokens 返回缺少 et")
        }
        let plain = try LCGSACrypto.aesGCMDecryptXYZ(data: et, key: sk)
        guard let tokenDict = (try? PropertyListSerialization.propertyList(
                from: plain, options: [], format: nil)) as? [String: Any],
              let t = tokenDict["t"] as? [String: Any],
              let appDict = t[app] as? [String: Any],
              let token = appDict["token"] as? String else {
            throw LCHostSignError.server("门户票据解密后不完整")
        }
        return token
    }

    // MARK: 通用 dev 请求

    private func devRequest(endpoint: String, iosSegment: Bool = true,
                            teamID: String? = nil,
                            extra: [String: Any] = [:],
                            anisette: LCAnisetteHeaders) async throws -> [String: Any] {
        do {
            return try await devRequestOnce(
                endpoint: endpoint, iosSegment: iosSegment,
                teamID: teamID, extra: extra, anisette: anisette)
        } catch let error as LCHostSignError {
            // 缓存票据过期（1100）：失效后只重换重跑一次。
            guard case .server(let msg) = error, msg.contains("1100") else {
                throw error
            }
            invalidateAppToken()
            LCV22LogWrite("门户 \(endpoint) 1100，失效票据缓存重跑一次",
                          category: .signing, level: .warning)
            return try await devRequestOnce(
                endpoint: endpoint, iosSegment: iosSegment,
                teamID: teamID, extra: extra, anisette: anisette)
        }
    }

    private func devRequestOnce(endpoint: String, iosSegment: Bool = true,
                            teamID: String? = nil,
                            extra: [String: Any] = [:],
                            anisette: LCAnisetteHeaders) async throws -> [String: Any] {
        let token = try await appToken(anisette: anisette)
        let segment = iosSegment ? "ios/" : ""
        guard let url = URL(string:
            "https://developerservices2.apple.com/services/QH65B2/\(segment)\(endpoint).action?clientId=XABBG36SBA")
        else { throw LCHostSignError.server("门户地址无效") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        // V45: 上游 GrandSlam::post() 恒带 base_headers 的 plist
        // Content-Type/Accept，漏了门户直接 415（真机 listTeams）。
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue(anisette.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(anisette.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue("14.2 (14C18)", forHTTPHeaderField: "X-Xcode-Version")
        request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
        for (key, value) in anisette.values where key.hasPrefix("X-Apple") || key.hasPrefix("X-Mme") {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue(token, forHTTPHeaderField: "X-Apple-GS-Token")
        request.setValue(session.dsid, forHTTPHeaderField: "X-Apple-I-Identity-Id")
        var body: [String: Any] = [
            "clientId": "XABBG36SBA",
            "protocolVersion": "QH65B2",
            "requestId": UUID().uuidString.uppercased(),
            "userLocale": ["en_US"],
        ]
        if let teamID { body["teamId"] = teamID }
        for (key, value) in extra { body[key] = value }
        request.httpBody = try? PropertyListSerialization.data(
            fromPropertyList: body, format: .xml, options: 0)
        let (data, http) = try await send(request)
        guard let plist = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any] else {
            throw LCHostSignError.server("门户 \(endpoint) 返回非 plist（HTTP \(http.statusCode)）")
        }
        if let code = (plist["resultCode"] as? NSNumber)?.intValue, code != 0 {
            let message = (plist["userString"] as? String)
                ?? (plist["resultString"] as? String) ?? "门户请求失败"
            LCV22LogWrite("开发者门户 \(endpoint) 失败 resultCode=\(code)", category: .signing, level: .warning)
            // V44: 7460 = 证书数量上限（上游 cert_identity 同口径），
            // 单独分流，界面跳证书页让用户选吊销，不自动吊销。
            if code == 7460 { throw LCHostSignError.certificateLimitReached }
            throw LCHostSignError.server("\(message)（resultCode=\(code)）")
        }
        return plist
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw LCHostSignError.server("门户无 HTTP 响应")
            }
            return (data, http)
        } catch let error as LCHostSignError {
            throw error
        } catch {
            throw LCHostSignError.server("网络错误：\(error.localizedDescription)")
        }
    }

    // MARK: 团队 / App IDs / 权限

    func listTeams(anisette: LCAnisetteHeaders) async throws -> [LCDevTeam] {
        let plist = try await devRequest(endpoint: "listTeams", iosSegment: false, anisette: anisette)
        return ((plist["teams"] as? [[String: Any]]) ?? []).compactMap {
            guard let id = $0["teamId"] as? String else { return nil }
            return LCDevTeam(id: id, name: ($0["name"] as? String) ?? id,
                             type: $0["type"] as? String)
        }
    }

    func listAppIDs(teamID: String, anisette: LCAnisetteHeaders) async throws -> [LCDevAppID] {
        let plist = try await devRequest(endpoint: "listAppIds", teamID: teamID, anisette: anisette)
        return ((plist["appIds"] as? [[String: Any]]) ?? []).map { parseAppID($0) }
    }

    private func parseAppID(_ dict: [String: Any]) -> LCDevAppID {
        var features: [String: Bool] = [:]
        if let raw = dict["features"] as? [String: Any] {
            for (key, value) in raw {
                if let bool = value as? Bool { features[key] = bool }
                else if let number = value as? NSNumber { features[key] = number.boolValue }
                else if let string = value as? String { features[key] = (string == "true" || string == "1") }
            }
        }
        return LCDevAppID(
            id: (dict["appIdId"] as? String) ?? "",
            identifier: (dict["identifier"] as? String) ?? "",
            name: (dict["name"] as? String) ?? "",
            expiry: dict["expirationDate"] as? Date,
            features: features)
    }

    /// V43: 返回新建的 App ID（响应 appId 字典；响应不带时回查
    /// 列表按 identifier 找，找不到如实报错）。@discardableResult
    /// 保持门户页旧调用兼容。
    @discardableResult
    func addAppID(teamID: String, name: String, identifier: String,
                  anisette: LCAnisetteHeaders) async throws -> LCDevAppID {
        let plist = try await devRequest(endpoint: "addAppId", teamID: teamID,
                                         extra: ["identifier": identifier,
                                                 "name": Self.registrationName(name, identifier: identifier, fallback: "App")],
                                         anisette: anisette)
        if let dict = plist["appId"] as? [String: Any] {
            let created = parseAppID(dict)
            if !created.id.isEmpty { return created }
        }
        let all = try await listAppIDs(teamID: teamID, anisette: anisette)
        guard let found = all.first(where: { $0.identifier == identifier }) else {
            throw LCHostSignError.server("App ID 已提交注册但回查不到（\(identifier)），稍后在开发者门户里确认")
        }
        return found
    }

    func deleteAppID(teamID: String, appIDID: String,
                     anisette: LCAnisetteHeaders) async throws {
        _ = try await devRequest(endpoint: "deleteAppId", teamID: teamID,
                                 extra: ["appIdId": appIDID], anisette: anisette)
    }

    /// 改名/权限开关都走 updateAppId（上游 update_app_id 同口径）。
    func updateAppID(teamID: String, appIDID: String,
                     extra: [String: Any],
                     anisette: LCAnisetteHeaders) async throws {
        var fields = extra
        if let rawName = fields["name"] as? String {
            let normalized = Self.normalizeName(rawName)
            if normalized.isEmpty {
                fields.removeValue(forKey: "name")
            } else {
                fields["name"] = normalized
            }
        }
        fields["appIdId"] = appIDID
        _ = try await devRequest(endpoint: "updateAppId", teamID: teamID,
                                 extra: fields, anisette: anisette)
    }

    // MARK: App Groups

    func listGroups(teamID: String, anisette: LCAnisetteHeaders) async throws -> [LCDevGroup] {
        let plist = try await devRequest(endpoint: "listApplicationGroups",
                                         teamID: teamID, anisette: anisette)
        return ((plist["applicationGroupList"] as? [[String: Any]]) ?? []).map {
            LCDevGroup(id: ($0["applicationGroup"] as? String) ?? "",
                       identifier: ($0["identifier"] as? String) ?? "",
                       name: ($0["name"] as? String) ?? "")
        }
    }

    func addGroup(teamID: String, name: String, identifier: String,
                  anisette: LCAnisetteHeaders) async throws {
        _ = try await devRequest(endpoint: "addApplicationGroup", teamID: teamID,
                                 extra: ["name": Self.registrationName(name, identifier: identifier, fallback: "Group"),
                                         "identifier": identifier],
                                 anisette: anisette)
    }

    func deleteGroup(teamID: String, groupID: String,
                     anisette: LCAnisetteHeaders) async throws {
        _ = try await devRequest(endpoint: "deleteApplicationGroup", teamID: teamID,
                                 extra: ["applicationGroup": groupID],
                                 anisette: anisette)
    }

    // MARK: 设备

    func listDevices(teamID: String, anisette: LCAnisetteHeaders) async throws -> [LCDevDevice] {
        let plist = try await devRequest(endpoint: "listDevices", teamID: teamID, anisette: anisette)
        return ((plist["devices"] as? [[String: Any]]) ?? []).map { Self.parseDevice($0) }
    }

    /// V43: 返回新建的设备（响应 device 字典；不带时回查列表按
    /// UDID 大小写不敏感找）。@discardableResult 保持旧调用兼容。
    @discardableResult
    func addDevice(teamID: String, name: String, udid: String,
                   anisette: LCAnisetteHeaders) async throws -> LCDevDevice {
        // V46: 发请求前先验格式，UUID 形态的 identifier 不是
        // UDID，门户会 resultCode=35 拒；本地先拦下说人话。
        let cleanUDID = udid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PairingFile.isValidUDIDFormat(cleanUDID),
              cleanUDID.allSatisfy({ $0.isHexDigit || $0 == "-" }) else {
            throw LCHostSignError.server(
                "这个值不是真 UDID（应为 25 位带横线或 40 位十六进制），没发给门户。远程配对 identifier 不能当 UDID 用。")
        }
        let normalized = Self.normalizeName(name)
        let plist = try await devRequest(endpoint: "addDevice", teamID: teamID,
                                         extra: ["name": normalized.isEmpty ? "Device" : normalized,
                                                 "deviceNumber": cleanUDID],
                                         anisette: anisette)
        if let dict = plist["device"] as? [String: Any] {
            let created = Self.parseDevice(dict)
            if !created.udid.isEmpty { return created }
        }
        let all = try await listDevices(teamID: teamID, anisette: anisette)
        guard let found = all.first(where: {
            $0.udid.caseInsensitiveCompare(cleanUDID) == .orderedSame
        }) else {
            throw LCHostSignError.server("设备已提交注册但回查不到，稍后在开发者门户里确认")
        }
        return found
    }

    private static func parseDevice(_ dict: [String: Any]) -> LCDevDevice {
        let udid = (dict["deviceNumber"] as? String) ?? ""
        // 缺 deviceId 就留空（UI 禁用删除），绝不拿 UDID 冒充 deviceId。
        return LCDevDevice(id: (dict["deviceId"] as? String) ?? "",
                           name: (dict["name"] as? String) ?? udid,
                           udid: udid,
                           status: dict["status"] as? String)
    }

    func deleteDevice(teamID: String, deviceID: String,
                      anisette: LCAnisetteHeaders) async throws {
        _ = try await devRequest(endpoint: "deleteDevice", teamID: teamID,
                                 extra: ["deviceId": deviceID], anisette: anisette)
    }

    // MARK: 描述文件 / 证书

    func listProfiles(teamID: String, anisette: LCAnisetteHeaders) async throws -> [LCDevProfile] {
        let plist = try await devRequest(endpoint: "listProvisioningProfiles",
                                         teamID: teamID, anisette: anisette)
        return ((plist["provisioningProfiles"] as? [[String: Any]]) ?? []).map {
            LCDevProfile(id: ($0["provisioningProfileId"] as? String) ?? "",
                         name: ($0["name"] as? String) ?? "",
                         uuid: ($0["UUID"] as? String) ?? "",
                         expiry: $0["dateExpire"] as? Date,
                         status: $0["status"] as? String,
                         appIDID: ($0["appIdId"] as? String) ?? ($0["appIDId"] as? String))
        }
    }

    func deleteProfile(teamID: String, profileID: String,
                       anisette: LCAnisetteHeaders) async throws {
        _ = try await devRequest(endpoint: "deleteProvisioningProfile", teamID: teamID,
                                 extra: ["provisioningProfileId": profileID],
                                 anisette: anisette)
    }

    func downloadProfileExpiry(teamID: String, appIDID: String,
                               anisette: LCAnisetteHeaders) async throws -> Date? {
        let plist = try await devRequest(endpoint: "downloadTeamProvisioningProfile",
                                         teamID: teamID,
                                         extra: ["appIdId": appIDID],
                                         anisette: anisette)
        let profile = plist["provisioningProfile"] as? [String: Any]
        return profile?["dateExpire"] as? Date
    }

    /// V43: 拉完整描述文件（encodedProfile 原始字节）并解析
    /// Entitlements / 到期。CMS plist 解析照历史 LCCertSignView
    /// （46c4b4a:155-182）：XML plist 嵌在 CMS blob 里，截
    /// <?xml…</plist> 段解析。解析不到 entitlements 如实报错，
    /// 不拿空权限去签（装不上还难查）。
    func downloadProfile(teamID: String, appIDID: String,
                         anisette: LCAnisetteHeaders) async throws -> LCDevDownloadedProfile {
        let plist = try await devRequest(endpoint: "downloadTeamProvisioningProfile",
                                         teamID: teamID,
                                         extra: ["appIdId": appIDID],
                                         anisette: anisette)
        let profile = plist["provisioningProfile"] as? [String: Any]
        guard let data = profile?["encodedProfile"] as? Data, !data.isEmpty else {
            throw LCHostSignError.server("门户没返回描述文件内容（encodedProfile 为空）")
        }
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)),
              let object = try? PropertyListSerialization.propertyList(
                from: data[start.lowerBound..<end.upperBound], options: [], format: nil),
              let dict = object as? [String: Any] else {
            throw LCHostSignError.server("描述文件解析失败（CMS plist 截取不到）")
        }
        let entitlements = dict["Entitlements"] as? [String: Any] ?? [:]
        guard !entitlements.isEmpty else {
            throw LCHostSignError.server("描述文件里没有 Entitlements，不能拿它签名")
        }
        var bundleID: String?
        if let appID = entitlements["application-identifier"] as? String,
           let dot = appID.firstIndex(of: ".") {
            bundleID = String(appID[appID.index(after: dot)...])
        }
        return LCDevDownloadedProfile(
            data: data,
            entitlements: entitlements,
            expiry: (dict["ExpirationDate"] as? Date) ?? (profile?["dateExpire"] as? Date),
            uuid: dict["UUID"] as? String,
            teamID: (dict["TeamIdentifier"] as? [String])?.first,
            bundleID: bundleID)
    }

    /// V87: 把 App Group 分配给 App ID（上游 AltSign
    /// assignAppID:toGroups: / isideload assign_app_group 同口径）：
    /// assignApplicationGroupToAppId + appIdId + applicationGroups
    /// （组内部 id 数组）。注意：该端点是整组替换，调用方必须把
    /// 要保留的旧组一并传入，漏传的组会被摘掉。
    func assignGroups(teamID: String, appIDID: String,
                      groupIDs: [String],
                      anisette: LCAnisetteHeaders) async throws {
        _ = try await devRequest(endpoint: "assignApplicationGroupToAppId",
                                 teamID: teamID,
                                 extra: ["appIdId": appIDID,
                                         "applicationGroups": groupIDs],
                                 anisette: anisette)
    }

    func listCertificates(teamID: String, anisette: LCAnisetteHeaders) async throws -> [LCDevCert] {
        let plist = try await devRequest(endpoint: "listAllDevelopmentCerts",
                                         teamID: teamID, anisette: anisette)
        return ((plist["certificates"] as? [[String: Any]]) ?? []).map {
            LCDevCert(id: ($0["certificateId"] as? String)
                        ?? ($0["serialNumber"] as? String) ?? UUID().uuidString,
                      name: ($0["name"] as? String) ?? "证书",
                      expiry: $0["expirationDate"] as? Date,
                      status: $0["status"] as? String,
                      serial: $0["serialNumber"] as? String,
                      machineName: $0["machineName"] as? String,
                      certContent: $0["certContent"] as? Data,
                      maxActiveCerts: (($0["certificateType"] as? [String: Any])?["maxActiveCerts"] as? NSNumber)?.intValue)
        }
    }

    /// V44 照上游 submit_development_csr：submitDevelopmentCSR +
    /// csrContent(PEM)/machineName/machineId(大写 UUID)，响应
    /// certRequest.certRequestId 即新证书的 certificateId，
    /// 再 listAllDevelopmentCerts 按 id 取 certContent。
    func submitDevelopmentCSR(teamID: String, csrPEM: String, machineName: String,
                              anisette: LCAnisetteHeaders) async throws -> String {
        let plist = try await devRequest(
            endpoint: "submitDevelopmentCSR", teamID: teamID,
            extra: ["csrContent": csrPEM,
                    "machineName": machineName,
                    "machineId": UUID().uuidString.uppercased()],
            anisette: anisette)
        guard let request = plist["certRequest"] as? [String: Any],
              let requestID = request["certRequestId"] as? String, !requestID.isEmpty else {
            throw LCHostSignError.server("证书申请已提交但门户没返回 certRequestId，稍后在「证书」页确认")
        }
        return requestID
    }

    /// 上游 revoke_development_cert：revokeDevelopmentCert + serialNumber。
    func revokeCertificate(teamID: String, serial: String,
                           anisette: LCAnisetteHeaders) async throws {
        _ = try await devRequest(endpoint: "revokeDevelopmentCert", teamID: teamID,
                                 extra: ["serialNumber": serial],
                                 anisette: anisette)
    }

    /// 上游 normalize_app_names：只留字母数字空格（两端空白去掉）。
    /// internal：权限页改名校验要用同一口径判断能不能提交。
    static func normalizeName(_ name: String) -> String {
        String(name.filter { $0.isLetter || $0.isNumber || $0 == " " })
            .trimmingCharacters(in: .whitespaces)
    }

    /// 注册名字可空：规范化后为空就拿标识最后一段当默认名，
    /// 再不行用 fallback，不把空名字发给门户。
    private static func registrationName(_ name: String, identifier: String,
                                         fallback: String) -> String {
        let normalized = normalizeName(name)
        if !normalized.isEmpty { return normalized }
        let last = normalizeName(identifier.split(separator: ".").last.map(String.init) ?? "")
        return last.isEmpty ? fallback : last
    }
}
