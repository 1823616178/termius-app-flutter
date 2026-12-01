use super::*;
use russh_sftp::protocol::{Attrs, Data, Handle, Name, Status, SftpHandle, SftpString, StatusCode};

struct ReadOnlyServer {
    bytes: &'static [u8],
    read_gate: Option<(Arc<tokio::sync::Notify>, CancellationToken)>,
}

impl russh_sftp::server::Handler for ReadOnlyServer {
    type Error = StatusCode;

    fn unimplemented(&self) -> StatusCode {
        StatusCode::OpUnsupported
    }

    async fn stat(&mut self, id: u32, _: SftpString) -> Result<Attrs, StatusCode> {
        Ok(Attrs {
            id,
            attrs: FileAttributes {
                size: Some(self.bytes.len() as u64),
                mtime: Some(42),
                permissions: Some(0o100644),
                ..Default::default()
            },
        })
    }

    async fn lstat(&mut self, id: u32, path: SftpString) -> Result<Attrs, StatusCode> {
        self.stat(id, path).await
    }

    async fn open(
        &mut self,
        id: u32,
        path: SftpString,
        _: OpenFlags,
        _: FileAttributes,
    ) -> Result<Handle, StatusCode> {
        Ok(Handle {
            id,
            handle: path.into(),
        })
    }

    async fn opendir(&mut self, id: u32, path: SftpString) -> Result<Handle, StatusCode> {
        Ok(Handle { id, handle: path.into() })
    }

    async fn readdir(&mut self, _: u32, _: SftpHandle) -> Result<Name, StatusCode> {
        Err(StatusCode::Eof)
    }

    async fn close(&mut self, _: u32, _: SftpHandle) -> Result<Status, StatusCode> {
        Err(StatusCode::Ok)
    }

    async fn read(
        &mut self,
        id: u32,
        _: SftpHandle,
        offset: u64,
        len: u32,
    ) -> Result<Data, StatusCode> {
        if let Some((started, release)) = &self.read_gate {
            started.notify_one();
            release.cancelled().await;
        }
        let start = offset as usize;
        if start >= self.bytes.len() {
            return Err(StatusCode::Eof);
        }
        Ok(Data {
            id,
            data: self.bytes[start..(start + len as usize).min(self.bytes.len())].to_vec(),
        })
    }
}

struct TestHost {
    session: Arc<LiveSftpSession>,
    events: EventSink,
    receiver: mpsc::UnboundedReceiver<CoreEvent>,
    conflicts: Arc<ConflictBroker>,
}

impl TestHost {
    async fn new(bytes: &'static [u8]) -> Self {
        let (client, server) = tokio::io::duplex(65536);
        russh_sftp::server::run(server, ReadOnlyServer { bytes, read_gate: None }).await;
        let session = LiveSftpSession::from_session(
            SftpSession::new(client).await.unwrap(),
            Uuid::new_v4().to_string(),
            None,
        );
        session.register_lease("test-lease");
        let (sender, receiver) = mpsc::unbounded_channel();
        Self {
            session,
            events: Arc::new(move |event| {
                let _ = sender.send(event);
            }),
            receiver,
            conflicts: Arc::new(ConflictBroker::new()),
        }
    }

    fn options(&self) -> TransferOptions {
        TransferOptions {
            emit_session_id: "test-lease".into(),
            limiter: Arc::new(AsyncRateLimiter::new(0)),
            concurrency: 1,
            preserve_mtime: false,
            default_conflict: None,
        }
    }

    async fn download(&self, dir: &Path) -> String {
        self.session
            .download_paths(
                vec!["/file".into()],
                dir.to_string_lossy().into_owned(),
                self.options(),
                self.conflicts.clone(),
                self.events.clone(),
            )
            .await
            .unwrap()
            .transfer_ids
            .remove(0)
    }

    async fn upload(&self, path: &Path, lease: &str) -> String {
        let mut options = self.options();
        options.emit_session_id = lease.into();
        self.session
            .upload_paths(
                vec![path.to_string_lossy().into_owned()],
                "/".into(),
                options,
                self.conflicts.clone(),
                self.events.clone(),
            )
            .await
            .unwrap()
            .transfer_ids
            .remove(0)
    }

    async fn next_event(&mut self) -> CoreEvent {
        tokio::time::timeout(Duration::from_secs(5), self.receiver.recv())
            .await
            .unwrap()
            .unwrap()
    }

    async fn expect_status(&mut self, expected: SftpTransferStatus) {
        match self.next_event().await {
            CoreEvent::SftpProgress(p) => assert_eq!(p.status, expected, "{:?}", p.error),
            _ => panic!("expected transfer status"),
        }
    }

    async fn next_conflict(&mut self) -> SftpConflictPrompt {
        match self.next_event().await {
            CoreEvent::SftpConflict(p) => p,
            _ => panic!("expected conflict prompt"),
        }
    }
}

