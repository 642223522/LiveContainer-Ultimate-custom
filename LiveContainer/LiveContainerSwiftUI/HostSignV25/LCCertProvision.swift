// LCCertProvision.swift — 缝合怪 V62
// 登录后自动确保证书（照 SideInstaller/isideload cert_identity 口径）：
// 本机已有可用 p12（团队一致、序列号在门户列表、未过期）直接复用；
// 否则用本机持久私钥（钥匙串，按团队存）先在门户证书里找公钥匹配
// 的现成证书（SideStore 交过来的也认），没有才本地生成 RSA 2048
// 密钥对 + PKCS#10 CSR 提交 submitDevelopmentCSR，拿回 certContent
// 与私钥打包成 p12 写现有签名存储。证书满（resultCode 7460）抛
// .certificateLimitReached，由界面跳证书页让用户选吊销，绝不自动
// 吊销任何现有证书。红线：私钥/证书内容/密码不进日志。

import Foundation
import Security

enum LCCertProvisioner {

    private static func keyAccount(teamID: String) -> String {
        "host.certificate.key.\(teamID)"
    }

    /// 确保本机有一张可签名的证书，返回签名身份。
    /// progress 报阶段；证书满抛 LCHostSignError.certificateLimitReached。
    static func ensureIdentity(session: LCHostSession,
                               portal: LCDeveloperPortal,
                               team: LCDevTeam,
                               anisette: LCAnisetteHeaders,
                               progress: @escaping LCStageProgress) async throws -> LCDevSigningIdentity {
        await progress("正在检查签名证书…")
        let certs: [LCDevCert]
        do {
            certs = try await portal.listCertificates(teamID: team.id, anisette: anisette)
        } catch {
            // 门户列表拉不到时，本机已有同团队 p12 就先复用，不因
            // 列表故障把能签的流程打断；没有才把错误抛出去。
            if let local = localIdentity(expectedTeamID: team.id) {
                LCV22LogWrite("证书确保：门户证书列表拉取失败，复用本机已有证书",
                              category: .signing, level: .warning)
                syncToJITLessStorage(local)
                return local
            }
            throw error
        }
        LCV22LogWrite("证书确保：团队现有证书 \(certs.count) 张", category: .signing)
        // V61: 本地 p12 序列号不在门户列表 = 已被吊销的死
        // 证书（同 Team、诊断有效也过不了 LV 校验，客人签
        // 完必挂 latestCertificateInvalidErr）。先明说并清
        // 死配对，再走复用/新申请；绝不自动吊销任何证书。
        _ = verifyLocalCertificateAgainstPortal(certs: certs, teamID: team.id)

        // V62 根治第二张证书：先匹配宿主签名证书
        // （embedded.mobileprovision DeveloperCertificates
        // 序列号），只复用它对应的私钥/p12。宿主证书在
        // 门户里但本机无其私钥时明说停下，绝不生成第二张
        // （第二张与宿主签名不同源，客人/插件必失效）。
        let hostSerials = hostCertificateSerials()
        if !hostSerials.isEmpty {
            LCV22LogWrite("证书确保：宿主签名证书序列号 \(hostSerials.count) 张，先匹配复用",
                          category: .signing)
            if let identity = reuseHostCertificate(
                certs: certs, teamID: team.id, hostSerials: hostSerials) {
                return identity
            }
            if certs.contains(where: {
                normalizedSerial($0.serial).map(hostSerials.contains) ?? false
            }) {
                throw LCHostSignError.server(
                    "宿主签名证书在云端，但本机没有它的私钥。不会生成第二张证书（与宿主不同源，客人会打不开）；请在「证书」页导入宿主证书对应的 p12 备份，或用已有证书重新覆盖安装宿主后再登录。")
            }
        }

        // 1) 本机 p12 复用：团队一致 + 序列号还在门户列表 + 未过期。
        let local = localIdentity(expectedTeamID: team.id)
        LCV22LogWrite("证书确保：本机 p12 \(local == nil ? "无/团队不符" : "有")",
                      category: .signing)
        if let local,
           let serial = certSerial(p12Data: local.p12Data, password: local.password) {
            let listed = certs.first {
                normalizedSerial($0.serial) == normalizedSerial(serial)
            }
            LCV22LogWrite("证书确保：本机证书序列号在门户列表 \(listed == nil ? "不在（已被吊销/换过）" : "在")",
                          category: .signing)
            if let listed, (listed.expiry ?? .distantFuture) > Date() {
                LCV22LogWrite("证书确保：复用本机已有证书，不新申请", category: .signing)
                syncToJITLessStorage(local)
                return local
            }
        }

        // 2) 本机持久私钥：门户里有公钥匹配的现成证书直接拿来用
        //    （不新申请、不占名额）；匹配的已过期则走新申请。
        // 私钥来源顺序：持久私钥（钥匙串/镜像）→ 本机 p12 里
        // 抽出的私钥（回存为持久私钥）→ 都没有才生成新私钥。
        // V50 前登出清私钥、覆盖前旧私钥无镜像，是每次重申请
        // 的根因；这里把 p12 里的私钥也救回来参与匹配。
        // V59: 先拿本机全部私钥（各团队 key.* + 各 p12 抽取）
        // 逐把匹配门户证书，任一命中直接复用；全不命中才
        // 走原 loadOrGenerate（可能生成新私钥新申请）。
        for candidate in collectPrivateKeys(teamID: team.id) {
            if let matched = matchingCertificate(privateKey: candidate, in: certs),
               (matched.expiry ?? .distantFuture) > Date(),
               let content = matched.certContent {
                let identity = try store(certDER: content, privateKey: candidate, teamID: team.id)
                LCV22LogWrite("证书确保：本机私钥（全来源）匹配门户证书，复用不新申请", category: .signing)
                return identity
            }
        }
        let privateKey = try loadOrGeneratePrivateKey(teamID: team.id, localP12: local)
        let matchedCert = matchingCertificate(privateKey: privateKey, in: certs)
        LCV22LogWrite("证书确保：本机私钥与门户证书公钥匹配 \(matchedCert == nil ? "无" : "有")",
                      category: .signing)
        if let matched = matchedCert,
           (matched.expiry ?? .distantFuture) > Date(),
           let content = matched.certContent {
            let identity = try store(certDER: content, privateKey: privateKey, teamID: team.id)
            LCV22LogWrite("证书确保：复用门户里与本机私钥匹配的证书", category: .signing)
            return identity
        }

        // 3) 新申请只许团队一张证书都没有时（首张）。
        //    已有证书却无私钥可复用时绝不生成第二张，
        //    明说停下等用户导入 p12/手动处理。
        guard certs.filter({ ($0.expiry ?? .distantFuture) > Date() }).isEmpty else {
            throw LCHostSignError.server(
                "云端已有 \(certs.count) 张证书，但本机没有可复用的私钥。不会生成第二张证书；请导入已有证书的 p12 备份，或在「证书」页手动处理后再试。")
        }
        await progress("正在生成签名证书…")
        let csr = try makeCSR(privateKey: privateKey)
        let requestID = try await portal.submitDevelopmentCSR(
            teamID: team.id, csrPEM: csr, machineName: "FengHeGuai", anisette: anisette)
        let refreshed = try await portal.listCertificates(teamID: team.id, anisette: anisette)
        guard let issued = refreshed.first(where: { $0.id == requestID }),
              let content = issued.certContent, !content.isEmpty else {
            throw LCHostSignError.server(
                "证书已提交申请但回查不到新证书，稍后在「证书」页刷新确认，或重新登录一次")
        }
        let identity = try store(certDER: content, privateKey: privateKey, teamID: team.id)
        LCV22LogWrite("证书确保：新证书已生成并存入签名存储（团队现有 \(refreshed.count) 张）",
                      category: .signing)
        return identity
    }

