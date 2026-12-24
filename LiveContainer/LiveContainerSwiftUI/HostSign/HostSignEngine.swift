//
//  HostSignEngine.swift
//  LiveContainerSwiftUI / HostSign
//
//  Orchestration: login -> team -> device -> certificate ->
//  App ID (+capabilities, +App Groups) -> profile -> sign .app
//  -> repackage IPA -> OTA install. Refresh = fresh profile +
//  re-sign the retained IPA + OTA install again.
//
//  Silent refresh: the GrandSlam ticket (dsid + authToken) is in
//  Keychain; every portal session starts by fetching FRESH
//  Anisette data and swapping it into the stored session. The
//  password is never stored, so when Apple finally expires the
//  ticket the only honest outcome is .sessionExpired and a
//  re-login prompt -- same contract the UI already handles.
//
//  Install transport is the existing LCOtaInstaller (semiLocal):
//  without the embedded SideStore there is no loopback installd
//  channel, and OTA is the proven on-device route (V18/V19,
//  incl. cellular). It needs the user to tap the system install
//  popup, so "refresh" is one tap per app, not silent. See
//  README for the sheet-host integration note.
//

import Foundation
import SideSign
import UIKit

final class HostSignEngine {
    static let shared = HostSignEngine()

    private let configuration: HostSignConfiguration
    private let portal: HostPortal
    let anisette: HostAnisette

    private let busyLock = NSLock()
    private var busy = false

    init(configuration: HostSignConfiguration = .shared,
         portal: HostPortal? = nil,
         anisette: HostAnisette = HostAnisette()) {
        self.configuration = configuration
        self.portal = portal ?? SideSignHostPortal(configuration: configuration)
        self.anisette = anisette
    }

    // MARK: Paths

