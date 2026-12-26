// Forked from idevice's `ffi/src/pairable_host.rs` (jkcoxson/idevice @ 7bd551c),
// but with the mDNS advertising removed: upstream advertises with `mdns-sd` (raw
// multicast, which needs the iOS multicast entitlement). Instead we link the
// idevice *library* directly and, right before `accept()`, invoke a `ready`
// callback with the service identifier, port, and TXT records; the Swift side
// publishes them via `NetService` (mDNSResponder), needing only Local Network.

use std::ffi::{c_char, c_void, CStr, CString};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::ptr;
use std::sync::{mpsc, Arc, Mutex, OnceLock};

use idevice::remote_pairing::{
    PairableHost, PairableHostInfo, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::oneshot;

static HOST_CANCEL_TX: OnceLock<Mutex<Option<oneshot::Sender<()>>>> = OnceLock::new();

fn host_cancel_slot() -> &'static Mutex<Option<oneshot::Sender<()>>> {
    HOST_CANCEL_TX.get_or_init(|| Mutex::new(None))
}

#[no_mangle]
pub extern "C" fn stikpair_cancel_host() {
    if let Ok(mut guard) = host_cancel_slot().lock() {
        if let Some(tx) = guard.take() {
            let _ = tx.send(());
        }
    }
}

pub type StikPairReadyCb = Option<
    extern "C" fn(
        ctx: *mut c_void,
        service_id: *const c_char,
        port: u16,
        txt_keys: *const *const c_char,
        txt_vals: *const *const c_char,
        txt_count: usize,
    ),
>;

pub type StikPairPinCb = Option<extern "C" fn(pin: *const c_char, ctx: *mut c_void)>;
pub type StikPairAppleTvPinCb = Option<extern "C" fn(ctx: *mut c_void)>;

#[repr(C)]
pub struct StikPairAppleTvSession {
    pin_sender: Mutex<Option<mpsc::Sender<String>>>,
}

#[repr(C)]
pub struct StikPairResult {
    pub error: *mut c_char,
    pub device_name: *mut c_char,
    pub device_model: *mut c_char,
    pub device_udid: *mut c_char,
    pub pairing_file_path: *mut c_char,
    pub host_alt_irk_hex: *mut c_char,
}

impl StikPairResult {
    fn empty() -> Self {
        Self {
            error: ptr::null_mut(),
            device_name: ptr::null_mut(),
            device_model: ptr::null_mut(),
            device_udid: ptr::null_mut(),
            pairing_file_path: ptr::null_mut(),
            host_alt_irk_hex: ptr::null_mut(),
        }
    }
}

fn cstr(s: impl Into<Vec<u8>>) -> *mut c_char {
    CString::new(s).unwrap_or_default().into_raw()
}

struct Callbacks {
    ready: StikPairReadyCb,
    pin: StikPairPinCb,
    ctx: *mut c_void,
}
unsafe impl Send for Callbacks {}