    /// 宿主签名证书序列号：embedded.mobileprovision 的
    /// DeveloperCertificates（DER 列表）逐张取序列号。
    static func hostCertificateSerials() -> Set<String> {
        guard let plist = LCHostSignManager.hostProvisionPlist(),
              let ders = plist["DeveloperCertificates"] as? [Data]
        else { return [] }
        var serials = Set<String>()
        for der in ders {
            guard let cert = SecCertificateCreateWithData(nil, der as CFData),
                  let serial = SecCertificateCopySerialNumberData(cert, nil)
            else { continue }
            let hex = (serial as Data).map { String(format: "%02X", $0) }.joined()
            if let normalized = normalizedSerial(hex) {
                serials.insert(normalized)
            }
        }
        return serials
    }

    /// 只复用宿主签名证书：本机 p12 序列号命中宿主，或
    /// 本机私钥公钥匹配门户里宿主那张。命中回写全部存储。
    private static func reuseHostCertificate(
        certs: [LCDevCert], teamID: String,
        hostSerials: Set<String>) -> LCDevSigningIdentity? {
        let active = certs.filter { ($0.expiry ?? .distantFuture) > Date() }
        for source in p12Sources() {
            for password in source.passwords {
                guard let serial = normalizedSerial(
                        certSerial(p12Data: source.data, password: password)),
                      hostSerials.contains(serial),
                      active.contains(where: {
                          normalizedSerial($0.serial) == serial
                      }) else { continue }
                let identity = LCDevSigningIdentity(
                    p12Data: source.data, password: password, teamID: teamID)
                syncToJITLessStorage(identity)
                LCV22LogWrite("证书确保：复用宿主签名证书（本机 p12），不生成第二张",
                              category: .signing)
                return identity
            }
        }
        let hostCerts = active.filter {
            normalizedSerial($0.serial).map(hostSerials.contains) ?? false
        }
        for key in collectPrivateKeys(teamID: teamID) {
            guard let matched = matchingCertificate(privateKey: key, in: hostCerts),
                  let content = matched.certContent,
                  let identity = try? store(certDER: content, privateKey: key,
                                            teamID: teamID)
            else { continue }
            LCV22LogWrite("证书确保：本机私钥匹配宿主签名证书，复用不生成第二张",
                          category: .signing)
            return identity
        }
        return nil
    }

