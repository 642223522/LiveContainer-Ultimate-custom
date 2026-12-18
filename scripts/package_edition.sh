#!/usr/bin/env bash
set -euo pipefail

# Packages one LiveContainer 3.8.15 archive + patched SideStore 0.7.0 IPA into a final edition IPA.
# Usage: package_edition.sh <edition> <archive_path> <sidestore_ipa> <output_ipa> <dylibify_bin> <lc_repo_dir>

EDITION="$1"
ARCHIVE_PATH="$2"
SIDESTORE_IPA="$3"
OUTPUT_IPA="$4"
DYLIBIFY_BIN="$5"
LC_REPO_DIR="$6"
STIKDEBUG_IPA="${7:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "==> Packaging edition '$EDITION' into $OUTPUT_IPA"
mkdir -p "$WORK_DIR/Payload" "$WORK_DIR/ss_unpack"
cp -R "$ARCHIVE_PATH/Products/Applications/LiveContainer.app" "$WORK_DIR/Payload/LiveContainer.app"

APP_DIR="$WORK_DIR/Payload/LiveContainer.app"
PLIST="$APP_DIR/Info.plist"

# Strip StikJIT frameworks on Performance Edition and confirm zero binary linkage
if [ "$EDITION" = "performance" ]; then
  echo "==> Stripping StikJIT frameworks for Performance Edition"
  rm -rf "$APP_DIR/Frameworks/StikJIT.framework"
  rm -rf "$APP_DIR/Frameworks/StikJITHeadless.framework"
  for bin in \
    "$APP_DIR/LiveContainer" \
    "$APP_DIR/Frameworks/LiveContainerShared.framework/LiveContainerShared" \
    "$APP_DIR/PlugIns/LiveProcess.appex/LiveProcess"; do
    if otool -L "$bin" | grep -qi "StikJIT"; then
      echo "ERROR: Binary $bin unexpectedly links StikJIT in Performance Edition!" >&2
      exit 1
    fi
  done
fi

# Stamp clear LCVersionInfo preserving 3.8.15 base provenance
GIT_SHORT="$(git rev-parse --short HEAD 2>/dev/null || echo local)"
VERSION_TAG="Release (3.8.15-${EDITION}/5e25b29+${GIT_SHORT})"
/usr/libexec/PlistBuddy -c "Set :LCVersionInfo $VERSION_TAG" "$PLIST" 2>/dev/null || \
  /usr/libexec/PlistBuddy -c "Add :LCVersionInfo string $VERSION_TAG" "$PLIST"

# Inject built-in SideStore Info.plist & Settings.bundle entries (matching official LiveContainer 3.8.15)
/usr/libexec/PlistBuddy -c 'Delete :ALTAppGroups' "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Add :ALTAppGroups array' "$PLIST"
/usr/libexec/PlistBuddy -c 'Add :ALTAppGroups:0 string group.com.SideStore.SideStore' "$PLIST"

/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes:4' "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes:3' "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes:2' "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes:1' "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:1 dict" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:1:CFBundleURLName string com.kdt.livecontainer.sidestoreurlscheme" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:1:CFBundleURLSchemes array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:1:CFBundleURLSchemes:0 string sidestore" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:2 dict" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:2:CFBundleURLName string com.kdt.livecontainer.sidestorebackupurlscheme" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:2:CFBundleURLSchemes array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:2:CFBundleURLSchemes:0 string sidestore-com.kdt.livecontainer" "$PLIST"

/usr/libexec/PlistBuddy -c 'Delete :INIntentsSupported' "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :INIntentsSupported array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :INIntentsSupported:0 string RefreshAllIntent" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :INIntentsSupported:1 string ViewAppIntent" "$PLIST"

/usr/libexec/PlistBuddy -c 'Delete :NSUserActivityTypes' "$PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :NSUserActivityTypes array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSUserActivityTypes:0 string RefreshAllIntent" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSUserActivityTypes:1 string ViewAppIntent" "$PLIST"

ROOT_PLIST="$APP_DIR/Settings.bundle/Root.plist"
/usr/libexec/PlistBuddy -c "Delete :PreferenceSpecifiers:3" "$ROOT_PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3 dict" "$ROOT_PLIST"
/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3:Type string PSToggleSwitchSpecifier" "$ROOT_PLIST"
/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3:Title string Open SideStore" "$ROOT_PLIST"
/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3:Key string LCOpenSideStore" "$ROOT_PLIST"
/usr/libexec/PlistBuddy -c "Add :PreferenceSpecifiers:3:DefaultValue bool false" "$ROOT_PLIST"

