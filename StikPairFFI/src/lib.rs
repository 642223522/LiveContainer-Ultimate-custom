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
