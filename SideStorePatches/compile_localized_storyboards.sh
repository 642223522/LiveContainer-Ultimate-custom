#!/usr/bin/env bash
set -euo pipefail

# Usage: compile_localized_storyboards.sh <sidestore_source_dir> <sidestore_app_dir>
SRC_DIR="$1"
APP_DIR="$2"
LOCALIZATIONS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$APP_DIR/en.lproj"

compile_ib() {
  local src_file="$SRC_DIR/$1"
  local strings_file="$2/$3.strings"
  local output_name="$3.$4"
  local localized_ib="$TMP_DIR/$locale/$(basename "$src_file")"

  ibtool --strings-file "$strings_file" --write "$localized_ib" "$src_file"
  ibtool --compile "$5/$output_name" --module SideStore --auto-activate-custom-fonts \
    --target-device iphone --target-device ipad --minimum-deployment-target 15.0 "$localized_ib"
}

SS_PLIST="$APP_DIR/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleLocalizations' "$SS_PLIST" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Add :CFBundleLocalizations array' "$SS_PLIST"
/usr/libexec/PlistBuddy -c 'Add :CFBundleLocalizations:0 string en' "$SS_PLIST"

compile_locale() {
  local strings_dir="$1"
  local locale="$2"
  local locale_dir="$APP_DIR/$locale.lproj"
  mkdir -p "$locale_dir" "$TMP_DIR/$locale"
  plutil -lint "$strings_dir"/*.strings
  plutil -convert binary1 -o "$locale_dir/Localizable.strings" "$strings_dir/Localizable.strings"
  compile_ib "AltStore/iOS/Main.storyboard" "$strings_dir" Main storyboardc "$locale_dir"
  compile_ib "AltStore/Settings/Settings.storyboard" "$strings_dir" Settings storyboardc "$locale_dir"
  compile_ib "AltStore/Authentication/Authentication.storyboard" "$strings_dir" Authentication storyboardc "$locale_dir"
  compile_ib "AltStore/Sources/Sources.storyboard" "$strings_dir" Sources storyboardc "$locale_dir"
  compile_ib "AltStore/My Apps/InstalledAppsCollectionHeaderView.xib" "$strings_dir" InstalledAppsCollectionHeaderView nib "$locale_dir"
  compile_ib "AltStore/My Apps/UpdateCollectionViewCell.xib" "$strings_dir" UpdateCollectionViewCell nib "$locale_dir"
  compile_ib "AltStore/Settings/AboutPatreonHeaderView.xib" "$strings_dir" AboutPatreonHeaderView nib "$locale_dir"
  compile_ib "AltStore/Settings/SettingsHeaderFooterView.xib" "$strings_dir" SettingsHeaderFooterView nib "$locale_dir"
  echo "==> Compiled SideStore storyboards and strings for $locale"
}

for resource in Main.storyboardc Settings.storyboardc Authentication.storyboardc Sources.storyboardc \
    InstalledAppsCollectionHeaderView.nib UpdateCollectionViewCell.nib AboutPatreonHeaderView.nib SettingsHeaderFooterView.nib; do
  if [ -e "$APP_DIR/$resource" ]; then
    mv "$APP_DIR/$resource" "$APP_DIR/en.lproj/$resource"
  fi
done

jobs=()
for strings_dir in "$LOCALIZATIONS_DIR"/*/; do
  [ -f "$strings_dir/Localizable.strings" ] || continue
  locale="$(basename "$strings_dir")"
  /usr/libexec/PlistBuddy -c "Add :CFBundleLocalizations:1 string $locale" "$SS_PLIST"
  compile_locale "$strings_dir" "$locale" &
  jobs+=("$!")
  if [ "${#jobs[@]}" -eq 4 ]; then
    for pid in "${jobs[@]}"; do wait "$pid"; done
    jobs=()
  fi
done
for pid in "${jobs[@]+"${jobs[@]}"}"; do wait "$pid"; done