# Unpack patched SideStore 0.7.0 (6c257acf) and embed as SideStoreApp.framework
echo "==> Embedding patched SideStoreApp.framework"
unzip -q "$SIDESTORE_IPA" -d "$WORK_DIR/ss_unpack"
mv "$WORK_DIR/ss_unpack/Payload/SideStore.app" "$APP_DIR/Frameworks/SideStoreApp.framework"

"$DYLIBIFY_BIN" \
  "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore" \
  "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore.dylib"
rm -f "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore"
mv "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore.dylib" \
   "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore"
ldid -S"" "$APP_DIR/Frameworks/SideStoreApp.framework/SideStore"
cp "$LC_REPO_DIR/.github/sidelc/LCAppInfo.plist" "$APP_DIR/Frameworks/SideStoreApp.framework/"

# Verify natively ibtool-compiled zh-Hans localization is present inside embedded SideStoreApp.framework
SS_DIR="$APP_DIR/Frameworks/SideStoreApp.framework"
if [ ! -f "$SS_DIR/zh-Hans.lproj/Localizable.strings" ] || [ ! -d "$SS_DIR/zh-Hans.lproj/Settings.storyboardc" ]; then
  echo "ERROR: Missing compiled zh-Hans.lproj resources inside SideStoreApp.framework!" >&2
  exit 1
fi
echo "==> Verified compiled zh-Hans.lproj inside SideStoreApp.framework"

# Copy SideStore Intents & AppIntents metadata
cp "$APP_DIR/Frameworks/SideStoreApp.framework/Intents.intentdefinition" "$APP_DIR/"
cp "$APP_DIR/Frameworks/SideStoreApp.framework/ViewApp.intentdefinition" "$APP_DIR/"
cp -R "$APP_DIR/Frameworks/SideStoreApp.framework/Metadata.appintents" "$APP_DIR/Metadata.appintents"
sed -i '' 's/9SideStore20RefreshAllAppsIntentV/16SideStoreSupport20RefreshAllAppsIntentV/g' \
  "$APP_DIR/Metadata.appintents/extract.actionsdata"
sed -i '' 's/9SideStore26RefreshAllAppsWidgetIntentV/16SideStoreSupport26RefreshAllAppsWidgetIntentV/g' \
  "$APP_DIR/Metadata.appintents/extract.actionsdata"

# Move & rename AltWidgetExtension -> LiveWidgetExtension (no extra App IDs beyond original 4 extensions)
mv "$APP_DIR/Frameworks/SideStoreApp.framework/PlugIns/AltWidgetExtension.appex" \
   "$APP_DIR/PlugIns/LiveWidgetExtension.appex"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.kdt.livecontainer.LiveWidget" \
  "$APP_DIR/PlugIns/LiveWidgetExtension.appex/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable LiveWidgetExtension" \
  "$APP_DIR/PlugIns/LiveWidgetExtension.appex/Info.plist"
mv "$APP_DIR/PlugIns/LiveWidgetExtension.appex/AltWidgetExtension" \
   "$APP_DIR/PlugIns/LiveWidgetExtension.appex/LiveWidgetExtension"
ldid -S"$LC_REPO_DIR/.github/sidelc/LiveWidgetExtension_adhoc.xml" \
  "$APP_DIR/PlugIns/LiveWidgetExtension.appex/LiveWidgetExtension"

