# 宿主插件 API（缝合怪 V20 MVP）

Gnoix 式宿主插件：插件代码加载进**宿主进程**，通过模块注册表往底部标签栏 /
LC 设置里挂自己的界面。契约形态借鉴 PluginKit（MIT）的
`manifest.json` + `@objc` 入口类，代码为自有实现。

与现有「插件」标签（LCTweaksView，客人 App 的 dylib 注入）是两回事：
那个改客人，这个扩宿主。

## 文件

| 文件 | 内容 |
|---|---|
| `HostPluginManifest.swift` | `manifest.json` 模型、校验、apiVersion 兼容门、能力枚举 |
| `HostPluginEntry.swift` | `@objc LCHostPluginEntry`，入口 `register()` |
| `HostModuleRegistry.swift` | `LCHostModuleRegistry`：descriptor / capabilities / `makeRootView` / settings、启停持久化 |
| `HostPluginLoader.swift` | 扫描 `Frameworks` + `Documents/Plugins`、apiVersion 门、`dlopen`、禁用名单持久化、导入（文件夹/zip）/更新/删除、备份状态应用 |
| `HostPluginZip.swift` | 自有 zip 读取器：中央目录解析 + DEFLATE 解压 + CRC32 + 路径穿越/符号链接/zip bomb 防护 |
| `HostPluginManagerView.swift` | 插件页：已安装/商店双标签、已启用计数 + API v1 标签、导入本地插件、前往商店、开关/删除 + 安全警告 |
| `HostPluginStore.swift` | 插件源：index.json 拉取/校验/缓存、HTTPS 强制、下载 + SHA256 校验后安装/更新 |
| `HostPluginStoreView.swift` | 商店标签：插件源管理、条目列表、安装/更新确认 |
| `HostPluginSettings.swift` | 宿主设置 keys、备份模型/导出/恢复、存储统计/清缓存、备选图标 helper |
| `HostPluginSettingsView.swift` | 设置区：备份与恢复 / 存储与缓存 / 外观主题 / 桌面图标 / 底部导航（已安装标签内 + 独立页） |
| `HostBuiltInModules.swift` | p12 证书签名内置模块 descriptor 桩（真界面由宿主闭包注入） |
| `HostPluginObjCBridge.swift` | 不链接宿主 Swift 模块的插件用的 ObjC 注册桥（UIViewController 界面） |

全部新文件，未改任何现有文件。iOS 15 安全（无 `NavigationStack` 等 iOS 16+ API）。

## 宿主集成（父任务接线时做）

1. 把本目录 12 个 `.swift` 加入 `LiveContainerSwiftUI` target。
2. 宿主 App target 链接参数加 `-Wl,-export_dynamic`，让直接引用
   `LCHostModuleRegistry` 的 Swift 插件能在 `dlopen` 时解析宿主符号；
   走 ObjC 桥的插件不需要。
3. 启动时（建标签栏之前，主线程）注册内置模块并加载插件：

```swift
// p12 证书签名：descriptor 桩在 HostBuiltInModules，真界面在此注入
LCHostBuiltInModules.registerCertSignModule {
    AnyView(LCCertSignView())
}
// 扫描 + dlopen 已启用且兼容的插件（禁用/不兼容的只列出不加载）
LCHostPluginLoader.shared.loadEnabledPlugins()
```

4. 标签栏改为从注册表生成（示意；现有 `LCTabView` 的
   `LCTabIdentifier` 选择绑定需要父任务决定如何与字符串 id 共存，
   例如容器/插件/LC设置仍硬编码、注册表标签插在中间，或整体换成
   `@State selectedModuleID: String`）：

```swift
ForEach(LCHostModuleRegistry.shared.tabModules) { module in
    module.makeRootView()
        .tabItem { Label(module.title, systemImage: module.systemImage) }
        .tag(module.id)
}
```

   顺序约定：容器 10、证书签名 20、插件 30、LC设置 90，
   插件模块建议 40–80。设置页同理读
   `LCHostModuleRegistry.shared.settingsModules`，
   每行 push `module.settingsView()`。
5. 在 LC 设置里加一行入口 push 管理界面（它不自带 `NavigationView`）。
   设置区已包含在管理界面的「已安装」标签里；想在 LC 设置单独放一份
   插件设置页也可以 push `LCHostPluginSettingsView()`：

```swift
NavigationLink("宿主插件") { LCHostPluginManagerView() }
```

6. 外观主题 / 底部导航的设置行只写 `UserDefaults`
   （keys 见 `HostPluginSettings.swift` 的 `LCHostSettingsKeys`），
   生效需要宿主根视图 / 标签栏读这些 keys，例如：

```swift
RootView()
    .preferredColorScheme(LCHostThemeMode.current().colorScheme)
    .accentColor(LCHostAccentColor.current().color)
// 标签栏读 showTabLabels / tabBarStyle / defaultTabID /
// rememberLastTab（+ lastTabID 回写），默认标签 id 见
// LCHostDefaultTab（容器/证书签名/插件/LC设置）。
```

   未接线前设置行照常保存、界面文案也明说「接线后生效」，不假装已生效。
