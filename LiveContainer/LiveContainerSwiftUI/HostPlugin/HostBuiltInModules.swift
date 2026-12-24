//
//  HostBuiltInModules.swift
//  LiveContainerSwiftUI
//
//  Built-in features published through the same module registry as
//  host plugins, so the bottom tab bar can be generated from
//  `LCHostModuleRegistry.tabModules` uniformly.
//
//  p12 证书签名 is registered here as a descriptor stub only: this
//  file does not import or reference the real signing view. The host
//  supplies the actual view through the closure registration API at
//  launch (see README.md), which replaces the placeholder descriptor
//  in place (same id, same .builtIn source).
//

import SwiftUI

public enum LCHostBuiltInModules {
    /// Stable id of the p12 证书签名 tab module.
    public static let certSignModuleID = "com.livecontainer.builtin.cert-sign"

    /// Register the 证书签名 module with the host-supplied view.
    ///
    /// Host integration (once, at launch, before the tab bar is
    /// built):
    ///
    ///     LCHostBuiltInModules.registerCertSignModule {
    ///         AnyView(LCCertSignView())
    ///     }
    ///
    /// Calling again replaces the view factory, so the host may
    /// first register the placeholder and swap in the real view
    /// when it is ready.
    @discardableResult
    public static func registerCertSignModule(
        registry: LCHostModuleRegistry = .shared,
        makeRootView: @escaping () -> AnyView,
        makeSettingsView: (() -> AnyView)? = nil
    ) -> LCHostModuleRegistrationResult {
        registry.register(
            id: certSignModuleID,
            title: "证书签名",
            subtitle: "p12 证书签名 / 安装到桌面",
            // Matches the existing hard-coded tab in LCTabView.
            systemImage: "checkmark.seal",
            // Between 容器 (10) and 插件 (30), as today.
            order: 20,
            placement: .tab,
            capabilities: [.tab, .fileAccess, .keychain],
            source: .builtIn,
            makeRootView: makeRootView,
            makeSettingsView: makeSettingsView)
    }

    /// Register the 证书签名 descriptor with a placeholder view, if
    /// the host has not supplied the real one yet. Lets the tab come
    /// from the registry from the very first frame; the host's
    /// closure registration later replaces this descriptor.
    @discardableResult
    public static func registerCertSignPlaceholderIfNeeded(
        registry: LCHostModuleRegistry = .shared
    ) -> LCHostModuleRegistrationResult {
        if registry.module(id: certSignModuleID) != nil {
            return .replacedExisting
        }
        return registerCertSignModule(registry: registry) {
            AnyView(LCCertSignPlaceholderView())
        }
    }
}

/// Shown only until the host registers the real 证书签名 view.
struct LCCertSignPlaceholderView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text("证书签名")
                .font(.headline)
            Text("宿主尚未注入证书签名界面")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
