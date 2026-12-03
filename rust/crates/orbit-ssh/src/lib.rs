use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::{Duration, Instant};

use orbit_core::db::OrbitDb;
use orbit_core::diagnostics::DiagnosticLog;
use orbit_core::known_hosts::{
    append_openssh_known_host, default_openssh_known_hosts_path, fingerprint_from_key_bytes,
    format_host_for_known_hosts, lookup_openssh_known_host,
};
use orbit_core::models::{
    AuthKind, CoreEvent, Host, HostTrustChallenge, SessionInfo, SessionState, SessionStateEvent,
    MAX_INPUT_BYTES_PER_SEC,
};
use orbit_core::validation::{normalize_ssh_host, resolve_keepalive_interval_ms};
use orbit_vt::{ClipboardStoreCallback, HeadlessTerminal, PtyReplyCallback};
use parking_lot::Mutex;
use russh::client::{self, AuthResult, KeyboardInteractiveAuthResponse};
use russh::keys::agent::client::AgentClient;
use russh::keys::agent::AgentIdentity;
use russh::keys::{PublicKey, PublicKeyBase64, PublicKeyOrCertificate};
use russh::{ChannelMsg, ChannelStream, SshId};
use thiserror::Error;
use tokio::sync::{mpsc, oneshot, watch, Mutex as AsyncMutex};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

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
}

#[derive(Debug)]
enum ShellCmd {
    Input(Vec<u8>, Option<oneshot::Sender<()>>),
    Resize(u16, u16),
}

pub struct LiveSshSession {
    pub info: SessionInfo,
    pub vt: Option<Arc<HeadlessTerminal>>,
    handle: Arc<AsyncMutex<client::Handle<OrbitSshHandler>>>,
    cmd_tx: Option<mpsc::Sender<ShellCmd>>,
    cancel: CancellationToken,
    frame_interval_ns: Arc<std::sync::atomic::AtomicU64>,
}

fn frame_interval_ns(fps: u16) -> u64 {
    1_000_000_000u64.div_ceil(u64::from(fps.clamp(30, 240)))
}

