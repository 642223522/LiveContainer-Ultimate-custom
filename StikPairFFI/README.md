# StikPairFFI — V30 已退役
自研 Rust RSD FFI（stikrsd_*）整块删除，内置 JIT 改走 Gnoix JIT 块 +
`Vendor/IDevice.framework`（dlopen）。此目录只剩空壳构建脚本，
因构建 token 无 workflow scope 无法改流水线；产物不链接、不进 IPA。
