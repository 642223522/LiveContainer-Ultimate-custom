//
//  HostSigningClient.swift
//  LiveContainerSwiftUI / HostSign
//
//  Facade mirroring the existing embedded-SideStore call sites
//  one-for-one, so V20 integration is a call-site swap, not a
//  rewrite:
//
//    LCHeadlessSignInClient.signIn(email:password:
//        verificationCode:twoFactorMethod:progress:)
//      -> HostSigningClient.signIn(...)   [same signature]
//    LCSideStoreAppsClient.installIPA(fileName:
//        extensionChoice:progress:) -> Bool
//      -> HostSigningClient.installIPA(...) [same signature]
//    LCSideStoreAppsClient.fetchSignedAppsJSON() -> String
//      -> HostSigningClient.fetchSignedAppsJSON()
//    LCSideStoreAppsClient.setAnisetteURL(_:) -> String
//      -> HostSigningClient.setAnisetteURL(_:)
//
//  Plus host-only operations the guest facade never exposed:
//  refreshAll / refreshProfiles / signOut / node probing /
//  certificate-conflict recovery. certSign (p12) is NOT here:
//  it stays on its existing path and is out of scope for V20
//  host ID signing.
//

import Foundation

public enum HostSigningClient {
    private static var engine: HostSignEngine { .shared }

    // MARK: Mirrored signatures (drop-in replacements)

    /// Mirror of LCHeadlessSignInClient.signIn. Password is used
    /// transiently for GrandSlam SRP and never stored; the GS
    /// ticket lands in Keychain for silent refresh.
    public static func signIn(email: String,
                              password: String,
                              verificationCode: @escaping (String) async -> String?,
                              twoFactorMethod: @escaping (String) async -> String?,
                              progress: @escaping (String) -> Void = { _ in }) async throws {
        try await engine.signIn(
            email: email, password: password,
            handlers: HostVerificationHandlers(verificationCode: verificationCode,
                                               twoFactorMethod: twoFactorMethod),
            progress: progress)
    }

    /// Mirror of LCSideStoreAppsClient.fetchSignedAppsJSON.
    /// Same JSON shape (apps/remainingAppIDs/appIDs/
    /// menuAnisetteURL).
    public static func fetchSignedAppsJSON() async throws -> String {
        try await engine.fetchSignedAppsJSON()
    }

    /// Mirror of LCSideStoreAppsClient.installIPA. File must
    /// already sit in Documents/SideStore/Documents/
    /// LCInstallInbox (host copies it there, unchanged).
    /// extensionChoice: "" / "use-main-profile" / "keep-all" /
    /// "remove-all". Returns true when submitted to the system
    /// (OTA popup presented; self-overwrite completes after
    /// this app exits).
    @discardableResult
    public static func installIPA(fileName: String,
                                  extensionChoice: String = "",
                                  progress: @escaping (Double) -> Void = { _ in }) async throws -> Bool {
        try await engine.installIPA(
            fileName: fileName,
            extensionChoice: HostExtensionChoice(raw: extensionChoice),
            fraction: progress)
    }

    /// Mirror of LCSideStoreAppsClient.setAnisetteURL. Persists
    /// the selection host-side and returns the effective value.
    public static func setAnisetteURL(_ url: String) async throws -> String {
        try engine.anisette.setCurrentAddress(url)
    }

    // MARK: Host-only operations

    /// Refresh every retained app (fresh profile + re-sign +
    /// OTA install popup per app). Throws .sessionExpired when
    /// the GS ticket has died and a re-login is needed.
    public static func refreshAll(progress: @escaping (String) -> Void = { _ in },
                                  fraction: @escaping (Double) -> Void = { _ in }) async throws {
        try await engine.refreshAll(progress: progress, fraction: fraction)
    }

    /// Re-sign with fresh profiles without installing.
    @discardableResult
    public static func refreshProfiles(progress: @escaping (String) -> Void = { _ in },
                                       fraction: @escaping (Double) -> Void = { _ in }) async throws -> [HostSignedAppRecord] {
        try await engine.refreshProfiles(progress: progress, fraction: fraction)
    }

    /// Sign an IPA at an arbitrary URL (not just the inbox) and
    /// retain it for refresh. Returns the signed IPA URL.
    @discardableResult
    public static func signIPA(at ipaURL: URL,
                               extensionChoice: String = "",
                               progress: @escaping (String) -> Void = { _ in }) async throws -> URL {
        try await engine.signIPA(at: ipaURL,
                                 extensionChoice: HostExtensionChoice(raw: extensionChoice),
                                 progress: progress).signedIPAURL
    }

    public static var isLoggedIn: Bool { engine.isLoggedIn }
    public static var accountEmail: String? { engine.accountEmail }
    public static var currentAnisetteURL: String { engine.anisette.currentAddress }
    public static var anisetteNodes: [HostAnisetteNode] { engine.anisette.nodes }

    public static func probeAnisetteNodes() async -> [String: HostAnisetteHealth] {
        await engine.anisette.probeAll()
    }

    /// Drop the GS session; certificate + adi.pb kept.
    public static func signOut() {
        engine.signOut()
    }

    /// Reset adi.pb (one node, or all seeded when nil) and sign
    /// out. Certificate kept.
    public static func resetAdiPb(nodeAddress: String? = nil) {
        HostSignKeychain.resetAdiPb(nodeAddress: nodeAddress)
    }

    public static func hasAdiPb(nodeAddress: String) -> Bool {
        HostSignKeychain.hasAdiPb(nodeAddress: nodeAddress)
    }

    /// User-confirmed recovery from certificateConflict:
    /// revokes all team certificates and creates a fresh one.
    /// Apps signed with the old certificate stop launching
    /// until re-signed -- prompt must say so.
    public static func revokeAllCertificatesAndRecreate(progress: @escaping (String) -> Void = { _ in }) async throws {
        try await engine.revokeAllCertificatesAndRecreate(progress: progress)
    }
}
