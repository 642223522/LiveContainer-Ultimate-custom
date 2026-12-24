# HostSign — 缝合怪 V20 宿主 ID 签名

宿主原生 Apple ID 签名，替代内嵌 SideStore。**本目录全部为新文件**，
未改任何现有文件 / pbxproj / workflow；集成步骤见下文，待主 agent 执行。

## 文件

| 文件 | 内容 |
|---|---|
| `HostSigningClient.swift` | 门面：与现有调用同签名的 `signIn` / `installIPA` / `fetchSignedAppsJSON` / `setAnisetteURL`，外加 `refreshAll` 等宿主操作 |
| `HostSignEngine.swift` | 编排：登录→团队→设备→证书→AppID/能力/AppGroup→描述文件→签 .app→打包→OTA 安装；刷新=新描述文件+重签保留 IPA |
| `HostPortal.swift` | 唯一碰 SideSign 的文件（协议缝 + 适配器）；能力合并 PATCH 自行实现 |
| `HostAnisette.swift` | 远程 V3 节点选择/探活/自动切换（jkcoxson、anisette.lillq.me、new.ani.sidestore.io、ani3.stikstore.app） |
| `HostSignKeychain.swift` | Keychain：GS 票据、每节点 adi.pb、证书 p12。密码永不存储 |
| `HostSignModels.swift` | 错误/配置/节点/已签记录/能力映射，无 SideSign 依赖 |

## 选型：SideSign（不是 AltSign）

- **SideSign** `SideStore/SideSign`：Swift、iOS 15+、SPM 静态库；
  GrandSlam SRP+2FA、远程 V3 Anisette（provisioning websocket +
  `/v3/get_headers`）、开发者门户全套、.app 重签都已实现。
  本代码按 `main @ 752d1ef602aa792a432ffa1e71646dc1ecf7363`
  （2026-10-13，gh api 核对）写。
- **AltSign** `rileytestut/AltSign`：Objective-C，**无 Package.swift**
  （CocoaPods/xcodeproj + OpenSSL 子模块），Anisette 为本地库路线。
  集成成本与风险都更高，弃。

## pbxproj 集成（主 agent 执行，本文未改）

1. 给 **LiveContainerSwiftUI** target 加远程 SPM 包：
   - repositoryURL: `https://github.com/SideStore/SideSign.git`
   - requirement: **revision `752d1ef602aa792a432ffa1e71646dc1ecf7363`**
     （kind=revision；不要用 tag `v0.1.7`，代码未按该 tag 核对；
     也不要浮动 branch main，上游 API 还在动）
   - product: **`SideSign`**（静态库；不要 `SideSign-Dynamic`，
     不要可执行 `sidesign`）
   - 传递依赖由 SPM 自动拉：swift-crypto 4.3.1（exact）、
     CodeSignKit / GSACryptoKit / AnisetteKit（branch main）、
     libdeflate（branch master）。⚠️ 传递依赖是浮动分支，
     首次成功构建后应把 `Package.resolved` 钉进仓库/离线包，
     否则上游一改就可能编不过（离线完整包也要 vendor 它们）。
   - 部署目标：SideSign/AnisetteKit iOS 15，其余 iOS 14，
     与宿主 iOS 15 一致。`swift-tools-version: 6.0` +
     `swiftLanguageModes: [.v6]`——确认云构建 Xcode ≥ 16，
     否则先在 workflow 侧处理（本文未改 workflow）。
2. 把本目录 6 个 `.swift` 加入 LiveContainerSwiftUI target
   （README 不入 target）。若工程用同步文件夹组则自动包含。
3. 调用点替换（签名一致，逐处换名即可）：
   - `LCHeadlessSignInClient.signIn(...)` → `HostSigningClient.signIn(...)`
   - `LCSideStoreAppsClient.installIPA(...)` → `HostSigningClient.installIPA(...)`
   - `LCSideStoreAppsClient.fetchSignedAppsJSON()` → `HostSigningClient.fetchSignedAppsJSON()`
   - `LCSideStoreAppsClient.setAnisetteURL(_:)` → `HostSigningClient.setAnisetteURL(_:)`
   - 刷新：`RefreshAllAppsIntent` 路径 → `HostSigningClient.refreshAll(...)`
   - `certSign`（p12）不在本目录范围，保持原路径。
4. OTA 安装 sheet 宿主：`LCOtaInstaller` 的 sheet 目前只挂在证书签名页。
   ID 签名安装/刷新触发 OTA 时系统弹窗会自动弹（V18 行为），
   但进度/重试 sheet 需要在容器页或签名页也挂一份，否则只有弹窗。
