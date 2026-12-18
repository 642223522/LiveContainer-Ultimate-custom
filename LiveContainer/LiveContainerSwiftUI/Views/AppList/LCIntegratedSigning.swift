//
//  LCIntegratedSigning.swift
//  LiveContainerSwiftUI
//
//  Custom v20: integrated signing, phase-2 route A first slice.
//  Host native 签名 page sharing the embedded SideStore's own store:
//  guest defaults plist + Library/anisette-*.json + Documents/
//  anisette-servers.json under Documents/SideStore, and the shared
//  keychain (service com.SideStore.SideStore) for account/adiPb.
//  Same store = same account/cert pool as embedded Side; no second
//  identity is ever created here. Embedded Side stays as fallback.
//  Headless login via Side facade/XPC is v21; this slice ships the
//  page, account/node/override management, health check and the
//  existing headless refresh intent, with login honestly labeled
//  as opening embedded SideStore.
//

import SwiftUI
import UIKit
import Security
import SideStoreSupport

// MARK: - Shared store access

enum LCSideSharedStore {
    static let jkcoxsonURL = "https://mac-ani.jkcoxson.com"
    static let aniFamilyURL = "https://ani.sidestore.io"
    static let serversSourceURL = "https://servers.sidestore.io/servers.json"
    // Custom v21 fix: embedded SideStore's Keychain service is
    // Bundle.Info.appbundleIdentifier, which inside the guest is the
    // HOST bundle id (com.kdt.livecontainer) — proven by the existing
    // certificate import reading signingCertificate under that
    // service. v20 queried com.SideStore.SideStore and found nothing.
    static var keychainServices: [String] {
        var services: [String] = []
        if let bundleID = Bundle.main.bundleIdentifier {
            services.append(bundleID)
        }
        if !services.contains("com.kdt.livecontainer") {
            services.append("com.kdt.livecontainer")
        }
        services.append("com.SideStore.SideStore")
        return services
    }

    static var sideHome: URL { LCPath.docPath.appendingPathComponent("SideStore", isDirectory: true) }
    static var libraryDir: URL { sideHome.appendingPathComponent("Library", isDirectory: true) }
    static var preferencesDir: URL { libraryDir.appendingPathComponent("Preferences", isDirectory: true) }
    static var configFileURL: URL { libraryDir.appendingPathComponent("anisette-config.json") }
    static var serverHeadersFileURL: URL { libraryDir.appendingPathComponent("anisette-server-headers.json") }
    static var serversFileURL: URL {
        sideHome.appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("anisette-servers.json")
    }

    /// The guest's defaults plist. Prefer a plist that already carries
    /// Side keys; otherwise the canonical bundle-id name.
    static func defaultsPlistURL() -> URL {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: preferencesDir, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "plist" {
                if let dict = loadPlist(file),
                   dict["menuAnisetteURL"] != nil || dict["useOnDeviceAnisette"] != nil
                    || dict["customAnisetteClientInfo"] != nil {
                    return file
                }
            }
            if let named = files.first(where: { $0.lastPathComponent == "com.SideStore.SideStore.plist" }) {
                return named
            }
        }
        return preferencesDir.appendingPathComponent("com.SideStore.SideStore.plist")
    }

    static func loadPlist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = obj as? [String: Any] else { return nil }
        return dict
    }

    static func loadDefaults() -> [String: Any] {
        loadPlist(defaultsPlistURL()) ?? [:]
    }

    @discardableResult
    static func saveDefaults(_ dict: [String: Any]) -> Bool {
        let url = defaultsPlistURL()
        try? FileManager.default.createDirectory(at: preferencesDir, withIntermediateDirectories: true)
        guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func updateDefaults(_ mutate: (inout [String: Any]) -> Void) {
        var dict = loadDefaults()
        mutate(&dict)
        saveDefaults(dict)
    }

    // MARK: Keychain (shared with embedded Side; never reads password)

    static func keychainString(account: String) -> String? {
        for service in keychainServices {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            ]
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
               let data = item as? Data,
               let string = String(data: data, encoding: .utf8) {
                return string
            }
        }
        return nil
    }

    static func keychainExists(account: String) -> Bool {
        for service in keychainServices {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            ]
            if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess {
                return true
            }
        }
        return false
    }

    @discardableResult
    static func keychainDelete(account: String) -> Bool {
        var ok = true
        for service in keychainServices {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            ]
            let status = SecItemDelete(query as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound {
                ok = false
            }
        }
        return ok
    }
}

struct LCAnisetteServerItem: Codable, Identifiable, Hashable {
    var name: String
    var address: String
    var isHidden: Bool
    var id: String { address }
}

// MARK: - View model

@MainActor
final class LCIntegratedSigningModel: ObservableObject {
    @Published var accountEmail: String? = nil
    @Published var accountKnown = false
    // Custom v22: logged-in state. Session validity cannot be probed
    // cheaply, so combine shared-store signals (email + adi.pb +
    // Xcode token) with last login/refresh outcome persisted in host
    // defaults: a "session has expired" refresh flips to expired so
    // the login form returns instead of locking the user out.
    enum LoginState { case loggedOut, loggedIn, expired }
    @Published var loginState: LoginState = .loggedOut
    @Published var hasSessionToken = false
    static let sessionExpiredKey = "lcSigningSessionExpired"
    @Published var hasCertificate = false
    @Published var hasAdiPb = false
    @Published var pairingExists = false
    @Published var profile: LCSigningProfileInfo? = nil

    @Published var servers: [LCAnisetteServerItem] = []
    @Published var currentServerURL: String = ""
    @Published var rotationEnabled = true
    @Published var onDeviceAnisette = false
    @Published var serversLoading = false

