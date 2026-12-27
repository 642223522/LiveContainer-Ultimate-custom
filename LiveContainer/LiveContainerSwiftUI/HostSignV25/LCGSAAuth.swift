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
//   2FA：GET /auth/verify/trusteddevice 推送，GET GsService2/validate 带 security-code 头校验。
// 红线：密码不落盘、不进日志；本文件不写 Keychain（会话由 LCHostSignManager 存）。
// 未接：开发者门户（team / 证书 / App ID）——refresh() 明说未接，不假装续签成功。
// 未真机验证：modpow 优先 SecKey RSA raw（失败回退自写 BigUInt），cpd/请求头细节、
// au/hsc 位置、validate 后重登口径均按公开协议写，合并首测须对真服务器验。

import CommonCrypto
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
                twoFactorCode: @escaping () async -> String?) async throws -> LCHostSession {
        // Apple ID 大小写不敏感，M1 里的 H(用户名) 按小写账号名算（与 u 字段一致）。
        let account = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !account.isEmpty, !password.isEmpty else {
            throw LCHostSignError.server("邮箱和密码不能为空")
        }

        let first = try await performSRP(account: account, password: password, anisette: anisette)
        guard first.needsTwoFactor else { return first.session }

        // secondaryAuth = 短信二次验证，本版只接了受信任设备，明说不假装。
        if first.au == "secondaryAuth" {
            throw LCHostSignError.server("账号要求短信二次验证，当前未接（仅支持受信任设备验证码）")
        }

        // Anisette OTP 约 60 秒有效，用户输码期间会过期，每步尽量换新头，换不到用旧的。
        let pushAnisette = await freshAnisette(fallback: anisette)
        try await requestTrustedDeviceCode(session: first.session, anisette: pushAnisette)

        guard let rawCode = await twoFactorCode() else { throw LCHostSignError.cancelled }
        let code = rawCode.filter { ("0"..."9").contains($0) }
        guard code.count == 6 else {
            throw LCHostSignError.server("验证码应为 6 位数字")
        }

        let validateAnisette = await freshAnisette(fallback: pushAnisette)
        try await validateTwoFactorCode(code, session: first.session, anisette: validateAnisette)

        // validate 成功后优先重跑一遍 SRP 拿干净票据（公开客户端有此口径）；
        // 重登失败则退回 validate 前 spd 里的票据（另一公开口径认为它此时已可信），
        // 不把已经验过码的登录打回去。
        let reloginAnisette = await freshAnisette(fallback: validateAnisette)
        if let second = try? await performSRP(account: account, password: password,
                                              anisette: reloginAnisette),
           !second.needsTwoFactor {
            return second.session
        }
        return first.session
    }

    func refresh(session: LCHostSession, anisette: LCAnisetteHeaders) async throws -> Date {
        // 门户续签本版仍接不了，明说不假装：真续签 = apptokens 换
        // com.apple.gs.xcode.auth（需 SRP 会话密钥 K 解 et，登录时未保留）
        // + developerservices2 证书/App ID/描述文件 + 重签宿主 + 配对安装，
        // 后两步不在本模块（无签名引擎/安装通道）。只报登录票据状态。
        throw LCHostSignError.server(
            "门户续签未接：登录票据在（dsid \(session.dsid)），但 apptokens 换票+证书/描述文件+重签安装未接入，不能续签")
    }

    // MARK: - SRP init / complete

    private struct SRPResult {
        let session: LCHostSession
        let au: String?
        let needsTwoFactor: Bool
    }

    private func performSRP(account: String, password: String,
                            anisette: LCAnisetteHeaders) async throws -> SRPResult {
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

        let derived = try derivePassword(password, salt: salt,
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

        // M2 = H(PAD(A) ‖ M1 ‖ K)，有则必验。
        if let m2 = complete["M2"] as? Data {
            guard m2.count == 32 else {
                throw LCHostSignError.server("GSA 返回的 M2 长度异常")
            }
            let expected = LCGSACrypto.sha256([padA, m1, sessionKey])
            guard LCGSACrypto.constantTimeEqual(m2, expected) else {
                throw LCHostSignError.server("GSA 服务器证明 M2 校验失败")
            }
        }

        // np 协商证明（corecrypto 口径，proven 实现均验）：防中间人降级 sp/篡改 spd。
        // transcript = "s2k,s2k_fo" ‖ "||" ‖ sp ‖ "|" ‖ le32(len(spd))‖spd
        //              ‖ "|" ‖ le32(len(sc))‖sc ‖ "|"
        // np = HMAC-SHA256(HMAC-SHA256(K, "HMAC key:"), SHA256(transcript))
        // 有 np 必验；无 np 接受（个别返回不带，不把登录卡死在证明缺失上）。
        if let np = complete["np"] as? Data {
            let sc = (complete["sc"] as? Data) ?? Data()
            var transcript = Data("s2k,s2k_fo||\(protocolName)|".utf8)
            transcript.append(Self.le32(spd.count)); transcript.append(spd)
            transcript.append(Data("|".utf8))
            transcript.append(Self.le32(sc.count)); transcript.append(sc)
            transcript.append(Data("|".utf8))
            let hmacKey = LCGSACrypto.hmacSHA256(key: sessionKey, data: Data("HMAC key:".utf8))
            let expected = LCGSACrypto.hmacSHA256(
                key: hmacKey, data: LCGSACrypto.sha256([transcript]))
            guard np.count == 32, LCGSACrypto.constantTimeEqual(np, expected) else {
                throw LCHostSignError.server("GSA 协商证明 np 校验失败")
            }
        }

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
                                   authToken: token, teamID: nil, certExpiry: nil),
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

    // MARK: - 2FA（受信任设备）

    private func identityToken(_ session: LCHostSession) -> String {
        Data("\(session.dsid):\(session.authToken)".utf8).base64EncodedString()
    }

    private func requestTrustedDeviceCode(session: LCHostSession,
                                          anisette: LCAnisetteHeaders) async throws {
        guard let url = URL(string: "https://gsa.apple.com/auth/verify/trusteddevice") else {
            throw LCHostSignError.server("GSA 地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        applyHeaders(&request, anisette: anisette)
        request.setValue(identityToken(session), forHTTPHeaderField: "X-Apple-Identity-Token")
        // 公开客户端口径：只要拿到 HTTP 回复即视为推送已请求（状态码不一），
        // 真没推送到时用户可取消；只有网络层失败才报错。
        _ = try await send(request)
    }

    private func validateTwoFactorCode(_ code: String, session: LCHostSession,
                                       anisette: LCAnisetteHeaders) async throws {
        guard let url = URL(string: "https://gsa.apple.com/grandslam/GsService2/validate") else {
            throw LCHostSignError.server("GSA 地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        applyHeaders(&request, anisette: anisette)
        request.setValue(identityToken(session), forHTTPHeaderField: "X-Apple-Identity-Token")
        request.setValue(code, forHTTPHeaderField: "security-code")
        let (data, http) = try await send(request)

        if let plist = (try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil)) as? [String: Any] {
            let response = (plist["Response"] as? [String: Any]) ?? plist
            if let status = response["Status"] as? [String: Any],
               let ec = intValue(status["ec"]), ec != 0 {
                if ec == -21669 {
                    throw LCHostSignError.server("验证码不正确或已过期（ec=-21669），请重新登录获取新码")
                }
                let em = status["em"] as? String
                throw LCHostSignError.server(
                    em.map { "双重认证校验失败：\($0)（ec=\(ec)）" }
                        ?? "双重认证校验失败（ec=\(ec)）")
            }
        }
        guard (200...299).contains(http.statusCode) else {
            throw LCHostSignError.server("双重认证校验失败（HTTP \(http.statusCode)）")
        }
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
        urlRequest.setValue("*/*", forHTTPHeaderField: "Accept")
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
        request.setValue(anisette.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(anisette.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(Self.iso8601Now(), forHTTPHeaderField: "X-Apple-I-Client-Time")
        // locale/timezone 与 proven 实现一致：本机 locale、时区缩写（非 identifier）。
        request.setValue(Locale.current.identifier, forHTTPHeaderField: "X-Apple-Locale")
        request.setValue(TimeZone.current.abbreviation() ?? TimeZone.current.identifier,
                         forHTTPHeaderField: "X-Apple-I-TimeZone")
        // values 已含 MD/MD-M/RINFO/MD-LU/X-Mme-Device-Id（LCAnisetteV3 补齐）。
        for (key, value) in anisette.values {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    private func cpd(_ anisette: LCAnisetteHeaders) -> [String: Any] {
        // cpd 白名单与 AltServer/proven 实现一致（V26 的 ckgen 不在白名单内，去掉）。
        var cpd: [String: Any] = [
            "bootstrap": true,
            "icscrec": true,
            "pbe": false,
            "prkgen": true,
            "svct": "iCloud",
        ]
        for key in ["X-Apple-I-MD", "X-Apple-I-MD-M", "X-Apple-I-MD-LU", "X-Mme-Device-Id"] {
            if let value = anisette.values[key] { cpd[key] = value }
        }
        if let rinfo = anisette.values["X-Apple-I-MD-RINFO"] {
            if let intRinfo = Int(rinfo) {
                cpd["X-Apple-I-MD-RINFO"] = intRinfo
            } else {
                cpd["X-Apple-I-MD-RINFO"] = rinfo
            }
        }
        cpd["X-Apple-I-SRL-NO"] = anisette.values["X-Apple-I-SRL-NO"] ?? "0"
        cpd["loc"] = anisette.values["X-Apple-Locale"]
            ?? Locale.current.identifier.replacingOccurrences(of: "-", with: "_")
        return cpd
    }

    private func freshAnisette(fallback: LCAnisetteHeaders) async -> LCAnisetteHeaders {
        (try? await LCAnisetteV3.shared.fetchHeaders()) ?? fallback
    }

    private static func le32(_ value: Int) -> Data {
        var v = UInt32(value).littleEndian
        return Data(bytes: &v, count: 4)
    }

    private func checkStatus(_ response: [String: Any], context: String) throws {
        guard let status = response["Status"] as? [String: Any],
              let ec = intValue(status["ec"]), ec != 0 else { return }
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
