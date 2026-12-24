//
//  HostPortal.swift
//  LiveContainerSwiftUI / HostSign
//
//  The one file that talks to SideSign (SideStore/SideSign SPM,
//  see README.md for package/version/product). Everything above
//  it (engine, facade) speaks host types only, so if the SideSign
//  API shifts under us, this file is the only breakage surface.
//
//  Why SideSign and not AltSign: AltSign (rileytestut/AltSign) is
//  Objective-C, has no Package.swift (CocoaPods / xcodeproj +
//  OpenSSL submodule), and its Anisette is local-library based.
//  SideSign is Swift, iOS 15+, SPM static library, and already
//  implements GrandSlam SRP + 2FA, remote V3 Anisette
//  (provisioning websocket + /v3/get_headers), the developer
//  portal (teams/devices/AppIDs/groups/profiles/certificates)
//  and .app resigning. Verified against main @ 752d1ef
//  (2026-10-13) via gh api; latest tag v0.1.7.
//
//  Types are fully qualified (SideSign.Team etc.): SideSign
//  exports generic names (Team, Session, Account, Device...) that
//  must never shadow host types by accident.
//

import Foundation
import SideSign

// MARK: - Seam

/// Verification callbacks, already translated to the host UI's
/// existing shapes (see HostSigningClient.signIn).
struct HostVerificationHandlers {
    /// Prompt text -> 6-digit code, nil = cancelled.
    var verificationCode: (String) async -> String?
    /// Options JSON [{kind,id,label}] -> "trustedDevice" or
    /// "<kind>:<id>", nil = cancelled. Same contract the guest
    /// facade used, so LCIntegratedSigning's chooser is unchanged.
    var twoFactorMethod: (String) async -> String?
}

/// Portal operations the engine needs. The production
/// implementation is SideSignHostPortal; the protocol exists so
/// API uncertainty is isolated here with TODO markers instead of
/// leaking into the engine.
protocol HostPortal {
    /// GrandSlam login. Password is used transiently for SRP and
    /// never stored by us or (per its source) by SideSign.
    func authenticate(email: String,
                      password: String,
                      anisetteData: SideSign.AnisetteData,
                      handlers: HostVerificationHandlers,
                      progress: @escaping (String) -> Void) async throws -> SideSign.AuthSession

