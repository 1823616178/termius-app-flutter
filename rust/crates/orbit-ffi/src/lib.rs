use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, CStr};
use std::panic::AssertUnwindSafe;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Result};
use futures_util::FutureExt;
use orbit_core::db::{default_legacy_electron_db_path, OrbitDb};
use orbit_core::diagnostics::DiagnosticLog;
use orbit_core::known_hosts::{
    default_openssh_known_hosts_path, list_openssh_known_hosts, remove_openssh_known_host,
};
use orbit_core::models::{
    AppPreferences, AuthKind, BootstrapSnapshot, CoreEvent, Host, HostGroupInput, HostInput,
    KnownHostEntry, LocalShellProfile, SftpConflictDecision, SnippetInput, SshKeyInput,
    TunnelRuleInput, TunnelRuntimeState, TunnelStatusEvent, TunnelType,
    MAX_INPUT_BYTES_PER_REQUEST,
};
use orbit_core::ssh_config::{
    default_openssh_config_path, load_openssh_config_file, SshConfigCandidate,
};
use orbit_core::validation::{
    clamp_keepalive_preferences, clamp_monitor_alert_preferences, normalize_ssh_host,
    validate_tunnel_input, MAX_KEEPALIVE_SECS,
};
#[cfg(not(windows))]
use orbit_core::vault::KeyedAesGcmVault;
use orbit_core::vault::{SecretVault, SystemVault};
use orbit_local::{
    detect_local_shells, detect_terminal_adapters, open_local_session, LiveLocalSession,
    LocalConnectParams,
};
use orbit_sftp::{AsyncRateLimiter, ConflictBroker, LiveSftpSession, TransferOptions};
use orbit_ssh::{
    connect_ssh_session, generate_ed25519_keypair, inspect_private_key_pem, is_ssh_agent_available,
    probe_ssh_node, ConnectParams, EventSink, LiveSshSession, ProbeSshParams, ProxyConfig,
    SshKeepalivePolicy, TrustBroker, TunnelManager, TunnelSpec,
};
use orbit_sync::{
    SyncChangePasswordInput, SyncChangeVaultPasswordInput, SyncConflictResolutionItem,
    SyncDeleteAccountInput, SyncDeleteVaultInput, SyncLoginInput, SyncLogoutInput,
    SyncPreferencesUpdate, SyncRegisterInput, SyncRenameDeviceInput, SyncRevisionsQuery,
    SyncRotateVaultInput, SyncService, SyncVaultCreateInput, SyncVaultRecoverInput,
    SyncVaultUnlockInput,
};
use orbit_vt::{
    parse_cast, themes::TerminalAppearance, CastRecording, HeadlessTerminal, RecordingFormat,
    SearchQuery, SnapshotEncodeResult,
};
use orbit_core::monitor::{
    build_docker_action_command, build_docker_logs_exec_command, build_docker_shell_exec_command,
    build_kill_process_command, build_monitor_probe_command, build_systemd_action_command,
    build_systemd_logs_exec_command, parse_monitor_output, MonitorDeltaState,
};
use orbit_core::terminal::{local_adapter_command, terminal_adapter};
use orbit_core::tmux::{
    build_attach_tmux_exec_command, build_create_tmux_command, build_detach_tmux_command,
    build_kill_tmux_command, build_list_tmux_command, build_rename_tmux_command,
    parse_tmux_list_output,
};
use orbit_ssh::ExecOutput;
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::runtime::Runtime;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

pub type EventCallback = extern "C" fn(ptr: *const u8, len: isize);
pub type ResponseCallback = extern "C" fn(req_id: u64, ok: i32, ptr: *const u8, len: isize);

enum SessionSlot<T> {
    Connecting {
        attempt_id: u64,
        token: CancellationToken,
    },
    Connected(T),
    ClosedTombstone(Instant),
}

struct SessionRegistry<T> {
    slots: Mutex<HashMap<String, SessionSlot<T>>>,
    next_attempt: AtomicU64,
}

impl<T: Clone> SessionRegistry<T> {
    fn new() -> Self {
        Self {
            slots: Mutex::new(HashMap::new()),
            next_attempt: AtomicU64::new(1),
        }
    }

    fn begin_connect(&self, session_id: &str) -> Option<(u64, CancellationToken)> {
        let mut slots = self.slots.lock();
        slots.retain(|_, slot| match slot {
            SessionSlot::ClosedTombstone(ts) => ts.elapsed() < Duration::from_secs(30),
            _ => true,
        });
        if matches!(slots.get(session_id), Some(SessionSlot::ClosedTombstone(_))) {
            slots.remove(session_id);
            return None;
        }
        if let Some(SessionSlot::Connecting { token, .. }) = slots.remove(session_id) {
            token.cancel();
        }
        let attempt_id = self.next_attempt.fetch_add(1, Ordering::Relaxed);
        let token = CancellationToken::new();
        slots.insert(
            session_id.to_string(),
            SessionSlot::Connecting {
                attempt_id,
                token: token.clone(),
            },
        );
        Some((attempt_id, token))
    }

    fn finish_connect(&self, session_id: &str, attempt_id: u64, session: T) -> bool {
        let mut slots = self.slots.lock();
        let can_commit = matches!(
            slots.get(session_id),
            Some(SessionSlot::Connecting {
                attempt_id: cur_id,
                token,
            }) if *cur_id == attempt_id && !token.is_cancelled()
        );
        if can_commit {
            slots.insert(session_id.to_string(), SessionSlot::Connected(session));
            true
        } else {
            false
        }
    }

    fn abort_connect(&self, session_id: &str, attempt_id: u64) {
        let mut slots = self.slots.lock();
        if matches!(
            slots.get(session_id),
            Some(SessionSlot::Connecting {
                attempt_id: cur_id,
                ..
            }) if *cur_id == attempt_id
        ) {
            slots.remove(session_id);
        }
    }

    fn close_session(&self, session_id: &str) -> Option<T> {
        let mut slots = self.slots.lock();
        match slots.remove(session_id) {
            Some(SessionSlot::Connected(sess)) => Some(sess),
            Some(SessionSlot::Connecting { token, .. }) => {
                token.cancel();
                None
            }
            Some(SessionSlot::ClosedTombstone(_)) | None => {
                slots.insert(
                    session_id.to_string(),
                    SessionSlot::ClosedTombstone(Instant::now()),
                );
                None
            }
        }
    }

    fn get_connected(&self, session_id: &str) -> Option<T> {
        match self.slots.lock().get(session_id) {
            Some(SessionSlot::Connected(sess)) => Some(sess.clone()),
            _ => None,
        }
    }

    fn connected_values(&self) -> Vec<T> {
        self.slots
            .lock()
            .values()
            .filter_map(|slot| match slot {
                SessionSlot::Connected(sess) => Some(sess.clone()),
                _ => None,
            })
            .collect()
    }

    fn drain_all(&self) -> Vec<T> {
        let mut out = Vec::new();
        for (_, slot) in self.slots.lock().drain() {
            match slot {
                SessionSlot::Connecting { token, .. } => token.cancel(),
                SessionSlot::Connected(sess) => out.push(sess),
                SessionSlot::ClosedTombstone(_) => {}
            }
        }
        out
    }
}

struct SftpLeaseState {
    by_ssh: HashMap<String, Arc<LiveSftpSession>>,
    leases: HashMap<String, Arc<LiveSftpSession>>,
    ssh_leases: HashMap<String, HashSet<String>>,
}

struct SftpLeaseRegistry {
    inner: Mutex<SftpLeaseState>,
}

impl SftpLeaseRegistry {
    fn new() -> Self {
        Self {
            inner: Mutex::new(SftpLeaseState {
                by_ssh: HashMap::new(),
                leases: HashMap::new(),
                ssh_leases: HashMap::new(),
            }),
        }
    }

    fn acquire_existing(&self, ssh_session_id: &str) -> Option<(String, Arc<LiveSftpSession>)> {
        let mut guard = self.inner.lock();
        let sftp = guard.by_ssh.get(ssh_session_id)?.clone();
        let lease_id = Uuid::new_v4().to_string();
        sftp.register_lease(&lease_id);
        guard.leases.insert(lease_id.clone(), Arc::clone(&sftp));
        guard
            .ssh_leases
            .entry(ssh_session_id.to_string())
            .or_default()
            .insert(lease_id.clone());
        Some((lease_id, sftp))
    }

    /// Commits a newly opened `LiveSftpSession` for `ssh_session_id`, or reuses a
    /// concurrent winner if another caller attached while `open_from_ssh` was in flight.
    /// Returns `(lease_id, active_session, redundant_session_to_close)`.
    fn register_or_reuse(
        &self,
        ssh_session_id: &str,
        fresh: Arc<LiveSftpSession>,
    ) -> (String, Arc<LiveSftpSession>, Option<Arc<LiveSftpSession>>) {
        let mut guard = self.inner.lock();
        let lease_id = Uuid::new_v4().to_string();
        if let Some(existing) = guard.by_ssh.get(ssh_session_id).cloned() {
            existing.register_lease(&lease_id);
            guard.leases.insert(lease_id.clone(), Arc::clone(&existing));
            guard
                .ssh_leases
                .entry(ssh_session_id.to_string())
                .or_default()
                .insert(lease_id.clone());
            (lease_id, existing, Some(fresh))
        } else {
            guard
                .by_ssh
                .insert(ssh_session_id.to_string(), Arc::clone(&fresh));
            fresh.register_lease(&lease_id);
            guard.leases.insert(lease_id.clone(), Arc::clone(&fresh));
            guard
                .ssh_leases
                .entry(ssh_session_id.to_string())
                .or_default()
                .insert(lease_id.clone());
            (lease_id, fresh, None)
        }
    }

    fn get(&self, lease_id: &str) -> Option<Arc<LiveSftpSession>> {
        let guard = self.inner.lock();
        guard
            .leases
            .get(lease_id)
            .cloned()
            .or_else(|| guard.by_ssh.values().find(|s| s.id == lease_id).cloned())
    }

    /// Cancels transfers scoped to `lease_id` and detaches the lease.
    /// Returns `Some(session)` only when the last lease on that SFTP session is released.
    fn release_lease(&self, lease_id: &str) -> Option<Arc<LiveSftpSession>> {
        let mut guard = self.inner.lock();
        let sftp = guard.leases.remove(lease_id)?;
        sftp.cancel_transfers_for_lease(lease_id);
        let ssh_id = sftp.ssh_session_id.clone();
        let mut should_close = true;
        if let Some(set) = guard.ssh_leases.get_mut(&ssh_id) {
            set.remove(lease_id);
            should_close = set.is_empty();
            if should_close {
                guard.ssh_leases.remove(&ssh_id);
            }
        }
        if should_close {
            guard.by_ssh.remove(&ssh_id);
            Some(sftp)
        } else {
            None
        }
    }

    fn detach_ssh_session(&self, ssh_session_id: &str) -> Option<Arc<LiveSftpSession>> {
        let mut guard = self.inner.lock();
        if let Some(lease_ids) = guard.ssh_leases.remove(ssh_session_id) {
            for lid in lease_ids {
                guard.leases.remove(&lid);
            }
        }
        guard.by_ssh.remove(ssh_session_id)
    }

    fn all_sessions(&self) -> Vec<Arc<LiveSftpSession>> {
        self.inner.lock().by_ssh.values().cloned().collect()
    }

    fn drain_all(&self) -> Vec<Arc<LiveSftpSession>> {
        let mut guard = self.inner.lock();
        guard.leases.clear();
        guard.ssh_leases.clear();
        guard.by_ssh.drain().map(|(_, s)| s).collect()
    }
}

#[derive(Clone)]
enum LiveTerminalSession {
    Ssh(Arc<LiveSshSession>),
    Local(Arc<LiveLocalSession>),
}

impl LiveTerminalSession {
    fn vt(&self) -> Option<&Arc<HeadlessTerminal>> {
        match self {
            Self::Ssh(s) => s.vt.as_ref(),
            Self::Local(l) => Some(&l.vt),
        }
    }

    fn session_id(&self) -> &str {
        match self {
            Self::Ssh(s) => &s.info.id,
            Self::Local(l) => &l.info.id,
        }
    }

    fn set_frame_rate(&self, fps: u16) {
        match self {
            Self::Ssh(s) => s.set_frame_rate(fps),
            Self::Local(l) => l.set_frame_rate(fps),
        }
    }

    async fn send_input(&self, data: Vec<u8>) -> Result<()> {
        match self {
            Self::Ssh(s) => s.send_input(data).await.map_err(Into::into),
            Self::Local(l) => l.send_input(data).await.map_err(Into::into),
        }
    }

    async fn resize(&self, cols: u16, rows: u16) -> Result<bool> {
        match self {
            Self::Ssh(s) => s.resize(cols, rows).await.map_err(Into::into),
            Self::Local(l) => l.resize(cols, rows).await.map_err(Into::into),
        }
    }

    async fn close(&self) {
        match self {
            Self::Ssh(s) => s.close().await,
            Self::Local(l) => l.close().await,
        }
    }

    fn as_ssh(&self) -> Option<&Arc<LiveSshSession>> {
        match self {
            Self::Ssh(s) => Some(s),
            Self::Local(_) => None,
        }
    }
}

struct CoreRuntime {
    rt: Runtime,
    state: Arc<CoreState>,
}

/// One open `.cast` recording replayed through a private headless terminal.
/// `applied` counts events already fed to the VT, so seeking backwards is the
/// only case that needs a full re-run from a blank terminal.
struct ReplaySession {
    vt: Arc<HeadlessTerminal>,
    recording: Arc<CastRecording>,
    appearance: TerminalAppearance,
    position: f64,
    applied: usize,
}

impl ReplaySession {
    fn blank_terminal(&self) -> Arc<HeadlessTerminal> {
        Arc::new(HeadlessTerminal::new(
            self.recording.cols,
            self.recording.rows,
            self.appearance,
            None,
        ))
    }
}

/// Bounds concurrent replays so an unattended UI cannot pin arbitrary memory.
const MAX_OPEN_REPLAYS: usize = 8;
/// Refuse absurdly large recordings instead of stalling the UI thread.
const MAX_CAST_FILE_BYTES: u64 = 64 * 1024 * 1024;

struct CoreState {
    db: Arc<OrbitDb>,
    diagnostics: Arc<DiagnosticLog>,
    trust_broker: Arc<TrustBroker>,
    conflict_broker: Arc<ConflictBroker>,
    sftp_limiter: Arc<AsyncRateLimiter>,
    sync: Arc<SyncService>,
    sessions: Arc<SessionRegistry<LiveTerminalSession>>,
    local_shells: Mutex<Option<Vec<LocalShellProfile>>>,
    probe_cancels: Mutex<HashMap<String, CancellationToken>>,
    monitor_deltas: Mutex<HashMap<String, MonitorDeltaState>>,
    replays: Mutex<HashMap<String, ReplaySession>>,
    preferences_lock: Mutex<()>,
    sftp_sessions: Arc<SftpLeaseRegistry>,
    tunnels: Arc<TunnelManager>,
    callbacks: Arc<Mutex<Option<CoreCallbacks>>>,
}

