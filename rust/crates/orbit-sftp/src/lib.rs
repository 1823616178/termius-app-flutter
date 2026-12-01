pub mod preview;
pub mod rate_limiter;
mod transfer_slots;

use futures_util::stream::{self, StreamExt, TryStreamExt};
use transfer_slots::TransferSlots;
pub use transfer_slots::MAX_CONCURRENT_FILES;

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::io::SeekFrom;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, LazyLock, Weak};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use orbit_core::models::{
    CoreEvent, SftpConflictDecision, SftpConflictPrompt, SftpEntry, SftpEntryKind, SftpFilePreview,
    SftpFsInfo, SftpListResult, SftpProgressEvent, SftpTransferDirection, SftpTransferStatus,
};
use orbit_core::validation::{
    format_unix_permissions, join_remote_posix_path, normalize_remote_posix_path,
    parent_remote_posix_path, remote_base_name, sanitize_download_filename,
};
use orbit_ssh::{EventSink, LiveSshSession};
use parking_lot::Mutex;
pub use rate_limiter::{AsyncRateLimiter, SpeedEstimator};
use russh_sftp::client::{Config as SftpConfig, SftpSession};
use russh_sftp::protocol::{FileAttributes, FileType, OpenFlags};
use thiserror::Error;
use tokio::fs;
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt, BufReader, BufWriter};
use tokio::sync::{mpsc, oneshot, Mutex as AsyncMutex, OwnedMutexGuard};
use tokio::task::JoinSet;
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

const TRANSFER_BUFFER_BYTES: usize = 256 * 1024;
const PROGRESS_INTERVAL_MS: u64 = 80;
const MAX_TREE_ENTRIES: usize = 100_000;
const MAX_RENAME_CANDIDATES: usize = 200;
const MAX_TEMP_BASE_BYTES: usize = 160;
const MAX_STORED_RECORDS: usize = 2048;
const SYMLINK_RESOLVE_CONCURRENCY: usize = 24;
const DELETE_FILE_CONCURRENCY: usize = 16;
const MKDIR_LEVEL_CONCURRENCY: usize = 16;
const SFTP_INIT_TIMEOUT: Duration = Duration::from_secs(15);
const SFTP_HOME_TIMEOUT: Duration = Duration::from_secs(15);
const SFTP_LIST_TIMEOUT: Duration = Duration::from_secs(20);
const SFTP_SYMLINK_TIMEOUT: Duration = Duration::from_secs(3);

#[derive(Debug, Error)]
pub enum SftpError {
    #[error("SFTP 错误: {0}")]
    Protocol(String),
    #[error("本地文件错误: {0}")]
    Io(#[from] std::io::Error),
    #[error("路径非法: {0}")]
    Path(String),
    #[error("远端修改冲突: {0}")]
    Conflict(String),
    #[error("已取消传输")]
    Cancelled,
}

#[derive(Clone, Copy)]
pub struct ConflictResolution {
    pub decision: SftpConflictDecision,
    pub apply_all: bool,
}

pub struct ConflictBroker {
    pending: Mutex<HashMap<String, oneshot::Sender<ConflictResolution>>>,
}

impl ConflictBroker {
    pub fn new() -> Self {
        Self {
            pending: Mutex::new(HashMap::new()),
        }
    }

    pub fn register(&self, prompt_id: String) -> oneshot::Receiver<ConflictResolution> {
        let (tx, rx) = oneshot::channel();
        self.pending.lock().insert(prompt_id, tx);
        rx
    }

    pub fn resolve(&self, prompt_id: &str, decision: SftpConflictDecision, apply_all: bool) -> bool {
        if let Some(tx) = self.pending.lock().remove(prompt_id) {
            let _ = tx.send(ConflictResolution {
                decision,
                apply_all,
            });
            true
        } else {
            false
        }
    }

    pub fn remove(&self, prompt_id: &str) {
        self.pending.lock().remove(prompt_id);
    }
}

impl Default for ConflictBroker {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Clone)]
pub struct TransferOptions {
    pub emit_session_id: String,
    pub limiter: Arc<AsyncRateLimiter>,
    pub concurrency: usize,
    pub preserve_mtime: bool,
    pub default_conflict: Option<SftpConflictDecision>,
}

#[derive(Clone, Debug)]
struct TransferRecord {
    transfer_id: String,
    emit_session_id: String,
    batch_id: Option<String>,
    direction: SftpTransferDirection,
    local_path: PathBuf,
    remote_path: String,
    size: Option<u64>,
    source_mtime: Option<i64>,
    preserve_mtime: bool,
}

impl TransferRecord {
    fn total_bytes(&self) -> u64 {
        self.size.unwrap_or(0)
    }
}

#[derive(Debug, Clone)]
pub struct EnqueueSummary {
    pub batch_id: String,
    pub transfer_ids: Vec<String>,
    pub skipped_symlinks: usize,
}

struct QueuedTransfer {
    record: TransferRecord,
    cancel: CancellationToken,
}

struct ActiveTransferSlot {
    queued: Option<(TransferRecord, EventSink)>,
    emit_session_id: String,
    token: CancellationToken,
}

pub struct LiveSftpSession {
    pub id: String,
    pub ssh_session_id: String,
    pub sftp: Arc<SftpSession>,
    ssh: Option<Weak<LiveSshSession>>,
    download_channel: AsyncMutex<Weak<SftpSession>>,
    session_cancel: CancellationToken,
    leases: Mutex<HashMap<String, CancellationToken>>,
    file_slots: TransferSlots,
    active_transfers: Arc<Mutex<HashMap<String, ActiveTransferSlot>>>,
    records: Arc<Mutex<HashMap<String, TransferRecord>>>,
    record_order: Arc<Mutex<VecDeque<String>>>,
}

impl LiveSftpSession {
    pub async fn open_from_ssh(ssh: &Arc<LiveSshSession>) -> Result<Arc<Self>, SftpError> {
        let sftp = Self::open_channel(ssh, None).await?;
        Ok(Self::from_session(sftp, ssh.info.id.clone(), Some(Arc::downgrade(ssh))))
    }

