#!/usr/bin/env bash
set -euo pipefail

# Builds arm64 iOS static StikPairFFI.xcframework for iOS 27 on-device wireless self-pairing.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_PATH="${1:-$SCRIPT_DIR/../LiveContainer/Dependencies/StikPairFFI.xcframework}"

export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"

cd "$SCRIPT_DIR"
echo "==> Building StikPairFFI (aarch64-apple-ios, deployment target $IPHONEOS_DEPLOYMENT_TARGET)"
cargo build --release --target aarch64-apple-ios

echo "==> Packaging StikPairFFI.xcframework -> $OUT_PATH"
rm -rf "$OUT_PATH"
mkdir -p "$(dirname "$OUT_PATH")"
xcodebuild -create-xcframework \
  -library target/aarch64-apple-ios/release/libstikpair_ffi.a \
  -headers include \
  -output "$OUT_PATH"

ls -lh "$OUT_PATH/ios-arm64/libstikpair_ffi.a"
