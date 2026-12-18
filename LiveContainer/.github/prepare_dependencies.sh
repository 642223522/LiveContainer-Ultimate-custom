#!/usr/bin/env bash
set -euo pipefail

mkdir -p Dependencies

if [ ! -d Dependencies/StikJIT.xcframework ]; then
  curl -fsSL -o StikJIT.xcframework.zip https://github.com/StikDebug/StikJIT/releases/download/2.0.1/StikJIT.xcframework.zip
  unzip -q -o StikJIT.xcframework.zip
  rm -f StikJIT.xcframework.zip
  mv StikJIT.xcframework Dependencies/StikJIT.xcframework
fi