    /// Probes whether the SFTP subsystem is available on an authenticated SSH session
    /// by opening an SFTP channel, resolving the remote home directory, and closing cleanly.
    pub async fn probe_from_ssh(
        ssh: &Arc<LiveSshSession>,
        cancel: &CancellationToken,
    ) -> Result<String, SftpError> {
        if cancel.is_cancelled() {
            return Err(SftpError::Cancelled);
        }
        let sftp = Self::open_channel(ssh, Some(cancel)).await?;
        let home_res = tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(SftpError::Cancelled),
            res = tokio::time::timeout(SFTP_HOME_TIMEOUT, sftp.canonicalize(".")) => {
                match res {
                    Ok(Ok(path)) => normalize_remote_posix_path(&path)
                        .map_err(|e| SftpError::Path(e.to_string())),
                    Ok(Err(e)) => Err(SftpError::Protocol(format!("SFTP 读取主目录失败: {e}"))),
                    Err(_) => Err(SftpError::Protocol(
                        "读取 SFTP 主目录超时（15 秒），远端 SFTP 服务未响应".into(),
                    )),
                }
            }
        };
        let _ = tokio::time::timeout(Duration::from_secs(1), sftp.close()).await;
        home_res
    }

    async fn open_channel(
        ssh: &LiveSshSession,
        cancel: Option<&CancellationToken>,
    ) -> Result<SftpSession, SftpError> {
        let stream = match cancel {
            Some(token) => ssh.open_sftp_stream_with_cancel(token).await,
            None => ssh.open_sftp_stream().await,
        }
        .map_err(|e| match e {
            orbit_ssh::SshError::Cancelled => SftpError::Cancelled,
            other => SftpError::Protocol(other.to_string()),
        })?;
        // 256 KiB max packet + 128 KiB framed write packets (automatically clamped to
        // server `limits@openssh.com` if smaller) + 32-deep async pipelining (~4–8 MiB window).
        let cfg = SftpConfig {
            max_packet_len: 262_144,
            max_concurrent_reads: 32,
            max_concurrent_writes: 32,
            max_write_packet_len: 131_072,
            request_timeout_secs: 45,
        };
        let init_fut = SftpSession::new_with_config(stream, cfg);
        let init_res = if let Some(token) = cancel {
            tokio::select! {
                biased;
                _ = token.cancelled() => return Err(SftpError::Cancelled),
                res = tokio::time::timeout(SFTP_INIT_TIMEOUT, init_fut) => res,
            }
        } else {
            tokio::time::timeout(SFTP_INIT_TIMEOUT, init_fut).await
        };
        match init_res {
            Ok(Ok(sftp)) => Ok(sftp),
            Ok(Err(e)) => Err(SftpError::Protocol(format!(
                "初始化 SFTP 协议失败（请检查远端是否安装 sftp-server 或禁用了 SFTP）: {e}"
            ))),
            Err(_) => Err(SftpError::Protocol(
                "SFTP 协议握手超时（15 秒），请检查远端 sftp-server 是否正常以及 shell 启动脚本是否输出了多余内容"
                    .into(),
            )),
        }
    }

    // Overlapping downloads share one auxiliary SSH channel. Its last user closes
    // it by dropping the session, so a later batch can open a fresh channel.
    async fn download_transport(&self, cancel: &CancellationToken) -> Result<Arc<SftpSession>, SftpError> {
        tokio::select! {
            biased;
            _ = cancel.cancelled() => Err(SftpError::Cancelled),
            transport = async {
                let mut channel = self.download_channel.lock().await;
                if let Some(active) = channel.upgrade() {
                    return active;
                }
                let transport = if let Some(ssh) = self.ssh.as_ref().and_then(Weak::upgrade) {
                    match tokio::time::timeout(Duration::from_secs(10), Self::open_channel(&ssh, Some(cancel))).await {
                        Ok(Ok(sftp)) => Arc::new(sftp),
                        // Some servers permit only one subsystem per connection.
                        _ => Arc::clone(&self.sftp),
                    }
                } else {
                    Arc::clone(&self.sftp)
                };
                *channel = Arc::downgrade(&transport);
                transport
            } => Ok(transport),
        }
    }

    fn from_session(sftp: SftpSession, ssh_session_id: String, ssh: Option<Weak<LiveSshSession>>) -> Arc<Self> {
        Arc::new(Self {
            id: Uuid::new_v4().to_string(),
            ssh_session_id,
            sftp: Arc::new(sftp),
            ssh,
            download_channel: AsyncMutex::new(Weak::new()),
            session_cancel: CancellationToken::new(),
            leases: Mutex::new(HashMap::new()),
            file_slots: TransferSlots::new(orbit_core::models::default_sftp_concurrency().into()),
            active_transfers: Arc::new(Mutex::new(HashMap::new())),
            records: Arc::new(Mutex::new(HashMap::new())),
            record_order: Arc::new(Mutex::new(VecDeque::new())),
        })
    }

    pub async fn resolve_home(&self) -> Result<String, SftpError> {
        let path = tokio::time::timeout(SFTP_HOME_TIMEOUT, self.sftp.canonicalize("."))
            .await
            .map_err(|_| {
                SftpError::Protocol("读取 SFTP 主目录超时（15 秒），远端 SFTP 服务未响应".into())
            })?
            .map_err(|e| SftpError::Protocol(format!("读取 SFTP 主目录失败: {e}")))?;
        normalize_remote_posix_path(&path).map_err(|e| SftpError::Path(e.to_string()))
    }

    pub async fn stat_dir_fs_info(&self, resolved_path: &str) -> Option<SftpFsInfo> {
        let res = tokio::time::timeout(
            Duration::from_millis(1800),
            self.sftp.fs_info(resolved_path),
        )
        .await
        .ok()?
        .ok()??;
        let unit = if res.fragment_size > 0 {
            res.fragment_size
        } else if res.block_size > 0 {
            res.block_size
        } else {
            1
        };
        let total_bytes = res.blocks.saturating_mul(unit);
        let free_bytes = res.blocks_free.saturating_mul(unit);
        let avail_bytes = res.blocks_avail.saturating_mul(unit);
        let used_bytes = total_bytes.saturating_sub(free_bytes);
        let readonly = (res.flags & 1) != 0;
        if total_bytes == 0 {
            None
        } else {
            Some(SftpFsInfo {
                total_bytes,
                free_bytes,
                avail_bytes,
                used_bytes,
                readonly,
            })
        }
    }

    pub async fn list_dir(&self, raw_path: &str) -> Result<SftpListResult, SftpError> {
        let resolved = if raw_path.trim().is_empty() || raw_path.trim() == "~" {
            self.resolve_home().await?
        } else if let Some(rest) = raw_path.trim().strip_prefix("~/") {
            let home = self.resolve_home().await?;
            join_remote_posix_path(&home, rest).map_err(|e| SftpError::Path(e.to_string()))?
        } else {
            normalize_remote_posix_path(raw_path).map_err(|e| SftpError::Path(e.to_string()))?
        };

        let read_dir = tokio::time::timeout(SFTP_LIST_TIMEOUT, self.sftp.read_dir(resolved.as_str()))
            .await
            .map_err(|_| {
                SftpError::Protocol(format!(
                    "读取目录超时（{} 秒，{resolved}），请检查远端响应或网络连接",
                    SFTP_LIST_TIMEOUT.as_secs()
                ))
            })?
            .map_err(|e| SftpError::Protocol(format!("读取目录失败 ({resolved}): {e}")))?;

        let mut entries = Vec::new();
        let mut symlink_indices: Vec<(usize, String)> = Vec::new();

        for dir_entry in read_dir {
            let name = dir_entry.file_name();
            let entry_path = join_remote_posix_path(&resolved, &name)
                .map_err(|e| SftpError::Path(e.to_string()))?;
            let meta = dir_entry.metadata();
            let kind = map_file_type(meta.file_type());
            if kind == SftpEntryKind::Symlink {
                symlink_indices.push((entries.len(), entry_path.clone()));
            }
            let mode = meta.permissions.unwrap_or(0);
            entries.push(SftpEntry {
                name,
                path: entry_path,
                kind,
                target_kind: None,
                link_target: None,
                size: meta.size.unwrap_or(0),
                mode,
                permissions: format_unix_permissions(mode, kind),
                mtime: i64::from(meta.mtime.unwrap_or(0)),
                uid: meta.uid.unwrap_or(0),
                gid: meta.gid.unwrap_or(0),
            });
        }

        // Resolve symlinks with bounded 24-way pipelined concurrency + fetch statvfs in parallel.
        let symlinks = stream::iter(symlink_indices)
            .map(|(idx, path)| async move {
                let (link, meta) = tokio::join!(
                    tokio::time::timeout(SFTP_SYMLINK_TIMEOUT, self.sftp.read_link(&path[..])),
                    tokio::time::timeout(SFTP_SYMLINK_TIMEOUT, self.sftp.metadata(&path[..]))
                );
                let link_ok = link.ok().and_then(Result::ok);
                let meta_ok = meta
                    .ok()
                    .and_then(Result::ok)
                    .map(|m| map_file_type(m.file_type()));
                (idx, link_ok, meta_ok)
            })
            .buffer_unordered(SYMLINK_RESOLVE_CONCURRENCY)
            .for_each(|(idx, link, kind)| {
                entries[idx].link_target = link;
                entries[idx].target_kind = kind;
                std::future::ready(())
            });
        let ((), fs_info) = tokio::join!(symlinks, self.stat_dir_fs_info(&resolved));

        entries.sort_by(|a, b| {
            let a_dir = a.kind == SftpEntryKind::Directory
                || a.target_kind == Some(SftpEntryKind::Directory);
            let b_dir = b.kind == SftpEntryKind::Directory
                || b.target_kind == Some(SftpEntryKind::Directory);
            b_dir
                .cmp(&a_dir)
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });

        let parent_path =
            parent_remote_posix_path(&resolved).map_err(|e| SftpError::Path(e.to_string()))?;

        Ok(SftpListResult {
            path: resolved,
            parent_path,
            entries,
            fs_info,
        })
    }

    pub async fn read_preview(
        &self,
        path: &str,
        max_bytes: Option<usize>,
        tail_mode: bool,
    ) -> Result<SftpFilePreview, SftpError> {
        preview::read_remote_preview(&self.sftp, path, max_bytes, tail_mode).await
    }

    pub async fn write_file_atomic(
        &self,
        path: &str,
        content: &[u8],
        expected_mtime: Option<i64>,
        force: bool,
    ) -> Result<SftpEntry, SftpError> {
        preview::write_remote_file_atomic(&self.sftp, path, content, expected_mtime, force).await
    }

    pub async fn create_file(&self, path: &str) -> Result<SftpEntry, SftpError> {
        preview::create_remote_file(&self.sftp, path).await
    }

    pub async fn create_symlink(&self, link_path: &str, target_path: &str) -> Result<(), SftpError> {
        preview::create_remote_symlink(&self.sftp, link_path, target_path).await
    }

    pub async fn mkdir(&self, path: &str) -> Result<(), SftpError> {
        let normalized =
            normalize_remote_posix_path(path).map_err(|e| SftpError::Path(e.to_string()))?;
        self.sftp
            .create_dir(normalized.as_str())
            .await
            .map_err(|e| SftpError::Protocol(format!("创建目录失败: {e}")))
    }

    pub async fn rename(&self, old_path: &str, new_path: &str) -> Result<(), SftpError> {
        let old_norm =
            normalize_remote_posix_path(old_path).map_err(|e| SftpError::Path(e.to_string()))?;
        let new_norm =
            normalize_remote_posix_path(new_path).map_err(|e| SftpError::Path(e.to_string()))?;
        if self
            .sftp
            .posix_rename(old_norm.as_str(), new_norm.as_str())
            .await
            .unwrap_or(false)
        {
            return Ok(());
        }
        self.sftp
            .rename(old_norm.as_str(), new_norm.as_str())
            .await
            .map_err(|e| SftpError::Protocol(format!("重命名失败: {e}")))
    }

    pub async fn chmod(&self, path: &str, mode: u32) -> Result<(), SftpError> {
        let normalized =
            normalize_remote_posix_path(path).map_err(|e| SftpError::Path(e.to_string()))?;
        let attrs = FileAttributes {
            permissions: Some(mode & 0o7777),
            ..Default::default()
        };
        self.sftp
            .set_metadata(normalized.as_str(), attrs)
            .await
            .map_err(|e| SftpError::Protocol(format!("修改权限失败: {e}")))
    }

    /// Safely deletes a file, symlink, or directory (post-order iterative with concurrent file batches).
    pub async fn delete(&self, path: &str, recursive: bool) -> Result<(), SftpError> {
        let normalized =
            normalize_remote_posix_path(path).map_err(|e| SftpError::Path(e.to_string()))?;
        if normalized == "/" {
            return Err(SftpError::Path("禁止删除根目录 /".into()));
        }
        let meta = self
            .sftp
            .symlink_metadata(normalized.as_str())
            .await
            .map_err(|e| SftpError::Protocol(format!("获取目标信息失败: {e}")))?;
        if meta.file_type() != FileType::Dir {
            return self
                .sftp
                .remove_file(normalized.as_str())
                .await
                .map_err(|e| SftpError::Protocol(format!("删除文件失败: {e}")));
        }
        if !recursive {
            return self
                .sftp
                .remove_dir(normalized.as_str())
                .await
                .map_err(|e| SftpError::Protocol(format!("删除空目录失败: {e}")));
        }

        let mut stack: Vec<(String, bool)> = vec![(normalized, false)];
        let mut visited = 0usize;

        while let Some((cur, expanded)) = stack.pop() {
            if self.session_cancel.is_cancelled() {
                return Err(SftpError::Cancelled);
            }
            if expanded {
                self.sftp
                    .remove_dir(cur.as_str())
                    .await
                    .map_err(|e| SftpError::Protocol(format!("删除目录失败 ({cur}): {e}")))?;
                continue;
            }
            stack.push((cur.clone(), true));
            let children = self
                .sftp
                .read_dir(cur.as_str())
                .await
                .map_err(|e| SftpError::Protocol(format!("遍历目录失败 ({cur}): {e}")))?;

            let mut files_to_delete = Vec::new();
            for child in children {
                visited += 1;
                if visited > MAX_TREE_ENTRIES {
                    return Err(SftpError::Protocol(format!(
                        "递归删除超过 {MAX_TREE_ENTRIES} 项安全上限"
                    )));
                }
                let child_path = join_remote_posix_path(&cur, &child.file_name())
                    .map_err(|e| SftpError::Path(e.to_string()))?;
                if child.file_type() == FileType::Dir {
                    stack.push((child_path, false));
                } else {
                    files_to_delete.push(child_path);
                }
            }

            stream::iter(files_to_delete)
                .map(Ok)
                .try_for_each_concurrent(DELETE_FILE_CONCURRENCY, |path| async move {
                    self.sftp.remove_file(path.as_str()).await
                        .map_err(|e| SftpError::Protocol(format!("删除文件失败 ({path}): {e}")))
                })
                .await?;
        }
        Ok(())
    }

    pub fn set_file_concurrency(&self, limit: usize) {
        self.file_slots.set_limit(limit);
    }

    pub fn register_lease(&self, lease_id: &str) {
        self.leases
            .lock()
            .insert(lease_id.to_owned(), self.session_cancel.child_token());
    }

    fn lease_token(&self, lease_id: &str) -> Result<CancellationToken, SftpError> {
        if lease_id == self.id {
            return Ok(self.session_cancel.clone());
        }
        self.leases
            .lock()
            .get(lease_id)
            .cloned()
            .ok_or(SftpError::Cancelled)
    }

    fn queue_transfer(
        &self,
        record: TransferRecord,
        lease: &CancellationToken,
        events: &EventSink,
    ) -> Option<QueuedTransfer> {
        let mut active = self.active_transfers.lock();
        if lease.is_cancelled() || active.contains_key(&record.transfer_id) {
            return None;
        }
        let cancel = lease.child_token();
        active.insert(
            record.transfer_id.clone(),
            ActiveTransferSlot {
                emit_session_id: record.emit_session_id.clone(),
                token: cancel.clone(),
                queued: Some((record.clone(), Arc::clone(events))),
            },
        );
        self.store_record(record.clone());
        emit_record_status(events, &record, SftpTransferStatus::Queued, None);
        Some(QueuedTransfer { record, cancel })
    }

    pub fn cancel_transfer(&self, transfer_id: &str) -> bool {
        let mut active = self.active_transfers.lock();
        let Some(slot) = active.get_mut(transfer_id) else {
            return false;
        };
        slot.token.cancel();
        if let Some((record, events)) = slot.queued.take() {
            active.remove(transfer_id);
            emit_record_status(&events, &record, SftpTransferStatus::Cancelled, None);
        }
        true
    }

    pub fn cancel_transfers_for_lease(&self, emit_session_id: &str) {
        if let Some(lease) = self.leases.lock().remove(emit_session_id) {
            lease.cancel();
        }
        let ids: Vec<_> = self
            .active_transfers
            .lock()
            .iter()
            .filter(|(_, slot)| slot.emit_session_id == emit_session_id)
            .map(|(id, _)| id.clone())
            .collect();
        for id in ids {
            self.cancel_transfer(&id);
        }
    }

    pub fn cancel_all_transfers(&self) {
        let ids: Vec<_> = self.active_transfers.lock().keys().cloned().collect();
        for id in ids {
            self.cancel_transfer(&id);
        }
    }

    pub fn active_transfer_count(&self) -> usize {
        self.active_transfers.lock().len()
    }

    fn store_record(&self, record: TransferRecord) {
        let id = record.transfer_id.clone();
        let mut records = self.records.lock();
        let mut order = self.record_order.lock();
        if !records.contains_key(&id) {
            order.push_back(id.clone());
        }
        records.insert(id, record);
        while order.len() > MAX_STORED_RECORDS {
            if let Some(oldest) = order.pop_front() {
                records.remove(&oldest);
            }
        }
    }

    pub fn has_record(&self, transfer_id: &str) -> bool {
        self.records.lock().contains_key(transfer_id)
    }

    pub async fn retry_transfer(
        self: &Arc<Self>,
        transfer_id: &str,
        resume: bool,
        limiter: Arc<AsyncRateLimiter>,
        conflicts: Arc<ConflictBroker>,
        events: EventSink,
    ) -> Result<bool, SftpError> {
        let Some(record) = self.records.lock().get(transfer_id).cloned() else {
            return Ok(false);
        };
        let Ok(lease) = self.lease_token(&record.emit_session_id) else {
            return Ok(false);
        };
        let Some(task) = self.queue_transfer(record, &lease, &events) else {
            return Ok(!lease.is_cancelled());
        };
        let session = Arc::clone(self);
        let decision = if resume {
            SftpConflictDecision::Resume
        } else {
            SftpConflictDecision::Overwrite
        };
        tokio::spawn(async move {
            session
                .run_queued(
                    task,
                    Some(resume),
                    &limiter,
                    &conflicts,
                    &Arc::new(Mutex::new(Some(decision))),
                    &events,
                )
                .await;
        });
        Ok(true)
    }

    async fn run_queued(
        self: &Arc<Self>,
        task: QueuedTransfer,
        retry_resume: Option<bool>,
        limiter: &Arc<AsyncRateLimiter>,
        conflicts: &Arc<ConflictBroker>,
        sticky: &Arc<Mutex<Option<SftpConflictDecision>>>,
        events: &EventSink,
    ) {
        let QueuedTransfer { record, cancel } = task;
        let mut destination = None;
        if record.direction == SftpTransferDirection::Download {
            destination = tokio::select! {
                biased;
                _ = cancel.cancelled() => return,
                guard = lock_download_target(&record.local_path) => Some(guard),
            };
        }
        let _permit = tokio::select! {
            biased;
            _ = cancel.cancelled() => return,
            permit = self.file_slots.acquire() => permit,
        };
        {
            let mut active = self.active_transfers.lock();
            if cancel.is_cancelled() {
                return;
            }
            let Some(slot) = active.get_mut(&record.transfer_id) else {
                return;
            };
            slot.queued = None;
        }
        match record.direction {
            SftpTransferDirection::Upload => {
                run_upload_record(
                    self, record, retry_resume.unwrap_or(false), limiter, conflicts, sticky, events, cancel,
                )
                .await
            }
            SftpTransferDirection::Download => {
                run_download_record(
                    self, record, retry_resume, limiter, conflicts, sticky, events, cancel,
                )
                .await
            }
        }
        drop(destination);
    }

    pub async fn upload_paths(
        self: &Arc<Self>,
        local_paths: Vec<String>,
        remote_dir: String,
        opts: TransferOptions,
        conflicts: Arc<ConflictBroker>,
        events: EventSink,
    ) -> Result<EnqueueSummary, SftpError> {
        let base_remote =
            normalize_remote_posix_path(&remote_dir).map_err(|e| SftpError::Path(e.to_string()))?;
        let lease = self.lease_token(&opts.emit_session_id)?;
        let batch_id = Uuid::new_v4().to_string();
        let worker_count = opts.concurrency.clamp(1, MAX_CONCURRENT_FILES);

        let mut initial_ids = Vec::new();
        let mut immediate_records = Vec::new();
        let mut dir_roots = Vec::new();
        let mut skipped_symlinks = 0usize;

        for raw_local in local_paths {
            let local_path = PathBuf::from(&raw_local);
            let meta = fs::symlink_metadata(&local_path).await?;
            if meta.file_type().is_symlink() {
                skipped_symlinks += 1;
                continue;
            }
            let name = local_path
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("upload")
                .to_string();
            if meta.is_file() {
                let target = join_remote_posix_path(&base_remote, &name)
                    .map_err(|e| SftpError::Path(e.to_string()))?;
                let id = Uuid::new_v4().to_string();
                let mtime = file_mtime_secs(&meta);
                let rec = TransferRecord {
                    transfer_id: id.clone(),
                    emit_session_id: opts.emit_session_id.clone(),
                    batch_id: Some(batch_id.clone()),
                    direction: SftpTransferDirection::Upload,
                    local_path: local_path.clone(),
                    remote_path: target.clone(),
                    size: Some(meta.len()),
                    source_mtime: mtime,
                    preserve_mtime: opts.preserve_mtime,
                };
                initial_ids.push(id);
                immediate_records.push(rec);
            } else if meta.is_dir() {
                let root_remote = join_remote_posix_path(&base_remote, &name)
                    .map_err(|e| SftpError::Path(e.to_string()))?;
                dir_roots.push((local_path, root_remote));
            }
        }

        let immediate_tasks: Vec<_> = immediate_records
            .into_iter()
            .filter_map(|rec| self.queue_transfer(rec, &lease, &events))
            .collect();
        let session = Arc::clone(self);
        let batch_id_cl = batch_id.clone();
        tokio::spawn(async move {
            let (tx, rx) = mpsc::channel::<QueuedTransfer>(256);
            let rx = Arc::new(tokio::sync::Mutex::new(rx));
            let sticky_decision: Arc<Mutex<Option<SftpConflictDecision>>> =
                Arc::new(Mutex::new(opts.default_conflict));

            // Spawn bounded concurrent worker pool for this batch.
            let mut workers = JoinSet::new();
            for _ in 0..worker_count {
                let rx_cl = Arc::clone(&rx);
                let sess_cl = Arc::clone(&session);
                let lim_cl = Arc::clone(&opts.limiter);
                let conf_cl = Arc::clone(&conflicts);
                let sticky_cl = Arc::clone(&sticky_decision);
                let ev_cl = Arc::clone(&events);
                workers.spawn(async move {
                    loop {
                        let next = {
                            let mut guard = rx_cl.lock().await;
                            guard.recv().await
                        };
                        let Some(record) = next else { break };
                        sess_cl
                            .run_queued(record, None, &lim_cl, &conf_cl, &sticky_cl, &ev_cl)
                            .await;
                    }
                });
            }

            // Enqueue top-level files immediately so workers start transferring right away.
            for rec in immediate_tasks {
                if tx.send(rec).await.is_err() {
                    break;
                }
            }

            // Walk directory trees asynchronously, creating remote directories concurrently by depth.
            if !dir_roots.is_empty() && !lease.is_cancelled() {
                let mut dirs_by_depth: BTreeMap<usize, Vec<String>> = BTreeMap::new();
                let mut discovered_files: Vec<TransferRecord> = Vec::new();
                let mut seen = 0usize;
                let mut walk_err: Option<String> = None;

                let mut stack: Vec<(PathBuf, String, usize)> = dir_roots
                    .into_iter()
                    .map(|(l, r)| (l, r, 0usize))
                    .collect();

                for (_, r, depth) in &stack {
                    dirs_by_depth.entry(*depth).or_default().push(r.clone());
                }

                'walk: while let Some((cur_local, cur_remote, depth)) = stack.pop() {
                    if lease.is_cancelled() {
                        break;
                    }
                    let mut rd = match fs::read_dir(&cur_local).await {
                        Ok(r) => r,
                        Err(e) => {
                            walk_err = Some(format!("读取本地目录失败 ({}): {e}", cur_local.display()));
                            break;
                        }
                    };
                    loop {
                        if lease.is_cancelled() {
                            break 'walk;
                        }
                        let entry = match rd.next_entry().await {
                            Ok(Some(entry)) => entry,
                            Ok(None) => break,
                            Err(err) => {
                                walk_err = Some(format!("{}: {err}", cur_local.display()));
                                break 'walk;
                            }
                        };
                        seen += 1;
                        if seen > MAX_TREE_ENTRIES {
                            walk_err = Some(format!(
                                "单次目录上传超过 {MAX_TREE_ENTRIES} 项安全上限，请分批上传"
                            ));
                            break 'walk;
                        }
                        let Ok(ft) = entry.file_type().await else {
                            continue;
                        };
                        if ft.is_symlink() {
                            continue;
                        }
                        let child_name = entry.file_name().to_string_lossy().to_string();
                        let Ok(child_remote) = join_remote_posix_path(&cur_remote, &child_name)
                        else {
                            continue;
                        };
                        if ft.is_dir() {
                            dirs_by_depth
                                .entry(depth + 1)
                                .or_default()
                                .push(child_remote.clone());
                            stack.push((entry.path(), child_remote, depth + 1));
                        } else if ft.is_file() {
                            let meta = entry.metadata().await.ok();
                            let size = meta.as_ref().map(|m| m.len());
                            let mtime = meta.as_ref().and_then(file_mtime_secs);
                            let id = Uuid::new_v4().to_string();
                            let rec = TransferRecord {
                                transfer_id: id,
                                emit_session_id: opts.emit_session_id.clone(),
                                batch_id: Some(batch_id_cl.clone()),
                                direction: SftpTransferDirection::Upload,
                                local_path: entry.path(),
                                remote_path: child_remote,
                                size,
                                source_mtime: mtime,
                                preserve_mtime: opts.preserve_mtime,
                            };
                            discovered_files.push(rec);
                        }
                    }
                }

                if let Some(err_msg) = walk_err {
                    emit_progress(
                        &events,
                        &Uuid::new_v4().to_string(),
                        &opts.emit_session_id,
                        SftpTransferDirection::Upload,
                        "目录扫描中断",
                        "",
                        &base_remote,
                        0,
                        0,
                        0,
                        None,
                        Some(&batch_id_cl),
                        false,
                        SftpTransferStatus::Failed,
                        Some(err_msg),
                    );
                } else {
                    // Create remote directories level-by-level with 16-way concurrency.
                    for dirs in dirs_by_depth.into_values() {
                        let create_dirs = stream::iter(dirs).for_each_concurrent(MKDIR_LEVEL_CONCURRENCY, |path| {
                            let sftp = &session.sftp;
                            let events = &events;
                            let session_id = &opts.emit_session_id;
                            let batch_id = &batch_id_cl;
                            async move {
                                if let Err(err) = sftp.create_dir(path.as_str()).await {
                                    // Existing destination directories can be merged.
                                    if !sftp.metadata(path.as_str()).await.is_ok_and(|m| m.is_dir()) {
                                        emit_progress(events, &Uuid::new_v4().to_string(), session_id,
                                            SftpTransferDirection::Upload, "创建目录失败", "", &path,
                                            0, 0, 0, None, Some(batch_id), false, SftpTransferStatus::Failed,
                                            Some(format!("创建远端目录失败 ({path}): {err}")));
                                    }
                                }
                            }
                        });
                        tokio::select! {
                            _ = lease.cancelled() => break,
                            _ = create_dirs => {},
                        }
                    }

                    for rec in discovered_files {
                        let Some(task) = session.queue_transfer(rec, &lease, &events) else {
                            break;
                        };
                        if tx.send(task).await.is_err() {
                            break;
                        }
                    }
                }
            }

            drop(tx);
            while workers.join_next().await.is_some() {}
        });

        Ok(EnqueueSummary {
            batch_id,
            transfer_ids: initial_ids,
            skipped_symlinks,
        })
    }

    pub async fn download_paths(
        self: &Arc<Self>,
        remote_paths: Vec<String>,
        local_dir: String,
        opts: TransferOptions,
        conflicts: Arc<ConflictBroker>,
        events: EventSink,
    ) -> Result<EnqueueSummary, SftpError> {
        let local_root = PathBuf::from(&local_dir);
        fs::create_dir_all(&local_root).await?;
        let lease = self.lease_token(&opts.emit_session_id)?;
        let download = self.download_transport(&lease).await?;
        let batch_id = Uuid::new_v4().to_string();
        let worker_count = opts.concurrency.clamp(1, MAX_CONCURRENT_FILES);

        let mut initial_ids = Vec::new();
        let mut immediate_records = Vec::new();
        let mut dir_roots = Vec::new();
        let mut skipped_symlinks = 0usize;

        for raw_remote in remote_paths {
            let norm = normalize_remote_posix_path(&raw_remote)
                .map_err(|e| SftpError::Path(e.to_string()))?;
            let (sym_meta, meta) = tokio::select! {
                _ = lease.cancelled() => return Err(SftpError::Cancelled),
                attrs = async {
                    tokio::join!(download.symlink_metadata(norm.as_str()), download.metadata(norm.as_str()))
                } => attrs,
            };
            let sym_meta = sym_meta.ok();
            let meta = meta.map_err(|e| SftpError::Protocol(e.to_string()))?;
            if sym_meta.as_ref().is_some_and(|m| m.file_type() == FileType::Symlink)
                && meta.file_type() == FileType::Dir
            {
                skipped_symlinks += 1;
                continue;
            }
            let safe_name = sanitize_download_filename(&remote_base_name(&norm).unwrap_or_default());
            if meta.file_type() != FileType::Dir {
                let id = Uuid::new_v4().to_string();
                let rec = TransferRecord {
                    transfer_id: id.clone(),
                    emit_session_id: opts.emit_session_id.clone(),
                    batch_id: Some(batch_id.clone()),
                    direction: SftpTransferDirection::Download,
                    local_path: local_root.join(safe_name),
                    remote_path: norm,
                    size: meta.size,
                    source_mtime: meta.mtime.map(i64::from),
                    preserve_mtime: opts.preserve_mtime,
                };
                initial_ids.push(id);
                immediate_records.push(rec);
            } else {
                let dir_target = local_root.join(safe_name);
                fs::create_dir_all(&dir_target).await?;
                dir_roots.push((norm, dir_target));
            }
        }

        let immediate_tasks: Vec<_> = immediate_records
            .into_iter()
            .filter_map(|rec| self.queue_transfer(rec, &lease, &events))
            .collect();
        let session = Arc::clone(self);
        let batch_id_cl = batch_id.clone();
        let skipped_counter = Arc::new(AtomicUsize::new(skipped_symlinks));
        tokio::spawn(async move {
            let (tx, rx) = mpsc::channel::<QueuedTransfer>(256);
            let rx = Arc::new(tokio::sync::Mutex::new(rx));
            let sticky_decision: Arc<Mutex<Option<SftpConflictDecision>>> =
                Arc::new(Mutex::new(opts.default_conflict));

            let mut workers = JoinSet::new();
            for _ in 0..worker_count {
                let rx_cl = Arc::clone(&rx);
                let sess_cl = Arc::clone(&session);
                let lim_cl = Arc::clone(&opts.limiter);
                let conf_cl = Arc::clone(&conflicts);
                let sticky_cl = Arc::clone(&sticky_decision);
                let ev_cl = Arc::clone(&events);
                workers.spawn(async move {
                    loop {
                        let next = {
                            let mut guard = rx_cl.lock().await;
                            guard.recv().await
                        };
                        let Some(record) = next else { break };
                        sess_cl
                            .run_queued(record, None, &lim_cl, &conf_cl, &sticky_cl, &ev_cl)
                            .await;
                    }
                });
            }

            for rec in immediate_tasks {
                if tx.send(rec).await.is_err() {
                    break;
                }
            }

            // Stream remote directory trees concurrently without silent 5,000-item truncation!
            if !dir_roots.is_empty() && !lease.is_cancelled() {
                let mut stack = dir_roots;
                let mut seen = 0usize;
                'walk: while let Some((rdir, ldir)) = stack.pop() {
                    if lease.is_cancelled() {
                        break;
                    }
                    let listing = tokio::select! {
                        _ = lease.cancelled() => break,
                        result = download.read_dir(rdir.as_str()) => result,
                    };
                    let entries = match listing {
                        Ok(rd) => rd,
                        Err(err) => {
                            emit_progress(
                                &events,
                                &Uuid::new_v4().to_string(),
                                &opts.emit_session_id,
                                SftpTransferDirection::Download,
                                &rdir,
                                &ldir.to_string_lossy(),
                                &rdir,
                                0,
                                0,
                                0,
                                None,
                                Some(&batch_id_cl),
                                false,
                                SftpTransferStatus::Failed,
                                Some(format!("读取远端目录失败 ({rdir}): {err}")),
                            );
                            continue;
                        }
                    };

                    for entry in entries {
                        seen += 1;
                        if seen > MAX_TREE_ENTRIES {
                            emit_progress(
                                &events,
                                &Uuid::new_v4().to_string(),
                                &opts.emit_session_id,
                                SftpTransferDirection::Download,
                                &rdir,
                                &ldir.to_string_lossy(),
                                &rdir,
                                0,
                                0,
                                0,
                                None,
                                Some(&batch_id_cl),
                                false,
                                SftpTransferStatus::Failed,
                                Some(format!(
                                    "远端目录超过 {MAX_TREE_ENTRIES} 项安全上限，已停止继续展开，请分目录下载"
                                )),
                            );
                            break 'walk;
                        }
                        if entry.file_type() == FileType::Symlink {
                            skipped_counter.fetch_add(1, Ordering::Relaxed);
                            continue;
                        }
                        let Ok(child_remote) = join_remote_posix_path(&rdir, &entry.file_name())
                        else {
                            continue;
                        };
                        let child_local = ldir.join(sanitize_download_filename(&entry.file_name()));
                        if entry.file_type() == FileType::Dir {
                            if let Err(err) = fs::create_dir_all(&child_local).await {
                                emit_progress(
                                    &events,
                                    &Uuid::new_v4().to_string(),
                                    &opts.emit_session_id,
                                    SftpTransferDirection::Download,
                                    &entry.file_name(),
                                    &child_local.to_string_lossy(),
                                    &child_remote,
                                    0,
                                    0,
                                    0,
                                    None,
                                    Some(&batch_id_cl),
                                    false,
                                    SftpTransferStatus::Failed,
                                    Some(format!("创建本地目录失败: {err}")),
                                );
                                continue;
                            }
                            stack.push((child_remote, child_local));
                        } else if entry.file_type() == FileType::File {
                            let meta = entry.metadata();
                            let id = Uuid::new_v4().to_string();
                            let rec = TransferRecord {
                                transfer_id: id,
                                emit_session_id: opts.emit_session_id.clone(),
                                batch_id: Some(batch_id_cl.clone()),
                                direction: SftpTransferDirection::Download,
                                local_path: child_local,
                                remote_path: child_remote,
                                size: meta.size,
                                source_mtime: meta.mtime.map(i64::from),
                                preserve_mtime: opts.preserve_mtime,
                            };
                            let Some(task) = session.queue_transfer(rec, &lease, &events) else {
                                break 'walk;
                            };
                            if tx.send(task).await.is_err() {
                                break 'walk;
                            }
                        }
                    }
                }
            }

            drop(tx);
            while workers.join_next().await.is_some() {}
        });

        Ok(EnqueueSummary {
            batch_id,
            transfer_ids: initial_ids,
            skipped_symlinks,
        })
    }

    pub async fn close(&self) {
        self.session_cancel.cancel();
        self.cancel_all_transfers();
        let _ = tokio::time::timeout(Duration::from_secs(1), self.sftp.close()).await;
    }
}

