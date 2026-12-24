//
//  HostPluginObjCBridge.swift
//  LiveContainerSwiftUI
//
//  Objective-C-visible registration bridge for host plugins that are
//  built without linking the host's Swift module. Such a plugin
//  declares a matching @objc protocol in its own code, resolves
//  this class by name, and registers UIViewController-based modules:
//
//      @objc protocol LCHostPluginBridgeProtocol {
//          static func registerModule(
//              withID id: String, title: String, systemImage: String,
//              order: Int, placement: String, pluginID: String,
//              rootViewControllerFactory: @escaping () -> UIViewController,
//              settingsViewControllerFactory: (() -> UIViewController)?) -> Bool
//      }
//      let bridge = NSClassFromString("LCHostPluginBridge")
//          as? LCHostPluginBridgeProtocol.Type
//      _ = bridge?.registerModule(... )
//
//  Plugins built against the host Swift interface should prefer
//  LCHostModuleRegistry directly (SwiftUI views, typed capabilities).
//  Both routes land in the same registry.
//

import SwiftUI
import UIKit

@objc(LCHostPluginBridge)
public final class LCHostPluginBridge: NSObject {

    /// Host plugin API version, readable without any host headers.
    @objc public static var apiVersion: Int { LCHostPluginAPI.currentVersion }

    /// Register one plugin module whose UI is a UIViewController.
    /// `placement` is "tab", "settings" or "managerOnly"
    /// (unknown values fall back to "tab").
    /// Returns false when the module id was rejected as a duplicate
    /// of another source's module.
    @objc(registerModuleWithID:title:systemImage:order:placement:pluginID:rootViewControllerFactory:settingsViewControllerFactory:)
    public static func registerModule(
        id: String,
        title: String,
        systemImage: String,
        order: Int,
        placement: String,
        pluginID: String,
        rootViewControllerFactory: @escaping () -> UIViewController,
        settingsViewControllerFactory: (() -> UIViewController)?
    ) -> Bool {
        let placementValue = LCHostModulePlacement(rawValue: placement) ?? .tab
        var capabilities: Set<LCHostModuleCapability> = []
        if placementValue == .tab { capabilities.insert(.tab) }
        if settingsViewControllerFactory != nil || placementValue == .settings {
            capabilities.insert(.settings)
        }
        let result = LCHostModuleRegistry.shared.register(
            id: id,
            title: title,
            systemImage: systemImage,
            order: order,
            placement: placementValue,
            capabilities: capabilities,
            source: .plugin(pluginID: pluginID),
            makeRootView: {
                AnyView(LCHostViewControllerRepresentable(make: rootViewControllerFactory))
            },
            makeSettingsView: settingsViewControllerFactory.map { factory in
                { AnyView(LCHostViewControllerRepresentable(make: factory)) }
            })
        if case .rejectedDuplicate = result { return false }
        return true
    }
}

/// Hosts a plugin-supplied view controller inside SwiftUI.
struct LCHostViewControllerRepresentable: UIViewControllerRepresentable {
    var make: () -> UIViewController

    func makeUIViewController(context: Context) -> UIViewController {
        make()
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        // Plugin owns its view controller; nothing to push into it.
    }
}