struct CoreCallbacks {
    event: EventCallback,
    response: ResponseCallback,
}

static CORE: OnceLock<Mutex<Option<CoreRuntime>>> = OnceLock::new();
static DEVICE_VAULT_KEY: OnceLock<Mutex<Option<(String, zeroize::Zeroizing<[u8; 32]>)>>> =
    OnceLock::new();

fn core_slot() -> &'static Mutex<Option<CoreRuntime>> {
    CORE.get_or_init(|| Mutex::new(None))
}

fn device_vault_key_slot() -> &'static Mutex<Option<(String, zeroize::Zeroizing<[u8; 32]>)>> {
    DEVICE_VAULT_KEY.get_or_init(|| Mutex::new(None))
}

/// Optional hook for platforms (e.g. Android Keystore) to inject an OS-protected
/// 32-byte device master key prior to `orbit_init`.
#[no_mangle]
pub unsafe extern "C" fn orbit_set_device_vault_key(
    backend: *const c_char,
    key_ptr: *const u8,
    key_len: isize,
) -> i32 {
    if key_ptr.is_null() || key_len != 32 {
        return -1;
    }
    let backend_name = if backend.is_null() {
        "device-keystore".to_string()
    } else {
        CStr::from_ptr(backend)
            .to_str()
            .ok()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("device-keystore")
            .to_string()
    };
    let slice = std::slice::from_raw_parts(key_ptr, 32);
    let mut key = zeroize::Zeroizing::new([0u8; 32]);
    key.copy_from_slice(slice);
    *device_vault_key_slot().lock() = Some((backend_name, key));
    0
}

fn send_owned_bytes(bytes: Vec<u8>) -> (*const u8, isize) {
    // A zero-length Box::into_raw pointer cannot be reclaimed through
    // `orbit_free_bytes` (which ignores len <= 0), so hand back a null pointer
    // instead of a leaked allocation.
    if bytes.is_empty() {
        return (std::ptr::null(), 0);
    }
    let boxed: Box<[u8]> = bytes.into_boxed_slice();
    let len = boxed.len() as isize;
    let ptr = Box::into_raw(boxed) as *const u8;
    (ptr, len)
}

/// Binary fast-path tag for `CoreEvent::FrameDirty` (`0x00` never starts valid UTF-8 JSON `{`).
/// Layout: `[0x00, generation: u64 LE (8B), session_id: UTF-8 bytes]`.
const FRAME_DIRTY_BINARY_TAG: u8 = 0x00;

fn emit_event(callbacks: &Mutex<Option<CoreCallbacks>>, event: CoreEvent) {
    let bytes = match event {
        CoreEvent::FrameDirty {
            session_id,
            generation,
        } => {
            let sid = session_id.as_bytes();
            let mut buf = Vec::with_capacity(1 + 8 + sid.len());
            buf.push(FRAME_DIRTY_BINARY_TAG);
            buf.extend_from_slice(&generation.to_le_bytes());
            buf.extend_from_slice(sid);
            buf
        }
        other => {
            let Ok(encoded) = serde_json::to_vec(&other) else {
                return;
            };
            encoded
        }
    };
    if let Some(callbacks) = callbacks.lock().as_ref() {
        let (ptr, len) = send_owned_bytes(bytes);
        (callbacks.event)(ptr, len);
    }
}

fn send_response(callbacks: &Mutex<Option<CoreCallbacks>>, req_id: u64, result: Result<Value>) {
    let (ok, bytes) = match result {
        Ok(value) => (1, serde_json::to_vec(&value).unwrap_or_default()),
        Err(error) => (0, error.to_string().into_bytes()),
    };
    if let Some(callbacks) = callbacks.lock().as_ref() {
        let (ptr, len) = send_owned_bytes(bytes);
        (callbacks.response)(req_id, ok, ptr, len);
    }
}

#[no_mangle]
pub unsafe extern "C" fn orbit_init(
    app_data_dir: *const c_char,
    event_cb: EventCallback,
    resp_cb: ResponseCallback,
) -> i32 {
    if app_data_dir.is_null() {
        return -1;
    }
    let Ok(dir_str) = CStr::from_ptr(app_data_dir).to_str() else {
        return -2;
    };
    let data_dir = PathBuf::from(dir_str);
    let diagnostics = Arc::new(DiagnosticLog::new(&data_dir));

    let diag_panic = Arc::clone(&diagnostics);
    std::panic::set_hook(Box::new(move |info| {
        diag_panic.write("panic", &format!("{info}"));
    }));

    let Ok(rt) = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .thread_name("orbit-rust")
        .build()
    else {
        return -3;
    };

    let vault: Arc<dyn SecretVault> = {
        #[cfg(windows)]
        {
            Arc::new(SystemVault::new())
        }
        #[cfg(not(windows))]
        {
            if let Some((backend, key)) = device_vault_key_slot().lock().as_ref() {
                Arc::new(KeyedAesGcmVault::new(backend.clone(), key.clone()))
            } else {
                Arc::new(SystemVault::new())
            }
        }
    };
    let Ok(db) = OrbitDb::open(&data_dir.join("orbit.sqlite"), vault) else {
        return -4;
    };
    let db = Arc::new(db);
    let callbacks = Arc::new(Mutex::new(Some(CoreCallbacks {
        event: event_cb,
        response: resp_cb,
    })));
    let sync_callbacks = Arc::clone(&callbacks);
    let tunnels = Arc::new(TunnelManager::new());
    let sync_tunnels = tunnels.clone();
    let sync_db = db.clone();
    let sync_diag = diagnostics.clone();
    let sync_runtime = rt.handle().clone();
    let sync_events: EventSink = Arc::new(move |ev| {
        if matches!(ev, CoreEvent::SyncDataChanged) {
            let (manager, db, log, callbacks) = (
                sync_tunnels.clone(), sync_db.clone(), sync_diag.clone(), sync_callbacks.clone(),
            );
            sync_runtime.spawn(async move {
                if let Err(err) = manager.reconcile(&db).await {
                    log.write("tunnel", &format!("sync reconciliation failed: {err}"));
                }
                emit_event(&callbacks, ev);
            });
        } else {
            emit_event(&sync_callbacks, ev);
        }
    });
    let sync = SyncService::new(Arc::clone(&db), sync_events, Arc::clone(&diagnostics));

    let initial_speed_limit = db
        .load_preferences()
        .map(|p| p.sftp_speed_limit_bps)
        .unwrap_or(0);

    let state = Arc::new(CoreState {
        db,
        diagnostics,
        trust_broker: Arc::new(TrustBroker::new()),
        conflict_broker: Arc::new(ConflictBroker::new()),
        sftp_limiter: Arc::new(AsyncRateLimiter::new(initial_speed_limit)),
        sync,
        sessions: Arc::new(SessionRegistry::new()),
        local_shells: Mutex::new(None),
        probe_cancels: Mutex::new(HashMap::new()),
        monitor_deltas: Mutex::new(HashMap::new()),
        replays: Mutex::new(HashMap::new()),
        preferences_lock: Mutex::new(()),
        sftp_sessions: Arc::new(SftpLeaseRegistry::new()),
        tunnels,
        callbacks,
    });

    let mut slot = core_slot().lock();
    if slot.is_some() {
        return -5;
    }
    *slot = Some(CoreRuntime { rt, state });
    0
}

#[no_mangle]
pub unsafe extern "C" fn orbit_call(
    req_id: u64,
    method: *const c_char,
    payload_ptr: *const u8,
    payload_len: isize,
) {
    let method_str = if method.is_null() {
        String::new()
    } else {
        CStr::from_ptr(method).to_string_lossy().into_owned()
    };
    let payload_bytes = if payload_ptr.is_null() || payload_len <= 0 {
        Vec::new()
    } else {
        std::slice::from_raw_parts(payload_ptr, payload_len as usize).to_vec()
    };

    let slot = core_slot().lock();
    let Some(core) = slot.as_ref() else {
        return;
    };
    let state = Arc::clone(&core.state);
    core.rt.spawn(async move {
        let payload: Value = if payload_bytes.is_empty() {
            json!({})
        } else {
            serde_json::from_slice(&payload_bytes).unwrap_or_else(|_| json!({}))
        };
        let result = AssertUnwindSafe(dispatch(&state, &method_str, payload))
            .catch_unwind()
            .await
            .unwrap_or_else(|_| Err(anyhow!("Rust core request failed: {method_str}")));
        send_response(&state.callbacks, req_id, result);
    });
}

/// Accept one binary input request. As with orbit_call, the completion callback
/// runs only after the transport has acknowledged the write.
///
/// # Safety
/// session_id must be a NUL-terminated UTF-8 string. data must be readable for
/// len bytes. Both buffers are borrowed only until this function returns.
#[no_mangle]
pub unsafe extern "C" fn orbit_send_terminal_input(
    req_id: u64,
    session_id: *const c_char,
    data: *const u8,
    len: usize,
    flags: u8,
) -> i32 {
    if session_id.is_null() || data.is_null() || len > MAX_INPUT_BYTES_PER_REQUEST {
        return -1;
    }
    let Ok(sid) = CStr::from_ptr(session_id).to_str() else { return -1 };
    let sid = sid.to_owned();
    let bytes = std::slice::from_raw_parts(data, len).to_vec();
    let slot = core_slot().lock();
    let Some(core) = slot.as_ref() else { return -2 };
    let state = Arc::clone(&core.state);
    core.rt.spawn(async move {
        let result = AssertUnwindSafe(send_terminal_input(
            &state, sid, bytes, flags & 1 != 0, flags & 2 != 0,
        ))
        .catch_unwind()
        .await
        .unwrap_or_else(|_| Err(anyhow!("Rust core request failed: sendTerminalInput")));
        send_response(&state.callbacks, req_id, result);
    });
    0
}

async fn send_terminal_input(
    core: &CoreState,
    sid: String,
    data: Vec<u8>,
    clear_selection: bool,
    scroll_to_bottom: bool,
) -> Result<Value> {
    let sess = get_session(core, &sid)?;
    if clear_selection || scroll_to_bottom {
        if let Some(vt) = sess.vt() {
            if let Some(generation) = vt
                .prepare_for_input(clear_selection, scroll_to_bottom)
                .filter(|_| vt.is_visible())
            {
                emit_event(&core.callbacks, CoreEvent::FrameDirty { session_id: sid, generation });
            }
        }
    }
    sess.send_input(data).await?;
    Ok(json!({ "ok": true }))
}

/// Synchronous zero-allocation hot-path FFI call for Flutter CustomPainter.
/// Return values:
/// - `> 0`: bytes written to `out_buf`
/// - `0`: generation unchanged since `last_generation`
/// - `-1`: session or VT not found
/// - `< -1`: `-needed_bytes` (caller should reallocate `out_buf` and retry)
#[no_mangle]
pub unsafe extern "C" fn orbit_get_viewport_snapshot(
    session_id: *const c_char,
    last_generation: u64,
    out_buf: *mut u8,
    out_cap: isize,
) -> i32 {
    viewport_snapshot(session_id, last_generation, out_buf, out_cap, false, None)
}

/// The nonblocking ABI also returns -2 for a busy core, registry, or terminal.
/// A valid snapshot always needs at least the header plus one cell.
#[no_mangle]
pub unsafe extern "C" fn orbit_try_get_viewport_snapshot(
    session_id: *const c_char,
    last_generation: u64,
    out_buf: *mut u8,
    out_cap: isize,
) -> i32 {
    viewport_snapshot(session_id, last_generation, out_buf, out_cap, true, None)
}

/// Incremental double-buffer ABI. The previous and output buffers must not overlap;
/// the previous length is exactly the positive result of the last successful call.
#[no_mangle]
pub unsafe extern "C" fn orbit_try_update_viewport(
    session_id: *const c_char, last_generation: u64,
    previous: *const u8, previous_len: usize, out_buf: *mut u8, out_cap: isize,
) -> i32 {
    let base = if previous.is_null() { &[] } else { std::slice::from_raw_parts(previous, previous_len) };
    viewport_snapshot(session_id, last_generation, out_buf, out_cap, true, Some(base))
}

unsafe fn viewport_snapshot(
    session_id: *const c_char,
    last_generation: u64,
    out_buf: *mut u8,
    out_cap: isize,
    nonblocking: bool,
    previous: Option<&[u8]>,
) -> i32 {
    if session_id.is_null() || out_buf.is_null() || out_cap <= 0 {
        return -1;
    }
    let core = {
        let slot = if nonblocking {
            let Some(guard) = core_slot().try_lock() else { return -2 };
            guard
        } else {
            core_slot().lock()
        };
        let Some(core) = slot.as_ref() else { return -1 };
        Arc::clone(&core.state)
    };
    let Ok(sid) = CStr::from_ptr(session_id).to_str() else { return -1 };
    let vt = {
        let slots = if nonblocking {
            let Some(guard) = core.sessions.slots.try_lock() else { return -2 };
            guard
        } else {
            core.sessions.slots.lock()
        };
        match slots.get(sid) {
            Some(SessionSlot::Connected(session)) => match session.vt().cloned() {
                Some(vt) => vt,
                None => return -1,
            },
            // Replays live outside the session registry but share this ABI, so the
            // Dart painter and its ping-pong buffers work unchanged for both.
            _ => {
                let replays = if nonblocking {
                    let Some(guard) = core.replays.try_lock() else { return -2 };
                    guard
                } else {
                    core.replays.lock()
                };
                match replay_vt(&replays, sid) {
                    Some(vt) => vt,
                    None => return -1,
                }
            }
        }
    };
    let out = std::slice::from_raw_parts_mut(out_buf, out_cap as usize);
    let encoded = if let Some(base) = previous {
        let Some(result) = vt.try_update_viewport(last_generation, base, out) else { return -2 };
        result
    } else if nonblocking {
        let Some(result) = vt.try_encode_viewport_snapshot_into(last_generation, out) else { return -2 };
        result
    } else {
        vt.encode_viewport_snapshot_into(last_generation, out)
    };
    match encoded {
        SnapshotEncodeResult::Unchanged => 0,
        SnapshotEncodeResult::Written(len) => len as i32,
        SnapshotEncodeResult::BufferTooSmall { needed } => -(needed as i32),
    }
}

#[no_mangle]
pub unsafe extern "C" fn orbit_free_bytes(ptr: *mut u8, len: isize) {
    if ptr.is_null() || len <= 0 {
        return;
    }
    let slice_ptr = std::ptr::slice_from_raw_parts_mut(ptr, len as usize);
    let _ = Box::from_raw(slice_ptr);
}

