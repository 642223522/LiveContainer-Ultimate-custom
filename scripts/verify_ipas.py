#!/usr/bin/env python3
import os, plistlib, sys, zipfile
for path in sys.argv[1:]:
    print(f"=== {os.path.basename(path)} ===")
    with zipfile.ZipFile(path) as z:
        assert z.testzip() is None
        names=set(z.namelist())
        info=plistlib.loads(z.read("Payload/LiveContainer.app/Info.plist"))
        assert info["CFBundleIdentifier"]=="com.kdt.livecontainer"
        assert info["CFBundleShortVersionString"]=="3.8.18", info["CFBundleShortVersionString"]
        assert any("Frameworks/IDevice.framework/IDevice" in n for n in names), "IDevice.framework missing"
        assert any(n.endswith("Frameworks/LCSwitcher.dylib") for n in names), "LCSwitcher.dylib missing"
        for bad in ["SideStoreApp.framework","StikDebugApp.framework","BundledDDI","LCAnimeTheme","LCModHub","LCQuickSwitcher","StikPairFFI"]:
            assert not any(bad in n for n in names), bad
        print(f"  OK slim entries={len(names)} version={info.get('LCVersionInfo')}")
