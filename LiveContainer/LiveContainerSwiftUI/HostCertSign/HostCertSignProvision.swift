//
//  HostCertSignProvision.swift
//  LiveContainerSwiftUI
//
//  缝合怪 V20: provisioning-profile parsing, validation, and
//  entitlements derivation for HostCertSignEngine. This is the
//  host equivalent of what the guest facade got from
//  ALTProvisioningProfile + SideSign (see
//  SideStorePatches/sidestore-6c257acf-certsign.patch):
//  ALTTeam(identifier: profile.teamIdentifier, ...) plus a
//  signer that merges custom entitlements only for keys the
//  profile authorizes.
//
//  Scope, honestly: parse() extracts the plist embedded in the
//  CMS blob the same way LCCertSignProvision.parse does for
//  display. It does NOT verify the CMS signature, so a forged
//  or edited .mobileprovision parses here and is only rejected
//  later by the system at install time. validate() only
//  produces warnings (its signature cannot throw); a bad p12
//  password or an expired certificate still fails later in
//  SecuritySigner. derivedEntitlements() computes the
//  entitlements a bundle-level signer must apply; the current
//  SecuritySigner API cannot receive them (see README.md in
//  this folder), so today they are derived, reported in the
//  result warnings, and not written into any signature.
//
//  The certificate password is used once to open the p12
//  through LCCertWrapper and is never logged or stored here.
//

import Foundation

enum HostCertSignProvision {

    // MARK: - Profile

    struct Profile {
        var name: String
        var teamName: String
        /// TeamIdentifier[0], falling back to the entitlements
        /// team-identifier, then to the application-identifier
        /// prefix. Empty only if the plist carries none of them.
        var teamIdentifier: String
        var uuid: String
        var appIDName: String
        var creationDate: Date?
        var expirationDate: Date?
        var platform: [String]
        /// Entitlements dict exactly as authorized by the
        /// profile, wildcards unresolved.
        var entitlements: [String: Any]
        /// Entitlements["application-identifier"], e.g.
        /// "TEAMID.com.example.app" or "TEAMID.*".
        var applicationIdentifier: String?
        /// applicationIdentifier after the first dot, e.g.
        /// "com.example.app" or "*". Empty when absent.
        var bundleIDPattern: String
        var provisionedDevices: [String]
        var provisionsAllDevices: Bool

        var isWildcard: Bool { bundleIDPattern.contains("*") }
    }

    /// Parses a .mobileprovision (CMS-signed plist). Returns
    /// nil when no plist can be extracted or it has no
    /// Entitlements dict, which is what makes the engine fail
    /// with 描述文件解析失败 instead of signing blind.
    static func parse(_ data: Data) -> Profile? {
        // CMS-signed plist: the XML plist sits inside the blob.
        // Same extraction as LCCertSignProvision.parse; a bare
        // plist (already extracted) is accepted too.
        let plistData: Data
        if let start = data.range(of: Data("<?xml".utf8)),
           let end = data.range(of: Data("</plist>".utf8)),
           start.lowerBound < end.upperBound {
            plistData = data[start.lowerBound..<end.upperBound]
        } else {
            plistData = data
        }
        guard let object = try? PropertyListSerialization.propertyList(
                from: plistData, options: [], format: nil),
              let dict = object as? [String: Any],
              let entitlements = dict["Entitlements"] as? [String: Any] else {
            return nil
        }
        let applicationIdentifier =
            entitlements["application-identifier"] as? String
        var bundleIDPattern = ""
        var appIDTeam = ""
        if let applicationIdentifier,
           let dot = applicationIdentifier.firstIndex(of: ".") {
            appIDTeam = String(applicationIdentifier[..<dot])
            bundleIDPattern = String(
                applicationIdentifier[applicationIdentifier.index(after: dot)...])
        }
        let teamIdentifier = (dict["TeamIdentifier"] as? [String])?.first
            ?? entitlements["com.apple.developer.team-identifier"] as? String
            ?? appIDTeam
        return Profile(
            name: dict["Name"] as? String ?? "",
            teamName: dict["TeamName"] as? String ?? "",
            teamIdentifier: teamIdentifier,
            uuid: dict["UUID"] as? String ?? "",
            appIDName: dict["AppIDName"] as? String ?? "",
            creationDate: dict["CreationDate"] as? Date,
            expirationDate: dict["ExpirationDate"] as? Date,
            platform: dict["Platform"] as? [String] ?? [],
            entitlements: entitlements,
            applicationIdentifier: applicationIdentifier,
            bundleIDPattern: bundleIDPattern,
            provisionedDevices: dict["ProvisionedDevices"] as? [String] ?? [],
            provisionsAllDevices: dict["ProvisionsAllDevices"] as? Bool ?? false)
    }

    // MARK: - Validation (warnings only)

