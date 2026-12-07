pub mod detect;

#[cfg(unix)]
mod pty_unix;
#[cfg(windows)]
mod pty_windows;

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use orbit_core::models::{
    CoreEvent, LocalShellProfile, SessionInfo, SessionState, SessionStateEvent,
    MAX_INPUT_BYTES_PER_SEC,
};
use orbit_vt::themes::TerminalAppearance;
use orbit_vt::{ClipboardStoreCallback, HeadlessTerminal, PtyReplyCallback};
use thiserror::Error;
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

pub use detect::{detect_local_shells, parse_wsl_distro_output};

#[cfg(unix)]
use pty_unix::NativePty;
#[cfg(windows)]
use pty_windows::NativePty;

#[cfg(windows)]
pub use pty_windows::{build_windows_command_line, quote_windows_arg};

#[derive(Debug, Error)]
pub enum LocalError {
    #[error("{0}")]
    Spawn(String),
    #[error("{0}")]
    Io(String),
    #[error("本地终端启动已取消")]
    Cancelled,
}

pub type EventSink = Arc<dyn Fn(CoreEvent) + Send + Sync>;

pub struct PtySpawnRequest {
    pub executable: String,
    pub args: Vec<String>,
    pub env: BTreeMap<String, String>,
    pub cwd: Option<String>,
    pub cols: u16,
    pub rows: u16,
}

pub struct LocalConnectParams {
    pub session_id: Option<String>,
    pub profile: LocalShellProfile,
    pub cwd_override: Option<String>,
    pub cols: u16,
    pub rows: u16,
    pub appearance: TerminalAppearance,
    pub frame_rate: u16,
    pub cancel: Option<CancellationToken>,
}

enum LocalCmd {
    Input(Vec<u8>, Option<oneshot::Sender<()>>),
    Resize(u16, u16),
}

pub struct LiveLocalSession {
    pub info: SessionInfo,
    pub vt: Arc<HeadlessTerminal>,
    pty: Arc<NativePty>,
    cmd_tx: mpsc::Sender<LocalCmd>,
    cancel: CancellationToken,
    frame_interval_ns: Arc<AtomicU64>,
}

