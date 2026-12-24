//
//  HostPluginEntry.swift
//  LiveContainerSwiftUI
//
//  Entry-point contract for 缝合怪 V20 host plugins.
//
//  The loader dlopens the plugin executable, resolves the manifest's
//  `entryClass` with NSClassFromString, instantiates it, and calls
//  `register()`. Inside `register()` the plugin publishes one or more
//  modules into `LCHostModuleRegistry.shared`:
//
//      @objc(MyPluginEntry)
//      final class MyPluginEntry: NSObject, LCHostPluginEntry {
//          func register() {
//              LCHostModuleRegistry.shared.register(
//                  id: "com.example.myplugin.main",
//                  title: "我的插件",
//                  systemImage: "puzzlepiece.extension",
//                  order: 40,
//                  placement: .tab,
//                  capabilities: [.tab, .settings],
//                  source: .plugin(pluginID: "com.example.myplugin"),
//                  makeRootView: { AnyView(MyPluginRootView()) },
//                  makeSettingsView: { AnyView(MyPluginSettingsView()) })
//          }
//      }
//
//  `register()` is always called on the main thread, exactly once per
//  process per plugin. There is deliberately no unregister / unload:
//  dlopened Swift/ObjC code cannot be safely unloaded, so disabling a
//  plugin hides its modules immediately but only stops the code from
//  loading on the next launch. See README.md in this folder.
//

import Foundation

/// Entry protocol every host plugin's entry class conforms to.
///
/// @objc so the loader can find and call it through the Objective-C
/// runtime without the plugin and host sharing a Swift module at
/// link time. If a plugin was built against its own copy of this
/// protocol declaration (same ObjC name), the loader also accepts any
/// NSObject subclass that merely responds to `register`.
@objc public protocol LCHostPluginEntry: NSObjectProtocol {
    /// Publish modules into `LCHostModuleRegistry.shared`.
    /// Called once, on the main thread, right after dlopen.
    @objc func register()
}
// V20 slim