async fn run_upload_record(
    session: &Arc<LiveSftpSession>,
    mut record: TransferRecord,
    mut force_resume: bool,
    limiter: &Arc<AsyncRateLimiter>,
    conflicts: &Arc<ConflictBroker>,
    sticky_decision: &Arc<Mutex<Option<SftpConflictDecision>>>,
    events: &EventSink,
    cancel: CancellationToken,
) {
    let mut name = remote_base_name(&record.remote_path).unwrap_or_default();

    emit_progress(
        events,
        &record.transfer_id,
        &record.emit_session_id,
        SftpTransferDirection::Upload,
        &name,
        &record.local_path.to_string_lossy(),
        &record.remote_path,
        record.total_bytes(),
        0,
        0,
        None,
        record.batch_id.as_deref(),
        false,
        SftpTransferStatus::Running,
        None,
    );

    let mut reserved_remote_target = false;
    let mut resume_offset = 0u64;

    if let Ok(remote_meta) = session.sftp.metadata(record.remote_path.as_str()).await {
        let target_size = remote_meta.size.unwrap_or(0);
        let target_mtime = remote_meta.mtime.map(i64::from);
        let can_resume =
            remote_meta.file_type() == FileType::File && target_size > 0 && target_size < record.total_bytes();

        if force_resume && can_resume {
            resume_offset = target_size;
        } else {
            force_resume = false;
            let cached = applicable_decision(*sticky_decision.lock(), can_resume);
            let decision = match cached {
                Some(d) => d,
                None => {
                    let Some(res) = prompt_conflict(
                        conflicts,
                        events,
                        &cancel,
                        SftpConflictPrompt {
                            prompt_id: Uuid::new_v4().to_string(),
                            transfer_id: record.transfer_id.clone(),
                            direction: SftpTransferDirection::Upload,
                            name: name.clone(),
                            target_path: record.remote_path.clone(),
                            batch_id: record.batch_id.clone(),
                            source_size: Some(record.total_bytes()),
                            source_mtime: record.source_mtime,
                            target_size: Some(target_size),
                            target_mtime,
                            can_resume,
                        },
                    )
                    .await
                    else {
                        session.active_transfers.lock().remove(&record.transfer_id);
                        emit_progress(
                            events,
                            &record.transfer_id,
                            &record.emit_session_id,
                            SftpTransferDirection::Upload,
                            &name,
                            &record.local_path.to_string_lossy(),
                            &record.remote_path,
                            record.total_bytes(),
                            0,
                            0,
                            None,
                            record.batch_id.as_deref(),
                            false,
                            SftpTransferStatus::Cancelled,
                            Some("已取消冲突等待".into()),
                        );
                        return;
                    };
                    if res.apply_all {
                        *sticky_decision.lock() = Some(res.decision);
                    }
                    res.decision
                }
            };

            match applicable_decision(Some(decision), can_resume)
                .unwrap_or(SftpConflictDecision::Skip)
            {
                SftpConflictDecision::Skip => {
                    session.active_transfers.lock().remove(&record.transfer_id);
                    emit_progress(
                        events,
                        &record.transfer_id,
                        &record.emit_session_id,
                        SftpTransferDirection::Upload,
                        &name,
                        &record.local_path.to_string_lossy(),
                        &record.remote_path,
                        record.total_bytes(),
                        record.total_bytes(),
                        0,
                        Some(0),
                        record.batch_id.as_deref(),
                        false,
                        SftpTransferStatus::Cancelled,
                        Some("已跳过同名文件".into()),
                    );
                    return;
                }
                SftpConflictDecision::Rename => {
                    match reserve_unique_remote_path(&*session.sftp, &record.remote_path).await {
                        Ok(claimed) => {
                            record.remote_path = claimed;
                            name = remote_base_name(&record.remote_path).unwrap_or(name);
                            reserved_remote_target = true;
                            session.store_record(record.clone());
                        }
                        Err(err) => {
                            session.active_transfers.lock().remove(&record.transfer_id);
                            emit_progress(
                                events,
                                &record.transfer_id,
                                &record.emit_session_id,
                                SftpTransferDirection::Upload,
                                &name,
                                &record.local_path.to_string_lossy(),
                                &record.remote_path,
                                record.total_bytes(),
                                0,
                                0,
                                None,
                                record.batch_id.as_deref(),
                                true,
                                SftpTransferStatus::Failed,
                                Some(err.to_string()),
                            );
                            return;
                        }
                    }
                }
                SftpConflictDecision::Resume => {
                    resume_offset = target_size;
                    force_resume = true;
                }
                SftpConflictDecision::Overwrite => {}
            }
        }
    }

    let res = if force_resume && resume_offset > 0 {
        resume_upload_in_place(
            &session.sftp,
            &record,
            resume_offset,
            limiter,
            &cancel,
            events,
        )
        .await
    } else {
        upload_single_file_ext(
            &*session.sftp,
            &record.transfer_id,
            &record.emit_session_id,
            record.batch_id.as_deref(),
            &record.local_path,
            &record.remote_path,
            record.total_bytes(),
            if record.preserve_mtime {
                record.source_mtime
            } else {
                None
            },
            limiter,
            &cancel,
            events,
        )
        .await
    };

    session.active_transfers.lock().remove(&record.transfer_id);
    if let Err(err) = res {
        if reserved_remote_target {
            let _ = session.sftp.remove_file(record.remote_path.as_str()).await;
        }
        let is_cancelled = matches!(err, SftpError::Cancelled);
        let status = if is_cancelled {
            SftpTransferStatus::Cancelled
        } else {
            SftpTransferStatus::Failed
        };
        emit_progress(
            events,
            &record.transfer_id,
            &record.emit_session_id,
            SftpTransferDirection::Upload,
            &name,
            &record.local_path.to_string_lossy(),
            &record.remote_path,
            record.total_bytes(),
            resume_offset,
            0,
            None,
            record.batch_id.as_deref(),
            !is_cancelled,
            status,
            Some(err.to_string()),
        );
    }
}

