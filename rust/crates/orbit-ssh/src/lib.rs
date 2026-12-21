pub mod tunnel;

use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use orbit_core::db::OrbitDb;
use orbit_core::diagnostics::DiagnosticLog;
use orbit_core::known_hosts::{
    append_openssh_known_host, default_openssh_known_hosts_path, fingerprint_from_key_bytes,
    format_host_for_known_hosts, lookup_openssh_known_host,
};
use orbit_core::models::{
    AppPreferences, AuthKind, CoreEvent, Host, HostTrustChallenge, SessionInfo, SessionState,
    SessionStateEvent, MAX_INPUT_BYTES_PER_SEC,
};
use orbit_core::validation::{
    normalize_ssh_host, resolve_effective_keepalive_secs, MAX_KEEPALIVE_COUNT,
    MAX_KEEPALIVE_DURATION_MINUTES, MAX_KEEPALIVE_SECS,
};
use orbit_core::terminal::remote_adapter_command;
use orbit_vt::stream::{frame_interval_ns, next_command, InputBudget, StreamPacer};
use orbit_vt::{ClipboardStoreCallback, HeadlessTerminal};
use parking_lot::Mutex;
use russh::client::{self, AuthResult, ChannelOpenHandle, DisconnectReason, KeyboardInteractiveAuthResponse};
use russh::keys::agent::client::AgentClient;
use russh::keys::agent::AgentIdentity;
use russh::keys::{PublicKey, PublicKeyBase64, PublicKeyOrCertificate};
use russh::{Channel, ChannelMsg, ChannelStream, SshId};
use thiserror::Error;
use tokio::sync::{mpsc, oneshot, watch, Notify};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

pub use crate::tunnel::{RemoteForwardRouter, RemoteForwardTarget, TunnelManager, TunnelSpec};

#[derive(Debug, Error)]
pub enum SshError {
    #[error("SSH 连接失败: {0}")]
    Connect(String),
    #[error("SSH 认证失败: {0}")]
    AuthFailed(String),
    #[error("主机密钥校验未通过: {0}")]
    HostKeyRejected(String),
    #[error("SSH 通道操作失败: {0}")]
    Channel(String),
    #[error("会话不存在: {0}")]
    SessionNotFound(String),
    #[error("SSH 连接已取消")]
    Cancelled,
}

pub type EventSink = Arc<dyn Fn(CoreEvent) + Send + Sync>;

pub struct TrustBroker {
    pending: Mutex<HashMap<String, oneshot::Sender<bool>>>,
}

impl TrustBroker {
    pub fn new() -> Self {
        Self {
            pending: Mutex::new(HashMap::new()),
        }
    }

    pub fn register(&self, session_id: String) -> oneshot::Receiver<bool> {
        let (tx, rx) = oneshot::channel();
        self.pending.lock().insert(session_id, tx);
        rx
    }

    pub fn resolve(&self, session_id: &str, accept: bool) -> bool {
        if let Some(tx) = self.pending.lock().remove(session_id) {
            let _ = tx.send(accept);
            true
        } else {
            false
        }
    }

    pub fn cancel(&self, session_id: &str) {
        if let Some(tx) = self.pending.lock().remove(session_id) {
            let _ = tx.send(false);
        }
    }
}

impl Default for TrustBroker {
    fn default() -> Self {
        Self::new()
    }
}

pub fn is_ssh_agent_available() -> bool {
    #[cfg(windows)]
    {
        std::path::Path::new(r"\\.\pipe\openssh-ssh-agent").exists()
    }
    #[cfg(unix)]
    {
        std::env::var("SSH_AUTH_SOCK")
            .ok()
            .filter(|v| !v.trim().is_empty())
            .is_some_and(|p| std::path::Path::new(&p).exists())
    }
}

pub struct OrbitSshHandler {
    address: String,
    port: u16,
    db: Arc<OrbitDb>,
    policy: HostKeyPolicy,
    remote_forwards: Arc<RemoteForwardRouter>,
    disconnected_token: CancellationToken,
}

#[derive(Debug, Clone)]
pub enum ProbeHostKeyStatus {
    Trusted,
    Untrusted(HostTrustChallenge),
    Mismatch(HostTrustChallenge),
}

enum HostKeyPolicy {
    Interactive {
        session_id: String,
        trust_broker: Arc<TrustBroker>,
        events: EventSink,
        handshake_deadline: watch::Sender<tokio::time::Instant>,
    },
    Probe {
        trust_fingerprint: Option<String>,
        observed: Arc<Mutex<Option<ProbeHostKeyStatus>>>,
    },
}

impl client::Handler for OrbitSshHandler {
    type Error = russh::Error;

    async fn check_server_key(
        &mut self,
        server_public_key: &PublicKeyOrCertificate,
    ) -> Result<bool, Self::Error> {
        let pk = server_public_key.public_key();
        let algorithm = pk.algorithm().as_str().to_string();
        let key_bytes = pk.public_key_bytes();
        let Some(fingerprint) = fingerprint_from_key_bytes(&key_bytes) else {
            return Ok(false);
        };
        let host_key = format_host_for_known_hosts(&self.address, self.port);

        // 1. Check Orbit SQLite known_hosts.
        let mut previous: Option<String> = None;
        if let Ok(Some(entry)) = self.db.lookup_db_known_host(&host_key) {
            if entry.fingerprint == fingerprint {
                if let HostKeyPolicy::Probe { observed, .. } = &self.policy {
                    *observed.lock() = Some(ProbeHostKeyStatus::Trusted);
                }
                return Ok(true);
            }
            previous = Some(entry.fingerprint);
        }

        // 2. Check OpenSSH ~/.ssh/known_hosts.
        let kh_paths: Vec<_> = default_openssh_known_hosts_path().into_iter().collect();
        if let Some(matched) = lookup_openssh_known_host(
            &self.address,
            self.port,
            Some(&fingerprint),
            Some(&algorithm),
            &kh_paths,
        ) {
            if matched.fingerprint == fingerprint {
                if let HostKeyPolicy::Probe { observed, .. } = &self.policy {
                    *observed.lock() = Some(ProbeHostKeyStatus::Trusted);
                }
                return Ok(true);
            }
            if previous.is_none() {
                previous = Some(matched.fingerprint);
            }
        }

        match &self.policy {
            HostKeyPolicy::Probe {
                trust_fingerprint,
                observed,
            } => {
                if previous.is_some() {
                    *observed.lock() = Some(ProbeHostKeyStatus::Mismatch(HostTrustChallenge {
                        session_id: String::new(),
                        address: self.address.clone(),
                        port: self.port,
                        algorithm,
                        fingerprint,
                        previous_fingerprint: previous,
                    }));
                    return Ok(false);
                }
                if trust_fingerprint.as_deref() == Some(fingerprint.as_str()) {
                    let _ = self
                        .db
                        .upsert_db_known_host(&host_key, &algorithm, &fingerprint);
                    if let Some(kh_path) = default_openssh_known_hosts_path() {
                        let _ = append_openssh_known_host(
                            &kh_path,
                            &self.address,
                            self.port,
                            &algorithm,
                            &key_bytes,
                        );
                    }
                    *observed.lock() = Some(ProbeHostKeyStatus::Trusted);
                    return Ok(true);
                }
                *observed.lock() = Some(ProbeHostKeyStatus::Untrusted(HostTrustChallenge {
                    session_id: String::new(),
                    address: self.address.clone(),
                    port: self.port,
                    algorithm,
                    fingerprint,
                    previous_fingerprint: None,
                }));
                Ok(false)
            }
            HostKeyPolicy::Interactive {
                session_id,
                trust_broker,
                events,
                handshake_deadline,
            } => {
                // 3. Emit TOFU / mismatch challenge to Flutter UI and await explicit decision.
                (events)(CoreEvent::SessionState(SessionStateEvent {
                    session_id: session_id.clone(),
                    state: SessionState::Verifying,
                    message: Some("等待确认服务器主机指纹".into()),
                    exit_code: None,
                    reason: None,
                }));
                let confirmation_budget = Duration::from_secs(120);
                handshake_deadline.send_replace(
                    tokio::time::Instant::now() + confirmation_budget + HANDSHAKE_BUDGET,
                );
                let rx = trust_broker.register(session_id.clone());
                (events)(CoreEvent::HostTrust(HostTrustChallenge {
                    session_id: session_id.clone(),
                    address: self.address.clone(),
                    port: self.port,
                    algorithm: algorithm.clone(),
                    fingerprint: fingerprint.clone(),
                    previous_fingerprint: previous,
                }));

                let accepted = tokio::time::timeout(confirmation_budget, rx)
                    .await
                    .ok()
                    .and_then(Result::ok)
                    .unwrap_or(false);

                handshake_deadline.send_replace(tokio::time::Instant::now() + HANDSHAKE_BUDGET);
                if accepted {
                    let _ = self
                        .db
                        .upsert_db_known_host(&host_key, &algorithm, &fingerprint);
                    if let Some(kh_path) = default_openssh_known_hosts_path() {
                        let _ = append_openssh_known_host(
                            &kh_path,
                            &self.address,
                            self.port,
                            &algorithm,
                            &key_bytes,
                        );
                    }
                }
                Ok(accepted)
            }
        }
    }

