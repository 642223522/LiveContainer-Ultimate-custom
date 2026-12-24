# HostCertSign（宿主 p12 证书签名）

缝合怪 V20：把证书签名 tab 的签名步骤从内嵌 SideStore 客人
（`SideStorePatches/sidestore-6c257acf-certsign.patch` 的
`LCHeadlessSignIn.certSign` + SideSign）搬到宿主。options / result
JSON 契约与客人 facade 完全一致，默认 inbox/outbox 也是
`LCCertSignView.package()` 已经在拷贝的
`Documents/SideStore/Documents/LCCertSignInbox|LCCertSignOutbox`，
所以 UI 流程（下载弹窗的 安装到容器 / 移动到p12签名 / 保存本地、
项目 → 修改并打包、安装弹窗 桌面 / 容器）不用改，只换签名调用点。

**状态：未验证。没有跑过构建，没有真机测试。** 下面「未验证 /
已知缺口」是接线前必须先读的。

## 文件

| 文件 | 内容 |
| --- | --- |
| `HostCertSignEngine.swift` | facade + pipeline：解包（宿主 libarchive `extract()`）→ 改配置 → 签名（`SecuritySigner`）→ 打包。`certSign(optionsJSON:progress:completion:)` 与客人同形；另有 async 版对齐 `LCSideStoreAppsClient.certSign(optionsJSON:progress:)` |
| `HostCertSignConfig.swift` | 项目配置开关的宿主移植（改名/Bundle ID、文件访问、移除跳转、游戏模式、最低系统、移除 Watch、图标修复、插件拷贝等），语义对齐客人 `lcCertSignApplyConfig` |
| `HostCertSignProvision.swift` | 描述文件解析、校验警告、entitlements 推导（见下） |
| `HostCertSignZip.swift` | IPA 打包：stored（快速）/ deflate（标准），CRC32、ZIP64、符号链接、unix 权限位，流式写入不占内存 |

不存在 `HostCertSignMachOInject`，这是故意的：客人 patch 里的
`lcCertSignInjectDylib`（往主程序/扩展追加 `LC_LOAD_DYLIB`）**没有**
移植到宿主。`directInject` 开时插件只拷贝到注入文件夹，并逐个
返回 warning 说明未写入加载命令、不会自动加载；
`injectExtensions` 同样不执行。`directInject` 关时与客人一致：
只拷贝、无 warning。后果：插件类功能在宿主版不生效，
`fixFileImport` 只剩 plist 部分（`FileImportFix.dylib` 拷进包里
但不会被加载）。

## 接线（integration）

1. **加进 target**：`LiveContainerSwiftUI` 是
   `PBXFileSystemSynchronizedRootGroup`，本目录下 4 个 `.swift`
   会自动进 target，不用改 `project.pbxproj`。本 `README.md`
   若被 Xcode 当 resource 拷进包，加 membership exception 排除
   即可（无害，但没必要进包）。
2. **桥接头已就绪**：`LiveContainerSwiftUI-Bridging-Header.h` 已
   包含 `codesign/CodeSigner.h`（`SecuritySigner` /
   `LCCertWrapper`）、`Utilities/unarchive.h`（`extract()`），
   并经 `Utilities/LCUtils.h` 暴露 `getExecutableEntitlementXML`
   （`LCMachOUtils.h`）。不需要新增 import。
3. **换调用点**：`LCCertSignView.package()` 里
   `LCSideStoreAppsClient.certSign(optionsJSON:progress:)`
   换成 `HostCertSignEngine.certSign(optionsJSON:progress:)`
   （async 版签名一致）。inbox/outbox 拷贝逻辑可原样保留；
   以后想停掉经客人目录拷贝，options 里传 `inboxPath` /
   `outboxPath` 即可，契约不变。
4. **installDesktop 不要换**：`installOutputToDesktop` 的回环
   AFC 安装在客人（minimuxer），宿主引擎对
   `action == "installDesktop"` 直接返回 `ok:false` 并说明改用
   OTA 流量/离线、免回环直连，或保留客人 AFC。接线时这一条
   保持客人调用，或由 UI 改走 OTA/直连。
5. **把 warnings 显示出来**：result JSON 新增可选字段
   `warnings: [String]` 和 `engine: "host"`。现有 UI 只读
   `ok/output/bundleID/error`，不显示 warnings 就等于把
   「entitlements 没写进签名」「插件没注入」「证书/描述文件
   不匹配」这些提示吞掉。接线时应把 warnings 拼进
   `resultMessage`。

## JSON 契约（与客人一致）

options：`ipa`（inbox 内文件名，必填）、`action`
（`export` / `installDesktop`，默认 `export`）、`output`、
`appName`、`bundleID`、`alreadySigned`、`p12`、`provision`、
`password`、`entitlementsPlist`（自定义 entitlements plist
文本）、`plugins: [String]`、`config: {…}`（`fileAccess`、
`fixFileImport`、`removeJump`、`gameMode`、`minOS`、
`removeWatch`、`fixWhiteIcon`、`fixDarkIcon`、`removeEmbedded`、
`directInject`、`injectFolder`、`injectMethod`、
`injectExtensions`、`compression`）。宿主新增可选
`inboxPath` / `outboxPath`。`compression` 宿主先读
`config.compression` 再读顶层——客人只读顶层，而 `package()`
把 compression 放在 config 里，所以客人的「标准」其实从未
生效；宿主修了这个，标准 = deflate、快速 = stored。

result：`{ok, output, bundleID}` 或 `{ok:false, error}`，
宿主另加 `engine:"host"` 与可选 `warnings`。证书密码只在
options JSON 里进一次、用一次，不落盘不打日志。

