#!/usr/bin/env python3
"""Forensic automated verification of all LiveContainer 3.8.15 Ultimate IPA editions."""

import hashlib
import os
import plistlib
import re
import sys
import zipfile

EXPECTED_PLUGINS = {
    "LaunchAppExtension.appex",
    "LiveProcess.appex",
    "LiveWidgetExtension.appex",
    "ShareExtension.appex",
}


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def verify_ipa(path: str, edition: str) -> None:
    print(f"\n=== Verifying {edition}: {os.path.basename(path)} ===")
    if not os.path.isfile(path):
        raise AssertionError(f"Missing IPA: {path}")

    with zipfile.ZipFile(path, "r") as z:
        bad = z.testzip()
        assert bad is None, f"Corrupt zip member: {bad}"
        names = set(z.namelist())

        # 1. Verify main Info.plist (version 3.8.15, Bundle ID, Game Mode, ProMotion, URL schemes)
        info = plistlib.loads(z.read("Payload/LiveContainer.app/Info.plist"))
        assert info["CFBundleIdentifier"] == "com.kdt.livecontainer", f"Unexpected Bundle ID: {info['CFBundleIdentifier']}"
        assert info["CFBundleShortVersionString"] == "3.8.15", f"Unexpected version: {info['CFBundleShortVersionString']}"
        assert info.get("LSSupportsGameMode") is True, "Missing LSSupportsGameMode=true"
        assert info.get("GCSupportsGameMode") is True, "Missing GCSupportsGameMode=true"
        assert info.get("LSApplicationCategoryType") == "public.app-category.games", "Wrong LSApplicationCategoryType"
        assert info.get("CADisableMinimumFrameDurationOnPhone") is True, "Missing ProMotion key"
        queries = set(info.get("LSApplicationQueriesSchemes", []))
        assert {"localdevvpn", "sing-box", "stikdebug", "stikjit", "sidestore", "stash", "loon", "clash", "clashmi", "shadowrocket", "karing", "shortcuts"}.issubset(queries), f"Missing query schemes: {queries}"
        print(f"  [OK] Main Info.plist: v{info['CFBundleShortVersionString']} ({info.get('LCVersionInfo')}), Game Mode + ProMotion verified")

        # 2. Verify LiveProcess Info.plist Game Mode
        lp_info = plistlib.loads(z.read("Payload/LiveContainer.app/PlugIns/LiveProcess.appex/Info.plist"))
        assert lp_info.get("LSSupportsGameMode") is True, "Missing LiveProcess LSSupportsGameMode=true"
        assert lp_info.get("GCSupportsGameMode") is True, "Missing LiveProcess GCSupportsGameMode=true"
        print("  [OK] LiveProcess Info.plist Game Mode verified")

        # 3. Verify PlugIns (EXACTLY 4 original extensions -> 0 extra App IDs!)
        plugins = set()
        prefix = "Payload/LiveContainer.app/PlugIns/"
        for n in names:
            if n.startswith(prefix):
                rest = n[len(prefix):].split("/")[0]
                if rest.endswith(".appex"):
                    plugins.add(rest)
        assert plugins == EXPECTED_PLUGINS, f"PlugIns mismatch! Expected {EXPECTED_PLUGINS}, got {plugins}"
        print(f"  [OK] PlugIns exact match (0 extra App IDs): {sorted(plugins)}")

        # 4. Verify embedded patched SideStore 0.7.0 + SideSign memory retention patch compiled in
        ss_info = plistlib.loads(z.read("Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/Info.plist"))
        ss_ver = ss_info.get("CFBundleShortVersionString", "")
        assert ss_ver.startswith("0.7.0") and "6c257acf" in ss_ver, f"Unexpected embedded SideStore version: {ss_ver}"

        # 4b. Verify 3.8.15 Security.framework signer migration (no legacy ZSign.dylib or OpenSSL.framework)
        assert "Payload/LiveContainer.app/Frameworks/ZSign.dylib" not in names, "Legacy ZSign.dylib should be removed in 3.8.15!"
        assert not any(n.startswith("Payload/LiveContainer.app/Frameworks/OpenSSL.framework/") for n in names), "Legacy OpenSSL.framework should be removed in 3.8.15!"

        # Search SideStore Mach-O binaries/frameworks for our SideSign retention, fallback & refreshall markers
        marker_found = False
        fallback_found = False
        refreshall_found = False
        for n in names:
            if n.startswith("Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/") and not n.endswith("/"):
                info_entry = z.getinfo(n)
                if info_entry.file_size < 16384 or info_entry.file_size > 80_000_000:
                    continue
                with z.open(n) as f:
                    magic = f.read(4)
                if magic not in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe"):
                    continue
                blob = z.read(n)
                if b"Preserved profile-authorized memory entitlement" in blob:
                    marker_found = True
                if b"Fallback updateAppID succeeded" in blob or b"Fallback succeeded without portal update" in blob:
                    fallback_found = True
                if b"LCUltimatePendingRefreshAll" in blob:
                    refreshall_found = True
        assert marker_found, "SideSign memory entitlement retention patch string NOT found in embedded SideStore!"
        assert fallback_found, "SideStore tiered fallback patch string NOT found in embedded SideStore!"
        assert refreshall_found, "SideStore one-tap refreshall deeplink patch string NOT found in embedded SideStore!"

        # Verify SideStore natively ibtool-compiled Simplified Chinese (zh-Hans) localization + en.lproj fallback
        ss_locs = set(ss_info.get("CFBundleLocalizations", []))
        assert "zh-Hans" in ss_locs, f"Missing zh-Hans in SideStoreApp CFBundleLocalizations: {ss_locs}"
        assert "Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/zh-Hans.lproj/Localizable.strings" in names, "Missing SideStore zh-Hans Localizable.strings"

        ss_zh_prefix = "Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/zh-Hans.lproj/"
        ss_en_prefix = "Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/en.lproj/"
        for sb_name in ("Main.storyboardc", "Settings.storyboardc", "Authentication.storyboardc", "Sources.storyboardc"):
            assert any(n.startswith(ss_zh_prefix + sb_name + "/") for n in names), f"Missing compiled zh-Hans {sb_name}"
            assert any(n.startswith(ss_en_prefix + sb_name + "/") for n in names), f"Missing English fallback {sb_name}"
            assert not any(n.startswith(f"Payload/LiveContainer.app/Frameworks/SideStoreApp.framework/{sb_name}/") for n in names), f"Unlocalized root {sb_name} must be moved out of root!"
        for nib_name in (
            "InstalledAppsCollectionHeaderView.nib",
            "UpdateCollectionViewCell.nib",
            "AboutPatreonHeaderView.nib",
            "SettingsHeaderFooterView.nib",
        ):
            assert any(n == ss_zh_prefix + nib_name or n.startswith(ss_zh_prefix + nib_name + "/") for n in names), f"Missing compiled zh-Hans {nib_name}"

        # Forensically assert compiled binary nibs actually contain Chinese strings (UTF-8 / UTF-16BE / UTF-16LE)
        def has_localized_text(blob: bytes, text: str) -> bool:
            return any(text.encode(enc) in blob for enc in ("utf-8", "utf-16-be", "utf-16-le"))

        settings_zh_blob = b"".join(z.read(n) for n in names if n.startswith(ss_zh_prefix + "Settings.storyboardc/") and not n.endswith("/"))
        main_zh_blob = b"".join(z.read(n) for n in names if n.startswith(ss_zh_prefix + "Main.storyboardc/") and not n.endswith("/"))
        header_zh_blob = b"".join(z.read(n) for n in names if (n == ss_zh_prefix + "InstalledAppsCollectionHeaderView.nib" or n.startswith(ss_zh_prefix + "InstalledAppsCollectionHeaderView.nib/")) and not n.endswith("/"))
        for expected_zh in ("后台自动刷新", "支持开发团队", "更改应用图标", "设置"):
            assert has_localized_text(settings_zh_blob, expected_zh), f"Compiled Settings.storyboardc missing '{expected_zh}'!"
        for expected_zh in ("我的应用", "浏览", "资讯"):
            assert has_localized_text(main_zh_blob, expected_zh), f"Compiled Main.storyboardc missing '{expected_zh}'!"
        assert has_localized_text(header_zh_blob, "全部刷新"), "Compiled InstalledAppsCollectionHeaderView.nib missing '全部刷新'!"
        print(f"  [OK] Embedded SideStore {ss_ver}: retention + fallback + refreshall + native ibtool zh-Hans storyboards verified")

        # 5. Verify StikJIT & Built-in StikDebug presence/absence per edition
        has_stikjit = any(n.startswith("Payload/LiveContainer.app/Frameworks/StikJIT.framework/") for n in names)
        has_headless = any(n.startswith("Payload/LiveContainer.app/Frameworks/StikJITHeadless.framework/") for n in names)
        has_stikdebug = "Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/StikDebug" in names
        if edition == "performance":
            assert not has_stikjit, "Performance edition must NOT contain StikJIT.framework"
            assert not has_headless, "Performance edition must NOT contain StikJITHeadless.framework"
            assert not has_stikdebug, "Performance edition must NOT contain StikDebugApp.framework"
            print("  [OK] Performance Edition cleanly excludes StikJIT / StikDebug frameworks")
        else:
            assert has_stikjit, f"{edition} edition MUST contain StikJIT.framework"
            assert has_headless, f"{edition} edition MUST contain StikJITHeadless.framework"
            assert has_stikdebug, f"{edition} edition MUST contain StikDebugApp.framework"
            assert not any(n.startswith("Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/PlugIns/") for n in names), "KeepAliveWidget.appex / PlugIns inside StikDebugApp.framework must be stripped!"
            assert "Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/LCAppInfo.plist" in names, "Missing StikDebugApp LCAppInfo.plist"
            stik_info = plistlib.loads(z.read("Payload/LiveContainer.app/Frameworks/StikJIT.framework/Info.plist"))
            sd_info = plistlib.loads(z.read("Payload/LiveContainer.app/Frameworks/StikDebugApp.framework/Info.plist"))
            assert sd_info.get("CFBundleShortVersionString") == "3.3.0", f"Unexpected Built-in StikDebug version: {sd_info.get('CFBundleShortVersionString')}"
            languages = set("en zh-Hans zh-Hant ja ko es fr de it pt-BR ru ar hi id th tr vi pl nl uk sv".split())
            assert languages <= ss_locs, f"Missing SideStore languages: {languages - ss_locs}"
            app = "Payload/LiveContainer.app/"
            for language in languages:
                folder = f"{language}.lproj/"
                for module in ("", "Frameworks/StikDebugApp.framework/", "Frameworks/SideStoreApp.framework/"):
                    prefix = app + module + folder
                    if module.endswith("SideStoreApp.framework/"):
                        for screen in ("Main", "Settings", "Authentication", "Sources"):
                            assert any(n.startswith(prefix + screen + ".storyboardc/") for n in names), (language, screen)
                        if language == "en":
                            continue  # English keys are the original SideStore strings.
                    assert prefix + "Localizable.strings" in names, prefix
                table = plistlib.loads(z.read(app + folder + "Localizable.strings"))
                for key in ("lc.settings.appLanguage", "lc.settings.followSystemLanguage", "lc.common.returnToLiveContainer"):
                    assert table.get(key), (language, key)
            sd_zh_table = plistlib.loads(z.read(app + "Frameworks/StikDebugApp.framework/zh-Hans.lproj/Localizable.strings"))
            for key in ("Set Up Loopback VPN", "Start the Loopback VPN", "Open sing-box MT"):
                assert sd_zh_table.get(key), f"Missing StikDebug 3.3.0 zh-Hans key: {key}"
            url_schemes = {s for item in info.get("CFBundleURLTypes", []) for s in item.get("CFBundleURLSchemes", [])}
            assert "stikdebug" in url_schemes and "stikjit" in url_schemes, f"Missing stikdebug/stikjit URL schemes in {edition}: {url_schemes}"
            print(f"  [OK] {edition} includes StikJIT.framework ({stik_info.get('CFBundleShortVersionString')}) + StikJITHeadless + Built-in StikDebug ({sd_info.get('CFBundleShortVersionString')}) + URL schemes")

        # 6. Verify LiveContainer main binary entitlements keep clean base entitlements (never forged)
        lc_bin = z.read("Payload/LiveContainer.app/LiveContainer")
        xmls = re.findall(rb"<\?xml.*?</plist>", lc_bin, re.S)
        assert xmls, "No embedded entitlements XML found in LiveContainer binary"
        ent_text = xmls[-1].decode("utf-8", "ignore")
        assert "com.apple.developer.kernel.increased-memory-limit" in ent_text, "Missing increased-memory-limit in LiveContainer entitlements"
        assert "get-task-allow" in ent_text, "Missing get-task-allow in LiveContainer entitlements"
        assert "com.apple.developer.kernel.extended-virtual-addressing" not in ent_text, "Raw IPA should not hardcode extended-virtual-addressing"
        assert "com.apple.developer.kernel.increased-debugging-memory-limit" not in ent_text, "Raw IPA should not hardcode increased-debugging-memory-limit"
        print("  [OK] Base IPA entitlements clean (no fabricated/forced unauthorized entitlements)")

        # 7. Verify Performance & JIT Center, Loopback-First Guide, Built-in Modules Manager, and iOS 27 Self-Pairing
        ui_bin = z.read("Payload/LiveContainer.app/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI")
        assert b"LCPerformanceJITCenterView" in ui_bin, "Missing LCPerformanceJITCenterView in LiveContainerSwiftUI"
        assert b"LCLoopbackProxyGuideView" in ui_bin, "Missing LCLoopbackProxyGuideView in LiveContainerSwiftUI"
        assert b"LCUltimateBuiltInAnimeThemeEnabled" in ui_bin, "Missing LCUltimateBuiltInAnimeThemeEnabled in LiveContainerSwiftUI"
        assert b"LCATLauncherViewController" in ui_bin, "Missing native LCATLauncherViewController bridge in LiveContainerSwiftUI"
        assert b"LCBuiltInThemeHostBridge" in ui_bin, "Missing LCBuiltInThemeHostBridge in LiveContainerSwiftUI"
        assert b"LCBackgroundKeepAliveManager" in ui_bin, "Missing LCBackgroundKeepAliveManager in LiveContainerSwiftUI"
        assert b"sidestore://refreshall" in ui_bin, "Missing sidestore://refreshall trigger in LiveContainerSwiftUI"
        assert b"LCOnDevicePairingController" in ui_bin, "Missing LCOnDevicePairingController in LiveContainerSwiftUI"
        assert b"_remotepairing-pairable-host._tcp." in ui_bin, "Missing on-device self-pairing Bonjour type in LiveContainerSwiftUI"
        assert b"fixWindowSceneBlackScreen" in ui_bin, "Missing fixWindowSceneBlackScreen toggle in LiveContainerSwiftUI"
        assert b"LCUltimateCellularAutoAirplaneJIT" in ui_bin, "Missing cellular auto-airplane JIT toggle in LiveContainerSwiftUI"
        assert b"shadowrocket://install?module=" in ui_bin, "Missing Shadowrocket one-tap module scheme in LiveContainerSwiftUI"
        assert b"airplane-jit-ready" in ui_bin, "Missing airplane-jit-ready callback handler in LiveContainerSwiftUI"
        tweakloader_bin = z.read("Payload/LiveContainer.app/Frameworks/TweakLoader.dylib")
        assert b"fixWindowSceneBlackScreen" in tweakloader_bin, "Missing fixWindowSceneBlackScreen hook in TweakLoader.dylib"
        assert b"lc_window_fix.log" in tweakloader_bin, "Missing window diagnostics logger in TweakLoader.dylib"
        shared_bin = z.read("Payload/LiveContainer.app/Frameworks/LiveContainerShared.framework/LiveContainerShared")
        assert b"com.apple.mobile.lockdown" in shared_bin, "Missing TCP lockdownd loopback probe in LiveContainerShared"
        assert b"proxy_loopback" in shared_bin, "Missing proxy_loopback classification in LiveContainerShared"
        assert b"isCellularOnly" in shared_bin, "Missing cellular-only detection in LiveContainerShared"
        bg_ids = set(info.get("BGTaskSchedulerPermittedIdentifiers", []))
        assert "com.kdt.livecontainer.pairing" in bg_ids, f"Missing com.kdt.livecontainer.pairing in BGTaskSchedulerPermittedIdentifiers: {bg_ids}"

        # 7b. Verify Bundled Offline DDI (Cryptex 5-file for iOS 26.4+/27 & Personalized 3-file for iOS 17.4-26.3)
        if edition != "performance":
            cryptex_prefix = "Payload/LiveContainer.app/BundledDDI/Xcode_iOS_DDI_Cryptex/"
            pers_prefix = "Payload/LiveContainer.app/BundledDDI/Xcode_iOS_DDI_Personalized/"
            for fname, min_bytes in (
                ("BuildManifest.plist", 100_000),
                ("Image.dmg", 10_000_000),
                ("Image.dmg.trustcache", 100),
                ("Image.dmg.cryptex_info", 50),
                ("Image.dmg.root_hash", 32),
            ):
                p = cryptex_prefix + fname
                assert p in names, f"Missing bundled Cryptex DDI file: {p}"
                assert z.getinfo(p).file_size >= min_bytes, f"Bundled Cryptex DDI file too small: {p}"
            for fname, min_bytes in (
                ("BuildManifest.plist", 100_000),
                ("Image.dmg", 10_000_000),
                ("Image.dmg.trustcache", 100),
            ):
                p = pers_prefix + fname
                assert p in names, f"Missing bundled Personalized DDI file: {p}"
                assert z.getinfo(p).file_size >= min_bytes, f"Bundled Personalized DDI file too small: {p}"
            assert b"LCUltimateDDISourceMode" in ui_bin, "Missing LCUltimateDDISourceMode in LiveContainerSwiftUI"
            assert b"LCUltimateDDISourceMode" in shared_bin, "Missing LCUltimateDDISourceMode in LiveContainerShared"
            headless_bin = z.read("Payload/LiveContainer.app/Frameworks/StikJITHeadless.framework/StikJITHeadless")
            assert b"downloadDDIWithDdiPath" in headless_bin, "Missing standalone downloadDDI in StikJITHeadless"
            print("  [OK] Offline BundledDDI (Cryptex 5-file + Personalized 3-file) + online download option verified")

        # 8. Verify Built-in LCAnimeTheme + LCModHub presence/absence per edition
        theme_path = "Payload/LiveContainer.app/Frameworks/LCAnimeTheme.dylib"
        modhub_path = "Payload/LiveContainer.app/Frameworks/LCModHub.dylib"
        pack_path = "Payload/LiveContainer.app/KanameRana_Default.lctheme"
        if edition == "ultimate-thememod":
            assert theme_path in names, "ultimate-thememod MUST include Frameworks/LCAnimeTheme.dylib"
            assert modhub_path in names, "ultimate-thememod MUST include Frameworks/LCModHub.dylib"
            assert pack_path in names, "ultimate-thememod MUST include KanameRana_Default.lctheme"
            theme_bin = z.read(theme_path)
            modhub_bin = z.read(modhub_path)
            assert theme_bin[:4] in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"), "Invalid Mach-O header in LCAnimeTheme.dylib"
            assert modhub_bin[:4] in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"), "Invalid Mach-O header in LCModHub.dylib"
            assert b"1.4.3" in theme_bin, "LCAnimeTheme.dylib missing v1.4.3 version marker!"
            assert b"LCUltimateBuiltInHostManaged" in theme_bin, "LCAnimeTheme.dylib missing Frame-0 host-managed support!"
            assert b"LCUltimateBuiltInModHubEnabled" in modhub_bin, "LCModHub.dylib missing host-managed toggle support!"
            assert b"1.6.3" in modhub_bin, "LCModHub.dylib missing v1.6.3 version marker!"
            assert b".lcmodhub_bridge.json" in modhub_bin, "LCModHub.dylib missing v1.6.3 bidirectional bridge support!"
            assert b"syncExternalModsForGame:" in modhub_bin, "LCModHub.dylib missing v1.6.3 external mod sync support!"
            assert b"LCMHModDescriptionReaderVC" in modhub_bin, "LCModHub.dylib missing v1.6.3 full description reader!"
            assert b"formatModDescription:" in modhub_bin, "LCModHub.dylib missing v1.6.3 description formatter!"
            print("  [OK] Ultimate-ThemeMod built-in LCAnimeTheme v1.4.3 + LCModHub v1.6.3 + KanameRana_Default.lctheme verified")
        else:
            assert theme_path not in names, f"{edition} must NOT include LCAnimeTheme.dylib"
            assert modhub_path not in names, f"{edition} must NOT include LCModHub.dylib"
            assert pack_path not in names, f"{edition} must NOT include KanameRana_Default.lctheme"
            print(f"  [OK] {edition} cleanly excludes built-in theme/mod modules")

        print("  [OK] LCPerformanceJITCenterView + Loopback-First Guide + iOS 27 Self-Pairing verified")

    size_mb = os.path.getsize(path) / (1024 * 1024)
    digest = sha256_file(path)
    print(f"  [PASS] {os.path.basename(path)} | {size_mb:.2f} MB | SHA-256: {digest}")


def main() -> int:
    if len(sys.argv) != 3:
        print("Usage: verify_ipas.py <ultimate.ipa> <ultimate-thememod.ipa>", file=sys.stderr)
        return 2
    verify_ipa(sys.argv[1], "ultimate")
    verify_ipa(sys.argv[2], "ultimate-thememod")
    print("\nBOTH EDITIONS PASSED FORENSIC VERIFICATION!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