unsafe fn opt_str(p: *const c_char, default: &str) -> String {
    if p.is_null() {
        return default.to_string();
    }
    match CStr::from_ptr(p).to_str() {
        Ok(s) if !s.is_empty() => s.to_string(),
        _ => default.to_string(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikpair_run_host(
    bind_addr: *const c_char,
    port: u16,
    name: *const c_char,
    model: *const c_char,
    out_path: *const c_char,
    ready_cb: StikPairReadyCb,
    pin_cb: StikPairPinCb,
    ctx: *mut c_void,
    out: *mut StikPairResult,
) -> i32 {
    if out.is_null() {
        return 2;
    }
    *out = StikPairResult::empty();

    let bind_addr = opt_str(bind_addr, "0.0.0.0");
    let name = opt_str(name, "StikPair");
    let model = opt_str(model, "Mac17,7");
    let out_path = opt_str(out_path, "rp_pairing_file.plist");
    let cbs = Callbacks {
        ready: ready_cb,
        pin: pin_cb,
        ctx,
    };

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            (*out).error = cstr(format!("failed to start runtime: {e}"));
            return 1;
        }
    };

    match rt.block_on(run(bind_addr, port, name, model, out_path, cbs)) {
        Ok(res) => {
            (*out).device_name = cstr(res.name);
            (*out).device_model = cstr(res.model);
            (*out).device_udid = cstr(res.udid);
            (*out).pairing_file_path = cstr(res.path);
            (*out).host_alt_irk_hex = cstr(res.host_alt_irk_hex);
            0
        }
        Err(e) => {
            (*out).error = cstr(e);
            1
        }
    }
}

#[no_mangle]
pub extern "C" fn stikpair_apple_tv_session_new() -> *mut StikPairAppleTvSession {
    Box::into_raw(Box::new(StikPairAppleTvSession {
        pin_sender: Mutex::new(None),
    }))
}

#[no_mangle]
pub unsafe extern "C" fn stikpair_apple_tv_session_run(
    session: *mut StikPairAppleTvSession,
    host: *const c_char,
    port: u16,
    name: *const c_char,
    out_path: *const c_char,
    pin_cb: StikPairAppleTvPinCb,
    ctx: *mut c_void,
    out: *mut StikPairResult,
) -> i32 {
    if session.is_null() || out.is_null() {
        return 2;
    }
    *out = StikPairResult::empty();

    let host = opt_str(host, "");
    let name = opt_str(name, "StikPair");
    let out_path = opt_str(out_path, "rp_pairing_file.plist");
    if host.is_empty() {
        (*out).error = cstr("invalid Apple TV address");
        return 1;
    }

    let (pin_sender, pin_receiver) = mpsc::channel();
    *(*session).pin_sender.lock().unwrap() = Some(pin_sender);
    let callbacks = AppleTvCallbacks { pin: pin_cb, ctx };

    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            (*out).error = cstr(format!("failed to start runtime: {e}"));
            return 1;
        }
    };

    let result = rt.block_on(pair_apple_tv(
        host,
        port,
        name,
        out_path,
        pin_receiver,
        callbacks,
    ));
    *(*session).pin_sender.lock().unwrap() = None;

    match result {
        Ok(res) => {
            (*out).device_name = cstr(res.name);
            (*out).device_model = cstr(res.model);
            (*out).device_udid = cstr(res.udid);
            (*out).pairing_file_path = cstr(res.path);
            (*out).host_alt_irk_hex = cstr(res.host_alt_irk_hex);
            0
        }
        Err(e) => {
            (*out).error = cstr(e);
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikpair_apple_tv_session_submit_pin(
    session: *mut StikPairAppleTvSession,
    pin: *const c_char,
) -> i32 {
    if session.is_null() {
        return 2;
    }
    let pin = opt_str(pin, "");
    if pin.len() != 6 || !pin.bytes().all(|byte| byte.is_ascii_digit()) {
        return 1;
    }
    let Some(sender) = (*session).pin_sender.lock().unwrap().take() else {
        return 2;
    };
    if sender.send(pin).is_ok() {
        0
    } else {
        2
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikpair_apple_tv_session_cancel(session: *mut StikPairAppleTvSession) {
    if !session.is_null() {
        (*session).pin_sender.lock().unwrap().take();
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikpair_apple_tv_session_free(session: *mut StikPairAppleTvSession) {
    if !session.is_null() {
        drop(Box::from_raw(session));
    }
}

struct Paired {
    name: String,
    model: String,
    udid: String,
    path: String,
    host_alt_irk_hex: String,
}

async fn run(
    bind_addr: String,
    port: u16,
    name: String,
    model: String,
    out_path: String,
    cbs: Callbacks,
) -> Result<Paired, String> {
    // Bind first so we can advertise the real port.
    let ip: IpAddr = bind_addr
        .parse()
        .unwrap_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED));
    let listener = TcpListener::bind(SocketAddr::new(ip, port))
        .await
        .map_err(|e| format!("failed to bind {bind_addr}:{port}: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("no local addr: {e}"))?
        .port();

    // Host identity. A production app should persist both the pairing file and
    // `host_info.alt_irk` so already-paired devices keep working.
    let mut pairing_file = RpPairingFile::generate(&name);
    let host_info = PairableHostInfo::generate(&name, &model);
    let host_alt_irk = host_info.alt_irk;
    let service_identifier = pairing_file.identifier.clone();

    // Hand advertising to Swift (NetService) — upstream did this with mdns-sd.
    emit_ready(&cbs, &service_identifier, port, &host_info);

    // Wait for a device to connect (or user cancellation via stikpair_cancel_host).
    let (cancel_tx, cancel_rx) = oneshot::channel::<()>();
    if let Ok(mut guard) = host_cancel_slot().lock() {
        *guard = Some(cancel_tx);
    }

    let (stream, _peer) = tokio::select! {
        res = listener.accept() => {
            if let Ok(mut guard) = host_cancel_slot().lock() {
                guard.take();
            }
            res.map_err(|e| format!("accept failed: {e}"))?
        }
        _ = cancel_rx => {
            return Err("Cancelled by user".to_string());
        }
    };

    let socket = RpPairingSocket::new_device(stream);
    let mut host = PairableHost::new(socket, host_info);

    let peer = host
        .accept(&mut pairing_file, move |pin| async move {
            if let Some(cb) = cbs.pin {
                if let Ok(c) = CString::new(pin) {
                    cb(c.as_ptr(), cbs.ctx);
                }
            }
        })
        .await
        .map_err(|e| format!("pairing failed: {e}"))?;

    pairing_file
        .write_to_file(&out_path)
        .await
        .map_err(|e| format!("failed to write pairing file: {e}"))?;

    Ok(Paired {
        name: peer.name,
        model: peer.model,
        udid: peer.remotepairing_udid,
        path: out_path,
        host_alt_irk_hex: hex(&host_alt_irk),
    })
}

async fn pair_apple_tv(
    host: String,
    port: u16,
    name: String,
    out_path: String,
    pin_receiver: mpsc::Receiver<String>,
    callbacks: AppleTvCallbacks,
) -> Result<Paired, String> {
    let mut pairing_file = RpPairingFile::generate(&name);
    let stream = TcpStream::connect((host.as_str(), port))
        .await
        .map_err(|e| format!("failed to connect to Apple TV: {e}"))?;
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), &name);
    let pin_receiver = Arc::new(Mutex::new(pin_receiver));
    client
        .connect(&mut pairing_file, || {
            let pin_receiver = pin_receiver.clone();
            async move {
                if let Some(callback) = callbacks.pin {
                    callback(callbacks.ctx);
                }
                pin_receiver
                    .lock()
                    .ok()
                    .and_then(|receiver| receiver.recv().ok())
                    .unwrap_or_default()
            }
        })
        .await
        .map_err(|e| format!("Apple TV pairing failed: {e}"))?;

    let peer = client
        .paired_peer_device()
        .map_err(|e| format!("failed to read Apple TV details: {e}"))?;
    let paired = Paired {
        name: peer.name.clone(),
        model: peer.model.clone(),
        udid: peer.remotepairing_udid.clone(),
        path: out_path.clone(),
        host_alt_irk_hex: String::new(),
    };
    pairing_file
        .write_to_file(&out_path)
        .await
        .map_err(|e| format!("failed to write pairing file: {e}"))?;
    Ok(paired)
}

#[derive(Clone, Copy)]
struct AppleTvCallbacks {
    pin: StikPairAppleTvPinCb,
    ctx: *mut c_void,
}

unsafe impl Send for AppleTvCallbacks {}

fn hex(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

fn emit_ready(cbs: &Callbacks, service_id: &str, port: u16, host_info: &PairableHostInfo) {
    let Some(cb) = cbs.ready else { return };

    let records = host_info.mdns_txt_records(service_id);
    let mut keys: Vec<CString> = Vec::with_capacity(records.len());
    let mut vals: Vec<CString> = Vec::with_capacity(records.len());
    for (k, v) in &records {
        keys.push(CString::new(k.as_str()).unwrap_or_default());
        vals.push(CString::new(v.as_str()).unwrap_or_default());
    }
    let key_ptrs: Vec<*const c_char> = keys.iter().map(|s| s.as_ptr()).collect();
    let val_ptrs: Vec<*const c_char> = vals.iter().map(|s| s.as_ptr()).collect();

    let Ok(id_c) = CString::new(service_id) else {
        return;
    };
    cb(
        cbs.ctx,
        id_c.as_ptr(),
        port,
        key_ptrs.as_ptr(),
        val_ptrs.as_ptr(),
        records.len(),
    );
}

#[no_mangle]
pub unsafe extern "C" fn stikpair_result_free(r: *mut StikPairResult) {
    if r.is_null() {
        return;
    }
    for p in [
        (*r).error,
        (*r).device_name,
        (*r).device_model,
        (*r).device_udid,
        (*r).pairing_file_path,
        (*r).host_alt_irk_hex,
    ] {
        if !p.is_null() {
            drop(CString::from_raw(p));
        }
    }
    *r = StikPairResult::empty();
}

// ---- Custom V18: classic-pairing direct lockdownd install ----
// Classic pairing file + TCP to ::ffff:<en0|bridge100 IPv4>:62078
// (IPv4-mapped IPv6 evades the sandbox localhost deny; same
// transport family as ldprobe / iPadn v2.5.6, GPL-2.0, credited
// in release notes; implementation here is ours on idevice).
// No loopback VPN needed on Wi-Fi, or on cellular with Personal
// Hotspot on (bridge100). Plain cellular without hotspot cannot
// reach lockdownd this way.

pub type StikPairProgressCb =
    Option<extern "C" fn(ctx: *mut c_void, percent: u64)>;

fn direct_provider(
    host_ipv4: &str,
    pairing_path: &str,
) -> Result<idevice::provider::TcpProvider, String> {
    let v4: Ipv4Addr = host_ipv4
        .parse()
        .map_err(|e| format!("bad host ipv4 {host_ipv4}: {e}"))?;
    let pairing = idevice::pairing_file::PairingFile::read_from_file(pairing_path)
        .map_err(|e| format!("classic pairing file unreadable: {e:?}"))?;
    Ok(idevice::provider::TcpProvider {
        addr: IpAddr::V6(v4.to_ipv6_mapped()),
        scope_id: None,
        pairing_file: pairing,
        label: "fengheguai-direct".to_string(),
    })
}

fn set_error(out_error: *mut *mut c_char, msg: String) {
    if !out_error.is_null() {
        unsafe { *out_error = cstr(msg) };
    }
}

/// Probe classic direct: lockdown QueryType + ProductVersion.
/// Returns 0 on success; out_error (free with stikpair_string_free)
/// and out_version filled when non-null.
#[no_mangle]
pub unsafe extern "C" fn stikpair_direct_check(
    host_ipv4: *const c_char,
    pairing_path: *const c_char,
    out_version: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    let host = opt_str(host_ipv4, "");
    let pairing = opt_str(pairing_path, "");
    let provider = match direct_provider(&host, &pairing) {
        Ok(p) => p,
        Err(e) => {
            set_error(out_error, e);
            return 1;
        }
    };
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            set_error(out_error, format!("runtime: {e}"));
            return 1;
        }
    };
    let result = rt.block_on(async {
        use idevice::IdeviceService;
        let mut lockdown = idevice::lockdown::LockdownClient::connect(&provider)
            .await
            .map_err(|e| format!("lockdown connect ::ffff:{host}:62078 failed: {e:?}"))?;
        let version = lockdown
            .get_value(Some("ProductVersion"), None)
            .await
            .map_err(|e| format!("lockdown get_value failed: {e:?}"))?;
        Ok::<String, String>(format!("{version:?}"))
    });
    match result {
        Ok(v) => {
            if !out_version.is_null() {
                *out_version = cstr(v);
            }
            0
        }
        Err(e) => {
            set_error(out_error, e);
            1
        }
    }
}

/// Install an IPA to the home screen over classic direct
/// (AFC PublicStaging upload + installation_proxy, via idevice
/// utils::installation). Blocking; call off the main thread.
/// Heartbeat Marco/Polo runs alongside so lockdownd does not
/// drop the session mid-install.
#[no_mangle]
pub unsafe extern "C" fn stikpair_direct_install(
    host_ipv4: *const c_char,
    pairing_path: *const c_char,
    ipa_path: *const c_char,
    progress_cb: StikPairProgressCb,
    ctx: *mut c_void,
    out_error: *mut *mut c_char,
) -> i32 {
    let host = opt_str(host_ipv4, "");
    let pairing = opt_str(pairing_path, "");
    let ipa = opt_str(ipa_path, "");
    let provider = match direct_provider(&host, &pairing) {
        Ok(p) => p,
        Err(e) => {
            set_error(out_error, e);
            return 1;
        }
    };
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            set_error(out_error, format!("runtime: {e}"));
            return 1;
        }
    };
    struct Progress {
        cb: StikPairProgressCb,
        ctx: *mut c_void,
    }
    unsafe impl Send for Progress {}
    unsafe impl Sync for Progress {}
    impl Clone for Progress {
        fn clone(&self) -> Self {
            Self { cb: self.cb, ctx: self.ctx }
        }
    }
    let progress = Progress { cb: progress_cb, ctx };
    let result = rt.block_on(async move {
        use idevice::IdeviceService;
        // Heartbeat alongside; failure to start is not fatal.
        let heartbeat_provider = direct_provider(&host, &pairing).ok();
        let heartbeat = tokio::spawn(async move {
            if let Some(p) = heartbeat_provider {
                if let Ok(mut hb) =
                    idevice::heartbeat::HeartbeatClient::connect(&p).await
                {
                    loop {
                        match hb.get_marco(15).await {
                            Ok(_) => {
                                if hb.send_polo().await.is_err() {
                                    break;
                                }
                            }
                            Err(_) => break,
                        }
                    }
                }
            }
        });
        let install = idevice::utils::installation::install_package_with_callback(
            &provider,
            &ipa,
            None,
            |(percent, state): (u64, Progress)| async move {
                if let Some(cb) = state.cb {
                    cb(state.ctx, percent);
                }
            },
            progress,
        )
        .await
        .map_err(|e| format!("direct install failed: {e:?}"));
        heartbeat.abort();
        install
    });
    match result {
        Ok(()) => 0,
        Err(e) => {
            set_error(out_error, e);
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikpair_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}

// ---------------------------------------------------------------------------
// V28: persistent RSD tunnel session over RemotePairing (10.7.0.1:49152).
// Flow copied from upstream idevice ffi/src/tunnel_provider.rs
// (tunnel_create_rppairing / finish_tunnel), except pairing uses
// attempt_pair_verify + validate_pairing only — never connect(), so an
// already-paired credential is verified, never re-paired with a PIN.
// The session owns the tokio runtime + adapter + handshake + optional
// debugproxy client; every call is serialized through a Mutex and
// block_on, so the tunnel (and the debugserver attach state) persists
// across FFI calls. All functions block: call off the main thread.
// ---------------------------------------------------------------------------

use idevice::debug_proxy::{DebugProxyClient, DebugserverCommand};
use idevice::mobile_image_mounter::ImageMounter;
use idevice::remote_pairing::connect_tls_psk_tunnel_native;
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use idevice::{IdeviceError, ReadWrite, RsdService};

pub struct StikRsdSession {
    rt: tokio::runtime::Runtime,
    inner: Mutex<StikRsdInner>,
}

struct StikRsdInner {
    adapter: AdapterHandle,
    handshake: RsdHandshake,
    rsd_port: u16,
    debug: Option<DebugProxyClient<Box<dyn ReadWrite>>>,
}


// V29: every RSD FFI entry point is panic-guarded. V28 let any panic
// inside idevice/tokio unwind across the C boundary and abort the
// host when the ⚡️ page auto-connected. Gnoix's IDevice FFI returns
// error structs instead; here a caught panic becomes an error string
// the Swift side shows, never a crash.
fn panic_message(payload: &(dyn std::any::Any + Send)) -> String {
    if let Some(msg) = payload.downcast_ref::<&str>() {
        format!("internal panic caught: {msg}")
    } else if let Some(msg) = payload.downcast_ref::<String>() {
        format!("internal panic caught: {msg}")
    } else {
        "internal panic caught (unknown payload)".to_string()
    }
}

fn rsd_services_string(handshake: &RsdHandshake) -> String {
    let mut names: Vec<&str> = handshake.services.keys().map(|s| s.as_str()).collect();
    names.sort_unstable();
    names.join("\n")
}

async fn rsd_connect_inner(
    host: &str,
    port: u16,
    pairing_bytes: &[u8],
    hostname: &str,
) -> Result<StikRsdInner, String> {
    let ip: IpAddr = host
        .parse()
        .map_err(|e| format!("bad host {host}: {e}"))?;
    let addr = SocketAddr::new(ip, port);
    let mut rpf = RpPairingFile::from_bytes(pairing_bytes)
        .map_err(|e| format!("remote pairing file parse failed: {e:?}"))?;

    let stream = TcpStream::connect(addr)
        .await
        .map_err(|e| format!("connect {addr} failed: {e}"))?;
    let conn = RpPairingSocket::new(stream);
    let mut rpc = RemotePairingClient::new(conn, hostname);
    rpc.attempt_pair_verify()
        .await
        .map_err(|e| format!("attemptPairVerify failed: {e:?}"))?;
    rpc.validate_pairing(&mut rpf)
        .await
        .map_err(|e| format!("pair-verify failed (credential not accepted): {e:?}"))?;

    // finish_tunnel (upstream): listener -> TLS-PSK -> adapter -> RSD.
    let tunnel_port = rpc
        .create_tcp_listener()
        .await
        .map_err(|e| format!("createListener failed: {e:?}"))?;
    let tunnel_addr = SocketAddr::new(ip, tunnel_port);
    let tunnel_stream = TcpStream::connect(tunnel_addr)
        .await
        .map_err(|e| format!("connect tunnel {tunnel_addr} failed: {e}"))?;
    let tunnel = connect_tls_psk_tunnel_native(tunnel_stream, rpc.encryption_key())
        .await
        .map_err(|e| format!("TLS-PSK tunnel failed: {e:?}"))?;
    let client_ip: IpAddr = tunnel
        .info
        .client_address
        .parse()
        .map_err(|e| format!("tunnel client_address parse: {e}"))?;
    let server_ip: IpAddr = tunnel
        .info
        .server_address
        .parse()
        .map_err(|e| format!("tunnel server_address parse: {e}"))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;
    let raw = tunnel.into_inner();
    let mut adapter = idevice::tcp::adapter::Adapter::new(Box::new(raw), client_ip, server_ip);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut adapter = adapter.to_async_handle();
    let rsd_stream = adapter
        .connect(rsd_port)
        .await
        .map_err(|e| format!("RSD stream connect failed: {e}"))?;
    let handshake = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSD handshake failed: {e:?}"))?;
    Ok(StikRsdInner {
        adapter,
        handshake,
        rsd_port,
        debug: None,
    })
}

/// Connect the RSD tunnel. pairing_bytes must be a plist with
/// public_key/private_key (32-byte Data), identifier, optional alt_irk
/// (Swift normalizes camelCase files before calling). On success returns
/// the session and fills out_services (newline-joined RSD service names);
/// on failure returns NULL and fills out_error.
unsafe fn stikrsd_connect_impl(
    host: *const c_char,
    port: u16,
    pairing_bytes: *const u8,
    pairing_len: usize,
    hostname: *const c_char,
    out_services: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> *mut StikRsdSession {
    let host = opt_str(host, "10.7.0.1");
    let hostname = opt_str(hostname, "LiveContainer");
    if pairing_bytes.is_null() || pairing_len == 0 {
        set_error(out_error, "empty remote pairing data".to_string());
        return ptr::null_mut();
    }
    let bytes = std::slice::from_raw_parts(pairing_bytes, pairing_len).to_vec();
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            set_error(out_error, format!("runtime: {e}"));
            return ptr::null_mut();
        }
    };
    let result = rt.block_on(async {
        match tokio::time::timeout(
            std::time::Duration::from_secs(25),
            rsd_connect_inner(&host, port, &bytes, &hostname),
        )
        .await
        {
            Ok(r) => r,
            Err(_) => Err(format!(
                "RSD tunnel connect timed out (25s) at {host}:{port}"
            )),
        }
    });
    match result {
        Ok(inner) => {
            if !out_services.is_null() {
                *out_services = cstr(rsd_services_string(&inner.handshake));
            }
            Box::into_raw(Box::new(StikRsdSession {
                rt,
                inner: Mutex::new(inner),
            }))
        }
        Err(e) => {
            set_error(out_error, e);
            ptr::null_mut()
        }
    }
}

/// Liveness check: lockdown.remote.trusted GetValue ProductVersion over
/// the tunnel. 0 = tunnel truly up; fills out_services + out_version.
unsafe fn stikrsd_status_impl(
    session: *mut StikRsdSession,
    out_services: *mut *mut c_char,
    out_version: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        set_error(out_error, "no RSD session".to_string());
        return 1;
    }
    let session = &*session;
    let mut guard = match session.inner.lock() {
        Ok(g) => g,
        Err(_) => {
            set_error(out_error, "RSD session lock poisoned".to_string());
            return 1;
        }
    };
    let services = rsd_services_string(&guard.handshake);
    let inner = &mut *guard;
    let result = session.rt.block_on(async {
        let fut = async {
            let mut lockdown =
                idevice::lockdown::LockdownClient::connect_rsd(
                    &mut inner.adapter,
                    &mut inner.handshake,
                )
                .await
                .map_err(|e| format!("lockdown.remote.trusted connect failed: {e:?}"))?;
            let v = lockdown
                .get_value(Some("ProductVersion"), None)
                .await
                .map_err(|e| format!("lockdown GetValue failed: {e:?}"))?;
            Ok::<String, String>(
                v.as_string().map(|s| s.to_string()).unwrap_or_else(|| format!("{v:?}")),
            )
        };
        match tokio::time::timeout(std::time::Duration::from_secs(10), fut).await {
            Ok(r) => r,
            Err(_) => Err("RSD status timed out (10s)".to_string()),
        }
    });
    match result {
        Ok(version) => {
            if !out_services.is_null() {
                *out_services = cstr(services);
            }
            if !out_version.is_null() {
                *out_version = cstr(version);
            }
            0
        }
        Err(e) => {
            set_error(out_error, e);
            1
        }
    }
}

/// Mount Personalized DDI from local files over the tunnel.
/// Already-mounted (LookupImage hits) is success with out_info noting it.
/// After a fresh mount the RSD handshake is redone so newly appeared
/// services (debugproxy) show up. Returns 0 on mounted/already-mounted.
unsafe fn stikrsd_mount_ddi_impl(
    session: *mut StikRsdSession,
    image_path: *const c_char,
    trustcache_path: *const c_char,
    manifest_path: *const c_char,
    out_info: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        set_error(out_error, "no RSD session".to_string());
        return 1;
    }
    let image_path = opt_str(image_path, "");
    let trustcache_path = opt_str(trustcache_path, "");
    let manifest_path = opt_str(manifest_path, "");
    let session = &*session;
    let mut guard = match session.inner.lock() {
        Ok(g) => g,
        Err(_) => {
            set_error(out_error, "RSD session lock poisoned".to_string());
            return 1;
        }
    };
    let inner = &mut *guard;
    let result = session.rt.block_on(async {
        let fut = async {
            let mut mounter = ImageMounter::connect_rsd(
                &mut inner.adapter,
                &mut inner.handshake,
            )
            .await
            .map_err(|e| format!("mobile_image_mounter connect failed: {e:?}"))?;
            match mounter.lookup_image("Personalized").await {
                Ok(_) => return Ok::<String, String>("already mounted".to_string()),
                Err(IdeviceError::NotFound) => {}
                Err(e) => {
                    return Err(format!("LookupImage(Personalized) failed: {e:?}"));
                }
            }
            let image = tokio::fs::read(&image_path)
                .await
                .map_err(|e| format!("read Image.dmg failed: {e}"))?;
            let trust_cache = tokio::fs::read(&trustcache_path)
                .await
                .map_err(|e| format!("read trustcache failed: {e}"))?;
            let build_manifest = tokio::fs::read(&manifest_path)
                .await
                .map_err(|e| format!("read BuildManifest.plist failed: {e}"))?;
            let mut lockdown =
                idevice::lockdown::LockdownClient::connect_rsd(
                    &mut inner.adapter,
                    &mut inner.handshake,
                )
                .await
                .map_err(|e| format!("lockdown connect for UniqueChipID failed: {e:?}"))?;
            let chip = lockdown
                .get_value(Some("UniqueChipID"), None)
                .await
                .map_err(|e| format!("GetValue UniqueChipID failed: {e:?}"))?;
            let unique_chip_id = chip
                .as_unsigned_integer()
                .ok_or_else(|| format!("UniqueChipID not an unsigned integer: {chip:?}"))?;
            mounter
                .mount_personalized_rsd(
                    &mut inner.adapter,
                    &mut inner.handshake,
                    image,
                    trust_cache,
                    &build_manifest,
                    None,
                    unique_chip_id,
                )
                .await
                .map_err(|e| format!("mount_personalized_rsd failed: {e:?}"))?;
            // Refresh handshake so post-mount services appear.
            let rsd_stream = inner
                .adapter
                .connect(inner.rsd_port)
                .await
                .map_err(|e| format!("RSD re-handshake stream failed: {e}"))?;
            inner.handshake = RsdHandshake::new(rsd_stream)
                .await
                .map_err(|e| format!("RSD re-handshake failed: {e:?}"))?;
            inner.debug = None;
            Ok::<String, String>("mounted".to_string())
        };
        match tokio::time::timeout(std::time::Duration::from_secs(240), fut).await {
            Ok(r) => r,
            Err(_) => Err("DDI mount timed out (240s)".to_string()),
        }
    });
    match result {
        Ok(info) => {
            if !out_info.is_null() {
                *out_info = cstr(info);
            }
            0
        }
        Err(e) => {
            set_error(out_error, e);
            1
        }
    }
}