async fn run_download_record(
    session: &Arc<LiveSftpSession>,
    mut record: TransferRecord,
    retry_resume: Option<bool>,
    limiter: &Arc<AsyncRateLimiter>,
    conflicts: &Arc<ConflictBroker>,
    sticky_decision: &Arc<Mutex<Option<SftpConflictDecision>>>,
    events: &EventSink,
    cancel: CancellationToken,
) {
    let download = match session.download_transport(&cancel).await {
        Ok(channel) => channel,
        Err(_) => {
            session.active_transfers.lock().remove(&record.transfer_id);
            emit_record_status(events, &record, SftpTransferStatus::Cancelled, None);
            return;
        }
    };
    let mut name = record
        .local_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file")
        .to_string();

    let resumable_part = build_local_part_path(&record.local_path, &record.transfer_id);
    let force_resume = retry_resume == Some(true);
    if retry_resume.is_some() {
        if let Err(err) = refresh_download_checkpoint(session, &download, &mut record, &resumable_part, &cancel).await {
            session.active_transfers.lock().remove(&record.transfer_id);
            emit_record_status(
                events,
                &record,
                if cancel.is_cancelled() { SftpTransferStatus::Cancelled } else { SftpTransferStatus::Failed },
                Some(err.to_string()),
            );
            return;
        }
    }
    let existing_part_len = fs::metadata(&resumable_part)
        .await
        .ok()
        .map(|m| m.len())
        .unwrap_or(0);
    let mut use_resume = force_resume && existing_part_len > 0 && existing_part_len < record.total_bytes();

    emit_progress(
        events,
        &record.transfer_id,
        &record.emit_session_id,
        SftpTransferDirection::Download,
        &name,
        &record.local_path.to_string_lossy(),
        &record.remote_path,
        record.total_bytes(),
        if use_resume { existing_part_len } else { 0 },
        0,
        None,
        record.batch_id.as_deref(),
        false,
        SftpTransferStatus::Running,
        None,
    );

    let mut renamed_target_guard = None;
    if let Ok(local_meta) = fs::symlink_metadata(&record.local_path).await {
        let target_size = local_meta.len();
        let target_mtime = file_mtime_secs(&local_meta);
        let can_resume_part = existing_part_len > 0 && existing_part_len < record.total_bytes();
        let can_resume_target = !force_resume
            && local_meta.is_file()
            && target_size > 0
            && target_size < record.total_bytes();
        let can_resume = can_resume_part || can_resume_target;

        // A previous attempt may have failed before another transfer replaced the target.
        let cached = if force_resume {
            None
        } else {
            applicable_decision(*sticky_decision.lock(), can_resume)
        };
        use_resume = false;
        let decision = match cached {
            Some(d) => d,
            None => {
                let Some(res) = prompt_conflict(
                    conflicts,
                    events,
                    &cancel,
                    SftpConflictPrompt {
                        prompt_id: Uuid::new_v4().to_string(),
                        transfer_id: record.transfer_id.clone(),
                        direction: SftpTransferDirection::Download,
                        name: name.clone(),
                        target_path: record.local_path.to_string_lossy().to_string(),
                        batch_id: record.batch_id.clone(),
                        source_size: Some(record.total_bytes()),
                        source_mtime: record.source_mtime,
                        target_size: Some(target_size),
                        target_mtime,
                        can_resume,
                    },
                )
                .await
                else {
                    session.active_transfers.lock().remove(&record.transfer_id);
                    emit_progress(
                        events,
                        &record.transfer_id,
                        &record.emit_session_id,
                        SftpTransferDirection::Download,
                        &name,
                        &record.local_path.to_string_lossy(),
                        &record.remote_path,
                        record.total_bytes(),
                        0,
                        0,
                        None,
                        record.batch_id.as_deref(),
                        false,
                        SftpTransferStatus::Cancelled,
                        Some("已取消冲突等待".into()),
                    );
                    return;
                };
                if res.apply_all {
                    *sticky_decision.lock() = Some(res.decision);
                }
                res.decision
            }
        };

        match applicable_decision(Some(decision), can_resume).unwrap_or(SftpConflictDecision::Skip)
        {
            SftpConflictDecision::Skip => {
                session.active_transfers.lock().remove(&record.transfer_id);
                emit_progress(
                    events,
                    &record.transfer_id,
                    &record.emit_session_id,
                    SftpTransferDirection::Download,
                    &name,
                    &record.local_path.to_string_lossy(),
                    &record.remote_path,
                    record.total_bytes(),
                    record.total_bytes(),
                    0,
                    Some(0),
                    record.batch_id.as_deref(),
                    false,
                    SftpTransferStatus::Cancelled,
                    Some("已跳过同名文件".into()),
                );
                return;
            }
            SftpConflictDecision::Rename => {
                match reserve_unique_local_path(&record.local_path).await {
                    Ok((claimed, guard)) => {
                        renamed_target_guard = Some(guard);
                        record.local_path = claimed;
                        name = record
                            .local_path
                            .file_name()
                            .and_then(|n| n.to_str())
                            .unwrap_or("file")
                            .to_string();
                        session.store_record(record.clone());
                    }
                    Err(err) => {
                        session.active_transfers.lock().remove(&record.transfer_id);
                        emit_progress(
                            events,
                            &record.transfer_id,
                            &record.emit_session_id,
                            SftpTransferDirection::Download,
                            &name,
                            &record.local_path.to_string_lossy(),
                            &record.remote_path,
                            record.total_bytes(),
                            0,
                            0,
                            None,
                            record.batch_id.as_deref(),
                            true,
                            SftpTransferStatus::Failed,
                            Some(err.to_string()),
                        );
                        return;
                    }
                }
            }
            SftpConflictDecision::Resume => {
                if !can_resume_part && can_resume_target {
                    if let Err(err) = fs::copy(&record.local_path, &resumable_part).await {
                        let _ = fs::remove_file(&resumable_part).await;
                        session.active_transfers.lock().remove(&record.transfer_id);
                        emit_record_status(
                            events,
                            &record,
                            SftpTransferStatus::Failed,
                            Some(err.to_string()),
                        );
                        return;
                    }
                }
                use_resume = true;
            }
            SftpConflictDecision::Overwrite => {}
        }
    }

    let part_for_run = build_local_part_path(&record.local_path, &record.transfer_id);
    let res = download_single_file_ext(
        &*download,
        &record.transfer_id,
        &record.emit_session_id,
        record.batch_id.as_deref(),
        &record.remote_path,
        &record.local_path,
        Some(&part_for_run),
        use_resume,
        true,
        record.size,
        if record.preserve_mtime {
            record.source_mtime
        } else {
            None
        },
        limiter,
        &cancel,
        events,
    )
    .await;

    session.active_transfers.lock().remove(&record.transfer_id);
    if let Err(err) = res {
        if renamed_target_guard.is_some() {
            let _ = fs::remove_file(&record.local_path).await;
        }
        let is_cancelled = matches!(err, SftpError::Cancelled);
        if is_cancelled {
            let _ = fs::remove_file(&part_for_run).await;
        }
        let saved_bytes = if is_cancelled {
            0
        } else {
            fs::metadata(&part_for_run)
                .await
                .ok()
                .map(|m| m.len())
                .unwrap_or(0)
        };
        let status = if is_cancelled {
            SftpTransferStatus::Cancelled
        } else {
            SftpTransferStatus::Failed
        };
        emit_progress(
            events,
            &record.transfer_id,
            &record.emit_session_id,
            SftpTransferDirection::Download,
            &name,
            &record.local_path.to_string_lossy(),
            &record.remote_path,
            record.total_bytes(),
            saved_bytes,
            0,
            None,
            record.batch_id.as_deref(),
            !is_cancelled,
            status,
            Some(err.to_string()),
        );
    }
}