    async fn server_channel_open_forwarded_tcpip(
        &mut self,
        channel: Channel<client::Msg>,
        connected_address: &str,
        connected_port: u32,
        _originator_address: &str,
        _originator_port: u32,
        reply: ChannelOpenHandle,
        _session: &mut client::Session,
    ) -> Result<(), Self::Error> {
        self.remote_forwards
            .handle_incoming_channel(channel, connected_address, connected_port, reply)
            .await;
        Ok(())
    }

    async fn disconnected(
        &mut self,
        reason: DisconnectReason<Self::Error>,
    ) -> Result<(), Self::Error> {
        self.disconnected_token.cancel();
        match reason {
            DisconnectReason::ReceivedDisconnect(_) => Ok(()),
            DisconnectReason::Error(e) => Err(e),
        }
    }
}

/// Effective runtime SSH keepalive settings for a single connected session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct SshKeepalivePolicy {
    /// Heartbeat interval in milliseconds (`0` disables keepalive).
    pub interval_ms: u64,
    /// Consecutive unanswered pings before disconnecting (`0` = never auto-disconnect).
    pub max_count: u8,
    /// Maximum idle keepalive window in milliseconds (`0` = unlimited).
    pub max_duration_ms: u64,
    /// When true, sends a harmless NUL (`0x00`) byte to idle non-alt-screen shells
    /// to prevent server-side shell `TMOUT` disconnects.
    pub anti_idle_nul: bool,
}

impl Default for SshKeepalivePolicy {
    fn default() -> Self {
        Self {
            interval_ms: 30_000,
            max_count: 3,
            max_duration_ms: 0,
            anti_idle_nul: false,
        }
    }
}

impl SshKeepalivePolicy {
    pub fn from_preferences(
        host_keepalive_secs: u32,
        is_saved_host: bool,
        prefs: &AppPreferences,
    ) -> Self {
        let interval_secs =
            resolve_effective_keepalive_secs(host_keepalive_secs, is_saved_host, prefs);
        let duration_mins = prefs
            .ssh_keepalive_max_duration_minutes
            .min(MAX_KEEPALIVE_DURATION_MINUTES);
        Self {
            interval_ms: u64::from(interval_secs.min(MAX_KEEPALIVE_SECS)) * 1000,
            max_count: prefs.ssh_keepalive_max_count.min(MAX_KEEPALIVE_COUNT),
            max_duration_ms: u64::from(duration_mins) * 60_000,
            anti_idle_nul: prefs.ssh_keepalive_anti_idle_nul,
        }
    }
}

#[derive(Debug)]
enum ShellCmd {
    Input(Vec<u8>, Option<oneshot::Sender<()>>),
    KeepaliveNul,
    Resize(u16, u16),
}

pub struct LiveSshSession {
    pub info: SessionInfo,
    pub vt: Option<Arc<HeadlessTerminal>>,
    handle: Arc<client::Handle<OrbitSshHandler>>,
    cmd_tx: Option<mpsc::Sender<ShellCmd>>,
    cancel: CancellationToken,
    disconnected_token: CancellationToken,
    remote_forwards: Arc<RemoteForwardRouter>,
    frame_interval_ns: Arc<AtomicU64>,
    host_keepalive_secs: AtomicU32,
    keepalive_tx: watch::Sender<SshKeepalivePolicy>,
    session_epoch: Instant,
    last_user_activity_ms: Arc<AtomicU64>,
    activity_notify: Arc<Notify>,
}

fn elapsed_ms_since(epoch: Instant) -> u64 {
    u64::try_from(epoch.elapsed().as_millis()).unwrap_or(u64::MAX)
}

impl LiveSshSession {
    fn record_user_activity(&self) {
        self.last_user_activity_ms
            .store(elapsed_ms_since(self.session_epoch), Ordering::Release);
        self.activity_notify.notify_one();
    }

    pub async fn send_input(&self, data: Vec<u8>) -> Result<(), SshError> {
        let Some(tx) = &self.cmd_tx else {
            return Err(SshError::Channel("该会话不包含交互式终端".into()));
        };
        self.record_user_activity();
        let (done, written) = oneshot::channel();
        tx.send(ShellCmd::Input(data, Some(done)))
            .await
            .map_err(|_| SshError::Channel("终端写入通道已关闭".into()))?;
        written.await.map_err(|_| SshError::Channel("终端输入未完整写入".into()))
    }

    pub async fn resize(&self, cols: u16, rows: u16) -> Result<bool, SshError> {
        let clamped_cols = cols.max(2);
        let clamped_rows = rows.max(1);
        if let Some(vt) = &self.vt {
            if vt.resize_if_changed(clamped_cols, clamped_rows).is_none() {
                return Ok(false);
            }
        }
        if let Some(tx) = &self.cmd_tx {
            self.record_user_activity();
            tx.send(ShellCmd::Resize(clamped_cols, clamped_rows))
                .await
                .map_err(|_| SshError::Channel("终端写入通道已关闭".into()))?;
        }
        Ok(true)
    }

    pub fn set_frame_rate(&self, fps: u16) {
        let interval = frame_interval_ns(fps);
        self.frame_interval_ns.store(interval, Ordering::Relaxed);
    }

    pub fn set_keepalive_policy(&self, policy: SshKeepalivePolicy) {
        let changed = self.keepalive_tx.send_if_modified(|current| {
            if *current == policy {
                false
            } else {
                *current = policy;
                true
            }
        });
        if changed {
            // Reset idle keepalive window so newly applied duration/interval starts cleanly.
            self.record_user_activity();
        }
    }

    pub fn apply_keepalive_preferences(&self, prefs: &AppPreferences) {
        let is_saved_host = self.info.host_id.is_some();
        let host_secs = self.host_keepalive_secs.load(Ordering::Relaxed);
        let next = SshKeepalivePolicy::from_preferences(host_secs, is_saved_host, prefs);
        self.set_keepalive_policy(next);
    }

    pub fn update_host_keepalive(&self, host_keepalive_secs: u32, prefs: &AppPreferences) {
        self.host_keepalive_secs
            .store(host_keepalive_secs.min(MAX_KEEPALIVE_SECS), Ordering::Relaxed);
        self.apply_keepalive_preferences(prefs);
    }

    /// Opens a multiplexed SFTP subsystem stream over this existing SSH connection.
    pub async fn open_sftp_stream(&self) -> Result<ChannelStream<client::Msg>, SshError> {
        self.open_sftp_stream_with_cancel(&self.cancel).await
    }

    pub async fn open_sftp_stream_with_cancel(
        &self,
        cancel: &CancellationToken,
    ) -> Result<ChannelStream<client::Msg>, SshError> {
        self.record_user_activity();
        let open_channel_fut = async {
            self.handle
                .channel_open_session()
                .await
                .map_err(|e| SshError::Channel(format!("无法打开 SFTP 通道: {e}")))
        };
        let channel = tokio::select! {
            biased;
            _ = self.cancel.cancelled() => return Err(SshError::Cancelled),
            _ = cancel.cancelled() => return Err(SshError::Cancelled),
            res = tokio::time::timeout(SFTP_OPEN_BUDGET, open_channel_fut) => {
                match res {
                    Ok(Ok(ch)) => ch,
                    Ok(Err(e)) => return Err(e),
                    Err(_) => {
                        return Err(SshError::Channel(
                            "打开 SFTP 会话通道超时（15 秒），SSH 连接可能已中断或无响应".into(),
                        ));
                    }
                }
            }
        };

        tokio::select! {
            biased;
            _ = self.cancel.cancelled() => return Err(SshError::Cancelled),
            _ = cancel.cancelled() => return Err(SshError::Cancelled),
            res = tokio::time::timeout(SFTP_OPEN_BUDGET, channel.request_subsystem(true, "sftp")) => {
                match res {
                    Ok(Ok(())) => {}
                    Ok(Err(e)) => {
                        return Err(SshError::Channel(format!(
                            "服务器拒绝启动 SFTP 子系统（请确认远端 sshd_config 已启用 Subsystem sftp）: {e}"
                        )));
                    }
                    Err(_) => {
                        return Err(SshError::Channel(
                            "请求 SFTP 子系统超时（15 秒），请检查远端服务器是否已启用 SFTP 服务".into(),
                        ));
                    }
                }
            }
        }
        Ok(channel.into_stream())
    }

