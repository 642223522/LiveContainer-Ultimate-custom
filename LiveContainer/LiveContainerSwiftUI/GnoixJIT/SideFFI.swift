// 缝合怪 V30 — Gnoix JIT 块移植
// 来源：Gnoix (oilycn) Gnoix/AutoSign/Services/SideFFI.swift，commit 1568aed (v1.3.40)，AGPL-3.0。
// 裁剪：只留隧道/DDI/debug_proxy/heartbeat/配对 host 符号；删 AFC/HouseArrest/misagent/installation_proxy 与 si_* 签名账号符号（ID 登录已删）。dlopen IDevice.framework，不静态链接。
// 缝合怪 V48 补回 AFC + installation_proxy 符号（afc_client_connect(_rsd)/afc_make_directory/afc_file_*/afc_client_free、
// installation_proxy_connect(_rsd)/installation_proxy_install_with_callback/installation_proxy_client_free），
// 供 SideRemoteInstallerService.installIPA 装机通道；HouseArrest/misagent 仍未补。符号已核 Vendor/IDevice.framework 导出表。
// 修改处以「缝合怪 V30 修改」标注；原始注释保留。许可见仓库 LICENSE 与 THIRD_PARTY_NOTICES.md。

import Foundation
import Darwin

/// IDevice.framework 动态符号解析器（缝合怪 V30 修改：单库，只从 IDevice 解析，杜绝跨库句柄混用）
enum SideFFI {
    // MARK: - Plist 符号
    typealias FnPlistFree = @convention(c) (plist_t?) -> Void
    typealias FnLogInit = @convention(c) (
        (@convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void)?,
        UnsafeMutableRawPointer?
    ) -> Int32