async fn resume_upload_in_place(
    sftp: &SftpSession,
    record: &TransferRecord,
    offset: u64,
    limiter: &AsyncRateLimiter,
    cancel: &CancellationToken,
    events: &EventSink,
) -> Result<(), SftpError> {
    let name = remote_base_name(&record.remote_path).unwrap_or_default();
    let raw_local = fs::File::open(&record.local_path).await?;
    let mut local_file = BufReader::with_capacity(TRANSFER_BUFFER_BYTES, raw_local);
    local_file.seek(SeekFrom::Start(offset)).await?;

    let mut remote_file = sftp
        .open_with_flags(record.remote_path.as_str(), OpenFlags::WRITE)
        .await
        .map_err(|e| SftpError::Protocol(format!("打开远端续传文件失败: {e}")))?;
    remote_file
        .seek(SeekFrom::Start(offset))
        .await
        .map_err(|e| SftpError::Protocol(format!("定位远端续传偏移失败: {e}")))?;

    let mut buf = vec![0u8; TRANSFER_BUFFER_BYTES];
    let mut filled = 0usize;
    let mut pos = 0usize;
    let mut eof = false;
    let mut transferred = offset;
    let mut speed_meter = SpeedEstimator::new(offset);
    let mut last_emit = Instant::now();

    let loop_res: Result<(), SftpError> = async {
        loop {
            if cancel.is_cancelled() {
                return Err(SftpError::Cancelled);
            }
            if !eof && filled - pos < 131_072 {
                if pos > 0 {
                    buf.copy_within(pos..filled, 0);
                    filled -= pos;
                    pos = 0;
                }
                while filled < buf.len() {
                    let n = local_file.read(&mut buf[filled..]).await?;
                    if n == 0 {
                        eof = true;
                        break;
                    }
                    filled += n;
                }
            }
            if pos == filled {
                break;
            }
            let n = remote_file
                .write(&buf[pos..filled])
                .await
                .map_err(|e| SftpError::Protocol(format!("续传写入远端失败: {e}")))?;
            if n == 0 {
                return Err(SftpError::Protocol("远端返回 0 字节写入".into()));
            }
            limiter.consume(n, cancel).await?;
            pos += n;
            transferred += n as u64;

            if last_emit.elapsed() >= Duration::from_millis(PROGRESS_INTERVAL_MS) {
                last_emit = Instant::now();
                let (speed, eta) = speed_meter.sample(transferred, record.total_bytes());
                emit_progress(
                    events,
                    &record.transfer_id,
                    &record.emit_session_id,
                    SftpTransferDirection::Upload,
                    &name,
                    &record.local_path.to_string_lossy(),
                    &record.remote_path,
                    record.total_bytes(),
                    transferred,
                    speed,
                    eta,
                    record.batch_id.as_deref(),
                    false,
                    SftpTransferStatus::Running,
                    None,
                );
            }
        }
        if record.preserve_mtime {
            if let Some(mtime) = record.source_mtime.filter(|&m| m > 0) {
                let _ = remote_file
                    .set_metadata(FileAttributes {
                        atime: Some(mtime as u32),
                        mtime: Some(mtime as u32),
                        ..Default::default()
                    })
                    .await;
            }
        }
        remote_file
            .flush()
            .await
            .map_err(|e| SftpError::Protocol(format!("刷新远端文件失败: {e}")))?;
        Ok(())
    }
    .await;

    if let Err(err) = loop_res {
        let _ = remote_file.close().await;
        return Err(err);
    }
    remote_file
        .close()
        .await
        .map_err(|e| SftpError::Protocol(format!("关闭远端续传文件失败: {e}")))?;

    let (speed, _) = speed_meter.sample(transferred, record.total_bytes());
    emit_progress(
        events,
        &record.transfer_id,
        &record.emit_session_id,
        SftpTransferDirection::Upload,
        &name,
        &record.local_path.to_string_lossy(),
        &record.remote_path,
        record.total_bytes(),
        transferred,
        speed,
        Some(0),
        record.batch_id.as_deref(),
        false,
        SftpTransferStatus::Completed,
        None,
    );
    Ok(())
}

pub(crate) trait RemoteWriter: Sized {
    async fn write_packet(&mut self, buf: &[u8]) -> Result<usize, SftpError>;
    async fn apply_mtime(&mut self, mtime: i64);
    async fn finish(self) -> Result<(), SftpError>;
    async fn abort(self);
}

pub(crate) trait RemoteUploadOps {
    type Writer: RemoteWriter;

    async fn try_exists(&self, path: &str) -> Result<bool, SftpError>;
    async fn create_exclusive(&self, path: &str) -> Result<Self::Writer, SftpError>;
    async fn posix_rename(&self, old_path: &str, new_path: &str) -> Result<bool, SftpError>;
    async fn std_rename(&self, old_path: &str, new_path: &str) -> Result<(), SftpError>;
    async fn remove_file(&self, path: &str) -> Result<(), SftpError>;
}

pub(crate) trait RemoteReader: Sized {
    async fn seek_to(&mut self, offset: u64) -> Result<(), SftpError>;
    async fn read_chunk(&mut self, buf: &mut [u8]) -> Result<usize, SftpError>;
    async fn close_reader(self);
}

pub(crate) trait RemoteDownloadOps {
    type Reader: RemoteReader;

    async fn open_read(&self, path: &str) -> Result<Self::Reader, SftpError>;
}

impl RemoteWriter for russh_sftp::client::fs::File {
    async fn write_packet(&mut self, buf: &[u8]) -> Result<usize, SftpError> {
        let n = self
            .write(buf)
            .await
            .map_err(|e| SftpError::Protocol(format!("写入远端失败: {e}")))?;
        if n == 0 && !buf.is_empty() {
            return Err(SftpError::Protocol("远端返回 0 字节写入".into()));
        }
        Ok(n)
    }

    async fn apply_mtime(&mut self, mtime: i64) {
        if mtime > 0 {
            let ts = mtime as u32;
            let _ = self
                .set_metadata(FileAttributes {
                    atime: Some(ts),
                    mtime: Some(ts),
                    ..Default::default()
                })
                .await;
        }
    }

    async fn finish(mut self) -> Result<(), SftpError> {
        self.flush()
            .await
            .map_err(|e| SftpError::Protocol(format!("刷新远端文件失败: {e}")))?;
        self.close()
            .await
            .map_err(|e| SftpError::Protocol(format!("关闭远端文件失败: {e}")))
    }

    async fn abort(self) {
        let _ = self.close().await;
    }
}

impl RemoteReader for russh_sftp::client::fs::File {
    async fn seek_to(&mut self, offset: u64) -> Result<(), SftpError> {
        self.seek(SeekFrom::Start(offset))
            .await
            .map(|_| ())
            .map_err(|e| SftpError::Protocol(format!("远端读取定位失败: {e}")))
    }

    async fn read_chunk(&mut self, buf: &mut [u8]) -> Result<usize, SftpError> {
        self.read(buf)
            .await
            .map_err(|e| SftpError::Protocol(format!("读取远端数据失败: {e}")))
    }