    /// Cross-checks profile, final bundle ID, and p12
    /// certificate (organizational unit = team ID, expiry).
    /// Never throws and never blocks signing by itself: every
    /// problem found is a warning string for the result JSON,
    /// matching how the guest surfaced signer errors only at
    /// sign/install time. An empty result means nothing looked
    /// wrong, not that install is guaranteed.
    static func validate(profile: Profile,
                         bundleID: String,
                         p12Data: Data,
                         password: String) -> [String] {
        var warnings: [String] = []
        let now = Date()

        if profile.teamIdentifier.isEmpty {
            warnings.append("描述文件里没有团队 ID（TeamIdentifier），签名可能被系统拒绝")
        }
        if let expiration = profile.expirationDate {
            if expiration <= now {
                warnings.append("描述文件已过期（\(dateText(expiration))），装到桌面会被系统拒绝")
            } else if expiration.timeIntervalSince(now) < 7 * 24 * 3600 {
                warnings.append("描述文件即将过期（\(dateText(expiration))）")
            }
        }
        if !profile.platform.isEmpty,
           !profile.platform.contains(where: { $0.caseInsensitiveCompare("iOS") == .orderedSame }) {
            warnings.append("描述文件平台是 \(profile.platform.joined(separator: "、"))，不含 iOS")
        }
        if bundleID.isEmpty {
            warnings.append("最终 Bundle ID 为空，无法核对描述文件")
        } else if profile.bundleIDPattern.isEmpty {
            warnings.append("描述文件没有 application-identifier，无法核对 Bundle ID")
        } else if !matches(bundleID: bundleID, pattern: profile.bundleIDPattern) {
            warnings.append(
                "Bundle ID「\(bundleID)」不在描述文件授权范围「\(profile.bundleIDPattern)」内，"
                + "装到桌面会被系统拒绝；请改 Bundle ID 或换描述文件")
        }
        if !profile.provisionsAllDevices, !profile.provisionedDevices.isEmpty {
            warnings.append(
                "描述文件限定 \(profile.provisionedDevices.count) 台设备（开发/内测型），"
                + "不在名单内的设备装不上")
        }
        if profile.entitlements["get-task-allow"] as? Bool == true {
            warnings.append("描述文件 get-task-allow 为 true（开发型），桌面安装可能被拒绝")
        }

        // Certificate OU / expiry through the existing host
        // wrapper (codesign/CodeSigner.h). The password is
        // used here once and never logged or stored.
        do {
            let certificate = try LCCertWrapper.certificate(
                withPKCS12Data: p12Data, password: password)
            if let unit = certificate.organizationalUnit, !unit.isEmpty {
                if !profile.teamIdentifier.isEmpty, unit != profile.teamIdentifier {
                    warnings.append(
                        "证书团队 ID（OU=\(unit)）与描述文件团队 ID"
                        + "（\(profile.teamIdentifier)）不一致，签名装到桌面会被系统拒绝")
                }
            } else {
                warnings.append("证书里读不到团队 ID（OU），无法核对是否与描述文件同团队")
            }
            let certExpiry = certificate.notValidAfter
            if certExpiry <= now {
                warnings.append("证书已过期（\(dateText(certExpiry))），签名装到桌面会被系统拒绝")
            } else if certExpiry.timeIntervalSince(now) < 7 * 24 * 3600 {
                warnings.append("证书即将过期（\(dateText(certExpiry))）")
            }
        } catch {
            warnings.append("p12 解析失败，密码可能不对：\(error.localizedDescription)")
        }
        return warnings
    }

