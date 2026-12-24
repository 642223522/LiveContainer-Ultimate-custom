//
//  HostModuleRegistry.swift
//  LiveContainerSwiftUI
//
//  Central registry of host modules for 缝合怪 V20. A "module" is one
//  unit of host UI: a bottom tab, a settings page, or both. Built-in
//  features (p12 证书签名， see HostBuiltInModules.swift) and loaded
//  host plugins publish modules here through the same API, so the
//  tab bar and settings list can be generated from the registry
//  instead of being hard-coded per feature.
//
//  Threading: register/unregister may be called from any thread;
//  mutations are funnelled to the main queue because `modules` backs
//  SwiftUI. View factories (`makeRootView` / `makeSettingsView`) are
//  only ever invoked by SwiftUI on the main thread.
//

import Foundation
import SwiftUI

/// Where a module surfaces in the host UI.
public enum LCHostModulePlacement: String, Codable, Hashable {
    /// Bottom tab bar.
    case tab
    /// Row inside LC 设置 (opens `makeSettingsView`, or the root
    /// view when no dedicated settings view was supplied).
    case settings
    /// Registered but not surfaced automatically; the host reaches
    /// it explicitly (e.g. from the plugin manager).
    case managerOnly
}

/// Who published a module. Used for duplicate-id policy, for hiding
/// a disabled plugin's modules, and for manager UI grouping.
public enum LCHostModuleSource: Equatable, Hashable {
    case builtIn
    case plugin(pluginID: String)

    public var pluginID: String? {
        if case .plugin(let id) = self { return id }
        return nil
    }
    public var isBuiltIn: Bool { self == .builtIn }
}

/// One registered host module.
public struct LCHostModuleDescriptor: Identifiable {
    /// Unique, reverse-DNS style. Built-ins use
    /// "com.livecontainer.builtin.*"; plugins should prefix with
    /// their manifest id.
    public let id: String
    public var title: String
    public var subtitle: String?
    /// SF Symbol name for the tab / row icon.
    public var systemImage: String
    /// Sort key within a placement; lower comes first. Existing
    /// tabs: 容器 10, 证书签名 20, 插件 30, LC设置 90. Plugins
    /// should pick 40...80 unless they have a reason not to.
    public var order: Int
    public var placement: LCHostModulePlacement
    /// Declarative only — NOT enforced. No sandbox exists.
    public var capabilities: Set<LCHostModuleCapability>
    public var source: LCHostModuleSource
    /// Builds the module's main view. Called by SwiftUI; return a
    /// fresh view each time, keep no view state in the closure.
    public var makeRootView: () -> AnyView
    /// Optional dedicated settings view. When nil and placement is
    /// .settings, the root view is used as the settings page.
    public var makeSettingsView: (() -> AnyView)?

    public init(id: String,
                title: String,
                subtitle: String? = nil,
                systemImage: String,
                order: Int = 50,
                placement: LCHostModulePlacement = .tab,
                capabilities: Set<LCHostModuleCapability> = [],
                source: LCHostModuleSource,
                makeRootView: @escaping () -> AnyView,
                makeSettingsView: (() -> AnyView)? = nil) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.order = order
        self.placement = placement
        self.capabilities = capabilities
        self.source = source
        self.makeRootView = makeRootView
        self.makeSettingsView = makeSettingsView
    }

    /// Settings page to push, if this module has one.
    public func settingsView() -> AnyView? {
        if let makeSettingsView = makeSettingsView { return makeSettingsView() }
        if placement == .settings { return makeRootView() }
        return nil
    }
}

public enum LCHostModuleRegistrationResult: Equatable {
    case registered
    /// Same id + same source: descriptor replaced. This is how the
    /// host swaps the 证书签名 placeholder for the real view, and how
    /// a plugin may refresh its own module.
    case replacedExisting
    /// Same id, different source: refused. First registrant wins, so
    /// a plugin can never shadow a built-in module (or another
    /// plugin's module).
    case rejectedDuplicate(existingSource: LCHostModuleSource)
}

public final class LCHostModuleRegistry: ObservableObject {
    public static let shared = LCHostModuleRegistry()

    /// All registered modules, sorted by (order, title). Includes
    /// disabled ones; use `visibleModules` / `tabModules` /
    /// `settingsModules` for UI.
    @Published public private(set) var modules: [LCHostModuleDescriptor] = []

