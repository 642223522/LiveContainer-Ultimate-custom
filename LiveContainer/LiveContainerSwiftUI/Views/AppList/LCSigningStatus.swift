//
//  LCSigningStatus.swift
//  LiveContainerSwiftUI
//
//  Custom v13: signing intermediate status card (phase-2 step). Read-only:
//  shows the host app's real provisioning-profile expiry (the binding
//  7-day free-signing deadline) next to the container-home search bar,
//  with a detail card and the existing embedded-Side entry points.
//  No signing actions, no cert/refresh-flow changes, no invented numbers:
//  if the profile can't be read, the pill says so instead of guessing.
//

import SwiftUI
import UIKit

struct LCSigningProfileInfo {
    var expirationDate: Date?
    var creationDate: Date?
    var teamName: String?
    var teamIdentifier: String?
    var profileName: String?
    var appIdentifier: String?

    /// Whole days remaining until expiry (ceil), nil if unknown.
    var daysRemaining: Int? {
        guard let expirationDate else { return nil }
        let seconds = expirationDate.timeIntervalSinceNow
        if seconds <= 0 { return 0 }
        return Int(ceil(seconds / 86400))
    }

    var isExpired: Bool {
        guard let expirationDate else { return false }
        return expirationDate.timeIntervalSinceNow <= 0
    }

    /// Parse embedded.mobileprovision (CMS-signed plist) from the host
    /// bundle. This is the profile the installed LC itself was signed
    /// with, so its ExpirationDate is the real refresh deadline.
    static func load() -> LCSigningProfileInfo? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let plist = extractPlist(from: data) else {
            return nil
        }
        var info = LCSigningProfileInfo()
        info.expirationDate = plist["ExpirationDate"] as? Date
        info.creationDate = plist["CreationDate"] as? Date
        info.teamName = plist["TeamName"] as? String
        info.teamIdentifier = (plist["TeamIdentifier"] as? [String])?.first
        info.profileName = plist["Name"] as? String
        if let entitlements = plist["Entitlements"] as? [String: Any] {
            info.appIdentifier = entitlements["application-identifier"] as? String
        }
        return info
    }

    private static func extractPlist(from data: Data) -> [String: Any]? {
        // The plist XML sits inside the CMS blob between <?xml and </plist>.
        let nsData = data as NSData
        let start = nsData.range(of: Data("<?xml".utf8), options: [], in: NSRange(location: 0, length: nsData.length))
        let end = nsData.range(of: Data("</plist>".utf8), options: [], in: NSRange(location: 0, length: nsData.length))
        guard start.location != NSNotFound, end.location != NSNotFound else {
            return nil
        }
        let plistData = data.subdata(in: start.location..<(end.location + end.length))
        return (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any]
    }
}

/// Compact pill beside the search bar: 签名 X天 (green / orange / red).
struct LCSigningDaysPill: View {
    @State private var info: LCSigningProfileInfo? = nil
    @State private var loaded = false
    @State private var showCard = false

    var body: some View {
        Button {
            showCard = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.seal")
                    .font(.system(size: 12, weight: .semibold))
                Text(pillText)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .foregroundStyle(pillColor)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(pillColor.opacity(0.14))
            )
        }
        .buttonStyle(.plain)
        .onAppear {
            if !loaded {
                loaded = true
                info = LCSigningProfileInfo.load()
            }
        }
        .sheet(isPresented: $showCard) {
            // Custom v20: pill goes straight to the host signing page.
            NavigationView {
                LCIntegratedSigningView()
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("lc.common.close".loc) { showCard = false }
                        }
                    }
            }
        }
    }

    private var pillText: String {
        guard loaded else { return "签名 …" }
        guard let info, let days = info.daysRemaining else { return "签名未知" }
        if info.isExpired { return "签名已过期" }
        return "签名 \(days)天"
    }

    private var pillColor: Color {
        guard let info, let days = info.daysRemaining else { return .secondary }
        if info.isExpired || days <= 1 { return .red }
        if days <= 3 { return .orange }
        return .green
    }
}

/// Read-only status card + existing embedded-Side entry points.
struct LCSigningStatusCard: View {
    let info: LCSigningProfileInfo?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                Section("签名状态") {
                    if let info {
                        if let days = info.daysRemaining {
                            row("剩余天数", info.isExpired ? "已过期" : "\(days) 天")
                        }
                        if let expiration = info.expirationDate {
                            row("到期时间", expiration.formatted(date: .abbreviated, time: .shortened))
                        }
                        if let creation = info.creationDate {
                            row("签发时间", creation.formatted(date: .abbreviated, time: .shortened))
                        }
                        if let teamName = info.teamName {
                            row("Team", teamName)
                        }
                        if let teamId = info.teamIdentifier {
                            row("Team ID", teamId)
                        }
                        if let profileName = info.profileName {
                            row("描述文件", profileName)
                        }
                        if let appId = info.appIdentifier {
                            row("App ID", appId)
                        }
                    } else {
                        Text("读不到本机描述文件（embedded.mobileprovision），无法显示签名天数。")
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button {
                        dismiss()
                        LCUtils.openSideStoreWithLoopbackCheck(autoRefreshAll: true)
                    } label: {
                        Label("立即刷新签名", systemImage: "arrow.clockwise")
                    }
                    Button {
                        dismiss()
                        LCUtils.openSideStoreWithLoopbackCheck(autoRefreshAll: false)
                    } label: {
                        Label("打开内嵌 SideStore", systemImage: "wrench.and.screwdriver")
                    }
                } footer: {
                    Text("天数来自本机描述文件到期时间，只读显示，不改动签名流程。")
                }
            }
            .navigationTitle("签名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.close".loc) { dismiss() }
                }
            }
        }
        .modifier(LCSigningCardDetents())
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct LCSigningCardDetents: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.presentationDetents([.medium, .large])
        } else {
            content
        }
    }
}