async fn rsd_debug_client(
    inner: &mut StikRsdInner,
) -> Result<&mut DebugProxyClient<Box<dyn ReadWrite>>, String> {
    if inner.debug.is_none() {
        let client = DebugProxyClient::connect_rsd(&mut inner.adapter, &mut inner.handshake)
            .await
            .map_err(|e| {
                format!(
                    "debugproxy connect failed (DDI mounted?): {e:?}"
                )
            })?;
        inner.debug = Some(client);
    }
    Ok(inner.debug.as_mut().unwrap())
}

/// Send one whole GDB-remote command (argv empty, packet built by
/// idevice). Response string (may be empty) in out_response.
unsafe fn stikrsd_debug_send_impl(
    session: *mut StikRsdSession,
    command: *const c_char,
    out_response: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        set_error(out_error, "no RSD session".to_string());
        return 1;
    }
    let command = opt_str(command, "");
    if command.is_empty() {
        set_error(out_error, "empty debug command".to_string());
        return 1;
    }
    let session = &*session;
    let mut guard = match session.inner.lock() {
        Ok(g) => g,
        Err(_) => {
            set_error(out_error, "RSD session lock poisoned".to_string());
            return 1;
        }
    };
    let inner = &mut *guard;
    let result = session.rt.block_on(async {
        let fut = async {
            let client = rsd_debug_client(inner).await?;
            let is_noack = command == "QStartNoAckMode";
            let resp = client
                .send_command(DebugserverCommand::new(command, vec![]))
                .await
                .map_err(|e| format!("debugproxy send_command failed: {e:?}"))?;
            // Gnoix parity: after QStartNoAckMode OK, tell the client
            // ack mode is off or the packet stream desyncs.
            if is_noack && resp.as_deref() == Some("OK") {
                client.set_ack_mode(false);
            }
            Ok::<String, String>(resp.unwrap_or_default())
        };
        match tokio::time::timeout(std::time::Duration::from_secs(30), fut).await {
            Ok(r) => r,
            Err(_) => Err("debugproxy command timed out (30s)".to_string()),
        }
    });
    match result {
        Ok(resp) => {
            if !out_response.is_null() {
                *out_response = cstr(resp);
            }
            0
        }
        Err(e) => {
            // A failed/timed-out command likely desyncs the packet
            // stream; drop the client so the next call reconnects.
            inner.debug = None;
            set_error(out_error, e);
            1
        }
    }
}

