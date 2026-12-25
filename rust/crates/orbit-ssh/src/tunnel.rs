use std::collections::HashMap;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::atomic::{AtomicU16, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use orbit_core::db::{DbError, OrbitDb};
use orbit_core::diagnostics::DiagnosticLog;
use orbit_core::models::{
    CoreEvent, Host, TunnelRule, TunnelRuntimeState, TunnelStatusEvent, TunnelType,
};
use orbit_core::validation::{format_host_port, normalize_ssh_host};
use parking_lot::Mutex;
use russh::client::{self, ChannelOpenHandle};
use russh::{Channel, ChannelOpenFailure, ChannelStream};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{oneshot, Mutex as AsyncMutex, Semaphore};
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

use crate::{
    connect_ssh_session, connect_tcp_dual_stack, ConnectParams, EventSink, LiveSshSession,
    SshError, SshKeepalivePolicy, TrustBroker,
};

const STATS_INTERVAL: Duration = Duration::from_millis(500);
const MAX_CONNECTIONS: usize = 256;
const RELAY_BUF_SIZE: usize = 32 * 1024;
const SOCKS5_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);
const REMOTE_DEST_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| u64::try_from(d.as_millis()).unwrap_or(u64::MAX))
        .unwrap_or(0)
}

pub struct TunnelStats {
    pub active_connections: AtomicU32,
    pub total_connections: AtomicU64,
    pub bytes_up: AtomicU64,
    pub bytes_down: AtomicU64,
    slots: Arc<Semaphore>,
}

impl TunnelStats {
    pub fn new() -> Self {
        Self {
            active_connections: AtomicU32::new(0),
            total_connections: AtomicU64::new(0),
            bytes_up: AtomicU64::new(0),
            bytes_down: AtomicU64::new(0),
            slots: Arc::new(Semaphore::new(MAX_CONNECTIONS)),
        }
    }

    fn counters(&self) -> (u32, u64, u64, u64) {
        (
            self.active_connections.load(Ordering::Relaxed),
            self.total_connections.load(Ordering::Relaxed),
            self.bytes_up.load(Ordering::Relaxed),
            self.bytes_down.load(Ordering::Relaxed),
        )
    }
}

impl Default for TunnelStats {
    fn default() -> Self {
        Self::new()
    }
}

pub struct RemoteForwardTarget {
    pub tunnel_id: String,
    pub bind_address: String,
    pub requested_port: u16,
    pub bound_port: AtomicU16,
    pub dest_host: String,
    pub dest_port: u16,
    pub cancel: CancellationToken,
    pub stats: Arc<TunnelStats>,
    tasks: Mutex<JoinSet<()>>,
}

#[derive(Default)]
pub struct RemoteForwardRouter {
    targets: Mutex<Vec<Arc<RemoteForwardTarget>>>,
}

impl RemoteForwardRouter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register(&self, target: Arc<RemoteForwardTarget>) {
        let mut guard = self.targets.lock();
        guard.retain(|t| t.tunnel_id != target.tunnel_id && !t.cancel.is_cancelled());
        guard.push(target);
    }

    // Only the exact registration may remove a route. A later run may reuse the id.
    pub fn unregister(&self, target: &Arc<RemoteForwardTarget>) {
        self.targets.lock().retain(|t| !Arc::ptr_eq(t, target));
    }

    pub fn clear(&self) {
        let mut guard = self.targets.lock();
        for t in guard.drain(..) {
            t.cancel.cancel();
        }
    }

    pub fn resolve(
        &self,
        connected_address: &str,
        connected_port: u32,
    ) -> Option<Arc<RemoteForwardTarget>> {
        let port = u16::try_from(connected_port).ok()?;
        let guard = self.targets.lock();
        let active: Vec<&Arc<RemoteForwardTarget>> = guard
            .iter()
            .filter(|t| !t.cancel.is_cancelled())
            .filter(|t| {
                let bp = t.bound_port.load(Ordering::Acquire);
                bp == port || (bp == 0 && t.requested_port == port)
            })
            .collect();
        if active.is_empty() {
            return None;
        }
        let norm_conn = normalize_addr_label(connected_address);
        // 1. Exact normalized match
        if let Some(found) = active
            .iter()
            .find(|t| normalize_addr_label(&t.bind_address) == norm_conn)
        {
            return Some(Arc::clone(found));
        }
        // Reject ambiguous matches rather than route a connection to another service.
        let mut matches = active
            .into_iter()
            .filter(|t| addresses_compatible(&t.bind_address, connected_address));
        let first = matches.next()?;
        matches.next().is_none().then(|| Arc::clone(first))
    }

    pub async fn handle_incoming_channel(
        &self,
        channel: Channel<client::Msg>,
        connected_address: &str,
        connected_port: u32,
        reply: ChannelOpenHandle,
    ) {
        let Some(target) = self.resolve(connected_address, connected_port) else {
            reply
                .reject(ChannelOpenFailure::AdministrativelyProhibited)
                .await;
            return;
        };
        let Ok(permit) = target.stats.slots.clone().try_acquire_owned() else {
            reply.reject(ChannelOpenFailure::ResourceShortage).await;
            return;
        };
        reply.accept().await;
        let mut tasks = target.tasks.lock();
        if target.cancel.is_cancelled() {
            return;
        }
        while tasks.try_join_next().is_some() {}
        let dest_host = normalize_ssh_host(&target.dest_host);
        let dest_port = target.dest_port;
        let cancel = target.cancel.clone();
        let stats = target.stats.clone();
        tasks.spawn(async move {
            let _permit = permit;
            let connect_res = tokio::select! {
                biased;
                _ = cancel.cancelled() => return,
                res = tokio::time::timeout(
                    REMOTE_DEST_CONNECT_TIMEOUT,
                    connect_tcp_dual_stack(&dest_host, dest_port),
                ) => res,
            };
            let Ok(Ok(tcp)) = connect_res else {
                let _ = channel.close().await;
                return;
            };
            let _ = tcp.set_nodelay(true);
            relay_tcp_and_ssh(tcp, channel.into_stream(), cancel, stats).await;
        });
    }
}

fn normalize_addr_label(addr: &str) -> String {
    let trimmed = addr.trim().trim_start_matches('[').trim_end_matches(']');
    trimmed.to_ascii_lowercase()
}

fn is_wildcard_addr(norm: &str) -> bool {
    norm.is_empty() || norm == "0.0.0.0" || norm == "::" || norm == "*"
}

fn is_loopback_addr(norm: &str) -> bool {
    norm == "localhost" || norm == "127.0.0.1" || norm == "::1"
}

fn addresses_compatible(a: &str, b: &str) -> bool {
    let na = normalize_addr_label(a);
    let nb = normalize_addr_label(b);
    na == nb
        || is_wildcard_addr(&na)
        || is_wildcard_addr(&nb)
        || (is_loopback_addr(&na) && is_loopback_addr(&nb))
}

struct ActiveConnGuard(Arc<TunnelStats>);

impl Drop for ActiveConnGuard {
    fn drop(&mut self) {
        self.0.active_connections.fetch_sub(1, Ordering::Relaxed);
    }
}

// EOF half-closes the opposite writer. An I/O error must stop both directions.
async fn copy_counted<R, W>(mut reader: R, mut writer: W, count: &AtomicU64) -> std::io::Result<()>
where
    R: tokio::io::AsyncRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    let mut buf = vec![0u8; RELAY_BUF_SIZE];
    loop {
        let n = reader.read(&mut buf).await?;
        if n == 0 {
            return writer.shutdown().await;
        }
        writer.write_all(&buf[..n]).await?;
        count.fetch_add(n as u64, Ordering::Relaxed);
    }
}

