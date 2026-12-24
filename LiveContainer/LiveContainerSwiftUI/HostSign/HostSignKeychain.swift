//
//  HostSignKeychain.swift
//  LiveContainerSwiftUI / HostSign
//
//  Keychain storage for host ID signing. Rules (standing, from
//  the integrated-signing work): the Apple ID password is NEVER
//  stored anywhere; the GrandSlam session ticket, per-node
//  adi.pb and the signing certificate (p12) live only here,
//  ThisDeviceOnly, never in defaults/logs/uploads.
//
//  Service is the host bundle ID, matching how the embedded
//  SideStore guest's items were found (Bundle.main.bundleIdentifier
//  inside the guest was the host ID). Account names are prefixed
//  "hostSign." so they cannot collide with the guest's legacy
//  appleIDEmailAddress / adiPb / signingCertificate items, which
//  are deliberately NOT read or reused: dropping the guest means
//  a fresh host identity, and silently adopting the guest's
//  adi.pb (provisioned for a different identifier) breaks
//  Anisette in ways that look like node failures.
//

import Foundation
import Security

enum HostSignKeychain {
    static var service: String {
        Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
    }

    // MARK: Account names

    enum Account {
        static let email = "hostSign.appleIDEmail"
        /// JSON-encoded SideSign AuthSession (account + GrandSlam
        /// dsid/authToken + last anisette snapshot). The anisette
        /// snapshot inside is stale by definition; the engine
        /// always replaces it with fresh data before a portal
        /// call and only relies on dsid + authToken surviving.
        static let session = "hostSign.grandSlamSession"
        static let teamIdentifier = "hostSign.teamIdentifier"
        /// p12 (cert + private key) for the host signing cert.
        /// Exported with no password; Keychain is the protection.
        static let certificateP12 = "hostSign.signingCertificateP12"
        static let certificateSerial = "hostSign.signingCertificateSerial"

        /// Per-node Anisette identity. adi.pb is provisioned for
        /// one (node, identifier) pair; reusing another node's
        /// blob yields GetHeadersError, so each node gets its own
        /// identifier UUID + blob.
        static func anisetteIdentifier(nodeAddress: String) -> String {
            "hostSign.anisetteIdentifier.\(nodeAddress)"
        }
        static func adiPb(nodeAddress: String) -> String {
            "hostSign.adiPb.\(nodeAddress)"
        }
    }

    // MARK: Primitive get/set/delete

    static func data(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            // Never iCloud-synced: adi.pb / GS ticket are
            // device-bound identities.
            kSecAttrSynchronizable as String: false,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else {
            return nil
        }
        return item as? Data
    }

    static func string(account: String) -> String? {
        data(account: account).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func exists(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrSynchronizable as String: false,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func set(_ data: Data, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = query
        for (key, value) in attributes { add[key] = value }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func setString(_ value: String, account: String) -> Bool {
        set(Data(value.utf8), account: account)
    }

    @discardableResult
    static func delete(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    // MARK: Typed accessors

    static var email: String? { string(account: Account.email) }
    static var hasSession: Bool { exists(account: Account.session) }
    static var teamIdentifier: String? { string(account: Account.teamIdentifier) }
    static var certificateP12: Data? { data(account: Account.certificateP12) }
    static var certificateSerial: String? { string(account: Account.certificateSerial) }

    static func saveSessionData(_ data: Data, email: String, teamIdentifier: String?) {
        set(data, account: Account.session)
        setString(email, account: Account.email)
        if let teamIdentifier {
            setString(teamIdentifier, account: Account.teamIdentifier)
        }
    }

    static func saveCertificate(p12: Data, serial: String) {
        set(p12, account: Account.certificateP12)
        setString(serial, account: Account.certificateSerial)
    }

    /// Stable per-node Anisette identifier, created on first use.
    static func anisetteIdentifier(nodeAddress: String) -> UUID {
        let account = Account.anisetteIdentifier(nodeAddress: nodeAddress)
        if let raw = string(account: account), let uuid = UUID(uuidString: raw) {
            return uuid
        }
        let uuid = UUID()
        setString(uuid.uuidString, account: account)
        return uuid
    }

    static func adiPb(nodeAddress: String) -> Data? {
        data(account: Account.adiPb(nodeAddress: nodeAddress))
    }

    static func saveAdiPb(_ blob: Data, nodeAddress: String) {
        guard !blob.isEmpty else { return }
        set(blob, account: Account.adiPb(nodeAddress: nodeAddress))
    }

    static func hasAdiPb(nodeAddress: String) -> Bool {
        exists(account: Account.adiPb(nodeAddress: nodeAddress))
    }

    /// Sign out: drop session + email. Certificate and per-node
    /// adi.pb are kept (same policy as embedded Side sign-out:
    /// certificate pool untouched, re-login reuses adi.pb).
    static func signOut() {
        delete(account: Account.session)
        delete(account: Account.email)
    }

    /// Reset adi.pb for one node (or all seeded nodes): next
    /// fetch re-provisions from scratch. Also signs out, because
    /// the GS ticket was minted against the old identity.
    static func resetAdiPb(nodeAddress: String?, signOut shouldSignOut: Bool = true) {
        if let nodeAddress {
            delete(account: Account.adiPb(nodeAddress: nodeAddress))
            delete(account: Account.anisetteIdentifier(nodeAddress: nodeAddress))
        } else {
            for node in HostAnisetteNode.seeded {
                delete(account: Account.adiPb(nodeAddress: node.address))
                delete(account: Account.anisetteIdentifier(nodeAddress: node.address))
            }
        }
        // The Anisette layer's self-heal re-provision passes
        // false: a rejected adi.pb must not kill a live GS
        // session mid-refresh.
        if shouldSignOut { signOut() }
    }
}