#[no_mangle]
pub extern "C" fn orbit_shutdown() {
    let core = core_slot().lock().take();
    let Some(CoreRuntime { rt, state }) = core else {
        return;
    };
    // Stop calling Dart before closing its NativeCallable handles. Tasks can
    // still finish after the runtime's shutdown deadline.
    state.callbacks.lock().take();
    let (finished, wait) = std::sync::mpsc::channel();
    rt.spawn(async move {
        state.sync.shutdown();
        for (_, token) in state.probe_cancels.lock().drain() {
            token.cancel();
        }
        state.replays.lock().clear();
        let sessions = state.sessions.drain_all();
        let sftps = state.sftp_sessions.drain_all();
        let tunnels = Arc::clone(&state.tunnels);
        let mut closing = tokio::task::JoinSet::new();
        closing.spawn(async move {
            let _ = tunnels.stop_all().await;
        });
        for sftp in sftps {
            closing.spawn(async move { sftp.close().await });
        }
        for session in sessions {
            closing.spawn(async move { session.close().await });
        }
        while closing.join_next().await.is_some() {}
        let _ = finished.send(());
    });
    let _ = wait.recv_timeout(Duration::from_secs(1));
    rt.shutdown_timeout(Duration::from_millis(250));
}

fn terminal_appearance(prefs: &AppPreferences) -> TerminalAppearance {
    let settings = &prefs.terminal_typography;
    let mut appearance = TerminalAppearance::from_theme(&prefs.terminal_theme);
    appearance.minimum_contrast = settings.minimum_contrast.clamp(1.0, 21.0);
    if settings.colors_enabled {
        let color = |key: &str| {
            settings.colors.get(key)
                .and_then(|hex| hex.strip_prefix('#'))
                .filter(|hex| hex.len() == 6 && hex.bytes().all(|byte| byte.is_ascii_hexdigit()))
                .and_then(|hex| u32::from_str_radix(hex, 16).ok())
                .map(|rgb| 0xFF00_0000 | rgb)
        };
        appearance.palette.fg = color("foreground").unwrap_or(appearance.palette.fg);
        appearance.palette.bg = color("background").unwrap_or(appearance.palette.bg);
        appearance.palette.cursor = color("cursor").unwrap_or(appearance.palette.cursor);
        if let Some(selection) = color("selection") {
            let blend = |shift: u32| -> u32 {
                let tint = (selection >> shift) & 0xFF;
                let bg = (appearance.palette.bg >> shift) & 0xFF;
                ((tint * 3 + bg * 7) / 10) << shift
            };
            appearance.palette.selection_bg = 0xFF00_0000 | blend(16) | blend(8) | blend(0);
        }
    }
    appearance
}

