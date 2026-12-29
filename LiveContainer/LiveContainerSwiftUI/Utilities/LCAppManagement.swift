//
//  LCAppManagement.swift
//  LiveContainerSwiftUI
//
//  LC 3.8.18 (2da5574) visibility/index sync, adapted:
//  upstream exposes LCAppModel to add-ons via LCUITweakHelper;
//  缝合怪 has no add-on system (own extension system instead),
//  so only the SharedModel sync core is merged here.
//

import Foundation

extension SharedModel {
    @MainActor
    func updateVisibility(of app: LCAppModel) {
        guard apps.contains(app) || hiddenApps.contains(app) else { return }
        if app.uiIsHidden {
            apps.removeAll { $0 === app }
            if !hiddenApps.contains(app) { hiddenApps.append(app) }
        } else {
            hiddenApps.removeAll { $0 === app }
            if !apps.contains(app) { apps.append(app) }
        }
        refreshAppIndexes()
    }

    @MainActor
    func refreshAppIndexes() {
        arm32EmuApps = (apps + hiddenApps).filter(\.uiIs32bitEmulator)
        if multiLCStatus == 0 {
            let schemes = Set(apps.flatMap { $0.appInfo.urlSchemes() as? [String] ?? [] })
            UserDefaults.lcShared().set(Array(schemes), forKey: "LCGuestURLSchemes")
        }
        NotificationCenter.default.post(name: .LCUIAppListDidChange, object: nil)
    }
}

extension Notification.Name {
    static let LCUIAppListDidChange = Notification.Name("LCUIAppListDidChangeNotification")
}