    /// Returns a token cancelled when this SSH session closes or disconnects.
    pub fn closed_token(&self) -> CancellationToken {
        self.disconnected_token.clone()
    }

    pub fn is_closed(&self) -> bool {
        self.cancel.is_cancelled()
            || self.disconnected_token.is_cancelled()
            || self.handle.is_closed()
    }

    /// Opens a `direct-tcpip` forwarding channel over this SSH connection (`-L` / `-D`).
    pub async fn open_direct_tcpip(
        &self,
        dest_host: &str,
        dest_port: u16,
        originator_address: &str,
        originator_port: u16,
    ) -> Result<ChannelStream<client::Msg>, SshError> {
        self.record_user_activity();
        let fut = self.handle.channel_open_direct_tcpip(
            dest_host,
            u32::from(dest_port),
            originator_address,
            u32::from(originator_port),
        );
        let channel = tokio::select! {
            biased;
            _ = self.cancel.cancelled() => return Err(SshError::Cancelled),
            _ = self.disconnected_token.cancelled() => {
                return Err(SshError::Channel("SSH 连接已断开".into()));
            }
            res = tokio::time::timeout(SFTP_OPEN_BUDGET, fut) => {
                match res {
                    Ok(Ok(ch)) => ch,
                    Ok(Err(e)) => {
                        return Err(SshError::Channel(format!(
                            "无法通过 SSH 转发连接到 {dest_host}:{dest_port}: {e}"
                        )));
                    }
                    Err(_) => {
                        return Err(SshError::Channel(format!(
                            "转发连接 {dest_host}:{dest_port} 超时（15 秒）"
                        )));
                    }
                }
            }
        };
        Ok(channel.into_stream())
    }

    /// Requests the remote SSH server to bind `bind_addr:bind_port` for reverse forwarding (`-R`).
    pub async fn request_remote_forward(
        &self,
        bind_addr: &str,
        bind_port: u16,
        target: Arc<RemoteForwardTarget>,
    ) -> Result<u16, SshError> {
        self.record_user_activity();
        self.remote_forwards.register(Arc::clone(&target));
        let fut = self.handle.tcpip_forward(bind_addr, u32::from(bind_port));
        let assigned = tokio::select! {
            biased;
            _ = self.cancel.cancelled() => {
                self.remote_forwards.unregister(&target);
                return Err(SshError::Cancelled);
            }
            _ = self.disconnected_token.cancelled() => {
                self.remote_forwards.unregister(&target);
                return Err(SshError::Channel("SSH 连接已断开".into()));
            }
            res = tokio::time::timeout(SFTP_OPEN_BUDGET, fut) => {
                match res {
                    Ok(Ok(port)) => port,
                    Ok(Err(e)) => {
                        self.remote_forwards.unregister(&target);
                        return Err(SshError::Channel(format!(
                            "远端服务器拒绝在 {bind_addr}:{bind_port} 开启反向转发（端口可能被占用或 sshd 未启用 AllowTcpForwarding）: {e}"
                        )));
                    }
                    Err(_) => {
                        self.remote_forwards.unregister(&target);
                        return Err(SshError::Channel(format!(
                            "请求远端反向转发 {bind_addr}:{bind_port} 超时（15 秒）"
                        )));
                    }
                }
            }
        };
        let effective_port = if assigned == 0 { bind_port } else { u16::try_from(assigned).unwrap_or(0) };
        if effective_port == 0 {
            self.remote_forwards.unregister(&target);
            return Err(SshError::Channel("远端未返回有效的监听端口".into()));
        }
        target.bound_port.store(effective_port, Ordering::Release);
        Ok(effective_port)
    }

    /// Cancels an active reverse forwarding binding (`-R`) on the remote SSH server.
    pub async fn cancel_remote_forward(
        &self,
        target: &Arc<RemoteForwardTarget>,
        bind_addr: &str,
        effective_port: u16,
    ) -> bool {
        self.remote_forwards.unregister(target);
        if self.is_closed() {
            return true;
        }
        let result = tokio::time::timeout(
            Duration::from_secs(2),
            self.handle.cancel_tcpip_forward(bind_addr, u32::from(effective_port)),
        ).await;
        matches!(result, Ok(Ok(()))) || self.is_closed()
    }

