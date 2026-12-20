#!/usr/bin/env bash
set -euo pipefail

# Clones exact LiveContainer/SideStore@6c257acf + submodules (SideSign@752d1ef6)
# and applies our source-level memory entitlement retention & tiered fallback patches,
# plus the custom remove-sources-tabs patch (built-in SideStore keeps only My Apps + Settings).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="${1:-SideStore-patched}"
SIDESTORE_COMMIT="6c257acf15ef95a47759aaf4ff73819d5305d03a"
EXPECTED_SIDESIGN_COMMIT="752d1ef602aa792a432ffa1e71646dc1ecf7363c"
EXPECTED_MINIMUXER_COMMIT="f7799c48a95a09ec4c94a8df58b0a55e0d8bb2bb"

rm -rf "$TARGET_DIR"
mkdir -p "$TARGET_DIR"

echo "==> Cloning LiveContainer/SideStore @ $SIDESTORE_COMMIT"
git -C "$TARGET_DIR" init -q
git -C "$TARGET_DIR" remote add origin https://github.com/LiveContainer/SideStore.git
git -C "$TARGET_DIR" fetch --depth=1 origin "$SIDESTORE_COMMIT"
git -C "$TARGET_DIR" checkout -q FETCH_HEAD

echo "==> Initializing submodules (shallow)"
git -C "$TARGET_DIR" submodule update --init --recursive --depth=1

ACTUAL_SIDESIGN="$(git -C "$TARGET_DIR/Dependencies/SideSign" rev-parse HEAD)"
echo "==> SideSign HEAD: $ACTUAL_SIDESIGN"
if [ "$ACTUAL_SIDESIGN" != "$EXPECTED_SIDESIGN_COMMIT" ]; then
  echo "ERROR: Expected SideSign commit $EXPECTED_SIDESIGN_COMMIT, got $ACTUAL_SIDESIGN" >&2
  exit 1
fi

echo "==> Applying SideSign memory entitlement retention patch"
git -C "$TARGET_DIR/Dependencies/SideSign" apply --check "$SCRIPT_DIR/sidesign-752d1ef6-keep-memory-entitlements.patch"
git -C "$TARGET_DIR/Dependencies/SideSign" apply "$SCRIPT_DIR/sidesign-752d1ef6-keep-memory-entitlements.patch"

echo "==> Applying SideSign wildcard-profile entitlements patch (custom v32 p12 signing)"
git -C "$TARGET_DIR/Dependencies/SideSign" apply --check "$SCRIPT_DIR/sidesign-752d1ef6-wildcard-entitlements.patch"
git -C "$TARGET_DIR/Dependencies/SideSign" apply "$SCRIPT_DIR/sidesign-752d1ef6-wildcard-entitlements.patch"

ACTUAL_MINIMUXER="$(git -C "$TARGET_DIR/Dependencies/minimuxer" rev-parse HEAD)"
echo "==> minimuxer HEAD: $ACTUAL_MINIMUXER"
if [ "$ACTUAL_MINIMUXER" != "$EXPECTED_MINIMUXER_COMMIT" ]; then
  echo "ERROR: Expected minimuxer commit $EXPECTED_MINIMUXER_COMMIT, got $ACTUAL_MINIMUXER" >&2
  exit 1
fi

echo "==> Applying minimuxer dual-stack IPv6 + 10.7.0.1 loopback patch"
git -C "$TARGET_DIR/Dependencies/minimuxer" apply --check "$SCRIPT_DIR/minimuxer-f7799c48-dualstack-loopback.patch"
git -C "$TARGET_DIR/Dependencies/minimuxer" apply "$SCRIPT_DIR/minimuxer-f7799c48-dualstack-loopback.patch"

echo "==> Applying SideStore tiered portal fallback & preservation patch"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-044bd72a-memory-entitlement-fallback.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-044bd72a-memory-entitlement-fallback.patch"

echo "==> Applying SideStore one-tap refreshall deeplink patch"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-044bd72a-refreshall-deeplink.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-044bd72a-refreshall-deeplink.patch"

echo "==> Applying SideStore zh-Hans SwiftUI localization helper patch"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-044bd72a-zh-hans-swiftui.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-044bd72a-zh-hans-swiftui.patch"

echo "==> Applying SideStore remove-sources-tabs patch (custom: keep only My Apps + Settings)"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-6c257acf-remove-sources-tabs.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-6c257acf-remove-sources-tabs.patch"

echo "==> Applying SideStore headless sign-in facade patch (custom v21)"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-6c257acf-headless-signin.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-6c257acf-headless-signin.patch"

echo "==> Applying SideStore p12 certificate-signing facade patch (custom v32)"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-6c257acf-certsign.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-6c257acf-certsign.patch"

echo "==> Applying SideStore session-share patch (custom V8: keychain dedupe + silent re-login on expired token)"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-6c257acf-session-share.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-6c257acf-session-share.patch"

echo "==> Applying SideStore refresh-fix patch (custom V10: no silent refresh no-op)"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-6c257acf-refresh-fix.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-6c257acf-refresh-fix.patch"

echo "==> Applying SideStore refresh-fix2 patch (custom V11: empty refresh is not success, every op leaves a record)"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-6c257acf-refresh-fix2.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-6c257acf-refresh-fix2.patch"

echo "==> Applying SideStore cellular-host patch (custom V12: extension guest skips cellular toggle, host runs it)"
git -C "$TARGET_DIR" apply --check "$SCRIPT_DIR/sidestore-6c257acf-cellular-host.patch"
git -C "$TARGET_DIR" apply "$SCRIPT_DIR/sidestore-6c257acf-cellular-host.patch"

echo "==> Verifying applied diffs"
git -C "$TARGET_DIR/Dependencies/SideSign" diff --stat
git -C "$TARGET_DIR" diff --stat

echo "==> SideStore patched successfully at $TARGET_DIR"