async fn dispatch(core: &CoreState, method: &str, payload: Value) -> Result<Value> {
    let callbacks = Arc::clone(&core.callbacks);
    let events: EventSink = Arc::new(move |ev| emit_event(&callbacks, ev));

    match method {
        "diagnosticsInfo" => {
            let path = core.diagnostics.path();
            let size = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
            Ok(json!({
                "path": path.to_string_lossy(),
                "sizeBytes": size,
            }))
        }
        "bootstrap" => {
            let hosts = core.db.list_hosts()?;
            let groups = core.db.list_groups()?;
            let known_hosts = collect_all_known_hosts(&core.db)?;
            let preferences = core.db.load_preferences()?;
            let encryption = core.db.vault().status();
            let legacy_db_detected = default_legacy_electron_db_path().is_some_and(|p| p.exists());
            let local_shells = tokio::task::spawn_blocking(detect_local_shells)
                .await
                .unwrap_or_default();
            *core.local_shells.lock() = Some(local_shells.clone());
            let terminal_adapters = tokio::task::spawn_blocking(detect_terminal_adapters)
                .await
                .unwrap_or_default();
            let tunnels = core.db.list_tunnels()?;
            let tunnel_statuses = core.tunnels.list_statuses();
            let ssh_keys = core.db.list_ssh_keys()?;
            let snippets = core.db.list_snippets()?;
            let sync_resume = Arc::clone(&core.sync);
            tokio::spawn(async move {
                sync_resume.resume_session().await;
            });
            let snap = BootstrapSnapshot {
                platform: std::env::consts::OS.to_string(),
                hosts,
                groups,
                known_hosts,
                preferences,
                encryption,
                agent_available: is_ssh_agent_available(),
                legacy_db_detected,
                local_shells,
                terminal_adapters,
                tunnels,
                tunnel_statuses,
                ssh_keys,
                snippets,
            };
            Ok(serde_json::to_value(snap)?)
        }
        "listLocalShells" => {
            let refresh = payload
                .get("refresh")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let cached = if refresh {
                None
            } else {
                core.local_shells.lock().clone()
            };
            let shells = if let Some(cached) = cached {
                cached
            } else {
                let detected = tokio::task::spawn_blocking(detect_local_shells)
                    .await
                    .unwrap_or_default();
                *core.local_shells.lock() = Some(detected.clone());
                detected
            };
            Ok(serde_json::to_value(shells)?)
        }
        "listTerminalAdapters" => {
            let adapters = tokio::task::spawn_blocking(detect_terminal_adapters)
                .await
                .unwrap_or_default();
            Ok(serde_json::to_value(adapters)?)
        }
        "listHosts" => Ok(serde_json::to_value(core.db.list_hosts()?)?),
        "getHostPassword" => {
            let id = req_str(&payload, "id")?;
            Ok(serde_json::to_value(core.db.get_host_password(&id)?)?)
        }
        "saveHost" => {
            let input: HostInput = serde_json::from_value(payload)?;
            let saved = core.db.save_host(&input)?;
            {
                let _guard = core.preferences_lock.lock();
                if let Ok(prefs) = core.db.load_preferences() {
                    for sess in core.sessions.connected_values() {
                        if let Some(ssh) = sess.as_ssh() {
                            if ssh.info.host_id.as_deref() == Some(saved.id.as_str()) {
                                ssh.update_host_keepalive(saved.keepalive, &prefs);
                            }
                        }
                    }
                }
            }
            core.sync.notify_local_mutation();
            core.tunnels.reconcile(&core.db).await?;
            Ok(serde_json::to_value(saved)?)
        }
        "deleteHost" => {
            let id = req_str(&payload, "id")?;
            let deleted = core.db.delete_host(&id)?;
            let _ = core.tunnels.stop_tunnels_for_host(&id).await;
            if deleted {
                core.sync.notify_local_mutation();
            }
            Ok(json!({ "deleted": deleted }))
        }
        "listTunnels" => Ok(serde_json::to_value(core.db.list_tunnels()?)?),
        "saveTunnel" => {
            let input: TunnelRuleInput = serde_json::from_value(payload)?;
            core.db.get_host(input.host_id.trim())?;
            let saved = core.db.save_tunnel(&input)?;
            core.sync.notify_local_mutation();
            core.tunnels.reconcile(&core.db).await?;
            Ok(serde_json::to_value(saved)?)
        }
        "deleteTunnel" => {
            let id = req_str(&payload, "id")?;
            let deleted = core.db.delete_tunnel(&id)?;
            core.tunnels.remove_tunnel(&id).await;
            if deleted {
                core.sync.notify_local_mutation();
            }
            Ok(json!({ "deleted": deleted }))
        }
        "listTunnelStatuses" => Ok(serde_json::to_value(core.tunnels.list_statuses())?),
        "startTunnel" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                tunnel_id: Option<String>,
                ssh_session_id: Option<String>,
                password: Option<String>,
                rule: Option<TunnelRuleInput>,
                #[serde(default)]
                share_connection: bool,
            }
            let req: Req = serde_json::from_value(payload)?;
            let ssh_sid = req
                .ssh_session_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);

            if let Some(inline_rule) = req.rule {
                validate_tunnel_input(&inline_rule, false)?;
                let sid = ssh_sid
                    .ok_or_else(|| anyhow!("临时隧道必须绑定到一个运行中的 SSH 会话"))?;
                let sess = get_session(core, &sid)?;
                let ssh = sess
                    .as_ssh()
                    .ok_or_else(|| anyhow!("本地终端会话不支持 SSH 隧道转发"))?;
                let requested_host = inline_rule.host_id.trim();
                if !requested_host.is_empty() && ssh.info.host_id.as_deref() != Some(requested_host) {
                    return Err(anyhow!("临时隧道与 SSH 会话的主机不一致"));
                }
                let listen_host_raw = inline_rule.listen_host.trim();
                let listen_host = if listen_host_raw.is_empty() {
                    "127.0.0.1".to_string()
                } else {
                    normalize_ssh_host(listen_host_raw)
                };
                let (dest_host, dest_port) = match inline_rule.tunnel_type {
                    TunnelType::Dynamic => (String::new(), 0),
                    TunnelType::Local | TunnelType::Remote => (
                        normalize_ssh_host(&inline_rule.dest_host),
                        inline_rule.dest_port,
                    ),
                };
                let spec = TunnelSpec {
                    id: format!("ephemeral-{}", Uuid::new_v4()),
                    name: inline_rule.name.trim().to_string(),
                    host_id: ssh.info.host_id.clone(),
                    tunnel_type: inline_rule.tunnel_type,
                    listen_host,
                    listen_port: inline_rule.listen_port,
                    dest_host,
                    dest_port,
                    auto_reconnect: false,
                    ephemeral: true,
                };
                let status = core
                    .tunnels
                    .start_multiplexed(
                        spec,
                        sid,
                        Arc::clone(ssh),
                        events,
                        Arc::clone(&core.diagnostics),
                    )
                    .await?;
                return Ok(serde_json::to_value(status)?);
            }

            let tunnel_id = req
                .tunnel_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("缺少必需参数: tunnelId"))?;
            let rule = core.db.get_tunnel(tunnel_id)?;
            let spec = TunnelSpec::from_rule(&rule);
            let host = core.db.get_host(&rule.host_id)?;

            if let Some(sid) = ssh_sid {
                let sess = get_session(core, &sid)?;
                let ssh = sess
                    .as_ssh()
                    .ok_or_else(|| anyhow!("本地终端会话不支持 SSH 隧道转发"))?;
                if ssh.info.host_id.as_deref() != Some(host.id.as_str())
                    || ssh.info.address != host.address || ssh.info.port != host.port
                    || ssh.info.username != host.username
                {
                    return Err(anyhow!("隧道主机与 SSH 会话不一致，请重新连接或独立启动"));
                }
                let status = core.tunnels.start_multiplexed(
                    spec, sid, Arc::clone(ssh), events, Arc::clone(&core.diagnostics),
                ).await?;
                return Ok(serde_json::to_value(status)?);
            }

            let status = core
                .tunnels
                .start_standalone(
                    spec,
                    host,
                    req.password.filter(|p| !p.is_empty()),
                    req.share_connection,
                    Arc::clone(&core.db),
                    Arc::clone(&core.trust_broker),
                    events,
                    Arc::clone(&core.diagnostics),
                )
                .await?;
            Ok(serde_json::to_value(status)?)
        }
        "stopTunnel" => {
            let tunnel_id = req_str(&payload, "tunnelId")?;
            if let Some(status) = core.tunnels.stop_tunnel(&tunnel_id).await {
                Ok(serde_json::to_value(status)?)
            } else {
                Ok(serde_json::to_value(TunnelStatusEvent {
                    run_id: 0,
                    revision: 0,
                    shared: false,
                    tunnel_id,
                    host_id: None,
                    ssh_session_id: None,
                    name: String::new(),
                    tunnel_type: TunnelType::Local,
                    listen_host: String::new(),
                    listen_port: 0,
                    bound_port: 0,
                    dest_host: String::new(),
                    dest_port: 0,
                    ephemeral: false,
                    state: TunnelRuntimeState::Stopped,
                    message: None,
                    reason: None,
                    active_connections: 0,
                    total_connections: 0,
                    bytes_up: 0,
                    bytes_down: 0,
                    started_at_ms: None,
                })?)
            }
        }
        "stopAllTunnels" => {
            let ssh_sid = payload
                .get("sshSessionId")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let stopped = if let Some(sid) = ssh_sid {
                core.tunnels.stop_tunnels_for_session(sid).await
            } else {
                core.tunnels.stop_all().await
            };
            Ok(json!({ "stopped": stopped }))
        }
        "listGroups" => Ok(serde_json::to_value(core.db.list_groups()?)?),
        "saveGroup" => {
            let input: HostGroupInput = serde_json::from_value(payload)?;
            let saved = core.db.save_group(&input)?;
            core.sync.notify_local_mutation();
            Ok(serde_json::to_value(saved)?)
        }
        "deleteGroup" => {
            let id = req_str(&payload, "id")?;
            let deleted = core.db.delete_group(&id)?;
            if deleted {
                core.sync.notify_local_mutation();
            }
            Ok(json!({ "deleted": deleted }))
        }
        "listKnownHosts" => Ok(serde_json::to_value(collect_all_known_hosts(&core.db)?)?),
        "removeKnownHost" => {
            let host_key = req_str(&payload, "hostKey")?;
            let mut removed = core.db.remove_db_known_host(&host_key)?;
            if let Some(kh_path) = default_openssh_known_hosts_path() {
                if remove_openssh_known_host(&kh_path, &host_key).unwrap_or(false) {
                    removed = true;
                }
            }
            Ok(json!({ "removed": removed }))
        }
        "savePreferences" => {
            let mut prefs: AppPreferences = serde_json::from_value(payload)?;
            clamp_keepalive_preferences(&mut prefs);
            clamp_monitor_alert_preferences(&mut prefs);
            let _guard = core.preferences_lock.lock();
            core.db.save_preferences(&prefs)?;
            core.tunnels.apply_keepalive_preferences(&prefs);
            core.sftp_limiter.set_limit_bps(prefs.sftp_speed_limit_bps);
            for sftp in core.sftp_sessions.all_sessions() {
                sftp.set_file_concurrency(prefs.sftp_concurrency.into());
            }
            let appearance = terminal_appearance(&prefs);
            for sess in core.sessions.connected_values() {
                sess.set_frame_rate(prefs.terminal_frame_rate);
                if let Some(ssh) = sess.as_ssh() {
                    ssh.apply_keepalive_preferences(&prefs);
                }
                if let Some(vt) = sess.vt() {
                    if let Some(gen) = vt.set_appearance(appearance).filter(|_| vt.is_visible()) {
                        events(CoreEvent::FrameDirty {
                            session_id: sess.session_id().to_string(),
                            generation: gen,
                        });
                    }
                }
            }
            Ok(serde_json::to_value(prefs)?)
        }
        "importLegacyDb" => {
            let path = payload
                .get("path")
                .and_then(Value::as_str)
                .map(PathBuf::from)
                .or_else(default_legacy_electron_db_path)
                .ok_or_else(|| anyhow!("未找到旧版 Electron 数据库路径"))?;
            let res = core.db.import_legacy_electron_db(&path)?;
            if res.imported_hosts > 0 || res.imported_groups > 0 {
                core.sync.notify_local_mutation();
            }
            Ok(serde_json::to_value(res)?)
        }
        "syncGetStatus" => Ok(serde_json::to_value(core.sync.get_status())?),
        "syncGetDefaults" => Ok(serde_json::to_value(core.sync.get_defaults())?),
        "syncGetServerMeta" => {
            let server_url = req_str(&payload, "serverUrl")?;
            let allow_insecure_http = payload
                .get("allowInsecureHttp")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            Ok(serde_json::to_value(
                core.sync
                    .fetch_server_meta(&server_url, allow_insecure_http)
                    .await?,
            )?)
        }
        "syncSetBackgrounded" => {
            let bg = payload
                .get("backgrounded")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            core.sync.set_ui_backgrounded(bg);
            Ok(json!({ "ok": true }))
        }
        "syncRegister" => {
            let input: SyncRegisterInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.sync.register(input).await?)?)
        }
        "syncLogin" => {
            let input: SyncLoginInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.sync.login(input).await?)?)
        }
        "syncLogout" => {
            let input: SyncLogoutInput = serde_json::from_value(payload).unwrap_or(SyncLogoutInput {
                revoke_device: true,
            });
            Ok(serde_json::to_value(core.sync.logout(input).await?)?)
        }
        "syncLogoutAll" => Ok(serde_json::to_value(core.sync.logout_all().await?)?),
        "syncChangePassword" => {
            let input: SyncChangePasswordInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(
                core.sync.change_password(input).await?,
            )?)
        }
        "syncDeleteAccount" => {
            let input: SyncDeleteAccountInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(
                core.sync.delete_account(input).await?,
            )?)
        }
        "syncCreateVault" => {
            let input: SyncVaultCreateInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.sync.create_vault(input).await?)?)
        }
        "syncUnlockVault" => {
            let input: SyncVaultUnlockInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.sync.unlock_vault(input).await?)?)
        }
        "syncRecoverVault" => {
            let input: SyncVaultRecoverInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.sync.recover_vault(input).await?)?)
        }
        "syncChangeVaultPassword" => {
            let input: SyncChangeVaultPasswordInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(
                core.sync.change_vault_master_password(input).await?,
            )?)
        }
        "syncRotateVault" => {
            let input: SyncRotateVaultInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.sync.rotate_vault(input).await?)?)
        }
        "syncDeleteVault" => {
            let input: SyncDeleteVaultInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.sync.delete_vault(input).await?)?)
        }
        "syncLockVault" => Ok(serde_json::to_value(core.sync.lock_vault().await?)?),
        "syncNow" => Ok(serde_json::to_value(core.sync.sync_now().await?)?),
        "syncResolveConflicts" => {
            let items: Vec<SyncConflictResolutionItem> = serde_json::from_value(
                payload
                    .get("resolutions")
                    .cloned()
                    .unwrap_or_else(|| json!([])),
            )?;
            Ok(serde_json::to_value(
                core.sync.resolve_conflicts(items).await?,
            )?)
        }
        "syncUpdatePreferences" => {
            let input: SyncPreferencesUpdate = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(
                core.sync.update_preferences(input).await?,
            )?)
        }
        "syncListDevices" => Ok(serde_json::to_value(core.sync.list_devices().await?)?),
        "syncRenameDevice" => {
            let input: SyncRenameDeviceInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.sync.rename_device(input).await?)?)
        }
        "syncRevokeDevice" => {
            let device_id = req_str(&payload, "deviceId")?;
            Ok(serde_json::to_value(
                core.sync.revoke_device(&device_id).await?,
            )?)
        }
        "syncListRevisions" => {
            let query: SyncRevisionsQuery = serde_json::from_value(payload).unwrap_or_default();
            Ok(serde_json::to_value(
                core.sync.list_revisions_page(query).await?,
            )?)
        }
        "syncClearRevisions" => Ok(serde_json::to_value(core.sync.clear_revisions().await?)?),
        "syncRestoreRevision" => {
            let revision = req_str(&payload, "revision")?;
            Ok(serde_json::to_value(
                core.sync.restore_revision(&revision).await?,
            )?)
        }
        "openSshSession" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                session_id: Option<String>,
                host_id: Option<String>,
                address: Option<String>,
                port: Option<u16>,
                username: Option<String>,
                password: Option<String>,
                mode: Option<String>,
                terminal_adapter: Option<String>,
                adapter_session: Option<String>,
                startup_command: Option<String>,
                cols: Option<u16>,
                rows: Option<u16>,
            }
            let req: Req = serde_json::from_value(payload)?;
            let prefs = core.db.load_preferences()?;
            let (host, resolved_password) = if let Some(host_id) = req.host_id.as_deref() {
                let h = core.db.get_host(host_id)?;
                let pwd = match req.password {
                    Some(p) if !p.is_empty() => Some(p),
                    _ => core.db.get_host_password(host_id)?,
                };
                (h, pwd)
            } else {
                let address = normalize_ssh_host(
                    &req.address
                        .filter(|s| !s.trim().is_empty())
                        .ok_or_else(|| anyhow!("缺少主机地址"))?,
                );
                let username = req
                    .username
                    .filter(|s| !s.trim().is_empty())
                    .ok_or_else(|| anyhow!("缺少用户名"))?;
                let port = req.port.unwrap_or(22);
                let h = Host {
                    id: String::new(),
                    name: format!("{username}@{address}"),
                    address,
                    port,
                    username,
                    auth: if req.password.as_deref().is_some_and(|p| !p.is_empty()) {
                        AuthKind::Password
                    } else if is_ssh_agent_available() {
                        AuthKind::Agent
                    } else {
                        AuthKind::Password
                    },
                    private_key_id: None,
                    jump_host_id: None,
                    proxy_type: "none".into(),
                    proxy_host: String::new(),
                    proxy_port: 0,
                    proxy_username: String::new(),
                    has_proxy_password: false,
                    keepalive: prefs.ssh_keepalive_interval.min(MAX_KEEPALIVE_SECS),
                    group_id: None,
                    group: String::new(),
                    notes: String::new(),
                    favorite: false,
                    has_password: false,
                    last_used_at: None,
                    updated_at: String::new(),
                };
                (h, req.password)
            };

            let session_id = req.session_id.unwrap_or_else(|| Uuid::new_v4().to_string());
            let Some((attempt_id, cancel_token)) = core.sessions.begin_connect(&session_id) else {
                return Err(anyhow!("SSH 连接已取消"));
            };

            let is_saved_host = !host.id.is_empty();
            let keepalive =
                SshKeepalivePolicy::from_preferences(host.keepalive, is_saved_host, &prefs);
            let connect_res = connect_ssh_session(
                ConnectParams {
                    session_id: Some(session_id.clone()),
                    host,
                    password: resolved_password,
                    mode: req.mode.unwrap_or_else(|| "shell".into()),
                    terminal_adapter: req.terminal_adapter,
                    terminal_session: req.adapter_session,
                    startup_command: req.startup_command,
                    cols: req.cols.unwrap_or(120),
                    rows: req.rows.unwrap_or(36),
                    appearance: terminal_appearance(&prefs),
                    frame_rate: prefs.terminal_frame_rate,
                    keepalive,
                    cancel: Some(cancel_token),
                },
                Arc::clone(&core.db),
                Arc::clone(&core.trust_broker),
                events,
                Arc::clone(&core.diagnostics),
            )
            .await;

            let session = match connect_res {
                Ok(sess) => sess,
                Err(err) => {
                    core.sessions.abort_connect(&session_id, attempt_id);
                    return Err(err.into());
                }
            };

            let info = session.info.clone();
            let connected = {
                let _guard = core.preferences_lock.lock();
                // Authentication may have taken longer than a preference edit.
                if let Ok(latest) = core.db.load_preferences() {
                    session.set_frame_rate(latest.terminal_frame_rate);
                    if let Some(host_id) = session.info.host_id.as_deref() {
                        if let Ok(latest_host) = core.db.get_host(host_id) {
                            session.update_host_keepalive(latest_host.keepalive, &latest);
                        } else {
                            session.apply_keepalive_preferences(&latest);
                        }
                    } else {
                        session.apply_keepalive_preferences(&latest);
                    }
                    if let Some(vt) = &session.vt {
                        vt.set_appearance(terminal_appearance(&latest));
                    }
                }
                core.sessions.finish_connect(
                    &session_id,
                    attempt_id,
                    LiveTerminalSession::Ssh(Arc::clone(&session)),
                )
            };
            if !connected {
                session.close().await;
                return Err(anyhow!("SSH 连接已取消"));
            }
            Ok(serde_json::to_value(info)?)
        }
        "openLocalSession" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                session_id: Option<String>,
                profile_id: Option<String>,
                executable: Option<String>,
                args: Option<Vec<String>>,
                env: Option<std::collections::BTreeMap<String, String>>,
                cwd: Option<String>,
                title: Option<String>,
                adapter_id: Option<String>,
                adapter_session: Option<String>,
                cols: Option<u16>,
                rows: Option<u16>,
            }
            let req: Req = serde_json::from_value(payload)?;
            let prefs = core.db.load_preferences()?;

            let cached_shells = {
                let existing = core.local_shells.lock().clone();
                if let Some(list) = existing {
                    list
                } else {
                    let detected = tokio::task::spawn_blocking(detect_local_shells)
                        .await
                        .unwrap_or_default();
                    *core.local_shells.lock() = Some(detected.clone());
                    detected
                }
            };

            let mut profile = if let Some(adapter_id) = req
                .adapter_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                let adapter = terminal_adapter(adapter_id)
                    .filter(|adapter| adapter.local)
                    .ok_or_else(|| anyhow!("未知或不支持本地启动的终端适配器: {adapter_id}"))?;
                let (executable, args) = local_adapter_command(
                    &adapter.id,
                    req.session_id.as_deref().unwrap_or("local"),
                    req.adapter_session.as_deref(),
                )
                .ok_or_else(|| anyhow!("无法构造终端适配器启动参数: {adapter_id}"))?;
                LocalShellProfile {
                    id: format!("adapter:{}", adapter.id),
                    name: req
                        .title
                        .clone()
                        .filter(|title| !title.trim().is_empty())
                        .unwrap_or(adapter.name),
                    kind: adapter.kind,
                    badge: adapter.badge,
                    executable,
                    args,
                    env: std::collections::BTreeMap::new(),
                    cwd: req.cwd.clone(),
                    platform: std::env::consts::OS.to_string(),
                    description: adapter.description,
                    is_default: false,
                }
            } else if let Some(pid) = req
                .profile_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                if let Some(found) = cached_shells.iter().find(|s| s.id == pid).cloned() {
                    found
                } else {
                    // Refresh once in case a WSL distro or shell was just installed.
                    let refreshed = tokio::task::spawn_blocking(detect_local_shells)
                        .await
                        .unwrap_or_default();
                    *core.local_shells.lock() = Some(refreshed.clone());
                    refreshed
                        .into_iter()
                        .find(|s| s.id == pid)
                        .ok_or_else(|| anyhow!("未找到本地终端环境: {pid}"))?
                }
            } else if let Some(exe) = req
                .executable
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                LocalShellProfile {
                    id: "custom".into(),
                    name: req.title.clone().unwrap_or_else(|| exe.to_string()),
                    kind: "sh".into(),
                    badge: "LOCAL".into(),
                    executable: exe.to_string(),
                    args: req.args.clone().unwrap_or_default(),
                    env: req.env.clone().unwrap_or_default(),
                    cwd: req.cwd.clone(),
                    platform: std::env::consts::OS.to_string(),
                    description: exe.to_string(),
                    is_default: false,
                }
            } else {
                cached_shells
                    .iter()
                    .find(|s| s.is_default)
                    .or_else(|| cached_shells.first())
                    .cloned()
                    .ok_or_else(|| anyhow!("当前设备未检测到可用的本地终端环境"))?
            };

            if let Some(title) = req.title.filter(|s| !s.trim().is_empty()) {
                profile.name = title;
            }
            if let Some(args) = req.args {
                profile.args = args;
            }
            if let Some(extra_env) = req.env {
                profile.env.extend(extra_env);
            }

            let session_id = req.session_id.unwrap_or_else(|| Uuid::new_v4().to_string());
            let Some((attempt_id, cancel_token)) = core.sessions.begin_connect(&session_id) else {
                return Err(anyhow!("本地终端启动已取消"));
            };

            let open_res = open_local_session(
                LocalConnectParams {
                    session_id: Some(session_id.clone()),
                    profile,
                    cwd_override: req.cwd,
                    cols: req.cols.unwrap_or(120),
                    rows: req.rows.unwrap_or(36),
                    appearance: terminal_appearance(&prefs),
                    frame_rate: prefs.terminal_frame_rate,
                    cancel: Some(cancel_token),
                },
                events,
            )
            .await;

            let session = match open_res {
                Ok(sess) => sess,
                Err(err) => {
                    core.sessions.abort_connect(&session_id, attempt_id);
                    return Err(err.into());
                }
            };

            let info = session.info.clone();
            let connected = {
                let _guard = core.preferences_lock.lock();
                if let Ok(latest) = core.db.load_preferences() {
                    session.set_frame_rate(latest.terminal_frame_rate);
                    session.vt.set_appearance(terminal_appearance(&latest));
                }
                core.sessions.finish_connect(
                    &session_id,
                    attempt_id,
                    LiveTerminalSession::Local(Arc::clone(&session)),
                )
            };
            if !connected {
                session.close().await;
                return Err(anyhow!("本地终端启动已取消"));
            }
            Ok(serde_json::to_value(info)?)
        }
        "resolveHostTrust" => {
            let sid = req_str(&payload, "sessionId")?;
            let accept = payload.get("accept").and_then(Value::as_bool).unwrap_or(false);
            Ok(json!({ "resolved": core.trust_broker.resolve(&sid, accept) }))
        }
        "cancelHostConnectivityTest" => {
            let probe_id = req_str(&payload, "probeId")?;
            let cancelled = core
                .probe_cancels
                .lock()
                .remove(&probe_id)
                .map(|token| {
                    token.cancel();
                    true
                })
                .unwrap_or(false);
            Ok(json!({ "cancelled": cancelled }))
        }
        "testHostConnectivity" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                probe_id: Option<String>,
                host_id: Option<String>,
                address: String,
                port: Option<u16>,
                username: Option<String>,
                auth: Option<String>,
                private_key_id: Option<String>,
                proxy_type: Option<String>,
                proxy_host: Option<String>,
                proxy_port: Option<u16>,
                proxy_username: Option<String>,
                proxy_password: Option<String>,
                password: Option<String>,
                #[serde(default)]
                clear_password: bool,
                #[serde(default = "default_true")]
                check_sftp: bool,
                trust_fingerprint: Option<String>,
            }
            fn default_true() -> bool {
                true
            }

            let req: Req = serde_json::from_value(payload)?;
            let address = normalize_ssh_host(&req.address);
            if address.is_empty() {
                return Err(anyhow!("请输入主机地址（IP 或域名）"));
            }
            let port = req.port.unwrap_or(22);
            if port == 0 {
                return Err(anyhow!("端口需为 1–65535 之间的整数"));
            }
            let username = req
                .username
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("root")
                .to_string();
            let auth = req
                .auth
                .as_deref()
                .map(AuthKind::from_db)
                .unwrap_or(AuthKind::Password);

            let resolved_password = if auth != AuthKind::Password {
                None
            } else if let Some(typed) = req.password.filter(|p| !p.is_empty()) {
                Some(typed)
            } else if !req.clear_password {
                if let Some(host_id) = req.host_id.as_deref().filter(|id| !id.is_empty()) {
                    core.db.get_host_password(host_id).unwrap_or(None)
                } else {
                    None
                }
            } else {
                None
            };

            let resolved_proxy = {
                let pt = req
                    .proxy_type
                    .as_deref()
                    .unwrap_or("none")
                    .trim()
                    .to_ascii_lowercase();
                let ph = normalize_ssh_host(req.proxy_host.as_deref().unwrap_or(""));
                let pp = req.proxy_port.unwrap_or(0);
                if (pt == "socks5" || pt == "http") && !ph.is_empty() && pp > 0 {
                    let pw = match req.proxy_password.filter(|p| !p.is_empty()) {
                        Some(p) => Some(p),
                        None => req
                            .host_id
                            .as_deref()
                            .filter(|id| !id.is_empty())
                            .and_then(|id| core.db.get_host_proxy_password(id).ok().flatten()),
                    };
                    Some(ProxyConfig {
                        kind: pt,
                        host: ph,
                        port: pp,
                        username: req.proxy_username.filter(|s| !s.trim().is_empty()),
                        password: pw,
                    })
                } else {
                    None
                }
            };

            let probe_id = req
                .probe_id
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| Uuid::new_v4().to_string());
            let cancel = CancellationToken::new();
            {
                let mut map = core.probe_cancels.lock();
                if let Some(prev) = map.insert(probe_id.clone(), cancel.clone()) {
                    prev.cancel();
                }
            }

            struct ProbeCleanup<'a> {
                probe_cancels: &'a Mutex<HashMap<String, CancellationToken>>,
                probe_id: String,
            }
            impl Drop for ProbeCleanup<'_> {
                fn drop(&mut self) {
                    self.probe_cancels.lock().remove(&self.probe_id);
                }
            }
            let _cleanup = ProbeCleanup {
                probe_cancels: &core.probe_cancels,
                probe_id: probe_id.clone(),
            };

            let outcome = probe_ssh_node(
                ProbeSshParams {
                    address,
                    port,
                    username,
                    auth,
                    password: resolved_password,
                    private_key_id: req.private_key_id.filter(|s| !s.trim().is_empty()),
                    proxy: resolved_proxy,
                    trust_fingerprint: req.trust_fingerprint.filter(|s| !s.trim().is_empty()),
                    cancel: cancel.clone(),
                },
                Arc::clone(&core.db),
                Arc::clone(&core.diagnostics),
            )
            .await?;

            let mut sftp_checked = false;
            let mut sftp_ok = false;
            let mut sftp_latency_ms: Option<u64> = None;
            let mut sftp_home: Option<String> = None;
            let mut sftp_message = String::new();

            if let Some(session) = outcome.session {
                if req.check_sftp {
                    sftp_checked = true;
                    let sftp_started = Instant::now();
                    let probe_res = LiveSftpSession::probe_from_ssh(&session, &cancel).await;
                    let elapsed = sftp_started.elapsed().as_millis() as u64;
                    sftp_latency_ms = Some(elapsed);
                    match probe_res {
                        Ok(home) => {
                            sftp_ok = true;
                            sftp_message = format!("SFTP 子系统可用，主目录：{home}");
                            sftp_home = Some(home);
                        }
                        Err(orbit_sftp::SftpError::Cancelled) => {
                            session.close().await;
                            return Err(anyhow!("连通性测试已取消"));
                        }
                        Err(err) => {
                            sftp_ok = false;
                            sftp_message = err.to_string();
                        }
                    }
                }
                session.close().await;
            } else if req.check_sftp {
                sftp_checked = true;
                sftp_ok = false;
                sftp_message = if outcome.host_key_status == "untrusted" {
                    "等待确认主机指纹后继续检测 SFTP".into()
                } else if outcome.host_key_status == "mismatch" {
                    "主机指纹校验未通过，已跳过 SFTP 检测".into()
                } else if outcome.tcp_reachable {
                    "SSH 身份认证未通过，无法检测 SFTP".into()
                } else {
                    "节点未连通，无法检测 SFTP".into()
                };
            }

            Ok(json!({
                "probeId": probe_id,
                "tcpReachable": outcome.tcp_reachable,
                "nodeOk": outcome.node_ok,
                "nodeLatencyMs": outcome.node_latency_ms,
                "nodeMessage": outcome.node_message,
                "hostKeyStatus": outcome.host_key_status,
                "trustChallenge": outcome.trust_challenge,
                "sftpChecked": sftp_checked,
                "sftpOk": sftp_ok,
                "sftpLatencyMs": sftp_latency_ms,
                "sftpHome": sftp_home,
                "sftpMessage": sftp_message,
            }))
        }
        "sendTerminalInput" => {
            let sid = req_str(&payload, "sessionId")?;
            let data = terminal_input_bytes(&payload)?;
            let clear_selection = payload
                .get("clearSelection")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let scroll_to_bottom = payload
                .get("scrollToBottom")
                .and_then(Value::as_bool)
                .unwrap_or(true);
            send_terminal_input(core, sid, data, clear_selection, scroll_to_bottom).await
        }
        "resizeTerminal" => {
            let sid = req_str(&payload, "sessionId")?;
            let cols = payload.get("cols").and_then(Value::as_u64).unwrap_or(120) as u16;
            let rows = payload.get("rows").and_then(Value::as_u64).unwrap_or(36) as u16;
            let sess = get_session(core, &sid)?;
            let changed = sess.resize(cols, rows).await?;
            if changed {
                if let Some(vt) = sess.vt() {
                    if vt.is_visible() {
                        events(CoreEvent::FrameDirty {
                            session_id: sid,
                            generation: vt.generation(),
                        });
                    }
                }
            }
            Ok(json!({ "ok": true, "changed": changed }))
        }
        "setTerminalVisibility" => {
            let sid = req_str(&payload, "sessionId")?;
            let visible = payload.get("visible").and_then(Value::as_bool).unwrap_or(true);
            if let Ok(sess) = get_session(core, &sid) {
                if let Some(vt) = sess.vt() {
                    let gen = vt.set_visible(visible);
                    if visible {
                        events(CoreEvent::FrameDirty {
                            session_id: sid,
                            generation: gen,
                        });
                    }
                }
            }
            Ok(json!({ "ok": true }))
        }
        "scrollTerminal" => {
            let sid = req_str(&payload, "sessionId")?;
            let to_bottom = payload.get("toBottom").and_then(Value::as_bool) == Some(true);
            let delta = payload.get("deltaLines").and_then(Value::as_i64).unwrap_or(0) as i32;
            let sess = get_session(core, &sid)?;
            if let Some(vt) = sess.vt() {
                if to_bottom {
                    if let Some(gen) = vt.prepare_for_input(false, true).filter(|_| vt.is_visible()) {
                        events(CoreEvent::FrameDirty {
                            session_id: sid,
                            generation: gen,
                        });
                    }
                } else if let Some(gen) = vt.scroll(delta).filter(|_| vt.is_visible()) {
                    events(CoreEvent::FrameDirty {
                        session_id: sid,
                        generation: gen,
                    });
                }
            }
            Ok(json!({ "ok": true }))
        }
        "clearTerminal" => {
            let sid = req_str(&payload, "sessionId")?;
            let sess = get_session(core, &sid)?;
            if let Some(vt) = sess.vt() {
                let gen = vt.clear();
                events(CoreEvent::FrameDirty {
                    session_id: sid,
                    generation: gen,
                });
            }
            Ok(json!({ "ok": true }))
        }
        "resetTerminal" => {
            let sid = req_str(&payload, "sessionId")?;
            let sess = get_session(core, &sid)?;
            if let Some(vt) = sess.vt() {
                let gen = vt.reset_terminal();
                events(CoreEvent::FrameDirty {
                    session_id: sid,
                    generation: gen,
                });
            }
            Ok(json!({ "ok": true }))
        }
        "setTerminalSelection" => {
            let sid = req_str(&payload, "sessionId")?;
            let sr = payload.get("startRow").and_then(Value::as_i64).unwrap_or(0) as i32;
            let sc = payload.get("startCol").and_then(Value::as_u64).unwrap_or(0) as usize;
            let er = payload.get("endRow").and_then(Value::as_i64).unwrap_or(0) as i32;
            let ec = payload.get("endCol").and_then(Value::as_u64).unwrap_or(0) as usize;
            let sess = get_session(core, &sid)?;
            if let Some(vt) = sess.vt() {
                let prev = vt.generation();
                let gen = vt.set_viewport_selection(sr, sc, er, ec);
                if gen != prev && vt.is_visible() {
                    events(CoreEvent::FrameDirty {
                        session_id: sid,
                        generation: gen,
                    });
                }
            }
            Ok(json!({ "ok": true }))
        }
        "extendTerminalSelection" => {
            let sid = req_str(&payload, "sessionId")?;
            let row = payload.get("row").and_then(Value::as_i64).unwrap_or(0) as i32;
            let col = payload.get("col").and_then(Value::as_u64).unwrap_or(0) as usize;
            let sess = get_session(core, &sid)?;
            let mut selected = false;
            if let Some(vt) = sess.vt() {
                let (has_sel, gen) = vt.extend_viewport_selection(row, col);
                selected = has_sel;
                if let Some(generation) = gen.filter(|_| vt.is_visible()) {
                    events(CoreEvent::FrameDirty {
                        session_id: sid,
                        generation,
                    });
                }
            }
            Ok(json!({ "selected": selected }))
        }
        "clearTerminalSelection" => {
            let sid = req_str(&payload, "sessionId")?;
            if let Ok(sess) = get_session(core, &sid) {
                if let Some(vt) = sess.vt() {
                    if let Some(generation) = vt.clear_selection().filter(|_| vt.is_visible()) {
                        events(CoreEvent::FrameDirty { session_id: sid, generation });
                    }
                }
            }
            Ok(json!({ "ok": true }))
        }
        "selectAllTerminal" => {
            let sid = req_str(&payload, "sessionId")?;
            let sess = get_session(core, &sid)?;
            if let Some(vt) = sess.vt() {
                let gen = vt.select_all();
                if vt.is_visible() {
                    events(CoreEvent::FrameDirty {
                        session_id: sid,
                        generation: gen,
                    });
                }
            }
            Ok(json!({ "ok": true }))
        }
        "selectTerminalWord" => {
            let sid = req_str(&payload, "sessionId")?;
            let row = payload.get("row").and_then(Value::as_i64).unwrap_or(0) as i32;
            let col = payload.get("col").and_then(Value::as_u64).unwrap_or(0) as usize;
            let sess = get_session(core, &sid)?;
            let mut selected = false;
            if let Some(vt) = sess.vt() {
                let prev = vt.generation();
                if let Some(gen) = vt.select_word_at(row, col) {
                    selected = true;
                    if vt.is_visible() {
                        events(CoreEvent::FrameDirty {
                            session_id: sid,
                            generation: gen,
                        });
                    }
                } else {
                    let after = vt.generation();
                    if after != prev && vt.is_visible() {
                        events(CoreEvent::FrameDirty {
                            session_id: sid,
                            generation: after,
                        });
                    }
                }
            }
            Ok(json!({ "selected": selected }))
        }
        "selectTerminalLine" => {
            let sid = req_str(&payload, "sessionId")?;
            let row = payload.get("row").and_then(Value::as_i64).unwrap_or(0) as i32;
            let sess = get_session(core, &sid)?;
            if let Some(vt) = sess.vt() {
                let gen = vt.select_line_at(row);
                if vt.is_visible() {
                    events(CoreEvent::FrameDirty {
                        session_id: sid,
                        generation: gen,
                    });
                }
            }
            Ok(json!({ "ok": true }))
        }
        "getTerminalLinkAt" => {
            let sid = req_str(&payload, "sessionId")?;
            let row = payload.get("row").and_then(Value::as_i64).unwrap_or(0) as i32;
            let col = payload.get("col").and_then(Value::as_u64).unwrap_or(0) as usize;
            let sess = get_session(core, &sid)?;
            let link = sess.vt().and_then(|vt| vt.link_at(row, col));
            Ok(json!({ "link": link }))
        }
        "extractSelection" => {
            let sid = req_str(&payload, "sessionId")?;
            let sess = get_session(core, &sid)?;
            let text = if let Some(vt) = sess.vt().cloned() {
                tokio::task::spawn_blocking(move || vt.extract_selection_text()).await?
            } else {
                String::new()
            };
            Ok(json!({ "text": text }))
        }
        "searchTerminal" => {
            let sid = req_str(&payload, "sessionId")?;
            let query = SearchQuery {
                pattern: payload
                    .get("pattern")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                case_sensitive: payload
                    .get("caseSensitive")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
                regex: payload.get("regex").and_then(Value::as_bool).unwrap_or(false),
                whole_word: payload
                    .get("wholeWord")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
            };
            let step = payload.get("step").and_then(Value::as_i64).unwrap_or(0) as i32;
            let sess = get_session(core, &sid)?;
            let Some(vt) = sess.vt() else {
                return Err(anyhow!("该会话不包含终端"));
            };
            let sequence = payload.get("sequence").and_then(Value::as_u64);
            let terminal = Arc::clone(vt);
            let result = tokio::task::spawn_blocking(move || {
                terminal.search_versioned(&query, step, sequence)
            }).await?;
            if result.is_some() && vt.is_visible() {
                events(CoreEvent::FrameDirty {
                    session_id: sid,
                    generation: vt.generation(),
                });
            }
            Ok(serde_json::to_value(result)?)
        }
        "closeSession" => {
            let sid = req_str(&payload, "sessionId")?;
            core.trust_broker.cancel(&sid);
            core.monitor_deltas.lock().remove(&sid);
            let _ = core.tunnels.stop_tunnels_for_session(&sid).await;
            if let Some(sftp) = core.sftp_sessions.detach_ssh_session(&sid) {
                sftp.close().await;
            }
            let sess = core.sessions.close_session(&sid);
            if let Some(sess) = sess {
                sess.close().await;
            }
            Ok(json!({ "ok": true }))
        }
        "getTerminalWorkingDir" => {
            let sid = req_str(&payload, "sessionId")?;
            let sess = get_session(core, &sid)?;
            let cwd = sess.vt().and_then(|vt| vt.current_working_dir());
            Ok(json!({ "cwd": cwd }))
        }
        "openSftp" => {
            let ssh_session_id = req_str(&payload, "sshSessionId")?;
            if let Some((lease_id, sftp)) = core.sftp_sessions.acquire_existing(&ssh_session_id) {
                let home = sftp.resolve_home().await?;
                return Ok(json!({ "sftpSessionId": lease_id, "home": home }));
            }
            let sess = get_session(core, &ssh_session_id)?;
            let ssh = sess
                .as_ssh()
                .ok_or_else(|| anyhow!("本地终端会话不支持 SFTP"))?;
            let fresh = LiveSftpSession::open_from_ssh(ssh).await?;
            let (lease_id, active_sftp, redundant) = {
                let _guard = core.preferences_lock.lock();
                let prefs = core.db.load_preferences().unwrap_or_default();
                fresh.set_file_concurrency(prefs.sftp_concurrency.into());
                core.sftp_sessions.register_or_reuse(&ssh_session_id, fresh)
            };
            if let Some(extra) = redundant {
                tokio::spawn(async move { extra.close().await });
            }
            let home = match active_sftp.resolve_home().await {
                Ok(h) => h,
                Err(err) => {
                    if let Some(last) = core.sftp_sessions.release_lease(&lease_id) {
                        last.close().await;
                    }
                    return Err(err.into());
                }
            };
            Ok(json!({ "sftpSessionId": lease_id, "home": home }))
        }
        "sftpList" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let path = payload
                .get("path")
                .and_then(Value::as_str)
                .unwrap_or("~");
            let sftp = get_sftp(core, &sftp_id)?;
            Ok(serde_json::to_value(sftp.list_dir(path).await?)?)
        }
        "sftpReadPreview" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let path = req_str(&payload, "path")?;
            let max_bytes = payload
                .get("maxBytes")
                .and_then(Value::as_u64)
                .map(|v| v as usize);
            let tail_mode = payload
                .get("tailMode")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let sftp = get_sftp(core, &sftp_id)?;
            Ok(serde_json::to_value(
                sftp.read_preview(&path, max_bytes, tail_mode).await?,
            )?)
        }
        "sftpWriteFile" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let path = req_str(&payload, "path")?;
            let expected_mtime = payload.get("expectedMtime").and_then(Value::as_i64);
            let force = payload
                .get("force")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let content_bytes = if let Some(text) = payload.get("content").and_then(Value::as_str) {
                text.as_bytes().to_vec()
            } else {
                return Err(anyhow!("缺少文件内容字段 content"));
            };
            let sftp = get_sftp(core, &sftp_id)?;
            let updated = sftp
                .write_file_atomic(&path, &content_bytes, expected_mtime, force)
                .await?;
            Ok(serde_json::to_value(updated)?)
        }
        "sftpCreateFile" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let path = req_str(&payload, "path")?;
            let created = get_sftp(core, &sftp_id)?.create_file(&path).await?;
            Ok(serde_json::to_value(created)?)
        }
        "sftpCreateSymlink" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let link_path = req_str(&payload, "linkPath")?;
            let target_path = req_str(&payload, "targetPath")?;
            get_sftp(core, &sftp_id)?
                .create_symlink(&link_path, &target_path)
                .await?;
            Ok(json!({ "ok": true }))
        }
        "sftpMkdir" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let path = req_str(&payload, "path")?;
            get_sftp(core, &sftp_id)?.mkdir(&path).await?;
            Ok(json!({ "ok": true }))
        }
        "sftpRename" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let old_path = req_str(&payload, "oldPath")?;
            let new_path = req_str(&payload, "newPath")?;
            get_sftp(core, &sftp_id)?.rename(&old_path, &new_path).await?;
            Ok(json!({ "ok": true }))
        }
        "sftpChmod" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let path = req_str(&payload, "path")?;
            let mode = payload
                .get("mode")
                .and_then(Value::as_u64)
                .ok_or_else(|| anyhow!("缺少权限模式"))? as u32;
            get_sftp(core, &sftp_id)?.chmod(&path, mode).await?;
            Ok(json!({ "ok": true }))
        }
        "sftpDelete" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let path = req_str(&payload, "path")?;
            let recursive = payload
                .get("recursive")
                .and_then(Value::as_bool)
                .unwrap_or(true);
            get_sftp(core, &sftp_id)?.delete(&path, recursive).await?;
            Ok(json!({ "ok": true }))
        }
        "sftpSetSpeedLimit" => {
            let bps = payload
                .get("speedLimitBps")
                .and_then(Value::as_u64)
                .unwrap_or(0);
            core.sftp_limiter.set_limit_bps(bps);
            Ok(json!({ "speedLimitBps": bps }))
        }
        "sftpUpload" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let remote_dir = req_str(&payload, "remoteDir")?;
            let local_paths: Vec<String> = serde_json::from_value(
                payload
                    .get("localPaths")
                    .cloned()
                    .unwrap_or_else(|| json!([])),
            )?;
            let prefs = core.db.load_preferences().unwrap_or_default();
            if let Some(bps) = payload.get("speedLimitBps").and_then(Value::as_u64) {
                core.sftp_limiter.set_limit_bps(bps);
            }
            let concurrency = payload
                .get("concurrency")
                .and_then(Value::as_u64)
                .map(|v| v as usize)
                .unwrap_or(orbit_sftp::MAX_CONCURRENT_FILES);
            let preserve_mtime = payload
                .get("preserveMtime")
                .and_then(Value::as_bool)
                .unwrap_or(prefs.sftp_preserve_mtime);
            let default_conflict = payload
                .get("conflictDecision")
                .and_then(|v| serde_json::from_value::<SftpConflictDecision>(v.clone()).ok());
            let sftp = get_sftp(core, &sftp_id)?;
            let summary = sftp
                .upload_paths(
                    local_paths,
                    remote_dir,
                    TransferOptions {
                        emit_session_id: sftp_id,
                        limiter: Arc::clone(&core.sftp_limiter),
                        concurrency,
                        preserve_mtime,
                        default_conflict,
                    },
                    Arc::clone(&core.conflict_broker),
                    events,
                )
                .await?;
            Ok(json!({
                "batchId": summary.batch_id,
                "transferIds": summary.transfer_ids,
                "skippedSymlinks": summary.skipped_symlinks,
            }))
        }
        "sftpDownload" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            let local_dir = req_str(&payload, "localDir")?;
            let remote_paths: Vec<String> = serde_json::from_value(
                payload
                    .get("remotePaths")
                    .cloned()
                    .unwrap_or_else(|| json!([])),
            )?;
            let prefs = core.db.load_preferences().unwrap_or_default();
            if let Some(bps) = payload.get("speedLimitBps").and_then(Value::as_u64) {
                core.sftp_limiter.set_limit_bps(bps);
            }
            let concurrency = payload
                .get("concurrency")
                .and_then(Value::as_u64)
                .map(|v| v as usize)
                .unwrap_or(orbit_sftp::MAX_CONCURRENT_FILES);
            let preserve_mtime = payload
                .get("preserveMtime")
                .and_then(Value::as_bool)
                .unwrap_or(prefs.sftp_preserve_mtime);
            let default_conflict = payload
                .get("conflictDecision")
                .and_then(|v| serde_json::from_value::<SftpConflictDecision>(v.clone()).ok());
            let sftp = get_sftp(core, &sftp_id)?;
            let summary = sftp
                .download_paths(
                    remote_paths,
                    local_dir,
                    TransferOptions {
                        emit_session_id: sftp_id,
                        limiter: Arc::clone(&core.sftp_limiter),
                        concurrency,
                        preserve_mtime,
                        default_conflict,
                    },
                    Arc::clone(&core.conflict_broker),
                    events,
                )
                .await?;
            Ok(json!({
                "batchId": summary.batch_id,
                "transferIds": summary.transfer_ids,
                "skippedSymlinks": summary.skipped_symlinks,
            }))
        }
        "sftpRetryTransfer" => {
            let transfer_id = req_str(&payload, "transferId")?;
            let resume = payload
                .get("resume")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let mut retried = false;
            for sftp in core.sftp_sessions.all_sessions() {
                if sftp.has_record(&transfer_id) {
                    if sftp
                        .retry_transfer(
                            &transfer_id,
                            resume,
                            Arc::clone(&core.sftp_limiter),
                            Arc::clone(&core.conflict_broker),
                            Arc::clone(&events),
                        )
                        .await?
                    {
                        retried = true;
                        break;
                    }
                }
            }
            Ok(json!({ "retried": retried }))
        }
        "sftpResolveConflict" => {
            let prompt_id = req_str(&payload, "promptId")?;
            let decision: SftpConflictDecision = serde_json::from_value(
                payload
                    .get("decision")
                    .cloned()
                    .ok_or_else(|| anyhow!("缺少冲突处理决策"))?,
            )?;
            let apply_all = payload
                .get("applyAll")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            Ok(json!({
                "resolved": core.conflict_broker.resolve(&prompt_id, decision, apply_all)
            }))
        }
        "sftpCancelTransfer" => {
            let transfer_id = req_str(&payload, "transferId")?;
            let mut cancelled = false;
            for sftp in core.sftp_sessions.all_sessions() {
                if sftp.cancel_transfer(&transfer_id) {
                    cancelled = true;
                }
            }
            Ok(json!({ "cancelled": cancelled }))
        }
        "closeSftp" => {
            let sftp_id = req_str(&payload, "sftpSessionId")?;
            if let Some(last_sftp) = core.sftp_sessions.release_lease(&sftp_id) {
                last_sftp.close().await;
            }
            Ok(json!({ "ok": true }))
        }
        "openMultiplexedSession" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                parent_session_id: String,
                session_id: Option<String>,
                title: Option<String>,
                command: Option<String>,
                tmux_target: Option<String>,
                tmux_window_id: Option<String>,
                docker_logs_id: Option<String>,
                docker_exec_id: Option<String>,
                systemd_logs_unit: Option<String>,
                cols: Option<u16>,
                rows: Option<u16>,
            }
            let req: Req = serde_json::from_value(payload)?;
            let parent = get_session(core, &req.parent_session_id)?;
            let parent_ssh = parent
                .as_ssh()
                .ok_or_else(|| anyhow!("只有 SSH 会话支持复用通道打开子终端"))?
                .clone();
            let startup_command = if let Some(target) = req
                .tmux_target
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(
                    build_attach_tmux_exec_command(target, req.tmux_window_id.as_deref())
                        .map_err(|e| anyhow!(e))?,
                )
            } else if let Some(cid) = req
                .docker_logs_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(build_docker_logs_exec_command(cid).map_err(|e| anyhow!(e))?)
            } else if let Some(cid) = req
                .docker_exec_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(build_docker_shell_exec_command(cid).map_err(|e| anyhow!(e))?)
            } else if let Some(unit) = req
                .systemd_logs_unit
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(build_systemd_logs_exec_command(unit).map_err(|e| anyhow!(e))?)
            } else {
                req.command
                    .as_deref()
                    .map(str::trim_end)
                    .filter(|s| !s.trim().is_empty())
                    .map(ToString::to_string)
            };

            let session_id = req.session_id.unwrap_or_else(|| Uuid::new_v4().to_string());
            let Some((attempt_id, cancel_token)) = core.sessions.begin_connect(&session_id) else {
                return Err(anyhow!("复用通道终端打开已取消"));
            };
            let prefs = core.db.load_preferences()?;
            let open_res = parent_ssh
                .open_multiplexed_shell(
                    session_id.clone(),
                    req.title,
                    startup_command,
                    req.cols.unwrap_or(120),
                    req.rows.unwrap_or(36),
                    terminal_appearance(&prefs),
                    prefs.terminal_frame_rate,
                    events,
                    Some(cancel_token),
                )
                .await;
            let session = match open_res {
                Ok(sess) => sess,
                Err(err) => {
                    core.sessions.abort_connect(&session_id, attempt_id);
                    return Err(err.into());
                }
            };
            let info = session.info.clone();
            let connected = {
                let _guard = core.preferences_lock.lock();
                if let Ok(latest) = core.db.load_preferences() {
                    session.set_frame_rate(latest.terminal_frame_rate);
                    if let Some(vt) = &session.vt {
                        vt.set_appearance(terminal_appearance(&latest));
                    }
                }
                core.sessions.finish_connect(
                    &session_id,
                    attempt_id,
                    LiveTerminalSession::Ssh(Arc::clone(&session)),
                )
            };
            if !connected {
                session.close().await;
                return Err(anyhow!("复用通道终端打开已取消"));
            }
            Ok(serde_json::to_value(info)?)
        }
        "sshExecCommand" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                session_id: String,
                command: String,
                timeout_ms: Option<u64>,
                max_bytes: Option<usize>,
            }
            let req: Req = serde_json::from_value(payload)?;
            let sess = get_session(core, &req.session_id)?;
            let ssh = sess
                .as_ssh()
                .ok_or_else(|| anyhow!("仅支持在运行中的 SSH 会话上执行远程命令"))?;
            let timeout = Duration::from_millis(req.timeout_ms.unwrap_or(10_000).clamp(500, 30_000));
            let max_bytes = req.max_bytes.unwrap_or(512 * 1024).clamp(1024, 2 * 1024 * 1024);
            let output = ssh.exec_command(&req.command, timeout, max_bytes).await?;
            Ok(serde_json::to_value(output)?)
        }
        "listTmuxSessions" => {
            let sid = req_str(&payload, "sessionId")?;
            let out = run_session_posix_command(
                core,
                &sid,
                build_list_tmux_command(),
                Duration::from_secs(8),
                512 * 1024,
            )
            .await?;
            let parsed = parse_tmux_list_output(&out.stdout, &out.stderr);
            Ok(serde_json::to_value(parsed)?)
        }
        "createTmuxSession" => {
            let sid = req_str(&payload, "sessionId")?;
            let name = req_str(&payload, "name")?;
            let cwd = payload.get("cwd").and_then(Value::as_str);
            let cmd = build_create_tmux_command(&name, cwd).map_err(|e| anyhow!(e))?;
            let out = run_session_posix_command(core, &sid, &cmd, Duration::from_secs(8), 64 * 1024).await?;
            if out.exit_code.unwrap_or(0) != 0 {
                let msg = if !out.stderr.trim().is_empty() {
                    out.stderr.trim().to_string()
                } else {
                    format!("创建 tmux 会话失败（退出码 {:?}）", out.exit_code)
                };
                return Err(anyhow!(msg));
            }
            Ok(json!({ "ok": true }))
        }
        "renameTmuxSession" => {
            let sid = req_str(&payload, "sessionId")?;
            let target = req_str(&payload, "target")?;
            let new_name = req_str(&payload, "newName")?;
            let cmd = build_rename_tmux_command(&target, &new_name).map_err(|e| anyhow!(e))?;
            let out = run_session_posix_command(core, &sid, &cmd, Duration::from_secs(8), 64 * 1024).await?;
            if out.exit_code.unwrap_or(0) != 0 {
                let msg = if !out.stderr.trim().is_empty() {
                    out.stderr.trim().to_string()
                } else {
                    format!("重命名 tmux 会话失败（退出码 {:?}）", out.exit_code)
                };
                return Err(anyhow!(msg));
            }
            Ok(json!({ "ok": true }))
        }
        "killTmuxSession" => {
            let sid = req_str(&payload, "sessionId")?;
            let target = req_str(&payload, "target")?;
            let cmd = build_kill_tmux_command(&target).map_err(|e| anyhow!(e))?;
            let out = run_session_posix_command(core, &sid, &cmd, Duration::from_secs(8), 64 * 1024).await?;
            if out.exit_code.unwrap_or(0) != 0 {
                let msg = if !out.stderr.trim().is_empty() {
                    out.stderr.trim().to_string()
                } else {
                    format!("销毁 tmux 会话失败（退出码 {:?}）", out.exit_code)
                };
                return Err(anyhow!(msg));
            }
            Ok(json!({ "ok": true }))
        }
        "detachTmuxSession" => {
            let sid = req_str(&payload, "sessionId")?;
            let target = req_str(&payload, "target")?;
            let cmd = build_detach_tmux_command(&target).map_err(|e| anyhow!(e))?;
            let out = run_session_posix_command(core, &sid, &cmd, Duration::from_secs(8), 64 * 1024).await?;
            if out.exit_code.unwrap_or(0) != 0 {
                let msg = if !out.stderr.trim().is_empty() {
                    out.stderr.trim().to_string()
                } else {
                    format!("分离 tmux 客户端失败（退出码 {:?}）", out.exit_code)
                };
                return Err(anyhow!(msg));
            }
            Ok(json!({ "ok": true }))
        }
        "fetchServerMonitor" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                session_id: String,
                sections: Option<Vec<String>>,
            }
            let req: Req = serde_json::from_value(payload)?;
            let sess = get_session(core, &req.session_id)?;
            let ssh = sess
                .as_ssh()
                .ok_or_else(|| anyhow!("服务器监控仅支持远程 SSH 会话"))?;

            let requested = req
                .sections
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| vec!["summary".into()]);
            let section_refs: Vec<&str> = requested.iter().map(String::as_str).collect();
            let (include_sys, need_baseline) = {
                let deltas = core.monitor_deltas.lock();
                match deltas.get(&req.session_id) {
                    Some(state) => (!state.has_sys_info(), !state.has_cpu_baseline()),
                    None => (true, true),
                }
            };

            let cmd = build_monitor_probe_command(&section_refs, include_sys, need_baseline);
            let out = ssh
                .exec_command(&cmd, Duration::from_secs(10), 1024 * 1024)
                .await?;
            let snap = {
                let mut deltas = core.monitor_deltas.lock();
                let state = deltas.entry(req.session_id).or_default();
                parse_monitor_output(&out.stdout, requested, state)
            };
            Ok(serde_json::to_value(snap)?)
        }
        "killRemoteProcess" => {
            let sid = req_str(&payload, "sessionId")?;
            let pid = payload
                .get("pid")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .ok_or_else(|| anyhow!("缺少有效的 PID"))?;
            let force = payload
                .get("force")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let sess = get_session(core, &sid)?;
            let ssh = sess
                .as_ssh()
                .ok_or_else(|| anyhow!("仅支持在远程 SSH 会话上终止进程"))?;
            let cmd = build_kill_process_command(pid, force).map_err(|e| anyhow!(e))?;
            let out = ssh
                .exec_command(&cmd, Duration::from_secs(8), 32 * 1024)
                .await?;
            if out.exit_code.unwrap_or(0) != 0 {
                let msg = if !out.stderr.trim().is_empty() {
                    out.stderr.trim().to_string()
                } else {
                    format!("终止进程 PID {pid} 失败（可能权限不足）")
                };
                return Err(anyhow!(msg));
            }
            Ok(json!({ "ok": true }))
        }
        "controlDockerContainer" => {
            let sid = req_str(&payload, "sessionId")?;
            let container_id = req_str(&payload, "containerId")?;
            let action = req_str(&payload, "action")?;
            let sess = get_session(core, &sid)?;
            let ssh = sess
                .as_ssh()
                .ok_or_else(|| anyhow!("仅支持在远程 SSH 会话上控制 Docker 容器"))?;
            let cmd = build_docker_action_command(&container_id, &action).map_err(|e| anyhow!(e))?;
            let out = ssh
                .exec_command(&cmd, Duration::from_secs(20), 64 * 1024)
                .await?;
            if out.exit_code.unwrap_or(0) != 0 {
                let msg = if !out.stderr.trim().is_empty() {
                    out.stderr.trim().to_string()
                } else {
                    format!("执行 docker {action} 失败")
                };
                return Err(anyhow!(msg));
            }
            Ok(json!({ "ok": true }))
        }
        "controlSystemdService" => {
            let sid = req_str(&payload, "sessionId")?;
            let unit = req_str(&payload, "unit")?;
            let action = req_str(&payload, "action")?;
            let sess = get_session(core, &sid)?;
            let ssh = sess
                .as_ssh()
                .ok_or_else(|| anyhow!("仅支持在远程 SSH 会话上控制 systemd 服务"))?;
            let cmd = build_systemd_action_command(&unit, &action).map_err(|e| anyhow!(e))?;
            let out = ssh
                .exec_command(&cmd, Duration::from_secs(20), 64 * 1024)
                .await?;
            if out.exit_code.unwrap_or(0) != 0 {
                let msg = if !out.stderr.trim().is_empty() {
                    out.stderr.trim().to_string()
                } else {
                    format!("执行 systemctl {action} {unit} 失败（可能需要 root 权限）")
                };
                return Err(anyhow!(msg));
            }
            Ok(json!({ "ok": true }))
        }
        "listSshKeys" => Ok(serde_json::to_value(core.db.list_ssh_keys()?)?),
        "saveSshKey" => {
            let input: SshKeyInput = serde_json::from_value(payload)?;
            let (alg, fp, pub_key) = if let Some(pem) = input
                .private_key_pem
                .as_deref()
                .filter(|s| !s.trim().is_empty())
            {
                let info = inspect_private_key_pem(pem, input.passphrase.as_deref())?;
                (info.algorithm, info.fingerprint, info.public_key)
            } else {
                (String::new(), String::new(), String::new())
            };
            let saved = core.db.save_ssh_key_record(
                input.id.as_deref(),
                &input.name,
                &alg,
                &fp,
                &pub_key,
                input.private_key_pem.as_deref(),
                input.passphrase.as_deref(),
                input.clear_passphrase,
                &input.notes,
            )?;
            Ok(serde_json::to_value(saved)?)
        }
        "generateSshKey" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                name: String,
                passphrase: Option<String>,
                comment: Option<String>,
                #[serde(default)]
                notes: String,
            }
            let req: Req = serde_json::from_value(payload)?;
            let comment = req
                .comment
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(&req.name);
            let gen = generate_ed25519_keypair(req.passphrase.as_deref(), comment)?;
            let saved = core.db.save_ssh_key_record(
                None,
                &req.name,
                &gen.algorithm,
                &gen.fingerprint,
                &gen.public_key,
                Some(&gen.private_key_pem),
                req.passphrase.as_deref(),
                false,
                &req.notes,
            )?;
            Ok(serde_json::to_value(saved)?)
        }
        "deleteSshKey" => {
            let id = req_str(&payload, "id")?;
            let deleted = core.db.delete_ssh_key(&id)?;
            Ok(json!({ "deleted": deleted }))
        }
        "listSnippets" => Ok(serde_json::to_value(core.db.list_snippets()?)?),
        "saveSnippet" => {
            let input: SnippetInput = serde_json::from_value(payload)?;
            Ok(serde_json::to_value(core.db.save_snippet(&input)?)?)
        }
        "deleteSnippet" => {
            let id = req_str(&payload, "id")?;
            Ok(json!({ "deleted": core.db.delete_snippet(&id)? }))
        }
        "startSessionRecording" => {
            let sid = req_str(&payload, "sessionId")?;
            let path = req_str(&payload, "path")?;
            let format = payload
                .get("format")
                .and_then(Value::as_str)
                .map(RecordingFormat::parse)
                .unwrap_or(RecordingFormat::Cast);
            let title = payload
                .get("title")
                .and_then(Value::as_str)
                .unwrap_or("Graphite Orbit Session");
            let sess = get_session(core, &sid)?;
            let vt = sess
                .vt()
                .ok_or_else(|| anyhow!("该会话没有交互式终端可供录制"))?;
            let status = vt
                .start_recording(PathBuf::from(path), format, title)
                .map_err(|e| anyhow!(e))?;
            Ok(serde_json::to_value(status)?)
        }
        "stopSessionRecording" => {
            let sid = req_str(&payload, "sessionId")?;
            let sess = get_session(core, &sid)?;
            let status = sess.vt().and_then(|vt| vt.stop_recording());
            Ok(serde_json::to_value(status)?)
        }
        "getSessionRecordingStatus" => {
            let sid = req_str(&payload, "sessionId")?;
            let sess = get_session(core, &sid)?;
            let status = sess.vt().and_then(|vt| vt.recording_status());
            Ok(serde_json::to_value(status)?)
        }
        "scanSshConfig" => {
            let custom_path = payload
                .get("path")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(PathBuf::from);
            let path = custom_path
                .or_else(default_openssh_config_path)
                .ok_or_else(|| anyhow!("无法定位 ~/.ssh/config 路径"))?;
            if !path.exists() {
                return Ok(json!({
                    "path": path.to_string_lossy(),
                    "exists": false,
                    "candidates": []
                }));
            }
            let existing: HashSet<(String, u16, String)> = core
                .db
                .list_hosts()?
                .into_iter()
                .map(|h| (h.address.to_ascii_lowercase(), h.port, h.username))
                .collect();
            let candidates = load_openssh_config_file(&path, &existing)
                .map_err(|e| anyhow!("读取 SSH 配置文件失败: {e}"))?;
            Ok(json!({
                "path": path.to_string_lossy(),
                "exists": true,
                "candidates": candidates,
            }))
        }
        "importSshConfig" => {
            #[derive(Deserialize)]
            #[serde(rename_all = "camelCase")]
            struct Req {
                entries: Vec<SshConfigCandidate>,
                #[serde(default = "default_true_flag")]
                import_keys: bool,
                group: Option<String>,
            }
            fn default_true_flag() -> bool {
                true
            }
            let req: Req = serde_json::from_value(payload)?;
            let mut key_id_by_path: HashMap<String, String> = HashMap::new();
            let mut imported_keys = 0usize;
            let mut key_warnings: Vec<String> = Vec::new();
            let mut warned_key_paths: HashSet<String> = HashSet::new();
            let mut imported_hosts: Vec<Host> = Vec::new();
            let mut alias_to_host_id: HashMap<String, String> = HashMap::new();
            for existing in core.db.list_hosts()? {
                alias_to_host_id.insert(existing.name.clone(), existing.id.clone());
            }

            // Pass 1: import private keys and hosts
            let mut pending_jumps: Vec<(Host, String)> = Vec::new();
            for entry in &req.entries {
                let mut auth = AuthKind::Agent;
                let mut private_key_id: Option<String> = None;

                if req.import_keys {
                    if let Some(id_path) = entry.identity_file.as_deref() {
                        if let Some(existing_kid) = key_id_by_path.get(id_path) {
                            auth = AuthKind::Key;
                            private_key_id = Some(existing_kid.clone());
                        } else {
                            match std::fs::read_to_string(id_path) {
                                Ok(pem) => match inspect_private_key_pem(&pem, None) {
                                    Ok(info) => {
                                        let key_name = std::path::Path::new(id_path)
                                            .file_name()
                                            .map(|n| n.to_string_lossy().into_owned())
                                            .unwrap_or_else(|| format!("key-{}", entry.alias));
                                        match core.db.save_ssh_key_record(
                                            None,
                                            &key_name,
                                            &info.algorithm,
                                            &info.fingerprint,
                                            &info.public_key,
                                            Some(&pem),
                                            None,
                                            false,
                                            &format!("从 ~/.ssh/config 导入 ({id_path})"),
                                        ) {
                                            Ok(saved_key) => {
                                                key_id_by_path
                                                    .insert(id_path.to_string(), saved_key.id.clone());
                                                imported_keys += 1;
                                                auth = AuthKind::Key;
                                                private_key_id = Some(saved_key.id);
                                            }
                                            Err(error) => {
                                                if warned_key_paths.insert(id_path.to_string()) {
                                                    key_warnings.push(format!(
                                                        "私钥 {id_path} 保存失败：{error}"
                                                    ));
                                                }
                                            }
                                        }
                                    }
                                    Err(_) => {
                                        if warned_key_paths.insert(id_path.to_string()) {
                                            key_warnings.push(format!(
                                                "私钥 {id_path} 可能受口令保护或格式不支持，请在私钥管理中手动导入"
                                            ));
                                        }
                                    }
                                },
                                Err(error) => {
                                    if warned_key_paths.insert(id_path.to_string()) {
                                        key_warnings
                                            .push(format!("私钥 {id_path} 读取失败：{error}"));
                                    }
                                }
                            }
                        }
                    }
                }

                let host_in = HostInput {
                    id: None,
                    name: entry.alias.clone(),
                    address: entry.address.clone(),
                    port: entry.port,
                    username: entry.username.clone(),
                    auth,
                    private_key_id,
                    jump_host_id: None,
                    proxy_type: "none".into(),
                    proxy_host: String::new(),
                    proxy_port: 0,
                    proxy_username: String::new(),
                    proxy_password: None,
                    save_proxy_password: false,
                    clear_proxy_password: false,
                    keepalive: entry.keepalive.min(MAX_KEEPALIVE_SECS),
                    group_id: None,
                    group: req.group.clone().unwrap_or_default(),
                    notes: "从 ~/.ssh/config 导入".into(),
                    favorite: false,
                    password: None,
                    save_password: false,
                    clear_password: false,
                };
                if let Ok(saved) = core.db.save_host(&host_in) {
                    alias_to_host_id.insert(entry.alias.clone(), saved.id.clone());
                    if let Some(pj) = entry.proxy_jump.as_deref().filter(|s| !s.trim().is_empty()) {
                        pending_jumps.push((saved.clone(), pj.trim().to_string()));
                    }
                    imported_hosts.push(saved);
                }
            }

            // Pass 2: link ProxyJump host references where target alias exists
            let mut linked_jumps = 0usize;
            for (host, jump_alias) in pending_jumps {
                // Take the last hop if comma-separated or exact alias match.
                let clean_alias = jump_alias.split(',').next().unwrap_or(&jump_alias).trim();
                let clean_alias = clean_alias.rsplit('@').next().unwrap_or(clean_alias);
                if let Some(jump_id) = alias_to_host_id.get(clean_alias) {
                    if jump_id != &host.id {
                        let _ = core.db.save_host(&HostInput {
                            id: Some(host.id.clone()),
                            name: host.name.clone(),
                            address: host.address.clone(),
                            port: host.port,
                            username: host.username.clone(),
                            auth: host.auth,
                            private_key_id: host.private_key_id.clone(),
                            jump_host_id: Some(jump_id.clone()),
                            proxy_type: host.proxy_type.clone(),
                            proxy_host: host.proxy_host.clone(),
                            proxy_port: host.proxy_port,
                            proxy_username: host.proxy_username.clone(),
                            proxy_password: None,
                            save_proxy_password: false,
                            clear_proxy_password: false,
                            keepalive: host.keepalive,
                            group_id: host.group_id.clone(),
                            group: host.group.clone(),
                            notes: host.notes.clone(),
                            favorite: host.favorite,
                            password: None,
                            save_password: false,
                            clear_password: false,
                        });
                        linked_jumps += 1;
                    }
                }
            }

            if !imported_hosts.is_empty() {
                core.sync.notify_local_mutation();
            }
            Ok(json!({
                "importedHosts": imported_hosts.len(),
                "importedKeys": imported_keys,
                "linkedJumps": linked_jumps,
                "keyWarnings": key_warnings,
            }))
        }
        "openCastReplay" => {
            let path = PathBuf::from(req_str(&payload, "path")?);
            let prefs = core.db.load_preferences()?;
            let appearance = payload
                .get("themeId")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|id| !id.is_empty())
                .map(TerminalAppearance::from_theme)
                .unwrap_or_else(|| terminal_appearance(&prefs));
            // Reading and parsing a multi-megabyte cast must not stall the runtime.
            let recording = tokio::task::spawn_blocking(move || -> Result<CastRecording> {
                let meta = std::fs::metadata(&path)
                    .map_err(|e| anyhow!("无法读取录制文件: {e}"))?;
                if !meta.is_file() {
                    return Err(anyhow!("所选路径不是录制文件"));
                }
                if meta.len() > MAX_CAST_FILE_BYTES {
                    return Err(anyhow!("录制文件超过 64 MiB，无法在应用内回放"));
                }
                let text = std::fs::read_to_string(&path)
                    .map_err(|e| anyhow!("录制文件读取失败: {e}"))?;
                parse_cast(&text).map_err(|e| anyhow!(e))
            })
            .await??;

            let mut replays = core.replays.lock();
            if replays.len() >= MAX_OPEN_REPLAYS {
                return Err(anyhow!("同时打开的回放不能超过 {MAX_OPEN_REPLAYS} 个，请先关闭其他回放"));
            }
            let recording = Arc::new(recording);
            let replay_id = format!("replay-{}", Uuid::new_v4());
            let mut replay = ReplaySession {
                vt: Arc::new(HeadlessTerminal::new(
                    recording.cols,
                    recording.rows,
                    appearance,
                    None,
                )),
                recording: Arc::clone(&recording),
                appearance,
                position: 0.0,
                applied: 0,
            };
            let generation = apply_replay_position(&mut replay, 0.0);
            let response = json!({
                "ok": true,
                "replayId": replay_id,
                "cols": recording.cols,
                "rows": recording.rows,
                "title": recording.title,
                "timestamp": recording.timestamp,
                "duration": recording.duration,
                "eventCount": recording.events.len(),
                "totalBytes": recording.total_bytes(),
                "skippedLines": recording.skipped_lines,
                "positionSec": replay.position,
                "generation": generation,
                "nextEventAt": replay.recording.next_event_at(replay.position),
            });
            replays.insert(replay_id, replay);
            Ok(response)
        }
        "seekCastReplay" => {
            let id = req_str(&payload, "replayId")?;
            let position = payload
                .get("positionSec")
                .and_then(Value::as_f64)
                .unwrap_or(0.0);
            let mut replays = core.replays.lock();
            let replay = replays
                .get_mut(&id)
                .ok_or_else(|| anyhow!("回放会话不存在或已关闭"))?;
            let generation = apply_replay_position(replay, position);
            Ok(json!({
                "ok": true,
                "positionSec": replay.position,
                "appliedEvents": replay.applied,
                "generation": generation,
                "nextEventAt": replay.recording.next_event_at(replay.position),
            }))
        }
        "closeCastReplay" => {
            let id = req_str(&payload, "replayId")?;
            let closed = core.replays.lock().remove(&id).is_some();
            Ok(json!({ "ok": true, "closed": closed }))
        }
        other => Err(anyhow!("未知接口方法: {other}")),
    }
}