impl LiveSshSession {
    pub async fn send_input(&self, data: Vec<u8>) -> Result<(), SshError> {
        let Some(tx) = &self.cmd_tx else {
            return Err(SshError::Channel("该会话不包含交互式终端".into()));
        };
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
            tx.send(ShellCmd::Resize(clamped_cols, clamped_rows))
                .await
                .map_err(|_| SshError::Channel("终端写入通道已关闭".into()))?;
        }
        Ok(true)
    }

    pub fn set_frame_rate(&self, fps: u16) {
        let interval = frame_interval_ns(fps);
        self.frame_interval_ns
            .store(interval, std::sync::atomic::Ordering::Relaxed);
    }

    /// Opens a multiplexed SFTP subsystem stream over this existing SSH connection.
    pub async fn open_sftp_stream(&self) -> Result<ChannelStream<client::Msg>, SshError> {
        self.open_sftp_stream_with_cancel(&self.cancel).await
    }

    pub async fn open_sftp_stream_with_cancel(
        &self,
        cancel: &CancellationToken,
    ) -> Result<ChannelStream<client::Msg>, SshError> {
        let open_channel_fut = async {
            let guard = self.handle.lock().await;
            guard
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

    pub async fn close(&self) {
        self.cancel.cancel();
        let _ = tokio::time::timeout(Duration::from_secs(1), async {
            let guard = self.handle.lock().await;
            let _ = guard
                .disconnect(russh::Disconnect::ByApplication, "closed", "en")
                .await;
        })
        .await;
    }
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
    let handler = OrbitSshHandler {
        address: address.clone(),
        port,
        db: Arc::clone(&db),
        policy: HostKeyPolicy::Probe {
            trust_fingerprint: params.trust_fingerprint.clone(),
            observed: Arc::clone(&observed),
        },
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
                handle: Arc::new(AsyncMutex::new(handle)),
                cmd_tx: None,
                cancel: params.cancel,
                frame_interval_ns: Arc::new(std::sync::atomic::AtomicU64::new(
                    frame_interval_ns(60),
                )),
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
    pub cols: u16,
    pub rows: u16,
    pub appearance: orbit_vt::themes::TerminalAppearance,
    pub frame_rate: u16,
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
    let keepalive_ms = resolve_keepalive_interval_ms(params.host.keepalive);

    emit_state(
        &events,
        &session_id,
        SessionState::Connecting,
        Some(format!("正在连接 {address}:{port}...")),
        None,
        None,
    );

    let mut config = client::Config {
        client_id: SshId::Standard(Cow::Borrowed("SSH-2.0-GraphiteOrbit_2.0")),
        nodelay: true,
        window_size: 8 * 1024 * 1024,
        maximum_packet_size: 65536,
        keepalive_interval: if keepalive_ms > 0 {
            Some(Duration::from_millis(keepalive_ms))
        } else {
            None
        },
        keepalive_max: 3,
        ..Default::default()
    };
    config.inactivity_timeout = None;

    let (handshake_deadline, deadlines) = watch::channel(tokio::time::Instant::now() + HANDSHAKE_BUDGET);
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

    let frame_interval_ns = Arc::new(std::sync::atomic::AtomicU64::new(
        frame_interval_ns(params.frame_rate),
    ));

    if params.mode == "sftp" {
        if cancel.is_cancelled() {
            let _ = handle
                .disconnect(russh::Disconnect::ByApplication, "cancelled", "en")
                .await;
            return Err(SshError::Cancelled);
        }
        emit_state(
            &events,
            &session_id,
            SessionState::Running,
            Some("SFTP 独立会话已就绪".into()),
            None,
            None,
        );
        return Ok(Arc::new(LiveSshSession {
            info,
            vt: None,
            handle: Arc::new(AsyncMutex::new(handle)),
            cmd_tx: None,
            cancel,
            frame_interval_ns,
        }));
    }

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

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<ShellCmd>(256);
    let reply_tx = cmd_tx.clone();
    let pty_reply: PtyReplyCallback = Arc::new(move |reply: String| {
        let _ = reply_tx.try_send(ShellCmd::Input(reply.into_bytes(), None));
    });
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

    let (mut read_half, write_half) = channel.split();

    // Writer task with 1 MiB/s UTF-8 input rate guard.
    let cancel_writer = cancel.clone();
    emit_state(&events, &session_id, SessionState::Running, None, None, None);
    tokio::spawn(async move {
        let mut window_start = Instant::now();
        let mut window_bytes = 0usize;
        loop {
            tokio::select! {
                _ = cancel_writer.cancelled() => break,
                cmd = cmd_rx.recv() => {
                    let Some(cmd) = cmd else { break };
                    match cmd {
                        ShellCmd::Input(bytes, done) => {
                            let mut write_failed = false;
                            for chunk in bytes.chunks(16 * 1024) {
                                let window = Duration::from_secs(1);
                                if window_bytes + chunk.len() > MAX_INPUT_BYTES_PER_SEC {
                                    tokio::select! {
                                        _ = cancel_writer.cancelled() => return,
                                        _ = tokio::time::sleep(window.saturating_sub(window_start.elapsed())) => {}
                                    }
                                }
                                if window_start.elapsed() >= window {
                                    window_start = Instant::now();
                                    window_bytes = 0;
                                }
                                window_bytes += chunk.len();
                                if cancel_writer.is_cancelled() {
                                    write_failed = true;
                                    break;
                                }
                                let write = tokio::select! {
                                    _ = cancel_writer.cancelled() => return,
                                    write = write_half.data(chunk) => write,
                                };
                                if write.is_err() {
                                    write_failed = true;
                                    break;
                                }
                                if bytes.len() > 16 * 1024 {
                                    tokio::task::yield_now().await;
                                }
                            }
                            if write_failed {
                                break;
                            }
                            if let Some(done) = done {
                                let _ = done.send(());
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
            }
        }
    });

    // Reader task: continuously advances the headless VT state machine even when
    // the window is minimized to tray — zero backlog, zero wake flood!
    let vt_reader = Arc::clone(&vt);
    let cancel_reader = cancel.clone();
    let events_reader = Arc::clone(&events);
    let sid_reader = session_id.clone();
    let frame_interval_reader = Arc::clone(&frame_interval_ns);
    tokio::spawn(async move {
        let mut next_frame = tokio::time::Instant::now();
        let mut pending_frame = false;
        let mut sync_deadline: Option<tokio::time::Instant> = None;
        let mut bg_window_start = Instant::now();
        let mut bg_window_bytes = 0usize;
        let mut exit_code: Option<i32> = None;

        loop {
            tokio::select! {
                biased;
                _ = cancel_reader.cancelled() => break,
                _ = async {
                    match sync_deadline {
                        Some(dl) => tokio::time::sleep_until(dl).await,
                        None => std::future::pending::<()>().await,
                    }
                }, if sync_deadline.is_some() => {
                    sync_deadline = None;
                    if let Some(gen) = vt_reader.flush_expired_sync() {
                        if vt_reader.is_visible() {
                            (events_reader)(CoreEvent::FrameDirty {
                                session_id: sid_reader.clone(),
                                generation: gen,
                            });
                            next_frame = tokio::time::Instant::now() + Duration::from_nanos(
                                frame_interval_reader.load(std::sync::atomic::Ordering::Relaxed)
                            );
                        }
                    }
                }
                _ = tokio::time::sleep_until(next_frame), if pending_frame => {
                    pending_frame = false;
                    if vt_reader.is_visible() {
                        (events_reader)(CoreEvent::FrameDirty {
                            session_id: sid_reader.clone(),
                            generation: vt_reader.generation(),
                        });
                        let interval = Duration::from_nanos(frame_interval_reader.load(std::sync::atomic::Ordering::Relaxed));
                        let now = tokio::time::Instant::now();
                        next_frame += interval;
                        if next_frame <= now {
                            next_frame = now + interval;
                        }
                    }
                }
                msg = read_half.wait() => {
                    match msg {
                        Some(ChannelMsg::Data { data }) | Some(ChannelMsg::ExtendedData { data, .. }) => {
                            let outcome = vt_reader.advance_stream(&data);
                            sync_deadline = outcome.sync_deadline.map(tokio::time::Instant::from_std);
                            if outcome.dirty && vt_reader.is_visible() {
                                pending_frame = true;
                            }
                            if !vt_reader.is_visible() {
                                // Cap CPU on adversarial background floods (>4 MiB/s) while keeping
                                // normal builds & AI agents running unthrottled.
                                if bg_window_start.elapsed() >= Duration::from_secs(1) {
                                    bg_window_start = Instant::now();
                                    bg_window_bytes = 0;
                                }
                                bg_window_bytes += data.len();
                                if bg_window_bytes > 4 * 1024 * 1024 {
                                    tokio::time::sleep(Duration::from_millis(8)).await;
                                }
                            }
                            tokio::task::yield_now().await;
                        }
                        Some(ChannelMsg::ExitStatus { exit_status }) => {
                            exit_code = Some(exit_status as i32);
                        }
                        Some(ChannelMsg::Eof) | Some(ChannelMsg::Close) | None => {
                            if !cancel_reader.is_cancelled() {
                                let _ = vt_reader.flush_expired_sync();
                                let gen = vt_reader.generation();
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
    });

    (events)(CoreEvent::FrameDirty {
        session_id: session_id.clone(),
        generation: vt.generation(),
    });

    Ok(Arc::new(LiveSshSession {
        info,
        vt: Some(vt),
        handle: Arc::new(AsyncMutex::new(handle)),
        cmd_tx: Some(cmd_tx),
        cancel,
        frame_interval_ns,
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
                    group: String::new(),
                    notes: String::new(),
                    favorite: false,
                    has_password: false,
                    last_used_at: None,
                    updated_at: String::new(),
                },
                password: Some("secret".into()),
                mode: "shell".into(),
                cols: 80,
                rows: 24,
                appearance: orbit_vt::themes::TerminalAppearance::from_theme("orbit-vivid"),
                frame_rate: 60,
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
}