    static var hostSignDirectory: URL {
        LCPath.docPath.appendingPathComponent("HostSign", isDirectory: true)
    }
    static var retainedAppsDirectory: URL {
        hostSignDirectory.appendingPathComponent("Apps", isDirectory: true)
    }
    static var registryURL: URL {
        hostSignDirectory.appendingPathComponent("signed-apps.json")
    }
    /// Where the host UI already copies ID-sign installs
    /// (LCAppListView.runIDSignInstall). Kept identical so the
    /// facade swap is a one-line call-site change.
    static var installInboxDirectory: URL {
        LCPath.docPath
            .appendingPathComponent("SideStore", isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("LCInstallInbox", isDirectory: true)
    }

    // MARK: Busy gate (mirror old facade: one task at a time)

    private func beginTask() throws {
        busyLock.lock()
        defer { busyLock.unlock() }
        guard !busy else { throw HostSignError.busy }
        busy = true
    }

    private func endTask() {
        busyLock.lock()
        busy = false
        busyLock.unlock()
    }

    // MARK: Login / session

    func signIn(email: String,
                password: String,
                handlers: HostVerificationHandlers,
                progress: @escaping (String) -> Void) async throws {
        try beginTask()
        defer { endTask() }
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        progress("宿主：获取 Anisette 数据（\(anisette.currentAddress)）")
        let anisetteData = try await anisette.fetch(progress: progress)
        let authSession = try await portal.authenticate(
            email: trimmedEmail, password: password,
            anisetteData: anisetteData, handlers: handlers, progress: progress)
        // Password goes out of scope here; only the GS ticket is
        // persisted. Resolve + remember the team now so a broken
        // account fails at login, not at first refresh.
        progress("宿主：登录成功，获取团队")
        let team = try await resolveTeam(authSession: authSession)
        try persist(authSession: authSession, email: trimmedEmail, teamIdentifier: team.identifier)
        progress("宿主：团队 \(team.name)（\(team.identifier)）")
    }

    func signOut() {
        HostSignKeychain.signOut()
    }

    var isLoggedIn: Bool { HostSignKeychain.hasSession }
    var accountEmail: String? { HostSignKeychain.email }

    private func persist(authSession: SideSign.AuthSession, email: String, teamIdentifier: String?) throws {
        let data = try JSONEncoder().encode(authSession)
        HostSignKeychain.saveSessionData(data, email: email, teamIdentifier: teamIdentifier)
    }

    private func storedAuthSession() throws -> SideSign.AuthSession {
        guard let data = HostSignKeychain.data(account: HostSignKeychain.Account.session) else {
            throw HostSignError.notLoggedIn
        }
        do {
            return try JSONDecoder().decode(SideSign.AuthSession.self, from: data)
        } catch {
            throw HostSignError.sessionExpired("本地会话数据损坏")
        }
    }

    /// Stored GS ticket + fresh Anisette + resolved team. This is
    /// the silent-refresh entry: no password involved. Auth
    /// failure here means the ticket died -> .sessionExpired.
    func currentSession(progress: @escaping (String) -> Void = { _ in })
        async throws -> (authSession: SideSign.AuthSession, team: SideSign.Team) {
        var authSession = try storedAuthSession()
        progress("宿主：刷新 Anisette 数据")
        authSession.session.anisetteData = try await anisette.fetch(progress: progress)
        authSession.session.xcodeVersion = configuration.xcodeVersion
        do {
            let team = try await resolveTeam(authSession: authSession)
            // Persist the refreshed anisette snapshot + team so
            // the next cold start starts from the same identity.
            if let email = HostSignKeychain.email {
                try? persist(authSession: authSession, email: email, teamIdentifier: team.identifier)
            }
            return (authSession, team)
        } catch let error as HostSignError {
            if HostSignError.isAuthFailure(error.localizedDescription) {
                throw HostSignError.sessionExpired(error.localizedDescription)
            }
            throw error
        }
    }

    private func resolveTeam(authSession: SideSign.AuthSession) async throws -> SideSign.Team {
        let teams = try await portal.fetchTeams(account: authSession.account, session: authSession.session)
        guard !teams.isEmpty else { throw HostSignError.noTeam }
        if let remembered = HostSignKeychain.teamIdentifier,
           let match = teams.first(where: { $0.identifier == remembered }) {
            return match
        }
        // Prefer a free/personal team (the ID-signing case), else
        // the first team. TODO(V20): team picker UI if the
        // account ever has both free and paid teams.
        return teams.first(where: { $0.type == .free }) ?? teams[0]
    }

    // MARK: Device / certificate

    private func deviceUDID() throws -> String {
        if let override = configuration.deviceUDID, !override.isEmpty {
            return override
        }
        if let stored = LCUtils.appGroupUserDefault.string(forKey: "LCDeviceUDID"), !stored.isEmpty {
            return stored
        }
        if let stored = UserDefaults.standard.string(forKey: "LCDeviceUDID"), !stored.isEmpty {
            return stored
        }
        throw HostSignError.deviceUDIDMissing
    }

    @discardableResult
    func ensureDevice(team: SideSign.Team, session: SideSign.Session,
                      progress: @escaping (String) -> Void) async throws -> SideSign.Device {
        let udid = try deviceUDID()
        let devices = try await portal.fetchDevices(team: team, session: session)
        if let existing = devices.first(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) {
            return existing
        }
        progress("宿主：注册本机设备")
        do {
            return try await portal.registerDevice(name: configuration.deviceName, udid: udid, team: team, session: session)
        } catch {
            // Already-registered races / list lag: re-fetch once.
            let retry = try await portal.fetchDevices(team: team, session: session)
            if let existing = retry.first(where: { $0.identifier.caseInsensitiveCompare(udid) == .orderedSame }) {
                return existing
            }
            throw error
        }
    }

    /// Reuse the Keychain p12 when its serial still exists on the
    /// team and is unexpired; otherwise create a certificate.
    /// Never auto-revokes: revoking kills every profile signed
    /// with the old cert, which is a user decision.
    func ensureCertificate(team: SideSign.Team, session: SideSign.Session,
                           progress: @escaping (String) -> Void) async throws -> SideSign.KeyStore {
        let existing = try await portal.fetchCertificates(team: team, session: session)
        if let p12 = HostSignKeychain.certificateP12,
           let keyStore = try? SideSign.KeyStore(p12Data: p12, password: nil),
           existing.contains(where: { $0.serialNumberHex == keyStore.certificate.serialNumberHex }),
           keyStore.certificate.expiryDate > Date() {
            return keyStore
        }
        progress("宿主：创建签名证书")
        do {
            let keyStore = try await portal.addCertificate(machineName: configuration.machineName, team: team, session: session)
            let p12 = try keyStore.exportP12(password: nil)
            HostSignKeychain.saveCertificate(p12: p12, serial: keyStore.certificate.serialNumberHex)
            return keyStore
        } catch {
            if !existing.isEmpty {
                throw HostSignError.certificateConflict(
                    existingSerials: existing.map { $0.serialNumberHex },
                    cause: error.localizedDescription)
            }
            throw error
        }
    }

    /// Explicit, user-confirmed escape from certificateConflict:
    /// revoke every team certificate, then create a fresh one.
    /// Apps signed with the old cert stop launching until
    /// re-signed -- the caller must say so in its prompt.
    func revokeAllCertificatesAndRecreate(progress: @escaping (String) -> Void = { _ in }) async throws {
        try beginTask()
        defer { endTask() }
        let (authSession, team) = try await currentSession(progress: progress)
        let existing = try await portal.fetchCertificates(team: team, session: authSession.session)
        for certificate in existing {
            progress("宿主：吊销证书 \(certificate.serialNumberHex)")
            try await portal.revokeCertificate(certificate, team: team, session: authSession.session)
        }
        HostSignKeychain.delete(account: HostSignKeychain.Account.certificateP12)
        HostSignKeychain.delete(account: HostSignKeychain.Account.certificateSerial)
        _ = try await ensureCertificate(team: team, session: authSession.session, progress: progress)
    }

    // MARK: App ID / groups / capabilities / profile

    struct PreparedApp {
        var appID: SideSign.AppID
        var profile: SideSign.ProvisioningProfile
    }

    /// Ensure App ID exists, capabilities are enabled (merged
    /// PATCH), App Groups are registered + assigned, then
    /// download a fresh team profile. Order matters: profile
    /// last, so it carries the final capability/group set.
    func prepareProfile(bundleIdentifier: String,
                        name: String,
                        entitlements: [String: Any],
                        team: SideSign.Team,
                        session: SideSign.Session,
                        progress: @escaping (String) -> Void) async throws -> PreparedApp {
        let appIDs = try await portal.fetchAppIDs(team: team, session: session)
        let appID: SideSign.AppID
        if let existing = appIDs.first(where: { $0.bundleIdentifier == bundleIdentifier }) {
            appID = existing
        } else {
            progress("宿主：注册 App ID \(bundleIdentifier)")
            appID = try await portal.addAppID(name: Self.sanitizedAppIDName(name),
                                              bundleIdentifier: bundleIdentifier,
                                              team: team, session: session)
        }

        let groups = (entitlements["com.apple.security.application-groups"] as? [String]) ?? []
        var desired = Set<String>()
        for key in entitlements.keys {
            guard let capability = HostCapability.entitlementToCapability[key] else { continue }
            if team.type == .free && !HostCapability.freeTeamCapabilities.contains(capability) {
                progress("宿主：免费团队跳过能力 \(capability)（\(key)）")
                continue
            }
            desired.insert(capability)
        }
        if !groups.isEmpty {
            desired.insert(HostCapability.appGroups)
        }
        // The container itself must keep increased memory even if
        // the source entitlements were stripped in transit.
        if bundleIdentifier == Bundle.main.bundleIdentifier {
            desired.insert(HostCapability.increasedMemoryLimit)
        }
        if !desired.isEmpty {
            progress("宿主：启用能力 \(desired.sorted().joined(separator: ", "))")
            try await portal.ensureCapabilities(desired, appID: appID, team: team, session: session)
        }

        if !groups.isEmpty {
            let existingGroups = try await portal.fetchAppGroups(team: team, session: session)
            var toAssign: [SideSign.AppGroup] = []
            for groupIdentifier in groups {
                if let existing = existingGroups.first(where: { $0.identifier == groupIdentifier }) {
                    toAssign.append(existing)
                } else {
                    progress("宿主：注册 App Group \(groupIdentifier)")
                    let created = try await portal.addAppGroup(
                        name: Self.sanitizedAppIDName(groupIdentifier),
                        groupIdentifier: groupIdentifier, team: team, session: session)
                    toAssign.append(created)
                }
            }
            try await portal.assignAppGroups(toAssign, to: appID, team: team, session: session)
        }

        progress("宿主：下载描述文件 \(bundleIdentifier)")
        let profile = try await portal.downloadProfile(appID: appID, team: team, session: session)
        return PreparedApp(appID: appID, profile: profile)
    }

    static func sanitizedAppIDName(_ raw: String) -> String {
        let cleaned = raw.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == " " }
            .map { Character($0) }
        let name = String(cleaned).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "LiveContainer App" : String(name.prefix(50))
    }