    async fn close_reader(self) {
        let _ = self.close().await;
    }
}

impl RemoteUploadOps for SftpSession {
    type Writer = russh_sftp::client::fs::File;

    async fn try_exists(&self, path: &str) -> Result<bool, SftpError> {
        self.try_exists(path)
            .await
            .map_err(|e| SftpError::Protocol(e.to_string()))
    }

    async fn create_exclusive(&self, path: &str) -> Result<Self::Writer, SftpError> {
        self.open_with_flags(
            path,
            OpenFlags::CREATE | OpenFlags::EXCLUDE | OpenFlags::WRITE,
        )
        .await
        .map_err(|e| SftpError::Protocol(format!("创建远端临时文件失败 ({path}): {e}")))
    }

    async fn posix_rename(&self, old_path: &str, new_path: &str) -> Result<bool, SftpError> {
        self.posix_rename(old_path, new_path)
            .await
            .map_err(|e| SftpError::Protocol(format!("远端原子替换失败: {e}")))
    }

    async fn std_rename(&self, old_path: &str, new_path: &str) -> Result<(), SftpError> {
        self.rename(old_path, new_path)
            .await
            .map_err(|e| SftpError::Protocol(format!("远端重命名失败: {e}")))
    }

    async fn remove_file(&self, path: &str) -> Result<(), SftpError> {
        self.remove_file(path)
            .await
            .map_err(|e| SftpError::Protocol(format!("删除远端文件失败: {e}")))
    }
}

impl RemoteDownloadOps for SftpSession {
    type Reader = russh_sftp::client::fs::File;

    async fn open_read(&self, path: &str) -> Result<Self::Reader, SftpError> {
        self.open(path)
            .await
            .map_err(|e| SftpError::Protocol(format!("打开远端文件失败: {e}")))
    }
}

fn truncate_utf8_prefix(input: &str, max_bytes: usize) -> &str {
    if input.len() <= max_bytes {
        return input;
    }
    let mut end = max_bytes;
    while end > 0 && !input.is_char_boundary(end) {
        end -= 1;
    }
    &input[..end]
}

fn sanitize_transfer_token(transfer_id: &str) -> String {
    let cleaned: String = transfer_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .take(48)
        .collect();
    if cleaned.is_empty() {
        Uuid::new_v4().to_string()
    } else {
        cleaned
    }
}

pub(crate) fn build_remote_sibling_path(
    remote_path: &str,
    transfer_id: &str,
    suffix: &str,
) -> Result<String, SftpError> {
    let parent =
        parent_remote_posix_path(remote_path).map_err(|e| SftpError::Path(e.to_string()))?;
    let base = remote_base_name(remote_path).map_err(|e| SftpError::Path(e.to_string()))?;
    let short_base = truncate_utf8_prefix(&base, MAX_TEMP_BASE_BYTES);
    let token = sanitize_transfer_token(transfer_id);
    let temp_name = format!(".{short_base}.{token}.{suffix}");
    join_remote_posix_path(&parent, &temp_name).map_err(|e| SftpError::Path(e.to_string()))
}

fn build_local_part_path(local_path: &Path, transfer_id: &str) -> PathBuf {
    let parent = local_path.parent().unwrap_or_else(|| Path::new("."));
    let raw_name = local_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("download");
    let short_name = truncate_utf8_prefix(raw_name, MAX_TEMP_BASE_BYTES);
    let token = sanitize_transfer_token(transfer_id);
    parent.join(format!(".{short_name}.{token}.orbit-part"))
}

// Shared by all SSH sessions. Hold the lock from conflict detection through the final rename.
type DownloadLocks = HashMap<PathBuf, Weak<AsyncMutex<()>>>;
static DOWNLOAD_LOCKS: LazyLock<Mutex<DownloadLocks>> = LazyLock::new(Mutex::default);

async fn download_target_mutex(path: &Path) -> Arc<AsyncMutex<()>> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let parent = fs::canonicalize(parent)
        .await
        .unwrap_or_else(|_| parent.to_owned());
    let key = parent.join(path.file_name().unwrap_or_default());
    // Case-fold conservatively on platforms with commonly case-insensitive volumes.
    #[cfg(any(windows, target_vendor = "apple"))]
    let key = PathBuf::from(key.to_string_lossy().to_lowercase());
    let mut locks = DOWNLOAD_LOCKS.lock();
    if let Some(lock) = locks.get(&key).and_then(Weak::upgrade) {
        return lock;
    }
    locks.retain(|_, lock| lock.strong_count() > 0);
    let lock = Arc::new(AsyncMutex::new(()));
    locks.insert(key, Arc::downgrade(&lock));
    lock
}

async fn lock_download_target(path: &Path) -> OwnedMutexGuard<()> {
    download_target_mutex(path).await.lock_owned().await
}

async fn refresh_download_checkpoint(
    session: &LiveSftpSession,
    download: &SftpSession,
    record: &mut TransferRecord,
    part: &Path,
    cancel: &CancellationToken,
) -> Result<(), SftpError> {
    let meta = tokio::select! {
        _ = cancel.cancelled() => return Err(SftpError::Cancelled),
        result = download.metadata(record.remote_path.as_str()) => {
            result.map_err(|err| SftpError::Protocol(err.to_string()))?
        }
    };
    let mtime = meta.mtime.map(i64::from);
    if meta.size.is_some() && meta.size == record.size && mtime.is_some() && mtime == record.source_mtime {
        return Ok(());
    }
    match fs::remove_file(part).await {
        Ok(()) => {}
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    record.size = meta.size;
    record.source_mtime = mtime;
    session.store_record(record.clone());
    Ok(())
}

pub(crate) async fn replace_remote_file<R: RemoteUploadOps>(
    remote: &R,
    temp_path: &str,
    target_path: &str,
    transfer_id: &str,
) -> Result<(), SftpError> {
    match remote.posix_rename(temp_path, target_path).await {
        Ok(true) => return Ok(()),
        Ok(false) => {}
        Err(err) => return Err(err),
    }

    if remote.std_rename(temp_path, target_path).await.is_ok() {
        return Ok(());
    }

    let backup_path = build_remote_sibling_path(target_path, transfer_id, "orbit-bak")?;
    remote.std_rename(target_path, &backup_path).await?;
    match remote.std_rename(temp_path, target_path).await {
        Ok(()) => {
            let _ = remote.remove_file(&backup_path).await;
            Ok(())
        }
        Err(err) => {
            let _ = remote.std_rename(&backup_path, target_path).await;
            Err(err)
        }
    }
}

#[cfg(test)]
#[allow(clippy::too_many_arguments)]
pub(crate) async fn upload_single_file<R: RemoteUploadOps>(
    sftp: &R,
    transfer_id: &str,
    session_id: &str,
    local_path: &Path,
    remote_path: &str,
    total_bytes: u64,
    limiter: &AsyncRateLimiter,
    cancel: &CancellationToken,
    events: &EventSink,
) -> Result<(), SftpError> {
    upload_single_file_ext(
        sftp,
        transfer_id,
        session_id,
        None,
        local_path,
        remote_path,
        total_bytes,
        None,
        limiter,
        cancel,
        events,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn upload_single_file_ext<R: RemoteUploadOps>(
    sftp: &R,
    transfer_id: &str,
    session_id: &str,
    batch_id: Option<&str>,
    local_path: &Path,
    remote_path: &str,
    total_bytes: u64,
    preserve_mtime: Option<i64>,
    limiter: &AsyncRateLimiter,
    cancel: &CancellationToken,
    events: &EventSink,
) -> Result<(), SftpError> {
    let name = remote_base_name(remote_path).unwrap_or_default();
    let temp_remote_path = build_remote_sibling_path(remote_path, transfer_id, "orbit-part")?;
    let raw_local = fs::File::open(local_path).await?;
    let mut local_file = BufReader::with_capacity(TRANSFER_BUFFER_BYTES, raw_local);
    let mut remote_file = sftp.create_exclusive(&temp_remote_path).await?;

    // Rolling 256 KiB buffer ensures every `write_packet` call receives enough contiguous
    // bytes to fill one full SFTP WRITE frame without splitting tiny 29-byte tail packets.
    let mut buf = vec![0u8; TRANSFER_BUFFER_BYTES];
    let mut filled = 0usize;
    let mut pos = 0usize;
    let mut eof = false;
    let mut transferred = 0u64;
    let mut speed_meter = SpeedEstimator::new(0);
    let mut last_emit = Instant::now();

    let loop_res: Result<(), SftpError> = async {
        loop {
            if cancel.is_cancelled() {
                return Err(SftpError::Cancelled);
            }
            if !eof && filled - pos < 131_072 {
                if pos > 0 {
                    buf.copy_within(pos..filled, 0);
                    filled -= pos;
                    pos = 0;
                }
                while filled < buf.len() {
                    let n = local_file.read(&mut buf[filled..]).await?;
                    if n == 0 {
                        eof = true;
                        break;
                    }
                    filled += n;
                }
            }
            if pos == filled {
                break;
            }
            let written = remote_file.write_packet(&buf[pos..filled]).await?;
            limiter.consume(written, cancel).await?;
            pos += written;
            transferred += written as u64;

            if last_emit.elapsed() >= Duration::from_millis(PROGRESS_INTERVAL_MS) {
                last_emit = Instant::now();
                let (speed, eta) = speed_meter.sample(transferred, total_bytes);
                emit_progress(
                    events,
                    transfer_id,
                    session_id,
                    SftpTransferDirection::Upload,
                    &name,
                    &local_path.to_string_lossy(),
                    remote_path,
                    total_bytes,
                    transferred,
                    speed,
                    eta,
                    batch_id,
                    false,
                    SftpTransferStatus::Running,
                    None,
                );
            }
        }
        if let Some(mtime) = preserve_mtime {
            remote_file.apply_mtime(mtime).await;
        }
        Ok(())
    }
    .await;

    let write_res = match loop_res {
        Ok(()) => remote_file.finish().await,
        Err(err) => {
            remote_file.abort().await;
            Err(err)
        }
    };

    if let Err(err) = write_res {
        let _ = sftp.remove_file(&temp_remote_path).await;
        return Err(err);
    }

    if let Err(err) = replace_remote_file(sftp, &temp_remote_path, remote_path, transfer_id).await {
        let _ = sftp.remove_file(&temp_remote_path).await;
        return Err(err);
    }

    let (speed, _) = speed_meter.sample(transferred, total_bytes);
    emit_progress(
        events,
        transfer_id,
        session_id,
        SftpTransferDirection::Upload,
        &name,
        &local_path.to_string_lossy(),
        remote_path,
        total_bytes,
        transferred,
        speed,
        Some(0),
        batch_id,
        false,
        SftpTransferStatus::Completed,
        None,
    );
    Ok(())
}

#[allow(clippy::too_many_arguments)]
async fn download_single_file_ext<R: RemoteDownloadOps>(
    sftp: &R,
    transfer_id: &str,
    session_id: &str,
    batch_id: Option<&str>,
    remote_path: &str,
    local_path: &Path,
    custom_part_path: Option<&Path>,
    resume_from_part: bool,
    keep_part_on_error: bool,
    expected_size: Option<u64>,
    preserve_mtime: Option<i64>,
    limiter: &AsyncRateLimiter,
    cancel: &CancellationToken,
    events: &EventSink,
) -> Result<(), SftpError> {
    let total_bytes = expected_size.unwrap_or(0);
    let name = local_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file")
        .to_string();
    let part_path = custom_part_path
        .map(Path::to_path_buf)
        .unwrap_or_else(|| build_local_part_path(local_path, transfer_id));

    let mut initial_offset = 0u64;
    if resume_from_part {
        if let Ok(meta) = fs::metadata(&part_path).await {
            if meta.len() > 0 && expected_size.is_none_or(|size| meta.len() < size) {
                initial_offset = meta.len();
            }
        }
    }

    let mut remote_file = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err(SftpError::Cancelled),
        result = sftp.open_read(remote_path) => result?,
    };
    if initial_offset > 0 {
        if let Err(err) = remote_file.seek_to(initial_offset).await {
            remote_file.close_reader().await;
            return Err(err);
        }
    }

    let open_res = if initial_offset > 0 {
        fs::OpenOptions::new().append(true).open(&part_path).await
    } else if custom_part_path.is_some() {
        fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&part_path)
            .await
    } else {
        fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&part_path)
            .await
    };

    let raw_local = match open_res {
        Ok(f) => f,
        Err(e) => {
            remote_file.close_reader().await;
            return Err(SftpError::Io(e));
        }
    };
    let mut local_file = BufWriter::with_capacity(TRANSFER_BUFFER_BYTES, raw_local);

    let mut buf = vec![0u8; TRANSFER_BUFFER_BYTES];
    let mut transferred = initial_offset;
    let mut speed_meter = SpeedEstimator::new(initial_offset);
    let mut last_emit = Instant::now();

    let copy_res: Result<(), SftpError> = async {
        loop {
            if cancel.is_cancelled() {
                return Err(SftpError::Cancelled);
            }
            let n = tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(SftpError::Cancelled),
                result = remote_file.read_chunk(&mut buf) => result?,
            };
            if n == 0 {
                break;
            }
            if expected_size.is_some_and(|size| transferred.saturating_add(n as u64) > size) {
                return Err(SftpError::Conflict("远端文件已超过预期长度，请重新下载".into()));
            }
            limiter.consume(n, cancel).await?;
            local_file.write_all(&buf[..n]).await?;
            transferred += n as u64;
            if last_emit.elapsed() >= Duration::from_millis(PROGRESS_INTERVAL_MS) {
                last_emit = Instant::now();
                let (speed, eta) = speed_meter.sample(transferred, total_bytes);
                emit_progress(
                    events,
                    transfer_id,
                    session_id,
                    SftpTransferDirection::Download,
                    &name,
                    &local_path.to_string_lossy(),
                    remote_path,
                    total_bytes,
                    transferred,
                    speed,
                    eta,
                    batch_id,
                    false,
                    SftpTransferStatus::Running,
                    None,
                );
            }
        }
        if let Some(expected) = expected_size {
            if transferred != expected {
                return Err(SftpError::Conflict(format!(
                    "下载长度已变化：预期 {expected} 字节，实际 {transferred} 字节"
                )));
            }
        }
        local_file.flush().await?;
        Ok(())
    }
    .await;

    let _ = local_file.flush().await;
    drop(local_file);
    tokio::select! {
        biased;
        _ = cancel.cancelled() => {},
        _ = remote_file.close_reader() => {},
    }
    let copy_res = copy_res.and_then(|()| {
        if cancel.is_cancelled() { Err(SftpError::Cancelled) } else { Ok(()) }
    });

    if let Err(err) = copy_res {
        let should_keep =
            keep_part_on_error && !matches!(err, SftpError::Cancelled | SftpError::Conflict(_)) && transferred > 0;
        if !should_keep {
            let _ = fs::remove_file(&part_path).await;
        }
        return Err(err);
    }

    // Clear Windows read-only bit on existing destination if overwriting.
    if let Ok(existing_meta) = fs::metadata(local_path).await {
        let mut perms = existing_meta.permissions();
        if perms.readonly() {
            perms.set_readonly(false);
            let _ = fs::set_permissions(local_path, perms).await;
        }
    }

    if let Err(err) = fs::rename(&part_path, local_path).await {
        let _ = fs::remove_file(&part_path).await;
        return Err(SftpError::Io(err));
    }

    if let Some(mtime) = preserve_mtime.filter(|&m| m > 0) {
        let target_owned = local_path.to_path_buf();
        let _ = tokio::task::spawn_blocking(move || {
            let ts = UNIX_EPOCH + Duration::from_secs(mtime as u64);
            if let Ok(f) = std::fs::OpenOptions::new().write(true).open(target_owned) {
                let _ = f.set_times(std::fs::FileTimes::new().set_modified(ts));
            }
        })
        .await;
    }

    let (speed, _) = speed_meter.sample(transferred, total_bytes);
    emit_progress(
        events,
        transfer_id,
        session_id,
        SftpTransferDirection::Download,
        &name,
        &local_path.to_string_lossy(),
        remote_path,
        total_bytes,
        transferred,
        speed,
        Some(0),
        batch_id,
        false,
        SftpTransferStatus::Completed,
        None,
    );
    Ok(())
}

