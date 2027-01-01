//
//  LCDeveloperServicesBridge.swift
//  缝合怪 V105：宿主侧开发者服务桥接实现。
//
//  Gnoix v1.3.44 起定位插件（RelocPlugin）通过
//  GnoixPluginKit 的 GnoixDeveloperServicesRegistry
//  请求宿主挂载 DDI，旧 PluginKit 没有这个符号，
//  插件 dlopen 直接失败（Symbol not found）。
//  契约文件照上游 PluginKit 原样补入（见
//  GnoixPluginKit/Contract/GnoixDeveloperServicesBridge.swift），
//  这里把 provider 接到咱们已有的 DDI 管理器：
//  配对文件走双槽桥接 currentPairingFile()，
//  与 JIT 同一条链，不新开通道。
//

import Foundation
import GnoixPluginKit

@MainActor
final class LCDeveloperServicesBridge: GnoixDeveloperServicesProviding {
    static let shared = LCDeveloperServicesBridge()

    private init() {}

    var developerDiskImageStatusText: String {
        GnoixDeveloperDiskImageManager.shared.statusText
    }

    func ensureDeveloperDiskImageMounted() async throws {
        try await GnoixDeveloperDiskImageManager.shared.ensureMounted()
    }
}
