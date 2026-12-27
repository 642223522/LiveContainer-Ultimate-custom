# Third-Party Notices — 缝合怪 V39

本仓库（缝合怪）以 GNU AGPL-3.0 发布，见 [LICENSE](./LICENSE)。
V30 内置 JIT 块移植自下列开源项目，原始版权与许可声明保留在各源文件头，
修改处以「缝合怪 V30 修改」标注。

## Gnoix (oilycn) — AGPL-3.0
- 上游：https://github.com/oilycn/Gnoix （本地副本 commit 1568aed, v1.3.40）
- 移植文件（行段抽取 + 裁剪，位于 `LiveContainer/LiveContainerSwiftUI/GnoixJIT/`）：
  - `SideRemoteInstallerService.swift`（隧道/DDI/ensureConnected、子服务自愈、
    enableJIT、TXM 常驻调试器、Bonjour 端口发现、双心跳、脚本运行时）
  - `SideFFI.swift` / `SideFFITypes.h`（裁剪为隧道/DDI/debug_proxy/heartbeat/配对 host）
  - `GnoixDeveloperDiskImageManager.swift`（删 GnoixPluginKit/AutoSignManager 依赖）
  - `PairingFile.swift`（裁剪；双槽合并在桥接层）
  - `LoopbackVPNManager.swift`（裁剪为通道探针）、`NetworkInterface.swift`、
    `CellularNetworkChecker.swift`（裁剪为 isNoWiFi）
  - `ProcessInfo.gnoixHasTXM`（抽自 GnoixContainerManager.swift）
  - V33 `HostSignV25/LCOnDevicePairing.swift`（本机远程配对，借鉴/抽取自
    `AutoSign/Services/OnDevicePairingService.swift`，去掉其账号/签名依赖，
    成功后自动导入远程配对槽）
- 未搬：ID 登录/签名账号、AFC 安装、misagent 描述文件、Gnoix 官方 Anisette 节点。

## idevice (jkcoxson) — MIT
- 上游：https://github.com/jkcoxson/idevice
- `Vendor/IDevice.framework`（0.1.68，arm64）为 idevice FFI 构建产物，
  打包时拷入 IPA `Frameworks/`，运行时 dlopen，不静态链接。
- MIT 许可全文见 Gnoix 仓库 `Licenses/MIT.txt` 与 idevice 上游仓库。

## LiveContainer — AGPL-3.0
- 上游：https://github.com/LiveContainer/LiveContainer （3.8.16 干净底）

## DeveloperDiskImage (doronz88) — 运行时下载，不打包
- DDI 资源首次挂载时从 https://github.com/doronz88/DeveloperDiskImage 下载到本机缓存，
  IPA 内不含 DDI 本体。

## Gnoix PluginKit — MIT（V35 宿主扩展契约层）
- 上游：https://github.com/oilycn/Gnoix `PluginKit/`（MIT，版权归 Gnoix，
  许可全文见 `LiveContainer/GnoixPluginKit/LICENSE-PluginKit.txt`）
- 移植：`LiveContainer/GnoixPluginKit/Contract/` + `Plugin/` 整目录拷入，
  作为同名 `GnoixPluginKit.framework` target 构建并嵌入 IPA `Frameworks/`，
  使既有 .gnoixplugin 的 ABI 依赖可解析。构建设置对齐上游
  （BUILD_LIBRARY_FOR_DISTRIBUTION=YES、Swift 5.0、iOS 16.0）。
- V35 修改：去掉 Kingfisher 依赖两处（`AutoDecryptImageProcessor` 保留
  类型/init/registerKey，入口改为 data 版 process；`StorageManager`
  去掉 Kingfisher 缓存清理/统计）。V38 起宿主内嵌 Kingfisher（见下），
  插件的 Kingfisher 依赖可解析；PluginKit 两处剥离保持兼容不恢复。
- 扩展加载流程（`LiveContainerSwiftUI/ExtensionsV35/LCExtensions.swift`）
  借鉴 Gnoix `PluginHost/ModulePluginLoader.swift`（AGPL-3.0）：
  apiVersion 闸门、私有依赖预载、dlopen、入口类解析、注册校验；
  未搬插件源/商店/在线更新（扩展只本地导入，源里插件条目走现有源解析）。

## Kingfisher 8.5.0 — MIT（V38 宿主内嵌，插件依赖）
- 上游：https://github.com/onevcat/Kingfisher tag 8.5.0（与 Gnoix
  Podfile.lock 所用版本一致；MIT，版权归 Wei Wang，许可全文见
  `LiveContainer/Kingfisher/LICENSE`）。
- 移植：`Sources/` 整目录拷入 `LiveContainer/Kingfisher/`（去掉
  Documentation.docc 与 Info.plist），作为 `Kingfisher.framework`
  target 构建并嵌入 IPA `Frameworks/`，使 .gnoixplugin 的
  `@rpath/Kingfisher.framework/Kingfisher` 依赖可解析（V37 真机
  红果加载失败即缺此库）。

## OpenSSL 3.6.2000 — Apache-2.0（V39 宿主内嵌，插件依赖）
- 上游：https://github.com/openssl/openssl （Apache-2.0，许可全文
  见 `Vendor/LICENSE-OpenSSL.txt`）。
- 移植：预编译 arm64 `Vendor/OpenSSL.framework`（与 Gnoix
  `Frameworks/OpenSSL.framework` 同一产物，bundle
  com.github.krzyzanowskim.OpenSSL），打包时拷入 IPA
  `Frameworks/`（照 IDevice 方式），使 .gnoixplugin 的
  `@rpath/OpenSSL.framework/OpenSSL` 依赖可解析（商店降级/
  Minimuxer 需要）。运行时不静态链接宿主。

## ZIPFoundation 0.9.20 — MIT（V39 宿主内嵌，插件依赖）
- 上游：https://github.com/weichsel/ZIPFoundation tag 0.9.20
  （与 Gnoix Podfile.lock 所用版本一致；MIT，版权归 Thomas
  Zoechling，许可全文见 `LiveContainer/ZIPFoundation/LICENSE`）。
- 移植：`Sources/ZIPFoundation/` 整目录拷入
  `LiveContainer/ZIPFoundation/`（含 PrivacyInfo.xcprivacy），
  作为 `ZIPFoundation.framework` target 构建并嵌入 IPA
  `Frameworks/`，链接 -lz，使 .gnoixplugin 的
  `@rpath/ZIPFoundation.framework/ZIPFoundation` 依赖可解析
  （小说/商店降级需要）。

## V39 外壳装配（Gnoix AGPL-3.0 语义借鉴）
- 扩展模块视图/设置页环境注入（ThemeManager/UserPreferencesManager/
  aggregatedEnvironmentObjects）、模块弹层挂载、路由
  （搜索/历史转弹层、设置切页签）与 WKWebView 网页播放面，
  照 Gnoix `SceneDelegate`/`ContentView`/`ModuleEnvironmentRoot`/
  `ShellModuleRouter`/`WebPlayerSurfaceProvider` 的装配语义
  自行实现于 `ExtensionsV35/LCExtensions.swift`，未整文件搬运。