    func fetchTeams(account: SideSign.Account, session: SideSign.Session) async throws -> [SideSign.Team]
    func fetchDevices(team: SideSign.Team, session: SideSign.Session) async throws -> [SideSign.Device]
    func registerDevice(name: String, udid: String, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.Device

    func fetchAppIDs(team: SideSign.Team, session: SideSign.Session) async throws -> [SideSign.AppID]
    func addAppID(name: String, bundleIdentifier: String, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.AppID
    func deleteAppID(_ appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws

    func fetchAppGroups(team: SideSign.Team, session: SideSign.Session) async throws -> [SideSign.AppGroup]
    func addAppGroup(name: String, groupIdentifier: String, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.AppGroup
    func assignAppGroups(_ groups: [SideSign.AppGroup], to appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws

    func fetchCertificates(team: SideSign.Team, session: SideSign.Session) async throws -> [SideSign.X509Certificate]
    func addCertificate(machineName: String, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.KeyStore
    func revokeCertificate(_ certificate: SideSign.X509Certificate, team: SideSign.Team, session: SideSign.Session) async throws

    /// Merged capability update: union of what the App ID already
    /// has and `desired`, so enabling INCREASED_MEMORY_LIMIT can
    /// never silently drop APP_GROUPS (or vice versa).
    func ensureCapabilities(_ desired: Set<String>, appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws

    func downloadProfile(appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.ProvisioningProfile

    /// Resign an extracted .app in place with the given profiles
    /// (main app + extensions matched by bundle ID inside
    /// SideSign's AppBundleSigner).
    func signApp(at appURL: URL, team: SideSign.Team, keyStore: SideSign.KeyStore, profiles: [SideSign.ProvisioningProfile]) async throws
}

// MARK: - SideSign implementation

final class SideSignHostPortal: HostPortal {
    private let portal = SideSign.DeveloperPortal()
    private let configuration: HostSignConfiguration

    init(configuration: HostSignConfiguration = .shared) {
        self.configuration = configuration
        // SideSignLogging defaults to off; keep it off. Its
        // verbose log prints account/team/cert details, and its
        // debugLog is NOT gated by the flag (always prints) --
        // see README "logging" caveat. Never enable in release.
        SideSign.SideSignLogging.setLogging(false)
    }

    func authenticate(email: String,
                      password: String,
                      anisetteData: SideSign.AnisetteData,
                      handlers: HostVerificationHandlers,
                      progress: @escaping (String) -> Void) async throws -> SideSign.AuthSession {
        progress("宿主：GrandSlam 登录中")
        do {
            return try await portal.authenticate(
                appleID: email,
                password: password,
                anisetteData: anisetteData,
                xcodeVersion: configuration.xcodeVersion,
                verificationHandler: { request in
                    try await Self.handleTwoFactor(request, handlers: handlers, progress: progress)
                })
        } catch let error as HostSignError {
            throw error
        } catch {
            throw HostSignError.portal(error.localizedDescription)
        }
    }

    /// Translate SideSign's TwoFactorRequest loop into the host
    /// UI's two callbacks. SideSign calls the handler repeatedly:
    /// selectDeliveryMethod first (when Apple offers a choice),
    /// then trustedDevice/sms/voice once a code is on its way;
    /// a non-nil `error` means the last code was rejected and we
    /// should prompt again.
    private static func handleTwoFactor(_ request: SideSign.TwoFactorRequest,
                                        handlers: HostVerificationHandlers,
                                        progress: @escaping (String) -> Void) async throws -> SideSign.TwoFactorResponse {
        switch request {
        case .selectDeliveryMethod(let preferredMode, let phoneNumbers):
            var options: [[String: String]] = []
            options.append(["kind": "trustedDevice", "id": "", "label": "受信任设备"])
            for phone in phoneNumbers {
                options.append(["kind": "sms", "id": phone.id, "label": "短信 \(phone.number)"])
                options.append(["kind": "voice", "id": phone.id, "label": "语音 \(phone.number)"])
            }
            // No UI choice available (single option / no phones):
            // take Apple's preferred mode directly instead of
            // wedging on a chooser with one row.
            if phoneNumbers.isEmpty {
                progress("宿主：验证码已发送到受信任设备")
                return .requestTrustedDevice
            }
            let json = (try? JSONSerialization.data(withJSONObject: options))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            progress("宿主：等待选择验证码接收方式（推荐 \(preferredMode.rawValue)）")
            guard let choice = await handlers.twoFactorMethod(json) else {
                throw HostSignError.verificationCancelled
            }
            if choice == "trustedDevice" {
                return .requestTrustedDevice
            }
            let parts = choice.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw HostSignError.verificationCancelled }
            switch parts[0] {
            case "sms": return .requestSMS(phoneID: parts[1])
            case "voice": return .requestVoice(phoneID: parts[1])
            default: throw HostSignError.verificationCancelled
            }

        case .trustedDevice(let error):
            return try await promptCode(
                prompt: error.map { "验证码不正确（\($0)），请重新输入受信任设备上的 6 位验证码" }
                    ?? "请输入受信任设备上显示的 6 位验证码",
                handlers: handlers, progress: progress)

        case .sms(_, _, let error):
            return try await promptCode(
                prompt: error.map { "验证码不正确（\($0)），请重新输入短信验证码" }
                    ?? "请输入短信收到的 6 位验证码",
                handlers: handlers, progress: progress)

        case .voice(_, _, let error):
            return try await promptCode(
                prompt: error.map { "验证码不正确（\($0)），请重新输入语音验证码" }
                    ?? "请输入语音播报的 6 位验证码",
                handlers: handlers, progress: progress)
        }
    }

    private static func promptCode(prompt: String,
                                   handlers: HostVerificationHandlers,
                                   progress: @escaping (String) -> Void) async throws -> SideSign.TwoFactorResponse {
        progress("宿主：等待输入验证码")
        guard let code = await handlers.verificationCode(prompt),
              !code.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw HostSignError.verificationCancelled
        }
        return .verificationCode(code.trimmingCharacters(in: .whitespaces))
    }

    // MARK: Teams / devices

    func fetchTeams(account: SideSign.Account, session: SideSign.Session) async throws -> [SideSign.Team] {
        try await wrap { try await portal.fetchTeams(for: account, session: session) }
    }

    func fetchDevices(team: SideSign.Team, session: SideSign.Session) async throws -> [SideSign.Device] {
        try await wrap { try await portal.fetchDevices(for: team, session: session) }
    }

    func registerDevice(name: String, udid: String, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.Device {
        try await wrap {
            try await portal.registerDevice(name: name, identifier: udid, type: .iPhone, team: team, session: session)
        }
    }

    // MARK: App IDs / groups

    func fetchAppIDs(team: SideSign.Team, session: SideSign.Session) async throws -> [SideSign.AppID] {
        try await wrap { try await portal.fetchAppIDs(for: team, session: session) }
    }

    func addAppID(name: String, bundleIdentifier: String, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.AppID {
        do {
            return try await portal.addAppID(withName: name, bundleIdentifier: bundleIdentifier, team: team, session: session)
        } catch {
            let text = error.localizedDescription
            if text.lowercased().contains("maximum") || text.contains("上限") {
                throw HostSignError.appIDLimitReached(text)
            }
            throw HostSignError.portal(text)
        }
    }

    func deleteAppID(_ appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws {
        _ = try await wrap { try await portal.deleteAppID(appID, for: team, session: session) }
    }

    func fetchAppGroups(team: SideSign.Team, session: SideSign.Session) async throws -> [SideSign.AppGroup] {
        try await wrap { try await portal.fetchAppGroups(for: team, session: session) }
    }

    func addAppGroup(name: String, groupIdentifier: String, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.AppGroup {
        try await wrap { try await portal.addAppGroup(name: name, groupIdentifier: groupIdentifier, team: team, session: session) }
    }

    func assignAppGroups(_ groups: [SideSign.AppGroup], to appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws {
        guard !groups.isEmpty else { return }
        _ = try await wrap { try await portal.assignAppGroups(groups, to: appID, team: team, session: session) }
    }

    // MARK: Certificates

    func fetchCertificates(team: SideSign.Team, session: SideSign.Session) async throws -> [SideSign.X509Certificate] {
        try await wrap { try await portal.fetchCertificates(for: team, session: session) }
    }

    func addCertificate(machineName: String, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.KeyStore {
        // .development is the only type a free team may create;
        // SideSign rejects paid-only types for free teams itself.
        try await wrap { try await portal.addCertificate(machineName: machineName, type: .development, to: team, session: session) }
    }

    func revokeCertificate(_ certificate: SideSign.X509Certificate, team: SideSign.Team, session: SideSign.Session) async throws {
        _ = try await wrap { try await portal.revokeCertificate(certificate, for: team, session: session) }
    }

    // MARK: Profiles / signing

    func downloadProfile(appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws -> SideSign.ProvisioningProfile {
        // isTeamProfile=true: team profile covering registered
        // devices, regenerated by Apple on download -- this is
        // what makes a refresh actually extend expiry.
        try await wrap { try await portal.downloadProvisioningProfile(for: appID, isTeamProfile: true, team: team, session: session) }
    }

    func signApp(at appURL: URL, team: SideSign.Team, keyStore: SideSign.KeyStore, profiles: [SideSign.ProvisioningProfile]) async throws {
        let signer = SideSign.AppBundleSigner(team: team, keyStore: keyStore)
        try await wrap { try await signer.signApp(at: appURL, provisioningProfiles: profiles) }
    }

    // MARK: Capabilities (merged PATCH, own transport)
    //
    // SideSign's updateAppID goes through the legacy plist
    // updateAppId.action with Feature raw values, and its
    // Feature.increasedMemoryLimit raw value is the literal
    // "increasedMemoryLimit" -- not the v1 capability ID
    // "INCREASED_MEMORY_LIMIT" the current developer-services
    // API expects. So capabilities are done here against
    // services/v1/bundleIds, mirroring SideSign's own
    // sendServicesRequest transport (POST + X-HTTP-Method-
    // Override + urlEncodedQueryParams teamId + GS/anisette
    // headers) so the request shape matches what Apple already
    // accepts from this stack.
    //
    // TODO(V20-device): the exact JSON:API body below is the
    // documented Xcode shape but is UNVERIFIED on device. First
    // device run must confirm: (1) GET returns existing
    // capabilities where parseExistingCapabilities looks,
    // (2) PATCH with the merged set succeeds on a free team for
    // INCREASED_MEMORY_LIMIT, (3) the downloaded profile then
    // actually carries com.apple.developer.kernel.increased-
    // memory-limit. If PATCH is rejected, fall back to legacy
    // updateAppID (implemented in legacyEnsureCapabilities).

    func ensureCapabilities(_ desired: Set<String>, appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws {
        guard !desired.isEmpty else { return }
        let existing = (try? await fetchExistingCapabilities(appID: appID, team: team, session: session)) ?? []
        let merged = existing.union(desired)
        if merged == existing {
            return // Already enabled; don't burn a PATCH.
        }
        do {
            try await patchCapabilities(merged, appID: appID, team: team, session: session)
        } catch {
            // Legacy plist fallback: feature keys SideSign knows.
            try await legacyEnsureCapabilities(desired, appID: appID, team: team, session: session, patchError: error)
        }
    }

    private func servicesRequest(path: String,
                                 methodOverride: String,
                                 team: SideSign.Team,
                                 session: SideSign.Session,
                                 jsonBody: [String: Any]?) throws -> URLRequest {
        guard var components = URLComponents(string: "https://developerservices2.apple.com/services/v1/\(path)") else {
            throw HostSignError.portal("能力接口地址无效")
        }
        components.queryItems = [URLQueryItem(name: "teamId", value: team.identifier)]
        guard let url = components.url else {
            throw HostSignError.portal("能力接口地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue(methodOverride, forHTTPHeaderField: "X-HTTP-Method-Override")
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/vnd.api+json", forHTTPHeaderField: "Accept")
        request.setValue("Xcode", forHTTPHeaderField: "User-Agent")
        request.setValue("en-us", forHTTPHeaderField: "Accept-Language")
        request.setValue("com.apple.gs.xcode.auth", forHTTPHeaderField: "X-Apple-App-Info")
        request.setValue(session.xcodeVersion, forHTTPHeaderField: "X-Xcode-Version")
        request.setValue(session.dsid, forHTTPHeaderField: "X-Apple-I-Identity-Id")
        request.setValue(session.authToken, forHTTPHeaderField: "X-Apple-GS-Token")
        let a = session.anisetteData
        request.setValue(a.machineID, forHTTPHeaderField: "X-Apple-I-MD-M")
        request.setValue(a.oneTimePassword, forHTTPHeaderField: "X-Apple-I-MD")
        request.setValue(a.localUserID, forHTTPHeaderField: "X-Apple-I-MD-LU")
        request.setValue(a.routingInfo, forHTTPHeaderField: "X-Apple-I-MD-RINFO")
        request.setValue(a.deviceID, forHTTPHeaderField: "X-Mme-Device-Id")
        request.setValue(a.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
        request.setValue(a.clientTime, forHTTPHeaderField: "X-Apple-I-Client-Time")
        request.setValue(a.locale, forHTTPHeaderField: "X-Apple-Locale")
        request.setValue(a.locale, forHTTPHeaderField: "X-Apple-I-Locale")
        request.setValue(a.timeZone, forHTTPHeaderField: "X-Apple-I-TimeZone")

        var body: [String: Any] = ["urlEncodedQueryParams": "teamId=\(team.identifier)"]
        if let jsonBody {
            for (key, value) in jsonBody { body[key] = value }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func sendServices(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if status >= 400 {
            let detail = Self.errorDetail(from: object) ?? "HTTP \(status)"
            throw HostSignError.portal("能力接口失败：\(detail)")
        }
        if let code = object["resultCode"] as? Int, code != 0 {
            let detail = Self.errorDetail(from: object) ?? "resultCode \(code)"
            throw HostSignError.portal("能力接口失败：\(detail)")
        }
        return object
    }

    private static func errorDetail(from object: [String: Any]) -> String? {
        if let errors = object["errors"] as? [[String: Any]], let first = errors.first {
            return (first["detail"] as? String) ?? (first["title"] as? String)
        }
        return (object["userString"] as? String) ?? (object["resultString"] as? String)
    }

    private func fetchExistingCapabilities(appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws -> Set<String> {
        // include=capabilities so existing IDs come back either as
        // relationships or as included resources; parse both.
        let request = try servicesRequest(
            path: "bundleIds/\(appID.identifier)?include=capabilities",
            methodOverride: "GET", team: team, session: session, jsonBody: nil)
        let object = try await sendServices(request)
        var found = Set<String>()
        if let data = object["data"] as? [String: Any],
           let relationships = data["relationships"] as? [String: Any],
           let capabilities = relationships["capabilities"] as? [String: Any],
           let items = capabilities["data"] as? [[String: Any]] {
            for item in items {
                if let id = item["id"] as? String { found.insert(id) }
            }
        }
        if let included = object["included"] as? [[String: Any]] {
            for item in included where (item["type"] as? String) == "capabilities" {
                if let id = item["id"] as? String { found.insert(id) }
                if let attributes = item["attributes"] as? [String: Any],
                   let type = attributes["capabilityType"] as? String {
                    found.insert(type)
                }
            }
        }
        return found
    }

    private func patchCapabilities(_ capabilities: Set<String>, appID: SideSign.AppID, team: SideSign.Team, session: SideSign.Session) async throws {
        let body: [String: Any] = [
            "data": [
                "type": "bundleIds",
                "id": appID.identifier,
                "attributes": [
                    "name": appID.name,
                    "identifier": appID.bundleIdentifier,
                    "platform": "IOS",
                ],
                "relationships": [
                    "capabilities": [
                        "data": capabilities.sorted().map { ["type": "capabilities", "id": $0] },
                    ],
                ],
            ],
        ]
        let request = try servicesRequest(
            path: "bundleIds/\(appID.identifier)",
            methodOverride: "PATCH", team: team, session: session, jsonBody: body)
        _ = try await sendServices(request)
    }

    private func legacyEnsureCapabilities(_ desired: Set<String>,
                                          appID: SideSign.AppID,
                                          team: SideSign.Team,
                                          session: SideSign.Session,
                                          patchError: Error) async throws {
        var updated = appID
        var mappedAny = false
        for capability in desired {
            switch capability {
            case HostCapability.increasedMemoryLimit:
                updated.features[SideSign.Feature.increasedMemoryLimit] = "true"
                mappedAny = true
            case HostCapability.appGroups:
                updated.features[SideSign.Feature.appGroups] = "true"
                mappedAny = true
            default:
                break
            }
        }
        guard mappedAny else { throw patchError }
        do {
            _ = try await portal.updateAppID(updated, team: team, session: session)
        } catch {
            throw HostSignError.portal(
                "启用能力失败（PATCH：\(patchError.localizedDescription)；旧接口：\(error.localizedDescription)）")
        }
    }

    // MARK: Helpers

    private func wrap<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as HostSignError {
            throw error
        } catch {
            throw HostSignError.portal(error.localizedDescription)
        }
    }
}