    @Published var overrideFields: [String: String] = [:]
    @Published var serverHeadersJSON = "{}"
    @Published var busyMessage: String? = nil
    @Published var statusMessage: String? = nil {
        didSet {
            // Custom v21: every status update also surfaces as a
            // toast; v20 buried it in the refresh section and remote
            // sync looked like it did nothing.
            guard let statusMessage, !statusMessage.isEmpty else { return }
            toastMessage = statusMessage
            toastToken += 1
            let token = toastToken
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if self.toastToken == token {
                    self.toastMessage = nil
                }
            }
        }
    }
    @Published var toastMessage: String? = nil
    private var toastToken = 0

    @Published var healthLoopback: String? = nil
    @Published var healthAnisette: String? = nil
    @Published var healthApple: String? = nil
    @Published var healthRunning = false

    // Custom v30: ID-signed apps snapshot from guest core.
    struct SignedAppItem: Identifiable {
        var name: String
        var bundleIdentifier: String
        var version: String
        var expiration: Date
        var isActive: Bool
        var id: String { bundleIdentifier }
        var daysRemaining: Int {
            // Ceil like SideStore My Apps / account card: 6d23h left
            // after a refresh must read 7 天， not 6 (v31 fix).
            max(0, Int(ceil(expiration.timeIntervalSinceNow / 86400)))
        }
    }
    struct AppIDItem: Identifiable {
        var name: String
        var bundleIdentifier: String
        var expiration: Date?
        var id: String { bundleIdentifier }
    }
    @Published var signedApps: [SignedAppItem] = []
    @Published var signedAppsLoaded = false
    @Published var signedAppsError: String? = nil
    @Published var remainingAppIDs: Int? = nil
    @Published var appIDItems: [AppIDItem] = []

    func fetchSignedApps() async {
        do {
            let json = try await LCSideStoreAppsClient.fetchSignedAppsJSON()
            guard let data = json.data(using: .utf8),
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                signedAppsError = "已签数据解析失败"
                signedAppsLoaded = true
                return
            }
            signedApps = ((obj["apps"] as? [[String: Any]]) ?? []).map { entry in
                var expiration = Date(timeIntervalSince1970: entry["expiration"] as? Double ?? 0)
                // Guest CoreData can lag a just-finished refresh; for
                // our own row trust the actual embedded profile expiry
                // when it is later (v31).
                if entry["bundleIdentifier"] as? String == Bundle.main.bundleIdentifier,
                   let profileExpiration = profile?.expirationDate,
                   profileExpiration > expiration {
                    expiration = profileExpiration
                }
                return SignedAppItem(
                    name: entry["name"] as? String ?? "",
                    bundleIdentifier: entry["bundleIdentifier"] as? String ?? "",
                    version: entry["version"] as? String ?? "",
                    expiration: expiration,
                    isActive: entry["isActive"] as? Bool ?? false)
            }
            let remaining = obj["remainingAppIDs"] as? Int ?? -1
            remainingAppIDs = remaining >= 0 ? remaining : nil
            appIDItems = ((obj["appIDs"] as? [[String: Any]]) ?? []).map { entry in
                AppIDItem(
                    name: entry["name"] as? String ?? "",
                    bundleIdentifier: entry["bundleIdentifier"] as? String ?? "",
                    expiration: (entry["expiration"] as? Double).map { Date(timeIntervalSince1970: $0) })
            }
            // Custom v31: guest defaults readback is the truth for
            // the selected node (host plist can be stale).
            if let guestURL = obj["menuAnisetteURL"] as? String, !guestURL.isEmpty {
                currentServerURL = guestURL
            }
            signedAppsError = nil
            signedAppsLoaded = true
        } catch {
            signedAppsError = error.localizedDescription
            signedAppsLoaded = true
        }
    }

    @Published var refreshing = false
    @Published var refreshProgress: Double = 0

    static let overrideKeys: [(defaultsKey: String, jsonKey: String, label: String)] = [
        ("customAnisetteClientInfo", "clientInfo", "Client Info"),
        ("customAnisetteUserAgent", "userAgent", "User Agent"),
        ("customAnisetteDeviceID", "customDeviceID", "Device ID"),
        ("customAnisetteLocalUserID", "customLocalUserID", "Local User ID"),
        ("customAnisetteLocale", "customLocale", "Locale"),
        ("customAnisetteTimeZone", "customTimeZone", "Time Zone"),
        ("customAnisetteXcodeVersion", "customXcodeVersion", "Xcode Version"),
        ("customAnisetteSerialNumber", "customSerialNumber", "Serial Number"),
        ("customAnisetteRoutingInfo", "customRoutingInfo", "Routing Info"),
    ]

    func reload() {
        profile = LCSigningProfileInfo.load()
        accountEmail = LCSideSharedStore.keychainString(account: "appleIDEmailAddress")
        accountKnown = accountEmail != nil
        hasSessionToken = LCSideSharedStore.keychainExists(account: "appleIDXcodeToken")
        let expiredFlag = UserDefaults.standard.bool(forKey: Self.sessionExpiredKey)
        if accountEmail == nil {
            loginState = .loggedOut
        } else if expiredFlag || !LCSideSharedStore.keychainExists(account: "adiPb") || !hasSessionToken {
            loginState = .expired
        } else {
            loginState = .loggedIn
        }
        hasCertificate = LCSideSharedStore.keychainExists(account: "signingCertificate")
        hasAdiPb = LCSideSharedStore.keychainExists(account: "adiPb")
        // Custom v21 fix: current SideStore stores pairing files in
        // guest Documents as PairingFile_Lockdown.plist /
        // PairingFile_RemoteRP.plist (legacy ALTPairingFile name kept).
        let guestDocuments = LCSideSharedStore.sideHome.appendingPathComponent("Documents", isDirectory: true)
        pairingExists = ["ALTPairingFile.mobiledevicepairing",
                         "PairingFile_Lockdown.plist",
                         "PairingFile_RemoteRP.plist"].contains {
            FileManager.default.fileExists(atPath: guestDocuments.appendingPathComponent($0).path)
        }

        seedJkcoxsonIfNeeded()
        let defaults = LCSideSharedStore.loadDefaults()
        currentServerURL = (defaults["menuAnisetteURL"] as? String) ?? ""
        rotationEnabled = !((defaults["disableAnisetteRotation"] as? Bool) ?? false)
        onDeviceAnisette = (defaults["useOnDeviceAnisette"] as? Bool) ?? true
        loadServersFromDisk()
        loadOverride(defaults: defaults)
        loadServerHeaders()
    }

    /// jkcoxson is the seeded default: only replaces unset / ani-family
    /// default, never a node the user picked.
    private func seedJkcoxsonIfNeeded() {
        let defaults = LCSideSharedStore.loadDefaults()
        let current = (defaults["menuAnisetteURL"] as? String) ?? ""
        if current.isEmpty || current == LCSideSharedStore.aniFamilyURL {
            LCSideSharedStore.updateDefaults { $0["menuAnisetteURL"] = LCSideSharedStore.jkcoxsonURL }
        }
        if defaults["useOnDeviceAnisette"] == nil {
            // On-device Anisette stays off by default in our setup;
            // only seed when Side has never written the key.
            LCSideSharedStore.updateDefaults { $0["useOnDeviceAnisette"] = false }
        }
    }

    private func loadServersFromDisk() {
        if let data = try? Data(contentsOf: LCSideSharedStore.serversFileURL),
           let items = try? JSONDecoder().decode([LCAnisetteServerItem].self, from: data) {
            servers = items.filter { !$0.isHidden }
        }
        if servers.isEmpty {
            servers = [LCAnisetteServerItem(name: "jkcoxson (mac-ani)", address: LCSideSharedStore.jkcoxsonURL, isHidden: false)]
        }
        if !currentServerURL.isEmpty,
           !servers.contains(where: { $0.address == currentServerURL }) {
            servers.insert(LCAnisetteServerItem(name: URL(string: currentServerURL)?.host ?? currentServerURL,
                                               address: currentServerURL, isHidden: false), at: 0)
        }
    }

    func fetchServerCatalog() async {
        serversLoading = true
        defer { serversLoading = false }
        guard let url = URL(string: LCSideSharedStore.serversSourceURL) else { return }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            let (data, _) = try await URLSession.shared.data(for: request)
            struct Catalog: Decodable {
                struct Server: Decodable { var name: String; var address: String }
                var servers: [Server]
            }
            var fetched: [LCAnisetteServerItem] = []
            if let catalog = try? JSONDecoder().decode(Catalog.self, from: data) {
                fetched = catalog.servers.map { LCAnisetteServerItem(name: $0.name, address: $0.address, isHidden: false) }
            } else if let list = try? JSONDecoder().decode([Catalog.Server].self, from: data) {
                fetched = list.map { LCAnisetteServerItem(name: $0.name, address: $0.address, isHidden: false) }
            }
            guard !fetched.isEmpty else {
                statusMessage = "节点目录拉取失败：返回为空"
                return
            }
            // jkcoxson pinned first, current selection preserved.
            fetched.removeAll { $0.address == LCSideSharedStore.jkcoxsonURL }
            fetched.insert(LCAnisetteServerItem(name: "jkcoxson (mac-ani)", address: LCSideSharedStore.jkcoxsonURL, isHidden: false), at: 0)
            servers = fetched
            if let encoded = try? JSONEncoder().encode(fetched) {
                try? FileManager.default.createDirectory(
                    at: LCSideSharedStore.serversFileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try? encoded.write(to: LCSideSharedStore.serversFileURL, options: .atomic)
            }
            statusMessage = "节点目录已同步（\(fetched.count) 个），与内嵌 SideStore 共用"
        } catch {
            statusMessage = "节点目录拉取失败：\(error.localizedDescription)"
        }
    }

    func selectServer(_ address: String) {
        currentServerURL = address
        LCSideSharedStore.updateDefaults { $0["menuAnisetteURL"] = address }
        // Custom v31: host plist edit alone reverted on re-entry
        // (guest cfprefsd overwrote it). Set through the guest's
        // own UserDefaults and confirm with its readback.
        Task {
            do {
                let effective = try await LCSideStoreAppsClient.setAnisetteURL(address)
                currentServerURL = effective
                LCSideSharedStore.updateDefaults { $0["menuAnisetteURL"] = effective }
                statusMessage = "已切换节点并保存"
            } catch {
                statusMessage = "节点已选，客人确认失败：\(error.localizedDescription)"
            }
        }
    }

    func setRotation(_ enabled: Bool) {
        rotationEnabled = enabled
        LCSideSharedStore.updateDefaults { $0["disableAnisetteRotation"] = !enabled }
    }

    func setOnDevice(_ enabled: Bool) {
        onDeviceAnisette = enabled
        LCSideSharedStore.updateDefaults { $0["useOnDeviceAnisette"] = enabled }
    }

    // MARK: Override （远程服务器覆盖）

    private func loadOverride(defaults: [String: Any]) {
        var fileConfig: [String: String] = [:]
        if let data = try? Data(contentsOf: LCSideSharedStore.configFileURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (key, value) in obj {
                if let string = value as? String { fileConfig[key] = string }
            }
        }
        var fields: [String: String] = [:]
        for entry in Self.overrideKeys {
            let fromDefaults = defaults[entry.defaultsKey] as? String
            fields[entry.defaultsKey] = (fromDefaults?.isEmpty == false ? fromDefaults : fileConfig[entry.jsonKey]) ?? ""
        }
        overrideFields = fields
    }

    private func loadServerHeaders() {
        if let data = try? Data(contentsOf: LCSideSharedStore.serverHeadersFileURL),
           let obj = try? JSONSerialization.jsonObject(with: data),
           let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let string = String(data: pretty, encoding: .utf8) {
            serverHeadersJSON = string
        } else {
            serverHeadersJSON = "{}"
        }
    }

    /// 远程服务器同步：GET <current node>/v3/client_info, same as
    /// embedded Side's fetchFreshFromServer.
    func fetchRemoteClientInfo() async {
        busyMessage = "正在从远程服务器同步…"
        defer { busyMessage = nil }
        guard let base = URL(string: currentServerURL) else {
            statusMessage = "同步失败：当前节点地址无效"
            return
        }
        let url = base.appendingPathComponent("v3").appendingPathComponent("client_info")
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                statusMessage = "同步失败：服务器返回 \(http.statusCode)"
                return
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
                statusMessage = "同步失败：服务器返回不是有效 JSON"
                return
            }
            var existing: [String: String] = [:]
            if let old = try? Data(contentsOf: LCSideSharedStore.serverHeadersFileURL),
               let obj = try? JSONSerialization.jsonObject(with: old) as? [String: String] {
                existing = obj
            }
            for (key, value) in json { existing[key] = value }
            try? FileManager.default.createDirectory(at: LCSideSharedStore.libraryDir, withIntermediateDirectories: true)
            if let encoded = try? JSONSerialization.data(withJSONObject: existing, options: [.prettyPrinted, .sortedKeys]) {
                try? encoded.write(to: LCSideSharedStore.serverHeadersFileURL, options: .atomic)
            }
            loadServerHeaders()
            let clientInfo = json["client_info"] ?? json["clientInfo"] ?? ""
            let summary = clientInfo.isEmpty ? "" : "：\(clientInfo.prefix(60))"
            statusMessage = "远程同步成功（\(base.host ?? currentServerURL)）\(summary)，点「另存为覆盖项」生效"
        } catch {
            statusMessage = "同步失败：\(error.localizedDescription)"
        }
    }

    /// 另存为覆盖项：map fetched server headers into override fields
    /// and save, same key mapping as embedded Side.
    func saveFetchedAsOverride() {
        guard let data = try? Data(contentsOf: LCSideSharedStore.serverHeadersFileURL),
              let headers = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              !headers.isEmpty else {
            statusMessage = "没有已同步的远程配置，先点「远程服务器同步」"
            return
        }
        func pick(_ keys: [String]) -> String? {
            for key in keys { if let value = headers[key] { return value } }
            return nil
        }
        let mapping: [(String, [String])] = [
            ("customAnisetteClientInfo", ["client_info", "clientInfo", "X-Mme-Client-Info"]),
            ("customAnisetteUserAgent", ["user_agent", "userAgent", "User-Agent"]),
            ("customAnisetteDeviceID", ["custom_device_id", "customDeviceID", "X-Mme-Device-Id", "deviceUniqueIdentifier"]),
            ("customAnisetteLocalUserID", ["custom_local_user_id", "customLocalUserID", "X-Apple-I-MD-LU", "localUserID"]),
            ("customAnisetteLocale", ["custom_locale", "customLocale", "X-Apple-Locale", "locale"]),
            ("customAnisetteTimeZone", ["custom_time_zone", "customTimeZone", "X-Apple-I-TimeZone", "timeZone"]),
            ("customAnisetteSerialNumber", ["custom_serial_number", "customSerialNumber", "X-Apple-I-SRL-NO", "serialNumber"]),
            ("customAnisetteRoutingInfo", ["custom_routing_info", "customRoutingInfo", "X-Apple-I-MD-RINFO", "routingInfo"]),
            ("customAnisetteXcodeVersion", ["custom_xcode_version", "customXcodeVersion", "X-Xcode-Version", "xcodeVersion"]),
        ]
        for (defaultsKey, candidates) in mapping {
            if let value = pick(candidates) {
                overrideFields[defaultsKey] = value
            }
        }
        saveOverride()
        statusMessage = "已另存为覆盖项并保存，内嵌 SideStore 下次启动生效"
    }

    /// 保存覆盖项：write defaults keys + anisette-config.json, the
    /// exact pair embedded Side's saveConfig writes.
    func saveOverride() {
        LCSideSharedStore.updateDefaults { dict in
            for entry in Self.overrideKeys {
                let value = overrideFields[entry.defaultsKey] ?? ""
                if value.isEmpty {
                    dict.removeValue(forKey: entry.defaultsKey)
                } else {
                    dict[entry.defaultsKey] = value
                }
            }
        }
        var fileConfig: [String: String] = [:]
        for entry in Self.overrideKeys {
            let value = overrideFields[entry.defaultsKey] ?? ""
            if entry.jsonKey == "clientInfo" || entry.jsonKey == "userAgent" || !value.isEmpty {
                fileConfig[entry.jsonKey] = value
            }
        }
        try? FileManager.default.createDirectory(at: LCSideSharedStore.libraryDir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: fileConfig, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: LCSideSharedStore.configFileURL, options: .atomic)
        }
        statusMessage = "覆盖项已保存，内嵌 SideStore 下次启动生效"
    }

    func clearOverride() {
        for entry in Self.overrideKeys { overrideFields[entry.defaultsKey] = "" }
        saveOverride()
        statusMessage = "覆盖项已清空"
    }

    /// Reset adi.pb exactly as embedded Side does: sign out keeping
    /// the certificate, drop adiPb, optionally keep header overrides.
    /// This logs the account out; certificate pool is untouched.
    func resetAdiPb(keepHeaders: Bool) {
        LCSideSharedStore.keychainDelete(account: "adiPb")
        LCSideSharedStore.keychainDelete(account: "appleIDEmailAddress")
        LCSideSharedStore.keychainDelete(account: "appleIDPassword")
        LCSideSharedStore.keychainDelete(account: "appleIDAdsid")
        LCSideSharedStore.keychainDelete(account: "appleIDXcodeToken")
        UserDefaults.standard.set(false, forKey: Self.sessionExpiredKey)
        LCSideSharedStore.updateDefaults { $0["keepAnisetteHeadersAfterLogout"] = keepHeaders }
        if !keepHeaders {
            clearOverride()
        }
        reload()
        statusMessage = keepHeaders
            ? "adi.pb 已重置（保留覆盖项），已退出登录，证书保留。可在宿主内重新登录"
            : "adi.pb 已重置（覆盖项已清），已退出登录，证书保留。可在宿主内重新登录"
    }

    // MARK: Health check

    func runHealthCheck() async {
        healthRunning = true
        defer { healthRunning = false }
        let probe = await LCLocalDevVPNCoordinator.probeLoopbackAsync()
        healthLoopback = probe.isReachable ? "通（\(probe.summaryText)）" : "不通（\(probe.summaryText)）"

        if onDeviceAnisette {
            healthAnisette = "设备端模式（不走远程节点）"
        } else if let base = URL(string: currentServerURL) {
            let url = base.appendingPathComponent("v3").appendingPathComponent("client_info")
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse {
                    healthAnisette = http.statusCode < 400
                        ? "通（\(base.host ?? "")，HTTP \(http.statusCode)）"
                        : "异常（HTTP \(http.statusCode)）"
                } else {
                    healthAnisette = "通（\(base.host ?? "")）"
                }
            } catch {
                healthAnisette = "不通：\(error.localizedDescription)"
            }
        } else {
            healthAnisette = "未配置节点"
        }

        if let url = URL(string: "https://gsa.apple.com/grandslam/GsService2") {
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse {
                    healthApple = "可达（HTTP \(http.statusCode)）"
                } else {
                    healthApple = "可达"
                }
            } catch {
                healthApple = "不通：\(error.localizedDescription)"
            }
        }
    }

    // MARK: Headless login (custom v21)

    @Published var signingIn = false
    /// Custom v23: timestamped headless-login stage log, shown in
    /// the login section so a hang pinpoints the exact step.
    @Published var loginLog: [String] = []

    func appendLoginLog(_ stage: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.loginLog.append("[\(time)] \(stage)")
            if self.loginLog.count > 40 { self.loginLog.removeFirst(self.loginLog.count - 40) }
        }
    }
    @Published var verificationPrompt: String? = nil
    private var verificationContinuation: CheckedContinuation<String?, Never>? = nil

    func signIn(email: String, password: String) async {
        guard !signingIn else { return }
        signingIn = true
        defer { signingIn = false }
        loginLog = []
        appendLoginLog("宿主：开始无头登录")
        statusMessage = "正在登录…需要验证码时会弹窗"
        do {
            try await LCHeadlessSignInClient.signIn(email: email, password: password, verificationCode: { [weak self] prompt in
                guard let self else { return nil }
                return await self.requestVerificationCode(prompt: prompt)
            }, twoFactorMethod: { [weak self] optionsJSON in
                guard let self else { return nil }
                return await self.requestTwoFactorMethod(optionsJSON: optionsJSON)
            }, progress: { [weak self] stage in
                self?.appendLoginLog(stage)
            })
            UserDefaults.standard.set(false, forKey: Self.sessionExpiredKey)
            appendLoginLog("宿主：登录成功")
            reload()
            await fetchSignedApps()
            statusMessage = "登录成功"
        } catch {
            appendLoginLog("宿主：登录失败：\(error.localizedDescription)")
            statusMessage = "登录失败：\(error.localizedDescription)"
            reload()
        }
    }

    private func requestVerificationCode(prompt: String) async -> String? {
        // Custom v22: present via UIKit from the topmost view
        // controller. The SwiftUI alert attached inside this sheet
        // never appeared on device for fresh-login 2FA, leaving the
        // guest waiting forever. 120s cap so a dismissed prompt
        // cannot wedge the login either.
        await withCheckedContinuation { continuation in
            var resumed = false
            let resume: (String?) -> Void = { code in
                if !resumed { resumed = true; continuation.resume(returning: code) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { resume(nil) }
            let alert = UIAlertController(title: "验证码", message: prompt, preferredStyle: .alert)
            alert.addTextField { field in
                field.placeholder = "6 位验证码"
                field.keyboardType = .numberPad
                field.autocorrectionType = .no
            }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in resume(nil) })
            alert.addAction(UIAlertAction(title: "提交", style: .default) { _ in
                let code = alert.textFields?.first?.text?.trimmingCharacters(in: .whitespaces) ?? ""
                resume(code.isEmpty ? nil : code)
            })
            guard let presenter = Self.topViewController() else {
                self.appendLoginLog("宿主：找不到可呈现验证码弹窗的界面")
                resume(nil)
                return
            }
            self.appendLoginLog("宿主：呈现验证码弹窗")
            presenter.present(alert, animated: true)
            // Custom v23: verify presentation actually happened; a
            // SwiftUI sheet hosting VC can silently swallow present().
            // Retry once from the window root, then fail honestly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard alert.presentingViewController == nil else {
                    self?.appendLoginLog("宿主：验证码弹窗已显示，等待输码")
                    return
                }
                self?.appendLoginLog("宿主：验证码弹窗未显示，改从根界面重试")
                guard let root = Self.rootViewController(), root !== presenter else {
                    self?.appendLoginLog("宿主：验证码弹窗呈现失败，请用内嵌 SideStore 登录")
                    resume(nil)
                    return
                }
                root.present(alert, animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    if alert.presentingViewController == nil {
                        self?.appendLoginLog("宿主：验证码弹窗呈现失败，请用内嵌 SideStore 登录")
                        resume(nil)
                    } else {
                        self?.appendLoginLog("宿主：验证码弹窗已显示（根界面），等待输码")
                    }
                }
            }
        }
    }

    /// Custom v22: 2FA delivery-method chooser, replicating embedded
    /// Side: pick how to receive the code, code entry follows.
    private func requestTwoFactorMethod(optionsJSON: String) async -> String? {
        struct Option: Decodable { var kind: String; var id: String?; var label: String }
        let options = (try? JSONDecoder().decode([Option].self, from: Data(optionsJSON.utf8))) ?? []
        guard !options.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            var resumed = false
            let resume: (String?) -> Void = { value in
                if !resumed { resumed = true; continuation.resume(returning: value) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { resume(nil) }
            let sheet = UIAlertController(title: "选择验证码接收方式", message: nil, preferredStyle: .actionSheet)
            for option in options {
                sheet.addAction(UIAlertAction(title: option.label, style: .default) { _ in
                    if option.kind == "trustedDevice" {
                        resume("trustedDevice")
                    } else {
                        resume("\(option.kind):\(option.id ?? "")")
                    }
                })
            }
            sheet.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in resume(nil) })
            guard let presenter = Self.topViewController() else {
                resume(nil)
                return
            }
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = presenter.view
                popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
                popover.permittedArrowDirections = []
            }
            presenter.present(sheet, animated: true)
        }
    }

    private static func rootViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
            ?? scenes.flatMap { $0.windows }.first
        return window?.rootViewController
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow }
            ?? scenes.flatMap { $0.windows }.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    func submitVerificationCode(_ code: String?) {
        verificationPrompt = nil
        verificationContinuation?.resume(returning: code)
        verificationContinuation = nil
    }

    /// Custom v22: sign out exactly as embedded Side / reset adi.pb
    /// does — drop adiPb + account credentials, keep certificate and
    /// header overrides. UI returns to the login form.
    func signOut() {
        LCSideSharedStore.keychainDelete(account: "adiPb")
        LCSideSharedStore.keychainDelete(account: "appleIDEmailAddress")
        LCSideSharedStore.keychainDelete(account: "appleIDPassword")
        LCSideSharedStore.keychainDelete(account: "appleIDAdsid")
        LCSideSharedStore.keychainDelete(account: "appleIDXcodeToken")
        UserDefaults.standard.set(false, forKey: Self.sessionExpiredKey)
        reload()
        statusMessage = "已退出登录，证书保留"
    }

    // MARK: Refresh (existing headless intent; shortcut flow untouched)

    func refreshAll() async {
        guard !refreshing else { return }
        refreshing = true
        refreshProgress = 0
        defer { refreshing = false }
        if #available(iOS 17.0, *) {
            let intent = RefreshAllAppsIntent()
            let observation = intent.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
                Task { @MainActor in self?.refreshProgress = progress.fractionCompleted }
            }
            defer { observation.invalidate() }
            do {
                _ = try await intent.perform()
                refreshProgress = 1
                UserDefaults.standard.set(false, forKey: Self.sessionExpiredKey)
                reload()
                // v31: signed-apps expiry must follow the refresh,
                // not stay at the pre-refresh snapshot.
                await fetchSignedApps()
                statusMessage = "刷新完成"
            } catch {
                let text = error.localizedDescription
                if text.localizedCaseInsensitiveContains("session has expired")
                    || text.localizedCaseInsensitiveContains("please log in") {
                    UserDefaults.standard.set(true, forKey: Self.sessionExpiredKey)
                    reload()
                    statusMessage = "会话已过期，请在上方重新登录"
                } else {
                    statusMessage = "刷新失败：\(text)"
                }
            }
        } else {
            statusMessage = "当前系统版本不支持无头刷新，请打开内嵌 SideStore 刷新"
        }
    }
}