7. 桌面图标走 `UIApplication.setAlternateIconName`，前提是
   Info.plist 的 `CFBundleIcons → CFBundleAlternateIcons` 声明了
   备选图标（图标文件也要进 bundle）；未声明时设置行显示不可用并
   说明原因，声明后自动列出。切换时 iOS 的系统确认弹窗无法关闭。

## 插件包格式

```
MyPlugin.lcplugin/            或 MyPlugin.framework/
    manifest.json
    MyPlugin                  Mach-O 可执行文件 / dylib
```

```json
{
  "id": "com.example.myplugin",
  "name": "My Plugin",
  "version": "1.0.0",
  "apiVersion": 1,
  "entryClass": "MyPluginEntry",
  "executable": "MyPlugin",
  "author": "Example",
  "description": "一句话说明",
  "iconSystemName": "puzzlepiece.extension",
  "capabilities": ["tab", "settings"],
  "minHostVersion": "3.8.15"
}
```

必填只有 `id / name / version / apiVersion / entryClass`。
`entryClass` 是 ObjC 运行时类名，作者须用 `@objc(MyPluginEntry)` 钉死，
不要依赖 Swift 模块限定名。`executable` 缺省取包名去扩展名，
且不允许 `../` 跳出包外。

入口类（链接宿主接口的 Swift 插件）：

```swift
@objc(MyPluginEntry)
final class MyPluginEntry: NSObject, LCHostPluginEntry {
    func register() {
        LCHostModuleRegistry.shared.register(
            id: "com.example.myplugin.main",
            title: "我的插件",
            systemImage: "puzzlepiece.extension",
            order: 40,
            placement: .tab,                 // .tab / .settings / .managerOnly
            capabilities: [.tab, .settings],
            source: .plugin(pluginID: "com.example.myplugin"),
            makeRootView: { AnyView(MyPluginRootView()) },
            makeSettingsView: { AnyView(MyPluginSettingsView()) })
    }
}
```

不链接宿主 Swift 模块的插件改走 `HostPluginObjCBridge.swift` 里注释的
ObjC 桥（`NSClassFromString("LCHostPluginBridge")` + 同名协议声明，
界面给 `UIViewController` 工厂闭包），落点是同一个注册表。

## 加载与启停语义

- 扫描顺序：`<App>.app/Frameworks/*.framework` 先，
  `Documents/Plugins/*.lcplugin|*.framework` 后；
  同 id 时内嵌版胜出，Documents 版标为重复不加载。
  没有 `manifest.json` 的 framework 直接跳过——不会因为内嵌了
  某个 framework 就去 `dlopen` 它。
- 兼容门在加载前：`apiVersion` 高于宿主（当前 v1）或低于最低支持版、
  或 `minHostVersion` 高于宿主版本 → 列为「不兼容」，不加载。
- 加载 = `dlopen(RTLD_NOW|RTLD_LOCAL)` →
  `NSClassFromString(entryClass)` → 实例化 → `register()`（主线程，
  每进程每插件一次）。入口实例被宿主持有。
- **禁用名单持久化**（`UserDefaults` 键
  `LCHostPluginLoader.disabledPluginIDs.v1`）：禁用立即隐藏该插件的
  模块并阻止下次启动加载；已 `dlopen` 的代码无法安全卸载
  （Swift/ObjC 类与静态初始化器），句柄永不 `dlclose`，
  彻底停用要重启。模块级开关同理持久化
  （`LCHostModuleRegistry.disabledModuleIDs.v1`）。
- 导入（管理界面文件选择器）接受 `.lcplugin` / `.framework`
  文件夹和 `.zip`，校验 manifest（含可执行文件存在）后复制进
  `Documents/Plugins`，且**默认禁用**——导入文件不等于同意运行
  代码，启用时有确认弹窗。单个 `.dylib` 不支持。zip 接受两种
  布局：① bundle 内容直接打在 zip 根目录（装为
  `<zip名>.lcplugin`）；② zip 内一个 `.lcplugin`/`.framework`
  目录（可套一层外壳文件夹）。一个 zip 里多个插件包、没有
  manifest、加密/ZIP64/多分卷、路径穿越或符号链接条目一律拒绝；
  条目 CRC32 全校验，解压总量与条目数有上限（防 zip bomb）。
- 删除仅限 Documents 插件；内嵌插件随 App 签名不可删；
  本进程已加载的插件须先禁用并重启后才能删。
- 模块 id 冲突：先注册者胜，插件不能顶掉内置模块
  （如证书签名）或别的插件的模块；同来源重复注册是替换
  （宿主用它把证书签名占位换成真界面）。

## 插件源 / 商店

插件页顶部「已安装 / 商店」双标签，头部显示已启用计数
（ready/loaded 的插件数 / 已安装总数，重复 id 不计）与
`API v1` 标签。「已安装」里有「导入本地插件」与「前往商店」入口。

插件源是用户自己添加的 **HTTPS** `index.json` 地址，**没有内置源**。
格式（顶层直接给条目数组也接受）：

