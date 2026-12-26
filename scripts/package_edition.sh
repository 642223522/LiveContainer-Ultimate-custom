#!/usr/bin/env bash
set -euo pipefail
# 缝合怪 V21 clean: standalone LC archive only. No embedded SideStore/StikDebug/DDI/theme.
# Args kept for workflow compatibility: edition archive sidestore_ipa output dylibify lc_repo [stikdebug]
EDITION="$1"; ARCHIVE_PATH="$2"; OUTPUT_IPA="$4"
WORK_DIR="$(mktemp -d)"; trap 'rm -rf "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/Payload"
cp -R "$ARCHIVE_PATH/Products/Applications/LiveContainer.app" "$WORK_DIR/Payload/LiveContainer.app"
APP_DIR="$WORK_DIR/Payload/LiveContainer.app"; PLIST="$APP_DIR/Info.plist"
rm -rf "$APP_DIR/Frameworks/SideStoreApp.framework" "$APP_DIR/Frameworks/StikDebugApp.framework" "$APP_DIR/BundledDDI" "$APP_DIR/Frameworks/LCAnimeTheme.dylib" "$APP_DIR/Frameworks/LCModHub.dylib"
GIT_SHORT="$(git rev-parse --short HEAD 2>/dev/null || echo local)"
VERSION_TAG="Release (3.8.16-v28/8db9124+${GIT_SHORT})"
/usr/libexec/PlistBuddy -c "Set :LCVersionInfo $VERSION_TAG" "$PLIST" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :LCVersionInfo string $VERSION_TAG" "$PLIST"
mkdir -p "$(dirname "$OUTPUT_IPA")"
ABS_OUT="$(cd "$(dirname "$OUTPUT_IPA")" && pwd)/$(basename "$OUTPUT_IPA")"
rm -f "$ABS_OUT"
(cd "$WORK_DIR" && zip -qr "$ABS_OUT" Payload -x "._*" -x ".DS_Store" -x "__MACOSX")
echo "Packaged slim $EDITION -> $ABS_OUT"