async fn run_session_posix_command(
    core: &CoreState,
    session_id: &str,
    command: &str,
    timeout: Duration,
    max_bytes: usize,
) -> Result<ExecOutput> {
    let sess = get_session(core, session_id)?;
    match sess {
        LiveTerminalSession::Ssh(ssh) => Ok(ssh.exec_command(command, timeout, max_bytes).await?),
        LiveTerminalSession::Local(local) => {
            run_local_posix_command(&local.info.address, &local.info.title, command, timeout, max_bytes)
                .await
        }
    }
}

async fn run_local_posix_command(
    executable: &str,
    title: &str,
    command: &str,
    timeout: Duration,
    max_bytes: usize,
) -> Result<ExecOutput> {
    #[cfg(unix)]
    let mut proc = {
        let _ = (executable, title);
        let mut c = tokio::process::Command::new("sh");
        c.arg("-c").arg(command);
        c
    };

    #[cfg(windows)]
    let mut proc = {
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let exe_lower = executable.to_ascii_lowercase();
        let mut c = if exe_lower.contains("wsl") {
            let mut w = tokio::process::Command::new("wsl.exe");
            // Extract distro if title is e.g. "WSL · Ubuntu-22.04"
            if let Some(distro) = title
                .strip_prefix("WSL")
                .map(|rest| rest.trim_start_matches(|ch: char| ch == ' ' || ch == '·' || ch == ':' || ch == '-').trim())
                .filter(|d| !d.is_empty() && !d.contains(' '))
            {
                w.arg("-d").arg(distro);
            }
            w.arg("--").arg("sh").arg("-c").arg(command);
            w
        } else {
            // PowerShell and CMD profiles can still manage tmux when a POSIX
            // shell is installed alongside them. Prefer the selected shell
            // when it is already bash/sh, then probe Git Bash/MSYS2.
            let sh_candidate = if exe_lower.ends_with("bash.exe") || exe_lower.ends_with("sh.exe") {
                Some(executable.to_string())
            } else {
                windows_posix_shell()
            }
            .ok_or_else(|| {
                anyhow!(
                    "当前 Windows 终端（{title}）没有可用的 POSIX shell，无法管理 tmux。请切换到 WSL 或 Git Bash"
                )
            })?;
            let mut s = tokio::process::Command::new(sh_candidate);
            s.arg("-c").arg(command);
            s
        };
        c.creation_flags(CREATE_NO_WINDOW);
        c
    };

    proc.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());

    let output = match tokio::time::timeout(timeout, proc.output()).await {
        Ok(Ok(out)) => out,
        Ok(Err(err)) if err.kind() == std::io::ErrorKind::NotFound => {
            return Err(anyhow!("执行本地 POSIX 命令失败，找不到 shell: {err}"));
        }
        Ok(Err(err)) => return Err(anyhow!("执行本地命令失败: {err}")),
        Err(_) => return Err(anyhow!("执行本地命令超时")),
    };

    let mut stdout_bytes = output.stdout;
    let mut stderr_bytes = output.stderr;
    let mut truncated = false;
    if stdout_bytes.len() > max_bytes {
        stdout_bytes.truncate(max_bytes);
        truncated = true;
    }
    if stderr_bytes.len() > max_bytes {
        stderr_bytes.truncate(max_bytes);
        truncated = true;
    }

    Ok(ExecOutput {
        stdout: String::from_utf8_lossy(&stdout_bytes).into_owned(),
        stderr: String::from_utf8_lossy(&stderr_bytes).into_owned(),
        exit_code: output.status.code(),
        truncated,
    })
}

