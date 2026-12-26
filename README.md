# LiveContainer 3.8.15 Ultimate（三合一增强版）

<p align="center">
  <strong>LiveContainer 3.8.15 + 完整中文汉化补丁版 SideStore 0.7.0 + 内置 StikDebug 3.3.0 / StikJIT 2.0.1 三合一单槽位增强版</strong>
</p>

<p align="center">
  <a href="https://github.com/123huaiyy/LiveContainer-Ultimate/releases/latest">
    <img src="https://img.shields.io/github/v/release/123huaiyy/LiveContainer-Ultimate?label=%E6%9C%80%E6%96%B0%E5%8F%91%E8%A1%8C%E7%89%88&color=2ea44f" alt="Latest Release" />
  </a>
  <a href="https://github.com/123huaiyy/LiveContainer-Ultimate/releases/latest">
    <img src="https://img.shields.io/github/downloads/123huaiyy/LiveContainer-Ultimate/total?label=%E6%80%BB%E4%B8%8B%E8%BD%BD%E9%87%8F&color=007ec6" alt="Downloads" />
  </a>
  <img src="https://img.shields.io/badge/iOS-17.4%20~%2026%20%2F%2027-blueviolet" alt="iOS Support" />
  <a href="./LICENSE">
    <img src="https://img.shields.io/badge/License-AGPL--3.0-orange" alt="AGPL-3.0" />
  </a>
</p>

基于官方 **LiveContainer 3.8.15 (`5e25b29`)**（已切换原生 `Security.framework` 签名器，移除 `ZSign` 与 `OpenSSL`）、源码补丁版 **SideStore `0.7.0+6c257acf`**（含 `iloader` 配对文件修复与 URL Scheme 校验修复、`SideSign@752d1ef6`）与 **StikDebug `3.3.0` / StikJIT `2.0.1`** 源码级深度整合，仅占用 **1 个免费开发者侧载 App 名额**，**零额外 App ID 消耗**。精简保留两大官方发行版：**Ultimate 主力版** 与 **Ultimate-ThemeMod 内置主题与 Mod 零闪烁版**。

---

## 立即下载（Downloads）