    /// V59: 只复用已有证书，返回 (身份, 失败原因)。
    /// 本机全部 p12 来源按序列号命中、或全部私钥（各团队
    /// key.* 账户 + 各 p12 抽取，密码多口径试）与门户证书
    /// 公钥匹配时重打包。无匹配明说原因，绝不吊销/新申请。
    /// 私钥存哪：host.certificate.key.<TeamID> 与
    /// host.certificate.p12 经 LCKeychain 三路镜像存
    /// （V61 回退 V58 存法；V59/V60 残留只救援读）。
    /// 匹配不上常见因：私钥从未落盘/旧镜像
    /// 已随换 Team 丢失、p12 密码口径失步、团队账户对不上
    /// （V59 已扩到全账户全来源，仍无即真无私钥）。
    static func reuseOnlyIdentity(portal: LCDeveloperPortal,
                                  team: LCDevTeam,
                                  anisette: LCAnisetteHeaders) async throws
        -> (identity: LCDevSigningIdentity?, reason: String) {
        let certs = try await portal.listCertificates(teamID: team.id, anisette: anisette)
        let active = certs.filter { ($0.expiry ?? .distantFuture) > Date() }
        let machineNames = active.compactMap { $0.machineName }.joined(separator: "/")
        LCV22LogWrite("证书复用：门户活跃证书 \(active.count) 张（\(machineNames)）",
                      category: .signing)
        // V61: 先查本地现行配对是否已被吊销（序列号不在
        // 门户列表），死配对清掉明说，再找可复用的活证书。
        let deadCheck = verifyLocalCertificateAgainstPortal(
            certs: certs, teamID: team.id)
        let deadNote = deadCheck?.state == "revoked"
            ? "本地证书已被吊销，死配对已清除。 " : ""
        // 1) 任一本机 p12 序列号在门户列表
        for source in p12Sources() {
            for password in source.passwords {
                guard let serial = certSerial(p12Data: source.data, password: password),
                      let listed = active.first(where: {
                          normalizedSerial($0.serial) == normalizedSerial(serial)
                      }) else { continue }
                let identity = LCDevSigningIdentity(
                    p12Data: source.data, password: password, teamID: team.id)
                syncToJITLessStorage(identity)
                if let key = extractPrivateKey(p12Data: source.data, password: password),
                   let external = SecKeyCopyExternalRepresentation(key, nil) as Data? {
                    LCKeychain.write(external, account: keyAccount(teamID: team.id))
                }
                LCV22LogWrite("证书复用：本机 p12（\(source.name)）序列号在门户列表，直接复用",
                              category: .signing)
                _ = listed
                return (identity, "")
            }
        }
        // 2) 全部私钥逐把公钥匹配
        let keys = collectPrivateKeys(teamID: team.id)
        LCV22LogWrite("证书复用：本机可用私钥 \(keys.count) 把，p12 来源 \(p12Sources().count) 份",
                      category: .signing)
        for key in keys {
            guard let matched = matchingCertificate(privateKey: key, in: active),
                  let content = matched.certContent else { continue }
            let identity = try store(certDER: content, privateKey: key, teamID: team.id)
            LCV22LogWrite("证书复用：私钥公钥匹配门户证书，已重打包复用", category: .signing)
            return (identity, "")
        }
        let reason: String
        if keys.isEmpty && p12Sources().isEmpty {
            reason = deadNote + "本机没有存下任何证书私钥/p12（旧存法镜像可能已随换签名丢失），没法复用云端 \(active.count) 张证书。不会吊销之前的证书；请导入该证书的 p12 备份到「证书」页，或在证书页手动处理。"
        } else {
            reason = deadNote + "本机有私钥/p12，但与云端 \(active.count) 张证书（\(machineNames)）公钥都对不上，没法复用。不会吊销之前的证书（SideStore 的更不会动）；请导入云端证书对应的 p12 备份，或在证书页手动处理。"
        }
        LCV22LogWrite("证书复用失败：\(reason)", category: .signing, level: .warning)
        return (nil, reason)
    }