#[cfg(windows)]
fn windows_posix_shell() -> Option<String> {
    use std::path::Path;

    let mut candidates = Vec::new();
    if let Some(path) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path) {
            candidates.push(dir.join("bash.exe"));
            candidates.push(dir.join("sh.exe"));
        }
    }
    for variable in ["ProgramFiles", "ProgramFiles(x86)"] {
        if let Some(program_files) = std::env::var_os(variable) {
            let root = std::path::PathBuf::from(program_files);
            candidates.push(root.join("Git\\bin\\bash.exe"));
            candidates.push(root.join("Git\\usr\\bin\\sh.exe"));
        }
    }
    if let Some(local_app_data) = std::env::var_os("LOCALAPPDATA") {
        let root = std::path::PathBuf::from(local_app_data);
        candidates.push(root.join("Programs\\Git\\bin\\bash.exe"));
        candidates.push(root.join("Programs\\Git\\usr\\bin\\sh.exe"));
    }
    candidates
        .into_iter()
        .find(|candidate| Path::new(candidate).is_file())
        .map(|candidate| candidate.to_string_lossy().into_owned())
}

fn req_str(payload: &Value, key: &str) -> Result<String> {
    payload
        .get(key)
        .and_then(Value::as_str)
        .map(ToString::to_string)
        .ok_or_else(|| anyhow!("缺少必需参数: {key}"))
}