// MARK: - Page

struct LCIntegratedSigningView: View {
    @StateObject private var model = LCIntegratedSigningModel()
    @State private var accountExpanded = false
    @State private var appIDsExpanded = false
    @State private var showResetAdi = false
    @State private var showSignOut = false
    @State private var keepHeadersOnReset = true
    @State private var showOverrideEditor = false
    @State private var loginEmail = ""
    @State private var loginPassword = ""
    @State private var verificationCode = ""
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            accountSection
            loginSection
            refreshSection
            signedAppsSection
            anisetteSection
            overrideSection
            healthSection
            fallbackSection
        }
        .navigationTitle("签名")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                model.reload()
                Task { await model.fetchSignedApps() }
                if loginEmail.isEmpty, let email = model.accountEmail {
                    loginEmail = email
                }
            }
        }
        .onAppear {
            model.reload()
            Task { await model.fetchSignedApps() }
            if loginEmail.isEmpty, let email = model.accountEmail {
                loginEmail = email
            }
        }
        .overlay(alignment: .top) {
            if let toast = model.toastMessage {
                Text(toast)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .shadow(radius: 6)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.toastMessage)
        .alert("验证码", isPresented: Binding(
            get: { model.verificationPrompt != nil },
            set: { if !$0 { model.submitVerificationCode(nil) } }
        )) {
            TextField("6 位验证码", text: $verificationCode)
                .keyboardType(.numberPad)
                .autocorrectionDisabled()
            Button("提交") {
                let code = verificationCode
                verificationCode = ""
                model.submitVerificationCode(code.isEmpty ? nil : code)
            }
            Button("取消", role: .cancel) {
                verificationCode = ""
                model.submitVerificationCode(nil)
            }
        } message: {
            Text(model.verificationPrompt ?? "")
        }
        .alert("退出登录？", isPresented: $showSignOut) {
            Button("退出登录", role: .destructive) {
                loginPassword = ""
                model.signOut()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会清除当前 Apple ID 登录会话（与内嵌 SideStore 同步退出），签名证书和覆盖项保留。")
        }
        .alert(isPresented: $showResetAdi) {
            Alert(
                title: Text("重置 adi.pb？"),
                message: Text("会退出当前 Apple ID 登录并清除 adi.pb，签名证书保留。\(keepHeadersOnReset ? "覆盖项保留。" : "覆盖项一并清空。")"),
                primaryButton: .destructive(Text("重置")) {
                    model.resetAdiPb(keepHeaders: keepHeadersOnReset)
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    private var accountSection: some View {
        Section {
            // Custom v30: collapsed by default — only the ID row;
            // arrow expands the detail rows below.
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { accountExpanded.toggle() }
            } label: {
                HStack {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.accountEmail ?? "未登录 / 读不到账号")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(accountSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let days = model.profile?.daysRemaining {
                        Text(model.profile?.isExpired == true ? "已过期" : "\(days) 天")
                            .font(.headline)
                            .foregroundStyle(days <= 1 ? .red : (days <= 3 ? .orange : .green))
                    }
                    Image(systemName: accountExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                }
            }
            if accountExpanded, let expiration = model.profile?.expirationDate {
                row("签名到期", expiration.formatted(date: .abbreviated, time: .shortened))
            }
            if accountExpanded, let team = model.profile?.teamName {
                row("Team", team)
            }
            if accountExpanded, let teamID = model.profile?.teamIdentifier {
                row("Team ID", teamID)
            }
            if accountExpanded {
                row("签名证书", model.hasCertificate ? "已保存（与内嵌 SideStore 共用）" : "未检测到")
                row("adi.pb", model.hasAdiPb ? "已保存" : "无")
                row("设备配对", model.pairingExists ? "配对文件已就绪" : "未检测到配对文件")
            }
        } header: {
            Text("账号")
        } footer: {
            Text("与内嵌 SideStore 共用同一账号和证书池，不会新建证书。")
        }
    }

    private var accountSubtitle: String {
        switch model.loginState {
        case .loggedIn:
            return "已登录（与内嵌 SideStore 同一账号）"
        case .expired:
            return "会话已过期，请在下方重新登录"
        case .loggedOut:
            return "可在下方宿主内登录，或打开内嵌 SideStore 登录"
        }
    }

    private var loginSection: some View {
        Section {
            if model.loginState == .loggedIn {
                // Custom v22: logged in — email read-only, no password
                // field, button becomes 退出登录.
                HStack {
                    Label(model.accountEmail ?? "", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("已登录")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Button(role: .destructive) {
                    showSignOut = true
                } label: {
                    Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } else {
                if model.loginState == .expired {
                    Label("会话已过期，重新登录即可刷新", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                TextField("Apple ID 邮箱", text: $loginEmail)
                    .keyboardType(.emailAddress)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                SecureField("密码", text: $loginPassword)
                // Custom v23: guaranteed fresh-login path first —
                // embedded Side UI always completes 2FA. Headless
                // login stays as the experimental/diagnostic path.
                Button {
                    loginPassword = ""
                    LCUtils.openSideStoreWithLoopbackCheck(autoRefreshAll: false)
                } label: {
                    Label("在内嵌 SideStore 登录（保底）", systemImage: "person.badge.key")
                }
                Button {
                    let email = loginEmail.trimmingCharacters(in: .whitespaces)
                    let password = loginPassword
                    loginPassword = ""
                    Task { await model.signIn(email: email, password: password) }
                } label: {
                    HStack {
                        Label(model.signingIn ? "宿主内登录中…" : "宿主内登录（实验）", systemImage: "bolt.horizontal")
                        Spacer()
                        if model.signingIn { ProgressView() }
                    }
                }
                .disabled(model.signingIn || loginEmail.isEmpty || loginPassword.isEmpty)
                if !model.loginLog.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("登录诊断")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        ForEach(Array(model.loginLog.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                if model.loginState == .expired {
                    Button(role: .destructive) {
                        showSignOut = true
                    } label: {
                        Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
            }
        } header: {
            Text("宿主内登录")
        } footer: {
            Text("全新登录请用保底按钮在内嵌 SideStore 界面完成；宿主内登录为实验路径，卡住时下方诊断日志会显示停在哪一步。与内嵌 SideStore 同一账号和证书池，不新建证书、不吊销现有证书。密码只在本机内传递，不记录。")
        }
    }

    private var refreshSection: some View {
        Section {
            Button {
                Task { await model.refreshAll() }
            } label: {
                HStack {
                    Label(model.refreshing ? "刷新中…" : "立即刷新签名", systemImage: "arrow.clockwise")
                    Spacer()
                    if model.refreshing {
                        Text(model.refreshProgress > 0
                             ? "\(Int(model.refreshProgress * 100))%"
                             : "处理中")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .disabled(model.refreshing)
            if model.refreshing {
                // Custom v25: full-width visible progress. Real
                // fraction when the pipeline reports it;
                // indeterminate animated bar while it is still 0
                // (previously a thin static line at 0%).
                if model.refreshProgress > 0 {
                    ProgressView(value: min(model.refreshProgress, 1))
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                } else {
                    TimelineView(.animation(minimumInterval: 0.05)) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: 1.2) / 1.2
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.25))
                                Capsule().fill(Color.accentColor)
                                    .frame(width: geo.size.width * 0.35)
                                    .offset(x: geo.size.width * (phase * 1.35 - 0.35))
                            }
                        }
                        .frame(height: 6)
                        .clipShape(Capsule())
                    }
                }
            }
            if let status = model.statusMessage {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let busy = model.busyMessage {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(busy).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("刷新")
        }
    }

    // Custom v30: which apps this ID has signed, mirroring
    // embedded SideStore 我的应用 （已激活 / 剩余 App ID / 查看 App ID).
    private var signedAppsSection: some View {
        Section {
            if !model.signedAppsLoaded {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在读取已签软件…").font(.caption).foregroundStyle(.secondary)
                }
            } else if let error = model.signedAppsError {
                Text("读取失败：\(error)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("重试") {
                    Task { await model.fetchSignedApps() }
                }
            } else if model.signedApps.isEmpty {
                Text("这个 ID 还没有签过软件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.signedApps) { app in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                            Text("\(app.bundleIdentifier) · v\(app.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if app.isActive {
                            Text(app.expiration < Date() ? "已过期" : "\(app.daysRemaining) 天")
                                .font(.caption.bold())
                                .foregroundStyle(app.daysRemaining <= 1 ? .red : (app.daysRemaining <= 3 ? .orange : .green))
                        } else {
                            Text("未激活")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let remaining = model.remainingAppIDs {
                row("剩余 App ID", "\(remaining) 个")
            }
            if !model.appIDItems.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { appIDsExpanded.toggle() }
                } label: {
                    HStack {
                        Text("查看 App ID（\(model.appIDItems.count)）")
                        Spacer()
                        Image(systemName: appIDsExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                    }
                }
                if appIDsExpanded {
                    ForEach(model.appIDItems) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.bundleIdentifier)
                                .font(.caption)
                            if let expiration = item.expiration {
                                Text("到期 \(expiration.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("已签软件")
        } footer: {
            Text("与内嵌 SideStore「我的应用」同一份数据。免费 ID 最多同时激活 3 个、每周 10 个 App ID。")
        }
    }

    private var anisetteSection: some View {
        Section {
            Toggle("设备端 Anisette", isOn: Binding(
                get: { model.onDeviceAnisette },
                set: { model.setOnDevice($0) }
            ))
            Toggle("自动轮换节点", isOn: Binding(
                get: { model.rotationEnabled },
                set: { model.setRotation($0) }
            ))
            .disabled(model.onDeviceAnisette)
            Menu {
                ForEach(model.servers) { server in
                    Button {
                        model.selectServer(server.address)
                    } label: {
                        if server.address == model.currentServerURL {
                            Label("\(server.name)\n\(server.address)", systemImage: "checkmark")
                        } else {
                            Text("\(server.name)\n\(server.address)")
                        }
                    }
                }
            } label: {
                HStack {
                    Text("节点").foregroundStyle(.primary)
                    Spacer()
                    Text(model.servers.first(where: { $0.address == model.currentServerURL })?.name ?? model.currentServerURL)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(model.onDeviceAnisette)
            Button {
                Task { await model.fetchServerCatalog() }
            } label: {
                HStack {
                    Label("同步节点目录", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if model.serversLoading { ProgressView() }
                }
            }
        } header: {
            Text("Anisette 节点")
        } footer: {
            Text("默认 jkcoxson（mac-ani.jkcoxson.com）。切换与开关写入内嵌 SideStore 共用存储，下次启动客人时生效。")
        }
    }

    private var overrideSection: some View {
        Section {
            Button {
                Task { await model.fetchRemoteClientInfo() }
            } label: {
                Label("远程服务器同步", systemImage: "icloud.and.arrow.down")
            }
            Button {
                model.saveFetchedAsOverride()
            } label: {
                Label("另存为覆盖项", systemImage: "square.and.arrow.down.on.square")
            }
            DisclosureGroup("查看 / 编辑覆盖项", isExpanded: $showOverrideEditor) {
                ForEach(LCIntegratedSigningModel.overrideKeys, id: \.defaultsKey) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(entry.label, text: Binding(
                            get: { model.overrideFields[entry.defaultsKey] ?? "" },
                            set: { model.overrideFields[entry.defaultsKey] = $0 }
                        ))
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    }
                }
                Button("保存覆盖项") { model.saveOverride() }
                Button("清空覆盖项", role: .destructive) { model.clearOverride() }
            }
            DisclosureGroup("远程服务器返回内容") {
                Text(model.serverHeadersJSON)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
            }
            Toggle("重置时保留覆盖项（Keep header customizations）", isOn: $keepHeadersOnReset)
            Button(role: .destructive) {
                showResetAdi = true
            } label: {
                Label("重置 adi.pb", systemImage: "arrow.counterclockwise.circle")
            }
        } header: {
            Text("Anisette 客户端配置覆盖")
        } footer: {
            Text("503 修复流程：关设备端 Anisette → 选 jkcoxson 节点 → 远程服务器同步 → 另存为覆盖项 → 勾保留覆盖项重置 adi.pb → 重新登录。")
        }
    }

    private var healthSection: some View {
        Section {
            Button {
                Task { await model.runHealthCheck() }
            } label: {
                HStack {
                    Label("服务链路体检", systemImage: "stethoscope")
                    Spacer()
                    if model.healthRunning { ProgressView() }
                }
            }
            .disabled(model.healthRunning)
            if let value = model.healthLoopback { row("本机回环 10.7.0.1", value) }
            if let value = model.healthAnisette { row("Anisette 节点", value) }
            if let value = model.healthApple { row("Apple 登录服务", value) }
        } header: {
            Text("体检")
        }
    }

    private var fallbackSection: some View {
        Section {
            Button {
                LCUtils.openSideStoreWithLoopbackCheck(autoRefreshAll: false)
            } label: {
                Label("打开内嵌 SideStore（登录 / 救急）", systemImage: "wrench.and.screwdriver")
            }
        } footer: {
            Text("内嵌 SideStore 保留不删，登录或刷新出问题时走这里救急。")
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
    }
}