```json
{
  "name": "示例插件源",
  "version": 1,
  "plugins": [
    {
      "id": "com.example.myplugin",
      "name": "My Plugin",
      "version": "1.0.0",
      "apiVersion": 1,
      "author": "Example",
      "description": "一句话说明",
      "iconSystemName": "puzzlepiece.extension",
      "downloadURL": "https://example.com/MyPlugin-1.0.0.zip",
      "sha256": "<zip 文件的 64 位十六进制 SHA256>",
      "sizeBytes": 123456,
      "minHostVersion": "3.8.15",
      "homepageURL": "https://example.com/myplugin"
    }
  ]
}
```

- `id / name / version / apiVersion / downloadURL / sha256` 必填；
  下载地址必须 HTTPS、sha256 必须 64 位十六进制，不合规的条目
  被忽略并在源行下标注数量，不拖垮整个 index。
- index 与下载都强制 HTTPS（含重定向后降级拒绝）、HTTP 200；
  index 上限 4 MB，下载上限与 zip 导入一致（512 MB）。
- 安装流程：确认弹窗（来源/版本/SHA256 前缀/无沙盒警告）→
  下载到 `Caches/HostPlugins/Downloads` → 校验大小（index 声明时）
  与 **SHA256，不符拒绝安装** → 走加载器 zip 导入，**默认禁用**，
  启用仍要回「已安装」确认。下载可取消。
- 已装同 id 且 index 版本更高时按钮是「更新」：新包先完整校验
  （含 manifest id 一致）才替换旧包，更新后同样默认禁用；
  本进程已加载的插件须先禁用并重启才能更新；内嵌插件不可更新。
- index 成功拉取后缓存到 `Caches/HostPlugins/IndexCache`；
  刷新失败时列表用缓存并标「缓存」，错误原因显示在源行下。
- 信任模型说清：HTTPS + SHA256 只保证下载文件与源发布的一致
  （防传输篡改/文件被换），不保证插件本身安全。源可信度 =
  用户对源运营者的信任，界面文案也是这么写的。

## 备份与恢复 / 存储与缓存

设置区在「已安装」标签下半部（或独立页 `LCHostPluginSettingsView`）：

- **备份与恢复**：导出/分享/导入 JSON。内容 = 插件清单
  （id/名称/版本/位置/启停）+ 禁用名单（插件级 + 模块级，
  含未安装的 id）+ 插件源 URL + 宿主设置（主题/强调色/底栏/
  备选图标名）。**不含插件本体、不含证书密码。**恢复时：
  启停状态应用（新禁用立即隐藏模块；新启用**不在恢复时
  dlopen**，下次启动加载）、源列表替换（非 HTTPS 跳过并计数）、
  设置写回 UserDefaults、图标在当前构建声明过时才尝试切换。
  备份里未安装的插件会列名提示，其禁用状态照样记录，
  以后装回不会自动启用。格式版本高于当前支持时拒绝恢复。
- **存储与缓存**：统计 `Documents/Plugins`（插件存储）、
  内嵌插件（随 App、不可清理，单列）、`Caches/HostPlugins`
  （插件缓存：index 缓存 + 下载暂存），并逐插件列大小。
  「清除缓存」只删缓存目录，不动已安装插件与启停状态；
  清完离线时插件源列表需重新联网获取。
- **外观主题 / 桌面图标 / 底部导航**：主题模式（跟随系统/浅色/
  深色）、强调色、显示标签文字、标签栏样式、记住上次标签、
  默认启动标签均为 UserDefaults 行（keys 见宿主集成第 6 条，
  宿主读了才生效，文案明说）；桌面图标是真功能但受
  Info.plist 声明限制（见第 7 条），无声明时诚实显示不可用。

## 安全与签名（管理界面里也写了）

- **同进程、无沙盒**：插件与宿主同权限，能读写宿主文件与钥匙串、
  能联网。`capabilities` 只是声明与展示，**不构成任何限制**。
  只装完全信任来源的插件。
- **发行 / p12 共享证书**：宿主没有 `get-task-allow`，库校验生效，
  安装后塞进 `Documents/Plugins` 的插件一般会 `dlopen` 失败
  （加载器会把这类 dyld 报错翻成中文说明）。这类插件必须
  **内嵌进 App 的 `Frameworks` 并用同一证书整体重签**，
  让宿主与插件一起被封印。开发证书签名时限制较松，
  所以「开发版能丢进去、p12 版不行」是预期行为，不是 bug。
- 插件崩溃 = 宿主崩溃；插件卡死 `register()` = 启动卡死。
  MVP 不做看门狗，靠禁用名单自救：禁用后重启即不加载。

## MVP 未做

- 插件间依赖、权限弹窗逐项授权（无沙盒前提下授权也只是君子
  协定）、崩溃隔离、商店自动更新检查（刷新源后手动点更新）、
  下载进度百分比（只有进行中状态 + 取消）。
- 内置默认插件源（刻意不做：源由用户添加，避免替用户背书来源）。
- `LCTabView` / LC 设置 / 主题与底栏 keys 的实际接线
  （本目录只提供界面与 keys，宿主集成见上）。