    // MARK: Sign an IPA

    struct SignResult {
        var signedIPAURL: URL
        var record: HostSignedAppRecord
    }

    /// Full sign pipeline for one IPA. Retains the signed IPA +
    /// registry record so refresh has something to re-sign.
    func signIPA(at ipaURL: URL,
                 extensionChoice: HostExtensionChoice,
                 progress: @escaping (String) -> Void = { _ in },
                 fraction: @escaping (Double) -> Void = { _ in }) async throws -> SignResult {
        try beginTask()
        defer { endTask() }
        return try await signIPAUnlocked(at: ipaURL, extensionChoice: extensionChoice,
                                         progress: progress, fraction: fraction)
    }

    private func signIPAUnlocked(at ipaURL: URL,
                                 extensionChoice: HostExtensionChoice,
                                 progress: @escaping (String) -> Void,
                                 fraction: @escaping (Double) -> Void) async throws -> SignResult {
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            throw HostSignError.installFileMissing(ipaURL.lastPathComponent)
        }
        let (authSession, team) = try await currentSession(progress: progress)
        let session = authSession.session
        fraction(0.05)
        _ = try await ensureDevice(team: team, session: session, progress: progress)
        let keyStore = try await ensureCertificate(team: team, session: session, progress: progress)
        fraction(0.15)

        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("HostSign-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDirectory) }

        progress("宿主：解包 IPA")
        let appURL = try FileManager.default.unzipAppBundle(at: ipaURL, toDirectory: workDirectory)
        guard let appBundle = SideSign.AppBundle(fileURL: appURL) else {
            throw HostSignError.invalidApp("无法解析 .app（\(ipaURL.lastPathComponent)）")
        }
        let originalBundleID = appBundle.bundleIdentifier
        let signedBundleID = signedBundleIdentifier(for: originalBundleID, team: team)
        let choice = extensionChoice.resolved

        // Extension inventory before any mutation.
        let extensionURLs = Self.extensionBundleURLs(in: appURL)
        if choice == .removeAll {
            progress("宿主：移除全部扩展")
            for url in extensionURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }

        // Rewrite bundle IDs (main + extensions keep their suffix
        // relationship). App Groups are deliberately NOT
        // rewritten: registering the exact group IDs from the
        // app's entitlements preserves its data container.
        if signedBundleID != originalBundleID {
            progress("宿主：Bundle ID \(originalBundleID) -> \(signedBundleID)")
            try Self.rewriteBundleIdentifier(in: appURL, to: signedBundleID)
            if choice != .removeAll {
                for url in extensionURLs {
                    guard let extBundle = SideSign.AppBundle(fileURL: url) else { continue }
                    let extOriginal = extBundle.bundleIdentifier
                    let extSigned: String
                    if extOriginal.hasPrefix(originalBundleID + ".") {
                        extSigned = signedBundleID + String(extOriginal.dropFirst(originalBundleID.count))
                    } else {
                        extSigned = signedBundleIdentifier(for: extOriginal, team: team)
                    }
                    if extSigned != extOriginal {
                        try Self.rewriteBundleIdentifier(in: url, to: extSigned)
                    }
                }
            }
        }
        fraction(0.25)

        // Profiles: main always; extensions per choice.
        var profiles: [SideSign.ProvisioningProfile] = []
        let mainPrepared = try await prepareProfile(
            bundleIdentifier: signedBundleID, name: appBundle.name,
            entitlements: Self.entitlements(of: appURL),
            team: team, session: session, progress: progress)
        profiles.append(mainPrepared.profile)
        fraction(0.45)

        if choice == .keepAll {
            for url in extensionURLs {
                guard let extBundle = SideSign.AppBundle(fileURL: url) else { continue }
                let prepared = try await prepareProfile(
                    bundleIdentifier: extBundle.bundleIdentifier, name: extBundle.name,
                    entitlements: Self.entitlements(of: url),
                    team: team, session: session, progress: progress)
                profiles.append(prepared.profile)
            }
        }
        // .useMainProfile: profiles stays [main]; AppBundleSigner
        // falls back to the first profile for extensions.
        fraction(0.6)

        progress("宿主：签名 .app")
        try await portal.signApp(at: appURL, team: team, keyStore: keyStore, profiles: profiles)
        fraction(0.85)

        progress("宿主：重新打包 IPA")
        let signedIPAURL = try FileManager.default.zipAppBundle(at: appURL, compressionLevel: .none)

        // Retain for refresh + registry.
        try FileManager.default.createDirectory(at: Self.retainedAppsDirectory, withIntermediateDirectories: true)
        let retainedName = "\(signedBundleID).ipa"
        let retainedURL = Self.retainedAppsDirectory.appendingPathComponent(retainedName)
        try? FileManager.default.removeItem(at: retainedURL)
        try FileManager.default.copyItem(at: signedIPAURL, to: retainedURL)

        let record = HostSignedAppRecord(
            name: appBundle.name,
            bundleIdentifier: signedBundleID,
            originalBundleIdentifier: originalBundleID,
            version: appBundle.version,
            expiration: mainPrepared.profile.expirationDate,
            teamIdentifier: team.identifier,
            retainedIPAFileName: retainedName,
            lastRefreshed: Date())
        upsertRecord(record)
        fraction(0.95)
        progress("宿主：签名完成，有效期至 \(record.expiration)")
        return SignResult(signedIPAURL: retainedURL, record: record)
    }