    /// Module ids the user has switched off in the manager. Hiding
    /// is immediate; for plugin modules the underlying code stays
    /// loaded until the next launch (see HostPluginLoader).
    /// Persisted across launches.
    @Published public private(set) var disabledModuleIDs: Set<String> = [] {
        didSet { persistDisabledModuleIDs() }
    }

    private static let disabledDefaultsKey = "LCHostModuleRegistry.disabledModuleIDs.v1"
    private let defaults: UserDefaults
    private var isLoadingPersistedState = false

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isLoadingPersistedState = true
        disabledModuleIDs = Set(defaults.stringArray(forKey: Self.disabledDefaultsKey) ?? [])
        isLoadingPersistedState = false
    }

    private func persistDisabledModuleIDs() {
        guard !isLoadingPersistedState else { return }
        defaults.set(Array(disabledModuleIDs).sorted(), forKey: Self.disabledDefaultsKey)
    }

    // MARK: - Registration

    @discardableResult
    public func register(_ descriptor: LCHostModuleDescriptor) -> LCHostModuleRegistrationResult {
        var result: LCHostModuleRegistrationResult = .registered
        performOnMain {
            if let index = modules.firstIndex(where: { $0.id == descriptor.id }) {
                if modules[index].source == descriptor.source {
                    modules[index] = descriptor
                    result = .replacedExisting
                } else {
                    result = .rejectedDuplicate(existingSource: modules[index].source)
                    return
                }
            } else {
                modules.append(descriptor)
            }
            modules.sort { ($0.order, $0.title) < ($1.order, $1.title) }
        }
        return result
    }

    /// Closure-based convenience registration — the API the host uses
    /// for built-ins (e.g. 证书签名） and plugins use from `register()`.
    @discardableResult
    public func register(id: String,
                         title: String,
                         subtitle: String? = nil,
                         systemImage: String,
                         order: Int = 50,
                         placement: LCHostModulePlacement = .tab,
                         capabilities: Set<LCHostModuleCapability> = [],
                         source: LCHostModuleSource,
                         makeRootView: @escaping () -> AnyView,
                         makeSettingsView: (() -> AnyView)? = nil) -> LCHostModuleRegistrationResult {
        register(LCHostModuleDescriptor(
            id: id, title: title, subtitle: subtitle,
            systemImage: systemImage, order: order, placement: placement,
            capabilities: capabilities, source: source,
            makeRootView: makeRootView, makeSettingsView: makeSettingsView))
    }

    public func unregister(moduleID: String) {
        performOnMain { modules.removeAll { $0.id == moduleID } }
    }

    /// Hide/remove every module a plugin published. Called when the
    /// plugin is disabled; its code remains loaded until relaunch.
    public func unregisterModules(fromPlugin pluginID: String) {
        performOnMain {
            modules.removeAll { $0.source.pluginID == pluginID }
        }
    }

    public func module(id: String) -> LCHostModuleDescriptor? {
        modules.first { $0.id == id }
    }

    // MARK: - Enable / disable (visibility)

    public func isEnabled(_ descriptor: LCHostModuleDescriptor) -> Bool {
        !disabledModuleIDs.contains(descriptor.id)
    }

    public func setEnabled(_ enabled: Bool, moduleID: String) {
        performOnMain {
            if enabled {
                disabledModuleIDs.remove(moduleID)
            } else {
                disabledModuleIDs.insert(moduleID)
            }
        }
    }

    /// Replace the whole disabled-module list (backup restore).
    /// Ids of modules that are not registered right now are kept,
    /// so a plugin installed later still comes up with its modules
    /// hidden if the backup said so.
    public func replaceDisabledModuleIDs(_ moduleIDs: Set<String>) {
        performOnMain {
            disabledModuleIDs = moduleIDs
        }
    }

    // MARK: - UI-facing slices

    public var visibleModules: [LCHostModuleDescriptor] {
        modules.filter { isEnabled($0) }
    }

    /// Modules for the bottom tab bar, in display order.
    public var tabModules: [LCHostModuleDescriptor] {
        visibleModules.filter { $0.placement == .tab }
    }

    /// Modules for the LC 设置 list, in display order.
    public var settingsModules: [LCHostModuleDescriptor] {
        visibleModules.filter { $0.placement == .settings }
    }

    public var builtInModules: [LCHostModuleDescriptor] {
        modules.filter { $0.source.isBuiltIn }
    }

    public func modules(fromPlugin pluginID: String) -> [LCHostModuleDescriptor] {
        modules.filter { $0.source.pluginID == pluginID }
    }

    // MARK: - Helpers

    private func performOnMain(_ work: () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.sync(execute: work)
        }
    }
}