前往 [**Releases 页面**](https://github.com/123huaiyy/LiveContainer-Ultimate/releases/latest) 或直接点击下方链接下载（均由 GitHub Actions `Xcode 27.2 / iOS 27.2 SDK` 源码编译并通过二进制与结构自动化取证校验）：

| 版本 | 文件大小 | 定位与适用场景 | 直接下载 |
| :--- | :---: | :--- | :---: |
| **Ultimate 主力版（纯净三合一）** | `~78 MB` | **原版界面全功能主力版**：LiveContainer 3.8.15（原生 `Security.framework` 签名 + 设置页「后台保活」+ 21 种语言统一本地化）+ 完整原生 `ibtool` 编译 21 语种 SideStore 0.7.0 (`6c257acf`) + 完整内置 StikDebug 3.3.0（含 408 条补丁翻译 & `sing-box` 适配）& 无头 StikJIT 2.0.1（含内置离线 DDI） + 代理回环优先 / 一键无损覆写配置 / LocalDevVPN 兜底 + 一键刷新 SideStore + 本机无线自配对 + 游戏模式 + 三项内存权限保留 | [下载 Ultimate.ipa](https://github.com/123huaiyy/LiveContainer-Ultimate/releases/latest/download/LiveContainer-SideStore-3.8.15-Ultimate.ipa) |
| **Ultimate-ThemeMod（内置主题 + Mod 零闪烁版）** | `~81 MB` | **在 Ultimate 主力版基础上原生内嵌最新优化版美化与 Mod 模块**：内置 [`LCAnimeTheme v1.4.3`](https://github.com/123huaiyy/LCAnimeTheme/releases/tag/v1.4.3)（自带默认要乐奈主题包 `KanameRana_Default.lctheme`，长按菜单已完整对齐原版 LC 并保留全部美化功能 + 空闲省电优化）与 [`LCModHub v1.6.3`](https://github.com/123huaiyy/LCModHub/releases/tag/v1.6.3)（零轮询低功耗悬浮胶囊 + Steam 创意工坊/N网/香蕉网与多游戏适配）。**启动第 1 帧直接进入二次元主题界面、零原版闪烁过渡**；在设置页及主题设置左上角均提供一键开关，随时无损切回纯原版界面或隐藏 Mod 悬浮球 | [下载 Ultimate-ThemeMod.ipa](https://github.com/123huaiyy/LiveContainer-Ultimate/releases/latest/download/LiveContainer-SideStore-3.8.15-Ultimate-ThemeMod.ipa) |
| **SHA-256 校验清单** | `~200 B` | 两个正式版 IPA 的 SHA-256 完整性校验文件 | [下载 SHA256SUMS.txt](https://github.com/123huaiyy/LiveContainer-Ultimate/releases/latest/download/SHA256SUMS.txt) |

---

## 核心特性

### 1. 真正三合一，零额外 App ID 消耗
- **单 App 槽位**：将 **LiveContainer 3.8.15** + **SideStore 0.7.0** + **StikDebug 3.3.0 / StikJIT 2.0.1** 整合为单个 IPA，免费个人 Apple ID 仅占 1 个应用槽位。
- **原生 `Security.framework` 签名器（3.8.15 升级）**：同步上游 LiveContainer 3.8.15，以苹果原生 `Security.framework` + `SwiftASN1` 替代旧版 `ZSign` 与 `OpenSSL`，包体更精简、签名与证书校验更原生；内置 SideStore 底部信息栏同步支持显示设备型号，并合并最新 `iloader` 配对文件修复（`6c257acf`）。
- **零新增扩展**：复用原版既有的 `LiveProcess.appex` 承载辅助进程，严格保持原版 4 个 `.appex`（共 5 个 App ID），完整保留原始 Bundle ID `com.kdt.livecontainer`，支持从原版或其他版本无损覆盖升级。

### 2. Ultimate-ThemeMod：零闪烁原生内嵌美化 + Mod 工坊（可随时切回原版）
- **第 0 帧宿主级直出（零闪烁）**：告别传统手动向 `Tweaks/` 注入 `.dylib` 时“先闪一下原版界面再弹出美化界面”的割裂感。`LiveContainerSwiftUIApp.init()` 在渲染首帧前同步初始化内嵌的 `LCAnimeTheme.dylib`、`LCModHub.dylib` 并自动部署默认主题包 `KanameRana_Default.lctheme`，SwiftUI `LCAppListView` 直接原生挂载 `LCATLauncherViewController`，开屏即美颜。
- **随时双向无损切换原版**：
  - 在 **设置 → 内置主题与 Mod 模块** 中关闭 **「启用二次元美化界面（关掉即切回原版）」**，或在二次元主题设置页左上角点击 **「切回原版」**，立即切回纯粹的 LiveContainer 原版 UI；随时再打开即可秒回美化主题。
  - 在同一设置分组中可独立开关 **「启用 Mod 工坊悬浮球（LCModHub）」**，实时生效无需重启。
- **零冲突升级**：此前在 `Tweaks/` 目录手动放入过 `LCAnimeTheme.dylib` / `LCModHub.dylib` 的用户，升级至 `Ultimate-ThemeMod.ipa` 后可清理 `Tweaks/` 中的重复文件。

### 3. 完整原生 `ibtool` 编译的 SideStore 0.7.0 简体中文汉化（`zh-Hans`）
- **Storyboard / XIB 原生编译本地化**：通过 Apple `ibtool --strings-file` + `ibtool --compile` 将 SideStore 全部 8 个 Storyboard / XIB（`Main`、`Settings`、`Authentication`、`Sources`、`InstalledAppsCollectionHeaderView`、`UpdateCollectionViewCell`、`AboutPatreonHeaderView`、`SettingsHeaderFooterView`）原生编译至 `zh-Hans.lproj/`（并将原英文移至 `en.lproj/`），彻底解决底部标签栏（`新闻 / 软件源 / 浏览 / 我的应用 / 设置`）、设置页列表（`名称 / 邮箱 / 账号类型 / 支持团队 / 更换应用图标 / 后台自动刷新 / 刷新时防止息屏 / 允许 Siri 刷新应用...`）等静态界面不生效的问题。
- **全量文本 + SwiftUI 页面汉化**：包含 1,270 条 `plutil -lint` 校验通过的简体中文翻译（555/555 全量 `NSLocalizedString` + 715 条 SwiftUI / 动态提示词条），并对 10 个 SwiftUI 设置子页（开发者选项、实验性功能、配对文件管理与详情、证书详情、Anisette 数据、SideSign 配置、Info.plist 自定义、健康检查等）源码级补全本地化绑定。中文系统全界面中文，英文系统保持原版英文。

### 4. 代理本地回环优先 + 一键无损覆写配置 + LocalDevVPN 兜底
- **真实握手检测（零误报）**：采用 **UDP 回环 + TCP `10.7.0.1:62078` 真实 `lockdownd` 握手**双重检测。代理软件已配通 `10.7.0.1` 回环时，直接开启 JIT 或执行「一键刷新全部应用（`sidestore://refreshall`）」，**完全不打断正在运行的加速器 / 翻墙节点**；仅当回环未通时才自动调用 LocalDevVPN 兜底，连接返回后零延迟继续。
- **纯增量一键覆写配置（绝不影响翻墙能力）**：仓库 [`loopback-overrides/`](./loopback-overrides/) 与 App 内 **「本地回环检测与代理共存指南」** 提供支持原生 L3 回环反射的代理专属纯增量覆写/插件/模块（**仅追加 `10.7.0.1` 回环反射，绝不修改你的订阅节点、代理组与分流规则**），支持一键唤起代理软件导入、复制直链或离线文件导出：
  - **ClashMi / Mihomo**：[`clashmi-mihomo-loopback.yaml`](./loopback-overrides/clashmi-mihomo-loopback.yaml)
  - **Stash**：[`stash-loopback.stoverride`](./loopback-overrides/stash-loopback.stoverride)
  - **Loon**：[`loon-loopback.plugin`](./loopback-overrides/loon-loopback.plugin)
  - **Surge**：[`surge-loopback.sgmodule`](./loopback-overrides/surge-loopback.sgmodule)
  - **Karing**：原生 TUN 填入 `Loopback Address: 10.7.0.1`
  - *注：Shadowrocket（小火箭）与 Quantumult X 的 TUN 内核目前不支持通过模块对 `10.7.0.1` 做三层包反射，继续使用小火箭时保持默认「本地回环优先 + LocalDevVPN 兜底」策略即可（已开 JIT 的游戏切回小火箭不会掉 JIT）。*
- **纯蜂窝流量使用指引**：内置纯流量下开启「蜂窝网络刷新」/ 飞行模式 / 个人热点的完整说明。

### 5. 双引擎内置 JIT + 模拟器内置检测兼容 + 本机无线自配对 + 三项内存权限保留 + 游戏模式
- **双引擎内置 JIT 与模拟器全场景兼容**：完整内置 **StikDebug 3.3.0**（`StikDebugApp.framework`）与无头 **StikJIT 2.0.1**（`StikJITHeadless.framework`，支持 iOS 17.4 ~ iOS 26/27 及 5 文件 Cryptex DDI）。
  - 修复客体模拟器内调用 `stikdebug://` / `stikjit://` 时因 `NSBundle.mainBundle` 被覆盖导致付费证书/自定义 Bundle ID 找不到 `LiveProcess.appex` 的问题；
  - 完善单任务与多任务（`LiveProcess` 自动转发宿主）双模式拦截，兼容 `enable-jit` / `enableJIT` / 裸 `stikdebug://` / 旧版 `openURL:`，未装外置 StikDebug 时自动无缝兜底到内置引擎；
  - 交互式脚本包装前先探测真实 TXM/SPTM 状态（杜绝 iOS 26/27 设备误注入 `hasTXM() == false`），内置防重复 `vAttach` 保护，并扩展支持 MeloNX、DolphiniOS、Manic EMU、Folium、Cytrus、Azahar、Provenance、RetroArch、PPSSPP、Flycast、UTM、ARMSX2、Amethyst/PojavLauncher 等主流模拟器的名称与 Bundle ID 自动匹配。
- **未开 LocalDevVPN 底部液态玻璃零卡顿**：拆分无网络探测的轻量诊断接口，将 `10.7.0.1` 回环探测与配对状态检查全面移至后台异步执行，并对设置页所有 `NavigationLink` 目标页启用懒加载，彻底消除未开 LocalDevVPN 时切换底部液态玻璃 Tab 的主线程卡顿。
- **原生本机无线自配对（`StikPairFFI`）**：内置 Rust 编译的 `StikPairFFI.xcframework`，iOS 26/27 设备端免电脑完成无线自配对并一键同步至内置 SideStore / 导出给 LocalDevVPN。
- **三项内存权限源码级保留 + 免费账号优雅回退**：移植 `SideSign` 权限保留补丁（`increased-memory-limit`、`extended-virtual-addressing`、`increased-debugging-memory-limit`）与免费开发者账号 `FetchProvisioningProfilesOperation` 两级自动回退。
- **系统游戏模式 & 性能与 JIT 中心**：默认支持 `LSSupportsGameMode` / `GCSupportsGameMode` / ProMotion 高刷，并在设置页顶部集中提供内存与权限核对、回环实测、配对与 DDI 管理、脚本库与脱敏诊断报告导出。

---

## 快速安装指南

> 完整图文步骤与排错说明请查阅 `docs/` 目录下的详细文档：
> - [安装、升级与安全回退教程](docs/安装教程.md)
> - [内置 JIT、本机无线自配对与脚本配置教程](docs/JIT配置教程.md)
> - [三项内存权限原理与真机核对教程](docs/内存权限验证教程.md)
> - [修改前后对比与编译取证报告](docs/修改前后对比与编译测试报告.md)

1. **选择并下载 IPA**：
   - 喜欢原版纯净界面：下载 [`LiveContainer-SideStore-3.8.15-Ultimate.ipa`](https://github.com/123huaiyy/LiveContainer-Ultimate/releases/latest/download/LiveContainer-SideStore-3.8.15-Ultimate.ipa)。
   - 想要开箱即用二次元主题 + Mod 工坊零闪烁启动（且可随时切回原版）：下载 [`LiveContainer-SideStore-3.8.15-Ultimate-ThemeMod.ipa`](https://github.com/123huaiyy/LiveContainer-Ultimate/releases/latest/download/LiveContainer-SideStore-3.8.15-Ultimate-ThemeMod.ipa)。
2. **安装 / 无损覆盖升级**：
   - 已有 LiveContainer+SideStore 的用户，直接通过内置 SideStore 导入本 IPA 覆盖安装即可（**保留全部已安装游戏、存档与容器**）。
   - **关键提示**：安装或刷新时若弹窗询问是否保留扩展，**务必选择「保留扩展（Keep App Extensions）」**。
3. **首次配置**：
   - 确保系统 **设置 → 隐私与安全性 → 开发者模式** 已开启。
   - 打开 LiveContainer → **设置 → 性能与 JIT 中心**：可一键导入对应代理软件的本地回环无损覆写（或使用 LocalDevVPN 兜底）、同步/生成配对文件，并点击「一键检测回环并刷新 SideStore」。

---

## 从源码自行构建

本仓库内置完整 GitHub Actions 云端构建流水线（[`.github/workflows/build-ultimate.yml`](.github/workflows/build-ultimate.yml)），会自动拉取上游依赖、应用 `SideStorePatches/` 补丁、使用原生 `ibtool` 编译中文 Storyboard/XIB、编译 `StikPairFFI` Rust XCFramework、拉取内嵌 `LCAnimeTheme` / `LCModHub` 发行件、打包双版本 IPA 并执行 [`scripts/verify_ipas.py`](scripts/verify_ipas.py) 全链路二进制取证校验：
1. Fork 本仓库。
2. 在仓库的 **Actions → Build LiveContainer 3.8.15 Ultimate (Ultimate & Ultimate-ThemeMod)** 中点击 **Run workflow** 即可自动生成 `Ultimate.ipa`、`Ultimate-ThemeMod.ipa` 与 `SHA256SUMS.txt`。

---

## 致谢与开源协议

本项目基于以下优秀开源项目构建与整合，特此致谢：
- [LiveContainer](https://github.com/LiveContainer/LiveContainer)（AGPL-3.0）
- [SideStore](https://github.com/SideStore/SideStore) & [SideSign](https://github.com/SideStore/SideSign)（含 `cb93ka/SideSign` 内存权限保留思路）
- [StikDebug / StikJIT](https://github.com/StephenDev0/StikDebug) & [idevice](https://github.com/jkcoxson/idevice)
- [LCAnimeTheme](https://github.com/123huaiyy/LCAnimeTheme) & [LCModHub](https://github.com/123huaiyy/LCModHub)

> **隐私与安全声明**：本仓库不包含任何个人 Apple ID 凭据、证书、配对文件或设备敏感信息。所有配对文件与证书均仅保存在用户设备本地沙盒中。本项目遵循上游 [**GNU Affero General Public License v3.0 (AGPL-3.0)**](./LICENSE) 开源协议。

---

## 缝合怪 V32（本分支）

原版 LiveContainer 3.8.16 干净底 + Gnoix JIT 块移植（AGPL-3.0，见
[THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)）：隧道（RemotePairing /
CoreDeviceProxy 双路由、动态端口发现、双心跳、子服务自愈）、DDI
（Cryptex/Personalized 运行时下载挂载）、enableJIT、TXM 常驻调试器。
自研 StikPairFFI 已删除，单 idevice 副本（`Vendor/IDevice.framework`，
MIT，dlopen）。无 SideStore/StikDebug/DDI 本体/皮肤/ModHub/QuickSwitcher，
ID 登录已删，无 Gnoix 官方 Anisette 节点。未签名 IPA，免费额度构建。