    /// Wildcard match for a profile bundle-ID pattern:
    /// "*" matches everything, "com.example.*" matches
    /// "com.example.<anything non-empty>" but not
    /// "com.example" itself (Apple wildcard semantics), a
    /// pattern without "*" must match exactly. A "*" anywhere
    /// else falls back to prefix/suffix matching.
    static func matches(bundleID: String, pattern: String) -> Bool {
        if pattern == "*" { return !bundleID.isEmpty }
        guard pattern.contains("*") else { return bundleID == pattern }
        if pattern.hasSuffix(".*") {
            let prefix = String(pattern.dropLast(1))  // keeps the dot
            return bundleID.hasPrefix(prefix) && bundleID.count > prefix.count
        }
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false)
        guard let first = parts.first, let last = parts.last else { return false }
        return bundleID.hasPrefix(first) && bundleID.hasSuffix(last)
            && bundleID.count >= first.count + last.count
    }

    // MARK: - Original entitlements

    /// Entitlements from the executable's existing code
    /// signature, read through the host's existing
    /// getExecutableEntitlementXML (LiveContainer/
    /// LCMachOUtils.h, already visible to Swift through
    /// LCUtils.h in the bridging header). Read-only: nothing
    /// is written back to the Mach-O. Returns nil when there
    /// is no signature, no entitlements blob, or it does not
    /// parse. For a fat binary this is the last slice the
    /// host parser visits, same as the JIT-less diagnose view.
    static func originalEntitlements(executableURL: URL) -> [String: Any]? {
        guard let xml = getExecutableEntitlementXML(executableURL.path),
              let data = xml.data(using: .utf8),
              let object = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil),
              let dict = object as? [String: Any], !dict.isEmpty else {
            return nil
        }
        return dict
    }

    // MARK: - Derived entitlements

    /// Memory entitlements kept from the original signature
    /// (or a custom plist) even when the profile does not
    /// authorize them. The guest signer preserved these so
    /// container/JIT-less loading keeps its memory ceiling;
    /// a desktop install may reject unauthorized keys, which
    /// is one more reason desktop output is unverified until
    /// a bundle-level signer decides per install target.
    static let preservedMemoryKeys: Set<String> = [
        "com.apple.developer.kernel.increased-memory-limit",
        "com.apple.developer.kernel.extended-virtual-addressing",
        "com.apple.developer.increased-memory-limit",
        "com.apple.developer.extended-virtual-addressing",
    ]

    /// Entitlements a bundle-level signer must apply for
    /// `bundleID` under `profile`:
    ///
    /// 1. Start from the profile's authorized entitlements,
    ///    resolving wildcards: application-identifier becomes
    ///    "<team>.<bundleID>", keychain-access-groups and
    ///    application-groups entries have their "*" resolved
    ///    against the bundle ID (see resolvedGroup).
    /// 2. Original entitlements are filtered against the
    ///    profile: keys the profile does not authorize are
    ///    dropped, except preservedMemoryKeys. For keys both
    ///    sides carry, the profile value wins (e.g.
    ///    aps-environment must be the profile's, not the
    ///    original development value).
    /// 3. The custom entitlements plist (project
    ///    entitlementsFile text, passed through options as
    ///    entitlementsPlist) is merged last, again only for
    ///    keys the profile authorizes or preservedMemoryKeys;
    ///    unauthorized custom keys are dropped silently
    ///    because this API has no warning channel, exactly
    ///    like the guest's SideSign merge. An unparseable
    ///    custom plist is ignored.
    /// 4. application-identifier and team-identifier are
    ///    forced to the resolved values after the merge, so
    ///    neither the original nor a custom plist can point
    ///    the signature at another team or bundle ID. When
    ///    the profile is exact (non-wildcard) and bundleID
    ///    differs, validate() has already warned; the
    ///    derived value still follows bundleID, so install
    ///    failure stays honest instead of silently renaming.
    static func derivedEntitlements(profile: Profile,
                                    bundleID: String,
                                    original: [String: Any],
                                    customPlist: String?) -> [String: Any] {
        var derived = profile.entitlements

        // Original: filter against the profile, keep memory
        // keys, never override an authorized profile value.
        for (key, value) in original {
            if preservedMemoryKeys.contains(key) {
                if derived[key] == nil { derived[key] = value }
            }
            // Keys the profile authorizes keep the profile
            // value; keys it does not are dropped. Either way
            // the original value is not copied here.
        }

        // Custom plist: merge only authorized / memory keys.
        if let customPlist, !customPlist.isEmpty,
           let data = customPlist.data(using: .utf8),
           let object = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil),
           let custom = object as? [String: Any] {
            for (key, value) in custom
            where profile.entitlements[key] != nil
                || preservedMemoryKeys.contains(key) {
                derived[key] = value
            }
        }

        // Resolve wildcards in group lists, whichever side
        // (profile or custom) the final value came from.
        if let groups = derived["keychain-access-groups"] as? [String] {
            derived["keychain-access-groups"] = groups.map {
                resolvedGroup($0, profile: profile, bundleID: bundleID)
            }
        }
        if let groups = derived["com.apple.security.application-groups"] as? [String] {
            derived["com.apple.security.application-groups"] = groups.map {
                resolvedGroup($0, profile: profile, bundleID: bundleID)
            }
        }

        // Forced identity, after every merge.
        if !profile.teamIdentifier.isEmpty {
            derived["com.apple.developer.team-identifier"] = profile.teamIdentifier
            if !bundleID.isEmpty {
                derived["application-identifier"] =
                    "\(profile.teamIdentifier).\(bundleID)"
            }
        }
        return derived
    }

    /// Resolves one keychain / app-group entry against the
    /// final bundle ID. Entries without "*" pass through
    /// unchanged. "<team>.*" and "<team>.com.example.*"
    /// (the wildcard forms profiles actually carry) resolve
    /// to "<team>.<bundleID>" when the bundle ID is inside
    /// the pattern, because the group must name this app, not
    /// "<team>.com.example.<full bundle ID>". Any other "*"
    /// is replaced by the bundle ID verbatim.
    static func resolvedGroup(_ group: String,
                              profile: Profile,
                              bundleID: String) -> String {
        guard group.contains("*"), !bundleID.isEmpty else { return group }
        let teamPrefix = profile.teamIdentifier.isEmpty
            ? "" : profile.teamIdentifier + "."
        if group.hasPrefix(teamPrefix) {
            let pattern = String(group.dropFirst(teamPrefix.count))
            if pattern == "*"
                || (pattern.hasSuffix(".*")
                    && matches(bundleID: bundleID, pattern: pattern)) {
                return teamPrefix + bundleID
            }
        }
        return group.replacingOccurrences(of: "*", with: bundleID)
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