async fn relay_tcp_and_ssh(
    tcp: TcpStream,
    ssh: ChannelStream<client::Msg>,
    cancel: CancellationToken,
    stats: Arc<TunnelStats>,
) {
    stats.active_connections.fetch_add(1, Ordering::Relaxed);
    stats.total_connections.fetch_add(1, Ordering::Relaxed);
    let _guard = ActiveConnGuard(stats.clone());
    let (tcp_read, tcp_write) = tcp.into_split();
    let (ssh_read, ssh_write) = tokio::io::split(ssh);
    tokio::select! {
        biased;
        _ = cancel.cancelled() => {}
        _ = async {
            tokio::try_join!(
                copy_counted(tcp_read, ssh_write, &stats.bytes_up),
                copy_counted(ssh_read, tcp_write, &stats.bytes_down)
            )
        } => {}
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Socks5Error {
    Io(String),
    Protocol(String),
    UnsupportedCommand(u8),
    UnsupportedAddressType(u8),
}

/// Parses an RFC 1928 SOCKS5 no-auth greeting + CONNECT request from `stream`,
/// returning `(target_host, target_port)` ready to open a `direct-tcpip` channel.
pub async fn read_socks5_connect_request<S>(stream: &mut S) -> Result<(String, u16), Socks5Error>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let mut greeting = [0u8; 2];
    stream
        .read_exact(&mut greeting)
        .await
        .map_err(|e| Socks5Error::Io(e.to_string()))?;
    if greeting[0] != 0x05 {
        return Err(Socks5Error::Protocol(format!(
            "unsupported SOCKS version: {}",
            greeting[0]
        )));
    }
    let nmethods = greeting[1] as usize;
    let mut methods = vec![0u8; nmethods];
    stream
        .read_exact(&mut methods)
        .await
        .map_err(|e| Socks5Error::Io(e.to_string()))?;

    if !methods.contains(&0x00) {
        let _ = stream.write_all(&[0x05, 0xFF]).await;
        return Err(Socks5Error::Protocol(
            "client does not accept no-auth".into(),
        ));
    }
    stream
        .write_all(&[0x05, 0x00])
        .await
        .map_err(|e| Socks5Error::Io(e.to_string()))?;

    let mut req_head = [0u8; 4];
    stream
        .read_exact(&mut req_head)
        .await
        .map_err(|e| Socks5Error::Io(e.to_string()))?;
    if req_head[0] != 0x05 || req_head[2] != 0 {
        return Err(Socks5Error::Protocol(
            "invalid SOCKS5 request version".into(),
        ));
    }
    if req_head[1] != 0x01 {
        let _ = write_socks5_reply(stream, 0x07).await;
        return Err(Socks5Error::UnsupportedCommand(req_head[1]));
    }

    let host = match req_head[3] {
        0x01 => {
            let mut octets = [0u8; 4];
            stream
                .read_exact(&mut octets)
                .await
                .map_err(|e| Socks5Error::Io(e.to_string()))?;
            Ipv4Addr::from(octets).to_string()
        }
        0x03 => {
            let mut len_buf = [0u8; 1];
            stream
                .read_exact(&mut len_buf)
                .await
                .map_err(|e| Socks5Error::Io(e.to_string()))?;
            let len = len_buf[0] as usize;
            if len == 0 {
                let _ = write_socks5_reply(stream, 0x04).await;
                return Err(Socks5Error::Protocol("empty SOCKS5 domain".into()));
            }
            let mut domain = vec![0u8; len];
            stream
                .read_exact(&mut domain)
                .await
                .map_err(|e| Socks5Error::Io(e.to_string()))?;
            String::from_utf8(domain).map_err(|_| {
                Socks5Error::Protocol("invalid UTF-8 domain in SOCKS5 request".into())
            })?
        }
        0x04 => {
            let mut octets = [0u8; 16];
            stream
                .read_exact(&mut octets)
                .await
                .map_err(|e| Socks5Error::Io(e.to_string()))?;
            Ipv6Addr::from(octets).to_string()
        }
        other => {
            let _ = write_socks5_reply(stream, 0x08).await;
            return Err(Socks5Error::UnsupportedAddressType(other));
        }
    };

    let mut port_buf = [0u8; 2];
    stream
        .read_exact(&mut port_buf)
        .await
        .map_err(|e| Socks5Error::Io(e.to_string()))?;
    let port = u16::from_be_bytes(port_buf);
    if port == 0 {
        let _ = write_socks5_reply(stream, 0x04).await;
        return Err(Socks5Error::Protocol("target port cannot be 0".into()));
    }
    Ok((host, port))
}

async fn write_socks5_reply<S>(stream: &mut S, rep: u8) -> std::io::Result<()>
where
    S: tokio::io::AsyncWrite + Unpin,
{
    stream
        .write_all(&[0x05, rep, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
        .await
}

#[derive(Debug, Clone)]
pub struct TunnelSpec {
    pub id: String,
    pub name: String,
    pub host_id: Option<String>,
    pub tunnel_type: TunnelType,
    pub listen_host: String,
    pub listen_port: u16,
    pub dest_host: String,
    pub dest_port: u16,
    pub auto_reconnect: bool,
    pub ephemeral: bool,
}

impl TunnelSpec {
    pub fn from_rule(rule: &TunnelRule) -> Self {
        Self {
            id: rule.id.clone(),
            name: rule.name.clone(),
            host_id: if rule.host_id.is_empty() {
                None
            } else {
                Some(rule.host_id.clone())
            },
            tunnel_type: rule.tunnel_type,
            listen_host: if rule.listen_host.trim().is_empty() {
                "127.0.0.1".to_string()
            } else {
                rule.listen_host.clone()
            },
            listen_port: rule.listen_port,
            dest_host: rule.dest_host.clone(),
            dest_port: rule.dest_port,
            auto_reconnect: rule.auto_reconnect,
            ephemeral: false,
        }
    }
}

struct EntryRuntime {
    state: TunnelRuntimeState,
    message: Option<String>,
    reason: Option<String>,
    started_at_ms: Option<u64>,
    revision: u64,
    name: String,
    auto_reconnect: bool,
    session: Weak<LiveSshSession>,
    cleanup_warning: Option<String>,
}

struct LiveTunnelEntry {
    run_id: u64,
    spec: TunnelSpec,
    original_host: Option<Host>,
    ssh_session_id: Option<String>,
    shared: bool,
    bound_port: AtomicU16,
    stats: Arc<TunnelStats>,
    cancel: CancellationToken,
    finished: CancellationToken,
    runtime: Mutex<EntryRuntime>,
    events: EventSink,
}

impl LiveTunnelEntry {
    fn snapshot(&self) -> TunnelStatusEvent {
        self.snapshot_locked(&self.runtime.lock())
    }

    fn snapshot_locked(&self, rt: &EntryRuntime) -> TunnelStatusEvent {
        let (active_connections, total_connections, bytes_up, bytes_down) = self.stats.counters();
        TunnelStatusEvent {
            run_id: self.run_id,
            revision: rt.revision,
            shared: self.shared,
            tunnel_id: self.spec.id.clone(),
            host_id: self.spec.host_id.clone(),
            ssh_session_id: self.ssh_session_id.clone(),
            name: rt.name.clone(),
            tunnel_type: self.spec.tunnel_type,
            listen_host: self.spec.listen_host.clone(),
            listen_port: self.spec.listen_port,
            bound_port: self.bound_port.load(Ordering::Acquire),
            dest_host: self.spec.dest_host.clone(),
            dest_port: self.spec.dest_port,
            ephemeral: self.spec.ephemeral,
            state: rt.state,
            message: rt.message.clone(),
            reason: rt.reason.clone(),
            active_connections,
            total_connections,
            bytes_up,
            bytes_down,
            started_at_ms: rt.started_at_ms,
        }
    }

    fn publish(&self, mut rt: parking_lot::MutexGuard<'_, EntryRuntime>) -> TunnelStatusEvent {
        rt.revision += 1;
        let status = self.snapshot_locked(&rt);
        drop(rt);
        (self.events)(CoreEvent::TunnelStatus {
            status: status.clone(),
        });
        status
    }

    fn emit(&self) -> TunnelStatusEvent {
        self.publish(self.runtime.lock())
    }

    fn set_state(
        &self,
        state: TunnelRuntimeState,
        message: Option<String>,
        reason: Option<&str>,
    ) -> TunnelStatusEvent {
        let mut rt = self.runtime.lock();
        if (rt.state == TunnelRuntimeState::Stopping || self.cancel.is_cancelled())
            && state != TunnelRuntimeState::Stopped
        {
            return self.snapshot_locked(&rt);
        }
        rt.state = state;
        rt.message = message;
        rt.reason = reason.map(str::to_owned);
        if state == TunnelRuntimeState::Running {
            rt.started_at_ms = Some(now_unix_ms());
        } else {
            rt.started_at_ms = None;
            self.bound_port.store(0, Ordering::Release);
        }
        if state == TunnelRuntimeState::Stopped && rt.cleanup_warning.is_some() {
            rt.message = rt.cleanup_warning.take();
            rt.reason = Some("remote-unbind-unconfirmed".into());
        }
        self.publish(rt)
    }

    fn request_stop(&self) {
        let mut rt = self.runtime.lock();
        if self.cancel.is_cancelled() || rt.state == TunnelRuntimeState::Stopping {
            return;
        }
        if !matches!(
            rt.state,
            TunnelRuntimeState::Stopped | TunnelRuntimeState::Error
        ) {
            rt.state = TunnelRuntimeState::Stopping;
            rt.message = None;
            rt.reason = None;
            self.publish(rt);
        }
        self.cancel.cancel();
    }

    fn matches_rule(&self, rule: &TunnelRule) -> bool {
        let old = &self.spec;
        let new = TunnelSpec::from_rule(rule);
        old.host_id == new.host_id
            && old.tunnel_type == new.tunnel_type
            && old.listen_host == new.listen_host
            && old.listen_port == new.listen_port
            && old.dest_host == new.dest_host
            && old.dest_port == new.dest_port
    }

    fn update_rule(&self, rule: &TunnelRule) -> bool {
        if !self.matches_rule(rule) {
            return false;
        }
        let mut rt = self.runtime.lock();
        rt.name.clone_from(&rule.name);
        rt.auto_reconnect = rule.auto_reconnect;
        rule.auto_reconnect || rt.state != TunnelRuntimeState::Reconnecting
    }
}

// A slot serializes handshakes for one saved identity. Only live leases own
// the transport. No password or SSH connection is retained by the pool itself.
type PoolSlot = AsyncMutex<Weak<Transport>>;

struct Transport {
    ssh: Arc<LiveSshSession>,
    _slot: Option<Arc<PoolSlot>>,
}

impl Transport {
    async fn release(self: Arc<Self>) {
        if let Some(last) = Arc::into_inner(self) {
            last.ssh.close().await;
        }
    }
}

#[derive(PartialEq, Eq, Hash)]
struct PoolKey {
    host_id: String,
    address: String,
    port: u16,
    username: String,
    auth: &'static str,
    host_revision: String,
    keepalive: SshKeepalivePolicy,
}

struct Standalone {
    original: Host,
    password_override: Option<String>,
    db: Arc<OrbitDb>,
    trust: Arc<TrustBroker>,
}

enum Source {
    Terminal(Arc<LiveSshSession>),
    Background(Box<Standalone>),
}

fn config_error(err: DbError) -> SshError {
    match err {
        DbError::NotFound(_) => SshError::Cancelled,
        other => SshError::Channel(other.to_string()),
    }
}

impl Standalone {
    fn settings(
        &self,
        entry: &LiveTunnelEntry,
        retry: bool,
    ) -> Result<(Host, Option<String>, SshKeepalivePolicy), SshError> {
        let rule = self.db.get_tunnel(&entry.spec.id).map_err(config_error)?;
        if !entry.update_rule(&rule) || (retry && !rule.auto_reconnect) {
            return Err(SshError::Cancelled);
        }
        let host = self.db.get_host(&rule.host_id).map_err(config_error)?;
        if !same_endpoint(&self.original, &host) {
            return Err(SshError::Cancelled);
        }
        let password =
            if self.password_override.is_some() && host.updated_at == self.original.updated_at {
                self.password_override.clone()
            } else {
                self.db
                    .get_host_password(&host.id)
                    .map_err(|e| SshError::AuthFailed(e.to_string()))?
            };
        let prefs = self
            .db
            .load_preferences()
            .map_err(|e| SshError::Channel(e.to_string()))?;
        let policy = SshKeepalivePolicy::from_preferences(host.keepalive, true, &prefs);
        Ok((host, password, policy))
    }
}

fn same_endpoint(a: &Host, b: &Host) -> bool {
    a.id == b.id
        && a.address == b.address
        && a.port == b.port
        && a.username == b.username
        && a.auth == b.auth
}

pub struct TunnelManager {
    entries: Mutex<HashMap<String, Arc<LiveTunnelEntry>>>,
    next_run_id: AtomicU64,
    pool: Mutex<HashMap<PoolKey, Weak<PoolSlot>>>,
}

type StartReply = oneshot::Sender<Result<TunnelStatusEvent, SshError>>;

impl TunnelManager {
    pub fn new() -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
            next_run_id: AtomicU64::new(1),
            pool: Mutex::new(HashMap::new()),
        }
    }

    pub fn list_statuses(&self) -> Vec<TunnelStatusEvent> {
        let mut out: Vec<_> = self.entries.lock().values().map(|e| e.snapshot()).collect();
        out.sort_by(|a, b| {
            a.name
                .cmp(&b.name)
                .then_with(|| a.tunnel_id.cmp(&b.tunnel_id))
        });
        out
    }

    pub fn get_status(&self, tunnel_id: &str) -> Option<TunnelStatusEvent> {
        self.entries.lock().get(tunnel_id).map(|e| e.snapshot())
    }

    fn remove_if_current(&self, entry: &LiveTunnelEntry) {
        let mut guard = self.entries.lock();
        if guard
            .get(&entry.spec.id)
            .is_some_and(|cur| cur.run_id == entry.run_id)
        {
            guard.remove(&entry.spec.id);
        }
    }

    fn pool_slot(&self, host: &Host, keepalive: SshKeepalivePolicy) -> Arc<PoolSlot> {
        let key = PoolKey {
            host_id: host.id.clone(),
            address: host.address.clone(),
            port: host.port,
            username: host.username.clone(),
            auth: host.auth.as_str(),
            host_revision: host.updated_at.clone(),
            keepalive,
        };
        let mut pool = self.pool.lock();
        pool.retain(|_, v| v.strong_count() != 0);
        let weak = pool.entry(key).or_default();
        if let Some(slot) = weak.upgrade() {
            return slot;
        }
        let slot = Arc::new(PoolSlot::default());
        *weak = Arc::downgrade(&slot);
        slot
    }

    async fn acquire(
        &self,
        entry: &LiveTunnelEntry,
        cfg: &Standalone,
        retry: bool,
        diagnostics: &Arc<DiagnosticLog>,
    ) -> Result<Arc<Transport>, SshError> {
        let (host, password, keepalive) = cfg.settings(entry, retry)?;
        let slot = entry.shared.then(|| self.pool_slot(&host, keepalive));
        let mut lock = if let Some(slot) = &slot {
            let lock = tokio::select! {
                biased;
                _ = entry.cancel.cancelled() => return Err(SshError::Cancelled),
                lock = slot.lock() => lock,
            };
            if let Some(live) = lock.upgrade().filter(|t| !t.ssh.is_closed()) {
                return Ok(live);
            }
            Some(lock)
        } else {
            None
        };

        // Cancellation belongs to the handshake only. Once acquired, stopping
        // the first tunnel must not disconnect other users of this transport.
        let cancel = CancellationToken::new();
        let sid = format!("tunnel-ssh-{}-{}", entry.run_id, Uuid::new_v4());
        let connect = connect_ssh_session(
            ConnectParams {
                session_id: Some(sid.clone()),
                host,
                password,
                mode: "tunnel".into(),
                terminal_adapter: None,
                terminal_session: None,
                startup_command: None,
                cols: 80,
                rows: 24,
                appearance: orbit_vt::themes::TerminalAppearance::from_theme("orbit-vivid"),
                frame_rate: 60,
                keepalive,
                cancel: Some(cancel.clone()),
            },
            cfg.db.clone(),
            cfg.trust.clone(),
            entry.events.clone(),
            diagnostics.clone(),
        );
        tokio::pin!(connect);
        let ssh = tokio::select! {
            biased;
            _ = entry.cancel.cancelled() => {
                cancel.cancel();
                if let Ok(ssh) = connect.await { ssh.close().await; }
                crate::emit_state(&entry.events, &sid, orbit_core::models::SessionState::Exited, None, None, None);
                return Err(SshError::Cancelled);
            }
            result = &mut connect => result?,
        };
        let transport = Arc::new(Transport {
            ssh,
            _slot: slot.clone(),
        });
        if let Some(lock) = &mut lock {
            **lock = Arc::downgrade(&transport);
        }
        Ok(transport)
    }

    pub async fn start_multiplexed(
        self: &Arc<Self>,
        spec: TunnelSpec,
        ssh_session_id: String,
        session: Arc<LiveSshSession>,
        events: EventSink,
        diagnostics: Arc<DiagnosticLog>,
    ) -> Result<TunnelStatusEvent, SshError> {
        if session.is_closed() {
            return Err(SshError::Channel(
                "目标 SSH 会话已断开，无法建立隧道".into(),
            ));
        }
        if ssh_session_id != session.info.id || spec.host_id != session.info.host_id {
            return Err(SshError::Channel(
                "隧道规则与当前 SSH 会话的主机不一致".into(),
            ));
        }
        self.start(spec, Source::Terminal(session), false, events, diagnostics)
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn start_standalone(
        self: &Arc<Self>,
        spec: TunnelSpec,
        host: Host,
        password_override: Option<String>,
        share: bool,
        db: Arc<OrbitDb>,
        trust: Arc<TrustBroker>,
        events: EventSink,
        diagnostics: Arc<DiagnosticLog>,
    ) -> Result<TunnelStatusEvent, SshError> {
        let shared = share && password_override.is_none();
        let cfg = Standalone {
            original: host,
            password_override,
            db,
            trust,
        };
        self.start(
            spec,
            Source::Background(Box::new(cfg)),
            shared,
            events,
            diagnostics,
        )
        .await
    }

    async fn start(
        self: &Arc<Self>,
        spec: TunnelSpec,
        source: Source,
        shared: bool,
        events: EventSink,
        diagnostics: Arc<DiagnosticLog>,
    ) -> Result<TunnelStatusEvent, SshError> {
        let ssh_session_id = match &source {
            Source::Terminal(s) => Some(s.info.id.clone()),
            Source::Background(_) => None,
        };
        let (entry, previous) = {
            let mut entries = self.entries.lock();
            let entry = Arc::new(LiveTunnelEntry {
                run_id: self.next_run_id.fetch_add(1, Ordering::Relaxed),
                runtime: Mutex::new(EntryRuntime {
                    state: TunnelRuntimeState::Starting,
                    message: None,
                    reason: None,
                    started_at_ms: None,
                    revision: 0,
                    name: spec.name.clone(),
                    auto_reconnect: spec.auto_reconnect,
                    session: Weak::new(),
                    cleanup_warning: None,
                }),
                spec,
                original_host: match &source {
                    Source::Background(cfg) => Some(cfg.original.clone()),
                    Source::Terminal(_) => None,
                },
                shared,
                ssh_session_id,
                bound_port: AtomicU16::new(0),
                stats: Arc::new(TunnelStats::new()),
                cancel: CancellationToken::new(),
                finished: CancellationToken::new(),
                events,
            });
            let previous = entries.insert(entry.spec.id.clone(), entry.clone());
            (entry, previous)
        };
        if let Some(prev) = &previous {
            prev.request_stop();
        }
        entry.emit();
        let (tx, rx) = oneshot::channel();
        let manager = self.clone();
        tokio::spawn(async move {
            // Completion is broadcast to all concurrent stop/restart callers.
            let _finished = entry.finished.clone().drop_guard();
            if let Some(prev) = previous {
                prev.finished.cancelled().await;
            }
            let mut reply = Some(tx);
            let result = manager
                .supervise(&entry, &source, &diagnostics, &mut reply)
                .await;
            let err = if entry.cancel.is_cancelled() || matches!(result, Err(SshError::Cancelled)) {
                entry.set_state(TunnelRuntimeState::Stopped, None, None);
                SshError::Cancelled
            } else if let Err(err) = result {
                let reason = match err {
                    SshError::AuthFailed(_) => Some("auth-failed"),
                    SshError::HostKeyRejected(_) => Some("host-key-rejected"),
                    _ => None,
                };
                entry.set_state(TunnelRuntimeState::Error, Some(err.to_string()), reason);
                err
            } else {
                entry.set_state(
                    TunnelRuntimeState::Stopped,
                    Some("关联的 SSH 会话已关闭".into()),
                    Some("session-closed"),
                );
                SshError::Cancelled
            };
            if entry.spec.ephemeral {
                manager.remove_if_current(&entry);
            }
            if let Some(tx) = reply {
                let _ = tx.send(Err(err));
            }
        });
        rx.await.unwrap_or(Err(SshError::Cancelled))
    }

    async fn supervise(
        &self,
        entry: &Arc<LiveTunnelEntry>,
        source: &Source,
        diagnostics: &Arc<DiagnosticLog>,
        reply: &mut Option<StartReply>,
    ) -> Result<(), SshError> {
        let mut backoff = 2u64;
        let mut retry = false;
        loop {
            if entry.cancel.is_cancelled() {
                return Err(SshError::Cancelled);
            }
            let result = match source {
                Source::Terminal(session) => {
                    return self.serve(entry, session, diagnostics, reply).await;
                }
                Source::Background(cfg) => match self.acquire(entry, cfg, retry, diagnostics).await
                {
                    Ok(lease) => {
                        let result = self.serve(entry, &lease.ssh, diagnostics, reply).await;
                        lease.release().await;
                        result
                    }
                    Err(e) => Err(e),
                },
            };
            if entry.cancel.is_cancelled() {
                return Err(SshError::Cancelled);
            }
            let err = match result {
                Ok(()) => {
                    backoff = 2;
                    SshError::Connect("SSH 隧道连接已断开".into())
                }
                Err(err) => err,
            };
            if !entry.runtime.lock().auto_reconnect || !matches!(err, SshError::Connect(_)) {
                return Err(err);
            }
            diagnostics.write("tunnel", &format!("[{}] {err}", entry.spec.id));
            let jitter = (Uuid::new_v4().as_u128() % (backoff * 250) as u128) as u64;
            let delay = Duration::from_millis(backoff * 1000 - jitter);
            let status = entry.set_state(
                TunnelRuntimeState::Reconnecting,
                Some(format!(
                    "{err}，约 {} 秒后重试",
                    delay.as_secs_f32().ceil() as u64
                )),
                None,
            );
            if let Some(tx) = reply.take() {
                let _ = tx.send(Ok(status));
            }
            tokio::select! {
                biased;
                _ = entry.cancel.cancelled() => return Err(SshError::Cancelled),
                _ = tokio::time::sleep(delay) => {}
            }
            retry = true;
            backoff = (backoff * 2).min(30);
        }
    }

    async fn serve(
        &self,
        entry: &Arc<LiveTunnelEntry>,
        session: &Arc<LiveSshSession>,
        diagnostics: &Arc<DiagnosticLog>,
        reply: &mut Option<StartReply>,
    ) -> Result<(), SshError> {
        if entry.cancel.is_cancelled() {
            return Err(SshError::Cancelled);
        }
        if session.is_closed() {
            return Err(SshError::Connect("SSH 会话已关闭".into()));
        }
        entry.runtime.lock().session = Arc::downgrade(session);
        let bound = match bind_tunnel_on_session(entry, session, diagnostics).await {
            Ok(bound) => bound,
            Err(_) if session.is_closed() => {
                return Err(SshError::Connect("SSH 会话已关闭".into()))
            }
            Err(err) => return Err(err),
        };
        if !entry.cancel.is_cancelled() && !session.is_closed() {
            let status = entry.set_state(TunnelRuntimeState::Running, None, None);
            if let Some(tx) = reply.take() {
                let _ = tx.send(Ok(status));
            }
        }
        let run = run_bound_tunnel(entry, session, bound, diagnostics);
        tokio::pin!(run);
        let mut tick = tokio::time::interval(STATS_INTERVAL);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut last = entry.stats.counters();
        loop {
            tokio::select! {
                biased;
                _ = &mut run => break,
                _ = tick.tick() => {
                    let next = entry.stats.counters();
                    if next != last && !entry.cancel.is_cancelled() {
                        entry.emit();
                        last = next;
                    }
                }
            }
        }
        entry.runtime.lock().session = Weak::new();
        Ok(())
    }

    async fn finish_stop(&self, entry: &LiveTunnelEntry) -> TunnelStatusEvent {
        entry.finished.cancelled().await;
        if entry.runtime.lock().state == TunnelRuntimeState::Stopped {
            entry.snapshot()
        } else {
            entry.set_state(TunnelRuntimeState::Stopped, None, None)
        }
    }

    pub async fn stop_tunnel(&self, id: &str) -> Option<TunnelStatusEvent> {
        let entry = self.entries.lock().get(id)?.clone();
        entry.request_stop();
        Some(self.finish_stop(&entry).await)
    }

    pub async fn remove_tunnel(&self, id: &str) {
        let entry = self.entries.lock().get(id).cloned();
        if let Some(entry) = entry {
            entry.request_stop();
            self.finish_stop(&entry).await;
            self.remove_if_current(&entry);
        }
    }

    async fn stop_matching(&self, predicate: impl Fn(&LiveTunnelEntry) -> bool) -> usize {
        let entries: Vec<_> = self
            .entries
            .lock()
            .values()
            .filter(|e| predicate(e) && e.runtime.lock().state != TunnelRuntimeState::Stopped)
            .cloned()
            .collect();
        for e in &entries {
            e.request_stop();
        }
        for e in &entries {
            self.finish_stop(e).await;
        }
        entries.len()
    }

    pub async fn stop_tunnels_for_session(&self, id: &str) -> usize {
        self.stop_matching(|e| e.ssh_session_id.as_deref() == Some(id))
            .await
    }

    pub async fn stop_tunnels_for_host(&self, id: &str) -> usize {
        self.stop_matching(|e| e.spec.host_id.as_deref() == Some(id))
            .await
    }

    pub fn apply_keepalive_preferences(&self, prefs: &orbit_core::models::AppPreferences) {
        for entry in self.entries.lock().values() {
            if entry.ssh_session_id.is_none() {
                if let Some(ssh) = entry.runtime.lock().session.upgrade() {
                    ssh.apply_keepalive_preferences(prefs);
                }
            }
        }
    }

    pub async fn stop_all(&self) -> usize {
        self.stop_matching(|_| true).await
    }

    // Used after local edits and committed sync changes. Never start a tunnel
    // merely because its rule arrived from another device.
    pub async fn reconcile(&self, db: &OrbitDb) -> Result<(), orbit_core::db::DbError> {
        let entries: Vec<_> = self.entries.lock().values().cloned().collect();
        if entries.is_empty() {
            return Ok(());
        }
        let rules: HashMap<_, _> = db
            .list_tunnels()?
            .into_iter()
            .map(|r| (r.id.clone(), r))
            .collect();
        let hosts: HashMap<_, _> = db
            .list_hosts()?
            .into_iter()
            .map(|h| (h.id.clone(), h))
            .collect();
        let prefs = db.load_preferences()?;
        let mut stale = Vec::new();
        for entry in entries {
            let host = entry.spec.host_id.as_ref().and_then(|id| hosts.get(id));
            let rule = rules.get(&entry.spec.id);
            let session = entry.runtime.lock().session.upgrade();
            let identity_matches = entry
                .original_host
                .as_ref()
                .is_none_or(|original| host.is_some_and(|host| same_endpoint(original, host)));
            let matches = identity_matches
                && match (host, session) {
                    (Some(host), Some(session)) => {
                        session.update_host_keepalive(host.keepalive, &prefs);
                        session.info.address == host.address
                            && session.info.port == host.port
                            && session.info.username == host.username
                    }
                    (None, _) => entry.spec.host_id.is_none(),
                    _ => true,
                };
            if !matches || (!entry.spec.ephemeral && !rule.is_some_and(|r| entry.update_rule(r))) {
                entry.request_stop();
                stale.push((entry, rule.is_none()));
            }
        }
        for (entry, removed) in stale {
            self.finish_stop(&entry).await;
            if removed {
                self.remove_if_current(&entry);
            }
        }
        Ok(())
    }
}

impl Default for TunnelManager {
    fn default() -> Self {
        Self::new()
    }
}

enum BoundTunnel {
    Listener(TcpListener),
    Remote {
        effective_port: u16,
        target: Arc<RemoteForwardTarget>,
    },
}

async fn bind_tunnel_on_session(
    entry: &LiveTunnelEntry,
    session: &LiveSshSession,
    diagnostics: &DiagnosticLog,
) -> Result<BoundTunnel, SshError> {
    let spec = &entry.spec;
    let listen_host = normalize_ssh_host(&spec.listen_host);
    let dest_host = normalize_ssh_host(&spec.dest_host);
    let (bound, port) = if spec.tunnel_type == TunnelType::Remote {
        let target = Arc::new(RemoteForwardTarget {
            tunnel_id: spec.id.clone(),
            bind_address: listen_host.clone(),
            requested_port: spec.listen_port,
            bound_port: AtomicU16::new(spec.listen_port),
            dest_host,
            dest_port: spec.dest_port,
            cancel: entry.cancel.child_token(),
            stats: entry.stats.clone(),
            tasks: Mutex::new(JoinSet::new()),
        });
        // A remote request may already be on the wire. Wait for its reply so
        // cancellation can unbind the actual port, including a server-assigned one.
        let effective_port = session
            .request_remote_forward(&listen_host, spec.listen_port, target.clone())
            .await?;
        (
            BoundTunnel::Remote {
                effective_port,
                target,
            },
            effective_port,
        )
    } else {
        let listener = tokio::select! {
            biased;
            _ = entry.cancel.cancelled() => return Err(SshError::Cancelled),
            result = TcpListener::bind((listen_host.as_str(), spec.listen_port)) => result,
        }
        .map_err(|e| {
            SshError::Channel(format!(
                "本地端口 {} 监听失败: {e}",
                format_host_port(&listen_host, spec.listen_port)
            ))
        })?;
        let port = listener
            .local_addr()
            .map_err(|e| SshError::Channel(e.to_string()))?
            .port();
        (BoundTunnel::Listener(listener), port)
    };
    entry.bound_port.store(port, Ordering::Release);
    diagnostics.write(
        "tunnel",
        &format!(
            "[{}] bound {} {}",
            spec.id,
            spec.tunnel_type.as_str(),
            format_host_port(&listen_host, port)
        ),
    );
    Ok(bound)
}

async fn run_bound_tunnel(
    entry: &Arc<LiveTunnelEntry>,
    session: &Arc<LiveSshSession>,
    bound: BoundTunnel,
    diagnostics: &Arc<DiagnosticLog>,
) {
    let closed = session.closed_token();
    match bound {
        BoundTunnel::Listener(listener) => {
            let mut tasks = JoinSet::new();
            loop {
                tokio::select! {
                    biased;
                    _ = entry.cancel.cancelled() => break,
                    _ = closed.cancelled() => break,
                    _ = tasks.join_next(), if !tasks.is_empty() => {}
                    accepted = listener.accept() => {
                        let (tcp, peer) = match accepted {
                            Ok(pair) => pair,
                            Err(err) => {
                                diagnostics.write("tunnel", &format!("[{}] accept error: {err}", entry.spec.id));
                                tokio::time::sleep(Duration::from_millis(50)).await;
                                continue;
                            }
                        };
                        let Ok(permit) = entry.stats.slots.clone().try_acquire_owned() else { continue; };
                        let entry = entry.clone();
                        let session = session.clone();
                        let diagnostics = diagnostics.clone();
                        tasks.spawn(async move {
                            let _permit = permit;
                            forward_client(tcp, peer, &entry, &session, &diagnostics).await;
                        });
                    }
                }
            }
            drop(listener);
            tasks.shutdown().await;
        }
        BoundTunnel::Remote {
            effective_port,
            target,
        } => {
            tokio::select! {
                _ = entry.cancel.cancelled() => {}
                _ = closed.cancelled() => {}
            }
            target.cancel.cancel();
            let mut tasks = std::mem::take(&mut *target.tasks.lock());
            tasks.shutdown().await;
            if !session
                .cancel_remote_forward(&target, &target.bind_address, effective_port)
                .await
            {
                let message = format!(
                    "本地转发已停止，远端未确认释放 {}:{}，请检查远端监听状态",
                    target.bind_address, effective_port
                );
                diagnostics.write("tunnel", &format!("[{}] {message}", entry.spec.id));
                entry.runtime.lock().cleanup_warning = Some(message);
            }
        }
    }
}

async fn forward_client(
    mut tcp: TcpStream,
    peer: SocketAddr,
    entry: &LiveTunnelEntry,
    session: &LiveSshSession,
    diagnostics: &DiagnosticLog,
) {
    let _ = tcp.set_nodelay(true);
    let spec = &entry.spec;
    let dynamic = spec.tunnel_type == TunnelType::Dynamic;
    let (host, port) = if dynamic {
        match tokio::time::timeout(
            SOCKS5_HANDSHAKE_TIMEOUT,
            read_socks5_connect_request(&mut tcp),
        )
        .await
        {
            Ok(Ok(dest)) => dest,
            _ => return,
        }
    } else {
        (normalize_ssh_host(&spec.dest_host), spec.dest_port)
    };
    let stream = match session
        .open_direct_tcpip(&host, port, &peer.ip().to_string(), peer.port())
        .await
    {
        Ok(stream) => stream,
        Err(err) => {
            if dynamic {
                let _ = write_socks5_reply(&mut tcp, 0x05).await;
            }
            diagnostics.write(
                "tunnel",
                &format!("[{}] direct-tcpip failed: {err}", spec.id),
            );
            return;
        }
    };
    if dynamic && write_socks5_reply(&mut tcp, 0x00).await.is_err() {
        return;
    }
    relay_tcp_and_ssh(tcp, stream, entry.cancel.clone(), entry.stats.clone()).await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn socks5_parses_ipv4_domain_and_ipv6_connect_requests() {
        // 1. Domain name request
        {
            let (mut client, mut server) = tokio::io::duplex(256);
            let client_task = tokio::spawn(async move {
                // greeting: VER=5, NMETHODS=1, NO_AUTH=0
                client.write_all(&[0x05, 0x01, 0x00]).await.unwrap();
                let mut reply = [0u8; 2];
                client.read_exact(&mut reply).await.unwrap();
                assert_eq!(reply, [0x05, 0x00]);
                // CONNECT to example.com:443
                let domain = b"example.com";
                let mut req = vec![0x05, 0x01, 0x00, 0x03, domain.len() as u8];
                req.extend_from_slice(domain);
                req.extend_from_slice(&443u16.to_be_bytes());
                client.write_all(&req).await.unwrap();
            });
            let (host, port) = read_socks5_connect_request(&mut server).await.unwrap();
            assert_eq!(host, "example.com");
            assert_eq!(port, 443);
            client_task.await.unwrap();
        }

        // 2. IPv4 request
        {
            let (mut client, mut server) = tokio::io::duplex(256);
            let client_task = tokio::spawn(async move {
                client.write_all(&[0x05, 0x01, 0x00]).await.unwrap();
                let mut reply = [0u8; 2];
                client.read_exact(&mut reply).await.unwrap();
                let mut req = vec![0x05, 0x01, 0x00, 0x01, 10, 0, 2, 15];
                req.extend_from_slice(&5432u16.to_be_bytes());
                client.write_all(&req).await.unwrap();
            });
            let (host, port) = read_socks5_connect_request(&mut server).await.unwrap();
            assert_eq!(host, "10.0.2.15");
            assert_eq!(port, 5432);
            client_task.await.unwrap();
        }

        // 3. IPv6 request
        {
            let (mut client, mut server) = tokio::io::duplex(256);
            let client_task = tokio::spawn(async move {
                client.write_all(&[0x05, 0x01, 0x00]).await.unwrap();
                let mut reply = [0u8; 2];
                client.read_exact(&mut reply).await.unwrap();
                let mut req = vec![0x05, 0x01, 0x00, 0x04];
                req.extend_from_slice(&Ipv6Addr::LOCALHOST.octets());
                req.extend_from_slice(&8080u16.to_be_bytes());
                client.write_all(&req).await.unwrap();
            });
            let (host, port) = read_socks5_connect_request(&mut server).await.unwrap();
            assert_eq!(host, "::1");
            assert_eq!(port, 8080);
            client_task.await.unwrap();
        }

        // 4. Rejects unsupported command (UDP ASSOCIATE 0x03)
        {
            let (mut client, mut server) = tokio::io::duplex(256);
            let client_task = tokio::spawn(async move {
                client.write_all(&[0x05, 0x01, 0x00]).await.unwrap();
                let mut reply = [0u8; 2];
                client.read_exact(&mut reply).await.unwrap();
                client
                    .write_all(&[0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                    .await
                    .unwrap();
                let mut resp = [0u8; 10];
                client.read_exact(&mut resp).await.unwrap();
                assert_eq!(resp[1], 0x07);
            });
            let err = read_socks5_connect_request(&mut server).await.unwrap_err();
            assert_eq!(err, Socks5Error::UnsupportedCommand(0x03));
            client_task.await.unwrap();
        }
    }

    #[test]
    fn remote_forward_router_matches_exact_wildcard_and_loopback() {
        let router = RemoteForwardRouter::new();
        let target = Arc::new(RemoteForwardTarget {
            tunnel_id: "t-remote-1".into(),
            bind_address: "127.0.0.1".into(),
            requested_port: 8080,
            bound_port: AtomicU16::new(8080),
            dest_host: "127.0.0.1".into(),
            dest_port: 3000,
            cancel: CancellationToken::new(),
            stats: Arc::new(TunnelStats::new()),
            tasks: Mutex::new(JoinSet::new()),
        });
        router.register(Arc::clone(&target));

        assert!(router.resolve("127.0.0.1", 8080).is_some());
        assert!(router.resolve("localhost", 8080).is_some());
        assert!(router.resolve("0.0.0.0", 8080).is_some());
        assert!(router.resolve("127.0.0.1", 9999).is_none());
        assert!(router.resolve("192.0.2.1", 8080).is_none());

        target.cancel.cancel();
        assert!(router.resolve("127.0.0.1", 8080).is_none());
        let replacement = Arc::new(RemoteForwardTarget {
            tunnel_id: target.tunnel_id.clone(),
            bind_address: target.bind_address.clone(),
            requested_port: 8080,
            bound_port: AtomicU16::new(8080),
            dest_host: "127.0.0.1".into(),
            dest_port: 3001,
            cancel: CancellationToken::new(),
            stats: Arc::new(TunnelStats::new()),
            tasks: Mutex::new(JoinSet::new()),
        });
        router.register(replacement.clone());
        router.unregister(&target);
        assert!(Arc::ptr_eq(
            &router.resolve("127.0.0.1", 8080).unwrap(),
            &replacement
        ));
    }

    #[tokio::test]
    async fn first_disconnect_retries_and_rule_change_cancels_backoff() {
        use orbit_core::models::{AuthKind, HostInput, TunnelRuleInput};
        use orbit_core::vault::TestVault;
        let dir = std::env::temp_dir().join(format!("orbit-reconnect-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = Arc::new(OrbitDb::open(&dir.join("test.db"), Arc::new(TestVault)).unwrap());
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let host = db
            .save_host(&HostInput {
                id: None,
                name: "Loopback".into(),
                address: "127.0.0.1".into(),
                port: listener.local_addr().unwrap().port(),
                username: "test".into(),
                auth: AuthKind::Password,
                private_key_id: None,
                jump_host_id: None,
                proxy_type: "none".into(),
                proxy_host: String::new(),
                proxy_port: 0,
                proxy_username: String::new(),
                proxy_password: None,
                save_proxy_password: false,
                clear_proxy_password: false,
                keepalive: 0,
                group_id: None,
                group: String::new(),
                notes: String::new(),
                favorite: false,
                password: None,
                save_password: false,
                clear_password: false,
            })
            .unwrap();
        let input = TunnelRuleInput {
            id: None,
            name: "Retry".into(),
            host_id: host.id.clone(),
            group_id: None,
            tunnel_type: TunnelType::Dynamic,
            listen_host: "127.0.0.1".into(),
            listen_port: 1080,
            dest_host: String::new(),
            dest_port: 0,
            dest_server_id: String::new(),
            auto_reconnect: true,
            enabled: false,
            notes: String::new(),
        };
        let rule = db.save_tunnel(&input).unwrap();
        let manager = Arc::new(TunnelManager::new());
        let server = tokio::spawn(async move {
            drop(listener.accept().await.unwrap());
        });
        let started = tokio::time::timeout(
            Duration::from_secs(3),
            manager.start_standalone(
                TunnelSpec::from_rule(&rule),
                host,
                Some("one-off".into()),
                true,
                db.clone(),
                Arc::new(TrustBroker::new()),
                Arc::new(|_| {}),
                Arc::new(DiagnosticLog::new(&dir)),
            ),
        )
        .await
        .unwrap()
        .unwrap();
        server.await.unwrap();
        assert_eq!(started.state, TunnelRuntimeState::Reconnecting);
        assert!(!started.shared);
        db.save_tunnel(&TunnelRuleInput {
            id: Some(rule.id.clone()),
            auto_reconnect: false,
            ..input
        })
        .unwrap();
        tokio::time::timeout(Duration::from_secs(1), manager.reconcile(&db))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            manager.get_status(&rule.id).unwrap().state,
            TunnelRuntimeState::Stopped
        );
        drop(db);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn end_to_end_local_dynamic_and_remote_ssh_tunnels_relay_real_tcp_traffic() {
        use orbit_core::known_hosts::{fingerprint_from_key_bytes, format_host_for_known_hosts};
        use orbit_core::models::AuthKind;
        use orbit_core::vault::TestVault;
        use russh::keys::ssh_key::private::Ed25519Keypair;
        use russh::keys::{PrivateKey, PublicKeyBase64};
        use russh::server::{self, Auth, Handler as ServerHandler, Session};
        use tokio::io::copy_bidirectional;
        use uuid::Uuid;

        struct TestForwardServer {
            remote_listeners: Arc<Mutex<HashMap<u16, CancellationToken>>>,
        }

        impl ServerHandler for TestForwardServer {
            type Error = russh::Error;

            async fn auth_password(
                &mut self,
                user: &str,
                password: &str,
            ) -> Result<Auth, Self::Error> {
                if user == "tester" && password == "secret" {
                    Ok(Auth::Accept)
                } else {
                    Ok(Auth::reject())
                }
            }

            async fn channel_open_direct_tcpip(
                &mut self,
                channel: Channel<server::Msg>,
                host_to_connect: &str,
                port_to_connect: u32,
                _originator_address: &str,
                _originator_port: u32,
                reply: server::ChannelOpenHandle,
                _session: &mut Session,
            ) -> Result<(), Self::Error> {
                let target = format!("{host_to_connect}:{port_to_connect}");
                let Ok(mut tcp) = TcpStream::connect(&target).await else {
                    reply.reject(ChannelOpenFailure::ConnectFailed).await;
                    return Ok(());
                };
                reply.accept().await;
                tokio::spawn(async move {
                    let mut stream = channel.into_stream();
                    let _ = copy_bidirectional(&mut tcp, &mut stream).await;
                });
                Ok(())
            }

            async fn tcpip_forward(
                &mut self,
                address: &str,
                port: &mut u32,
                session: &mut Session,
            ) -> Result<bool, Self::Error> {
                let bind_host = if address.is_empty() {
                    "127.0.0.1"
                } else {
                    address
                };
                let Ok(listener) = TcpListener::bind((bind_host, *port as u16)).await else {
                    return Ok(false);
                };
                let actual_port = listener.local_addr().unwrap().port();
                *port = u32::from(actual_port);
                let cancel = CancellationToken::new();
                self.remote_listeners
                    .lock()
                    .insert(actual_port, cancel.clone());
                let handle = session.handle();
                let connected_addr = bind_host.to_string();
                tokio::spawn(async move {
                    loop {
                        tokio::select! {
                            biased;
                            _ = cancel.cancelled() => break,
                            accepted = listener.accept() => {
                                let Ok((mut tcp, peer)) = accepted else { break };
                                let h = handle.clone();
                                let ca = connected_addr.clone();
                                tokio::spawn(async move {
                                    if let Ok(ch) = h
                                        .channel_open_forwarded_tcpip(
                                            ca,
                                            u32::from(actual_port),
                                            peer.ip().to_string(),
                                            u32::from(peer.port()),
                                        )
                                        .await
                                    {
                                        let mut stream = ch.into_stream();
                                        let _ = copy_bidirectional(&mut tcp, &mut stream).await;
                                    }
                                });
                            }
                        }
                    }
                });
                Ok(true)
            }

            async fn cancel_tcpip_forward(
                &mut self,
                _address: &str,
                port: u32,
                _session: &mut Session,
            ) -> Result<bool, Self::Error> {
                if let Some(tok) = self.remote_listeners.lock().remove(&(port as u16)) {
                    tok.cancel();
                }
                Ok(true)
            }
        }

        // 1. Start local TCP echo server
        let echo_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let echo_port = echo_listener.local_addr().unwrap().port();
        let echo_cancel = CancellationToken::new();
        let echo_cancel_c = echo_cancel.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    biased;
                    _ = echo_cancel_c.cancelled() => break,
                    accepted = echo_listener.accept() => {
                        let Ok((mut sock, _)) = accepted else { break };
                        tokio::spawn(async move {
                            let mut buf = [0u8; 1024];
                            loop {
                                match sock.read(&mut buf).await {
                                    Ok(0) | Err(_) => break,
                                    Ok(n) => {
                                        if sock.write_all(&buf[..n]).await.is_err() {
                                            break;
                                        }
                                    }
                                }
                            }
                        });
                    }
                }
            }
        });

        // 2. Start in-process russh server
        let keypair = Ed25519Keypair::from_seed(&[7u8; 32]);
        let server_key = PrivateKey::from(keypair);
        let pub_bytes = server_key.public_key().public_key_bytes();
        let fingerprint = fingerprint_from_key_bytes(&pub_bytes).unwrap();

        let mut cfg = server::Config::default();
        cfg.inactivity_timeout = None;
        cfg.keys.push(server_key);
        let cfg = Arc::new(cfg);

        let ssh_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let ssh_port = ssh_listener.local_addr().unwrap().port();
        let remote_listeners = Arc::new(Mutex::new(HashMap::new()));
        let rl_clone = Arc::clone(&remote_listeners);
        let accepted = Arc::new(AtomicU32::new(0));
        let server_count = accepted.clone();
        let server_task = tokio::spawn(async move {
            while let Ok((sock, _)) = ssh_listener.accept().await {
                server_count.fetch_add(1, Ordering::Relaxed);
                let handler = TestForwardServer {
                    remote_listeners: rl_clone.clone(),
                };
                let cfg = cfg.clone();
                tokio::spawn(async move {
                    if let Ok(session) = server::run_stream(cfg, sock, handler).await {
                        let _ = session.await;
                    }
                });
            }
        });

        // 3. Setup OrbitDb with trusted host fingerprint
        let dir = std::env::temp_dir().join(format!("orbit_tunnel_e2e_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = Arc::new(OrbitDb::open(&dir.join("orbit.sqlite"), Arc::new(TestVault)).unwrap());
        let host_key = format_host_for_known_hosts("127.0.0.1", ssh_port);
        db.upsert_db_known_host(&host_key, "ssh-ed25519", &fingerprint)
            .unwrap();
        let diagnostics = Arc::new(DiagnosticLog::new(&dir));
        let trust = Arc::new(TrustBroker::new());
        let events: EventSink = Arc::new(|_| {});

        let session = connect_ssh_session(
            ConnectParams {
                session_id: Some("e2e-ssh".into()),
                host: Host {
                    id: "host-e2e".into(),
                    name: "e2e".into(),
                    address: "127.0.0.1".into(),
                    port: ssh_port,
                    username: "tester".into(),
                    auth: AuthKind::Password,
                    private_key_id: None,
                    jump_host_id: None,
                    proxy_type: "none".into(),
                    proxy_host: String::new(),
                    proxy_port: 0,
                    proxy_username: String::new(),
                    has_proxy_password: false,
                    keepalive: 0,
                    group_id: None,
                    group: String::new(),
                    notes: String::new(),
                    favorite: false,
                    has_password: false,
                    last_used_at: None,
                    updated_at: String::new(),
                },
                password: Some("secret".into()),
                mode: "tunnel".into(),
                terminal_adapter: None,
                terminal_session: None,
                startup_command: None,
                cols: 80,
                rows: 24,
                appearance: orbit_vt::themes::TerminalAppearance::from_theme("orbit-vivid"),
                frame_rate: 60,
                keepalive: SshKeepalivePolicy {
                    interval_ms: 0,
                    max_count: 0,
                    max_duration_ms: 0,
                    anti_idle_nul: false,
                },
                cancel: None,
            },
            Arc::clone(&db),
            Arc::clone(&trust),
            Arc::clone(&events),
            Arc::clone(&diagnostics),
        )
        .await
        .unwrap();

        let manager = Arc::new(TunnelManager::new());

        // 4A. Local forward (-L)
        let local_status = manager
            .start_multiplexed(
                TunnelSpec {
                    id: "t-local".into(),
                    name: "Local Echo".into(),
                    host_id: Some("host-e2e".into()),
                    tunnel_type: TunnelType::Local,
                    listen_host: "127.0.0.1".into(),
                    listen_port: 0,
                    dest_host: "127.0.0.1".into(),
                    dest_port: echo_port,
                    auto_reconnect: false,
                    ephemeral: false,
                },
                "e2e-ssh".into(),
                Arc::clone(&session),
                Arc::clone(&events),
                Arc::clone(&diagnostics),
            )
            .await
            .unwrap();
        assert_eq!(local_status.state, TunnelRuntimeState::Running);
        assert!(local_status.bound_port > 0);
        {
            let mut client = TcpStream::connect(("127.0.0.1", local_status.bound_port))
                .await
                .unwrap();
            let payload = b"hello-local-tunnel";
            client.write_all(payload).await.unwrap();
            let mut reply = vec![0u8; payload.len()];
            client.read_exact(&mut reply).await.unwrap();
            assert_eq!(&reply, payload);
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
        let local_after = manager.get_status("t-local").unwrap();
        assert_eq!(local_after.total_connections, 1);
        assert!(local_after.bytes_up >= 18);
        assert!(local_after.bytes_down >= 18);
        manager.stop_tunnel("t-local").await;
        // No yield or sleep between the stop acknowledgement and rebind.
        drop(std::net::TcpListener::bind(("127.0.0.1", local_status.bound_port)).unwrap());
        let mut repeat = manager.entries.lock()["t-local"].spec.clone();
        repeat.listen_port = local_status.bound_port;
        let restart = || {
            manager.start_multiplexed(
                repeat.clone(),
                "e2e-ssh".into(),
                session.clone(),
                events.clone(),
                diagnostics.clone(),
            )
        };
        let (first, last) = tokio::join!(biased; restart(), restart());
        assert!(matches!(first, Err(SshError::Cancelled)));
        let running = last.unwrap();
        assert_eq!(running.bound_port, local_status.bound_port);
        assert_echo(running.bound_port).await;
        let (stop_a, stop_b) = tokio::join!(
            manager.stop_tunnel("t-local"),
            manager.stop_tunnel("t-local")
        );
        assert_eq!(stop_a.unwrap().state, TunnelRuntimeState::Stopped);
        assert_eq!(stop_b.unwrap().state, TunnelRuntimeState::Stopped);
        drop(std::net::TcpListener::bind(("127.0.0.1", local_status.bound_port)).unwrap());
        let mut wrong_host = manager.entries.lock()["t-local"].spec.clone();
        wrong_host.host_id = Some("different-host".into());
        assert!(manager
            .start_multiplexed(
                wrong_host,
                "e2e-ssh".into(),
                session.clone(),
                events.clone(),
                diagnostics.clone()
            )
            .await
            .is_err());

        // 4B. Dynamic SOCKS5 (-D)
        let socks_status = manager
            .start_multiplexed(
                TunnelSpec {
                    id: "t-socks".into(),
                    name: "SOCKS5 Proxy".into(),
                    host_id: Some("host-e2e".into()),
                    tunnel_type: TunnelType::Dynamic,
                    listen_host: "127.0.0.1".into(),
                    listen_port: 0,
                    dest_host: String::new(),
                    dest_port: 0,
                    auto_reconnect: false,
                    ephemeral: false,
                },
                "e2e-ssh".into(),
                Arc::clone(&session),
                Arc::clone(&events),
                Arc::clone(&diagnostics),
            )
            .await
            .unwrap();
        assert_eq!(socks_status.state, TunnelRuntimeState::Running);
        {
            let mut client = TcpStream::connect(("127.0.0.1", socks_status.bound_port))
                .await
                .unwrap();
            client.write_all(&[0x05, 0x01, 0x00]).await.unwrap();
            let mut greeting = [0u8; 2];
            client.read_exact(&mut greeting).await.unwrap();
            assert_eq!(greeting, [0x05, 0x00]);

            let mut req = vec![0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1];
            req.extend_from_slice(&echo_port.to_be_bytes());
            client.write_all(&req).await.unwrap();
            let mut rep = [0u8; 10];
            client.read_exact(&mut rep).await.unwrap();
            assert_eq!(rep[1], 0x00);

            let payload = b"hello-socks5-tunnel";
            client.write_all(payload).await.unwrap();
            let mut reply = vec![0u8; payload.len()];
            client.read_exact(&mut reply).await.unwrap();
            assert_eq!(&reply, payload);
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
        let socks_after = manager.get_status("t-socks").unwrap();
        assert_eq!(socks_after.total_connections, 1);
        assert!(socks_after.bytes_up >= 19);
        assert!(socks_after.bytes_down >= 19);
        // Pending SOCKS greetings must be bounded and cancelled by stop.
        let stats = manager.entries.lock()["t-socks"].stats.clone();
        let held = stats
            .slots
            .clone()
            .acquire_many_owned((MAX_CONNECTIONS - 1) as u32)
            .await
            .unwrap();
        let mut pending = TcpStream::connect(("127.0.0.1", socks_status.bound_port))
            .await
            .unwrap();
        tokio::time::timeout(Duration::from_secs(1), async {
            while stats.slots.available_permits() != 0 {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        let mut extra = TcpStream::connect(("127.0.0.1", socks_status.bound_port))
            .await
            .unwrap();
        async fn assert_closed(client: &mut TcpStream) {
            let read = tokio::time::timeout(Duration::from_secs(1), client.read(&mut [0u8; 1]))
                .await
                .unwrap();
            assert!(matches!(read, Ok(0) | Err(_)));
        }
        assert_closed(&mut extra).await;
        manager.stop_tunnel("t-socks").await;
        drop(held);
        assert_eq!(stats.slots.available_permits(), MAX_CONNECTIONS);
        assert_closed(&mut pending).await;
        drop(std::net::TcpListener::bind(("127.0.0.1", socks_status.bound_port)).unwrap());

        // 4C. Remote forward (-R) with server-assigned port 0
        let remote_status = manager
            .start_multiplexed(
                TunnelSpec {
                    id: "t-remote".into(),
                    name: "Remote Echo".into(),
                    host_id: Some("host-e2e".into()),
                    tunnel_type: TunnelType::Remote,
                    listen_host: "127.0.0.1".into(),
                    listen_port: 0,
                    dest_host: "127.0.0.1".into(),
                    dest_port: echo_port,
                    auto_reconnect: false,
                    ephemeral: false,
                },
                "e2e-ssh".into(),
                Arc::clone(&session),
                Arc::clone(&events),
                Arc::clone(&diagnostics),
            )
            .await
            .unwrap();
        assert_eq!(remote_status.state, TunnelRuntimeState::Running);
        assert!(remote_status.bound_port > 0);
        {
            let mut client = TcpStream::connect(("127.0.0.1", remote_status.bound_port))
                .await
                .unwrap();
            let payload = b"hello-remote-tunnel";
            client.write_all(payload).await.unwrap();
            let mut reply = vec![0u8; payload.len()];
            client.read_exact(&mut reply).await.unwrap();
            assert_eq!(&reply, payload);
        }
        tokio::time::sleep(Duration::from_millis(40)).await;
        let remote_after = manager.get_status("t-remote").unwrap();
        assert_eq!(remote_after.total_connections, 1);
        assert!(remote_after.bytes_up >= 19);
        assert!(remote_after.bytes_down >= 19);
        let remote_spec = manager.entries.lock()["t-remote"].spec.clone();
        manager.stop_tunnel("t-remote").await;
        assert!(!remote_listeners
            .lock()
            .contains_key(&remote_status.bound_port));
        let restarted = manager
            .start_multiplexed(
                remote_spec,
                "e2e-ssh".into(),
                session.clone(),
                events.clone(),
                diagnostics.clone(),
            )
            .await
            .unwrap();
        assert!(restarted.run_id > remote_status.run_id);
        async fn assert_echo(port: u16) {
            tokio::time::timeout(Duration::from_secs(2), async {
                let mut tcp = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
                tcp.write_all(b"ping").await.unwrap();
                let mut buf = [0; 4];
                tcp.read_exact(&mut buf).await.unwrap();
                assert_eq!(&buf, b"ping");
            })
            .await
            .unwrap();
        }
        assert_echo(restarted.bound_port).await;
        manager.stop_tunnel("t-remote").await;

        // Two simultaneous shared starts use one handshake. A dedicated start
        // on the same host remains isolated. Leases outlive the first owner.
        use orbit_core::models::{HostInput, TunnelRuleInput};
        let host_input = HostInput {
            id: Some("host-e2e".into()),
            name: "e2e".into(),
            address: "127.0.0.1".into(),
            port: ssh_port,
            username: "tester".into(),
            auth: AuthKind::Password,
            private_key_id: None,
            jump_host_id: None,
            proxy_type: "none".into(),
            proxy_host: String::new(),
            proxy_port: 0,
            proxy_username: String::new(),
            proxy_password: None,
            save_proxy_password: false,
            clear_proxy_password: false,
            keepalive: 0,
            group_id: None,
            group: String::new(),
            notes: String::new(),
            favorite: false,
            password: Some("secret".into()),
            save_password: true,
            clear_password: false,
        };
        let host = db.save_host(&host_input).unwrap();
        let input = TunnelRuleInput {
            id: None,
            name: "Shared remote".into(),
            host_id: host.id.clone(),
            group_id: None,
            tunnel_type: TunnelType::Remote,
            listen_host: "127.0.0.1".into(),
            listen_port: 0,
            dest_host: "127.0.0.1".into(),
            dest_port: echo_port,
            dest_server_id: String::new(),
            auto_reconnect: true,
            enabled: false,
            notes: String::new(),
        };
        let start = |shared| {
            let rule = db.save_tunnel(&input).unwrap();
            manager.start_standalone(
                TunnelSpec::from_rule(&rule),
                host.clone(),
                None,
                shared,
                db.clone(),
                trust.clone(),
                events.clone(),
                diagnostics.clone(),
            )
        };
        let (a, b) = tokio::join!(start(true), start(true));
        let (a, b) = (a.unwrap(), b.unwrap());
        assert!(a.shared && b.shared);
        assert_eq!(accepted.load(Ordering::Relaxed), 2);
        let isolated = start(false).await.unwrap();
        assert!(!isolated.shared);
        assert_eq!(accepted.load(Ordering::Relaxed), 3);
        manager.stop_tunnel(&a.tunnel_id).await;
        assert_echo(b.bound_port).await;
        let shared_session = manager.entries.lock()[&b.tunnel_id]
            .runtime
            .lock()
            .session
            .upgrade()
            .unwrap();
        shared_session.close().await;
        let restored = tokio::time::timeout(Duration::from_secs(6), async {
            loop {
                let next = manager.get_status(&b.tunnel_id).unwrap();
                if next.state == TunnelRuntimeState::Running
                    && next.started_at_ms != b.started_at_ms
                {
                    break next;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        assert_echo(restored.bound_port).await;
        assert_eq!(accepted.load(Ordering::Relaxed), 4);
        let last = manager.entries.lock()[&b.tunnel_id]
            .runtime
            .lock()
            .session
            .upgrade()
            .unwrap();
        db.delete_tunnel(&b.tunnel_id).unwrap();
        db.save_tunnel(&TunnelRuleInput {
            id: Some(isolated.tunnel_id.clone()),
            auto_reconnect: false,
            ..input.clone()
        })
        .unwrap();
        manager.reconcile(&db).await.unwrap();
        assert!(manager.get_status(&b.tunnel_id).is_none());
        assert!(last.is_closed());
        assert_echo(isolated.bound_port).await;
        assert!(
            !manager.entries.lock()[&isolated.tunnel_id]
                .runtime
                .lock()
                .auto_reconnect
        );
        db.save_tunnel(&TunnelRuleInput {
            id: Some(isolated.tunnel_id.clone()),
            dest_port: 1,
            ..input.clone()
        })
        .unwrap();
        manager.reconcile(&db).await.unwrap();
        assert_eq!(
            manager.get_status(&isolated.tunnel_id).unwrap().state,
            TunnelRuntimeState::Stopped
        );

        let cleared = start(false).await.unwrap();
        db.save_host(&HostInput {
            save_password: false,
            clear_password: true,
            password: None,
            ..host_input
        })
        .unwrap();
        let current = manager.entries.lock()[&cleared.tunnel_id]
            .runtime
            .lock()
            .session
            .upgrade()
            .unwrap();
        current.close().await;
        tokio::time::timeout(Duration::from_secs(6), async {
            loop {
                let status = manager.get_status(&cleared.tunnel_id).unwrap();
                if status.state == TunnelRuntimeState::Error {
                    assert_eq!(status.reason.as_deref(), Some("auth-failed"));
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
        manager.stop_all().await;

        // Cleanup
        session.close().await;
        drop(session);
        drop(db);
        echo_cancel.cancel();
        server_task.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