    func signedBundleIdentifier(for original: String, team: SideSign.Team) -> String {
        // Self: never rewrite (in-place refresh/replace).
        if original == Bundle.main.bundleIdentifier {
            return original
        }
        guard configuration.appendTeamSuffixToBundleIDs else { return original }
        if original.hasSuffix("." + team.identifier) {
            return original
        }
        return original + "." + team.identifier
    }

    static func extensionBundleURLs(in appURL: URL) -> [URL] {
        let plugIns = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: plugIns, includingPropertiesForKeys: nil) else {
            return []
        }
        return contents.filter { $0.pathExtension == "appex" }
    }

    static func entitlements(of bundleURL: URL) -> [String: Any] {
        guard let bundle = SideSign.AppBundle(fileURL: bundleURL) else { return [:] }
        var result: [String: Any] = [:]
        for (key, value) in bundle.entitlements {
            result[key] = value
        }
        return result
    }

    static func rewriteBundleIdentifier(in bundleURL: URL, to newIdentifier: String) throws {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: plistURL)
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw HostSignError.invalidApp("Info.plist 解析失败（\(bundleURL.lastPathComponent)）")
        }
        plist["CFBundleIdentifier"] = newIdentifier
        let rewritten = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        try rewritten.write(to: plistURL, options: .atomic)
    }

    // MARK: Install (sign + OTA)

    /// Mirror of the old guest install: file already copied into
    /// LCInstallInbox by the caller. Returns true = submitted to
    /// the system (OTA popup presented; completion is iOS's, and
    /// for self-overwrite it finishes after this app exits --
    /// same semantics the old >=98% watchdog reported).
    @discardableResult
    func installIPA(fileName: String,
                    extensionChoice: HostExtensionChoice,
                    progress: @escaping (String) -> Void = { _ in },
                    fraction: @escaping (Double) -> Void = { _ in }) async throws -> Bool {
        let ipaURL = Self.installInboxDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: ipaURL.path) else {
            throw HostSignError.installFileMissing(fileName)
        }
        let result = try await signIPA(at: ipaURL, extensionChoice: extensionChoice,
                                       progress: progress, fraction: fraction)
        progress("宿主：提交系统安装（OTA）")
        await MainActor.run {
            LCOtaInstaller.shared.startInstall(
                ipaURL: result.signedIPAURL,
                bundleID: result.record.bundleIdentifier,
                appName: result.record.name,
                version: result.record.version,
                mode: .semiLocal)
        }
        fraction(0.98)
        return true
    }

    // MARK: Registry / signed-apps snapshot

    func loadRecords() -> [HostSignedAppRecord] {
        guard let data = try? Data(contentsOf: Self.registryURL),
              let records = try? JSONDecoder().decode([HostSignedAppRecord].self, from: data) else {
            return []
        }
        return records.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func upsertRecord(_ record: HostSignedAppRecord) {
        var records = loadRecords().filter { $0.bundleIdentifier != record.bundleIdentifier }
        records.append(record)
        try? FileManager.default.createDirectory(at: Self.hostSignDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: Self.registryURL, options: .atomic)
        }
    }

    /// Same JSON shape the guest facade returned, so
    /// LCIntegratedSigningModel.fetchSignedApps() parses it
    /// unchanged: apps / remainingAppIDs / appIDs /
    /// menuAnisetteURL. App ID list + remaining count come from
    /// the portal when a session exists; offline they degrade to
    /// the local registry instead of failing the whole snapshot.
    func fetchSignedAppsJSON() async throws -> String {
        let records = loadRecords()
        var appIDItems: [[String: Any]] = []
        var remaining = -1
        if isLoggedIn,
           let (authSession, team) = try? await currentSession(),
           let appIDs = try? await portal.fetchAppIDs(team: team, session: authSession.session) {
            appIDItems = appIDs.map { appID in
                var item: [String: Any] = [
                    "name": appID.name,
                    "bundleIdentifier": appID.bundleIdentifier,
                ]
                if let expiration = appID.expirationDate {
                    item["expiration"] = expiration.timeIntervalSince1970
                }
                return item
            }
            // Free teams: 10 App IDs per rolling week. We only
            // know the current count, so this is an upper bound.
            // TODO(V20-device): confirm against Apple's count.
            remaining = max(0, 10 - appIDs.count)
        }
        let object: [String: Any] = [
            "apps": records.map { record in
                [
                    "name": record.name,
                    "bundleIdentifier": record.bundleIdentifier,
                    "version": record.version,
                    "expiration": record.expiration.timeIntervalSince1970,
                    "isActive": record.isActive,
                ] as [String: Any]
            },
            "remainingAppIDs": remaining,
            "appIDs": appIDItems,
            "menuAnisetteURL": anisette.currentAddress,
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    // MARK: Refresh profiles

    /// Re-sign every retained app with a fresh profile. Returns
    /// the refreshed records; installation is separate because
    /// OTA needs a user tap per app (refreshAll does both).
    /// Apps without a retained IPA are reported, not silently
    /// skipped.
    func refreshProfiles(progress: @escaping (String) -> Void = { _ in },
                         fraction: @escaping (Double) -> Void = { _ in }) async throws -> [HostSignedAppRecord] {
        try beginTask()
        defer { endTask() }
        let records = loadRecords()
        guard !records.isEmpty else {
            progress("宿主：没有已签应用记录（先用宿主 ID 签名装一次）")
            return []
        }
        var refreshed: [HostSignedAppRecord] = []
        var failures: [String] = []
        for (index, record) in records.enumerated() {
            guard let retainedName = record.retainedIPAFileName else {
                failures.append("\(record.name)：无保留 IPA，无法刷新")
                continue
            }
            let retainedURL = Self.retainedAppsDirectory.appendingPathComponent(retainedName)
            guard FileManager.default.fileExists(atPath: retainedURL.path) else {
                failures.append("\(record.name)：保留 IPA 已丢失")
                continue
            }
            do {
                progress("宿主：刷新 \(record.name)（\(index + 1)/\(records.count)）")
                // Keep-all on refresh: the retained IPA's
                // extensions were already decided at install.
                let result = try await signIPAUnlocked(
                    at: retainedURL, extensionChoice: .keepAll,
                    progress: progress,
                    fraction: { value in
                        fraction((Double(index) + value) / Double(records.count))
                    })
                refreshed.append(result.record)
            } catch {
                failures.append("\(record.name)：\(error.localizedDescription)")
            }
        }
        if refreshed.isEmpty, !failures.isEmpty {
            throw HostSignError.portal("刷新失败：\(failures.joined(separator: "；"))")
        }
        if !failures.isEmpty {
            progress("宿主：部分刷新失败：\(failures.joined(separator: "；"))")
        }
        fraction(1)
        return refreshed
    }

    /// Refresh + OTA-install each app. One system popup per app;
    /// the caller should tell the user to tap through them and
    /// not close the container until the icons finish.
    func refreshAll(progress: @escaping (String) -> Void = { _ in },
                    fraction: @escaping (Double) -> Void = { _ in }) async throws {
        let refreshed = try await refreshProfiles(progress: progress, fraction: fraction)
        for record in refreshed {
            guard let retainedName = record.retainedIPAFileName else { continue }
            let retainedURL = Self.retainedAppsDirectory.appendingPathComponent(retainedName)
            progress("宿主：提交安装 \(record.name)，请点系统弹窗的「安装」")
            await MainActor.run {
                LCOtaInstaller.shared.startInstall(
                    ipaURL: retainedURL,
                    bundleID: record.bundleIdentifier,
                    appName: record.name,
                    version: record.version,
                    mode: .semiLocal)
            }
            // Give the popup/server a beat before the next app
            // replaces the OTA listener.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }
}
