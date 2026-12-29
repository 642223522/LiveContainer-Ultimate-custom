#!/usr/bin/env bash
set -euo pipefail
# 缝合怪 V39: standalone LC archive + vendored IDevice/OpenSSL frameworks.
# No embedded SideStore/StikDebug/DDI/theme/skin/ModHub.
# Args kept for workflow compatibility: edition archive sidestore_ipa output dylibify lc_repo [stikdebug]
EDITION="$1"; ARCHIVE_PATH="$2"; OUTPUT_IPA="$4"
WORK_DIR="$(mktemp -d)"; trap 'rm -rf "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/Payload"
cp -R "$ARCHIVE_PATH/Products/Applications/LiveContainer.app" "$WORK_DIR/Payload/LiveContainer.app"
APP_DIR="$WORK_DIR/Payload/LiveContainer.app"; PLIST="$APP_DIR/Info.plist"
# V32: Gnoix JIT 引擎 dlopen 的 IDevice.framework（Vendor/，打包时拷入 Frameworks）
mkdir -p "$APP_DIR/Frameworks"
rm -rf "$APP_DIR/Frameworks/IDevice.framework"
cp -R "$(cd "$(dirname "$0")/.." && pwd)/Vendor/IDevice.framework" "$APP_DIR/Frameworks/IDevice.framework"
test -f "$APP_DIR/Frameworks/IDevice.framework/IDevice"
# V39: 官方插件通用依赖 OpenSSL.framework（Vendor/ 预编译 arm64，
# Apache-2.0，照 IDevice 方式打包拷入；插件 @rpath 依赖可解析）
rm -rf "$APP_DIR/Frameworks/OpenSSL.framework"
# -P 保符号链接（Headers/openssl 链回 Headers，cp -R 跟随会递归膨胀）；
# 运行时不需要 Headers/Modules，直接剥掉瘦身。
cp -RP "$(cd "$(dirname "$0")/.." && pwd)/Vendor/OpenSSL.framework" "$APP_DIR/Frameworks/OpenSSL.framework"
rm -rf "$APP_DIR/Frameworks/OpenSSL.framework/Headers" "$APP_DIR/Frameworks/OpenSSL.framework/Modules"
# V39: 通用依赖齐全性校验，缺一即打包失败不交付
for fw in GnoixPluginKit Kingfisher ZIPFoundation OpenSSL IDevice; do
  test -f "$APP_DIR/Frameworks/$fw.framework/$fw" || { echo "missing Frameworks/$fw.framework"; exit 1; }
done
# V79: 内置多任务管理器 LCSwitcher.dylib（Vendor/，打包拷入 Frameworks，宿主 bootstrap dlopen）
rm -f "$APP_DIR/Frameworks/LCSwitcher.dylib"
cp "$(cd "$(dirname "$0")/.." && pwd)/Vendor/LCSwitcher.dylib" "$APP_DIR/Frameworks/LCSwitcher.dylib"
test -f "$APP_DIR/Frameworks/LCSwitcher.dylib"
rm -rf "$APP_DIR/Frameworks/SideStoreApp.framework" "$APP_DIR/Frameworks/StikDebugApp.framework" "$APP_DIR/BundledDDI" "$APP_DIR/Frameworks/LCAnimeTheme.dylib" "$APP_DIR/Frameworks/LCModHub.dylib"
GIT_SHORT="$(git rev-parse --short HEAD 2>/dev/null || echo local)"
VERSION_TAG="Release (3.8.18+${GIT_SHORT})"
/usr/libexec/PlistBuddy -c "Set :LCVersionInfo $VERSION_TAG" "$PLIST" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :LCVersionInfo string $VERSION_TAG" "$PLIST"
mkdir -p "$(dirname "$OUTPUT_IPA")"
ABS_OUT="$(cd "$(dirname "$OUTPUT_IPA")" && pwd)/$(basename "$OUTPUT_IPA")"
rm -f "$ABS_OUT"
(cd "$WORK_DIR" && zip -qr "$ABS_OUT" Payload -x "._*" -x ".DS_Store" -x "__MACOSX")
echo "Packaged slim $EDITION -> $ABS_OUT"