async fn prompt_conflict(
    broker: &ConflictBroker,
    events: &EventSink,
    cancel: &CancellationToken,
    prompt: SftpConflictPrompt,
) -> Option<ConflictResolution> {
    let prompt_id = prompt.prompt_id.clone();
    let rx = broker.register(prompt_id.clone());
    (events)(CoreEvent::SftpConflict(prompt));
    tokio::select! {
        _ = cancel.cancelled() => {
            broker.remove(&prompt_id);
            None
        }
        res = tokio::time::timeout(Duration::from_secs(300), rx) => {
            broker.remove(&prompt_id);
            Some(res.ok().and_then(Result::ok).unwrap_or(ConflictResolution {
                decision: SftpConflictDecision::Skip,
                apply_all: false,
            }))
        }
    }
}

async fn reserve_unique_remote_path<R: RemoteUploadOps>(
    sftp: &R,
    original: &str,
) -> Result<String, SftpError> {
    let parent = parent_remote_posix_path(original).map_err(|e| SftpError::Path(e.to_string()))?;
    let base = remote_base_name(original).map_err(|e| SftpError::Path(e.to_string()))?;
    let (stem, ext) = split_stem_ext(&base);
    for idx in 1..=MAX_RENAME_CANDIDATES {
        let candidate_name = if ext.is_empty() {
            format!("{stem} ({idx})")
        } else {
            format!("{stem} ({idx}).{ext}")
        };
        let candidate =
            join_remote_posix_path(&parent, &candidate_name).map_err(|e| SftpError::Path(e.to_string()))?;
        match sftp.create_exclusive(&candidate).await {
            Ok(writer) => {
                writer.finish().await?;
                return Ok(candidate);
            }
            Err(err) => {
                if sftp.try_exists(&candidate).await.unwrap_or(false) {
                    continue;
                }
                return Err(err);
            }
        }
    }
    Err(SftpError::Path(format!(
        "自动重命名失败：已尝试 {MAX_RENAME_CANDIDATES} 个候选名称仍存在同名文件 ({original})"
    )))
}

async fn reserve_unique_local_path(
    original: &Path,
) -> Result<(PathBuf, OwnedMutexGuard<()>), SftpError> {
    let parent = original.parent().unwrap_or_else(|| Path::new("."));
    let name = original
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("file");
    let (stem, ext) = split_stem_ext(name);
    for idx in 1..=MAX_RENAME_CANDIDATES {
        let candidate_name = if ext.is_empty() {
            format!("{stem} ({idx})")
        } else {
            format!("{stem} ({idx}).{ext}")
        };
        let candidate = parent.join(candidate_name);
        let Ok(guard) = download_target_mutex(&candidate).await.try_lock_owned() else {
            continue;
        };
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidate)
            .await
        {
            Ok(file) => {
                drop(file);
                return Ok((candidate, guard));
            }
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(err) => return Err(SftpError::Io(err)),
        }
    }
    Err(SftpError::Path(format!(
        "自动重命名失败：已尝试 {MAX_RENAME_CANDIDATES} 个候选名称仍存在同名文件 ({})",
        original.display()
    )))
}

fn split_stem_ext(name: &str) -> (&str, &str) {
    match name.rfind('.') {
        Some(idx) if idx > 0 => (&name[..idx], &name[idx + 1..]),
        _ => (name, ""),
    }
}