# Embed full StikDebug 3.3.0 as StikDebugApp.framework on Ultimate editions (0 extra App IDs)
if [ "$EDITION" != "performance" ] && [ -n "$STIKDEBUG_IPA" ] && [ -f "$STIKDEBUG_IPA" ]; then
  echo "==> Embedding StikDebug 3.3.0 as StikDebugApp.framework"
  mkdir -p "$WORK_DIR/sd_unpack"
  unzip -q "$STIKDEBUG_IPA" -d "$WORK_DIR/sd_unpack"
  mv "$WORK_DIR/sd_unpack/Payload/StikDebug.app" "$APP_DIR/Frameworks/StikDebugApp.framework"
  # Strip KeepAliveWidget.appex bundled in StikDebug 3.3.0+ to guarantee 0 extra App IDs
  rm -rf "$APP_DIR/Frameworks/StikDebugApp.framework/PlugIns"

  "$DYLIBIFY_BIN" \
    "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug" \
    "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug.dylib"
  rm -f "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug"
  mv "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug.dylib" \
     "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug"
  ldid -S"" "$APP_DIR/Frameworks/StikDebugApp.framework/StikDebug"
  cp "$LC_REPO_DIR/.github/stikdebug/LCAppInfo.plist" "$APP_DIR/Frameworks/StikDebugApp.framework/"

  STIKDEBUG_DIR="$APP_DIR/Frameworks/StikDebugApp.framework"
  for strings_file in "$REPO_ROOT/StikDebugPatches/"*/Localizable.strings; do
    locale="$(basename "$(dirname "$strings_file")")"
    mkdir -p "$STIKDEBUG_DIR/$locale.lproj"
    plutil -lint "$strings_file"
    plutil -convert binary1 -o "$STIKDEBUG_DIR/$locale.lproj/Localizable.strings" "$strings_file"
  done

  # Register stikdebug:// and stikjit:// URL schemes on host LiveContainer so external
  # SideStore-installed apps can invoke Built-in StikDebug directly.
  /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:3 dict" "$PLIST"
  /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:3:CFBundleURLName string com.kdt.livecontainer.stikdebugurlscheme" "$PLIST"
  /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:3:CFBundleURLSchemes array" "$PLIST"
  /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:3:CFBundleURLSchemes:0 string stikdebug" "$PLIST"
  /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:4 dict" "$PLIST"
  /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:4:CFBundleURLName string com.kdt.livecontainer.stikjiturlscheme" "$PLIST"
  /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:4:CFBundleURLSchemes array" "$PLIST"
  /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:4:CFBundleURLSchemes:0 string stikjit" "$PLIST"
fi

# Embed Official Offline DDI (Cryptex for iOS 26.4+/27 & Personalized for iOS 17.4-26.3) on Ultimate editions
if [ "$EDITION" != "performance" ] && [ -n "${BUNDLED_DDI_DIR:-}" ] && [ -d "$BUNDLED_DDI_DIR" ]; then
  echo "==> Embedding Offline BundledDDI (Cryptex + Personalized)"
  rm -rf "$APP_DIR/BundledDDI"
  mkdir -p "$APP_DIR/BundledDDI"
  cp -R "$BUNDLED_DDI_DIR/Xcode_iOS_DDI_Cryptex" "$APP_DIR/BundledDDI/Xcode_iOS_DDI_Cryptex"
  cp -R "$BUNDLED_DDI_DIR/Xcode_iOS_DDI_Personalized" "$APP_DIR/BundledDDI/Xcode_iOS_DDI_Personalized"
fi

# Embed Built-in LCAnimeTheme + LCModHub + default theme pack on Ultimate-ThemeMod edition (0 extra App IDs)
if [ "$EDITION" = "ultimate-thememod" ]; then
  echo "==> Embedding Built-in LCAnimeTheme + LCModHub + KanameRana_Default.lctheme"
  if [ -z "${BUILTIN_ANIME_THEME_DYLIB:-}" ] || [ ! -f "$BUILTIN_ANIME_THEME_DYLIB" ]; then
    echo "ERROR: Missing BUILTIN_ANIME_THEME_DYLIB for ultimate-thememod edition!" >&2
    exit 1
  fi
  if [ -z "${BUILTIN_MODHUB_DYLIB:-}" ] || [ ! -f "$BUILTIN_MODHUB_DYLIB" ]; then
    echo "ERROR: Missing BUILTIN_MODHUB_DYLIB for ultimate-thememod edition!" >&2
    exit 1
  fi
  cp "$BUILTIN_ANIME_THEME_DYLIB" "$APP_DIR/Frameworks/LCAnimeTheme.dylib"
  ldid -S"" "$APP_DIR/Frameworks/LCAnimeTheme.dylib"
  cp "$BUILTIN_MODHUB_DYLIB" "$APP_DIR/Frameworks/LCModHub.dylib"
  ldid -S"" "$APP_DIR/Frameworks/LCModHub.dylib"
  if [ -n "${BUILTIN_THEME_PACK:-}" ] && [ -f "$BUILTIN_THEME_PACK" ]; then
    cp "$BUILTIN_THEME_PACK" "$APP_DIR/KanameRana_Default.lctheme"
  fi
fi

# Package final IPA
mkdir -p "$(dirname "$OUTPUT_IPA")"
ABS_OUT="$(cd "$(dirname "$OUTPUT_IPA")" && pwd)/$(basename "$OUTPUT_IPA")"
rm -f "$ABS_OUT"
(cd "$WORK_DIR" && zip -qr "$ABS_OUT" Payload -x "._*" -x ".DS_Store" -x "__MACOSX")
echo "==> Created $ABS_OUT ($(du -h "$ABS_OUT" | awk '{print $1}'))"