    static let logInit: FnLogInit? = loadOptional("si_log_init")
    typealias FnAdapterFree = @convention(c) (OpaquePointer) -> Void
    static let adapterFree: FnAdapterFree = loadPreferIDevice("adapter_free")
    static let plistFree: FnPlistFree = loadPreferIDevice("plist_free")
    // MARK: - AFC & installation_proxy 装机符号（缝合怪 V48 补回，声明照 Gnoix 原文）
    typealias FnConnectRsd = @convention(c) (OpaquePointer, OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnMakeDirectory = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnFileOpen = @convention(c) (OpaquePointer, UnsafePointer<CChar>, AfcFopenMode, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnFileWrite = @convention(c) (OpaquePointer, UnsafeRawPointer, Int) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnFileClose = @convention(c) (OpaquePointer) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnClientFree = @convention(c) (OpaquePointer) -> Void
    /// Lockdown provider 版子服务连接（afc_client_connect / installation_proxy_connect 共用签名，Gnoix 原名）
    typealias FnMisagentConnect = @convention(c) (
        OpaquePointer,                                                         // provider (IdeviceProviderHandle)
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnInstallationProxyConnectRsd = @convention(c) (
        OpaquePointer,
        OpaquePointer,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnInstallationProxyClientFree = @convention(c) (OpaquePointer) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnInstallationProxyInstallWithCallback = @convention(c) (
        OpaquePointer,
        UnsafePointer<CChar>,
        OpaquePointer?,
        (@convention(c) (UInt64, UnsafeMutableRawPointer?) -> Void)?,
        UnsafeMutableRawPointer?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    static let connectRsd: FnConnectRsd = loadPreferIDevice("afc_client_connect_rsd")
    static let makeDirectory: FnMakeDirectory = loadPreferIDevice("afc_make_directory")
    static let fileOpen: FnFileOpen = loadPreferIDevice("afc_file_open")
    static let fileWrite: FnFileWrite = loadPreferIDevice("afc_file_write")
    static let fileClose: FnFileClose = loadPreferIDevice("afc_file_close")
    static let clientFree: FnClientFree = loadPreferIDevice("afc_client_free")
    static let afcClientConnect: FnMisagentConnect? = loadIDevice("afc_client_connect")
    static let installationProxyConnect: FnMisagentConnect? = loadIDevice("installation_proxy_connect")
    static let installationProxyConnectRsd: FnInstallationProxyConnectRsd = loadPreferIDevice("installation_proxy_connect_rsd")
    static let installationProxyClientFree: FnInstallationProxyClientFree = loadPreferIDevice("installation_proxy_client_free")
    static let installationProxyInstallWithCallback: FnInstallationProxyInstallWithCallback = loadPreferIDevice("installation_proxy_install_with_callback")
    // MARK: - misagent 描述文件符号（缝合怪 V50 补回，符号已核 IDevice 导出表）
    typealias FnMisagentInstall = @convention(c) (
        OpaquePointer, UnsafePointer<UInt8>, Int
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    static let misagentConnect: FnMisagentConnect? = loadIDevice("misagent_connect")
    static let misagentConnectRsd: FnConnectRsd? = loadIDevice("misagent_connect_rsd")
    static let misagentInstall: FnMisagentInstall? = loadIDevice("misagent_install")
    static let misagentClientFree: FnInstallationProxyClientFree? = loadIDevice("misagent_client_free")
    // MARK: - 缝合怪 V52 Gnoix AutoSign 补回符号（声明照 Gnoix 原文）
    struct RawAfcFileInfo {
        var size: Int = 0
        var blocks: Int = 0
        var creation: Int64 = 0
        var modified: Int64 = 0
        var st_nlink: UnsafeMutablePointer<CChar>? = nil
        var st_ifmt: UnsafeMutablePointer<CChar>? = nil
        var st_link_target: UnsafeMutablePointer<CChar>? = nil
    }
    typealias FnAfcListDirectory = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>, UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnAfcGetFileInfo = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafeMutableRawPointer) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnAfcFileInfoFree = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias FnAfcFileReadEntire = @convention(c) (OpaquePointer, UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>, UnsafeMutablePointer<Int>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnAfcFileReadDataFree = @convention(c) (UnsafeMutablePointer<UInt8>?, Int) -> Void
    typealias FnIdeviceOuterSliceFree = @convention(c) (UnsafeMutableRawPointer?, Int) -> Void
    typealias FnHouseArrestConnectRsd = @convention(c) (OpaquePointer, OpaquePointer, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnHouseArrestVend = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnHouseArrestFree = @convention(c) (OpaquePointer) -> Void
    typealias FnMisagentRemove = @convention(c) (OpaquePointer, UnsafePointer<CChar>?) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnMisagentCopyAll = @convention(c) (OpaquePointer, UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?>?, UnsafeMutablePointer<UnsafeMutablePointer<Int>?>?, UnsafeMutablePointer<Int>?) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnMisagentFreeProfiles = @convention(c) (UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?, UnsafeMutablePointer<Int>?, Int) -> Void
    typealias FnInstallationProxyUninstall = @convention(c) (OpaquePointer, UnsafePointer<CChar>?, OpaquePointer?) -> UnsafeMutablePointer<IdeviceFfiError>?
    static let afcListDirectory: FnAfcListDirectory? = loadIDevice("afc_list_directory")
    static let afcGetFileInfo: FnAfcGetFileInfo? = loadIDevice("afc_get_file_info")
    static let afcFileInfoFree: FnAfcFileInfoFree? = loadIDevice("afc_file_info_free")
    static let afcFileReadEntire: FnAfcFileReadEntire? = loadIDevice("afc_file_read_entire")
    static let afcFileReadDataFree: FnAfcFileReadDataFree? = loadIDevice("afc_file_read_data_free")
    static let ideviceOuterSliceFree: FnIdeviceOuterSliceFree? = loadIDevice("idevice_outer_slice_free")
    static let houseArrestConnectRsd: FnHouseArrestConnectRsd? = loadIDevice("house_arrest_client_connect_rsd")
    static let houseArrestVendContainer: FnHouseArrestVend? = loadIDevice("house_arrest_vend_container")
    static let houseArrestVendDocuments: FnHouseArrestVend? = loadIDevice("house_arrest_vend_documents")
    static let houseArrestFree: FnHouseArrestFree? = loadIDevice("house_arrest_client_free")
    static let misagentRemove: FnMisagentRemove? = loadIDevice("misagent_remove")
    static let misagentCopyAll: FnMisagentCopyAll? = loadIDevice("misagent_copy_all")
    static let misagentFreeProfiles: FnMisagentFreeProfiles? = loadIDevice("misagent_free_profiles")
    static let installationProxyUninstall: FnInstallationProxyUninstall? = loadIDevice("installation_proxy_uninstall")

    // MARK: - lockdownd heartbeat 符号 (CoreDeviceProxy 必需)
    // loopback VPN 过来的 lockdownd 连接会被系统当成网络 host，必须持续回答 Marco/Polo；
    // 否则 CoreDeviceProxy 完成 TLS 后会在 tunnel 请求上被直接挂断。
    typealias FnHeartbeatConnect = @convention(c) (
        OpaquePointer,                                                         // provider
        UnsafeMutablePointer<OpaquePointer?>?                                  // out client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnHeartbeatGetMarco = @convention(c) (
        OpaquePointer,                                                         // client
        UInt64,                                                                // interval
        UnsafeMutablePointer<UInt64>?                                          // out new interval
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnHeartbeatSendPolo = @convention(c) (
        OpaquePointer                                                          // client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnHeartbeatConnectRsd = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnHeartbeatClientFree = @convention(c) (OpaquePointer?) -> Void

    static let heartbeatConnect: FnHeartbeatConnect? = loadIDevice("heartbeat_connect")
    static let heartbeatConnectRsd: FnHeartbeatConnectRsd? = loadIDevice("heartbeat_connect_rsd")
    static let heartbeatGetMarco: FnHeartbeatGetMarco? = loadIDevice("heartbeat_get_marco")
    static let heartbeatSendPolo: FnHeartbeatSendPolo? = loadIDevice("heartbeat_send_polo")
    static let heartbeatClientFree: FnHeartbeatClientFree? = loadIDevice("heartbeat_client_free")
    // MARK: - lockdownd / image_mounter / cryptex 开发者镜像 (DDI) 挂载符号
    typealias FnLockdowndConnectRsd = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnLockdowndGetValue = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafePointer<CChar>?,                                                 // key
        UnsafePointer<CChar>?,                                                 // domain
        UnsafeMutablePointer<plist_t?>?                                        // out_plist
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnLockdowndClientFree = @convention(c) (
        OpaquePointer?                                                         // client
    ) -> Void

    typealias FnPlistGetStringPtr = @convention(c) (
        plist_t?,                                                              // plist node
        UnsafeMutablePointer<UInt64>?                                          // out length
    ) -> UnsafePointer<CChar>?

    typealias FnPlistGetUintVal = @convention(c) (
        plist_t?,                                                              // plist integer node
        UnsafeMutablePointer<UInt64>?                                          // out value
    ) -> Void

    typealias FnImageMounterConnectRsd = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_client
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnImageMounterFree = @convention(c) (
        OpaquePointer?                                                         // client
    ) -> Void

    typealias FnImageMounterCopyDevices = @convention(c) (
        OpaquePointer,                                                         // client
        UnsafeMutablePointer<UnsafeMutablePointer<plist_t?>?>?,                // out_devices
        UnsafeMutablePointer<Int>?                                             // out_count
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnImageMounterMountPersonalizedRsd = @convention(c) (
        OpaquePointer,                                                         // client
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafePointer<UInt8>?,                                                 // image
        Int,                                                                   // image_len
        UnsafePointer<UInt8>?,                                                 // trust_cache
        Int,                                                                   // trust_cache_len
        UnsafePointer<UInt8>?,                                                 // build_manifest
        Int,                                                                   // build_manifest_len
        UnsafeRawPointer?,                                                     // info_plist
        UInt64                                                                 // unique_chip_id
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnCryptex1AssetsLoad = @convention(c) (
        UnsafePointer<CChar>,                                                  // restore_dir
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_handle
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnCryptex1AssetsFree = @convention(c) (
        OpaquePointer?                                                         // handle
    ) -> Void

    typealias FnCryptexdInstalledDdi = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_installed
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnCryptexdInstallDdi = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        OpaquePointer,                                                         // assets
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_installed
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnCryptexdFreeInstalledCryptex = @convention(c) (
        OpaquePointer?                                                         // installed
    ) -> Void

    // MARK: - debug_proxy 调试与 JIT 挂载符号
    typealias FnDebugProxyConnectRsd = @convention(c) (
        OpaquePointer,                                                         // adapter
        OpaquePointer,                                                         // handshake
        UnsafeMutablePointer<OpaquePointer?>?                                  // out_proxy
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    
    typealias FnDebugProxyFree = @convention(c) (OpaquePointer) -> Void
    
    typealias FnDebugserverCommandNew = @convention(c) (
        UnsafePointer<CChar>?,                                                 // command (e.g. "vAttach;%d")
        UnsafePointer<UnsafePointer<CChar>?>?,                                 // argv
        Int                                                                    // argc
    ) -> OpaquePointer?
    
    typealias FnDebugserverCommandFree = @convention(c) (OpaquePointer) -> Void
    
    typealias FnDebugProxySendCommand = @convention(c) (
        OpaquePointer,                                                         // proxy
        OpaquePointer,                                                         // command
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_response
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxyReadResponse = @convention(c) (
        OpaquePointer,                                                         // proxy
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_response
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxyRead = @convention(c) (
        OpaquePointer,                                                         // proxy
        UInt,                                                                  // len
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?                    // out_response
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxySendRaw = @convention(c) (
        OpaquePointer,                                                         // proxy
        UnsafePointer<UInt8>?,                                                 // data
        Int                                                                    // len
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxySendAck = @convention(c) (
        OpaquePointer                                                          // proxy
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnDebugProxySetAckMode = @convention(c) (
        OpaquePointer,                                                         // proxy
        Int32                                                                  // enabled
    ) -> Void

    // MARK: - 开发者镜像 (DDI) 挂载符号（iOS 17.4+ RSD / Cryptex）
    static let lockdowndConnectRsd: FnLockdowndConnectRsd? = loadOptionalFromIDevice("lockdownd_connect_rsd")
    static let lockdowndGetValue: FnLockdowndGetValue? = loadOptionalFromIDevice("lockdownd_get_value")
    static let lockdowndClientFree: FnLockdowndClientFree? = loadOptionalFromIDevice("lockdownd_client_free")
    static let plistGetStringPtr: FnPlistGetStringPtr? = loadOptionalFromIDevice("plist_get_string_ptr")
    static let plistGetUintVal: FnPlistGetUintVal? = loadOptionalFromIDevice("plist_get_uint_val")

    static let imageMounterConnectRsd: FnImageMounterConnectRsd? = loadOptionalFromIDevice("image_mounter_connect_rsd")
    static let imageMounterFree: FnImageMounterFree? = loadOptionalFromIDevice("image_mounter_free")
    static let imageMounterCopyDevices: FnImageMounterCopyDevices? = loadOptionalFromIDevice("image_mounter_copy_devices")
    static let imageMounterMountPersonalizedRsd: FnImageMounterMountPersonalizedRsd? = loadOptionalFromIDevice("image_mounter_mount_personalized_rsd")

    static let cryptex1AssetsLoad: FnCryptex1AssetsLoad? = loadOptionalFromIDevice("cryptex1_assets_load")
    static let cryptex1AssetsFree: FnCryptex1AssetsFree? = loadOptionalFromIDevice("cryptex1_assets_free")
    static let cryptexdInstalledDdi: FnCryptexdInstalledDdi? = loadOptionalFromIDevice("cryptexd_installed_ddi")
    static let cryptexdInstallDdi: FnCryptexdInstallDdi? = loadOptionalFromIDevice("cryptexd_install_ddi")
    static let cryptexdFreeInstalledCryptex: FnCryptexdFreeInstalledCryptex? = loadOptionalFromIDevice("cryptexd_free_installed_cryptex")
    // MARK: - RemotePairing / RSD / Tunnel 动态加载符号 (彻底杜绝静态链接依赖)
    typealias FnRpPairingFileRead = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnTunnelCreateRppairing = @convention(c) (
        UnsafePointer<sockaddr>?,
        socklen_t,
        UnsafePointer<CChar>?,
        OpaquePointer?,
        (@convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?)?,
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<OpaquePointer?>?,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnTunnelCreateRppairingMultihost = @convention(c) (
        UnsafePointer<sockaddr>?,
        socklen_t,
        UnsafePointer<CChar>?,
        OpaquePointer?,
        (@convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?)?,
        UnsafeMutableRawPointer?,
        UnsafePointer<UnsafePointer<CChar>?>?,
        UInt,
        UnsafeMutablePointer<TunnelFailureKind>?,
        UnsafeMutablePointer<OpaquePointer?>?,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnTunnelCreateUsb = @convention(c) (
        OpaquePointer,
        UnsafeMutablePointer<OpaquePointer?>?,
        UnsafeMutablePointer<OpaquePointer?>?
    ) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnRsdHandshakeFree = @convention(c) (OpaquePointer) -> Void
    static let rpPairingFileRead: FnRpPairingFileRead = loadPreferIDevice("rp_pairing_file_read")
    // MARK: - Lockdown 配对与 Provider
    typealias FnIdevicePairingFileRead = @convention(c) (UnsafePointer<CChar>, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnIdevicePairingFileFree = @convention(c) (OpaquePointer) -> Void
    typealias FnIdeviceTcpProviderNew = @convention(c) (UnsafePointer<sockaddr>?, OpaquePointer?, UnsafePointer<CChar>?, UnsafeMutablePointer<OpaquePointer?>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnIdeviceProviderFree = @convention(c) (OpaquePointer) -> Void

    static let idevicePairingFileRead: FnIdevicePairingFileRead = loadPreferIDevice("idevice_pairing_file_read")
    static let idevicePairingFileFree: FnIdevicePairingFileFree = loadPreferIDevice("idevice_pairing_file_free")
    static let ideviceTcpProviderNew: FnIdeviceTcpProviderNew = loadPreferIDevice("idevice_tcp_provider_new")
    static let ideviceProviderFree: FnIdeviceProviderFree = loadPreferIDevice("idevice_provider_free")
    static let tunnelCreateRppairing: FnTunnelCreateRppairing? = loadIDevice("tunnel_create_rppairing")
    static let tunnelCreateRppairingMultihost: FnTunnelCreateRppairingMultihost? = loadIDevice("tunnel_create_rppairing_multihost")
    static let tunnelCreateUsb: FnTunnelCreateUsb = loadPreferIDevice("tunnel_create_usb")
    static let rsdHandshakeFree: FnRsdHandshakeFree = loadPreferIDevice("rsd_handshake_free")
    static let debugProxyConnectRsd: FnDebugProxyConnectRsd? = loadIDevice("debug_proxy_connect_rsd")
    static let debugProxyFree: FnDebugProxyFree? = loadIDevice("debug_proxy_free")
    static let debugserverCommandNew: FnDebugserverCommandNew? = loadIDevice("debugserver_command_new")
    static let debugserverCommandFree: FnDebugserverCommandFree? = loadIDevice("debugserver_command_free")
    static let debugProxySendCommand: FnDebugProxySendCommand? = loadIDevice("debug_proxy_send_command")
    static let debugProxyReadResponse: FnDebugProxyReadResponse? = loadIDevice("debug_proxy_read_response")
    static let debugProxyRead: FnDebugProxyRead? = loadIDevice("debug_proxy_read")
    static let debugProxySendRaw: FnDebugProxySendRaw? = loadIDevice("debug_proxy_send_raw")
    static let debugProxySendAck: FnDebugProxySendAck? = loadIDevice("debug_proxy_send_ack")
    static let debugProxySetAckMode: FnDebugProxySetAckMode? = loadIDevice("debug_proxy_set_ack_mode")
    // MARK: - 开源 IDevice.framework 端内 RemotePairing Host 符号（纯 MIT 开源，全 iOS 16~27 可用）
    typealias FnPairableHostPrepare = @convention(c) (
        UnsafePointer<CChar>,                                                  // name
        UnsafePointer<CChar>?,                                                 // model
        Bool,                                                                  // allows_pinless_pairing
        UnsafeMutablePointer<OpaquePointer?>,                                  // out_handle
        UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,                    // out_service_id
        UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>,                    // out_txt_data
        UnsafeMutablePointer<UInt>,                                            // out_txt_len
        UnsafeMutablePointer<UInt8>?                                           // out_host_alt_irk (16 bytes, optional)
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnPairableHostAcceptFd = @convention(c) (
        OpaquePointer,                                                         // handle
        Int32,                                                                 // fd
        IDevicePairableHostPinCb?,                                             // pin_cb
        UnsafeMutableRawPointer?,                                              // ctx
        UnsafeMutablePointer<UnsafeMutablePointer<RpPairingPeerDeviceC>?>?,    // out_peer_device
        UnsafeMutablePointer<OpaquePointer?>                                   // out_pairing_file
    ) -> UnsafeMutablePointer<IdeviceFfiError>?

    typealias FnPairableHostFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnRpPairingFileWrite = @convention(c) (OpaquePointer, UnsafePointer<CChar>) -> UnsafeMutablePointer<IdeviceFfiError>?
    typealias FnRpPairingFileFree = @convention(c) (OpaquePointer?) -> Void
    typealias FnRpPairingPeerDeviceFree = @convention(c) (UnsafeMutablePointer<RpPairingPeerDeviceC>?) -> Void
    typealias FnIDeviceStringFree = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    typealias FnIDeviceDataFree = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt) -> Void
    typealias FnIDeviceErrorFree = @convention(c) (UnsafeMutablePointer<IdeviceFfiError>?) -> Void

    static let pairableHostPrepare: FnPairableHostPrepare? = loadOptionalFromIDevice("pairable_host_prepare")
    static let pairableHostAcceptFd: FnPairableHostAcceptFd? = loadOptionalFromIDevice("pairable_host_accept_fd")
    static let pairableHostFree: FnPairableHostFree? = loadOptionalFromIDevice("pairable_host_free")
    static let rpPairingFileWrite: FnRpPairingFileWrite? = loadOptionalFromIDevice("rp_pairing_file_write")
    static let rpPairingFileFree: FnRpPairingFileFree? = loadOptionalFromIDevice("rp_pairing_file_free")
    static let rpPairingPeerDeviceFree: FnRpPairingPeerDeviceFree? = loadOptionalFromIDevice("rppairing_peer_device_free")
    static let ideviceStringFree: FnIDeviceStringFree? = loadOptionalFromIDevice("idevice_string_free")
    static let ideviceDataFree: FnIDeviceDataFree? = loadOptionalFromIDevice("idevice_data_free")
    static let ideviceErrorFree: FnIDeviceErrorFree? = loadOptionalFromIDevice("idevice_error_free")

    static var isIDevicePairingAvailable: Bool {
        pairableHostPrepare != nil && pairableHostAcceptFd != nil && rpPairingFileWrite != nil
    }

    // 缝合怪 V30 修改：删闭源 SideInstallerFFI 双库逻辑，只 dlopen IDevice.framework。
    // 非可选符号在 framework 缺失时会落到 dummy 指针——桥接层必须先验 isIDeviceLoaded 再碰任何符号。
    static var isIDeviceLoaded: Bool { ideviceDylibHandle != nil }

    private static let ideviceDylibHandle: UnsafeMutableRawPointer? = {
        let bundlePath = Bundle.main.bundleURL.appendingPathComponent("Frameworks/IDevice.framework/IDevice").path
        if let h = dlopen(bundlePath, RTLD_LAZY | RTLD_LOCAL) {
            NSLog("[SideFFI] ✅ 成功从 App Bundle 加载 IDevice: %@", bundlePath)
            return h
        }
        if let h = dlopen("@rpath/IDevice.framework/IDevice", RTLD_LAZY | RTLD_LOCAL) {
            NSLog("[SideFFI] ✅ 成功从 @rpath 加载 IDevice")
            return h
        }
        let errStr = dlerror().flatMap { String(cString: $0) } ?? "未知错误"
        NSLog("[SideFFI] ⚠️ IDevice.framework dlopen 未命中: %@", errStr)
        return nil
    }()

    static func loadOptional<T>(_ symbol: String) -> T? {
        if let handle = ideviceDylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        return nil
    }

    static func loadOptionalFromIDevice<T>(_ symbol: String) -> T? {
        loadOptional(symbol)
    }

    private static func loadPreferIDevice<T>(_ symbol: String) -> T {
        if let handle = ideviceDylibHandle, let sym = dlsym(handle, symbol) {
            return unsafeBitCast(sym, to: T.self)
        }
        NSLog("[SideFFI] ⚠️ 符号加载失败: IDevice 中找不到符号 %@", symbol)
        let dummyPtr = UnsafeMutableRawPointer(bitPattern: 0x1)!
        return unsafeBitCast(dummyPtr, to: T.self)
    }

    private static func loadIDevice<T>(_ symbol: String) -> T? {
        loadOptional(symbol)
    }
}
