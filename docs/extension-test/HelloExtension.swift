// 最小测试扩展源码（不预装进宿主，供自行编译后本地导入测）
// 编译：建一个 iOS framework target，链接宿主同名 GnoixPluginKit，
// 产物动态库改名为 HelloExtension 放进 HelloExtension.fhgplugin/，
// 与 manifest.json 同目录；或整目录压 zip 后在扩展页导入。
import SwiftUI
import GnoixPluginKit

@objc(HelloExtensionEntry)
final class HelloExtensionEntry: NSObject, GnoixPluginEntryPoint {
    static func register() {
        ModuleRegistry.shared.register(RegisteredModule(
            descriptor: GnoixModuleDescriptor(
                id: "com.example.hello-extension",
                title: "Hello 扩展",
                iconSystemName: "puzzlepiece.extension",
                order: 900,
                version: "1.0.0"),
            capabilities: [],
            makeModule: { HelloModule() }))
    }
}

final class HelloModule: GnoixModule {
    static var descriptor: GnoixModuleDescriptor {
        GnoixModuleDescriptor(id: "com.example.hello-extension",
                              title: "Hello 扩展",
                              iconSystemName: "puzzlepiece.extension",
                              order: 900, version: "1.0.0")
    }
    static var capabilities: Set<GnoixCapability> { [] }
    func makeRootView(context: GnoixModuleContext) -> AnyView {
        AnyView(Text("Hello，扩展加载成功").padding())
    }
    func makeSettingsView(context: GnoixModuleContext) -> AnyView? { nil }
    func moduleDidActivate() {}
    func moduleWillUnload() {}
}
