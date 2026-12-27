// GnoixHostShims.swift — 缝合怪 V52
// Gnoix AutoSign 整搬的宿主支撑 shim（AGPL-3.0）：证书存储
// 对齐咱们免 JIT 存储（App Group LCCertificateData +
// LCCertificatePassword），函数口径照 GnoixContainerManager。
import Foundation
import SwiftUI
import Combine
import CryptoKit
import GnoixPluginKit

public enum MarketInstallDestination: String, Codable, CaseIterable {
    case sandbox = "sandbox"
    case springboard = "springboard"
    public var title: String { self == .sandbox ? "沙盒容器" : "桌面应用" }
    public var badge: String {
        self == .sandbox ? "免 JIT · 0 桌面名额" : "写入系统主屏幕"
    }
}

public struct MarketAppIconView: View {
    public let url: URL?
    public let size: CGFloat
    public let cornerRadius: CGFloat
    public init(url: URL?, size: CGFloat, cornerRadius: CGFloat) {
        self.url = url; self.size = size; self.cornerRadius = cornerRadius
    }
    public var body: some View {
        Group {
            if let url, let data = try? Data(contentsOf: url),
               let image = UIImage(data: data) {
                Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "app.fill").resizable().aspectRatio(contentMode: .fit)
                    .foregroundColor(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

public final class GnoixContainerManager: ObservableObject {
    public static let shared = GnoixContainerManager()
    private init() {}

    private static var defaults: UserDefaults { LCUtils.appGroupUserDefault }
    private static let passwordKey = "LCCertificatePassword"
    private static let dataKey = "LCCertificateData"
    private static let prevDataKey = "LCCertificateDataPrev"
    private static let prevPasswordKey = "LCCertificatePasswordPrev"

    nonisolated public static func invalidateDiagnosisCache() {}

    nonisolated public static func loadJITLessCertificatePassword() -> String {
        defaults.string(forKey: passwordKey) ?? ""
    }

    nonisolated public static func getOrCreateRandomJITLessPassword() -> String {
        let existing = loadJITLessCertificatePassword()
        if !existing.isEmpty { return existing }
        let password = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        defaults.set(password, forKey: passwordKey)
        return password
    }

    nonisolated public static func syncJITLessCertificatePasswordToKeychain(_ password: String) {
        defaults.set(password, forKey: passwordKey)
    }

    nonisolated public static func updateJITLessCertificateKeychainMirror(p12Data: Data) {
        defaults.set(p12Data, forKey: dataKey)
    }

    nonisolated public static func backupCurrentCertificateToPrevSlot() {
        if let data = defaults.data(forKey: dataKey) {
            defaults.set(data, forKey: prevDataKey)
            defaults.set(loadJITLessCertificatePassword(), forKey: prevPasswordKey)
        }
    }

    nonisolated public static func loadPreviousCertificate() -> (p12Data: Data, password: String)? {
        guard let data = defaults.data(forKey: prevDataKey) else { return nil }
        return (data, defaults.string(forKey: prevPasswordKey) ?? "")
    }

    nonisolated public static func ensureMainCertificateStoreHealed() {
        if defaults.data(forKey: dataKey) == nil,
           let prev = loadPreviousCertificate() {
            defaults.set(prev.p12Data, forKey: dataKey)
            defaults.set(prev.password, forKey: passwordKey)
        }
    }

    nonisolated public static func searchKeychainForSigningCertificate() -> (p12Data: Data, password: String)? {
        guard let data = defaults.data(forKey: dataKey) else { return nil }
        return (data, loadJITLessCertificatePassword())
    }

    public func saveJITLessCertificate(p12Data: Data, password: String) {
        guard p12Data.count >= 500, p12Data.first == 0x30 else { return }
        Self.backupCurrentCertificateToPrevSlot()
        var effectiveData = p12Data
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password]
        if SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items) == -26275,
           let legacy = try? ZSignBridge.convertToLegacyP12Data(p12Data, password: password) {
            effectiveData = legacy
        }
        Self.defaults.set(effectiveData, forKey: Self.dataKey)
        Self.defaults.set(password, forKey: Self.passwordKey)
        objectWillChange.send()
    }

    public func invalidateAllContainerSignatures(force: Bool = false) {}

    public func removeCertificateCopiesMatchingCustomCertificate(
        sha1: String?, teamID: String?, passwordUsed: String) {
        guard let data = Self.defaults.data(forKey: Self.dataKey) else { return }
        let info = Self.getP12CertificateInfo(
            p12Data: data, password: Self.loadJITLessCertificatePassword())
        let shaMatches = sha1 == nil || info.certSHA1?.lowercased() == sha1?.lowercased()
        let teamMatches = teamID == nil || info.teamId == teamID
        if shaMatches && teamMatches {
            Self.defaults.removeObject(forKey: Self.dataKey)
            Self.defaults.removeObject(forKey: Self.passwordKey)
        }
    }

    nonisolated public static func getHostProvisioningProfileInfo()
        -> (teamId: String?, certNames: [String], certSHA1s: Set<String>) {
        guard let plist = LCHostSignManager.hostProvisionPlist() else {
            return (nil, [], [])
        }
        let team = (plist["TeamIdentifier"] as? [String])?.first
        var names: [String] = []
        var sha1s: Set<String> = []
        for data in plist["DeveloperCertificates"] as? [Data] ?? [] {
            if let cert = SecCertificateCreateWithData(nil, data as CFData) {
                if let name = SecCertificateCopySubjectSummary(cert) as String? {
                    names.append(name)
                }
            }
            sha1s.insert(Insecure.SHA1.hash(data: data)
                .map { String(format: "%02x", $0) }.joined())
        }
        return (team, names, sha1s)
    }

    nonisolated public static func getP12CertificateInfo(
        p12Data: Data, password: String)
        -> (teamId: String?, certName: String?, certSHA1: String?) {
        var effectiveData = p12Data
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password]
        var status = SecPKCS12Import(
            effectiveData as CFData, options as CFDictionary, &items)
        if status == -26275,
           let legacy = try? ZSignBridge.convertToLegacyP12Data(
               effectiveData, password: password) {
            effectiveData = legacy
            status = SecPKCS12Import(
                legacy as CFData, options as CFDictionary, &items)
        }
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first else {
            if let team = ZSignBridge.getTeamId(fromP12Data: p12Data, password: password) {
                return (team, "Apple Development (\(team))",
                        ZSignBridge.getCertSHA1(fromP12Data: p12Data, password: password)?.lowercased())
            }
            return (nil, nil, nil)
        }
        var secCert: SecCertificate?
        if let identity = first[kSecImportItemIdentity as String] {
            SecIdentityCopyCertificate(identity as! SecIdentity, &secCert)
        } else if let chain = first[kSecImportItemCertChain as String] as? [SecCertificate] {
            secCert = chain.first
        }
        guard let cert = secCert else {
            let team = ZSignBridge.getTeamId(fromP12Data: p12Data, password: password)
            return (team, team.map { "Apple Development (\($0))" },
                    ZSignBridge.getCertSHA1(fromP12Data: p12Data, password: password)?.lowercased())
        }
        let certData = SecCertificateCopyData(cert) as Data
        let sha1 = Insecure.SHA1.hash(data: certData)
            .map { String(format: "%02x", $0) }.joined()
        let team = extractTeamID(fromCertData: certData)
            ?? ZSignBridge.getTeamId(fromP12Data: p12Data, password: password)
        return (team, SecCertificateCopySubjectSummary(cert) as String?, sha1)
    }

    nonisolated public static func extractTeamID(fromCertData certData: Data) -> String? {
        let ouOID = Data([0x55, 0x04, 0x0B])
        var searchPos = 0
        while searchPos < certData.count {
            guard let range = certData.range(
                of: ouOID, options: [], in: searchPos..<certData.count) else { break }
            let next = range.upperBound
            if next + 2 <= certData.count {
                let tag = certData[next]
                let length = Int(certData[next + 1])
                if (tag == 0x0C || tag == 0x13), length == 10,
                   next + 2 + length <= certData.count {
                    let sub = certData.subdata(in: (next + 2)..<(next + 2 + length))
                    if let str = String(data: sub, encoding: .utf8),
                       str.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil {
                        return str
                    }
                }
            }
            searchPos = range.upperBound
        }
        return nil
    }

    public enum SingleTaskJITScriptMode: String {
        case automatic, enabled, disabled
    }
    public static var singleTaskJITScriptMode: SingleTaskJITScriptMode {
        get {
            SingleTaskJITScriptMode(
                rawValue: UserDefaults.standard.string(
                    forKey: "GnoixSingleTaskJITScriptMode") ?? "") ?? .automatic
        }
        set {
            UserDefaults.standard.set(
                newValue.rawValue, forKey: "GnoixSingleTaskJITScriptMode")
        }
    }
}
