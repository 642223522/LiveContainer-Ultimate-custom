# HostJIT — host-side DDI / JIT / cellular refresh

New files only; nothing in the existing tree was edited to add this module.
`LiveContainerSwiftUI` is a `PBXFileSystemSynchronizedRootGroup` in
`LiveContainer.xcodeproj`, so this folder is picked up by the target without
a project-file edit. All code is iOS 15-safe (the built-in JIT path itself
still requires iOS 17.4+, enforced at runtime).

| File | What it is |
|---|---|
| `DDIDownloadManager.swift` | `LCHostDDIManager` — DDI download/cache, replaces embedded `BundledDDI/` |
| `HostJITEnabler.swift` | `LCHostJITEnabler` — typed wrapper over the existing StikJITHeadless/xcframework path; external `stikdebug://` fallback only |
| `CellularRefreshCoordinator.swift` | `LCCellularRefreshCoordinator` + `LCCellularRefreshSettings` — host-side TurnOffData/TurnOnData cellular refresh |
| `README.md` | This file: integration wiring + removal/rewire audit |

## 1. DDI download/cache (`LCHostDDIManager`)

- Suite by OS: iOS 26.4+/27+ → `Xcode_iOS_DDI_Cryptex` (5 files:
  `BuildManifest.plist`, `Image.dmg`, `Image.dmg.trustcache`,
  `Image.dmg.cryptex_info`, `Image.dmg.root_hash`); iOS 17.4–26.3 →
  `Xcode_iOS_DDI_Personalized` (3 files). Below 17.4: typed
  `unsupportedOSVersion` error. Same rule as
  `LCPairingFileManager.deviceUsesCryptexDDI` /
  `LCDeviceUsesCryptexDDI()` in the spawner.
- Sources per file, in order:
  1. `https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/<suite>/<file>`
  2. `https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/PersonalizedImages/<suite>/<file>`
     (fallback; jsDelivr's GitHub CDN refuses files over ~20 MB, so a large
     `Image.dmg` may fail there — recorded in the error, raw stays
     authoritative. This is also the same upstream the CI BundledDDI fetch
     in `.github/workflows/build-ultimate.yml` uses, via
     `github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages`.)
- Cache: `Application Support/HostJIT/` is the `ddiPath` (the
  "DMG-equivalent"); the materialized suite lives in `HostJIT/DDI/` — exactly
  the `<ddiPath>/DDI/` layout `StikJIT.DDIPaths.default(in:)` expects — plus
  a per-suite archive in `HostJIT/Suites/<suite>/` (survives OS suite
  switches) and `ddi-metadata.json` (suite, per-file source, date).