    pub async fn close(&self) {
        self.cancel.cancel();
        self.disconnected_token.cancel();
        self.remote_forwards.clear();
        let _ = tokio::time::timeout(Duration::from_secs(1), async {
            let _ = self
                .handle
                .disconnect(russh::Disconnect::ByApplication, "closed", "en")
                .await;
        })
        .await;
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PingOutcome {
    Ack,
    Closed,
    Timeout,
    PolicyChanged,
    Cancelled,
}

async fn run_keepalive_loop<F, Fut, G, H>(
    mut policy_rx: watch::Receiver<SshKeepalivePolicy>,
    cancel: CancellationToken,
    session_epoch: Instant,
    last_user_activity_ms: Arc<AtomicU64>,
    last_server_rx_ms: Arc<AtomicU64>,
    activity_notify: Arc<Notify>,
    mut send_ping: F,
    mut send_anti_idle_nul: G,
    mut on_timeout_disconnect: H,
) where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = Result<(), ()>>,
    G: FnMut(),
    H: FnMut(u32, u64),
{
    let mut missed_pings: u32 = 0;

    loop {
        if cancel.is_cancelled() {
            break;
        }
        let policy = *policy_rx.borrow_and_update();
        if policy.interval_ms == 0 {
            missed_pings = 0;
            tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                changed = policy_rx.changed() => {
                    if changed.is_err() {
                        break;
                    }
                    continue;
                }
            }
        }

        let now_ms = elapsed_ms_since(session_epoch);
        let idle_ms = now_ms.saturating_sub(last_user_activity_ms.load(Ordering::Acquire));
        if policy.max_duration_ms > 0 && idle_ms >= policy.max_duration_ms {
            missed_pings = 0;
            tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                changed = policy_rx.changed() => {
                    if changed.is_err() {
                        break;
                    }
                    continue;
                }
                _ = activity_notify.notified() => continue,
            }
        }

        let interval = Duration::from_millis(policy.interval_ms);
        tokio::select! {
            biased;
            _ = cancel.cancelled() => break,
            changed = policy_rx.changed() => {
                if changed.is_err() {
                    break;
                }
                missed_pings = 0;
                continue;
            }
            _ = tokio::time::sleep(interval) => {}
        }

        let tick_ms = elapsed_ms_since(session_epoch);
        let tick_idle_ms = tick_ms.saturating_sub(last_user_activity_ms.load(Ordering::Acquire));
        if policy.max_duration_ms > 0 && tick_idle_ms >= policy.max_duration_ms {
            missed_pings = 0;
            continue;
        }

        if policy.anti_idle_nul && tick_idle_ms >= policy.interval_ms {
            send_anti_idle_nul();
        }

        let ping_start_ms = elapsed_ms_since(session_epoch);
        let ping_fut = send_ping();
        let outcome = tokio::select! {
            biased;
            _ = cancel.cancelled() => PingOutcome::Cancelled,
            changed = policy_rx.changed() => {
                if changed.is_err() {
                    PingOutcome::Cancelled
                } else {
                    PingOutcome::PolicyChanged
                }
            }
            res = ping_fut => match res {
                Ok(()) => PingOutcome::Ack,
                Err(()) => PingOutcome::Closed,
            },
            _ = tokio::time::sleep(interval) => PingOutcome::Timeout,
        };

        match outcome {
            PingOutcome::Cancelled | PingOutcome::Closed => break,
            PingOutcome::PolicyChanged => {
                missed_pings = 0;
                continue;
            }
            PingOutcome::Ack => {
                missed_pings = 0;
                last_server_rx_ms.store(elapsed_ms_since(session_epoch), Ordering::Release);
            }
            PingOutcome::Timeout => {
                if last_server_rx_ms.load(Ordering::Acquire) > ping_start_ms {
                    missed_pings = 0;
                    continue;
                }
                if policy.max_count == 0 {
                    continue;
                }
                missed_pings = missed_pings.saturating_add(1);
                if missed_pings >= u32::from(policy.max_count) {
                    on_timeout_disconnect(missed_pings, policy.interval_ms);
                    break;
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn spawn_ssh_keepalive_task(
    session_id: String,
    handle: Arc<client::Handle<OrbitSshHandler>>,
    vt: Option<Arc<HeadlessTerminal>>,
    cmd_tx: Option<mpsc::Sender<ShellCmd>>,
    policy_rx: watch::Receiver<SshKeepalivePolicy>,
    cancel: CancellationToken,
    session_epoch: Instant,
    last_user_activity_ms: Arc<AtomicU64>,
    last_server_rx_ms: Arc<AtomicU64>,
    activity_notify: Arc<Notify>,
    events: EventSink,
    diagnostics: Arc<DiagnosticLog>,
) {
    tokio::spawn(async move {
        let ping_handle = Arc::clone(&handle);
        let disconnect_handle = Arc::clone(&handle);
        let disconnect_cancel = cancel.clone();
        run_keepalive_loop(
            policy_rx,
            cancel,
            session_epoch,
            last_user_activity_ms,
            last_server_rx_ms,
            activity_notify,
            move || {
                let h = Arc::clone(&ping_handle);
                async move {
                    if h.is_closed() {
                        return Err(());
                    }
                    h.send_ping().await.map_err(|_| ())?;
                    if h.is_closed() {
                        Err(())
                    } else {
                        Ok(())
                    }
                }
            },
            move || {
                if let (Some(tx), Some(term)) = (&cmd_tx, &vt) {
                    if !term.is_alternate_screen() {
                        let _ = tx.try_send(ShellCmd::KeepaliveNul);
                    }
                }
            },
            move |missed, interval_ms| {
                let secs = (interval_ms / 1000).max(1);
                let msg = format!(
                    "SSH 保活超时：连续 {missed} 次心跳无响应（间隔 {secs} 秒）"
                );
                diagnostics.write("ssh-keepalive", &format!("[{session_id}] {msg}"));
                disconnect_cancel.cancel();
                emit_state(
                    &events,
                    &session_id,
                    SessionState::Error,
                    Some(msg),
                    None,
                    Some("keepalive-timeout".into()),
                );
                let h = Arc::clone(&disconnect_handle);
                tokio::spawn(async move {
                    let _ = tokio::time::timeout(
                        Duration::from_secs(1),
                        h.disconnect(russh::Disconnect::ConnectionLost, "keepalive timeout", "en"),
                    )
                    .await;
                });
            },
        )
        .await;
    });
}

const HANDSHAKE_BUDGET: Duration = Duration::from_secs(15);
const AUTH_BUDGET: Duration = Duration::from_secs(20);
const SFTP_OPEN_BUDGET: Duration = Duration::from_secs(15);
const PROBE_HANDSHAKE_BUDGET: Duration = Duration::from_secs(10);
const PROBE_AUTH_BUDGET: Duration = Duration::from_secs(12);

pub struct ProbeSshParams {
    pub address: String,
    pub port: u16,
    pub username: String,
    pub auth: AuthKind,
    pub password: Option<String>,
    pub trust_fingerprint: Option<String>,
    pub cancel: CancellationToken,
}

pub struct NodeProbeOutcome {
    pub tcp_reachable: bool,
    pub node_ok: bool,
    pub node_latency_ms: u64,
    pub node_message: String,
    pub host_key_status: String,
    pub trust_challenge: Option<HostTrustChallenge>,
    pub session: Option<Arc<LiveSshSession>>,
}

pub async fn probe_ssh_node(
    params: ProbeSshParams,
    db: Arc<OrbitDb>,
    diagnostics: Arc<DiagnosticLog>,
) -> Result<NodeProbeOutcome, SshError> {
    if params.cancel.is_cancelled() {
        return Err(SshError::Cancelled);
    }
    let address = normalize_ssh_host(&params.address);
    let port = params.port;
    let username = params.username.trim().to_string();
    let started = Instant::now();

    let mut config = client::Config {
        client_id: SshId::Standard(Cow::Borrowed("SSH-2.0-GraphiteOrbit_2.0")),
        nodelay: true,
        window_size: 2 * 1024 * 1024,
        maximum_packet_size: 65536,
        keepalive_interval: None,
        keepalive_max: 0,
        ..Default::default()
    };
    config.inactivity_timeout = None;

    let observed = Arc::new(Mutex::new(None::<ProbeHostKeyStatus>));
    let probe_remote_forwards = Arc::new(RemoteForwardRouter::new());
    let probe_disconnected = params.cancel.child_token();
    let handler = OrbitSshHandler {
        address: address.clone(),
        port,
        db: Arc::clone(&db),
        policy: HostKeyPolicy::Probe {
            trust_fingerprint: params.trust_fingerprint.clone(),
            observed: Arc::clone(&observed),
        },
        remote_forwards: Arc::clone(&probe_remote_forwards),
        disconnected_token: probe_disconnected.clone(),
    };

    let connect_fut = client::connect(Arc::new(config), (address.as_str(), port), handler);
    let mut handle = tokio::select! {
        biased;
        _ = params.cancel.cancelled() => return Err(SshError::Cancelled),
        res = tokio::time::timeout(PROBE_HANDSHAKE_BUDGET, connect_fut) => {
            let latency_ms = started.elapsed().as_millis() as u64;
            match res {
                Ok(Ok(h)) => h,
                Ok(Err(e)) => {
                    if params.cancel.is_cancelled() {
                        return Err(SshError::Cancelled);
                    }
                    let obs = observed.lock().clone();
                    match obs {
                        Some(ProbeHostKeyStatus::Untrusted(challenge)) => {
                            return Ok(NodeProbeOutcome {
                                tcp_reachable: true,
                                node_ok: false,
                                node_latency_ms: latency_ms,
                                node_message: "节点 SSH 端口可达，等待确认首次连接的主机指纹".into(),
                                host_key_status: "untrusted".into(),
                                trust_challenge: Some(challenge),
                                session: None,
                            });
                        }
                        Some(ProbeHostKeyStatus::Mismatch(challenge)) => {
                            return Ok(NodeProbeOutcome {
                                tcp_reachable: true,
                                node_ok: false,
                                node_latency_ms: latency_ms,
                                node_message: "服务器主机指纹与已知记录不匹配，已中止身份认证".into(),
                                host_key_status: "mismatch".into(),
                                trust_challenge: Some(challenge),
                                session: None,
                            });
                        }
                        _ => {
                            return Ok(NodeProbeOutcome {
                                tcp_reachable: false,
                                node_ok: false,
                                node_latency_ms: latency_ms,
                                node_message: format!("无法连接节点 {address}:{port}: {e}"),
                                host_key_status: "unknown".into(),
                                trust_challenge: None,
                                session: None,
                            });
                        }
                    }
                }
                Err(_) => {
                    if params.cancel.is_cancelled() {
                        return Err(SshError::Cancelled);
                    }
                    return Ok(NodeProbeOutcome {
                        tcp_reachable: false,
                        node_ok: false,
                        node_latency_ms: latency_ms,
                        node_message: format!(
                            "连接节点 {address}:{port} 超时（{} 秒），请检查主机地址、端口或防火墙策略",
                            PROBE_HANDSHAKE_BUDGET.as_secs()
                        ),
                        host_key_status: "unknown".into(),
                        trust_challenge: None,
                        session: None,
                    });
                }
            }
        }
    };

    if params.auth == AuthKind::Password && params.password.as_deref().is_none_or(str::is_empty) {
        let latency_ms = started.elapsed().as_millis() as u64;
        let _ = tokio::time::timeout(
            Duration::from_secs(1),
            handle.disconnect(russh::Disconnect::ByApplication, "probe-done", "en"),
        )
        .await;
        return Ok(NodeProbeOutcome {
            tcp_reachable: true,
            node_ok: false,
            node_latency_ms: latency_ms,
            node_message: "节点 SSH 握手成功，但未提供登录密码，无法验证身份认证".into(),
            host_key_status: "trusted".into(),
            trust_challenge: None,
            session: None,
        });
    }

    let auth_res = tokio::select! {
        biased;
        _ = params.cancel.cancelled() => {
            let _ = tokio::time::timeout(
                Duration::from_secs(1),
                handle.disconnect(russh::Disconnect::ByApplication, "cancelled", "en"),
            )
            .await;
            return Err(SshError::Cancelled);
        }
        res = tokio::time::timeout(
            PROBE_AUTH_BUDGET,
            authenticate_handle(
                &mut handle,
                &username,
                params.auth,
                params.password.as_deref(),
                &diagnostics,
            ),
        ) => res,
    };

    let latency_ms = started.elapsed().as_millis() as u64;
    match auth_res {
        Ok(Ok(())) => {
            let (keepalive_tx, _keepalive_rx) = watch::channel(SshKeepalivePolicy {
                interval_ms: 0,
                max_count: 0,
                max_duration_ms: 0,
                anti_idle_nul: false,
            });
            let session = Arc::new(LiveSshSession {
                info: SessionInfo {
                    id: format!("probe-{}", Uuid::new_v4()),
                    host_id: None,
                    title: format!("{username}@{address}"),
                    address,
                    port,
                    username,
                    mode: "probe".into(),
                },
                vt: None,
                handle: Arc::new(handle),
                cmd_tx: None,
                cancel: params.cancel,
                disconnected_token: probe_disconnected,
                remote_forwards: probe_remote_forwards,
                frame_interval_ns: Arc::new(AtomicU64::new(frame_interval_ns(60))),
                host_keepalive_secs: AtomicU32::new(0),
                keepalive_tx,
                session_epoch: Instant::now(),
                last_user_activity_ms: Arc::new(AtomicU64::new(0)),
                activity_notify: Arc::new(Notify::new()),
            });
            Ok(NodeProbeOutcome {
                tcp_reachable: true,
                node_ok: true,
                node_latency_ms: latency_ms,
                node_message: "SSH 握手与身份认证通过".into(),
                host_key_status: "trusted".into(),
                trust_challenge: None,
                session: Some(session),
            })
        }
        Ok(Err(err)) => {
            let _ = tokio::time::timeout(
                Duration::from_secs(1),
                handle.disconnect(russh::Disconnect::ByApplication, "probe-auth-failed", "en"),
            )
            .await;
            Ok(NodeProbeOutcome {
                tcp_reachable: true,
                node_ok: false,
                node_latency_ms: latency_ms,
                node_message: format!("节点可达，但身份认证失败：{err}"),
                host_key_status: "trusted".into(),
                trust_challenge: None,
                session: None,
            })
        }
        Err(_) => {
            let _ = tokio::time::timeout(
                Duration::from_secs(1),
                handle.disconnect(russh::Disconnect::ByApplication, "probe-auth-timeout", "en"),
            )
            .await;
            Ok(NodeProbeOutcome {
                tcp_reachable: true,
                node_ok: false,
                node_latency_ms: latency_ms,
                node_message: format!(
                    "节点可达，但 SSH 身份认证超时（{} 秒）",
                    PROBE_AUTH_BUDGET.as_secs()
                ),
                host_key_status: "trusted".into(),
                trust_challenge: None,
                session: None,
            })
        }
    }
}

async fn with_handshake_deadline<F: std::future::Future>(
    connect: F,
    mut deadlines: watch::Receiver<tokio::time::Instant>,
) -> Result<F::Output, ()> {
    tokio::pin!(connect);
    let mut watching = true;
    loop {
        let deadline = *deadlines.borrow_and_update();
        tokio::select! {
            biased;
            result = &mut connect => return Ok(result),
            changed = deadlines.changed(), if watching => watching = changed.is_ok(),
            _ = tokio::time::sleep_until(deadline) => return Err(()),
        }
    }
}

pub struct ConnectParams {
    pub session_id: Option<String>,
    pub host: Host,
    pub password: Option<String>,
    pub mode: String, // "shell" | "sftp"
    /// Optional built-in frontend started after the remote PTY is allocated.
    /// The command is assembled from the shared adapter catalog and shell
    /// quoted before it is sent to the remote shell.
    pub terminal_adapter: Option<String>,
    pub terminal_session: Option<String>,
    pub cols: u16,
    pub rows: u16,
    pub appearance: orbit_vt::themes::TerminalAppearance,
    pub frame_rate: u16,
    pub keepalive: SshKeepalivePolicy,
    pub cancel: Option<CancellationToken>,
}

pub async fn connect_ssh_session(
    params: ConnectParams,
    db: Arc<OrbitDb>,
    trust_broker: Arc<TrustBroker>,
    events: EventSink,
    diagnostics: Arc<DiagnosticLog>,
) -> Result<Arc<LiveSshSession>, SshError> {
    let cancel = params.cancel.unwrap_or_default();
    if cancel.is_cancelled() {
        return Err(SshError::Cancelled);
    }
    let session_id = params
        .session_id
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let address = normalize_ssh_host(&params.host.address);
    let port = params.host.port;
    let username = params.host.username.clone();
    let host_keepalive_secs = params.host.keepalive.min(MAX_KEEPALIVE_SECS);
    let initial_keepalive = params.keepalive;

    emit_state(
        &events,
        &session_id,
        SessionState::Connecting,
        Some(format!("正在连接 {address}:{port}...")),
        None,
        None,
    );

    // Keepalive heartbeats are driven by `spawn_ssh_keepalive_task` so users can
    // change interval, max retry count, idle expiry, and anti-idle NUL live.
    let mut config = client::Config {
        client_id: SshId::Standard(Cow::Borrowed("SSH-2.0-GraphiteOrbit_2.0")),
        nodelay: true,
        window_size: 8 * 1024 * 1024,
        maximum_packet_size: 65536,
        keepalive_interval: None,
        keepalive_max: 0,
        ..Default::default()
    };
    config.inactivity_timeout = None;

    let (handshake_deadline, deadlines) = watch::channel(tokio::time::Instant::now() + HANDSHAKE_BUDGET);
    let remote_forwards = Arc::new(RemoteForwardRouter::new());
    let disconnected_token = cancel.child_token();
    let handler = OrbitSshHandler {
        address: address.clone(),
        port,
        db: Arc::clone(&db),
        policy: HostKeyPolicy::Interactive {
            session_id: session_id.clone(),
            trust_broker: Arc::clone(&trust_broker),
            events: Arc::clone(&events),
            handshake_deadline,
        },
        remote_forwards: Arc::clone(&remote_forwards),
        disconnected_token: disconnected_token.clone(),
    };

    let connect_fut = client::connect(Arc::new(config), (address.as_str(), port), handler);
    let mut handle = tokio::select! {
        biased;
        _ = cancel.cancelled() => {
            trust_broker.cancel(&session_id);
            return Err(SshError::Cancelled);
        }
        res = with_handshake_deadline(connect_fut, deadlines) => {
            match res {
                Ok(Ok(h)) => h,
                Ok(Err(e)) => {
                    trust_broker.cancel(&session_id);
                    if cancel.is_cancelled() {
                        return Err(SshError::Cancelled);
                    }
                    if matches!(e, russh::Error::UnknownKey | russh::Error::WrongServerSig | russh::Error::KeyChanged { .. }) {
                        let detail = e.to_string();
                        emit_state(&events, &session_id, SessionState::Error, Some(detail.clone()), None, None);
                        return Err(SshError::HostKeyRejected(detail));
                    }
                    let detail = e.to_string();
                    let msg = format!("SSH 连接失败: {detail}");
                    diagnostics.write("ssh", &msg);
                    emit_state(&events, &session_id, SessionState::Error, Some(msg), None, None);
                    return Err(SshError::Connect(detail));
                }
                Err(_) => {
                    trust_broker.cancel(&session_id);
                    if cancel.is_cancelled() {
                        return Err(SshError::Cancelled);
                    }
                    let detail = "连接或握手超时（15 秒），请检查网络与端口。".to_string();
                    let msg = format!("SSH {detail}");
                    emit_state(&events, &session_id, SessionState::Error, Some(msg), None, None);
                    return Err(SshError::Connect(detail));
                }
            }
        }
    };

    emit_state(
        &events,
        &session_id,
        SessionState::Authenticating,
        Some("正在验证身份...".into()),
        None,
        None,
    );

    let auth_ok = tokio::select! {
        biased;
        _ = cancel.cancelled() => {
            let _ = tokio::time::timeout(
                Duration::from_secs(1),
                handle.disconnect(russh::Disconnect::ByApplication, "cancelled", "en"),
            )
            .await;
            return Err(SshError::Cancelled);
        }
        res = tokio::time::timeout(
            AUTH_BUDGET,
            authenticate_handle(
                &mut handle,
                &username,
                params.host.auth,
                params.password.as_deref(),
                &diagnostics,
            ),
        ) => {
            match res {
                Ok(inner) => inner,
                Err(_) => {
                    let _ = tokio::time::timeout(
                        Duration::from_secs(1),
                        handle.disconnect(russh::Disconnect::ByApplication, "auth-timeout", "en"),
                    )
                    .await;
                    let detail = "身份认证超时（20 秒），请检查服务器响应或认证方式。".to_string();
                    let msg = format!("SSH {detail}");
                    emit_state(&events, &session_id, SessionState::Error, Some(msg), None, None);
                    return Err(SshError::Connect(detail));
                }
            }
        }
    };

    if let Err(err) = auth_ok {
        if cancel.is_cancelled() {
            let _ = tokio::time::timeout(
                Duration::from_secs(1),
                handle.disconnect(russh::Disconnect::ByApplication, "cancelled", "en"),
            )
            .await;
            return Err(SshError::Cancelled);
        }
        let msg = err.to_string();
        emit_state(
            &events,
            &session_id,
            SessionState::Error,
            Some(msg.clone()),
            None,
            Some("auth-failed".into()),
        );
        return Err(err);
    }

    if !params.host.id.is_empty() {
        let _ = db.touch_host_last_used(&params.host.id);
    }

    let info = SessionInfo {
        id: session_id.clone(),
        host_id: if params.host.id.is_empty() {
            None
        } else {
            Some(params.host.id.clone())
        },
        title: params.host.name.clone(),
        address: address.clone(),
        port,
        username: username.clone(),
        mode: params.mode.clone(),
    };

    let frame_interval_ns = Arc::new(AtomicU64::new(frame_interval_ns(params.frame_rate)));
    let session_epoch = Instant::now();
    let last_user_activity_ms = Arc::new(AtomicU64::new(0));
    let last_server_rx_ms = Arc::new(AtomicU64::new(0));
    let activity_notify = Arc::new(Notify::new());
    let (keepalive_tx, keepalive_rx) = watch::channel(initial_keepalive);

    if params.mode == "sftp" || params.mode == "tunnel" {
        if cancel.is_cancelled() {
            let _ = handle
                .disconnect(russh::Disconnect::ByApplication, "cancelled", "en")
                .await;
            return Err(SshError::Cancelled);
        }
        let shared_handle = Arc::new(handle);
        spawn_ssh_keepalive_task(
            session_id.clone(),
            Arc::clone(&shared_handle),
            None,
            None,
            keepalive_rx,
            cancel.clone(),
            session_epoch,
            Arc::clone(&last_user_activity_ms),
            Arc::clone(&last_server_rx_ms),
            Arc::clone(&activity_notify),
            Arc::clone(&events),
            Arc::clone(&diagnostics),
        );
        if params.mode == "sftp" {
            emit_state(
                &events,
                &session_id,
                SessionState::Running,
                Some("SFTP 独立会话已就绪".into()),
                None,
                None,
            );
        }
        return Ok(Arc::new(LiveSshSession {
            info,
            vt: None,
            handle: shared_handle,
            cmd_tx: None,
            cancel,
            disconnected_token,
            remote_forwards,
            frame_interval_ns,
            host_keepalive_secs: AtomicU32::new(host_keepalive_secs),
            keepalive_tx,
            session_epoch,
            last_user_activity_ms,
            activity_notify,
        }));
    }

    if params.terminal_adapter.is_some() && params.mode != "shell" {
        let _ = handle
            .disconnect(russh::Disconnect::ByApplication, "invalid-terminal-adapter-mode", "en")
            .await;
        return Err(SshError::Channel(
            "终端适配器只能用于交互式 shell 会话".into(),
        ));
    }
    let startup_command = match params.terminal_adapter.as_deref() {
        Some(adapter_id) if !adapter_id.trim().is_empty() => Some(
            remote_adapter_command(
                adapter_id,
                &session_id,
                params.terminal_session.as_deref(),
            )
            .ok_or_else(|| SshError::Channel(format!(
                "未知或不支持远程启动的终端适配器: {adapter_id}"
            )))?,
        ),
        _ => None,
    };

    let channel_res = tokio::select! {
        biased;
        _ = cancel.cancelled() => Err(SshError::Cancelled),
        res = async {
            let channel = handle
                .channel_open_session()
                .await
                .map_err(|e| SshError::Channel(format!("打开终端会话通道失败: {e}")))?;
            let _ = channel.set_env(false, "COLORTERM", "truecolor").await;
            let _ = channel.set_env(false, "TERM_PROGRAM", "GraphiteOrbit").await;
            let _ = channel.set_env(false, "CLICOLOR", "1").await;
            channel
                .request_pty(
                    true,
                    "xterm-256color",
                    u32::from(params.cols.max(2)),
                    u32::from(params.rows.max(1)),
                    0,
                    0,
                    &[],
                )
                .await
                .map_err(|e| SshError::Channel(format!("请求 PTY 失败: {e}")))?;
            channel
                .request_shell(true)
                .await
                .map_err(|e| SshError::Channel(format!("启动交互式 Shell 失败: {e}")))?;
            Ok::<_, SshError>(channel)
        } => res,
    };
    let channel = match channel_res {
        Ok(ch) => ch,
        Err(err) => {
            let _ = handle
                .disconnect(russh::Disconnect::ByApplication, "cancelled", "en")
                .await;
            return Err(err);
        }
    };

    let (mut read_half, write_half) = channel.split();
    if let Some(command) = startup_command {
        let startup = format!("{command}\r");
        if let Err(err) = write_half.data(startup.as_bytes()).await {
            let _ = handle
                .disconnect(russh::Disconnect::ByApplication, "adapter-start-failed", "en")
                .await;
            return Err(SshError::Channel(format!(
                "启动终端适配器失败: {err}"
            )));
        }
    }

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<ShellCmd>(256);
    let (mut pacer, pty_reply, mut reply_rx) = StreamPacer::new(Arc::clone(&frame_interval_ns));
    let events_clipboard = Arc::clone(&events);
    let sid_clipboard = session_id.clone();
    let clipboard_store: ClipboardStoreCallback = Arc::new(move |text: String| {
        (events_clipboard)(CoreEvent::TerminalClipboard {
            session_id: sid_clipboard.clone(),
            text,
        });
    });
    let vt = Arc::new(HeadlessTerminal::new_with_callbacks(
        params.cols,
        params.rows,
        params.appearance,
        Some(pty_reply),
        Some(clipboard_store),
    ));

    let banner = format!(
        "\x1b[38;2;212;175;99m●\x1b[0m \x1b[1;38;2;94;196;166m{}\x1b[0m \x1b[90m({}@{}:{}) · Rust Headless VT\x1b[0m\r\n",
        params.host.name, username, address, port
    );
    vt.advance(banner.as_bytes());

    // Writer task with 1 MiB/s UTF-8 input rate guard.
    let cancel_writer = cancel.clone();
    emit_state(&events, &session_id, SessionState::Running, None, None, None);
    tokio::spawn(async move {
        let mut budget = InputBudget::new(MAX_INPUT_BYTES_PER_SEC);
        while let Some(cmd) = next_command(
            &cancel_writer, &mut cmd_rx, &mut reply_rx, |bytes| ShellCmd::Input(bytes, None),
        ).await {
            match cmd {
                ShellCmd::Input(bytes, done) => {
                    for chunk in bytes.chunks(16 * 1024) {
                        if !budget.acquire(chunk.len(), &cancel_writer).await {
                            return;
                        }
                        tokio::select! {
                            _ = cancel_writer.cancelled() => return,
                            write = write_half.data(chunk) => if write.is_err() { return; }
                        }
                        if bytes.len() > 16 * 1024 {
                            tokio::task::yield_now().await;
                        }
                    }
                    if let Some(done) = done {
                        let _ = done.send(());
                    }
                }
                ShellCmd::KeepaliveNul => {
                    let nul = [0x00u8];
                    let write = tokio::select! {
                        _ = cancel_writer.cancelled() => return,
                        write = write_half.data(&nul[..]) => write,
                    };
                    if write.is_err() {
                        break;
                    }
                }
                ShellCmd::Resize(c, r) => {
                    tokio::select! {
                        _ = cancel_writer.cancelled() => break,
                        _ = write_half.window_change(u32::from(c), u32::from(r), 0, 0) => {}
                    }
                }
            }
        }
    });

    // Hidden sessions continue parsing under the shared background budget.
    let vt_reader = Arc::clone(&vt);
    let cancel_reader = cancel.clone();
    let events_reader = Arc::clone(&events);
    let sid_reader = session_id.clone();
    let server_rx_reader = Arc::clone(&last_server_rx_ms);
    tokio::spawn(async move {
        let mut exit_code: Option<i32> = None;
        loop {
            if let Some(generation) = pacer.tick(&vt_reader, &cancel_reader).await {
                (events_reader)(CoreEvent::FrameDirty {
                    session_id: sid_reader.clone(),
                    generation,
                });
            }
            tokio::select! {
                biased;
                _ = cancel_reader.cancelled() => break,
                _ = pacer.wait() => {}
                msg = read_half.wait() => {
                    match msg {
                        Some(ChannelMsg::Data { data }) | Some(ChannelMsg::ExtendedData { data, .. }) => {
                            server_rx_reader.store(elapsed_ms_since(session_epoch), Ordering::Release);
                            pacer.advance(&vt_reader, &data);
                        }
                        Some(ChannelMsg::ExitStatus { exit_status }) => {
                            exit_code = Some(exit_status as i32);
                        }
                        Some(ChannelMsg::Eof) | Some(ChannelMsg::Close) | None => {
                            if !cancel_reader.is_cancelled() {
                                let gen = vt_reader.finish_stream();
                                if vt_reader.is_visible() {
                                    (events_reader)(CoreEvent::FrameDirty {
                                        session_id: sid_reader.clone(),
                                        generation: gen,
                                    });
                                }
                                emit_state(
                                    &events_reader,
                                    &sid_reader,
                                    SessionState::Exited,
                                    Some("远程终端已关闭".into()),
                                    exit_code,
                                    None,
                                );
                            }
                            break;
                        }
                        _ => {}
                    }
                }
            }
        }
        vt_reader.finish_stream();
    });

    let shared_handle = Arc::new(handle);
    spawn_ssh_keepalive_task(
        session_id.clone(),
        Arc::clone(&shared_handle),
        Some(Arc::clone(&vt)),
        Some(cmd_tx.clone()),
        keepalive_rx,
        cancel.clone(),
        session_epoch,
        Arc::clone(&last_user_activity_ms),
        Arc::clone(&last_server_rx_ms),
        Arc::clone(&activity_notify),
        Arc::clone(&events),
        Arc::clone(&diagnostics),
    );

    (events)(CoreEvent::FrameDirty {
        session_id: session_id.clone(),
        generation: vt.generation(),
    });

    Ok(Arc::new(LiveSshSession {
        info,
        vt: Some(vt),
        handle: shared_handle,
        cmd_tx: Some(cmd_tx),
        cancel,
        disconnected_token,
        remote_forwards,
        frame_interval_ns,
        host_keepalive_secs: AtomicU32::new(host_keepalive_secs),
        keepalive_tx,
        session_epoch,
        last_user_activity_ms,
        activity_notify,
    }))
}

async fn authenticate_handle(
    handle: &mut client::Handle<OrbitSshHandler>,
    username: &str,
    auth: AuthKind,
    password: Option<&str>,
    diagnostics: &DiagnosticLog,
) -> Result<(), SshError> {
    if auth == AuthKind::Agent && password.is_none() {
        return authenticate_via_agent(handle, username, diagnostics).await;
    }

    let Some(pwd) = password else {
        return Err(SshError::AuthFailed("请输入本次连接密码。".into()));
    };

    match handle.authenticate_password(username, pwd).await {
        Ok(AuthResult::Success) => return Ok(()),
        Ok(AuthResult::Failure { .. }) => {}
        Err(e) => {
            diagnostics.write("ssh-auth", &format!("password auth error: {e}"));
        }
    }

    // Fallback: single-prompt keyboard-interactive (common on Linux PAM sshd).
    if let Ok(KeyboardInteractiveAuthResponse::InfoRequest { prompts, .. }) = handle
        .authenticate_keyboard_interactive_start(username, None)
        .await
    {
        if prompts.len() == 1 && !prompts[0].echo {
            if let Ok(KeyboardInteractiveAuthResponse::Success) = handle
                .authenticate_keyboard_interactive_respond(vec![pwd.to_string()])
                .await
            {
                return Ok(());
            }
        }
    }

    Err(SshError::AuthFailed("SSH 密码认证失败，请重新输入密码。".into()))
}

async fn authenticate_via_agent(
    handle: &mut client::Handle<OrbitSshHandler>,
    username: &str,
    diagnostics: &DiagnosticLog,
) -> Result<(), SshError> {
    #[cfg(windows)]
    let mut agent = match AgentClient::connect_named_pipe(r"\\.\pipe\openssh-ssh-agent").await {
        Ok(c) => c.dynamic(),
        Err(_) => AgentClient::connect_pageant()
            .await
            .map_err(|_| {
                SshError::AuthFailed(
                    "OpenSSH Agent / Pageant 管道不可用，请启动 ssh-agent 或改用密码认证。".into(),
                )
            })?
            .dynamic(),
    };

    #[cfg(unix)]
    let mut agent = AgentClient::connect_env()
        .await
        .map_err(|_| {
            SshError::AuthFailed("未检测到可用 SSH_AUTH_SOCK，请先启动 ssh-agent 或改用密码认证。".into())
        })?
        .dynamic();

    if let Some(binding) = handle.agent_session_binding().cloned() {
        let _ = agent.bind_session(&binding, false).await;
    }

    let identities = agent
        .request_identities()
        .await
        .map_err(|e| SshError::AuthFailed(format!("读取 SSH Agent 密钥列表失败: {e}")))?;

    if identities.is_empty() {
        return Err(SshError::AuthFailed("SSH Agent 中未加载任何私钥。".into()));
    }

    let best_rsa = handle.best_supported_rsa_hash().await.ok().flatten().flatten();

    for identity in identities {
        let key = match identity {
            AgentIdentity::PublicKey { key, .. } => key,
            AgentIdentity::Certificate { certificate, .. } => {
                PublicKey::new(certificate.public_key().clone(), "")
            }
        };
        let hash_alg = if key.algorithm().is_rsa() { best_rsa } else { None };
        match handle
            .authenticate_publickey_with(username, key, hash_alg, &mut agent)
            .await
        {
            Ok(AuthResult::Success) => return Ok(()),
            Ok(AuthResult::Failure { .. }) => continue,
            Err(e) => {
                diagnostics.write("ssh-agent", &format!("agent sign failed: {e}"));
                continue;
            }
        }
    }

    Err(SshError::AuthFailed("SSH Agent 公钥认证均未通过。".into()))
}

fn emit_state(
    events: &EventSink,
    session_id: &str,
    state: SessionState,
    message: Option<String>,
    exit_code: Option<i32>,
    reason: Option<String>,
) {
    (events)(CoreEvent::SessionState(SessionStateEvent {
        session_id: session_id.to_string(),
        state,
        message,
        exit_code,
        reason,
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_core::vault::TestVault;
    use tokio::net::TcpListener;

    #[test]
    fn display_rates_use_fractional_millisecond_intervals() {
        assert_eq!(frame_interval_ns(144), 6_944_445);
        assert_eq!(frame_interval_ns(240), 4_166_667);
        assert_eq!(frame_interval_ns(0), frame_interval_ns(30));
        assert_eq!(frame_interval_ns(1000), frame_interval_ns(240));
    }

    #[tokio::test]
    async fn cancelling_in_flight_ssh_handshake_aborts_immediately() {
        let dir = std::env::temp_dir().join(format!("orbit_ssh_test_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = Arc::new(
            OrbitDb::open(&dir.join("orbit.sqlite"), Arc::new(TestVault)).unwrap(),
        );
        let diagnostics = Arc::new(DiagnosticLog::new(&dir));
        let trust = Arc::new(TrustBroker::new());
        let events: EventSink = Arc::new(|_| {});

        // Local TCP listener accepts connection and stalls banner so handshake hangs.
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_task = tokio::spawn(async move {
            let (_sock, _) = listener.accept().await.unwrap();
            tokio::time::sleep(Duration::from_secs(30)).await;
        });

        let cancel = CancellationToken::new();
        let cancel_trigger = cancel.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(40)).await;
            cancel_trigger.cancel();
        });

        let started = Instant::now();
        let res = connect_ssh_session(
            ConnectParams {
                session_id: Some("ssh-cancel-test".into()),
                host: Host {
                    id: String::new(),
                    name: "stalled-host".into(),
                    address: "127.0.0.1".into(),
                    port,
                    username: "root".into(),
                    auth: AuthKind::Password,
                    keepalive: 30,
                    group_id: None,
                    group: String::new(),
                    notes: String::new(),
                    favorite: false,
                    has_password: false,
                    last_used_at: None,
                    updated_at: String::new(),
                },
                password: Some("secret".into()),
                mode: "shell".into(),
                terminal_adapter: None,
                terminal_session: None,
                cols: 80,
                rows: 24,
                appearance: orbit_vt::themes::TerminalAppearance::from_theme("orbit-vivid"),
                frame_rate: 60,
                keepalive: SshKeepalivePolicy::default(),
                cancel: Some(cancel),
            },
            db,
            trust,
            events,
            diagnostics,
        )
        .await;

        assert!(matches!(res, Err(SshError::Cancelled)));
        assert!(started.elapsed() < Duration::from_secs(2));
        server_task.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn probe_ssh_node_reports_unreachable_port_with_clear_reason() {
        let dir = std::env::temp_dir().join(format!("orbit_ssh_probe_refused_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = Arc::new(
            OrbitDb::open(&dir.join("orbit.sqlite"), Arc::new(TestVault)).unwrap(),
        );
        let diagnostics = Arc::new(DiagnosticLog::new(&dir));

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let closed_port = listener.local_addr().unwrap().port();
        drop(listener);

        let outcome = probe_ssh_node(
            ProbeSshParams {
                address: "127.0.0.1".into(),
                port: closed_port,
                username: "root".into(),
                auth: AuthKind::Password,
                password: Some("secret".into()),
                trust_fingerprint: None,
                cancel: CancellationToken::new(),
            },
            db,
            diagnostics,
        )
        .await
        .unwrap();

        assert!(!outcome.tcp_reachable);
        assert!(!outcome.node_ok);
        assert!(outcome.session.is_none());
        assert!(outcome.node_message.contains("无法连接节点"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn probe_ssh_node_cancels_stalled_handshake_immediately() {
        let dir = std::env::temp_dir().join(format!("orbit_ssh_probe_cancel_{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = Arc::new(
            OrbitDb::open(&dir.join("orbit.sqlite"), Arc::new(TestVault)).unwrap(),
        );
        let diagnostics = Arc::new(DiagnosticLog::new(&dir));

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server_task = tokio::spawn(async move {
            let (_sock, _) = listener.accept().await.unwrap();
            tokio::time::sleep(Duration::from_secs(30)).await;
        });

        let cancel = CancellationToken::new();
        let cancel_trigger = cancel.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(40)).await;
            cancel_trigger.cancel();
        });

        let started = Instant::now();
        let res = probe_ssh_node(
            ProbeSshParams {
                address: "127.0.0.1".into(),
                port,
                username: "root".into(),
                auth: AuthKind::Password,
                password: Some("secret".into()),
                trust_fingerprint: None,
                cancel,
            },
            db,
            diagnostics,
        )
        .await;

        assert!(matches!(res, Err(SshError::Cancelled)));
        assert!(started.elapsed() < Duration::from_secs(2));
        server_task.abort();
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn keepalive_policy_resolves_host_vs_global_and_clamps_bounds() {
        let mut prefs = AppPreferences::default();
        prefs.ssh_keepalive_interval = 45;
        prefs.ssh_keepalive_override_host = false;
        prefs.ssh_keepalive_max_count = 5;
        prefs.ssh_keepalive_max_duration_minutes = 120;
        prefs.ssh_keepalive_anti_idle_nul = true;

        // Saved host retains its own interval when override is off.
        let saved = SshKeepalivePolicy::from_preferences(90, true, &prefs);
        assert_eq!(saved.interval_ms, 90_000);
        assert_eq!(saved.max_count, 5);
        assert_eq!(saved.max_duration_ms, 120 * 60_000);
        assert!(saved.anti_idle_nul);

        // Quick-connect uses global interval even when override is off.
        let quick = SshKeepalivePolicy::from_preferences(90, false, &prefs);
        assert_eq!(quick.interval_ms, 45_000);

        // Enabling override forces saved hosts onto global interval.
        prefs.ssh_keepalive_override_host = true;
        let overridden = SshKeepalivePolicy::from_preferences(90, true, &prefs);
        assert_eq!(overridden.interval_ms, 45_000);

        // Out-of-range inputs are strictly clamped.
        prefs.ssh_keepalive_interval = 99_999;
        prefs.ssh_keepalive_max_count = 99;
        prefs.ssh_keepalive_max_duration_minutes = 99_999;
        let clamped = SshKeepalivePolicy::from_preferences(99_999, true, &prefs);
        assert_eq!(clamped.interval_ms, u64::from(MAX_KEEPALIVE_SECS) * 1000);
        assert_eq!(clamped.max_count, MAX_KEEPALIVE_COUNT);
        assert_eq!(
            clamped.max_duration_ms,
            u64::from(MAX_KEEPALIVE_DURATION_MINUTES) * 60_000
        );
    }

    #[tokio::test]
    async fn keepalive_loop_supports_live_updates_idle_expiry_and_anti_idle_nul() {
        let (policy_tx, policy_rx) = watch::channel(SshKeepalivePolicy {
            interval_ms: 0,
            max_count: 3,
            max_duration_ms: 0,
            anti_idle_nul: false,
        });
        let cancel = CancellationToken::new();
        let epoch = Instant::now();
        let last_user = Arc::new(AtomicU64::new(0));
        let last_rx = Arc::new(AtomicU64::new(0));
        let notify = Arc::new(Notify::new());
        let pings = Arc::new(AtomicU32::new(0));
        let nuls = Arc::new(AtomicU32::new(0));
        let disconnects = Arc::new(AtomicU32::new(0));

        let pings_c = Arc::clone(&pings);
        let nuls_c = Arc::clone(&nuls);
        let disc_c = Arc::clone(&disconnects);
        let task = tokio::spawn(run_keepalive_loop(
            policy_rx,
            cancel.clone(),
            epoch,
            Arc::clone(&last_user),
            Arc::clone(&last_rx),
            Arc::clone(&notify),
            move || {
                let p = Arc::clone(&pings_c);
                async move {
                    p.fetch_add(1, Ordering::Relaxed);
                    Ok(())
                }
            },
            move || {
                nuls_c.fetch_add(1, Ordering::Relaxed);
            },
            move |_, _| {
                disc_c.fetch_add(1, Ordering::Relaxed);
            },
        ));

        // Disabled -> zero pings.
        tokio::time::sleep(Duration::from_millis(60)).await;
        assert_eq!(pings.load(Ordering::Relaxed), 0);
        assert_eq!(nuls.load(Ordering::Relaxed), 0);

        // Live-enable with anti-idle NUL and a 90ms idle expiry window.
        last_user.store(elapsed_ms_since(epoch), Ordering::Release);
        policy_tx
            .send(SshKeepalivePolicy {
                interval_ms: 25,
                max_count: 3,
                max_duration_ms: 95,
                anti_idle_nul: true,
            })
            .unwrap();
        tokio::time::sleep(Duration::from_millis(140)).await;
        let count_after_expiry = pings.load(Ordering::Relaxed);
        assert!(count_after_expiry >= 1, "expected at least 1 ping before expiry");
        assert!(
            nuls.load(Ordering::Relaxed) >= 1,
            "expected anti-idle NUL to fire when enabled"
        );
        assert_eq!(disconnects.load(Ordering::Relaxed), 0);

        // Once expired, no further pings are emitted while idle.
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(
            pings.load(Ordering::Relaxed),
            count_after_expiry,
            "keepalive must pause after idle max_duration_ms"
        );

        // New user activity resumes keepalive immediately.
        last_user.store(elapsed_ms_since(epoch), Ordering::Release);
        notify.notify_one();
        tokio::time::sleep(Duration::from_millis(70)).await;
        assert!(
            pings.load(Ordering::Relaxed) > count_after_expiry,
            "keepalive should resume after user activity"
        );

        cancel.cancel();
        let _ = task.await;
    }

    #[tokio::test]
    async fn keepalive_loop_disconnects_after_max_missed_pings_and_respects_zero_unlimited() {
        // 1. max_count = 2 -> disconnects after 2 consecutive stalled pings.
        let (_tx, rx) = watch::channel(SshKeepalivePolicy {
            interval_ms: 25,
            max_count: 2,
            max_duration_ms: 0,
            anti_idle_nul: false,
        });
        let cancel = CancellationToken::new();
        let timed_out = Arc::new(AtomicU32::new(0));
        let timed_out_c = Arc::clone(&timed_out);
        run_keepalive_loop(
            rx,
            cancel.clone(),
            Instant::now(),
            Arc::new(AtomicU64::new(0)),
            Arc::new(AtomicU64::new(0)),
            Arc::new(Notify::new()),
            || async {
                std::future::pending::<()>().await;
                Ok(())
            },
            || {},
            move |missed, _| {
                timed_out_c.store(missed, Ordering::Relaxed);
            },
        )
        .await;
        assert_eq!(timed_out.load(Ordering::Relaxed), 2);

        // 2. max_count = 0 -> probes without disconnecting even on stalled pings.
        let (_tx0, rx0) = watch::channel(SshKeepalivePolicy {
            interval_ms: 20,
            max_count: 0,
            max_duration_ms: 0,
            anti_idle_nul: false,
        });
        let cancel0 = CancellationToken::new();
        let probes0 = Arc::new(AtomicU32::new(0));
        let probes0_c = Arc::clone(&probes0);
        let disc0 = Arc::new(AtomicU32::new(0));
        let disc0_c = Arc::clone(&disc0);
        let h = tokio::spawn(run_keepalive_loop(
            rx0,
            cancel0.clone(),
            Instant::now(),
            Arc::new(AtomicU64::new(0)),
            Arc::new(AtomicU64::new(0)),
            Arc::new(Notify::new()),
            move || {
                let p = Arc::clone(&probes0_c);
                async move {
                    p.fetch_add(1, Ordering::Relaxed);
                    std::future::pending::<()>().await;
                    Ok(())
                }
            },
            || {},
            move |_, _| {
                disc0_c.fetch_add(1, Ordering::Relaxed);
            },
        ));
        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(probes0.load(Ordering::Relaxed) >= 2);
        assert_eq!(disc0.load(Ordering::Relaxed), 0);
        cancel0.cancel();
        let _ = h.await;
    }
}
