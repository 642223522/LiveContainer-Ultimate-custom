# LiveContainer 3.8.14 Ultimate 内置 StikJIT 2.0.1 与脚本配置教程

本版本在 LiveContainer 3.8.14 内部直接整合了 **StikJIT 2.0.1**（`StikJIT.xcframework`，支持 iOS 17.4 ~ iOS 26/27 及最新 5 文件 Cryptex DDI 格式），并通过已有扩展 `LiveProcess.appex` 以独立辅助进程方式完成调试附加，**无需安装外置 StikDebug，无需 LiveContainer2，且零额外 App ID 消耗**。

---

## 一、前置准备（仅首次配置一次）

### 1. 开启开发者模式（Developer Mode）
- 前往系统 **设置 -> 隐私与安全性 -> 开发者模式**，确保已开启。

### 2. 安装并配置 LocalDevVPN
- 本阶段保留独立安装的 **LocalDevVPN**（无需把 VPN 强行内置）。
- 安装后在 LocalDevVPN 内导入一次配对文件并测试可正常开启（建立 `10.7.0.x` 本地隧道）。
- **自动化衔接（无固定等待）**：当您从 LiveContainer 启动需要 JIT 的游戏时：
  - 若 LocalDevVPN 隧道已连接：直接原地启动游戏，不跳转任何外部应用。
  - 若 LocalDevVPN 未连接且手机已安装 LocalDevVPN：自动调用官方协议 `localdevvpn://enable?scheme=livecontainer` 唤起连接；连接完成后 LocalDevVPN 立即回调 LiveContainer，LiveContainer 收到前台唤醒事件后**零延迟立即继续启动游戏**（全程无任何 `sleep` 固定等待）。

### 3. 配置配对文件（支持 iOS 27 手机端免电脑自配对！）

前往 LiveContainer -> **设置 -> JIT -> iOS 27 本机无线自配对（免电脑）**（或进入 **设置 -> 性能与 JIT 中心**）：

#### 方式 A：iOS 27 手机端本机无线自配对（最推荐，免电脑、免额外 App）
1. 确保 iPhone 已连接 Wi-Fi，且已开启系统 **设置 -> 隐私与安全性 -> 开发者模式**。
2. 打开 **iOS 27 本机无线自配对（免电脑）**，建议保持 **「配对完成后自动同步到内置 SideStore」** 与 **「后台静音保活」** 开启，点击 **「开始本机无线自配对」** 并允许本地网络与通知权限。
3. 切到系统 **设置 -> 隐私与安全性 -> 开发者模式**，滑到底部点击 **「与 LiveContainer 配对 / Pair with LiveContainer」**。
4. 顶部通知横幅与灵动岛会立即显示 **6 位配对验证码**，在系统设置中输入该配对码。
5. 收到「本机自配对完成」通知后返回 LiveContainer：
   - 合法的 **RemotePairing（`private_key` + `public_key` + `identifier`）** 配对文件已自动保存至 `Documents/StikJIT/pairingFile.plist`（受 iOS 数据保护加密存储），并同步至内置 SideStore (`SideStore/Documents/PairingFile_RemoteRP.plist`)；
   - 如需同步给 **LocalDevVPN**，点击页面中的 **「导出 / 分享配对文件」** 直接发送到 LocalDevVPN 即可。

#### 方式 B：自动复用或手动导入已有 RemotePairing 文件
- **自动扫描复用**：内置 StikJIT 会按优先级自动查找并优先识别 **RemotePairing** 格式：
  1. `Documents/StikJIT/pairingFile.plist`
  2. `SideStore/Documents/PairingFile_RemoteRP.plist`
  3. `SideStore/Documents/ALTPairingFile.mobiledevicepairing`
  4. `SideStore/Documents/PairingFile_Lockdown.plist` 及 SideStore 无线配对生成的 `*_RPPairing.plist`
- **手动导入 / 一键复用**：也可在 **性能与 JIT 中心** 点击「一键复用内置 SideStore 配对文件」或手动导入 `.plist` / `.mobiledevicepairing`。
- **格式说明**：StikJIT 2.0.1 原生使用 **RemotePairing** 格式；若检测到的是旧版 Lockdown 格式，界面会明确提示并引导使用本机无线自配对一键生成 RemotePairing 文件。
- **隐私安全**：所有配对文件仅保存在设备本地沙盒中，绝不上传至 GitHub、第三方服务器或写入脱敏日志。

### 4. 检查与准备开发者磁盘镜像（DDI）
在 **性能与 JIT 中心** 点击 **「测试内置 JIT / 检查并准备 DDI」**：
- 内置 StikJIT 2.0.1 会通过 `LiveProcess` 辅助进程检测 `10.7.0.1` 连通性、查询系统 DDI 挂载状态、识别设备 **TXM / SPTM** 状态。
- 若未挂载 DDI，将自动匹配当前系统版本下载合法 DDI（包括 iOS 26.4+/27 的 5 文件 Cryptex 格式），缓存于本地 `SideStore/Documents/DMG` 并自动挂载。
- 后续再次启动游戏时将直接复用缓存，不重复下载。
- 若系统升级后出现 DDI 不匹配错误，点击 **「重置 DDI 缓存」** 即可清空重新获取。

---

