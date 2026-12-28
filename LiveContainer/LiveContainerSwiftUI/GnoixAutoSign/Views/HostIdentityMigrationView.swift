//
//  HostIdentityMigrationView.swift
//  Gnoix
//
//  宿主 Bundle ID 规范化迁移引导
//
//  背景：用全能签/爱思之类工具直接安装时，宿主 Bundle ID 是包内的原始值
//  （例如 cn.oily.gnoix.yuan），而 Gnoix 自身的自签续期需要一个「规范且稳定」的
//  App ID 才能被云端长期复用：
//      主 ID   : cn.oily.gnoix.<teamID>
//      备用 ID : cn.oily.gnoix.<teamID>.bk1 / bk2 / bk3
//      插件 ID : <宿主ID>.gnoixprocess
//  否则每换一次安装方式/包名，就会在 Apple 开发者后台多注册一对 App ID，
//  很快吃掉免费账号每周 10 个的配额。
//
//  V54 审计：迁移引导页无入口已删，只留身份解析（安装链在用）。
//

import SwiftUI
import GnoixPluginKit
import UIKit
import ZIPFoundation

// MARK: - 宿主身份解析

@MainActor
public enum GnoixHostIdentity {
    /// 当前进程真实运行的 Bundle ID
    public static var currentBundleID: String {
        Bundle.main.bundleIdentifier ?? ""
    }

    private static func isValidTeamID(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count == 10, t != "未知", t.lowercased() != "unknown" else { return false }
        return t.unicodeScalars.allSatisfy {
            ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0)
        }
    }

    /// 当前生效的开发者 Team ID（优先取已登录会话解析出的真实 10 位 Team ID，严格过滤“未知”占位符）
    public static var teamID: String {
        let candidates: [String] = [
            UserDefaults.standard.string(forKey: "gnoix_apple_team_id") ?? "",
            SecureStore.value(for: "gnoix_apple_team_id") ?? "",
            SecureStore.value(for: "wftv_apple_team_id") ?? "",
            AutoSignManager.shared.certInfo.teamID,
            SigningEngine.shared.getCurrentAppTeamIdentifier() ?? ""
        ]
        return candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { isValidTeamID($0) } ?? ""
    }

    /// 规范主 ID（对齐 SideStore / iLoader / AppleAuthService：默认使用大写 Team ID，云端匹配与覆盖安装均大小写不敏感）
    public static var canonicalBundleID: String? {
        let team = teamID
        guard !team.isEmpty else { return nil }
        return "cn.oily.gnoix.\(team.uppercased())"
    }

    /// 规范插件 ID
    public static var canonicalExtensionID: String? {
        canonicalBundleID.map { "\($0).gnoixprocess" }
    }

    /// 是否需要迁移（当前运行的 ID 与规范 ID 不一致）
    public static var needsMigration: Bool {
        if UserDefaults.standard.bool(forKey: "gnoix_dismiss_host_identity_migration") {
            return false
        }
        guard let canonical = canonicalBundleID?.lowercased(), !currentBundleID.isEmpty else { return false }
        let current = currentBundleID.lowercased()
        
        // 1. 若当前运行 ID 与期望规范 ID 严格一致，无需迁移
        if current == canonical { return false }
        
        // 2. 若当前运行 ID 是官方发布纯净 ID (cn.oily.gnoix)，天然合规，无需报警
        if current == "cn.oily.gnoix" { return false }
        
        // 3. 若当前 ID 已以 cn.oily.gnoix 开头且包含当前 Team ID，说明已被正确签入，无需重复报警
        let cleanTeam = teamID.lowercased()
        if !cleanTeam.isEmpty && current.hasPrefix("cn.oily.gnoix") && current.contains(cleanTeam) {
            return false
        }
        
        return true
    }

    /// 判断是否因 Bundle ID 不规范将导致安装为全新应用（物理级判断，不受首页横幅 dismiss 标志影响）
    public static var isNonStandardIDForNewInstall: Bool {
        guard let canonical = canonicalBundleID?.lowercased(), !currentBundleID.isEmpty else { return false }
        let current = currentBundleID.lowercased()
        if current == canonical { return false }
        if current == "cn.oily.gnoix" { return false }
        let cleanTeam = teamID.lowercased()
        if !cleanTeam.isEmpty && current.hasPrefix("cn.oily.gnoix") && current.contains(cleanTeam) {
            return false
        }
        return true
    }

    /// 判断目标应用安装是否因 Bundle ID 不规范需要作为全新应用写入桌面
    public static func requiresNewAppInstall(targetAppName: String? = nil, targetBundleID: String? = nil) -> Bool {
        let isHost = IPAParserService.isHostApplication(
            bundleID: targetBundleID ?? currentBundleID,
            appName: targetAppName
        )
        if isHost {
            return isNonStandardIDForNewInstall
        }
        return false
    }

    /// 系统弹窗详细说明文本（严格提醒 3 个自签槽位限制与卸载指引）
    public static func alertMessageForNewAppInstall(targetBundleID: String? = nil) -> String {
        let targetID = targetBundleID ?? canonicalBundleID ?? "cn.oily.gnoix.<TeamID>"
        return """
        当前运行 ID（\(currentBundleID)）与规范 ID（\(targetID)）不同，iOS 会将其作为新应用安装，无法原地覆盖旧版。

        免费 Apple ID 最多同时激活 3 个桌面自签应用。若桌面已满 3 个（含当前旧版），请先备份重要数据并在桌面卸载一个自签应用，腾出名额后再继续安装。
        """
    }
}

// MARK: - 迁移引导页