#[tokio::test]
async fn stalled_download_allows_panel_listing_and_cancellation() {
    use SftpTransferStatus::*;
    let mut host = TestHost::new(b"panel").await;
    let dir = tempfile::tempdir().unwrap();
    let started = Arc::new(tokio::sync::Notify::new());
    let release = CancellationToken::new();
    let (client, server) = tokio::io::duplex(65536);
    russh_sftp::server::run(server, ReadOnlyServer {
        bytes: b"download",
        read_gate: Some((Arc::clone(&started), release.clone())),
    }).await;
    let channel = Arc::new(SftpSession::new(client).await.unwrap());
    *host.session.download_channel.lock().await = Arc::downgrade(&channel);

    let id = host.download(dir.path()).await;
    host.expect_status(Queued).await;
    host.expect_status(Running).await;
    tokio::time::timeout(Duration::from_secs(2), started.notified()).await.unwrap();
    let listing = tokio::time::timeout(Duration::from_secs(2), host.session.list_dir("/"))
        .await.unwrap().unwrap();
    assert_eq!(listing.path, "/");
    assert!(host.session.cancel_transfer(&id));
    host.expect_status(Cancelled).await;
    assert_eq!(host.session.active_transfer_count(), 0);
    assert!(std::fs::read_dir(dir.path()).unwrap().next().is_none());
    release.cancel();
}

#[tokio::test]
async fn serial_upload_batches_share_one_slot_across_leases() {
    use SftpTransferStatus::*;
    let dir = tempfile::tempdir().unwrap();
    let a = dir.path().join("a");
    let b = dir.path().join("b");
    fs::write(&a, b"first").await.unwrap();
    fs::write(&b, b"second").await.unwrap();
    let mut host = TestHost::new(b"existing").await;
    host.session.register_lease("drawer");
    host.session.set_file_concurrency(1);

    let first = host.upload(&a, "test-lease").await;
    host.expect_status(Queued).await;
    host.expect_status(Running).await;
    let first_prompt = host.next_conflict().await;
    assert_eq!(first_prompt.transfer_id, first);
    let second = host.upload(&b, "drawer").await;
    host.expect_status(Queued).await;
    assert!(
        tokio::time::timeout(Duration::from_millis(50), host.receiver.recv())
            .await
            .is_err()
    );

    host.conflicts
        .resolve(&first_prompt.prompt_id, SftpConflictDecision::Skip, false);
    host.expect_status(Cancelled).await;
    host.expect_status(Running).await;
    let second_prompt = host.next_conflict().await;
    assert_eq!(second_prompt.transfer_id, second);
    host.conflicts
        .resolve(&second_prompt.prompt_id, SftpConflictDecision::Skip, false);
    host.expect_status(Cancelled).await;
}

#[tokio::test]
async fn downloads_and_retries_observe_live_session_capacity() {
    use SftpTransferStatus::*;
    let dir = tempfile::tempdir().unwrap();
    let src = dir.path().join("source");
    fs::write(&src, b"source").await.unwrap();
    let mut host = TestHost::new(b"remote").await;
    host.session.set_file_concurrency(1);
    host.upload(&src, "test-lease").await;
    host.expect_status(Queued).await;
    host.expect_status(Running).await;
    let held = host.next_conflict().await;

    let download = host.download(dir.path()).await;
    host.expect_status(Queued).await;
    assert!(
        tokio::time::timeout(Duration::from_millis(50), host.receiver.recv())
            .await
            .is_err()
    );
    assert!(host.session.cancel_transfer(&download));
    host.expect_status(Cancelled).await;
    host.session
        .retry_transfer(
            &download,
            false,
            host.options().limiter,
            host.conflicts.clone(),
            host.events.clone(),
        )
        .await
        .unwrap();
    host.expect_status(Queued).await;
    assert!(
        tokio::time::timeout(Duration::from_millis(50), host.receiver.recv())
            .await
            .is_err()
    );

    // Raising the limit admits the retry while the first upload is still waiting for a decision.
    host.session.set_file_concurrency(2);
    host.expect_status(Running).await;
    host.expect_status(Completed).await;
    assert_eq!(fs::read(dir.path().join("file")).await.unwrap(), b"remote");
    host.conflicts
        .resolve(&held.prompt_id, SftpConflictDecision::Skip, false);
    host.expect_status(Cancelled).await;
}

#[tokio::test]
async fn simultaneous_hosts_recheck_the_committed_destination() {
    use SftpTransferStatus::*;
    let dir = tempfile::tempdir().unwrap();
    let target = dir.path().join("file");
    fs::write(&target, b"x").await.unwrap();
    let mut a = TestHost::new(b"first host").await;
    let mut b = TestHost::new(b"second").await;
    let first = a.download(dir.path()).await;
    a.expect_status(Queued).await;
    a.expect_status(Running).await;
    let prompt = a.next_conflict().await;

    let second = b.download(dir.path()).await;
    b.expect_status(Queued).await;
    assert_ne!(
        build_local_part_path(&target, &first),
        build_local_part_path(&target, &second)
    );
    a.conflicts
        .resolve(&prompt.prompt_id, SftpConflictDecision::Overwrite, false);
    a.expect_status(Completed).await;
    b.expect_status(Running).await;
    let next = b.next_conflict().await;
    assert_eq!(next.target_size, Some(10));
    assert!(!next.can_resume);
    b.conflicts
        .resolve(&next.prompt_id, SftpConflictDecision::Skip, false);
    b.expect_status(Cancelled).await;
    assert_eq!(fs::read(&target).await.unwrap(), b"first host");
}