fn terminal_input_bytes(payload: &Value) -> Result<Vec<u8>> {
    if let Some(value) = payload.get("dataBytes") {
        let values = value
            .as_array()
            .ok_or_else(|| anyhow!("dataBytes 必须是字节数组"))?;
        if values.len() > MAX_INPUT_BYTES_PER_REQUEST {
            return Err(anyhow!("终端输入单次不能超过 2 MiB"));
        }
        return values
            .iter()
            .map(|value| {
                let byte = value
                    .as_u64()
                    .ok_or_else(|| anyhow!("dataBytes 必须只包含 0–255 的整数"))?;
                u8::try_from(byte).map_err(|_| anyhow!("dataBytes 必须只包含 0–255 的整数"))
            })
            .collect();
    }
    let data = req_str(payload, "data")?.into_bytes();
    if data.len() > MAX_INPUT_BYTES_PER_REQUEST {
        return Err(anyhow!("终端输入单次不能超过 2 MiB"));
    }
    Ok(data)
}

fn get_session(core: &CoreState, id: &str) -> Result<LiveTerminalSession> {
    core.sessions
        .get_connected(id)
        .ok_or_else(|| anyhow!("终端会话不存在或已关闭"))
}

fn replay_vt(replays: &HashMap<String, ReplaySession>, id: &str) -> Option<Arc<HeadlessTerminal>> {
    replays.get(id).map(|replay| Arc::clone(&replay.vt))
}