    /// 本机全部 p12 来源 + 密码多口径（存的密码/空/JITLess
    /// 随机密码/App Group/UD），密码失步不再误判无私钥。
    private static func p12Sources() -> [(name: String, data: Data, passwords: [String])] {
        var passwords: [String] = []
        func addPass(_ value: String?) {
            if let value, !passwords.contains(value) { passwords.append(value) }
        }
        addPass(LCKeychain.read(account: "host.certificate.password")
            .flatMap { String(data: $0, encoding: .utf8) })
        addPass(LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword"))
        addPass(UserDefaults.standard.string(forKey: "LCCertificatePassword"))
        addPass(LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword"))
        addPass("")
        var sources: [(String, Data, [String])] = []
        var seen = Set<Data>()
        func addSource(_ name: String, _ data: Data?) {
            guard let data, data.count >= 500, data.first == 0x30,
                  !seen.contains(data) else { return }
            seen.insert(data)
            sources.append((name, data, passwords))
        }
        addSource("宿主证书", LCKeychain.read(account: "host.certificate.p12"))
        addSource("App Group", LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData"))
        addSource("主存储", UserDefaults.standard.data(forKey: "LCCertificateData"))
        if let prevData = LCUtils.appGroupUserDefault.data(forKey: "LCCertificateDataPrev"),
           prevData.count >= 500, prevData.first == 0x30,
           !seen.contains(prevData) {
            seen.insert(prevData)
            let prevPassword = LCUtils.appGroupUserDefault.string(
                forKey: "LCCertificatePasswordPrev") ?? ""
            sources.append(("备份槽", prevData, [prevPassword] + passwords))
        }
        return sources
    }

    private static func extractPrivateKey(p12Data: Data, password: String) -> SecKey? {
        guard let identity = try? PKCS12Parser.identity(with: p12Data, password: password)
        else { return nil }
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess else { return nil }
        return key
    }

    /// 全部已有私钥：各团队 key.* 账户（不只当前团队）+
    /// 各 p12 抽取（抽到即回存当前团队账户）。不生成新钥。
    private static func collectPrivateKeys(teamID: String) -> [SecKey] {
        var keys: [SecKey] = []
        var seenPublic = Set<Data>()
        func addKey(_ key: SecKey) {
            guard let pub = SecKeyCopyPublicKey(key),
                  let raw = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
                  !seenPublic.contains(raw) else { return }
            seenPublic.insert(raw)
            keys.append(key)
        }
        var accounts = LCKeychain.accounts(prefix: "host.certificate.key.")
        let mine = keyAccount(teamID: teamID)
        if !accounts.contains(mine) { accounts.insert(mine, at: 0) }
        for account in accounts {
            guard let data = LCKeychain.read(account: account) else { continue }
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            ]
            var error: Unmanaged<CFError>?
            if let key = SecKeyCreateWithData(data as CFData, attributes as CFDictionary, &error) {
                addKey(key)
            } else {
                LCV22LogWrite("证书复用：账户 \(account) 私钥读不出来（格式不对）",
                              category: .signing, level: .warning)
            }
        }
        for source in p12Sources() {
            for password in source.passwords {
                if let key = extractPrivateKey(p12Data: source.data, password: password) {
                    addKey(key)
                    if let external = SecKeyCopyExternalRepresentation(key, nil) as Data?,
                       LCKeychain.read(account: mine) == nil {
                        LCKeychain.write(external, account: mine)
                    }
                    break
                }
            }
        }
        return keys
    }

    /// V45: 登录证书自动同步到免 JIT 存储（LCCertificateData
    /// 一套），免 JIT 模式直接识别同一张，不用再手动导入。
    static func syncToJITLessStorage(_ identity: LCDevSigningIdentity) {
        writeAllCertificateStores(p12Data: identity.p12Data,
                                  password: identity.password)
    }

    /// V60: 证书 p12+密码成对写全部存储（App Group 免
    /// JIT 一套、主存储、LCKeychain 三路镜像）。
    /// V59 前各入口只写其中一两套，覆盖/换 Team 后失步：
    /// 诊断页证书有效、客人/插件却拿另一套签名而失效。
    static func writeAllCertificateStores(p12Data: Data, password: String) {
        // 旧对与新对不同先留备份槽，任一存活可恢复。
        // V61: 已知死证书不进备份槽，免得盖掉活的备份。
        if let old = LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData"),
           old != p12Data,
           !isKnownDead(p12Data: old,
                        password: LCUtils.appGroupUserDefault
                            .string(forKey: "LCCertificatePassword") ?? "") {
            LCUtils.appGroupUserDefault.set(old, forKey: "LCCertificateDataPrev")
            LCUtils.appGroupUserDefault.set(
                LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword") ?? "",
                forKey: "LCCertificatePasswordPrev")
        }
        LCKeychain.write(p12Data, account: "host.certificate.p12")
        LCKeychain.write(Data(password.utf8), account: "host.certificate.password")
        LCUtils.appGroupUserDefault.set(p12Data, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(password, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        UserDefaults.standard.set(p12Data, forKey: "LCCertificateData")
        UserDefaults.standard.set(password, forKey: "LCCertificatePassword")
        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")
    }

    /// V60 证书自愈结果：ok=已配对且与宿主 Team 一致；
    /// mismatch=有有效证书但 Team 与宿主不一致（明说引导
    /// 重新同步，绝不静默拿它签客人/插件）；revoked=本地
    /// 证书已被吊销（V61，序列号不在门户列表/校验报吊销，
    /// 签客人必然失效）；missing=无任一可用配对。
    /// changed=本次回写改了现行存储。
    struct CertHealResult {
        var state: String  // ok / mismatch / revoked / missing
        var message: String
        var changed: Bool
    }

    /// 全来源收集 p12×密码逐对校验（能解出 Team 才算
    /// 配对），优先宿主 Team 的一对恢复并回写全部存储；
    /// 只有异 Team 有效对时保持各存储一致但明说不符，
    /// 引导重新登录同步/导入与宿主同 Team 的 p12。
    /// 绝不吊销任何证书。
    @discardableResult
    static func healCertificateStorage() -> CertHealResult {
        let hostTeam = LCSharedUtils.teamIdentifier()
        var passwords: [String] = []
        func addPass(_ v: String?) {
            if let v, !passwords.contains(v) { passwords.append(v) }
        }
        addPass(LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword"))
        addPass(UserDefaults.standard.string(forKey: "LCCertificatePassword"))
        addPass(LCKeychain.read(account: "host.certificate.password")
            .flatMap { String(data: $0, encoding: .utf8) })
        addPass(LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePasswordPrev"))
        addPass("")
        var datas: [(String, Data)] = []
        var seen = Set<Data>()
        func addData(_ name: String, _ d: Data?) {
            guard let d, d.count >= 500, d.first == 0x30,
                  !seen.contains(d) else { return }
            seen.insert(d); datas.append((name, d))
        }
        addData("App Group", LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData"))
        addData("主存储", UserDefaults.standard.data(forKey: "LCCertificateData"))
        addData("宿主证书", LCKeychain.read(account: "host.certificate.p12"))
        addData("备份槽", LCUtils.appGroupUserDefault.data(forKey: "LCCertificateDataPrev"))
        addPass(LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePasswordPrev"))
        addData("备份槽2", LCUtils.appGroupUserDefault.data(forKey: "LCCertificateDataPrev"))
        var valid: [(source: String, data: Data, password: String, team: String)] = []
        var deadPairs: [(source: String, data: Data, password: String, team: String)] = []
        for (name, data) in datas {
            for password in passwords {
                if let team = LCUtils.getCertTeamId(withKeyData: data, password: password) {
                    // V61: 已知被吊销的死证书不算可用配对，
                    // 绝不再报「证书正常」误导（同 Team 也一样）。
                    if isKnownDead(p12Data: data, password: password) {
                        deadPairs.append((name, data, password, team))
                    } else {
                        valid.append((name, data, password, team))
                    }
                    break
                }
            }
        }
        let currentData = LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData")
        let currentPass = LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword")
        func finish(_ r: CertHealResult) -> CertHealResult {
            UserDefaults.standard.set(r.message, forKey: "LCCertHealMessage")
            LCV22LogWrite("证书自愈：\(r.message)", category: .signing,
                          level: r.state == "ok" ? .info : .warning)
            return r
        }
        if let hostTeam,
           let match = valid.first(where: { $0.team == hostTeam }) {
            let changed = currentData != match.data || currentPass != match.password
                || UserDefaults.standard.data(forKey: "LCCertificateData") != match.data
                || LCKeychain.read(account: "host.certificate.p12") != match.data
            if changed {
                writeAllCertificateStores(p12Data: match.data, password: match.password)
            }
            return finish(CertHealResult(
                state: "ok",
                message: changed
                    ? "证书已自愈：从\(match.source)恢复与宿主同 Team 的证书并回写全部存储，客人/插件将自动重签。"
                    : "证书正常：与宿主同 Team，各存储一致。",
                changed: changed))
        }
        if let any = valid.first {
            let changed = currentData != any.data || currentPass != any.password
            if changed {
                writeAllCertificateStores(p12Data: any.data, password: any.password)
            }
            return finish(CertHealResult(
                state: "mismatch",
                message: "证书 Team（\(any.team)）与宿主签名 Team（\(hostTeam ?? "未知")）不一致：拿它签客人/插件必然失效。不会吊销任何证书；请重新登录同步证书，或在「证书」页导入与宿主同 Team 的 p12，或用该证书重新覆盖安装宿主。",
                changed: changed))
        }
        if !deadPairs.isEmpty {
            // 现行配对就是死证书：各存储一致清掉（备份槽
            // 保留不动），不再拿它签客人/插件。
            let cleared = currentData.map { cur in
                deadPairs.contains { $0.data == cur }
            } ?? false
            if cleared { clearActiveCertificatePairing() }
            return finish(CertHealResult(
                state: "revoked",
                message: Self.revokedMessage,
                changed: cleared))
        }
        return finish(CertHealResult(
            state: "missing",
            message: "本机没有可用的证书配对（p12 与密码对不上或已丢失）：请重新登录同步证书，或在「证书」页导入 p12。不会吊销任何证书。",
            changed: false))
    }


    // MARK: V61 死证书（已被吊销）校验

    static let revokedMessage =
        "本地证书已被吊销，签客人必然失效（latestCertificateInvalidErr）。"
        + "死配对已从各存储清除（备份槽保留），不会自动吊销任何证书；"
        + "请重新登录同步证书，或在「证书」页导入 p12，"
        + "或在证书页处理门户里剩下的那张（团队证书已满时先在证书页"
        + "手动吊销一张，再重新登录自动生成）。"

    private static let deadSerialsKey = "LCCertDeadSerials"

    private static func deadSerials() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: deadSerialsKey) ?? [])
    }

    private static func markDeadSerial(_ normalized: String) {
        var set = deadSerials()
        if set.insert(normalized).inserted {
            UserDefaults.standard.set(Array(set), forKey: deadSerialsKey)
        }
    }

    private static func unmarkDeadSerial(_ normalized: String) {
        var set = deadSerials()
        if set.remove(normalized) != nil {
            UserDefaults.standard.set(Array(set), forKey: deadSerialsKey)
        }
    }

    private static func isKnownDead(p12Data: Data, password: String) -> Bool {
        guard let serial = normalizedSerial(
            certSerial(p12Data: p12Data, password: password))
        else { return false }
        return deadSerials().contains(serial)
    }

    /// 清现行证书配对：App Group / 主存储 / LCKeychain
    /// （含 V59/V60 残留，免救援读复活死证书）一致清；
    /// 备份槽（Prev / previous）保留不动。
    static func clearActiveCertificatePairing() {
        LCUtils.appGroupUserDefault.removeObject(forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.removeObject(forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.removeObject(forKey: "LCCertificateUpdateDate")
        UserDefaults.standard.removeObject(forKey: "LCCertificateData")
        UserDefaults.standard.removeObject(forKey: "LCCertificatePassword")
        LCKeychain.delete(account: "host.certificate.p12")
        LCKeychain.delete(account: "host.certificate.password")
    }

    /// V61: 把本地现行 p12 序列号与门户证书列表比对。
    /// 同团队但序列号不在列表 = 已被吊销：标记死序列号、
    /// 清死配对、明说引导，绝不自动吊销任何证书；清完
    /// 再自愈一次（备份槽有活证书就恢复）。序列号在列表
    /// 则解除死标记。门户列表无序列号可比时不下结论。
    /// 返回 nil = 没查出死证书（或没法比对）。
    @discardableResult
    static func verifyLocalCertificateAgainstPortal(
        certs: [LCDevCert], teamID: String) -> CertHealResult? {
        let portalSerials = Set(certs.compactMap {
            normalizedSerial($0.serial)
        })
        guard !portalSerials.isEmpty else {
            LCV22LogWrite("证书死活校验：门户列表无序列号可比对，未下结论",
                          category: .signing, level: .warning)
            return nil
        }
        var passwords: [String] = []
        func addPass(_ v: String?) {
            if let v, !passwords.contains(v) { passwords.append(v) }
        }
        addPass(LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword"))
        addPass(UserDefaults.standard.string(forKey: "LCCertificatePassword"))
        addPass(LCKeychain.read(account: "host.certificate.password")
            .flatMap { String(data: $0, encoding: .utf8) })
        addPass("")
        var datas: [Data] = []
        for d in [LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData"),
                  UserDefaults.standard.data(forKey: "LCCertificateData"),
                  LCKeychain.read(account: "host.certificate.p12")] {
            if let d, d.count >= 500, d.first == 0x30, !datas.contains(d) {
                datas.append(d)
            }
        }
        var foundDead = false
        for data in datas {
            for password in passwords {
                guard let team = LCUtils.getCertTeamId(
                        withKeyData: data, password: password),
                      let serial = normalizedSerial(
                        certSerial(p12Data: data, password: password))
                else { continue }
                if team != teamID { break }
                if portalSerials.contains(serial) {
                    unmarkDeadSerial(serial)
                } else {
                    markDeadSerial(serial)
                    foundDead = true
                    LCV22LogWrite(
                        "证书死活校验：本地证书序列号不在门户列表（团队现有 \(certs.count) 张），判定已被吊销，清死配对",
                        category: .signing, level: .warning)
                }
                break
            }
        }
        guard foundDead else { return nil }
        clearActiveCertificatePairing()
        let heal = healCertificateStorage()
        if heal.state == "ok" { return heal }
        let result = CertHealResult(state: "revoked",
                                    message: revokedMessage,
                                    changed: true)
        UserDefaults.standard.set(result.message, forKey: "LCCertHealMessage")
        LCV22LogWrite("证书死活校验：\(result.message)",
                      category: .signing, level: .warning)
        return result
    }

    /// V61: 已登录时联网核对本地证书死活（启动/诊断页）。
    /// 未登录返回 nil（本地自愈结论为准）；联网失败不下
    /// 死结论，只在「证书正常」结论后注明未能核对吊销
    /// 状态，不误导。绝不自动吊销任何证书。
    @discardableResult
    static func verifyCertificateLivenessIfLoggedIn() async -> CertHealResult? {
        guard let data = LCKeychain.read(account: "host.session"),
              let session = try? JSONDecoder().decode(
                LCHostSession.self, from: data)
        else { return nil }
        do {
            let anisette = try await LCAnisetteV3.shared.fetchHeaders(
                sessionNodeURL: session.anisetteNodeURL)
            let portal = LCDeveloperPortal(session: session)
            let teamID: String
            if let saved = session.teamID {
                teamID = saved
            } else {
                let teams = try await portal.listTeams(anisette: anisette)
                guard let team = teams.first(where: {
                    $0.id == LCSharedUtils.teamIdentifier()
                }) ?? teams.first else { return nil }
                teamID = team.id
            }
            let certs = try await portal.listCertificates(
                teamID: teamID, anisette: anisette)
            if let dead = verifyLocalCertificateAgainstPortal(
                certs: certs, teamID: teamID) {
                return dead
            }
            // 活证书确认在门户列表：刷新自愈结论。
            return healCertificateStorage()
        } catch {
            LCV22LogWrite(
                "证书死活校验：联网核对失败（\(error.localizedDescription)），未下死结论",
                category: .signing, level: .warning)
            if let message = UserDefaults.standard
                .string(forKey: "LCCertHealMessage"),
               message.hasPrefix("证书正常"),
               !message.contains("未能联网核对") {
                UserDefaults.standard.set(
                    message + "（未能联网核对是否已被吊销）",
                    forKey: "LCCertHealMessage")
            }
            return nil
        }
    }

    /// V61: 诊断页 validateCertificate 报吊销（status 1，
    /// checkValidity 的 errSecCertificateRevoked）时调用：
    /// 标记现行证书序列号为死、清死配对、结论明说。
    @discardableResult
    static func markCurrentCertificateRevoked() -> CertHealResult {
        let data = LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData")
            ?? UserDefaults.standard.data(forKey: "LCCertificateData")
            ?? LCKeychain.read(account: "host.certificate.p12")
        let password = LCUtils.appGroupUserDefault
            .string(forKey: "LCCertificatePassword")
            ?? UserDefaults.standard.string(forKey: "LCCertificatePassword")
            ?? LCKeychain.read(account: "host.certificate.password")
                .flatMap { String(data: $0, encoding: .utf8) }
            ?? ""
        if let data,
           let serial = normalizedSerial(
            certSerial(p12Data: data, password: password)) {
            markDeadSerial(serial)
        }
        clearActiveCertificatePairing()
        let heal = healCertificateStorage()
        if heal.state == "ok" { return heal }
        let result = CertHealResult(state: "revoked",
                                    message: revokedMessage,
                                    changed: true)
        UserDefaults.standard.set(result.message, forKey: "LCCertHealMessage")
        LCV22LogWrite("证书校验报吊销：\(result.message)",
                      category: .signing, level: .warning)
        return result
    }

    /// 登出清生成的私钥（按前缀枚举钥匙串条目）。
    static func purgeGeneratedKeys() {
        LCKeychain.deleteAll(accountPrefix: "host.certificate.key.")
    }

    // MARK: 本机已有 p12

    private static func localIdentity(expectedTeamID: String) -> LCDevSigningIdentity? {
        let data = LCKeychain.read(account: "host.certificate.p12")
            ?? LCUtils.appGroupUserDefault.data(forKey: "LCCertificateData")
        guard let data, !data.isEmpty else { return nil }
        let password = LCKeychain.read(account: "host.certificate.password")
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? LCUtils.appGroupUserDefault.string(forKey: "LCCertificatePassword")
            ?? ""
        guard LCUtils.getCertTeamId(withKeyData: data, password: password) == expectedTeamID
        else { return nil }
        // V61: 已知死证书不复用（门户列表拉不到时也一样）。
        guard !isKnownDead(p12Data: data, password: password) else { return nil }
        return LCDevSigningIdentity(p12Data: data, password: password, teamID: expectedTeamID)
    }

    static func certSerial(p12Data: Data, password: String) -> String? {
        guard let identity = try? PKCS12Parser.identity(with: p12Data, password: password)
        else { return nil }
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
              let certificate,
              let serial = SecCertificateCopySerialNumberData(certificate, nil)
        else { return nil }
        return (serial as Data).map { String(format: "%02X", $0) }.joined()
    }

    static func normalizedSerial(_ serial: String?) -> String? {
        guard let serial else { return nil }
        let hex = serial.uppercased().filter { $0.isHexDigit }
        let trimmed = String(hex.drop(while: { $0 == "0" }))
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: 私钥

    private static func loadOrGeneratePrivateKey(teamID: String,
                                                 localP12: LCDevSigningIdentity?) throws -> SecKey {
        if let data = LCKeychain.read(account: keyAccount(teamID: teamID)) {
            LCV22LogWrite("证书确保：持久私钥在（钥匙串/镜像）", category: .signing)
            let attributes: [String: Any] = [
                kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            ]
            var error: Unmanaged<CFError>?
            if let key = SecKeyCreateWithData(data as CFData, attributes as CFDictionary, &error) {
                return key
            }
            LCV22LogWrite("证书确保：钥匙串里存的私钥读不出来，试从本机 p12 抽",
                          category: .signing, level: .warning)
        }
        // 本机 p12 里抽私钥：覆盖/登出丢了持久私钥时救回来，
        // 回存镜像后以后都走持久私钥复用。
        if let localP12,
           let identity = try? PKCS12Parser.identity(with: localP12.p12Data,
                                                     password: localP12.password) {
            var key: SecKey?
            if SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key,
               let external = SecKeyCopyExternalRepresentation(key, nil) as Data? {
                LCKeychain.write(external, account: keyAccount(teamID: teamID))
                LCV22LogWrite("证书确保：私钥从本机 p12 抽出并回存镜像", category: .signing)
                return key
            }
        }
        LCV22LogWrite("证书确保：本机无可用私钥，生成新私钥（将新申请证书）",
                      category: .signing, level: .warning)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw LCHostSignError.server(
                "生成证书私钥失败：\(error?.takeRetainedValue().localizedDescription ?? "未知错误")")
        }
        guard let external = SecKeyCopyExternalRepresentation(key, &error) else {
            throw LCHostSignError.server("导出证书私钥失败，没法保存复用")
        }
        LCKeychain.write(external as Data, account: keyAccount(teamID: teamID))
        // 必写必读：回读校验镜像/钥匙串真存上了，存不上如实
        // 报错，不让下次登录又生成新私钥白占证书名额。
        guard LCKeychain.read(account: keyAccount(teamID: teamID)) == (external as Data) else {
            throw LCHostSignError.server("证书私钥保存失败（回读校验不过），已中止申请，避免白占证书名额")
        }
        return key
    }

    private static func matchingCertificate(privateKey: SecKey,
                                            in certs: [LCDevCert]) -> LCDevCert? {
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let mine = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else { return nil }
        for cert in certs {
            guard let content = cert.certContent,
                  let certificate = SecCertificateCreateWithData(nil, content as CFData),
                  let key = SecCertificateCopyKey(certificate),
                  let theirs = SecKeyCopyExternalRepresentation(key, nil) as Data?
            else { continue }
            if theirs == mine { return cert }
        }
        return nil
    }

    // MARK: 落盘

    /// certDER + 私钥打包 p12（无密码，咱们自己的 PKCS12Parser
    /// 读得动），写钥匙串 + App Group 签名存储（与证书页导入
    /// 同一口径）。写完回读验团队，对不上如实报错。
    private static func store(certDER: Data, privateKey: SecKey,
                              teamID: String) throws -> LCDevSigningIdentity {
        guard let keyData = SecKeyCopyExternalRepresentation(privateKey, nil) as Data? else {
            throw LCHostSignError.server("导出证书私钥失败，证书没存下来")
        }
        let p12 = makeP12(certDER: certDER, privateKeyPKCS1: keyData)
        guard LCUtils.getCertTeamId(withKeyData: p12, password: "") == teamID else {
            throw LCHostSignError.server("新证书打包后校验不过（团队对不上），没写入签名存储")
        }
        writeAllCertificateStores(p12Data: p12, password: "")
        let mirrored = LCKeychain.read(account: "host.certificate.p12") == p12
        LCV22LogWrite("证书确保：p12 已存签名存储，镜像回读 \(mirrored ? "一致" : "不一致")",
                      category: .signing, level: mirrored ? .info : .warning)
        return LCDevSigningIdentity(p12Data: p12, password: "", teamID: teamID)
    }

    // MARK: CSR（PKCS#10，DN 照上游 build_csr）

    private static func makeCSR(privateKey: SecKey) throws -> String {
        guard let publicKey = SecKeyCopyPublicKey(privateKey),
              let publicData = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
        else { throw LCHostSignError.server("拿不到证书公钥，CSR 生成失败") }
        let subject = derSequence(
            derRDN(oid: [0x55, 0x04, 0x06], value: "US", printable: true)       // C
            + derRDN(oid: [0x55, 0x04, 0x08], value: "STATE", printable: false) // ST
            + derRDN(oid: [0x55, 0x04, 0x07], value: "LOCAL", printable: false) // L
            + derRDN(oid: [0x55, 0x04, 0x0A], value: "ORGNIZATION", printable: false) // O
            + derRDN(oid: [0x55, 0x04, 0x03], value: "CN", printable: false))   // CN
        let spki = derSequence(
            derSequence(derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + [0x05, 0x00])
            + derBitString([UInt8](publicData)))
        let cri = derSequence(
            derInteger([0x00]) + subject + spki + [0xA0, 0x00])  // version 0, 空 attributes
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
                privateKey, .rsaSignatureMessagePKCS1v15SHA256,
                Data(cri) as CFData, &error) as Data? else {
            throw LCHostSignError.server(
                "CSR 签名失败：\(error?.takeRetainedValue().localizedDescription ?? "未知错误")")
        }
        let csr = derSequence(
            cri
            + derSequence(derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]) + [0x05, 0x00])
            + derBitString([UInt8](signature)))
        let base64 = Data(csr).base64EncodedString()
        var lines: [String] = []
        var index = base64.startIndex
        while index < base64.endIndex {
            let next = base64.index(index, offsetBy: 64, limitedBy: base64.endIndex) ?? base64.endIndex
            lines.append(String(base64[index..<next]))
            index = next
        }
        return "-----BEGIN CERTIFICATE REQUEST-----\n"
            + lines.joined(separator: "\n")
            + "\n-----END CERTIFICATE REQUEST-----\n"
    }

    // MARK: p12（无 MAC、明文 keyBag+certBag，自家解析器可读）

    private static func makeP12(certDER: Data, privateKeyPKCS1: Data) -> Data {
        let privateKeyInfo = derSequence(
            derInteger([0x00])
            + derSequence(derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]) + [0x05, 0x00])
            + derOctetString([UInt8](privateKeyPKCS1)))
        let keyBag = derSequence(
            derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x01])
            + derExplicit0(privateKeyInfo))
        let certBag = derSequence(
            derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x0C, 0x0A, 0x01, 0x03])
            + derExplicit0(derSequence(
                derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x16, 0x01])
                + derExplicit0(derOctetString([UInt8](certDER))))))
        let safeContents = derSequence(keyBag + certBag)
        let dataOID = derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01])
        let contentInfo = derSequence(dataOID + derExplicit0(derOctetString(safeContents)))
        let authenticatedSafe = derSequence(contentInfo)
        let pfx = derSequence(
            derInteger([0x03])
            + derSequence(dataOID + derExplicit0(derOctetString(authenticatedSafe))))
        return Data(pfx)
    }

    // MARK: DER 小工具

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

    private static func derTLV(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        [tag] + derLength(body.count) + body
    }

    private static func derSequence(_ body: [UInt8]) -> [UInt8] { derTLV(0x30, body) }
    private static func derSet(_ body: [UInt8]) -> [UInt8] { derTLV(0x31, body) }
    private static func derInteger(_ body: [UInt8]) -> [UInt8] { derTLV(0x02, body) }
    private static func derOctetString(_ body: [UInt8]) -> [UInt8] { derTLV(0x04, body) }
    private static func derExplicit0(_ body: [UInt8]) -> [UInt8] { derTLV(0xA0, body) }
    private static func derBitString(_ body: [UInt8]) -> [UInt8] { derTLV(0x03, [0x00] + body) }
    private static func derOID(_ body: [UInt8]) -> [UInt8] { derTLV(0x06, body) }

    private static func derRDN(oid: [UInt8], value: String, printable: Bool) -> [UInt8] {
        let string = derTLV(printable ? 0x13 : 0x0C, [UInt8](value.utf8))
        return derSet(derSequence(derOID(oid) + string))
    }
}
