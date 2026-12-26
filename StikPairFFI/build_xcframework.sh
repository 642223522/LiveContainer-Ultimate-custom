#!/usr/bin/env bash
# 缝合怪 V30: StikPairFFI 已整块退役（自研 stikrsd_* 删除，JIT 走 Gnoix 引擎 +
# Vendor/IDevice.framework dlopen）。本脚本只留空壳：构建 token 无 workflow
# scope 改不了流水线，旧流水线仍调用它——生成空目录让其空转，产物不链接、
# 不进 IPA（pbxproj 引用已删，verify_ipas.py 断言 IPA 无 StikPairFFI）。
set -euo pipefail
mkdir -p "$1"
echo "StikPairFFI retired in V30; empty stub at $1"