## 二、JIT 引擎选择与普通游戏 / JIT 游戏分流

1. 进入 **设置 -> JIT -> JIT 启用器（JIT Enabler）**：
   - **Ultimate 版默认优先选中**：`内置 StikDebug（自动匹配游戏脚本）`（同时提供 `StikJIT (内置)`）。
   - **备用选项完整保留**：`StikDebug (外置备用)`、`StikDebug (Another LiveContainer/Multitask)`、`StosDebug`、`SideStore`、`JitStreamer-EB`、`SideJITServer`。
2. **模拟器内直接检测与一键触发内置 StikDebug（单任务 + 多任务全支持）**：
   - 在 LiveContainer 内运行的模拟器（如 MeloNX、DolphiniOS、Manic EMU、Folium、Provenance、RetroArch、PPSSPP、Flycast、UTM、ARMSX2、Amethyst/PojavLauncher 等），即使**手机未安装外置 StikDebug**，其内部调用 `canOpenURL("stikdebug://")` / `openURL("stikdebug://...")` 也会被自动识别并路由到内置 StikDebug / StikJIT 2.0.1 引擎（支持单任务与多任务浮窗模式，多任务下自动转发至宿主 LiveContainer 执行）。
   - 若你从旧版原版 LiveContainer 升级且设置仍停留在外置 StikDebug，当本机未安装独立 StikDebug 时会自动无缝兜底到内置引擎；如本机已安装独立 StikDebug 则继续尊重外置选择。
   - 对 iOS 26 / 27 TXM 设备，交互式脚本（`universal.js` / `legacy.js`）会在包装前自动核验真实 TXM 状态并匹配对应模拟器脚本；若启动阶段已附加交互式脚本，模拟器启动后再次请求 `stikdebug://` 也会安全幂等返回，避免重复附加报错。
3. **智能按需分流**：
   - 直接读取每款游戏原有的 **以 JIT 启动（`isJITNeeded`）** 开关及快捷指令 `&jit=true/false` 参数。
   - **普通游戏（关闭 `isJITNeeded`）**：完全不初始化、不拉起 StikJIT 引擎，零额外开销直接启动。
   - **JIT 游戏（开启 `isJITNeeded`）**：按真实事件回调顺序完成：
     1. 检查 `get-task-allow` 签名与配对文件有效性
     2. 检测 LocalDevVPN（未连则自动唤起并在回调后立刻恢复）
     3. 释放启动器内存缓存（可选）并重启至目标游戏上下文
     4. 由 `LCBootstrap` 拉起独立辅助进程 `LiveProcess.appex` 加载 `StikJITHeadless.framework`
     5. 检查/准备 DDI -> 附加调试会话 -> 执行该游戏对应的 JIT 脚本
     6. 确认 `CS_DEBUGGED` 标志在主进程真实生效
     7. 辅助进程立即退出释放全部内存与 CPU，进入游戏主入口。

---

## 三、单游戏专属 JIT 脚本管理（iOS 26 / 27 TXM 适配）

每款游戏可独立设置专属 JIT 脚本，绝不强制所有游戏共用同一脚本：

- **入口 1**：首页长按某游戏 -> **设置** -> 开启 **以 JIT 启动** -> 点击 **「编辑 / 选择此游戏的 JIT 脚本」**。
- **入口 2**：**设置 -> 性能与 JIT 中心 -> 管理各游戏 JIT 脚本**，集中查看并编辑全部游戏脚本。

支持以下模式：
1. **`universal.js`（默认推荐）**：适配 iOS 26 / iOS 27 带 TXM / SPTM 设备的通用脚本；同时完美兼容外置 StikDebug 切换。
2. **`legacy.js`**：兼容依赖旧版脚本协议的游戏或模拟器。
3. **自定义脚本**：支持从「文件」App 导入 `.js` 文件，或直接在 App 内置代码编辑器中修改并保存（自动 Base64 编码存储）。
4. **一键恢复默认**：随时可点击 **「恢复默认 (universal.js)」**。
5. **全局强制执行脚本（Force Script）**：在「性能与 JIT 中心」提供开关，供需要强制在非 TXM 或特殊 iOS 27 环境下执行脚本的游戏调试使用。

---

## 四、常见问题排查

| 现象 | 排查步骤 |
| :--- | :--- |
| 提示 `get-task-allow` 缺失 | 请使用 SideStore 或个人开发者证书重新签名，不能使用企业/分发证书 |
| 提示 `Unreachable` / 连接 `10.7.0.1` 超时 | 确认 LocalDevVPN 已开启、系统「开发者模式」已打开，且无线网络/蜂窝未被其他 VPN 抢占 |
| 提示 `LiveProcess.appex` 缺失 | 使用 SideStore 重装本 IPA 时务必勾选「保留扩展（Keep App Extensions）」 |
| 提示 DDI 挂载失败 / 版本不匹配 | 在「性能与 JIT 中心」点击「重置 DDI 缓存」，确认手机可访问互联网后重新点击「测试内置 JIT / 检查并准备 DDI」 |
| 内置 StikJIT 在新测试版 iOS 27 暂不可用 | 立即在「设置 -> JIT」中切换为 `StikDebug (外置备用)`，或覆盖安装 `Performance` 备用版 |