fn get_replay_vt(core: &CoreState, id: &str) -> Result<Arc<HeadlessTerminal>> {
    core.replays
        .lock()
        .get(id)
        .map(|replay| Arc::clone(&replay.vt))
        .ok_or_else(|| anyhow!("回放会话不存在或已关闭"))
}

/// Moves a replay to `target` seconds. Forward motion only feeds the events in
/// between; moving backwards rebuilds a blank terminal, because `.cast` holds an
/// incremental byte stream where every frame depends on all earlier output.
fn apply_replay_position(replay: &mut ReplaySession, target: f64) -> u64 {
    let target = if target.is_finite() {
        target.clamp(0.0, replay.recording.duration)
    } else {
        0.0
    };
    let wanted = replay.recording.event_index_at(target);
    let mut vt = Arc::clone(&replay.vt);
    let mut from = replay.applied;
    if wanted < from {
        vt = replay.blank_terminal();
        from = 0;
    }
    let mut fed = 0usize;
    for event in &replay.recording.events[from..wanted] {
        vt.advance_stream(&event.bytes);
        fed += event.bytes.len();
    }
    // Feeding nothing still has to hand back a fresh frame, otherwise the first
    // paint of an already-positioned replay would report "unchanged" forever.
    let generation = if fed == 0 && Arc::ptr_eq(&vt, &replay.vt) {
        vt.scroll_to_bottom()
    } else {
        vt.generation()
    };
    replay.vt = vt;
    replay.applied = wanted;
    replay.position = target;
    generation
}

fn get_sftp(core: &CoreState, id: &str) -> Result<Arc<LiveSftpSession>> {
    core.sftp_sessions
        .get(id)
        .ok_or_else(|| anyhow!("SFTP 会话不存在或已关闭"))
}

fn collect_all_known_hosts(db: &OrbitDb) -> Result<Vec<KnownHostEntry>> {
    let mut entries = db.list_db_known_hosts()?;
    let mut seen: std::collections::HashSet<(String, String)> = entries
        .iter()
        .map(|e| (e.host_key.clone(), e.fingerprint.clone()))
        .collect();
    if let Some(kh_path) = default_openssh_known_hosts_path() {
        for entry in list_openssh_known_hosts(&kh_path) {
            if seen.insert((entry.host_key.clone(), entry.fingerprint.clone())) {
                entries.push(entry);
            }
        }
    }
    Ok(entries)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn terminal_input_payload_preserves_utf8_and_raw_mouse_bytes() {
        assert_eq!(
            terminal_input_bytes(&json!({"data": "中文"})).unwrap(),
            "中文".as_bytes()
        );
        assert_eq!(
            terminal_input_bytes(&json!({"dataBytes": [27, 91, 77, 128, 255]})).unwrap(),
            vec![27, 91, 77, 128, 255]
        );
        assert!(terminal_input_bytes(&json!({"dataBytes": [256]})).is_err());
        assert!(terminal_input_bytes(&json!({"dataBytes": [-1]})).is_err());
        let oversized = "x".repeat(MAX_INPUT_BYTES_PER_REQUEST + 1);
        assert!(terminal_input_bytes(&json!({"data": oversized})).is_err());
    }

    #[test]
    fn terminal_typography_updates_snapshot_colors_and_contrast() {
        use orbit_vt::{HeadlessTerminal, SNAPSHOT_HEADER_BYTES};

        let mut prefs = AppPreferences::default();
        let original = terminal_appearance(&prefs);
        let vt = HeadlessTerminal::new(10, 3, original, None);
        vt.advance(b"X");
        prefs.terminal_typography.colors_enabled = true;
        prefs.terminal_typography.minimum_contrast = 1.0;
        prefs.terminal_typography.colors.extend([
            ("foreground".into(), "#222222".into()),
            ("background".into(), "#111111".into()),
        ]);
        let updated = terminal_appearance(&prefs);
        assert!(vt.set_appearance(updated).is_some());
        assert!(vt.set_appearance(updated).is_none());
        let snapshot = vt.encode_viewport_snapshot(0).unwrap();
        let first_cell = &snapshot[SNAPSHOT_HEADER_BYTES..];
        assert_eq!(u32::from_le_bytes(first_cell[4..8].try_into().unwrap()), 0xFF222222);
        assert_eq!(u32::from_le_bytes(first_cell[8..12].try_into().unwrap()), 0xFF111111);
    }

    #[test]
    fn session_registry_cancels_pending_and_pre_closed_handshakes() {
        let reg: SessionRegistry<String> = SessionRegistry::new();

        // 1. Closing while handshake is in flight cancels token and rejects late commit.
        let (attempt_a, tok_a) = reg.begin_connect("ssh-a").expect("should register");
        assert!(!tok_a.is_cancelled());
        assert!(reg.close_session("ssh-a").is_none());
        assert!(tok_a.is_cancelled());
        assert!(!reg.finish_connect("ssh-a", attempt_a, "live-a".to_string()));
        assert!(reg.get_connected("ssh-a").is_none());

        // 2. If closeSession arrives before openSshSession starts, tombstone blocks connect.
        assert!(reg.close_session("ssh-early-close").is_none());
        assert!(reg.begin_connect("ssh-early-close").is_none());

        // 3. Normal lifecycle commits and closes cleanly.
        let (attempt_b, tok_b) = reg.begin_connect("ssh-b").expect("should register");
        assert!(reg.finish_connect("ssh-b", attempt_b, "live-b".to_string()));
        assert!(!tok_b.is_cancelled());
        assert_eq!(reg.get_connected("ssh-b").as_deref(), Some("live-b"));
        assert_eq!(reg.close_session("ssh-b").as_deref(), Some("live-b"));
        assert!(reg.get_connected("ssh-b").is_none());
    }
}