fn gdb_packet(payload: &str) -> Vec<u8> {
    let checksum = payload.bytes().fold(0u8, |acc, b| acc.wrapping_add(b));
    format!("${payload}#{checksum:02x}").into_bytes()
}

/// prepare_memory_region(addr, size): write 0x69 ('i') at the start of
/// every 16 KiB page in [addr, addr+size) via batched M packets, the
/// same trick StikDebug's JS host uses to fault JIT pages in.
/// Tries QStartNoAckMode first; falls back to ack mode per packet.
/// Returns the last packet response in out_response.
unsafe fn stikrsd_prepare_memory_impl(
    session: *mut StikRsdSession,
    addr: u64,
    size: u64,
    out_response: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    if session.is_null() {
        set_error(out_error, "no RSD session".to_string());
        return 1;
    }
    let session = &*session;
    let mut guard = match session.inner.lock() {
        Ok(g) => g,
        Err(_) => {
            set_error(out_error, "RSD session lock poisoned".to_string());
            return 1;
        }
    };
    let inner = &mut *guard;
    let result = session.rt.block_on(async {
        let fut = async {
            let client = rsd_debug_client(inner).await?;
            // Best-effort no-ack mode for the batch.
            if !client.noack_mode {
                if let Ok(Some(resp)) = client
                    .send_command(DebugserverCommand::new(
                        "QStartNoAckMode".to_string(),
                        vec![],
                    ))
                    .await
                {
                    if resp == "OK" {
                        client.set_ack_mode(false);
                    }
                }
            }
            let page: u64 = 0x4000;
            let start = addr & !(page - 1);
            let end = addr.saturating_add(size.max(1));
            let mut last = String::new();
            let mut p = start;
            while p < end {
                let payload = format!("M{p:x},1:69");
                client
                    .send_raw(&gdb_packet(&payload))
                    .await
                    .map_err(|e| format!("prepare_memory write {payload} failed: {e:?}"))?;
                let resp = client
                    .read_response()
                    .await
                    .map_err(|e| format!("prepare_memory read failed: {e:?}"))?;
                last = resp.unwrap_or_default();
                if last.starts_with('E') {
                    return Err(format!(
                        "prepare_memory {payload} rejected: {last}"
                    ));
                }
                p = p.saturating_add(page);
            }
            Ok::<String, String>(last)
        };
        match tokio::time::timeout(std::time::Duration::from_secs(60), fut).await {
            Ok(r) => r,
            Err(_) => Err("prepare_memory timed out (60s)".to_string()),
        }
    });
    match result {
        Ok(resp) => {
            if !out_response.is_null() {
                *out_response = cstr(resp);
            }
            0
        }
        Err(e) => {
            inner.debug = None;
            set_error(out_error, e);
            1
        }
    }
}