- Checks before anything replaces the live cache: HTTP 200, Content-Length
  cross-check, per-file size bounds (sanity ranges, not pinned bytes),
  HTML/JSON soft-404 rejection, `BuildManifest.plist` must parse as a plist,
  Cryptex leftovers forbidden in a Personalized directory (mirrors
  `LCDDIDirectoryIsComplete`), `MountMethod` marker (`cryptex` /
  `personalized`, identical to the spawner's). Download goes to a staging
  directory and is swapped in only after whole-suite validation, so a failed
  forced re-download never leaves the device without a DDI. Concurrent
  `ensureDDI` callers share one in-flight task.
- `installIntoLegacySideStoreDMG(docPath:)` bridges the cache into
  `<docPath>/SideStore/Documents/DMG/DDI`, the location the current
  `StikJITHeadlessSpawner` hardcodes. With a complete suite + matching
  `MountMethod` there, the spawner's `seedBundledDDIIfNeeded` returns early
  (`alreadyReady`) — note it checks `bundledDir` *before* `alreadyReady`, so
  with `BundledDDI/` removed it returns `bundledAvailable: NO`; the payload
  path ignores that result, but the JIT-center UI surfaces it (see audit).
  The bridge can be deleted once the spawner takes `ddiPathURL` and issues a
  sandbox-extension token for `Application Support/HostJIT` the way it
  already does for `SideStore/Documents` and `Documents/StikJIT`
  (`lc_invokeStikJITExtensionWithPayload:`) — the LiveProcess helper cannot
  read the host's Application Support without that token.

## 2. Built-in JIT enabler (`LCHostJITEnabler`)

Wraps the existing, working path — no StikDebug app dependency:

```
LCAppListView.jitLaunch -> LCUtils.askForJIT / NSExtension.spawnStikJIT
  -> StikJITHeadlessSpawner.m (payload, sandbox tokens, LiveProcess spawn)
  -> StikJITHeadlessMain (main.m) -> StikJITWrapper (StikJITHeadless.swift)
  -> StikJIT.xcframework 2.0.1
```

- `preflight()` = the built-in branch of `LCUtils.askForJIT` as a typed
  result: edition/OS gate → `get-task-allow` → pairing
  (`LCPairingFileManager.inspectStatus()`, RemotePairing required) → DDI
  ensure+bridge → `runStikJITUtilityOperation("prepareDevice")`.
  Loopback/VPN policy (LocalDevVPN, cellular-airplane shortcut) deliberately
  stays with the caller (`LCLocalDevVPNCoordinator`).
- `enableJIT(pid:script:appName:scriptCandidates:…)` = the built-in branch
  of `jitLaunch(withPID:…)`, including script resolution (`auto` →
  `NSExtension.autoStikDebugScript` candidates → TXM `universal.js` →
  attach-only inside `StikJITWrapper`). `JITEnablerType.StikDebugBuiltIn`
  (8) keeps meaning "built-in" so stored settings survive removal of the
  StikDebug guest.
- `prepareForGuestLaunch()` = preflight + arms
  `LCUseBuiltInStikJITForNextLaunch` (the flag the bootstrap already reads);
  caller still does `launchToGuestApp(withClassicMode:)`.
- External fallback kept: `openExternalStikDebug()` opens
  `stikdebug://enable-jit?bundle-id=…&pid=…&script-data=…`, then
  `stikjit://…` (both already in `LSApplicationQueriesSchemes`). Used only
  when the built-in path is unavailable/fails and the standalone app is
  installed. Never routes to an embedded `StikDebugApp.framework` guest.
- `checkDDIStatus()` / `resetDDI()` wrap the existing utility operations;
  `resetDDI` also clears the host cache. DDI *download* no longer uses the
  xcframework's `DeveloperDiskImageService` (`downloadDDI` operation) —
  `LCHostDDIManager` owns it, with the jsDelivr fallback the service lacks.

### Suggested call-site rewires (not done here)

- `LCAppListView.jitLaunch(withScript:appName:classicMode:)` built-in branch
  → `LCHostJITEnabler.prepareForGuestLaunch()` after the existing
  loopback/VPN policy check in `LCUtils.askForJIT` (or fold that check in).
- `LCAppListView.jitLaunch(withPID:…)` built-in branch →
  `LCHostJITEnabler.enableJIT(pid:script:appName:scriptCandidates:forceScript:)`
  (build the candidate list exactly as today).
- JIT center DDI rows/buttons → `LCHostDDIManager.shared.status()` /
  `ensureDDI(forceRedownload:progress:)`; delete the `seedBundledDDINow`
  calls and the `LCDDISourceMode` bundled/online toggle.

## 3. Cellular refresh, host-side (`LCCellularRefreshCoordinator`)

The SideStore cellular-refresh recipe without opening the SideStore guest:

```
begin(refresh:) --shortcuts://run-shortcut?name=TurnOffData&input=text&text=<return> -->
  [TurnOffData: Set Cellular Data Off -> Open URL livecontainer://cellular-return]
claim -> refresh handler runs (cellular off, loopback route)
  --shortcuts://run-shortcut?name=TurnOnData... -->
  [TurnOnData: Set Cellular Data On -> Open URL livecontainer://cellular-return]
claim -> completion(refreshSucceeded, cellularRestored)
```

- Shortcut names configurable (`LCCellularRefreshSettings.turnOnShortcutName`
  / `turnOffShortcutName`, App Group defaults, defaults `TurnOnData` /
  `TurnOffData`) — e.g. point them at 开蜂窝/关蜂窝. Each shortcut needs both
  actions (set cellular data, then open the return URL); the return URL is
  also passed as the shortcut's text input.
- Return claim: preferred `livecontainer://cellular-return` (clone-aware:
  host's own scheme, e.g. `livecontainer2://cellular-return`; claim accepts
  any `livecontainer*` scheme + host `cellular-return`, nonce-checked when
  present). Legacy bare `sidestore://` (no host/path/query — what existing
  SideStore-era shortcuts open) is intercepted **only** while a host
  cellular-refresh flag is live and awaiting a return; otherwise
  `handleIncomingURL` returns `false` and existing `sidestore://` routing is
  untouched. Non-bare `sidestore://…` is never intercepted.
- Flag: App Group defaults (`phase`, `startedAt`, `nonce`), 5-minute expiry
  per waiting leg (the refreshing leg itself does not expire — expiring
  mid-refresh would strand the user with cellular off; the restore leg gets
  a fresh window). Expired while awaiting the off-return (or parked in
  `readyToRefresh`) → best-effort `TurnOnData` launch so data is not left
  off. Survives app kill: on launch call `restorePendingState()` and
  `registerHandler(...)`; a claim with no handler parks in
  `.readyToRefresh` instead of dropping the refresh.
- Wiring: in `LCAppListView.handleURL(url:)`, consult
  `LCCellularRefreshCoordinator.shared.handleIncomingURL(url)` **before** the
  `url.scheme == "sidestore"` branch; refresh button →
  `begin { await model.refreshAll(); return … }` (the existing headless
  `RefreshAllAppsIntent` path in `LCIntegratedSigning.refreshAll()`), with
  the outcome surfaced in UI — especially `cellularRestored == false`
  ("请手动重新打开蜂窝数据").

## 4. Audit — `SideStoreApp` / `StikDebugApp` / `BundledDDI` references

Generated by
`grep -R -n -I --exclude-dir=.git -E 'SideStoreApp|StikDebugApp|BundledDDI' .`
from the repo root: **134 hits in 26 files** (full list in the appendix).
Grouped disposition for the integration that removes the embedded
SideStore/StikDebug guests and the offline DDI payload:

### Remove (packaging / CI / verification)

| File | Hits | Action |
|---|---|---|
| `scripts/package_edition.sh` | 35 | Delete SideStore→`SideStoreApp.framework` embed, StikDebug→`StikDebugApp.framework` embed, and `BundledDDI` copy blocks |
| `scripts/verify_ipas.py` | 19 | Delete assertions requiring those frameworks/DDI; invert to assert absence if desired |
| `LiveContainer/.github/build_github.sh` | 10 | Same embed removal (upstream-style build script) |
| `.github/workflows/build-ultimate.yml` | 0 literal* | *No literal hit, but must remove: patched-SideStore build/cache steps, StikDebug IPA fetch, BundledDDI fetch/cache (`doronz88` curl block), and the extra `package_edition.sh` args. `SideStorePatches/` + `StikDebugPatches/` then become dead trees |
| `README.md`, `docs/修改前后对比与编译测试报告.md` | 1+1 | Doc updates only |

### Remove (guest-app plumbing)

| File | Hits | Action |
|---|---|---|
| `LiveContainerSwiftUI/Models/BuiltInSideStoreAppInfo.swift` | 4 | Delete file |
| `LiveContainerSwiftUI/Models/BuiltInStikDebugAppInfo.swift` | 6 | Delete file (incl. its `StikDebugApp/Library/Caches` pairing sync) |
| `LiveContainer/LCBootstrap.m` | 9 | Delete `Frameworks/SideStoreApp.framework` / `StikDebugApp.framework` bundle-path + existence detection, `builtinSideStore`/`builtinStikDebug` launch branches, `StikDebugApp` home dir, `syncPairingAndDDIForBuiltInStikDebug` call |
| `LiveContainerSwiftUI/Utilities/LCUtilsExtensions.swift` | 2 | Delete `openSideStore`/`openSideStoreWithLoopbackCheck`/`openStikDebug` (both hits are `BuiltIn…AppInfo` uses inside them); callers rewire to host signing/JIT/cellular-refresh |
| `LiveContainerSwiftUI/Utilities/LCUtils.m` | 2 | Delete framework-stripping lines in the clone/export path |
| `LiveContainerSwiftUI/MultitaskSupport/AppSceneViewController.m` | 1 | Delete `builtinStikDebug` home-dir special case |
| `ShareExtension/ShareExtensionViewModel.swift` | 3 | Delete built-in SideStore share target (`loadBuiltInSideStoreApp`) or rewire to host cert-sign import |

### Rewire (UI / storage references to the built-in guests)

| File | Hits | Action |
|---|---|---|
| `LiveContainerSwiftUI/Views/AppList/LCAppListView.swift` | 5 | Built-in SideStore/StikDebug tiles + `builtinSideStore`/`builtinStikDebug` in `launchAppWithBundleId` + `sidestore://`/`stikdebug://` branches in `handleURL` → host entries; insert `LCCellularRefreshCoordinator.handleIncomingURL` claim before the `sidestore://` branch |
| `LiveContainerSwiftUI/Models/LCStorageManagementModel.swift` | 3 | Drop `BuiltInSideStoreAppInfo` from storage list/exclusions |
| `LiveContainerSwiftUI/Models/LCContainer.swift` | 1 | Drop `BuiltInSideStoreAppInfo` special case |
| `LiveContainerSwiftUI/Views/Settings/DataManagement/LCDataManagementView.swift` | 1 | Drop built-in SideStore row |
| `LiveContainerSwiftUI/Views/Settings/DataManagement/LCStorageManagementSections.swift` | 1 | Drop strikethrough special case |
| `LiveContainerSwiftUI/Views/Settings/LCPerformanceJITCenterView.swift` | 5 | `seedBundledDDINow` calls/impl → `LCHostDDIManager`; built-in StikDebug/SideStore buttons → `LCHostJITEnabler` / host refresh |
| `LiveContainerSwiftUI/Utilities/LCUltimateCore.swift` | 4 | `bundledDDISuiteURL`/`isBundledDDIAvailable` + diagnostics → `LCHostDDIManager.status()`; `LCDDISourceMode` bundled mode deleted; `LCLocalDevVPNCoordinator` SideStore-resume paths → host refresh; pairing candidates under `SideStore/Documents` kept only as a legacy import source |

### Rewire (JIT/DDI engine)

| File | Hits | Action |
|---|---|---|
| `StikJITHeadless/StikJITHeadlessSpawner.m` | 11 | Delete `LCResolveBundledDDISuitePath`, `seedBundledDDIIfNeeded…`, `syncPairingAndDDIForBuiltInStikDebug…` (+ StikDebug prefs `DDIMountMethod` writer); `ddiDirPath` `SideStore/Documents/DMG` → host-provided `Application Support/HostJIT` + sandbox token for it; pairing resolution drops `SideStore/Documents` candidates once host pairing storage is canonical |
| `LiveContainer/FoundationPrivate.h` | 1 | Delete `seedBundledDDIIfNeeded…` + `syncPairingAndDDIForBuiltInStikDebug…` declarations |
| `StikJITHeadless/StikJITHeadless.swift` | 2 | Delete `Frameworks/StikDebugApp.framework/<script>` candidates in `resolveBundledScriptSource` (Geode/maciOS script names then resolve only via StikJIT.framework or user scripts) |
| `TweakLoader/UIKit+GuestHooks.m` | 2 | Guest script lookup under `StikDebugApp/Documents/Scripts/` → host scripts dir or delete |

### False positives — keep (host signing client, not the guest)

| File | Hits | Note |
|---|---|---|
| `LiveContainerSwiftUI/Views/AppList/LCIntegratedSigning.swift` | 2 | `LCSideStoreAppsClient` substring matches only |
| `LiveContainerSwiftUI/Views/LCCertSignView.swift` | 2 | `LCSideStoreAppsClient` substring matches only |
| `SideStoreSupport/SideStore.swift` | 1 | `LCSideStoreAppsClient` definition |

⚠️ **Blocker to decide before removing `SideStoreApp.framework`:**
`SideStoreSupport/` (headless signing/refresh XPC) still spawns the
`builtinSideStore` guest (`"selected": "builtinSideStore"` in
`SideStore.swift`, `LiveProcess/main.m` branch, `LaunchAppExtension`
`builtinSideStore` id, guest-hook `sidestore://` intercepts in
`UIKit+GuestHooks.m`). Removing the framework without a host-native signer
breaks integrated ID signing + refresh — including the refresh handler the
cellular coordinator above calls. Sequence the removal after (or together
with) that replacement; until then keep the embedded SideStore as the
signing backend and treat this module as the JIT/DDI/cellular layer only.
Secondary references to sweep in the same pass (no literal hit above):
`builtinSideStore`/`builtinStikDebug`, `openSideStore`/`openStikDebug`,
`sideStoreExist`/`stikDebugExist` (`utils.h`, `LCUtils.h`, settings/data
views), `JITEnablerType.StikDebugBuiltIn` display name,
`LCUltimateDDISourceMode`, and the `SideStore/Documents` pairing/DDI paths
in `LCPairingFileManager`.

## Appendix — full grep output (134 hits)

`grep -R -n -I --exclude-dir=.git -E 'SideStoreApp|StikDebugApp|BundledDDI' .`
from the repo root, lines truncated to 200 chars:

```text
LiveContainer/.github/build_github.sh:49:mv ./tmp/Payload/SideStore.app ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework
LiveContainer/.github/build_github.sh:50:./dylibify ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore.dyli
LiveContainer/.github/build_github.sh:51:rm ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore
LiveContainer/.github/build_github.sh:52:mv ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore.dylib ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore
LiveContainer/.github/build_github.sh:53:ldid -S"" ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/SideStore
LiveContainer/.github/build_github.sh:54:cp ./.github/sidelc/LCAppInfo.plist ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/
LiveContainer/.github/build_github.sh:57:cp ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/Intents.intentdefinition ./Payload/LiveContainer.app/
LiveContainer/.github/build_github.sh:58:cp ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/ViewApp.intentdefinition ./Payload/LiveContainer.app/
LiveContainer/.github/build_github.sh:59:cp -r ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/Metadata.appintents ./Payload/LiveContainer.app/Metadata.appintents
LiveContainer/.github/build_github.sh:64:mv ./Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/PlugIns/AltWidgetExtension.appex ./Payload/LiveContainer.app/PlugIns/LiveWidgetExtension.appex
LiveContainer/LiveContainer/FoundationPrivate.h:46:+ (NSDictionary *)seedBundledDDIIfNeededWithDocPath:(NSString *)docPath
LiveContainer/LiveContainer/LCBootstrap.m:369:            bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frame
LiveContainer/LiveContainer/LCBootstrap.m:371:            bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
LiveContainer/LiveContainer/LCBootstrap.m:375:            bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frame
LiveContainer/LiveContainer/LCBootstrap.m:377:            bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/StikDebugApp.framework"] path];
LiveContainer/LiveContainer/LCBootstrap.m:590:            newHomePath = [docPath stringByAppendingPathComponent:@"StikDebugApp"];
LiveContainer/LiveContainer/LCBootstrap.m:910:        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideSto
LiveContainer/LiveContainer/LCBootstrap.m:911:        stikDebugExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/StikDeb
LiveContainer/LiveContainer/LCBootstrap.m:913:        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.
LiveContainer/LiveContainer/LCBootstrap.m:914:        stikDebugExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/StikDebugApp.
LiveContainer/LiveContainerSwiftUI/Models/BuiltInSideStoreAppInfo.swift:2://  BuiltInSideStoreAppInfo.swift
LiveContainer/LiveContainerSwiftUI/Models/BuiltInSideStoreAppInfo.swift:8:final class BuiltInSideStoreAppInfo : LCAppInfo {
LiveContainer/LiveContainerSwiftUI/Models/BuiltInSideStoreAppInfo.swift:9:    static let shared = BuiltInSideStoreAppInfo()
LiveContainer/LiveContainerSwiftUI/Models/BuiltInSideStoreAppInfo.swift:12:        super.init(bundlePath: Bundle.main.bundleURL.appendingPathComponent("Frameworks/SideStoreApp.framework").path)
LiveContainer/LiveContainerSwiftUI/Models/LCStorageManagementModel.swift:75:            allApps.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
LiveContainer/LiveContainerSwiftUI/Models/LCStorageManagementModel.swift:97:            if !(appItem.appModel.appInfo is BuiltInSideStoreAppInfo) {
LiveContainer/LiveContainerSwiftUI/Models/LCStorageManagementModel.swift:197:        if input.appInfo is BuiltInSideStoreAppInfo {
LiveContainer/LiveContainerSwiftUI/Models/LCContainer.swift:186:            if self is BuiltInSideStoreAppInfo {
LiveContainer/LiveContainerSwiftUI/Models/BuiltInStikDebugAppInfo.swift:2://  BuiltInStikDebugAppInfo.swift
LiveContainer/LiveContainerSwiftUI/Models/BuiltInStikDebugAppInfo.swift:6://  bundled inside Frameworks/StikDebugApp.framework (zero extra App IDs).
LiveContainer/LiveContainerSwiftUI/Models/BuiltInStikDebugAppInfo.swift:12:final class BuiltInStikDebugAppInfo: LCAppInfo {
LiveContainer/LiveContainerSwiftUI/Models/BuiltInStikDebugAppInfo.swift:13:    static let shared = BuiltInStikDebugAppInfo()
LiveContainer/LiveContainerSwiftUI/Models/BuiltInStikDebugAppInfo.swift:16:        super.init(bundlePath: Bundle.main.bundleURL.appendingPathComponent("Frameworks/StikDebugApp.framework").path)
LiveContainer/LiveContainerSwiftUI/Models/BuiltInStikDebugAppInfo.swift:66:            .appendingPathComponent("StikDebugApp/Library/Caches", isDirectory: true)
LiveContainer/LiveContainerSwiftUI/MultitaskSupport/AppSceneViewController.m:80:        NSURL *stikDebugHomeURL = [docURL URLByAppendingPathComponent:@"StikDebugApp" isDirectory:YES];
LiveContainer/LiveContainerSwiftUI/Utilities/LCUtils.m:382:    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] error:nil];
LiveContainer/LiveContainerSwiftUI/Utilities/LCUtils.m:383:    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/StikDebugApp.framework"] error:nil];
LiveContainer/LiveContainerSwiftUI/Utilities/LCUtilsExtensions.swift:629:        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: delegate)
LiveContainer/LiveContainerSwiftUI/Utilities/LCUtilsExtensions.swift:702:        let stikDebugApp = LCAppModel(appInfo: BuiltInStikDebugAppInfo.shared, delegate: delegate)
LiveContainer/LiveContainerSwiftUI/Utilities/LCUltimateCore.swift:354:            Bundle.main.bundleURL.appendingPathComponent("BundledDDI/\(suite)", isDirectory: true),
LiveContainer/LiveContainerSwiftUI/Utilities/LCUltimateCore.swift:355:            Bundle.main.bundleURL.appendingPathComponent("../../BundledDDI/\(suite)", isDirectory: true).standardizedFileURL,
LiveContainer/LiveContainerSwiftUI/Utilities/LCUltimateCore.swift:365:    static var isBundledDDIAvailable: Bool {
LiveContainer/LiveContainerSwiftUI/Utilities/LCUltimateCore.swift:1404:        let ddiBundledAvailable = LCPairingFileManager.isBundledDDIAvailable
LiveContainer/LiveContainerSwiftUI/Views/AppList/LCAppListView.swift:615:                                    IconImageView(icon: BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkModeIcon))
LiveContainer/LiveContainerSwiftUI/Views/AppList/LCAppListView.swift:638:                                    IconImageView(icon: BuiltInStikDebugAppInfo.shared.iconIsDarkIcon(darkModeIcon))
LiveContainer/LiveContainerSwiftUI/Views/AppList/LCAppListView.swift:1143:            let submittedToSystem = try await LCSideStoreAppsClient.installIPA(
LiveContainer/LiveContainerSwiftUI/Views/AppList/LCAppListView.swift:1607:            appFound = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: self)
LiveContainer/LiveContainerSwiftUI/Views/AppList/LCAppListView.swift:1610:            appFound = LCAppModel(appInfo: BuiltInStikDebugAppInfo.shared, delegate: self)
LiveContainer/LiveContainerSwiftUI/Views/AppList/LCIntegratedSigning.swift:383:            let json = try await LCSideStoreAppsClient.fetchSignedAppsJSON()
LiveContainer/LiveContainerSwiftUI/Views/AppList/LCIntegratedSigning.swift:665:            let effective = try await LCSideStoreAppsClient.setAnisetteURL(address)
LiveContainer/LiveContainerSwiftUI/Views/Settings/DataManagement/LCDataManagementView.swift:306:            allApps.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
LiveContainer/LiveContainerSwiftUI/Views/Settings/DataManagement/LCStorageManagementSections.swift:340:                            .strikethrough(appItem.appModel.appInfo is BuiltInSideStoreAppInfo)
LiveContainer/LiveContainerSwiftUI/Views/Settings/LCPerformanceJITCenterView.swift:200:                            seedBundledDDINow(forceOverwrite: false, silent: true)
LiveContainer/LiveContainerSwiftUI/Views/Settings/LCPerformanceJITCenterView.swift:217:                        seedBundledDDINow(forceOverwrite: true, silent: false)
LiveContainer/LiveContainerSwiftUI/Views/Settings/LCPerformanceJITCenterView.swift:368:                        self.seedBundledDDINow(forceOverwrite: false, silent: true)
LiveContainer/LiveContainerSwiftUI/Views/Settings/LCPerformanceJITCenterView.swift:597:    private func seedBundledDDINow(forceOverwrite: Bool, silent: Bool) {
LiveContainer/LiveContainerSwiftUI/Views/Settings/LCPerformanceJITCenterView.swift:602:            let res = (NSExtension.seedBundledDDIIfNeeded(withDocPath: docPath, forceOverwrite: forceOverwrite) a
LiveContainer/LiveContainerSwiftUI/Views/LCCertSignView.swift:1128:            let resultJSON = try await LCSideStoreAppsClient.certSign(optionsJSON: optionsJSON) { stage in
LiveContainer/LiveContainerSwiftUI/Views/LCCertSignView.swift:1220:            let resultJSON = try await LCSideStoreAppsClient.certSign(optionsJSON: optionsJSON) { stage in
LiveContainer/ShareExtension/ShareExtensionViewModel.swift:162:        if let builtInSideStore = loadBuiltInSideStoreApp() {
LiveContainer/ShareExtension/ShareExtensionViewModel.swift:297:    private func loadBuiltInSideStoreApp() -> ShareApp? {
LiveContainer/ShareExtension/ShareExtensionViewModel.swift:301:            .appendingPathComponent("Frameworks/SideStoreApp.framework")
LiveContainer/SideStoreSupport/SideStore.swift:120:public enum LCSideStoreAppsClient {
LiveContainer/StikJITHeadless/StikJITHeadless.swift:302:            baseURL.appendingPathComponent("../../Frameworks/StikDebugApp.framework/\(fileName)").standardizedFileURL,
LiveContainer/StikJITHeadless/StikJITHeadless.swift:303:            baseURL.appendingPathComponent("Frameworks/StikDebugApp.framework/\(fileName)"),
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:73:static NSString *LCResolveBundledDDISuitePath(BOOL usesCryptex) {
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:79:        [roots addObject:[hostPath stringByAppendingPathComponent:@"BundledDDI"]];
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:83:        [roots addObject:[mainPath stringByAppendingPathComponent:@"BundledDDI"]];
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:84:        [roots addObject:[[mainPath stringByAppendingPathComponent:@"../../BundledDDI"] stringByStandardizingPath]];
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:90:            [roots addObject:[[fwPath stringByAppendingPathComponent:@"../../BundledDDI"] stringByStandardizingPath]];
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:1026:            [self seedBundledDDIIfNeededWithDocPath:docPath forceOverwrite:NO];
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:1349:+ (NSDictionary *)seedBundledDDIIfNeededWithDocPath:(NSString *)docPath
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:1357:    NSString *bundledDir = LCResolveBundledDDISuitePath(usesCryptex);
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:1478:        [self seedBundledDDIIfNeededWithDocPath:docPath forceOverwrite:NO];
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:1481:    // Share cached DDI files from SideStore/Documents/DMG/DDI (or bundled fallback) into StikDebugApp/Documents/DDI
LiveContainer/StikJITHeadless/StikJITHeadlessSpawner.m:1488:            : (preferBundled ? LCResolveBundledDDISuitePath(usesCryptex) : nil));
LiveContainer/TweakLoader/UIKit+GuestHooks.m:1331:            [docPath stringByAppendingPathComponent:[@"StikDebugApp/Documents/Scripts/" stringByAppendingString:cleanName]],
LiveContainer/TweakLoader/UIKit+GuestHooks.m:1332:            [docPath stringByAppendingPathComponent:[@"StikDebugApp/Documents/Scripts/" stringByAppendingString:withExt]],
docs/修改前后对比与编译测试报告.md:70:5. **内置 SideStore 补丁落地核验**：扫描嵌入的 `SideStoreApp.framework` 二进制确认 `CFBundleShortVersionString == 0.7.0-ultimate+044bd72a`，且二进制内已编入 `Preserved profile-authorized memory entitleme
scripts/package_edition.sh:86:# Unpack patched SideStore 0.7.0 (6c257acf) and embed as SideStoreApp.framework
scripts/package_edition.sh:87:echo "==> Embedding patched SideStoreApp.framework"
scripts/package_edition.sh:89:mv "$WORK_DIR/ss_unpack/Payload/SideStore.app" "$APP_DIR/Frameworks/SideStoreApp.framework"
scripts/package_edition.sh:92:  "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore" \
scripts/package_edition.sh:93:  "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore.dylib"
scripts/package_edition.sh:94:rm -f "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore"
scripts/package_edition.sh:95:mv "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore.dylib" \
scripts/package_edition.sh:96:   "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore"
scripts/package_edition.sh:97:ldid -S"" "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore"
scripts/package_edition.sh:98:cp "$LC_REPO_DIR/.github/sidelc/LCAppInfo.plist" "$APP_DIR/Frameworks/SideStoreApp.framework/"
scripts/package_edition.sh:100:# Verify natively ibtool-compiled zh-Hans localization is present inside embedded SideStoreApp.framework
scripts/package_edition.sh:101:SS_DIR="$APP_DIR/Frameworks/SideStoreApp.framework"
scripts/package_edition.sh:103:  echo "ERROR: Missing compiled zh-Hans.lproj resources inside SideStoreApp.framework!" >&2
scripts/package_edition.sh:106:echo "==> Verified compiled zh-Hans.lproj inside SideStoreApp.framework"
scripts/package_edition.sh:109:cp "$APP_DIR/Frameworks/SideStoreApp.framework/Intents.intentdefinition" "$APP_DIR/"
scripts/package_edition.sh:110:cp "$APP_DIR/Frameworks/SideStoreApp.framework/ViewApp.intentdefinition" "$APP_DIR/"
scripts/package_edition.sh:111:cp -R "$APP_DIR/Frameworks/SideStoreApp.framework/Metadata.appintents" "$APP_DIR/Metadata.appintents"
scripts/package_edition.sh:118:mv "$APP_DIR/Frameworks/SideStoreApp.framework/PlugIns/AltWidgetExtension.appex" \
scripts/package_edition.sh:129:# Embed full StikDebug 3.3.0 as StikDebugApp.framework on Ultimate editions (0 extra App IDs)
scripts/package_edition.sh:131:  echo "==> Embedding StikDebug 3.3.0 as StikDebugApp.framework"
scripts/package_edition.sh:134:  mv "$WORK_DIR/sd_unpack/Payload/StikDebug.app" "$APP_DIR/Frameworks/StikDebugApp.framework"
scripts/package_edition.sh:136:  rm -rf "$APP_DIR/Frameworks/StikDebugApp.framework/PlugIns"
scripts/package_edition.sh:139:    "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug" \
scripts/package_edition.sh:140:    "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug.dylib"
scripts/package_edition.sh:141:  rm -f "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug"
scripts/package_edition.sh:142:  mv "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug.dylib" \
scripts/package_edition.sh:143:     "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug"
scripts/package_edition.sh:144:  ldid -S"" "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug"
scripts/package_edition.sh:145:  cp "$LC_REPO_DIR/.github/stikdebug/LCAppInfo.plist" "$APP_DIR/Frameworks/StikDebugApp.framework/"
scripts/package_edition.sh:147:  STIKDEBUG_DIR="$APP_DIR/Frameworks/StikDebugApp.framework"
scripts/package_edition.sh:169:  echo "==> Embedding Offline BundledDDI (Cryptex + Personalized)"
scripts/package_edition.sh:170:  rm -rf "$APP_DIR/BundledDDI"
scripts/package_edition.sh:171:  mkdir -p "$APP_DIR/BundledDDI"
scripts/package_edition.sh:172:  cp -R "$BUNDLED_DDI_DIR/Xcode_iOS_DDI_Cryptex" "$APP_DIR/BundledDDI/Xcode_iOS_DDI_Cryptex"
scripts/package_edition.sh:173:  cp -R "$BUNDLED_DDI_DIR/Xcode_iOS_DDI_Personalized" "$APP_DIR/BundledDDI/Xcode_iOS_DDI_Personalized"
scripts/verify_ipas.py:67:        ss_info = plistlib.loads(z.read("Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/Info.plist"))
scripts/verify_ipas.py:80:            if n.startswith("Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/") and not n.endswith("/"):
scripts/verify_ipas.py:101:        assert "zh-Hans" in ss_locs, f"Missing zh-Hans in SideStoreApp CFBundleLocalizations: {ss_locs}"
scripts/verify_ipas.py:102:        assert "Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/zh-Hans.lproj/Localizable.strings" in names, "Missing SideStore zh-Hans Localizable.strings"
scripts/verify_ipas.py:104:        ss_zh_prefix = "Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/zh-Hans.lproj/"
scripts/verify_ipas.py:105:        ss_en_prefix = "Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/en.lproj/"
scripts/verify_ipas.py:109:            assert not any(n.startswith(f"Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/{sb_name}/") for n in names), f"Unlocalized root {sb_name} must be move
scripts/verify_ipas.py:135:        has_stikdebug = "Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/StikDebug" in names
scripts/verify_ipas.py:139:            assert not has_stikdebug, "Performance edition must NOT contain StikDebugApp.framework"
scripts/verify_ipas.py:144:            assert has_stikdebug, f"{edition} edition MUST contain StikDebugApp.framework"
scripts/verify_ipas.py:145:            assert not any(n.startswith("Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/PlugIns/") for n in names), "KeepAliveWidget.appex / PlugIns inside Stik
scripts/verify_ipas.py:146:            assert "Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/LCAppInfo.plist" in names, "Missing StikDebugApp LCAppInfo.plist"
scripts/verify_ipas.py:148:            sd_info = plistlib.loads(z.read("Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/Info.plist"))
scripts/verify_ipas.py:155:                for module in ("", "Frameworks/StikDebugApp.framework/", "Frameworks/SideStoreApp.framework/"):
scripts/verify_ipas.py:157:                    if module.endswith("SideStoreApp.framework/"):
scripts/verify_ipas.py:166:            sd_zh_table = plistlib.loads(z.read(app + "Frameworks/StikDebugApp.framework/zh-Hans.lproj/Localizable.strings"))
scripts/verify_ipas.py:211:            cryptex_prefix = "Payload/LiveContainer.app/BundledDDI/Xcode_iOS_DDI_Cryptex/"
scripts/verify_ipas.py:212:            pers_prefix = "Payload/LiveContainer.app/BundledDDI/Xcode_iOS_DDI_Personalized/"
scripts/verify_ipas.py:235:            print("  [OK] Offline BundledDDI (Cryptex 5-file + Personalized 3-file) + online download option verified")
README.md:66:- **双引擎内置 JIT 与模拟器全场景兼容**：完整内置 **StikDebug 3.3.0**（`StikDebugApp.framework`）与无头 **StikJIT 2.0.1**（`StikJITHeadless.framework`，支持 iOS 17.4 ~ iOS 26/27 及 5 文件 Cryptex DDI）。
```