#[tokio::test]
async fn queued_cancel_is_immediate_and_old_worker_cannot_run_on_retry() {
    use SftpTransferStatus::*;
    let dir = tempfile::tempdir().unwrap();
    let mut host = TestHost::new(b"fresh").await;
    let session = host.session.clone();
    session.set_file_concurrency(1);
    let permit = session.file_slots.acquire().await;
    let id = host.download(dir.path()).await;
    host.expect_status(Queued).await;
    assert!(host.session.cancel_transfer(&id));
    host.expect_status(Cancelled).await;
    assert_eq!(host.session.active_transfer_count(), 0);
    assert!(!dir.path().join("file").exists());

    let limiter = Arc::new(AsyncRateLimiter::new(0));
    for _ in 0..2 {
        assert!(host
            .session
            .retry_transfer(
                &id,
                false,
                limiter.clone(),
                host.conflicts.clone(),
                host.events.clone()
            )
            .await
            .unwrap());
    }
    host.expect_status(Queued).await;
    drop(permit);
    host.expect_status(Running).await;
    host.expect_status(Completed).await;
    assert_eq!(fs::read(dir.path().join("file")).await.unwrap(), b"fresh");
}

#[tokio::test]
async fn changed_remote_version_discards_only_its_own_checkpoint() {
    use SftpTransferStatus::*;
    let dir = tempfile::tempdir().unwrap();
    let target = dir.path().join("file");
    let mut host = TestHost::new(b"fresh").await;
    let record = TransferRecord {
        transfer_id: Uuid::new_v4().to_string(),
        emit_session_id: "test-lease".into(),
        batch_id: None,
        direction: SftpTransferDirection::Download,
        local_path: target.clone(),
        remote_path: "/file".into(),
        size: Some(5),
        source_mtime: Some(41),
        preserve_mtime: false,
    };
    let part = build_local_part_path(&target, &record.transfer_id);
    let other = build_local_part_path(&target, "other-transfer");
    fs::write(&part, b"OLD").await.unwrap();
    fs::write(&other, b"OTHER").await.unwrap();
    host.session.store_record(record.clone());
    host.session
        .retry_transfer(
            &record.transfer_id,
            true,
            host.options().limiter,
            host.conflicts.clone(),
            host.events.clone(),
        )
        .await
        .unwrap();
    host.expect_status(Queued).await;
    host.expect_status(Running).await;
    host.expect_status(Completed).await;
    assert_eq!(fs::read(target).await.unwrap(), b"fresh");
    assert_eq!(fs::read(other).await.unwrap(), b"OTHER");
    assert!(!part.exists());
}

#[tokio::test]
async fn failed_batch_validation_never_publishes_unsubmitted_files() {
    let dir = tempfile::tempdir().unwrap();
    let valid = dir.path().join("exists");
    fs::write(&valid, b"contents").await.unwrap();
    let mut host = TestHost::new(b"").await;
    let paths = [valid, dir.path().join("missing")]
        .map(|p| p.to_string_lossy().into_owned())
        .to_vec();
    let result = host
        .session
        .upload_paths(
            paths,
            "/".into(),
            host.options(),
            host.conflicts.clone(),
            host.events.clone(),
        )
        .await;
    assert!(result.is_err());
    assert!(host.receiver.try_recv().is_err());
    assert_eq!(host.session.active_transfer_count(), 0);
}

#[tokio::test]
async fn recursive_scan_failure_after_discovery_leaves_no_queued_rows() {
    let dir = tempfile::tempdir().unwrap();
    let missing = dir.path().join("removed");
    let valid = dir.path().join("valid");
    for root in [&missing, &valid] {
        std::fs::create_dir(root).unwrap();
    }
    std::fs::write(valid.join("discovered.txt"), b"contents").unwrap();
    let mut host = TestHost::new(b"").await;
    // The depth-first walker visits the last root first. Remove the other root
    // before the spawned walker runs on this current-thread runtime.
    let paths = [&missing, &valid]
        .map(|p| p.to_string_lossy().into_owned())
        .to_vec();
    host.session
        .upload_paths(
            paths,
            "/".into(),
            host.options(),
            host.conflicts.clone(),
            host.events.clone(),
        )
        .await
        .unwrap();
    std::fs::remove_dir(missing).unwrap();
    host.expect_status(SftpTransferStatus::Failed).await;
    assert_eq!(host.session.active_transfer_count(), 0);
    assert!(host.session.records.lock().is_empty());
}

#[test]
fn batch_resume_only_applies_to_resumable_conflicts() {
    use SftpConflictDecision::*;
    assert_eq!(applicable_decision(Some(Resume), false), None);
    assert_eq!(applicable_decision(Some(Resume), true), Some(Resume));
    assert_eq!(applicable_decision(Some(Skip), false), Some(Skip));
}