unsafe fn stikrsd_close_impl(session: *mut StikRsdSession) {
    if !session.is_null() {
        drop(Box::from_raw(session));
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikrsd_connect(
    host: *const c_char,
    port: u16,
    pairing_bytes: *const u8,
    pairing_len: usize,
    hostname: *const c_char,
    out_services: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> *mut StikRsdSession {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        stikrsd_connect_impl(host, port, pairing_bytes, pairing_len, hostname, out_services, out_error)
    })) {
        Ok(session) => session,
        Err(payload) => {
            set_error(out_error, panic_message(&*payload));
            ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikrsd_status(
    session: *mut StikRsdSession,
    out_services: *mut *mut c_char,
    out_version: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        stikrsd_status_impl(session, out_services, out_version, out_error)
    })) {
        Ok(rc) => rc,
        Err(payload) => {
            set_error(out_error, panic_message(&*payload));
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikrsd_mount_ddi(
    session: *mut StikRsdSession,
    image_path: *const c_char,
    trustcache_path: *const c_char,
    manifest_path: *const c_char,
    out_info: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        stikrsd_mount_ddi_impl(session, image_path, trustcache_path, manifest_path, out_info, out_error)
    })) {
        Ok(rc) => rc,
        Err(payload) => {
            set_error(out_error, panic_message(&*payload));
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikrsd_debug_send(
    session: *mut StikRsdSession,
    command: *const c_char,
    out_response: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        stikrsd_debug_send_impl(session, command, out_response, out_error)
    })) {
        Ok(rc) => rc,
        Err(payload) => {
            set_error(out_error, panic_message(&*payload));
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikrsd_prepare_memory(
    session: *mut StikRsdSession,
    addr: u64,
    size: u64,
    out_response: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> i32 {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        stikrsd_prepare_memory_impl(session, addr, size, out_response, out_error)
    })) {
        Ok(rc) => rc,
        Err(payload) => {
            set_error(out_error, panic_message(&*payload));
            1
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn stikrsd_close(session: *mut StikRsdSession) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        stikrsd_close_impl(session)
    }));
}
