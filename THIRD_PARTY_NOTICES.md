# Third-Party Notices — 缝合怪 V33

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