5. 删内嵌 SideStore（SideStoreApp.framework、SideStoreSupport、
   BuiltInSideStoreAppInfo 等）是独立一步，不在本目录范围；
   删之前先真机验通宿主登录+签名+刷新全链。

## 关键设计决定

- **密码永不存储**；GS 票据（dsid+authToken）+ 每节点 adi.pb +
  证书 p12 只进 Keychain（ThisDeviceOnly、不同步 iCloud）。
  静默刷新 = 存储票据 + 每次现取 Anisette；票据过期抛
  `.sessionExpired`（含 `session has expired, please log in`
  标记，现有 UI 会切回登录表单）。
- **每节点独立 (identifier, adi.pb)**：adi.pb 是按节点
  provisioning 的，串节点用会 GetHeadersError；节点拒绝旧
  blob 时自动换新 identifier 重 provisioning 一次。
- **自动切换节点**：当前节点优先，失败依次试其余节点，
  赢家持久化为新选择。探活 = `GET /v3/client_info`。
- **Bundle ID**：宿主自身永不改写（自刷新必须落回已装 ID）；
  第三方应用追加 `.<teamID>`（SideStore 惯例，扩展保持后缀关系）。
  **App Group 不改写**，按应用 entitlements 原样注册，保数据容器。
- **能力合并 PATCH**：SideSign 的 `updateAppID` 走旧 plist 接口，
  且其 `Feature.increasedMemoryLimit` 原始值是字面
  `increasedMemoryLimit`，不是 v1 能力 ID。故能力在
  `HostPortal.ensureCapabilities` 自行走
  `services/v1/bundleIds/{id}`：先 GET 现有能力，与目标取并集再
  PATCH，启用 `INCREASED_MEMORY_LIMIT` 永不丢 `APP_GROUPS`。
  传输形状镜像 SideSign 自己的 services 请求
  （POST + X-HTTP-Method-Override + GS/Anisette 头）。
  PATCH 失败回退旧 `updateAppID`。
- **证书**：复用 Keychain p12（序列号仍在团队且未过期）；
  团队已有证书但宿主无私钥时抛 `certificateConflict`，
  **绝不自动吊销**（会让已签应用全失效）；用户确认后走
  `revokeAllCertificatesAndRecreate`。
- **安装/刷新传输 = 现有 OTA**（semiLocal）：无内嵌 SideStore
  就没有回环 installd 通道；OTA 是 V18/V19 真机验通的路线
  （含流量）。代价：每应用要点一次系统安装弹窗，刷新不是静默的。
- **保留 IPA**：签过的 IPA 存 `Documents/HostSign/Apps/`，
  记录存 `Documents/HostSign/signed-apps.json`；刷新靠它重签。
  缝合怪自身要能自刷新，必须先经宿主 ID 签名装过一次
  （首次迁移仍走现有路线），否则无保留 IPA 可刷。
- **UDID**：读设置里已有的 `LCDeviceUDID`（app-group defaults）；
  没有则明确报错，不猜。

## 未验证 / TODO（真机首跑清单）

1. 能力 PATCH 的 JSON:API body 与 GET 解析位置（`HostPortal`
   内 TODO）：确认免费团队能启用 `INCREASED_MEMORY_LIMIT`，
   且下载的描述文件真带
   `com.apple.developer.kernel.increased-memory-limit`。
2. SideSign 远程 V3 provisioning 在本机网络/节点上全流程
   （新节点首登、adi.pb 落 Keychain、二次登录复用）。
3. 2FA 两条路：受信任设备、短信（选择器 JSON 与现有 UI 对齐）。
4. `AppBundle.entitlements` 对旧签/未签 .app 的读取完整性
   （App Groups、increased-memory 是否读得出）。
5. `remainingAppIDs = 10 - count` 是上限估算，与苹果计数核对。
6. 多团队账号（免费+付费并存）目前自动选免费团队，无选择器。
7. SideSign 日志：`SideSignLogging` 默认关且本代码显式关；
   但其 `debugLog` 不受开关控制、恒打印（内容为阶段信息，
   verbose 才含账号细节）。若介意，需上游修或本地 patch。
8. 本目录代码**未编译验证**（无 Mac/云构建，按任务要求未 dispatch）；
   API 签名逐一按上游源码核对，首编若有出入应只落在
   `HostPortal.swift` / `HostAnisette.swift` 两文件。