fn frame_interval_ns(fps: u16) -> u64 {
    1_000_000_000u64.div_ceil(u64::from(fps.clamp(30, 240)))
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

impl LiveLocalSession {
    pub async fn send_input(&self, data: Vec<u8>) -> Result<(), LocalError> {
        let (done, written) = oneshot::channel();
        self.cmd_tx
            .send(LocalCmd::Input(data, Some(done)))
            .await
            .map_err(|_| LocalError::Io("本地终端写入通道已关闭".into()))?;
        written
            .await
            .map_err(|_| LocalError::Io("本地终端输入未完整写入".into()))
    }

    pub async fn resize(&self, cols: u16, rows: u16) -> Result<bool, LocalError> {
        let clamped_cols = cols.clamp(10, 500);
        let clamped_rows = rows.clamp(4, 200);
        if self.vt.resize_if_changed(clamped_cols, clamped_rows).is_none() {
            return Ok(false);
        }
        let _ = self
            .cmd_tx
            .send(LocalCmd::Resize(clamped_cols, clamped_rows))
            .await;
        Ok(true)
    }

    pub fn set_frame_rate(&self, fps: u16) {
        self.frame_interval_ns
            .store(frame_interval_ns(fps), Ordering::Relaxed);
    }

    pub async fn close(&self) {
        self.cancel.cancel();
        let pty = Arc::clone(&self.pty);
        let _ = tokio::task::spawn_blocking(move || {
            pty.close();
        })
        .await;
    }
}

/// Spawns a native OS PTY (ConPTY on Windows, POSIX PTY on Linux/macOS/Android)
/// wired directly to `HeadlessTerminal` (`orbit-vt`) for GPU-accelerated rendering.
pub async fn open_local_session(
    params: LocalConnectParams,
    events: EventSink,
) -> Result<Arc<LiveLocalSession>, LocalError> {
    let session_id = params
        .session_id
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let cancel = params.cancel.unwrap_or_default();
    if cancel.is_cancelled() {
        return Err(LocalError::Cancelled);
    }

    let profile = params.profile;
    let cols = params.cols.clamp(20, 500);
    let rows = params.rows.clamp(5, 200);
    let cwd = params
        .cwd_override
        .filter(|s| !s.trim().is_empty())
        .or_else(|| profile.cwd.clone());

    emit_state(
        &events,
        &session_id,
        SessionState::Connecting,
        Some(format!("正在启动 {}...", profile.name)),
        None,
        None,
    );

    let spawn_req = PtySpawnRequest {
        executable: profile.executable.clone(),
        args: profile.args.clone(),
        env: profile.env.clone(),
        cwd,
        cols,
        rows,
    };

    let (pty, mut reader) = tokio::task::spawn_blocking(move || NativePty::spawn(&spawn_req))
        .await
        .map_err(|e| LocalError::Spawn(format!("启动本地终端线程异常: {e}")))??;

    if cancel.is_cancelled() {
        pty.close();
        return Err(LocalError::Cancelled);
    }

    let pty = Arc::new(pty);
    let frame_interval = Arc::new(AtomicU64::new(frame_interval_ns(params.frame_rate)));
    let (cmd_tx, mut cmd_rx) = mpsc::channel::<LocalCmd>(128);

    // Wire VT terminal reply callback (DA1, DSR cursor position reports needed by
    // PowerShell PSReadLine, Vim, WSL, fzf, etc.) straight back to PTY stdin.
    let reply_tx = cmd_tx.clone();
    let pty_reply: PtyReplyCallback = Arc::new(move |reply: String| {
        let _ = reply_tx.try_send(LocalCmd::Input(reply.into_bytes(), None));
    });

    // Wire OSC 52 clipboard sync identically to SSH sessions.
    let clip_events = Arc::clone(&events);
    let clip_sid = session_id.clone();
    let clipboard_cb: ClipboardStoreCallback = Arc::new(move |text: String| {
        (clip_events)(CoreEvent::TerminalClipboard {
            session_id: clip_sid.clone(),
            text,
        });
    });

    let vt = Arc::new(HeadlessTerminal::new_with_callbacks(
        cols,
        rows,
        params.appearance,
        Some(pty_reply),
        Some(clipboard_cb),
    ));

    // Dedicated writer task forwarding keystrokes & resizes to the native PTY.
    let pty_writer = Arc::clone(&pty);
    let cancel_writer = cancel.clone();
    tokio::spawn(async move {
        let mut window_start = Instant::now();
        let mut window_bytes = 0usize;
        loop {
            tokio::select! {
                _ = cancel_writer.cancelled() => break,
                cmd = cmd_rx.recv() => {
                    let Some(cmd) = cmd else { break };
                    match cmd {
                        LocalCmd::Input(bytes, done) => {
                            let mut failed = false;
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
                                let pty_w = Arc::clone(&pty_writer);
                                let owned = chunk.to_vec();
                                let res = tokio::task::spawn_blocking(move || pty_w.write_all(&owned)).await;
                                if !matches!(res, Ok(Ok(()))) {
                                    failed = true;
                                    break;
                                }
                            }
                            if failed {
                                break;
                            }
                            if let Some(done) = done {
                                let _ = done.send(());
                            }
                        }
                        LocalCmd::Resize(c, r) => {
                            let pty_r = Arc::clone(&pty_writer);
                            let _ = tokio::task::spawn_blocking(move || {
                                let _ = pty_r.resize(c, r);
                            })
                            .await;
                        }
                    }
                }
            }
        }
    });

    // Dedicated blocking OS reader thread streams raw PTY bytes into a bounded
    // async channel so the Tokio reader task keeps zero-backlog frame pacing.
    enum PtyChunk {
        Data(Vec<u8>),
        Eof(Option<i32>),
    }
    let (out_tx, mut out_rx) = mpsc::channel::<PtyChunk>(64);
    std::thread::Builder::new()
        .name(format!("orbit-pty-read-{}", &session_id[..session_id.len().min(8)]))
        .spawn(move || {
            let mut buf = vec![0u8; 16 * 1024];
            loop {
                match reader.read_chunk(&mut buf) {
                    Ok(0) => {
                        let code = reader.wait_exit_code();
                        let _ = out_tx.blocking_send(PtyChunk::Eof(code));
                        break;
                    }
                    Ok(n) => {
                        if out_tx.blocking_send(PtyChunk::Data(buf[..n].to_vec())).is_err() {
                            break;
                        }
                    }
                    Err(_) => {
                        let code = reader.wait_exit_code();
                        let _ = out_tx.blocking_send(PtyChunk::Eof(code));
                        break;
                    }
                }
            }
        })
        .map_err(|e| {
            pty.close();
            LocalError::Spawn(format!("创建本地终端读取线程失败: {e}"))
        })?;

    let vt_reader = Arc::clone(&vt);
    let cancel_reader = cancel.clone();
    let events_reader = Arc::clone(&events);
    let sid_reader = session_id.clone();
    let frame_interval_reader = Arc::clone(&frame_interval);

    emit_state(&events, &session_id, SessionState::Running, None, None, None);

    tokio::spawn(async move {
        let mut next_frame = tokio::time::Instant::now();
        let mut pending_frame = false;
        let mut sync_deadline: Option<tokio::time::Instant> = None;
        let mut bg_window_start = Instant::now();
        let mut bg_window_bytes = 0usize;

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
                                frame_interval_reader.load(Ordering::Relaxed)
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
                        let interval = Duration::from_nanos(frame_interval_reader.load(Ordering::Relaxed));
                        let now = tokio::time::Instant::now();
                        next_frame += interval;
                        if next_frame <= now {
                            next_frame = now + interval;
                        }
                    }
                }
                chunk = out_rx.recv() => {
                    match chunk {
                        Some(PtyChunk::Data(data)) => {
                            let outcome = vt_reader.advance_stream(&data);
                            sync_deadline = outcome.sync_deadline.map(tokio::time::Instant::from_std);
                            if outcome.dirty && vt_reader.is_visible() {
                                pending_frame = true;
                            }
                            if !vt_reader.is_visible() {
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
                        Some(PtyChunk::Eof(code)) => {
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
                                    Some("本地终端进程已退出".into()),
                                    code,
                                    None,
                                );
                            }
                            break;
                        }
                        None => {
                            if !cancel_reader.is_cancelled() {
                                emit_state(
                                    &events_reader,
                                    &sid_reader,
                                    SessionState::Exited,
                                    Some("本地终端进程已退出".into()),
                                    None,
                                    None,
                                );
                            }
                            break;
                        }
                    }
                }
            }
        }
    });

    (events)(CoreEvent::FrameDirty {
        session_id: session_id.clone(),
        generation: vt.generation(),
    });

    let info = SessionInfo {
        id: session_id,
        host_id: None,
        title: profile.name,
        address: profile.executable,
        port: 0,
        username: profile.badge,
        mode: "local".into(),
    };

    Ok(Arc::new(LiveLocalSession {
        info,
        vt,
        pty,
        cmd_tx,
        cancel,
        frame_interval_ns: frame_interval,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_wsl_utf16le_and_utf8_output_and_filters_helpers() {
        let mut utf16 = vec![0xFFu8, 0xFEu8];
        for unit in "Ubuntu-24.04\r\ndocker-desktop\r\ndocker-desktop-data\r\nDebian\r\n"
            .encode_utf16()
        {
            utf16.extend_from_slice(&unit.to_le_bytes());
        }
        assert_eq!(
            parse_wsl_distro_output(&utf16),
            vec!["Ubuntu-24.04".to_string(), "Debian".to_string()]
        );

        let utf8 = b"* Ubuntu-26.04\nArch\ndocker-desktop\n";
        assert_eq!(
            parse_wsl_distro_output(utf8),
            vec!["Ubuntu-26.04".to_string(), "Arch".to_string()]
        );

        let error_msg = b"Windows Subsystem for Linux has no installed distributions.\r\n";
        assert!(parse_wsl_distro_output(error_msg).is_empty());
    }

    #[test]
    fn detects_at_least_one_local_shell_on_host_machine() {
        let shells = detect_local_shells();
        assert!(!shells.is_empty(), "should detect at least one local shell");
        assert!(
            shells.iter().filter(|s| s.is_default).count() == 1,
            "exactly one shell should be marked default"
        );
        for shell in &shells {
            println!(
                "detected local shell: id={} badge={} name={} default={} exe={} args={:?}",
                shell.id, shell.badge, shell.name, shell.is_default, shell.executable, shell.args
            );
            assert!(!shell.id.is_empty());
            assert!(!shell.name.is_empty());
            assert!(!shell.badge.is_empty());
            assert!(!shell.executable.is_empty());
        }
    }

    #[cfg(windows)]
    #[test]
    fn quotes_windows_arguments_safely() {
        assert_eq!(
            quote_windows_arg(r"C:\Program Files\Git\bin\bash.exe"),
            r#""C:\Program Files\Git\bin\bash.exe""#
        );
        assert_eq!(quote_windows_arg("-NoLogo"), "-NoLogo");
        assert_eq!(
            build_windows_command_line(r"C:\Program Files\PowerShell\7\pwsh.exe", &["-NoLogo".into()]),
            r#""C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo"#
        );
    }

    #[tokio::test]
    async fn spawns_real_local_pty_executes_command_and_exits_cleanly() {
        let shells = detect_local_shells();
        #[cfg(windows)]
        let profile = shells
            .iter()
            .find(|s| s.id == "cmd")
            .cloned()
            .unwrap_or_else(|| shells[0].clone());
        #[cfg(not(windows))]
        let profile = shells[0].clone();

        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<CoreEvent>();
        let events: EventSink = Arc::new(move |ev| {
            let _ = tx.send(ev);
        });

        let session = open_local_session(
            LocalConnectParams {
                session_id: Some("local-test-1".into()),
                profile,
                cwd_override: None,
                cols: 100,
                rows: 30,
                appearance: TerminalAppearance::from_theme("orbit-vivid"),
                frame_rate: 60,
                cancel: None,
            },
            events,
        )
        .await
        .expect("local PTY should spawn");

        assert!(session.resize(110, 32).await.expect("resize should succeed"));
        assert!(
            !session
                .resize(110, 32)
                .await
                .expect("idempotent resize should succeed"),
            "identical resize dimensions should be ignored without signaling PTY"
        );
        session
            .send_input(b"echo ORBIT_LOCAL_PTY_OK\r\n".to_vec())
            .await
            .expect("write should succeed");

        // Wait up to 4 seconds for our echoed token to appear in the VT buffer.
        let deadline = Instant::now() + Duration::from_secs(4);
        let mut saw_output = false;
        while Instant::now() < deadline {
            session.vt.select_all();
            let text = session.vt.extract_selection_text();
            if text.contains("ORBIT_LOCAL_PTY_OK") {
                saw_output = true;
                break;
            }
            let _ = tokio::time::timeout(Duration::from_millis(80), rx.recv()).await;
        }
        assert!(saw_output, "expected echoed token in local VT output");

        // Exit cleanly and ensure session closes without hanging.
        let _ = session.send_input(b"exit\r\n".to_vec()).await;
        tokio::time::sleep(Duration::from_millis(120)).await;
        session.close().await;
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn unix_pty_restores_sigpipe_and_closes_extra_slave_fd() {
        let profile = LocalShellProfile {
            id: "sh".into(),
            name: "sh".into(),
            kind: "sh".into(),
            badge: "SH".into(),
            executable: "/bin/sh".into(),
            args: Vec::new(),
            env: std::collections::BTreeMap::new(),
            cwd: Some("/tmp".into()),
            platform: "linux".into(),
            description: "/bin/sh".into(),
            is_default: true,
        };
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<CoreEvent>();
        let events: EventSink = Arc::new(move |ev| {
            let _ = tx.send(ev);
        });
        let session = open_local_session(
            LocalConnectParams {
                session_id: Some("linux-pty-hygiene".into()),
                profile,
                cwd_override: None,
                cols: 100,
                rows: 30,
                appearance: TerminalAppearance::from_theme("orbit-vivid"),
                frame_rate: 60,
                cancel: None,
            },
            events,
        )
        .await
        .expect("sh PTY should spawn");

        // Verify SIGPIPE terminates upstream writer cleanly and no extra /dev/pts/* fd leaks.
        // Split marker literals so local PTY command echo does not satisfy the wait loop.
        session
            .send_input(
                b"yes x | head -n 2 >/dev/null; printf 'PTS''_CNT=%s\\nSIG''_IGN=%s\\n' \"$(ls -l /proc/$$/fd 2>/dev/null | grep -c /dev/pts/)\" \"$(awk '/SigIgn/{print $2}' /proc/$$/status)\"\r\n"
                    .to_vec(),
            )
            .await
            .expect("write should succeed");

        let deadline = Instant::now() + Duration::from_secs(4);
        let mut captured = String::new();
        while Instant::now() < deadline {
            session.vt.select_all();
            captured = session.vt.extract_selection_text();
            if captured.lines().any(|l| l.trim().starts_with("PTS_CNT="))
                && captured.lines().any(|l| l.trim().starts_with("SIG_IGN="))
            {
                break;
            }
            let _ = tokio::time::timeout(Duration::from_millis(60), rx.recv()).await;
        }
        let pts_count = captured
            .lines()
            .find_map(|line| line.trim().strip_prefix("PTS_CNT="))
            .map(str::trim);
        assert_eq!(
            pts_count,
            Some("3"),
            "expected only stdin/stdout/stderr pointing at /dev/pts, got:\n{captured}"
        );
        // Bit 12 (0x1000) is SIGPIPE (signal 13).
        let sigign_hex = captured
            .lines()
            .find_map(|line| line.trim().strip_prefix("SIG_IGN="))
            .and_then(|v| u64::from_str_radix(v.trim(), 16).ok())
            .expect("should print SigIgn mask");
        assert_eq!(
            sigign_hex & (1u64 << 12),
            0,
            "SIGPIPE must not be ignored in child shell (SigIgn={sigign_hex:#x})"
        );
        session.close().await;
    }
}