## Provision / entitlements 规则

`HostCertSignProvision.parse` 从 CMS blob 里抽 XML plist
（与 `LCCertSignProvision.parse` 同法），要求有 `Entitlements`
dict，否则返回 nil 让引擎报错。**不验 CMS 签名**：伪造/改过的
描述文件能解析，要到系统安装时才被拒。

`validate(profile:bundleID:p12Data:password:)` 只产 warning、
不拦截：描述文件过期/将过期、平台不含 iOS、Bundle ID 不在
授权范围（通配规则：`*` 全匹配，`com.example.*` 匹配
`com.example.<非空>` 但不匹配 `com.example` 本身，非通配须
全等）、限定设备名单、`get-task-allow=true`；证书经
`LCCertWrapper` 读 OU（团队 ID）与到期日，OU 与描述文件
团队不一致、证书过期/将过期、p12 解析失败（密码可能不对）
都报 warning。签名本身仍会在 `SecuritySigner` 处失败。

`derivedEntitlements(profile:bundleID:original:customPlist:)`
推导 bundle 级签名器应写入的 entitlements：

1. 以描述文件授权的 entitlements 为底，解通配：
   `application-identifier` → `<team>.<bundleID>`；
   `keychain-access-groups` /
   `com.apple.security.application-groups` 里
   `<team>.*`、`<team>.com.example.*` → `<team>.<bundleID>`
   （Bundle ID 在通配范围内时），其它 `*` 直接替换为 Bundle ID。
2. 原签名 entitlements（`originalEntitlements` 经
   `getExecutableEntitlementXML` 只读主程序现有签名）按描述
   文件过滤：未授权的键丢弃，授权的键以描述文件值为准
   （如 `aps-environment`）；例外是内存键
   `com.apple.developer.kernel.increased-memory-limit` /
   `…kernel.extended-virtual-addressing`（及无 `kernel.` 的
   写法）即使描述文件未授权也保留——客人签名器为容器/
   JIT-less 内存上限保留它们，桌面安装可能因此被拒。
3. 自定义 entitlements plist 最后合并，只合并描述文件
   授权的键 + 上述内存键，未授权键**静默丢弃**（此 API 无
   warning 通道，与客人 SideSign 合并行为一致）；解析失败
   的自定义 plist 整体忽略。
4. `application-identifier` 与
   `com.apple.developer.team-identifier` 在合并后强制写回
   推导值，原签名/自定义 plist 改不掉。描述文件是精确
   Bundle ID 而最终 Bundle ID 不同时，`validate` 已 warning，
   推导值仍跟最终 Bundle ID，安装失败保持诚实、不偷偷改名。

## 未验证 / 已知缺口（接线前必读）

- **没有构建、没有真机测试。** 4 个文件只做了源码级核对
  （引用 API、iOS 15 可用性）。第一次构建若有编译错误，
  先看本目录，不要顺手改契约。
- **`SecuritySigner` 不是 bundle 签名器。**
  `signWithAppURL:key:pass:` 只逐个 Mach-O 用宿主
  bundle ID 签名，不收 entitlements / identifier / team
  参数，不封 `_CodeSignature/CodeResources`。引擎会推导并
  校验 entitlements、写 `embedded.mobileprovision`、剥掉
  所有旧 `_CodeSignature`，但推导出的 entitlements
  **写不进签名**（result warnings 里明说），桌面安装
  预期过不了完整性校验。容器安装与仅改配置打包不依赖
  这个封印。要真正替代客人签名，需要给 `SecuritySigner`
  加 bundle 级 API：由内到外签 framework/扩展/主程序、
  每 bundle 用各自 Bundle ID 调 `derivedEntitlements`、
  写 identifier/entitlements/team、封 CodeResources。
  在此之前不要把宿主引擎设为唯一签名器，客人路径保留。
- **插件直注入未实现**（见上）：`directInject` 开 =
  拷贝 + warning，插件不会加载。
- **Zip 写出器未真机验**：deflate 走 Compression 框架
  `COMPRESSION_ZLIB` 原始 deflate 流（与
  `LCCertSignView` deb 读取侧同一假设）；ZIP64（>4GB
  文件/偏移/条目数）、符号链接、空目录、非 ASCII 文件名
  （UTF-8 flag）、可执行位都写了但没验。不可压缩文件在
  标准模式可能比 stored 略大，无逐文件回退（流式直写）。
  只打 `Payload/<App>.app/...`，源 IPA 顶层
  `iTunesMetadata.plist` / `SwiftSupport` 不带过来，
  与客人一致。
- **`originalEntitlements` 是胖二进制最后一个 slice**
  的 entitlements（宿主解析器行为，与 JIT-less 诊断页
  一致）；无签名/无 entitlements blob 时返回 nil，
  推导退化为纯描述文件 entitlements。
- **校验只 warning 不拦截**：过期证书、团队不一致等
  仍会走到 `SecuritySigner` 才失败或装不上，UI 必须
  显示 warnings（见接线第 5 条）。
- 仅改配置（无证书）保留旧 `_CodeSignature` 不动，
  与客人一致：装容器可以，装桌面被系统拒绝，UI 已有
  说明。`removeEmbedded` 在签名后执行（客人顺序）：
  仅改配置时删的是 IPA 自带的 embedded 描述文件。

## iOS 15 兼容

部署目标 15.0。只用 iOS 15 前已有的 API：`FileHandle`
`read(upToCount:)` / `write(contentsOf:)` / `seek(toOffset:)` /
`offset()`（13+）、Compression 流式 API（9+）、
`PropertyListSerialization`、`LCCertWrapper` 现有接口。
无 `Date.now`、无 SwiftData/Observation 等新框架依赖。