fn file_mtime_secs(meta: &std::fs::Metadata) -> Option<i64> {
    meta.modified()
        .ok()
        .and_then(|t: SystemTime| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
}

pub(crate) fn map_file_type(ft: FileType) -> SftpEntryKind {
    match ft {
        FileType::Dir => SftpEntryKind::Directory,
        FileType::File => SftpEntryKind::File,
        FileType::Symlink => SftpEntryKind::Symlink,
        FileType::Other => SftpEntryKind::Other,
    }
}

fn applicable_decision(
    decision: Option<SftpConflictDecision>,
    can_resume: bool,
) -> Option<SftpConflictDecision> {
    decision.filter(|d| *d != SftpConflictDecision::Resume || can_resume)
}

fn emit_record_status(
    events: &EventSink,
    rec: &TransferRecord,
    status: SftpTransferStatus,
    error: Option<String>,
) {
    let name = match rec.direction {
        SftpTransferDirection::Upload => remote_base_name(&rec.remote_path).unwrap_or_default(),
        SftpTransferDirection::Download => rec
            .local_path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("file")
            .to_string(),
    };
    emit_progress(
        events,
        &rec.transfer_id,
        &rec.emit_session_id,
        rec.direction,
        &name,
        &rec.local_path.to_string_lossy(),
        &rec.remote_path,
        rec.total_bytes(),
        0,
        0,
        None,
        rec.batch_id.as_deref(),
        false,
        status,
        error,
    );
}

#[allow(clippy::too_many_arguments)]
fn emit_progress(
    events: &EventSink,
    transfer_id: &str,
    session_id: &str,
    direction: SftpTransferDirection,
    name: &str,
    local_path: &str,
    remote_path: &str,
    total_bytes: u64,
    transferred_bytes: u64,
    speed_bps: u64,
    eta_secs: Option<u64>,
    batch_id: Option<&str>,
    resumable: bool,
    status: SftpTransferStatus,
    error: Option<String>,
) {
    (events)(CoreEvent::SftpProgress(SftpProgressEvent {
        transfer_id: transfer_id.to_string(),
        session_id: session_id.to_string(),
        direction,
        name: name.to_string(),
        local_path: local_path.to_string(),
        remote_path: remote_path.to_string(),
        total_bytes,
        transferred_bytes,
        speed_bps,
        status,
        error,
        eta_secs,
        batch_id: batch_id.map(ToString::to_string),
        resumable,
    }));
}

#[cfg(test)]
mod transfer_tests;

#[cfg(test)]
mod tests {
    use super::*;

    const TEST_CHUNK_BYTES: usize = 32 * 1024;

    #[tokio::test]
    async fn rate_limiter_paces_bytes_updates_live_and_honors_cancellation() {
        let cancel = CancellationToken::new();
        let limiter = Arc::new(AsyncRateLimiter::new(128 * 1024));
        let start = Instant::now();
        limiter.consume(32 * 1024, &cancel).await.unwrap();
        assert!(start.elapsed() < Duration::from_millis(200));

        // Disabling rate limit mid-wait wakes blocked consumer immediately.
        let lim_bg = Arc::clone(&limiter);
        let cancel_bg = cancel.clone();
        let waiter = tokio::spawn(async move {
            lim_bg.consume(1024 * 1024, &cancel_bg).await.unwrap();
        });
        tokio::time::sleep(Duration::from_millis(20)).await;
        limiter.set_limit_bps(0);
        tokio::time::timeout(Duration::from_millis(200), waiter)
            .await
            .expect("unthrottling should wake immediately")
            .unwrap();

        limiter.set_limit_bps(64 * 1024);
        cancel.cancel();
        let err = limiter.consume(64 * 1024, &cancel).await.unwrap_err();
        assert!(matches!(err, SftpError::Cancelled));
    }

    #[tokio::test]
    async fn cancelling_second_limited_transfer_does_not_wait_for_the_first() {
        let limiter = AsyncRateLimiter::new(1);
        let first_cancel = CancellationToken::new();
        let second_cancel = CancellationToken::new();
        let first = limiter.consume(256 * 1024, &first_cancel);
        let second = limiter.consume(32 * 1024, &second_cancel);
        tokio::pin!(first, second);
        assert!(futures_util::FutureExt::now_or_never(first.as_mut()).is_none());
        assert!(futures_util::FutureExt::now_or_never(second.as_mut()).is_none());
        second_cancel.cancel();
        assert!(matches!(
            tokio::time::timeout(Duration::from_secs(1), second).await.unwrap(),
            Err(SftpError::Cancelled)
        ));
    }

    #[tokio::test]
    async fn conflict_prompt_aborts_immediately_on_cancellation() {
        let broker = ConflictBroker::new();
        let cancel = CancellationToken::new();
        let noop: EventSink = Arc::new(|_| {});
        let cancel_trigger = cancel.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(15)).await;
            cancel_trigger.cancel();
        });

        let started = Instant::now();
        let res = prompt_conflict(
            &broker,
            &noop,
            &cancel,
            SftpConflictPrompt {
                prompt_id: "p-cancel-1".into(),
                transfer_id: "tx-1".into(),
                direction: SftpTransferDirection::Upload,
                name: "app.tar.gz".into(),
                target_path: "/srv/app.tar.gz".into(),
                batch_id: None,
                source_size: Some(1024),
                source_mtime: None,
                target_size: Some(512),
                target_mtime: None,
                can_resume: true,
            },
        )
        .await;
        assert!(res.is_none());
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    struct FakeRemoteFs {
        files: Arc<Mutex<HashMap<String, Vec<u8>>>>,
        support_posix_rename: bool,
        fail_after_chunks: Option<usize>,
    }

    impl FakeRemoteFs {
        fn new(support_posix_rename: bool, fail_after_chunks: Option<usize>) -> Self {
            Self {
                files: Arc::new(Mutex::new(HashMap::new())),
                support_posix_rename,
                fail_after_chunks,
            }
        }
    }

    struct FakeRemoteWriter {
        path: String,
        buf: Vec<u8>,
        chunks_written: usize,
        fail_after_chunks: Option<usize>,
        files: Arc<Mutex<HashMap<String, Vec<u8>>>>,
    }

    impl RemoteWriter for FakeRemoteWriter {
        async fn write_packet(&mut self, data: &[u8]) -> Result<usize, SftpError> {
            if self
                .fail_after_chunks
                .is_some_and(|limit| self.chunks_written >= limit)
            {
                return Err(SftpError::Protocol("simulated mid-upload network drop".into()));
            }
            let n = data.len().min(TEST_CHUNK_BYTES);
            self.chunks_written += 1;
            self.buf.extend_from_slice(&data[..n]);
            self.files.lock().insert(self.path.clone(), self.buf.clone());
            Ok(n)
        }

        async fn apply_mtime(&mut self, _mtime: i64) {}

        async fn finish(self) -> Result<(), SftpError> {
            self.files.lock().insert(self.path, self.buf);
            Ok(())
        }

        async fn abort(self) {}
    }

    impl RemoteUploadOps for FakeRemoteFs {
        type Writer = FakeRemoteWriter;

        async fn try_exists(&self, path: &str) -> Result<bool, SftpError> {
            Ok(self.files.lock().contains_key(path))
        }

        async fn create_exclusive(&self, path: &str) -> Result<Self::Writer, SftpError> {
            let mut map = self.files.lock();
            if map.contains_key(path) {
                return Err(SftpError::Protocol("SSH_FX_FILE_ALREADY_EXISTS".into()));
            }
            map.insert(path.to_string(), Vec::new());
            Ok(FakeRemoteWriter {
                path: path.to_string(),
                buf: Vec::new(),
                chunks_written: 0,
                fail_after_chunks: self.fail_after_chunks,
                files: Arc::clone(&self.files),
            })
        }

        async fn posix_rename(&self, old_path: &str, new_path: &str) -> Result<bool, SftpError> {
            if !self.support_posix_rename {
                return Ok(false);
            }
            let mut map = self.files.lock();
            let Some(data) = map.remove(old_path) else {
                return Err(SftpError::Protocol("missing source".into()));
            };
            map.insert(new_path.to_string(), data);
            Ok(true)
        }

        async fn std_rename(&self, old_path: &str, new_path: &str) -> Result<(), SftpError> {
            let mut map = self.files.lock();
            if map.contains_key(new_path) {
                return Err(SftpError::Protocol("target already exists".into()));
            }
            let Some(data) = map.remove(old_path) else {
                return Err(SftpError::Protocol("missing source".into()));
            };
            map.insert(new_path.to_string(), data);
            Ok(())
        }

        async fn remove_file(&self, path: &str) -> Result<(), SftpError> {
            self.files.lock().remove(path);
            Ok(())
        }
    }

    struct FakeRemoteDownload {
        full_bytes: Option<Vec<u8>>,
        chunks: Vec<Result<Vec<u8>, SftpError>>,
    }

    struct FakeRemoteReader {
        full_bytes: Option<Vec<u8>>,
        offset: usize,
        chunks: std::vec::IntoIter<Result<Vec<u8>, SftpError>>,
    }

    impl RemoteReader for FakeRemoteReader {
        async fn seek_to(&mut self, offset: u64) -> Result<(), SftpError> {
            self.offset = offset as usize;
            Ok(())
        }

        async fn read_chunk(&mut self, buf: &mut [u8]) -> Result<usize, SftpError> {
            if let Some(full) = &self.full_bytes {
                if self.offset >= full.len() {
                    return Ok(0);
                }
                let n = (full.len() - self.offset).min(buf.len()).min(16);
                buf[..n].copy_from_slice(&full[self.offset..self.offset + n]);
                self.offset += n;
                return Ok(n);
            }
            match self.chunks.next() {
                None => Ok(0),
                Some(Ok(data)) => {
                    let n = data.len().min(buf.len());
                    buf[..n].copy_from_slice(&data[..n]);
                    Ok(n)
                }
                Some(Err(err)) => Err(err),
            }
        }

        async fn close_reader(self) {}
    }

    impl RemoteDownloadOps for FakeRemoteDownload {
        type Reader = FakeRemoteReader;

        async fn open_read(&self, _path: &str) -> Result<Self::Reader, SftpError> {
            Ok(FakeRemoteReader {
                full_bytes: self.full_bytes.clone(),
                offset: 0,
                chunks: self.chunks.clone().into_iter(),
            })
        }
    }

    impl Clone for SftpError {
        fn clone(&self) -> Self {
            match self {
                Self::Protocol(s) => Self::Protocol(s.clone()),
                Self::Io(e) => Self::Io(std::io::Error::new(e.kind(), e.to_string())),
                Self::Path(s) => Self::Path(s.clone()),
                Self::Conflict(s) => Self::Conflict(s.clone()),
                Self::Cancelled => Self::Cancelled,
            }
        }
    }

    #[tokio::test]
    async fn failed_or_cancelled_overwrite_upload_preserves_original_remote_file() {
        let dir = tempfile::tempdir().unwrap();
        let local_src = dir.path().join("report.txt");
        let new_payload = vec![b'N'; TEST_CHUNK_BYTES * 2 + 512];
        fs::write(&local_src, &new_payload).await.unwrap();

        let noop_events: EventSink = Arc::new(|_| {});
        let limiter = AsyncRateLimiter::new(0);

        let remote = FakeRemoteFs::new(true, Some(1));
        remote
            .files
            .lock()
            .insert("/var/data/report.txt".into(), b"ORIGINAL_REMOTE_DATA".to_vec());

        let err = upload_single_file(
            &remote,
            "tx-fail-1",
            "sess-1",
            &local_src,
            "/var/data/report.txt",
            new_payload.len() as u64,
            &limiter,
            &CancellationToken::new(),
            &noop_events,
        )
        .await
        .unwrap_err();
        assert!(matches!(err, SftpError::Protocol(_)));
        let snapshot = remote.files.lock().clone();
        assert_eq!(snapshot.len(), 1);
        assert_eq!(
            snapshot.get("/var/data/report.txt").map(Vec::as_slice),
            Some(b"ORIGINAL_REMOTE_DATA".as_slice())
        );

        let legacy_remote = FakeRemoteFs::new(false, None);
        legacy_remote
            .files
            .lock()
            .insert("/var/data/report.txt".into(), b"ORIGINAL_REMOTE_DATA".to_vec());
        upload_single_file(
            &legacy_remote,
            "tx-ok-legacy",
            "sess-1",
            &local_src,
            "/var/data/report.txt",
            new_payload.len() as u64,
            &limiter,
            &CancellationToken::new(),
            &noop_events,
        )
        .await
        .unwrap();
        let snapshot_ok = legacy_remote.files.lock().clone();
        assert_eq!(snapshot_ok.len(), 1);
        assert_eq!(
            snapshot_ok.get("/var/data/report.txt").unwrap(),
            &new_payload
        );
    }

    #[tokio::test]
    async fn download_protects_unrelated_part_file_and_supports_checkpoint_resume() {
        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("report.txt");
        let user_part = dir.path().join("report.txt.orbit-part");
        fs::write(&target, b"EXISTING_LOCAL_TARGET").await.unwrap();
        fs::write(&user_part, b"UNRELATED_USER_PART_FILE").await.unwrap();

        let noop_events: EventSink = Arc::new(|_| {});
        let limiter = AsyncRateLimiter::new(0);

        let failing_remote = FakeRemoteDownload {
            full_bytes: None,
            chunks: vec![
                Ok(b"partial-chunk".to_vec()),
                Err(SftpError::Protocol("network interrupted".into())),
            ],
        };
        let resumable_part = build_local_part_path(&target, "dl-fail-1");
        let err = download_single_file_ext(
            &failing_remote,
            "dl-fail-1",
            "sess-1",
            None,
            "/remote/report.txt",
            &target,
            Some(&resumable_part),
            false,
            true,
            Some(b"partial-chunk-AND-REMAINING-TAIL-DATA".len() as u64),
            None,
            &limiter,
            &CancellationToken::new(),
            &noop_events,
        )
        .await
        .unwrap_err();
        assert!(matches!(err, SftpError::Protocol(_)));
        assert_eq!(fs::read(&target).await.unwrap(), b"EXISTING_LOCAL_TARGET");
        assert_eq!(fs::read(&user_part).await.unwrap(), b"UNRELATED_USER_PART_FILE");
        assert_eq!(fs::read(&resumable_part).await.unwrap(), b"partial-chunk");

        // Resume from the exact 13-byte checkpoint without re-downloading the prefix!
        let full_remote = FakeRemoteDownload {
            full_bytes: Some(b"partial-chunk-AND-REMAINING-TAIL-DATA".to_vec()),
            chunks: Vec::new(),
        };
        download_single_file_ext(
            &full_remote,
            "dl-fail-1",
            "sess-1",
            None,
            "/remote/report.txt",
            &target,
            Some(&resumable_part),
            true,
            true,
            Some(b"partial-chunk-AND-REMAINING-TAIL-DATA".len() as u64),
            None,
            &limiter,
            &CancellationToken::new(),
            &noop_events,
        )
        .await
        .unwrap();
        assert_eq!(
            fs::read(&target).await.unwrap(),
            b"partial-chunk-AND-REMAINING-TAIL-DATA"
        );
        assert!(!resumable_part.exists());
        assert_eq!(fs::read(&user_part).await.unwrap(), b"UNRELATED_USER_PART_FILE");
    }

    #[tokio::test]
    async fn download_validates_known_lengths_and_accepts_unknown_lengths() {
        let temp = tempfile::tempdir().unwrap();
        let target = temp.path().join("target");
        let events: EventSink = Arc::new(|_| {});
        for (expected, data, valid) in [
            (Some(5), &b"abc"[..], false),
            (Some(0), &b"abc"[..], false),
            (Some(0), &b""[..], true),
            (None, &b"abc"[..], true),
        ] {
            fs::write(&target, b"original").await.unwrap();
            let remote = FakeRemoteDownload { full_bytes: Some(data.to_vec()), chunks: vec![] };
            let result = download_single_file_ext(
                &remote, "length", "session", None, "/file", &target, None, false, true,
                expected, None, &AsyncRateLimiter::new(0), &CancellationToken::new(), &events,
            ).await;
            assert_eq!(result.is_ok(), valid);
            assert_eq!(fs::read(&target).await.unwrap(), if valid { data } else { b"original" });
            assert!(!build_local_part_path(&target, "length").exists());
        }
    }

    #[tokio::test]
    async fn conflict_auto_rename_claims_exclusively_and_errors_when_exhausted() {
        let remote = Arc::new(FakeRemoteFs::new(true, None));
        remote
            .files
            .lock()
            .insert("/dir/archive.tar.gz".into(), b"orig".to_vec());

        let r1 = Arc::clone(&remote);
        let r2 = Arc::clone(&remote);
        let (p1, p2) = tokio::join!(
            reserve_unique_remote_path(&*r1, "/dir/archive.tar.gz"),
            reserve_unique_remote_path(&*r2, "/dir/archive.tar.gz")
        );
        let p1 = p1.unwrap();
        let p2 = p2.unwrap();
        assert_ne!(p1, p2);
        assert_ne!(p1, "/dir/archive.tar.gz");
        assert_ne!(p2, "/dir/archive.tar.gz");

        for idx in 1..=MAX_RENAME_CANDIDATES {
            remote
                .files
                .lock()
                .insert(format!("/dir/full ({idx}).txt"), Vec::new());
        }
        let exhausted_remote = reserve_unique_remote_path(&*remote, "/dir/full.txt")
            .await
            .unwrap_err();
        assert!(matches!(exhausted_remote, SftpError::Path(_)));

        let dir = tempfile::tempdir().unwrap();
        let orig_local = dir.path().join("notes.md");
        fs::write(&orig_local, b"orig").await.unwrap();
        let (l1, l2) = tokio::join!(
            reserve_unique_local_path(&orig_local),
            reserve_unique_local_path(&orig_local)
        );
        let (l1, _guard1) = l1.unwrap();
        let (l2, _guard2) = l2.unwrap();
        assert_ne!(l1, l2);
        assert_ne!(l1, orig_local);
        assert_ne!(l2, orig_local);

        let full_local = dir.path().join("exhausted.bin");
        for idx in 1..=MAX_RENAME_CANDIDATES {
            fs::write(dir.path().join(format!("exhausted ({idx}).bin")), b"x")
                .await
                .unwrap();
        }
        let exhausted_local = reserve_unique_local_path(&full_local).await.unwrap_err();
        assert!(matches!(exhausted_local, SftpError::Path(_)));
    }
}
