use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use base64::{engine::general_purpose::STANDARD, Engine as _};
use chrono::Utc;
use orbit_core::db::OrbitDb;
use orbit_core::diagnostics::DiagnosticLog;
use orbit_core::known_hosts::format_host_for_known_hosts;
use orbit_core::models::{
    CoreEvent, HostSyncExtrasRow, SyncAccountPatch, SyncAccountRow, SyncCommitFingerprint,
    SyncCommitGroupRow, SyncCommitHostRow, SyncCommitPayload, SyncCommitTunnelRow, TunnelRule,
    TunnelType,
};
use parking_lot::Mutex as SyncMutex;
use reqwest::{header, Client, Method};
use serde_json::{json, Map, Value};
use tokio::sync::Mutex as AsyncMutex;
use tokio::task::JoinHandle;
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::crypto::{
    create_vault_material, decrypt_sync_document, encrypt_sync_document, recover_vault_with_key,
    rotate_vault_key_materials, unlock_vault_with_password,
};
use crate::merge::{
    build_local_wire_document, normalize_remote_document, three_way_merge, HostSyncExtras,
    LocalSyncSource, MergeResult,
};
use crate::models::{
    validate_sync_server_url, SyncCapabilities, SyncConflict, SyncConflictResolutionItem,
    SyncDevice, SyncDocumentEnvelope, SyncDocumentV1, SyncError, SyncFormDefaults, SyncLoginInput,
    SyncPreferencesResult, SyncPreferencesUpdate, SyncRegisterInput, SyncRevisionInfo,
    SyncStatusSnapshot, SyncVaultCreateInput, SyncVaultCreateResult, SyncVaultRecoverInput,
    SyncVaultUnlockInput, VaultMetadataWire, WireTunnel, SYNC_AES_ALGORITHM,
    SYNC_KEY_CAPABILITY_MESSAGE, SYNC_SCHEMA_VERSION,
};

const REQUEST_TIMEOUT_SECS: u64 = 12;
const MAX_RETRY_429: usize = 2;
const MAX_CONFLICT_RACE_RETRIES: usize = 5;
const AUTO_SYNC_DEBOUNCE_MS: u64 = 1500;
const APP_VERSION: &str = "1.4.0";

pub type SyncEventSink = Arc<dyn Fn(CoreEvent) + Send + Sync>;

#[derive(Default)]
struct SyncRuntimeState {
    account: Option<SyncAccountRow>,
    access_token: Option<String>,
    refresh_token: Option<String>,
    vault_metadata: Option<VaultMetadataWire>,
    vault_key: Option<Zeroizing<[u8; 32]>>,
    syncing: bool,
    offline: bool,
    last_error: Option<String>,
    pending_conflicts: Vec<SyncConflict>,
    ui_backgrounded: bool,
    deferred_by_background: bool,
    pending_auto_sync: Option<JoinHandle<()>>,
}

impl SyncRuntimeState {
    fn can_auto_sync(&self) -> bool {
        self.access_token.is_some()
            && self.vault_key.is_some()
            && self.pending_conflicts.is_empty()
            && self.account.as_ref().is_some_and(|a| {
                a.auto_sync && a.write_mode != "local-only" && !a.read_only_remote_schema
            })
    }
}

struct RemoteDocumentFetch {
    revision: String,
    etag: Option<String>,
    envelope: SyncDocumentEnvelope,
}

pub struct SyncService {
    db: Arc<OrbitDb>,
    client: Client,
    events: SyncEventSink,
    diagnostics: Arc<DiagnosticLog>,
    op_lock: AsyncMutex<()>,
    refresh_lock: AsyncMutex<()>,
    state: SyncMutex<SyncRuntimeState>,
    local_mutation_epoch: AtomicU64,
    disposed: AtomicBool,
}

impl SyncService {
    pub fn new(
        db: Arc<OrbitDb>,
        events: SyncEventSink,
        diagnostics: Arc<DiagnosticLog>,
    ) -> Arc<Self> {
        let client = build_http_client();

        let svc = Arc::new(Self {
            db,
            client,
            events,
            diagnostics,
            op_lock: AsyncMutex::new(()),
            refresh_lock: AsyncMutex::new(()),
            state: SyncMutex::new(SyncRuntimeState::default()),
            local_mutation_epoch: AtomicU64::new(0),
            disposed: AtomicBool::new(false),
        });
        svc.init_from_db();
        svc
    }

    fn init_from_db(&self) {
        let account = self.db.get_sync_account().ok().flatten();
        let mut st = self.state.lock();
        if st.vault_key.is_none() {
            if let Some(acc) = &account {
                if acc.vault_id.is_some() {
                    if let Some(blob) = &acc.encrypted_vault_key {
                        if let Some(vk) = self.decrypt_vault_key_blob(blob) {
                            st.vault_key = Some(vk);
                        }
                    }
                }
            }
        }
        st.account = account;
    }

    pub fn shutdown(&self) {
        self.disposed.store(true, Ordering::SeqCst);
        let mut st = self.state.lock();
        if let Some(h) = st.pending_auto_sync.take() {
            h.abort();
        }
        st.access_token = None;
        st.refresh_token = None;
        st.vault_key = None;
    }

    pub fn get_status(&self) -> SyncStatusSnapshot {
        if self.state.lock().account.is_none() {
            self.init_from_db();
        }
        self.build_status()
    }

    pub fn get_defaults(&self) -> SyncFormDefaults {
        if self.state.lock().account.is_none() {
            self.init_from_db();
        }
        let st = self.state.lock();
        let acc = st.account.as_ref();
        SyncFormDefaults {
            server_url: acc.map(|a| a.server_url.clone()).unwrap_or_default(),
            allow_insecure_http: acc.map(|a| a.allow_insecure_http).unwrap_or(false),
            email: acc
                .filter(|a| a.remember_email)
                .map(|a| a.email.clone())
                .unwrap_or_default(),
            remember_email: acc.map(|a| a.remember_email).unwrap_or(true),
            keep_signed_in: acc.map(|a| a.keep_signed_in).unwrap_or(false),
            encryption_available: self.db.vault().status().available,
        }
    }

    pub fn set_ui_backgrounded(self: &Arc<Self>, backgrounded: bool) {
        let should_resume_sync = {
            let mut st = self.state.lock();
            if st.ui_backgrounded == backgrounded {
                return;
            }
            st.ui_backgrounded = backgrounded;
            if backgrounded {
                if let Some(h) = st.pending_auto_sync.take() {
                    h.abort();
                    st.deferred_by_background = true;
                }
                false
            } else if st.deferred_by_background {
                st.deferred_by_background = false;
                true
            } else {
                false
            }
        };
        if should_resume_sync {
            self.schedule_auto_sync();
        }
    }

    pub fn notify_local_mutation(self: &Arc<Self>) {
        self.local_mutation_epoch.fetch_add(1, Ordering::SeqCst);
        let _ = self.db.mark_sync_pending();
        if let Ok(acc) = self.db.get_sync_account() {
            self.state.lock().account = acc;
        }
        self.emit_status();
        self.schedule_auto_sync();
    }

    fn schedule_auto_sync(self: &Arc<Self>) {
        let mut st = self.state.lock();
        if self.disposed.load(Ordering::SeqCst) {
            return;
        }
        if st.ui_backgrounded {
            st.deferred_by_background = true;
            return;
        }
        if !st.can_auto_sync() {
            return;
        }
        if let Some(old) = st.pending_auto_sync.take() {
            old.abort();
        }
        let this = Arc::clone(self);
        st.pending_auto_sync = Some(tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(AUTO_SYNC_DEBOUNCE_MS)).await;
            let _guard = this.op_lock.lock().await;
            {
                let mut st = this.state.lock();
                // A replacement can abort us while we're acquiring the operation lock.
                if !st
                    .pending_auto_sync
                    .as_ref()
                    .is_some_and(|task| task.id() == tokio::task::id())
                {
                    return;
                }
                st.pending_auto_sync.take();
                if this.disposed.load(Ordering::SeqCst) || !st.can_auto_sync() {
                    return;
                }
            }
            if let Err(err) = this.sync_locked().await {
                this.diagnostics
                    .write("sync", &format!("auto-sync failed: {err}"));
            }
        }));
    }

    pub async fn resume_session(self: &Arc<Self>) {
        if self.disposed.load(Ordering::SeqCst) {
            return;
        }
        let _guard = self.op_lock.lock().await;
        self.init_from_db();

        let account = self.state.lock().account.clone();
        let Some(acc) = account else {
            self.emit_status();
            return;
        };
        if !acc.keep_signed_in || acc.encrypted_refresh_token.is_none() {
            if acc.encrypted_refresh_token.is_some() && !acc.keep_signed_in {
                if let Ok(cleared) = self.db.clear_sync_auth() {
                    self.state.lock().account = cleared;
                }
            }
            self.emit_status();
            return;
        }
        if let Err(err) = validate_sync_server_url(&acc.server_url, acc.allow_insecure_http) {
            self.clear_local_auth_state();
            self.state.lock().last_error = Some(err.to_string());
            self.emit_status();
            return;
        }
        if !self.db.vault().status().available {
            self.clear_local_auth_state();
            self.state.lock().last_error = Some("系统凭据保护不可用，请重新登录。".into());
            self.emit_status();
            return;
        }
        let refresh_token = match acc
            .encrypted_refresh_token
            .as_deref()
            .and_then(|b| self.db.vault().decrypt(b).ok())
            .filter(|s| !s.is_empty())
        {
            Some(tok) => tok,
            None => {
                self.clear_local_auth_state();
                self.state.lock().last_error = Some("本地保持登录凭据无法解密，请重新登录。".into());
                self.emit_status();
                return;
            }
        };

        self.state.lock().refresh_token = Some(refresh_token);
        match self.refresh_access_token_single_flight().await {
            Ok(()) => {
                if let Err(err) = self.fetch_me_and_vault_status().await {
                    self.record_resume_error(err);
                    self.emit_status();
                    return;
                }
                let should_sync = {
                    let st = self.state.lock();
                    st.vault_key.is_some()
                        && st.access_token.is_some()
                        && st.account.as_ref().is_some_and(|a| {
                            a.auto_sync
                                && a.write_mode != "local-only"
                                && !a.read_only_remote_schema
                        })
                };
                if should_sync {
                    if let Err(err) = self.perform_sync_cycle(None).await {
                        self.record_resume_error(err);
                    }
                } else {
                    let mut st = self.state.lock();
                    st.offline = false;
                    st.last_error = None;
                }
            }
            Err(err) => {
                self.record_resume_error(err);
            }
        }
        self.emit_status();
    }

    fn record_resume_error(&self, err: SyncError) {
        match err {
            SyncError::Network(msg) => {
                let mut st = self.state.lock();
                st.offline = true;
                st.last_error = Some(msg);
            }
            SyncError::Http {
                status: 401 | 403, ..
            } => {
                self.clear_local_auth_state();
                self.state.lock().last_error = Some("保持登录会话已失效，请重新登录。".into());
            }
            other => {
                self.diagnostics
                    .write("sync", &format!("resume_session failed: {other}"));
                self.state.lock().last_error = Some(other.to_string());
            }
        }
    }

    pub async fn register(&self, input: SyncRegisterInput) -> Result<SyncStatusSnapshot, SyncError> {
        let email = input.email.trim().to_string();
        if !email.contains('@') || email.len() < 3 {
            return Err(SyncError::Validation("请输入有效的邮箱地址".into()));
        }
        if input.password.len() < 10 {
            return Err(SyncError::Validation("注册账号密码至少需要 10 位".into()));
        }
        let server_url = validate_sync_server_url(&input.server_url, input.allow_insecure_http)?;
        let _guard = self.op_lock.lock().await;
        self.authenticate(
            "register",
            server_url,
            input.allow_insecure_http,
            email,
            input.password,
            input.invite_code,
            input.remember_email,
            input.keep_signed_in,
            input.device_name,
        )
        .await
    }

    pub async fn login(&self, input: SyncLoginInput) -> Result<SyncStatusSnapshot, SyncError> {
        let email = input.email.trim().to_string();
        if !email.contains('@') || email.len() < 3 {
            return Err(SyncError::Validation("请输入有效的邮箱地址".into()));
        }
        if input.password.is_empty() {
            return Err(SyncError::Validation("请输入账号密码".into()));
        }
        let server_url = validate_sync_server_url(&input.server_url, input.allow_insecure_http)?;
        let _guard = self.op_lock.lock().await;
        self.authenticate(
            "login",
            server_url,
            input.allow_insecure_http,
            email,
            input.password,
            None,
            input.remember_email,
            input.keep_signed_in,
            input.device_name,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn authenticate(
        &self,
        mode: &str,
        server_url: String,
        allow_insecure_http: bool,
        email: String,
        password: String,
        invite_code: Option<String>,
        remember_email: bool,
        keep_signed_in: bool,
        device_name_input: Option<String>,
    ) -> Result<SyncStatusSnapshot, SyncError> {
        self.cancel_auto_sync();
        if keep_signed_in && !self.db.vault().status().available {
            return Err(SyncError::Storage(
                "系统凭据保护不可用，无法启用保持登录状态。".into(),
            ));
        }

        let existing = self.db.get_sync_account().map_err(map_db_err)?;
        let same_account = existing.as_ref().is_some_and(|e| {
            e.server_url == server_url && e.email.eq_ignore_ascii_case(&email)
        });
        let fallback_device_name = device_name_input
            .filter(|s| !s.trim().is_empty())
            .or_else(|| existing.as_ref().map(|e| e.device_name.clone()).filter(|s| !s.is_empty()))
            .unwrap_or_else(default_device_name);

        let mut body = json!({
            "email": email,
            "password": password,
            "device": {
                "name": fallback_device_name,
                "platform": desktop_platform_name(),
                "appVersion": APP_VERSION,
            }
        });
        if mode == "register" {
            if let Some(code) = invite_code.filter(|c| !c.trim().is_empty()) {
                body["inviteCode"] = Value::String(code.trim().to_string());
            }
        }

        let path = if mode == "register" {
            "/api/v1/auth/register"
        } else {
            "/api/v1/auth/login"
        };

        let (data, _) = self
            .request_json_with_meta(
                &server_url,
                path,
                Method::POST,
                Some(body),
                HashMap::new(),
                false,
                false,
                Some(allow_insecure_http),
            )
            .await?;

        let access_token = data
            .get("accessToken")
            .and_then(Value::as_str)
            .ok_or_else(|| SyncError::Http {
                status: 500,
                message: "服务端未返回 accessToken".into(),
                code: None,
            })?
            .to_string();
        let refresh_token = data
            .get("refreshToken")
            .and_then(Value::as_str)
            .ok_or_else(|| SyncError::Http {
                status: 500,
                message: "服务端未返回 refreshToken".into(),
                code: None,
            })?
            .to_string();

        let resp_email = data
            .pointer("/user/email")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .unwrap_or(email);
        let device_id = data
            .pointer("/device/id")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .or_else(|| existing.as_ref().map(|e| e.device_id.clone()).filter(|s| !s.is_empty()))
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        let device_name = data
            .pointer("/device/name")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .unwrap_or(fallback_device_name);

        let encrypted_refresh_token = if keep_signed_in {
            Some(
                self.db
                    .vault()
                    .encrypt(&refresh_token)
                    .map_err(|e| SyncError::Storage(e.to_string()))?,
            )
        } else {
            None
        };

        let patch = SyncAccountPatch {
            server_url: Some(server_url),
            allow_insecure_http: Some(allow_insecure_http),
            email: Some(resp_email),
            remember_email: Some(remember_email),
            keep_signed_in: Some(keep_signed_in),
            auto_sync: Some(if same_account {
                existing.as_ref().map(|e| e.auto_sync).unwrap_or(true)
            } else {
                true
            }),
            device_id: Some(device_id),
            device_name: Some(device_name),
            encrypted_refresh_token: Some(encrypted_refresh_token),
            encrypted_vault_key: if same_account { None } else { Some(None) },
            vault_id: if same_account { None } else { Some(None) },
            key_version: if same_account { None } else { Some(1) },
            sync_passwords: if same_account { None } else { Some(false) },
            sync_private_keys: Some(false),
            reset_sync_cursor: !same_account,
            ..Default::default()
        };
        let saved_account = self.db.upsert_sync_account(&patch).map_err(map_db_err)?;

        {
            let mut st = self.state.lock();
            if !same_account {
                st.vault_key = None;
                st.vault_metadata = None;
            }
            st.account = Some(saved_account);
            st.access_token = Some(access_token);
            st.refresh_token = Some(refresh_token);
            st.pending_conflicts.clear();
            st.offline = false;
            st.last_error = None;
        }

        self.fetch_me_and_vault_status().await?;
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    pub async fn logout(&self) -> Result<SyncStatusSnapshot, SyncError> {
        let _guard = self.op_lock.lock().await;
        self.cancel_auto_sync();
        let (server_url, has_token) = {
            let st = self.state.lock();
            (
                st.account.as_ref().map(|a| a.server_url.clone()),
                st.access_token.is_some(),
            )
        };
        if let (Some(url), true) = (server_url.filter(|u| !u.is_empty()), has_token) {
            let _ = self
                .request_json_with_meta(
                    &url,
                    "/api/v1/auth/logout",
                    Method::POST,
                    Some(json!({})),
                    HashMap::new(),
                    true,
                    false,
                    None,
                )
                .await;
        }
        self.clear_local_auth_state();
        {
            let mut st = self.state.lock();
            st.last_error = None;
            st.offline = false;
        }
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    pub async fn create_vault(
        &self,
        input: SyncVaultCreateInput,
    ) -> Result<SyncVaultCreateResult, SyncError> {
        if input.master_password.len() < 8 {
            return Err(SyncError::Validation("保管库主密码至少需要 8 位".into()));
        }
        let _guard = self.op_lock.lock().await;
        let server_url = self.require_signed_in_server_url()?;
        if let Some(existing) = self.try_fetch_vault_metadata(&server_url).await? {
            self.state.lock().vault_metadata = Some(existing);
            return Err(SyncError::Validation(
                "云端已存在保管库，请使用主密码解锁或使用恢复密钥恢复。".into(),
            ));
        }

        let pw = input.master_password;
        let created = tokio::task::spawn_blocking(move || create_vault_material(1, &pw))
            .await
            .map_err(|e| SyncError::Crypto(format!("密钥派生线程异常: {e}")))??;

        let mut headers = HashMap::new();
        headers.insert("Idempotency-Key".to_string(), Uuid::new_v4().to_string());
        let body = serde_json::to_value(&created.envelope)
            .map_err(|e| SyncError::Crypto(e.to_string()))?;

        let (saved_meta, _) = self
            .request_json_with_meta(
                &server_url,
                "/api/v1/vault",
                Method::POST,
                Some(body),
                headers,
                true,
                true,
                None,
            )
            .await?;

        let vault_id = saved_meta
            .get("id")
            .and_then(Value::as_str)
            .ok_or_else(|| SyncError::Http {
                status: 500,
                message: "服务端未返回保管库 ID".into(),
                code: None,
            })?
            .to_string();
        let key_version = saved_meta
            .get("keyVersion")
            .and_then(Value::as_u64)
            .map(|v| v as u32)
            .unwrap_or(1);

        let mut meta = created.envelope;
        meta.id = Some(vault_id.clone());
        meta.key_version = key_version;

        let encrypted_vault_key = self.encrypt_vault_key_if_available(&created.vault_key);
        let updated_acc = self
            .db
            .upsert_sync_account(&SyncAccountPatch {
                vault_id: Some(Some(vault_id)),
                key_version: Some(key_version),
                encrypted_vault_key: Some(encrypted_vault_key),
                reset_sync_cursor: true,
                ..Default::default()
            })
            .map_err(map_db_err)?;

        {
            let mut st = self.state.lock();
            st.vault_metadata = Some(meta);
            st.vault_key = Some(created.vault_key);
            st.account = Some(updated_acc);
            st.last_error = None;
        }

        self.perform_sync_cycle(None).await?;
        let status = self.build_status();
        self.emit_status();
        Ok(SyncVaultCreateResult {
            status,
            recovery_key: created.recovery_key,
        })
    }

    pub async fn unlock_vault(
        &self,
        input: SyncVaultUnlockInput,
    ) -> Result<SyncStatusSnapshot, SyncError> {
        if input.master_password.is_empty() {
            return Err(SyncError::Validation("请输入保管库主密码".into()));
        }
        let _guard = self.op_lock.lock().await;
        let server_url = self.require_signed_in_server_url()?;
        let meta = self.ensure_vault_metadata(&server_url).await?;
        let meta_clone = meta.clone();
        let pw = input.master_password;
        let vault_key =
            tokio::task::spawn_blocking(move || unlock_vault_with_password(&meta_clone, &pw))
                .await
                .map_err(|e| SyncError::Crypto(format!("解密线程异常: {e}")))??;

        let encrypted_vault_key = self.encrypt_vault_key_if_available(&vault_key);
        let updated_acc = self
            .db
            .upsert_sync_account(&SyncAccountPatch {
                vault_id: Some(meta.id.clone()),
                key_version: Some(meta.key_version),
                encrypted_vault_key: Some(encrypted_vault_key),
                ..Default::default()
            })
            .map_err(map_db_err)?;

        {
            let mut st = self.state.lock();
            st.vault_key = Some(vault_key);
            st.account = Some(updated_acc);
            st.last_error = None;
        }

        self.perform_sync_cycle(None).await?;
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    pub async fn recover_vault(
        &self,
        input: SyncVaultRecoverInput,
    ) -> Result<SyncStatusSnapshot, SyncError> {
        if input.recovery_key.trim().is_empty() {
            return Err(SyncError::Validation("请输入恢复密钥（SPM1-...）".into()));
        }
        let new_pw = input
            .new_master_password
            .filter(|s| !s.is_empty());
        if let Some(pw) = &new_pw {
            if pw.len() < 8 {
                return Err(SyncError::Validation("新保管库主密码至少需要 8 位".into()));
            }
            if input
                .current_account_password
                .as_deref()
                .unwrap_or("")
                .is_empty()
            {
                return Err(SyncError::Validation(
                    "重置保管库主密码需要同时输入当前账号登录密码以验证身份。".into(),
                ));
            }
        }

        let _guard = self.op_lock.lock().await;
        let server_url = self.require_signed_in_server_url()?;
        let meta = self.ensure_vault_metadata(&server_url).await?;
        let meta_clone = meta.clone();
        let rec_key = input.recovery_key;
        let new_pw_clone = new_pw.clone();
        let recovered = tokio::task::spawn_blocking(move || {
            recover_vault_with_key(&meta_clone, &rec_key, new_pw_clone.as_deref())
        })
        .await
        .map_err(|e| SyncError::Crypto(format!("恢复线程异常: {e}")))??;

        let mut effective_meta = meta.clone();
        if let Some(updated_env) = recovered.updated_envelope {
            let mut body_val = serde_json::to_value(&updated_env)
                .map_err(|e| SyncError::Crypto(e.to_string()))?;
            if let Some(obj) = body_val.as_object_mut() {
                obj.remove("id");
                obj.insert(
                    "currentPassword".to_string(),
                    Value::String(input.current_account_password.unwrap_or_default()),
                );
            }
            let (saved_val, _) = self
                .request_json_with_meta(
                    &server_url,
                    "/api/v1/vault/key-envelope",
                    Method::PUT,
                    Some(body_val),
                    HashMap::new(),
                    true,
                    true,
                    None,
                )
                .await?;
            if let Ok(saved_meta) = serde_json::from_value::<VaultMetadataWire>(saved_val) {
                effective_meta = VaultMetadataWire {
                    id: saved_meta.id.or(meta.id.clone()),
                    ..saved_meta
                };
            } else {
                effective_meta = updated_env;
            }
        }

        let encrypted_vault_key = self.encrypt_vault_key_if_available(&recovered.vault_key);
        let updated_acc = self
            .db
            .upsert_sync_account(&SyncAccountPatch {
                vault_id: Some(effective_meta.id.clone()),
                key_version: Some(effective_meta.key_version),
                encrypted_vault_key: Some(encrypted_vault_key),
                ..Default::default()
            })
            .map_err(map_db_err)?;

        {
            let mut st = self.state.lock();
            st.vault_metadata = Some(effective_meta);
            st.vault_key = Some(recovered.vault_key);
            st.account = Some(updated_acc);
            st.last_error = None;
        }

        self.perform_sync_cycle(None).await?;
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    pub async fn lock_vault(&self) -> Result<SyncStatusSnapshot, SyncError> {
        let _guard = self.op_lock.lock().await;
        self.cancel_auto_sync();
        if self.state.lock().account.is_some() {
            let updated = self
                .db
                .upsert_sync_account(&SyncAccountPatch {
                    encrypted_vault_key: Some(None),
                    ..Default::default()
                })
                .map_err(map_db_err)?;
            self.state.lock().account = Some(updated);
        }
        {
            let mut st = self.state.lock();
            st.vault_key = None;
            st.pending_conflicts.clear();
            st.last_error = None;
        }
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    pub async fn sync_now(&self) -> Result<SyncStatusSnapshot, SyncError> {
        let _guard = self.op_lock.lock().await;
        self.cancel_auto_sync();
        self.sync_locked().await
    }

    async fn sync_locked(&self) -> Result<SyncStatusSnapshot, SyncError> {
        let _ = self.require_signed_in_server_url()?;
        {
            let st = self.state.lock();
            if st.vault_key.is_none() {
                return Err(SyncError::Validation("保管库未解锁，请先输入主密码解锁".into()));
            }
            if !st.pending_conflicts.is_empty() {
                return Err(SyncError::Validation(
                    "存在待处理的同步冲突，请先选择保留本地或远端版本".into(),
                ));
            }
        }
        self.perform_sync_cycle(None).await?;
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    pub async fn resolve_conflicts(
        &self,
        resolutions: Vec<SyncConflictResolutionItem>,
    ) -> Result<SyncStatusSnapshot, SyncError> {
        let _guard = self.op_lock.lock().await;
        let _ = self.require_signed_in_server_url()?;
        if self.state.lock().vault_key.is_none() {
            return Err(SyncError::Validation("保管库未解锁".into()));
        }
        let mut map = HashMap::new();
        for item in resolutions {
            map.insert(item.conflict_id, item.choice);
        }
        self.perform_sync_cycle(Some(&map)).await?;
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    pub async fn update_preferences(
        &self,
        input: SyncPreferencesUpdate,
    ) -> Result<SyncPreferencesResult, SyncError> {
        let _guard = self.op_lock.lock().await;
        if self.state.lock().account.is_none() {
            self.init_from_db();
        }
        let acc = self
            .state
            .lock()
            .account
            .clone()
            .ok_or_else(|| SyncError::Validation("请先登录同步账号".into()))?;

        let prev_sync_passwords = acc.sync_passwords;
        let next_sync_passwords = input.sync_passwords.unwrap_or(prev_sync_passwords);
        let disabling_passwords = input.sync_passwords == Some(false) && prev_sync_passwords;
        let enabling_passwords = input.sync_passwords == Some(true) && !prev_sync_passwords;

        let mut rotated_recovery_key: Option<String> = None;

        // Disabling password sync performs real Vault Key Rotation + password-stripped re-upload!
        if disabling_passwords {
            let server_url = self.require_signed_in_server_url()?;
            if self.state.lock().vault_key.is_none() {
                return Err(SyncError::Validation(
                    "关闭密码加密同步并轮换密钥前，请先解锁保管库".into(),
                ));
            }
            let master_pw = input
                .master_password
                .filter(|s| s.len() >= 8)
                .ok_or_else(|| {
                    SyncError::Validation(
                        "关闭密码同步需要触发保管库密钥轮换，请输入保管库主密码（至少 8 位）以加密新密钥。"
                            .into(),
                    )
                })?;
            let account_pw = input
                .current_account_password
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    SyncError::Validation(
                        "关闭密码同步需要向服务端验证账号身份，请输入当前账号登录密码。".into(),
                    )
                })?;
            let vault_id = acc
                .vault_id
                .clone()
                .or_else(|| {
                    self.state
                        .lock()
                        .vault_metadata
                        .as_ref()
                        .and_then(|m| m.id.clone())
                })
                .ok_or_else(|| SyncError::Validation("缺少保管库 ID".into()))?;
            let next_key_version = acc.key_version + 1;

            let rotated =
                tokio::task::spawn_blocking(move || rotate_vault_key_materials(next_key_version, &master_pw))
                    .await
                    .map_err(|e| SyncError::Crypto(format!("密钥轮换线程异常: {e}")))??;

            let source = self.build_local_sync_source(&acc, false)?;
            let now_iso = Utc::now().to_rfc3339();
            let clean_doc = build_local_wire_document(&source, &now_iso)?;
            let reencrypted_envelope = encrypt_sync_document(
                &rotated.vault_key,
                &vault_id,
                next_key_version,
                &clean_doc,
            )?;
            let next_base_json = serde_json::to_string(&clean_doc)
                .map_err(|e| SyncError::Crypto(e.to_string()))?;

            let current_head = self.fetch_remote_document(&server_url).await?;
            let base_rev = current_head
                .as_ref()
                .map(|r| r.revision.as_str())
                .or(acc.last_revision.as_deref())
                .unwrap_or("0");

            let mut headers = HashMap::new();
            headers.insert("Idempotency-Key".to_string(), Uuid::new_v4().to_string());
            headers.insert("If-Match".to_string(), format_revision_if_match(base_rev));

            let body = json!({
                "currentPassword": account_pw,
                "keyEnvelope": rotated.envelope,
                "document": {
                    "schemaVersion": reencrypted_envelope.schema_version,
                    "keyVersion": reencrypted_envelope.key_version,
                    "algorithm": reencrypted_envelope.algorithm,
                    "nonce": reencrypted_envelope.nonce,
                    "ciphertext": reencrypted_envelope.ciphertext,
                    "ciphertextHash": reencrypted_envelope.ciphertext_hash,
                }
            });

            let (rotate_res, _) = self
                .request_json_with_meta(
                    &server_url,
                    "/api/v1/vault/rotate",
                    Method::POST,
                    Some(body),
                    headers,
                    true,
                    true,
                    None,
                )
                .await?;

            let rev_str = json_revision_to_string(rotate_res.get("revision"))
                .unwrap_or_else(|| base_rev.to_string());
            let committed_kv = rotate_res
                .get("keyVersion")
                .and_then(Value::as_u64)
                .map(|v| v as u32)
                .unwrap_or(next_key_version);
            let etag = format_revision_if_match(&rev_str);

            self.db
                .record_sync_checkpoint(
                    Some(&rev_str),
                    Some(&etag),
                    Some(&next_base_json),
                    acc.doc_extra_json.as_deref(),
                    acc.preserved_tunnels_json.as_deref(),
                    Some(committed_kv),
                    Some(false),
                )
                .map_err(map_db_err)?;

            let enc_vk = self.encrypt_vault_key_if_available(&rotated.vault_key);
            let refreshed_acc = self
                .db
                .upsert_sync_account(&SyncAccountPatch {
                    encrypted_vault_key: Some(enc_vk),
                    key_version: Some(committed_kv),
                    sync_passwords: Some(false),
                    ..Default::default()
                })
                .map_err(map_db_err)?;

            let fresh_meta = self.try_fetch_vault_metadata(&server_url).await.ok().flatten();
            {
                let mut st = self.state.lock();
                st.vault_key = Some(rotated.vault_key);
                st.vault_metadata = fresh_meta.or(Some(rotated.envelope));
                st.account = Some(refreshed_acc);
                st.last_error = None;
            }
            rotated_recovery_key = Some(rotated.recovery_key);
        }

        let next_encrypted_refresh = if let Some(keep) = input.keep_signed_in {
            if !keep {
                Some(None)
            } else {
                let rt = self.state.lock().refresh_token.clone();
                if let Some(token) = rt {
                    if !self.db.vault().status().available {
                        return Err(SyncError::Storage(
                            "系统凭据保护不可用，无法保存保持登录状态。".into(),
                        ));
                    }
                    let enc = self
                        .db
                        .vault()
                        .encrypt(&token)
                        .map_err(|e| SyncError::Storage(e.to_string()))?;
                    Some(Some(enc))
                } else {
                    None
                }
            }
        } else {
            None
        };

        let validated_url = if let Some(raw_url) = input.server_url {
            let allow_http = input.allow_insecure_http.unwrap_or(false);
            Some(validate_sync_server_url(&raw_url, allow_http)?)
        } else {
            None
        };

        let updated_acc = self
            .db
            .upsert_sync_account(&SyncAccountPatch {
                server_url: validated_url,
                allow_insecure_http: input.allow_insecure_http,
                remember_email: input.remember_email,
                keep_signed_in: input.keep_signed_in,
                auto_sync: input.auto_sync,
                write_mode: input.write_mode.clone(),
                encrypted_refresh_token: next_encrypted_refresh,
                sync_passwords: Some(next_sync_passwords),
                pending_changes: if enabling_passwords { Some(true) } else { None },
                ..Default::default()
            })
            .map_err(map_db_err)?;

        let should_sync_now = {
            let mut st = self.state.lock();
            st.account = Some(updated_acc.clone());
            let unlocked = st.vault_key.is_some();
            let signed_in = st.access_token.is_some();
            unlocked
                && signed_in
                && (enabling_passwords
                    || (input.write_mode.as_deref() == Some("realtime")
                        && updated_acc.pending_changes))
        };

        if should_sync_now {
            self.perform_sync_cycle(None).await?;
        }

        let status = self.build_status();
        self.emit_status();
        Ok(SyncPreferencesResult {
            status,
            rotated_recovery_key,
        })
    }

    pub async fn list_devices(&self) -> Result<Vec<SyncDevice>, SyncError> {
        let server_url = self.require_signed_in_server_url()?;
        let current_device_id = self
            .state
            .lock()
            .account
            .as_ref()
            .map(|a| a.device_id.clone())
            .unwrap_or_default();
        let (data, _) = self
            .request_json_with_meta(
                &server_url,
                "/api/v1/devices",
                Method::GET,
                None,
                HashMap::new(),
                true,
                true,
                None,
            )
            .await?;

        let arr = if data.is_array() {
            data.as_array().cloned().unwrap_or_default()
        } else {
            data.get("items")
                .or_else(|| data.get("devices"))
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default()
        };

        let mut out = Vec::new();
        for item in arr {
            if let Ok(mut dev) = serde_json::from_value::<SyncDevice>(item) {
                if !dev.current && dev.id == current_device_id {
                    dev.current = true;
                }
                out.push(dev);
            }
        }
        Ok(out)
    }

    pub async fn revoke_device(&self, device_id: &str) -> Result<Vec<SyncDevice>, SyncError> {
        let server_url = self.require_signed_in_server_url()?;
        let current_device_id = self
            .state
            .lock()
            .account
            .as_ref()
            .map(|a| a.device_id.clone())
            .unwrap_or_default();
        if device_id == current_device_id {
            return Err(SyncError::Validation(
                "不能吊销当前正在使用的设备会话，请使用“退出登录”断开连接。".into(),
            ));
        }
        let encoded = encode_path_segment(device_id);
        self.request_json_with_meta(
            &server_url,
            &format!("/api/v1/devices/{encoded}"),
            Method::DELETE,
            None,
            HashMap::new(),
            true,
            true,
            None,
        )
        .await?;
        self.list_devices().await
    }

    pub async fn list_revisions(&self) -> Result<Vec<SyncRevisionInfo>, SyncError> {
        let server_url = self.require_signed_in_server_url()?;
        let (data, _) = self
            .request_json_with_meta(
                &server_url,
                "/api/v1/sync/revisions",
                Method::GET,
                None,
                HashMap::new(),
                true,
                true,
                None,
            )
            .await?;

        let arr = data
            .get("items")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();

        let mut out = Vec::new();
        for item in arr {
            let revision = match json_revision_to_string(item.get("revision")) {
                Some(r) => r,
                None => continue,
            };
            let (dev_id, dev_name) = match item.get("createdByDevice") {
                Some(Value::String(s)) => (Some(s.clone()), Some(s.clone())),
                Some(Value::Object(obj)) => {
                    let id = obj.get("id").and_then(Value::as_str).map(ToString::to_string);
                    let name = obj
                        .get("name")
                        .and_then(Value::as_str)
                        .map(ToString::to_string)
                        .or_else(|| id.clone());
                    (id, name)
                }
                _ => (None, None),
            };
            out.push(SyncRevisionInfo {
                revision,
                schema_version: item
                    .get("schemaVersion")
                    .and_then(Value::as_u64)
                    .unwrap_or(1) as u32,
                key_version: item.get("keyVersion").and_then(Value::as_u64).unwrap_or(1) as u32,
                algorithm: item
                    .get("algorithm")
                    .and_then(Value::as_str)
                    .unwrap_or(SYNC_AES_ALGORITHM)
                    .to_string(),
                ciphertext_hash: item
                    .get("ciphertextHash")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                created_at: item
                    .get("createdAt")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                created_by_device_id: dev_id,
                created_by_device_name: dev_name,
            });
        }
        Ok(out)
    }

    pub async fn restore_revision(&self, revision: &str) -> Result<SyncStatusSnapshot, SyncError> {
        if revision.is_empty() || !revision.bytes().all(|b| b.is_ascii_digit()) {
            return Err(SyncError::Validation("无效的历史版本号".into()));
        }
        let _guard = self.op_lock.lock().await;
        let server_url = self.require_signed_in_server_url()?;
        let (vault_key, vault_id, acc) = self.require_unlocked_vault()?;

        let head = self.fetch_remote_document(&server_url).await?;
        let base_rev = head
            .as_ref()
            .map(|h| h.revision.as_str())
            .or(acc.last_revision.as_deref())
            .unwrap_or("0");

        let mut headers = HashMap::new();
        headers.insert("Idempotency-Key".to_string(), Uuid::new_v4().to_string());
        headers.insert("If-Match".to_string(), format_revision_if_match(base_rev));

        self.request_json_with_meta(
            &server_url,
            &format!("/api/v1/sync/revisions/{revision}/restore"),
            Method::POST,
            Some(json!({})),
            headers,
            true,
            true,
            None,
        )
        .await?;

        let restored = self
            .fetch_remote_document(&server_url)
            .await?
            .ok_or_else(|| SyncError::Http {
                status: 404,
                message: "历史版本恢复后拉取远端文档失败".into(),
                code: None,
            })?;

        let decrypted = decrypt_sync_document(&vault_key, &vault_id, &restored.envelope)?;
        if decrypted.read_only_schema {
            let _ = self.db.set_sync_read_only_schema(decrypted.schema_version);
            self.state.lock().account = self.db.get_sync_account().ok().flatten();
            return Err(SyncError::Validation(format!(
                "历史文档版本 v{} 高于当前支持版本 v{SYNC_SCHEMA_VERSION}，无法直接恢复",
                decrypted.schema_version
            )));
        }

        let now_iso = Utc::now().to_rfc3339();
        let remote_doc = normalize_remote_document(&decrypted.raw_document, &now_iso);
        let source = self.build_local_sync_source(&acc, remote_doc.preferences.sync_passwords)?;
        // Force remote-authoritative restore by merging with local deleted ids resolved to remote
        let mut remote_all_res = HashMap::new();
        let first_pass = three_way_merge(
            &source,
            None,
            Some(&remote_doc),
            &remote_all_res,
            &now_iso,
        )?;
        for c in &first_pass.conflicts {
            remote_all_res.insert(c.id.clone(), "remote".to_string());
        }
        let mut merged = if first_pass.conflicts.is_empty() {
            first_pass
        } else {
            three_way_merge(&source, None, Some(&remote_doc), &remote_all_res, &now_iso)?
        };
        // Also drop local hosts that did not exist in the restored snapshot
        let restored_ids: std::collections::HashSet<&str> = remote_doc
            .servers
            .iter()
            .map(|s| s.profile.id.as_str())
            .collect();
        for h in &source.hosts {
            if !restored_ids.contains(h.id.as_str()) {
                merged.deleted_host_ids.push(h.id.clone());
            }
        }
        merged
            .local_host_updates
            .retain(|u| restored_ids.contains(u.host.id.as_str()));

        self.commit_merge_to_db(&merged, Some(&restored.revision), restored.etag.as_deref())?;
        {
            let mut st = self.state.lock();
            st.pending_conflicts.clear();
            st.last_error = None;
            st.account = self.db.get_sync_account().ok().flatten();
        }
        (self.events)(CoreEvent::SyncDataChanged);
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    async fn perform_sync_cycle(
        &self,
        resolutions: Option<&HashMap<String, String>>,
    ) -> Result<(), SyncError> {
        {
            let mut st = self.state.lock();
            st.syncing = true;
            st.offline = false;
            st.last_error = None;
        }
        self.emit_status();

        let result = self.sync_core_loop(resolutions).await;
        {
            let mut st = self.state.lock();
            st.syncing = false;
            if let Err(err) = &result {
                if matches!(err, SyncError::Network(_)) {
                    st.offline = true;
                }
                st.last_error = Some(err.to_string());
            }
        }
        self.emit_status();
        result
    }

    async fn sync_core_loop(
        &self,
        resolutions: Option<&HashMap<String, String>>,
    ) -> Result<(), SyncError> {
        let server_url = self.require_signed_in_server_url()?;
        let empty_res = HashMap::new();
        let res_map = resolutions.unwrap_or(&empty_res);

        for _attempt in 0..MAX_CONFLICT_RACE_RETRIES {
            let (vault_key, vault_id, acc) = self.require_unlocked_vault()?;
            let remote = self.fetch_remote_document(&server_url).await?;

            if let Some(ref rem) = remote {
                if rem.envelope.key_version != acc.key_version {
                    let latest_meta = self.try_fetch_vault_metadata(&server_url).await?;
                    if latest_meta
                        .as_ref()
                        .is_some_and(|m| m.key_version > acc.key_version)
                    {
                        self.handle_remote_key_version_mismatch(&server_url, latest_meta)
                            .await?;
                    }
                }
            }

            let snapshot_epoch = self.local_mutation_epoch.load(Ordering::SeqCst);
            let now_iso = Utc::now().to_rfc3339();
            let base_doc = self.decrypt_base_doc_if_present(&acc);
            let remote_doc = if let Some(ref rem) = remote {
                let decrypted = decrypt_sync_document(&vault_key, &vault_id, &rem.envelope)?;
                if decrypted.read_only_schema {
                    let _ = self.db.set_sync_read_only_schema(decrypted.schema_version);
                    let mut st = self.state.lock();
                    st.account = self.db.get_sync_account().ok().flatten();
                    st.pending_conflicts.clear();
                    st.last_error = Some(format!(
                        "远端同步文档版本 v{} 高于当前支持版本 v{SYNC_SCHEMA_VERSION}，已进入只读保护模式以防覆盖数据。",
                        decrypted.schema_version
                    ));
                    return Ok(());
                }
                Some(normalize_remote_document(&decrypted.raw_document, &now_iso))
            } else {
                None
            };

            let source = self.build_local_sync_source(&acc, acc.sync_passwords)?;
            let merged = three_way_merge(
                &source,
                base_doc.as_ref(),
                remote_doc.as_ref(),
                res_map,
                &now_iso,
            )?;

            if !merged.conflicts.is_empty() {
                self.state.lock().pending_conflicts = merged.conflicts;
                return Ok(());
            }

            let mut target_revision = remote.as_ref().map(|r| r.revision.clone());
            let mut target_etag = remote.as_ref().and_then(|r| r.etag.clone());

            if merged.needs_upload {
                let upload_env = encrypt_sync_document(
                    &vault_key,
                    &vault_id,
                    acc.key_version,
                    &merged.merged,
                )?;
                match self
                    .put_remote_document(
                        &server_url,
                        remote.as_ref().map(|r| r.revision.as_str()),
                        &upload_env,
                    )
                    .await
                {
                    Ok((next_rev, next_etag)) => {
                        target_revision = Some(next_rev);
                        target_etag = next_etag;
                    }
                    Err(SyncError::Http {
                        status: 409,
                        ref code,
                        ..
                    }) => {
                        if code.as_deref() == Some("VAULT_KEY_VERSION_MISMATCH") {
                            let meta = self.try_fetch_vault_metadata(&server_url).await?;
                            self.handle_remote_key_version_mismatch(&server_url, meta)
                                .await?;
                        }
                        continue;
                    }
                    Err(other) => return Err(other),
                }
            }

            if self.local_mutation_epoch.load(Ordering::SeqCst) != snapshot_epoch {
                if merged.needs_upload {
                    let base_json = serde_json::to_string(&merged.merged).ok();
                    let doc_extra_json = if merged.merged.extra.is_empty() {
                        None
                    } else {
                        serde_json::to_string(&merged.merged.extra).ok()
                    };
                    let tunnels_json = if merged.preserved_tunnels.is_empty() {
                        None
                    } else {
                        serde_json::to_string(&merged.preserved_tunnels).ok()
                    };
                    let _ = self.db.record_sync_checkpoint(
                        target_revision.as_deref(),
                        target_etag.as_deref(),
                        base_json.as_deref(),
                        doc_extra_json.as_deref(),
                        tunnels_json.as_deref(),
                        None,
                        None,
                    );
                    self.state.lock().account = self.db.get_sync_account().ok().flatten();
                }
                continue;
            }

            self.commit_merge_to_db(
                &merged,
                target_revision.as_deref(),
                target_etag.as_deref(),
            )?;

            {
                let mut st = self.state.lock();
                st.pending_conflicts.clear();
                st.account = self.db.get_sync_account().ok().flatten();
            }
            (self.events)(CoreEvent::SyncDataChanged);
            return Ok(());
        }

        Err(SyncError::Http {
            status: 409,
            message: "远端文档并发更新频繁，请稍后重试。".into(),
            code: None,
        })
    }

    async fn handle_remote_key_version_mismatch(
        &self,
        _server_url: &str,
        latest_meta: Option<VaultMetadataWire>,
    ) -> Result<(), SyncError> {
        let msg = if let Some(ref meta) = latest_meta {
            let _ = self.db.upsert_sync_account(&SyncAccountPatch {
                vault_id: Some(meta.id.clone()),
                key_version: Some(meta.key_version),
                encrypted_vault_key: Some(None),
                ..Default::default()
            });
            format!(
                "检测到保管库密钥已轮换至 v{}，请重新使用主密码解锁以同步最新文档。",
                meta.key_version
            )
        } else {
            let _ = self.db.upsert_sync_account(&SyncAccountPatch {
                encrypted_vault_key: Some(None),
                ..Default::default()
            });
            "检测到保管库密钥已在其他设备轮换，请重新使用主密码解锁以同步最新文档。".to_string()
        };

        let mut st = self.state.lock();
        st.vault_key = None;
        st.vault_metadata = latest_meta;
        st.account = self.db.get_sync_account().ok().flatten();
        Err(SyncError::Validation(msg))
    }

    fn build_local_sync_source(
        &self,
        acc: &SyncAccountRow,
        sync_passwords: bool,
    ) -> Result<LocalSyncSource, SyncError> {
        let hosts = self.db.list_hosts().map_err(map_db_err)?;
        let groups = self.db.list_groups().map_err(map_db_err)?;
        let plaintext_passwords = self.db.list_host_secret_plaintexts().map_err(map_db_err)?;

        let known_list = self.db.list_db_known_hosts().map_err(map_db_err)?;
        let mut fingerprints_by_key = HashMap::with_capacity(known_list.len());
        for entry in known_list {
            fingerprints_by_key.entry(entry.host_key).or_insert(entry.fingerprint);
        }
        let mut known_fingerprints = HashMap::new();
        for host in &hosts {
            let key = format_host_for_known_hosts(&host.address, host.port);
            if let Some(found) = fingerprints_by_key.get(&key) {
                known_fingerprints.insert(
                    format!("{}:{}", host.address, host.port),
                    found.clone(),
                );
            }
        }

        let raw_host_extras = self.db.list_host_sync_extras().map_err(map_db_err)?;
        let mut host_extras = HashMap::new();
        for (id, row) in raw_host_extras {
            host_extras.insert(
                id,
                HostSyncExtras {
                    raw_auth_type: row.raw_auth_type,
                    server_extra: row
                        .server_extra_json
                        .as_deref()
                        .and_then(|s| serde_json::from_str::<Map<String, Value>>(s).ok())
                        .unwrap_or_default(),
                    profile_extra: row
                        .profile_extra_json
                        .as_deref()
                        .and_then(|s| serde_json::from_str::<Map<String, Value>>(s).ok())
                        .unwrap_or_default(),
                    secrets: row
                        .secrets_json
                        .as_deref()
                        .and_then(|s| serde_json::from_str(s).ok())
                        .unwrap_or_default(),
                },
            );
        }

        let raw_group_extras = self.db.list_group_sync_extras().map_err(map_db_err)?;
        let mut group_extras = HashMap::new();
        for (id, raw) in raw_group_extras {
            if let Ok(m) = serde_json::from_str::<Map<String, Value>>(&raw) {
                group_extras.insert(id, m);
            }
        }

        let local_tunnels = self.db.list_tunnels().map_err(map_db_err)?;
        let raw_tunnel_extras = self.db.list_tunnel_sync_extras().map_err(map_db_err)?;
        let mut tunnel_extras: HashMap<String, Map<String, Value>> = HashMap::new();
        for (id, raw) in raw_tunnel_extras {
            if let Ok(m) = serde_json::from_str::<Map<String, Value>>(&raw) {
                tunnel_extras.insert(id, m);
            }
        }
        let preserved_tunnels: Vec<WireTunnel> = local_tunnels
            .into_iter()
            .map(|t| WireTunnel {
                id: t.id.clone(),
                name: t.name,
                server_id: t.host_id,
                group_id: t.group_id,
                tunnel_type: t.tunnel_type.as_str().to_string(),
                listen_host: t.listen_host,
                listen_port: i64::from(t.listen_port),
                dest_host: t.dest_host,
                dest_port: i64::from(t.dest_port),
                dest_server_id: t.dest_server_id,
                auto_reconnect: t.auto_reconnect,
                enabled: t.enabled,
                extra: tunnel_extras.remove(&t.id).unwrap_or_default(),
            })
            .collect();
        let doc_extra: Map<String, Value> = acc
            .doc_extra_json
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok())
            .unwrap_or_default();

        Ok(LocalSyncSource {
            hosts,
            host_extras,
            plaintext_passwords,
            known_fingerprints,
            groups,
            group_extras,
            preserved_tunnels,
            sync_passwords,
            sync_private_keys: acc.sync_private_keys,
            doc_extra,
        })
    }

    fn commit_merge_to_db(
        &self,
        merged: &MergeResult,
        revision: Option<&str>,
        etag: Option<&str>,
    ) -> Result<(), SyncError> {
        let hosts = merged
            .local_host_updates
            .iter()
            .map(|u| SyncCommitHostRow {
                host: u.host.clone(),
                extras: HostSyncExtrasRow {
                    host_id: u.host.id.clone(),
                    raw_auth_type: u.sync_extras.raw_auth_type.clone(),
                    server_extra_json: if u.sync_extras.server_extra.is_empty() {
                        None
                    } else {
                        serde_json::to_string(&u.sync_extras.server_extra).ok()
                    },
                    profile_extra_json: if u.sync_extras.profile_extra.is_empty() {
                        None
                    } else {
                        serde_json::to_string(&u.sync_extras.profile_extra).ok()
                    },
                    secrets_json: if u.sync_extras.secrets.is_empty() {
                        None
                    } else {
                        serde_json::to_string(&u.sync_extras.secrets).ok()
                    },
                },
                plaintext_password: u.plaintext_password.clone(),
                password_touched: u.password_touched,
            })
            .collect();

        let groups = merged
            .local_groups
            .iter()
            .map(|g| SyncCommitGroupRow {
                group: g.group.clone(),
                unknown_extra_json: if g.unknown_extra.is_empty() {
                    None
                } else {
                    serde_json::to_string(&g.unknown_extra).ok()
                },
            })
            .collect();

        let fingerprints = merged
            .remote_host_fingerprints
            .iter()
            .map(|fp| SyncCommitFingerprint {
                host_key: format_host_for_known_hosts(&fp.address, fp.port),
                fingerprint: fp.fingerprint.clone(),
            })
            .collect();

        let base_doc_json = serde_json::to_string(&merged.merged).ok();
        let doc_extra_json = if merged.merged.extra.is_empty() {
            None
        } else {
            serde_json::to_string(&merged.merged.extra).ok()
        };
        let preserved_tunnels_json = if merged.preserved_tunnels.is_empty() {
            None
        } else {
            serde_json::to_string(&merged.preserved_tunnels).ok()
        };

        let now_iso = Utc::now().to_rfc3339();
        let tunnels = merged
            .preserved_tunnels
            .iter()
            .map(|t| SyncCommitTunnelRow {
                tunnel: TunnelRule {
                    id: t.id.clone(),
                    name: t.name.clone(),
                    host_id: t.server_id.clone(),
                    group_id: t.group_id.clone(),
                    tunnel_type: TunnelType::from_db(&t.tunnel_type),
                    listen_host: t.listen_host.clone(),
                    listen_port: u16::try_from(t.listen_port.clamp(0, 65535)).unwrap_or(0),
                    dest_host: t.dest_host.clone(),
                    dest_port: u16::try_from(t.dest_port.clamp(0, 65535)).unwrap_or(0),
                    dest_server_id: t.dest_server_id.clone(),
                    auto_reconnect: t.auto_reconnect,
                    enabled: t.enabled,
                    notes: String::new(),
                    updated_at: now_iso.clone(),
                },
                unknown_extra_json: if t.extra.is_empty() {
                    None
                } else {
                    serde_json::to_string(&t.extra).ok()
                },
            })
            .collect();

        self.db
            .apply_sync_commit(&SyncCommitPayload {
                hosts,
                deleted_host_ids: merged.deleted_host_ids.clone(),
                groups,
                tunnels,
                deleted_tunnel_ids: merged.deleted_tunnel_ids.clone(),
                fingerprints,
                sync_passwords: merged.next_sync_passwords,
                sync_private_keys: merged.next_sync_private_keys,
                revision: revision.map(ToString::to_string),
                etag: etag.map(ToString::to_string),
                base_doc_json,
                doc_extra_json,
                preserved_tunnels_json,
            })
            .map_err(map_db_err)
    }

    async fn fetch_me_and_vault_status(&self) -> Result<(), SyncError> {
        let server_url = self.require_signed_in_server_url()?;
        let (me, _) = self
            .request_json_with_meta(
                &server_url,
                "/api/v1/me",
                Method::GET,
                None,
                HashMap::new(),
                true,
                true,
                None,
            )
            .await?;

        let vault_meta = self.try_fetch_vault_metadata(&server_url).await?;
        let cur_acc = self
            .state
            .lock()
            .account
            .clone()
            .ok_or_else(|| SyncError::Validation("缺少账号状态".into()))?;

        let next_email = me
            .pointer("/user/email")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .unwrap_or_else(|| cur_acc.email.clone());
        let next_device_id = me
            .get("deviceId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .unwrap_or_else(|| cur_acc.device_id.clone());

        let updated_acc = if let Some(ref meta) = vault_meta {
            let vault_changed = cur_acc
                .vault_id
                .as_deref()
                .zip(meta.id.as_deref())
                .is_some_and(|(a, b)| a != b);
            if vault_changed {
                self.state.lock().vault_key = None;
            }
            self.db
                .upsert_sync_account(&SyncAccountPatch {
                    email: Some(next_email),
                    device_id: Some(next_device_id),
                    vault_id: Some(meta.id.clone().or(cur_acc.vault_id.clone())),
                    key_version: Some(meta.key_version),
                    encrypted_vault_key: if vault_changed { Some(None) } else { None },
                    reset_sync_cursor: vault_changed,
                    ..Default::default()
                })
                .map_err(map_db_err)?
        } else {
            if cur_acc.vault_id.is_some() {
                self.state.lock().vault_key = None;
            }
            self.db
                .upsert_sync_account(&SyncAccountPatch {
                    email: Some(next_email),
                    device_id: Some(next_device_id),
                    vault_id: Some(None),
                    key_version: Some(1),
                    encrypted_vault_key: if cur_acc.vault_id.is_some() {
                        Some(None)
                    } else {
                        None
                    },
                    reset_sync_cursor: cur_acc.vault_id.is_some(),
                    ..Default::default()
                })
                .map_err(map_db_err)?
        };

        let mut st = self.state.lock();
        st.vault_metadata = vault_meta;
        if st.vault_key.is_none() && updated_acc.vault_id.is_some() {
            if let Some(blob) = &updated_acc.encrypted_vault_key {
                st.vault_key = self.decrypt_vault_key_blob(blob);
            }
        }
        st.account = Some(updated_acc);
        Ok(())
    }

    async fn ensure_vault_metadata(&self, server_url: &str) -> Result<VaultMetadataWire, SyncError> {
        let meta = self
            .try_fetch_vault_metadata(server_url)
            .await?
            .ok_or_else(|| {
                SyncError::Validation("云端尚未创建加密保管库，请先创建保管库主密码".into())
            })?;
        self.state.lock().vault_metadata = Some(meta.clone());
        Ok(meta)
    }

    async fn try_fetch_vault_metadata(
        &self,
        server_url: &str,
    ) -> Result<Option<VaultMetadataWire>, SyncError> {
        match self
            .request_json_with_meta(
                server_url,
                "/api/v1/vault/key-envelope",
                Method::GET,
                None,
                HashMap::new(),
                true,
                true,
                None,
            )
            .await
        {
            Ok((val, _)) => {
                if val.is_null() {
                    return Ok(None);
                }
                let meta: VaultMetadataWire = serde_json::from_value(val)
                    .map_err(|e| SyncError::Crypto(format!("解析保管库元数据失败: {e}")))?;
                Ok(Some(meta))
            }
            Err(SyncError::Http { status: 404, .. }) => Ok(None),
            Err(other) => Err(other),
        }
    }

    async fn fetch_remote_document(
        &self,
        server_url: &str,
    ) -> Result<Option<RemoteDocumentFetch>, SyncError> {
        match self
            .request_json_with_meta(
                server_url,
                "/api/v1/sync/document",
                Method::GET,
                None,
                HashMap::new(),
                true,
                true,
                None,
            )
            .await
        {
            Ok((val, etag)) => {
                if val.is_null() {
                    return Ok(None);
                }
                let revision =
                    json_revision_to_string(val.get("revision")).unwrap_or_else(|| "0".to_string());
                let schema_version = val
                    .get("schemaVersion")
                    .and_then(Value::as_u64)
                    .unwrap_or(1) as u32;
                let key_version = val.get("keyVersion").and_then(Value::as_u64).unwrap_or(1) as u32;
                let algorithm = val
                    .get("algorithm")
                    .and_then(Value::as_str)
                    .unwrap_or(SYNC_AES_ALGORITHM)
                    .to_string();
                let nonce = val
                    .get("nonce")
                    .and_then(Value::as_str)
                    .ok_or_else(|| SyncError::Crypto("远端同步信封缺少 nonce".into()))?
                    .to_string();
                let ciphertext = val
                    .get("ciphertext")
                    .and_then(Value::as_str)
                    .ok_or_else(|| SyncError::Crypto("远端同步信封缺少 ciphertext".into()))?
                    .to_string();
                let ciphertext_hash = val
                    .get("ciphertextHash")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let updated_by_device_id = val
                    .get("updatedByDeviceId")
                    .and_then(Value::as_str)
                    .map(ToString::to_string);
                let updated_at = val
                    .get("updatedAt")
                    .and_then(Value::as_str)
                    .map(ToString::to_string);

                let final_etag = etag.or_else(|| Some(format_revision_if_match(&revision)));
                Ok(Some(RemoteDocumentFetch {
                    revision: revision.clone(),
                    etag: final_etag,
                    envelope: SyncDocumentEnvelope {
                        revision: Some(revision),
                        schema_version,
                        key_version,
                        algorithm,
                        nonce,
                        ciphertext,
                        ciphertext_hash,
                        updated_by_device_id,
                        updated_at,
                    },
                }))
            }
            Err(SyncError::Http {
                status: 404,
                ref code,
                ..
            }) => {
                if code.as_deref() == Some("VAULT_NOT_FOUND") {
                    let mut st = self.state.lock();
                    st.vault_key = None;
                    st.vault_metadata = None;
                    return Err(SyncError::Validation(
                        "云端尚未创建或已重置保管库，请重新创建或同步保管库状态。".into(),
                    ));
                }
                Ok(None)
            }
            Err(other) => Err(other),
        }
    }

    async fn put_remote_document(
        &self,
        server_url: &str,
        base_revision: Option<&str>,
        envelope: &SyncDocumentEnvelope,
    ) -> Result<(String, Option<String>), SyncError> {
        let mut headers = HashMap::new();
        headers.insert("Idempotency-Key".to_string(), Uuid::new_v4().to_string());
        headers.insert(
            "If-Match".to_string(),
            format_revision_if_match(base_revision.unwrap_or("0")),
        );
        let body = json!({
            "schemaVersion": envelope.schema_version,
            "keyVersion": envelope.key_version,
            "algorithm": envelope.algorithm,
            "nonce": envelope.nonce,
            "ciphertext": envelope.ciphertext,
            "ciphertextHash": envelope.ciphertext_hash,
        });
        let (data, etag) = self
            .request_json_with_meta(
                server_url,
                "/api/v1/sync/document",
                Method::PUT,
                Some(body),
                headers,
                true,
                true,
                None,
            )
            .await?;

        let next_rev =
            json_revision_to_string(data.get("revision")).unwrap_or_else(|| "1".to_string());
        let final_etag = etag.or_else(|| Some(format_revision_if_match(&next_rev)));
        Ok((next_rev, final_etag))
    }

    async fn refresh_access_token_single_flight(&self) -> Result<(), SyncError> {
        let _guard = self.refresh_lock.lock().await;
        let (server_url, allow_http, refresh_token, keep_signed_in) = {
            let st = self.state.lock();
            let acc = st.account.as_ref().ok_or_else(|| SyncError::Http {
                status: 401,
                message: "缺少同步账号信息，请重新登录".into(),
                code: None,
            })?;
            let rt = st.refresh_token.clone().ok_or_else(|| SyncError::Http {
                status: 401,
                message: "缺少刷新凭据，请重新登录".into(),
                code: None,
            })?;
            (
                acc.server_url.clone(),
                acc.allow_insecure_http,
                rt,
                acc.keep_signed_in,
            )
        };

        let (data, _) = self
            .request_json_with_meta(
                &server_url,
                "/api/v1/auth/refresh",
                Method::POST,
                Some(json!({ "refreshToken": refresh_token })),
                HashMap::new(),
                false,
                false,
                Some(allow_http),
            )
            .await?;

        let new_access = data
            .get("accessToken")
            .and_then(Value::as_str)
            .ok_or_else(|| SyncError::Http {
                status: 401,
                message: "刷新会话响应无效".into(),
                code: None,
            })?
            .to_string();
        let new_refresh = data
            .get("refreshToken")
            .and_then(Value::as_str)
            .ok_or_else(|| SyncError::Http {
                status: 401,
                message: "刷新会话响应无效".into(),
                code: None,
            })?
            .to_string();

        let enc_refresh = if keep_signed_in && self.db.vault().status().available {
            self.db.vault().encrypt(&new_refresh).ok()
        } else {
            None
        };
        let updated_acc = self
            .db
            .upsert_sync_account(&SyncAccountPatch {
                email: data
                    .pointer("/user/email")
                    .and_then(Value::as_str)
                    .map(ToString::to_string),
                device_id: data
                    .pointer("/device/id")
                    .and_then(Value::as_str)
                    .map(ToString::to_string),
                device_name: data
                    .pointer("/device/name")
                    .and_then(Value::as_str)
                    .map(ToString::to_string),
                encrypted_refresh_token: Some(enc_refresh),
                ..Default::default()
            })
            .map_err(map_db_err)?;

        let mut st = self.state.lock();
        st.access_token = Some(new_access);
        st.refresh_token = Some(new_refresh);
        st.account = Some(updated_acc);
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    async fn request_json_with_meta(
        &self,
        server_url: &str,
        path: &str,
        method: Method,
        body: Option<Value>,
        extra_headers: HashMap<String, String>,
        with_auth: bool,
        allow_retry_auth: bool,
        allow_insecure_http_override: Option<bool>,
    ) -> Result<(Value, Option<String>), SyncError> {
        let allow_http = allow_insecure_http_override.unwrap_or_else(|| {
            self.state
                .lock()
                .account
                .as_ref()
                .map(|a| a.allow_insecure_http)
                .unwrap_or(false)
        });
        let base_url = validate_sync_server_url(server_url, allow_http)?;
        let url = format!("{base_url}{path}");

        for retry in 0..=MAX_RETRY_429 {
            let mut req = self
                .client
                .request(method.clone(), &url)
                .header(header::ACCEPT, "application/json");
            for (k, v) in &extra_headers {
                req = req.header(k.as_str(), v.as_str());
            }
            if with_auth {
                let token = self
                    .state
                    .lock()
                    .access_token
                    .clone()
                    .ok_or_else(|| SyncError::Http {
                        status: 401,
                        message: "尚未登录或会话已过期".into(),
                        code: None,
                    })?;
                req = req.bearer_auth(token);
            }
            if let Some(ref payload) = body {
                req = req.json(payload);
            }

            let resp = req.send().await.map_err(|err| {
                if err.is_timeout() {
                    SyncError::Network("同步服务器请求超时，当前已保留本地离线数据。".into())
                } else {
                    SyncError::Network(
                        "无法连接同步服务器，请检查网络或服务地址（本地数据不受影响）。".into(),
                    )
                }
            })?;

            let status = resp.status();
            let etag = resp
                .headers()
                .get(header::ETAG)
                .and_then(|v| v.to_str().ok())
                .map(ToString::to_string);
            let retry_after = resp
                .headers()
                .get(header::RETRY_AFTER)
                .and_then(|v| v.to_str().ok())
                .map(ToString::to_string);

            if status.as_u16() == 401 && with_auth && allow_retry_auth {
                let has_refresh = self.state.lock().refresh_token.is_some();
                if has_refresh {
                    if let Err(refresh_err) = Box::pin(self.refresh_access_token_single_flight()).await {
                        if matches!(
                            refresh_err,
                            SyncError::Http {
                                status: 401 | 403,
                                ..
                            }
                        ) {
                            self.clear_local_auth_state();
                            self.emit_status();
                        }
                        return Err(refresh_err);
                    }
                    return Box::pin(self.request_json_with_meta(
                        server_url,
                        path,
                        method,
                        body,
                        extra_headers,
                        with_auth,
                        false,
                        allow_insecure_http_override,
                    ))
                    .await;
                }
            }

            if status.as_u16() == 429 && retry < MAX_RETRY_429 {
                let wait_ms = parse_retry_after_ms(retry_after.as_deref());
                tokio::time::sleep(Duration::from_millis(wait_ms)).await;
                continue;
            }

            let text = resp.text().await.unwrap_or_default();
            let parsed: Value = if text.trim().is_empty() {
                Value::Null
            } else {
                serde_json::from_str(&text).unwrap_or(Value::Null)
            };

            if !status.is_success() {
                let nested = parsed.get("data").and_then(Value::as_object);
                let code = nested
                    .and_then(|d| d.get("code"))
                    .and_then(Value::as_str)
                    .or_else(|| parsed.get("code").and_then(Value::as_str))
                    .map(ToString::to_string);
                let message = nested
                    .and_then(|d| d.get("message"))
                    .and_then(Value::as_str)
                    .or_else(|| parsed.get("error").and_then(Value::as_str))
                    .or_else(|| parsed.get("message").and_then(Value::as_str))
                    .map(ToString::to_string)
                    .unwrap_or_else(|| format!("同步服务返回 HTTP {}", status.as_u16()));
                return Err(SyncError::Http {
                    status: status.as_u16(),
                    message,
                    code,
                });
            }

            return Ok((parsed, etag));
        }

        Err(SyncError::Http {
            status: 429,
            message: "同步服务器限流，请稍后再试。".into(),
            code: None,
        })
    }

    fn require_signed_in_server_url(&self) -> Result<String, SyncError> {
        let st = self.state.lock();
        if st.access_token.is_none() {
            return Err(SyncError::Validation("请先登录同步账号".into()));
        }
        let url = st
            .account
            .as_ref()
            .map(|a| a.server_url.clone())
            .filter(|u| !u.is_empty())
            .ok_or_else(|| SyncError::Validation("请先登录同步账号".into()))?;
        Ok(url)
    }

    fn require_unlocked_vault(&self) -> Result<(Zeroizing<[u8; 32]>, String, SyncAccountRow), SyncError> {
        let st = self.state.lock();
        let acc = st
            .account
            .clone()
            .ok_or_else(|| SyncError::Validation("请先登录同步账号".into()))?;
        let vk = st
            .vault_key
            .clone()
            .ok_or_else(|| SyncError::Validation("保管库未解锁，请先输入主密码解锁".into()))?;
        let vault_id = acc
            .vault_id
            .clone()
            .or_else(|| st.vault_metadata.as_ref().and_then(|m| m.id.clone()))
            .ok_or_else(|| SyncError::Validation("云端尚未创建加密保管库".into()))?;
        Ok((vk, vault_id, acc))
    }

    fn clear_local_auth_state(&self) {
        let cleared = self.db.clear_sync_auth().ok().flatten();
        let mut st = self.state.lock();
        st.access_token = None;
        st.refresh_token = None;
        st.vault_key = None;
        st.vault_metadata = None;
        st.pending_conflicts.clear();
        st.account = cleared;
    }

    fn cancel_auto_sync(&self) {
        if let Some(h) = self.state.lock().pending_auto_sync.take() {
            h.abort();
        }
    }

    fn encrypt_vault_key_if_available(&self, key: &[u8; 32]) -> Option<Vec<u8>> {
        if !self.db.vault().status().available {
            return None;
        }
        let b64 = Zeroizing::new(STANDARD.encode(key));
        self.db.vault().encrypt(&b64).ok()
    }

    fn decrypt_vault_key_blob(&self, blob: &[u8]) -> Option<Zeroizing<[u8; 32]>> {
        if !self.db.vault().status().available || blob.is_empty() {
            return None;
        }
        let b64 = Zeroizing::new(self.db.vault().decrypt(blob).ok()?);
        let raw = STANDARD.decode(b64.as_bytes()).ok()?;
        if raw.len() != 32 {
            return None;
        }
        let mut out = Zeroizing::new([0u8; 32]);
        out.copy_from_slice(&raw);
        Some(out)
    }

    fn decrypt_base_doc_if_present(&self, acc: &SyncAccountRow) -> Option<SyncDocumentV1> {
        let cipher = acc.base_doc_cipher.as_deref()?;
        if cipher.is_empty() || !self.db.vault().status().available {
            return None;
        }
        let json_str = self.db.vault().decrypt(cipher).ok()?;
        let val: Value = serde_json::from_str(&json_str).ok()?;
        let obj = val.as_object()?;
        Some(normalize_remote_document(obj, &Utc::now().to_rfc3339()))
    }

    fn build_status(&self) -> SyncStatusSnapshot {
        let st = self.state.lock();
        let acc = st.account.as_ref();
        let signed_in = acc.is_some() && st.access_token.is_some();
        let vault_configured = acc.and_then(|a| a.vault_id.as_ref()).is_some()
            || st.vault_metadata.is_some();
        let vault_unlocked = st.vault_key.is_some();

        let phase = if st.syncing {
            "syncing"
        } else if acc.is_some_and(|a| a.read_only_remote_schema) {
            "read-only-schema"
        } else if !st.pending_conflicts.is_empty() {
            "conflict"
        } else if st.offline {
            "offline"
        } else if acc.map(|a| a.server_url.is_empty()).unwrap_or(true) {
            "unconfigured"
        } else if !signed_in {
            "signed-out"
        } else if !vault_configured || !vault_unlocked {
            "vault-locked"
        } else if st.last_error.is_some() {
            "error"
        } else {
            "synced"
        };

        let email = match acc {
            Some(a) if a.remember_email || signed_in => a.email.clone(),
            _ => String::new(),
        };

        SyncStatusSnapshot {
            phase: phase.to_string(),
            server_url: acc.map(|a| a.server_url.clone()).unwrap_or_default(),
            allow_insecure_http: acc.map(|a| a.allow_insecure_http).unwrap_or(false),
            email,
            remember_email: acc.map(|a| a.remember_email).unwrap_or(true),
            keep_signed_in: acc.map(|a| a.keep_signed_in).unwrap_or(false),
            auto_sync: acc.map(|a| a.auto_sync).unwrap_or(true),
            write_mode: acc
                .map(|a| a.write_mode.clone())
                .unwrap_or_else(|| "realtime".to_string()),
            signed_in,
            vault_configured,
            vault_unlocked,
            vault_id: acc
                .and_then(|a| a.vault_id.clone())
                .or_else(|| st.vault_metadata.as_ref().and_then(|m| m.id.clone())),
            key_version: acc
                .map(|a| a.key_version)
                .or_else(|| st.vault_metadata.as_ref().map(|m| m.key_version))
                .unwrap_or(1),
            device_id: acc.map(|a| a.device_id.clone()).unwrap_or_default(),
            device_name: acc
                .map(|a| a.device_name.clone())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(default_device_name),
            sync_passwords: acc.map(|a| a.sync_passwords).unwrap_or(false),
            sync_private_keys: acc.map(|a| a.sync_private_keys).unwrap_or(false),
            last_revision: acc.and_then(|a| a.last_revision.clone()),
            last_sync_at: acc.and_then(|a| a.last_sync_at.clone()),
            pending_changes: acc.map(|a| a.pending_changes).unwrap_or(false),
            read_only_remote_schema: acc.map(|a| a.read_only_remote_schema).unwrap_or(false),
            remote_schema_version: acc.and_then(|a| a.remote_schema_version),
            last_error: st.last_error.clone(),
            conflicts: st.pending_conflicts.clone(),
            capabilities: SyncCapabilities {
                password_sync_supported: true,
                private_key_sync_supported: false,
                key_sync_reason: SYNC_KEY_CAPABILITY_MESSAGE.to_string(),
            },
        }
    }

    fn emit_status(&self) {
        let status = self.build_status();
        if let Ok(val) = serde_json::to_value(status) {
            (self.events)(CoreEvent::SyncStatus { status: val });
        }
    }
}

fn map_db_err(err: orbit_core::db::DbError) -> SyncError {
    SyncError::Storage(err.to_string())
}

#[cfg(not(target_os = "android"))]
fn build_http_client() -> Client {
    Client::builder()
        .timeout(Duration::from_secs(REQUEST_TIMEOUT_SECS))
        .user_agent(format!("GraphiteOrbit/{APP_VERSION}"))
        .build()
        .unwrap_or_else(|_| Client::new())
}

#[cfg(target_os = "android")]
fn build_http_client() -> Client {
    let mut root_store = rustls::RootCertStore::empty();
    root_store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let builder = Client::builder()
        .timeout(Duration::from_secs(REQUEST_TIMEOUT_SECS))
        .user_agent(format!("GraphiteOrbit/{APP_VERSION}"));
    if let Ok(tls_config) = rustls::ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map(|b| b.with_root_certificates(root_store).with_no_client_auth())
    {
        if let Ok(client) = builder.tls_backend_preconfigured(tls_config).build() {
            return client;
        }
    }
    Client::new()
}

fn default_device_name() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .or_else(read_unix_hostname)
        .unwrap_or_else(|| {
            if cfg!(target_os = "android") {
                "Orbit Android".to_string()
            } else {
                "Orbit Desktop".to_string()
            }
        })
}

fn read_unix_hostname() -> Option<String> {
    #[cfg(all(unix, not(target_os = "android")))]
    {
        for path in ["/proc/sys/kernel/hostname", "/etc/hostname"] {
            if let Ok(raw) = std::fs::read_to_string(path) {
                let trimmed = raw.trim();
                if !trimmed.is_empty() {
                    return Some(trimmed.to_string());
                }
            }
        }
    }
    None
}

fn desktop_platform_name() -> &'static str {
    match std::env::consts::OS {
        "windows" => "win32",
        "macos" => "darwin",
        other => other,
    }
}

fn format_revision_if_match(rev: &str) -> String {
    let clean = rev.trim().trim_matches('"');
    if clean.starts_with("revision-") {
        format!("\"{clean}\"")
    } else {
        format!("\"revision-{clean}\"")
    }
}

fn json_revision_to_string(v: Option<&Value>) -> Option<String> {
    match v {
        Some(Value::String(s)) if !s.is_empty() => Some(s.clone()),
        Some(Value::Number(n)) => Some(n.to_string()),
        _ => None,
    }
}

fn parse_retry_after_ms(header: Option<&str>) -> u64 {
    let Some(raw) = header else {
        return 1500;
    };
    if let Ok(secs) = raw.trim().parse::<f64>() {
        if secs.is_finite() && secs >= 0.0 {
            return ((secs * 1000.0) as u64).clamp(300, 15_000);
        }
    }
    1500
}

fn encode_path_segment(s: &str) -> String {
    let mut out = String::new();
    for b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(*b, b'-' | b'_' | b'.' | b'~') {
            out.push(*b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use orbit_core::models::{AuthKind, HostInput};
    use orbit_core::vault::TestVault;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[derive(Default)]
    struct MockServerState {
        email: String,
        vault: Option<Value>,
        doc: Option<Value>,
        revision: u64,
    }

    async fn spawn_mock_sync_server() -> (String, Arc<SyncMutex<MockServerState>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let state = Arc::new(SyncMutex::new(MockServerState::default()));
        let state_bg = Arc::clone(&state);

        tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = listener.accept().await else {
                    break;
                };
                let st = Arc::clone(&state_bg);
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 65536];
                    let n = match sock.read(&mut buf).await {
                        Ok(n) if n > 0 => n,
                        _ => return,
                    };
                    let req_str = String::from_utf8_lossy(&buf[..n]);
                    let mut lines = req_str.split("\r\n");
                    let req_line = lines.next().unwrap_or("");
                    let mut parts = req_line.split_whitespace();
                    let method = parts.next().unwrap_or("GET");
                    let path = parts.next().unwrap_or("/");
                    let body_str = req_str.split("\r\n\r\n").nth(1).unwrap_or("");
                    let body_json: Value = serde_json::from_str(body_str).unwrap_or(Value::Null);

                    let (status, resp_body) = {
                        let mut guard = st.lock();
                        match (method, path) {
                            ("POST", "/api/v1/auth/register") | ("POST", "/api/v1/auth/login") => {
                                guard.email = body_json
                                    .get("email")
                                    .and_then(Value::as_str)
                                    .unwrap_or("u@example.com")
                                    .to_string();
                                (
                                    "200 OK",
                                    json!({
                                        "accessToken": "tok-access-1",
                                        "refreshToken": "tok-refresh-1",
                                        "user": { "id": "u-1", "email": guard.email },
                                        "device": { "id": "dev-1", "name": "TestPC" }
                                    }),
                                )
                            }
                            ("GET", "/api/v1/me") => (
                                "200 OK",
                                json!({
                                    "user": { "id": "u-1", "email": guard.email },
                                    "deviceId": "dev-1"
                                }),
                            ),
                            ("GET", "/api/v1/vault/key-envelope") => match &guard.vault {
                                Some(v) => ("200 OK", v.clone()),
                                None => ("404 Not Found", json!({ "error": "vault not found" })),
                            },
                            ("POST", "/api/v1/vault") => {
                                let mut v = body_json.clone();
                                v["id"] = Value::String("vault-test-1".into());
                                guard.vault = Some(v);
                                ("200 OK", json!({ "id": "vault-test-1", "keyVersion": 1 }))
                            }
                            ("GET", "/api/v1/sync/document") => match &guard.doc {
                                Some(d) => ("200 OK", d.clone()),
                                None => ("404 Not Found", json!({ "error": "doc not found" })),
                            },
                            ("PUT", "/api/v1/sync/document") => {
                                guard.revision += 1;
                                let mut d = body_json.clone();
                                d["revision"] = Value::String(guard.revision.to_string());
                                guard.doc = Some(d);
                                (
                                    "200 OK",
                                    json!({
                                        "revision": guard.revision.to_string(),
                                        "updatedAt": "2026-01-01T00:00:00Z"
                                    }),
                                )
                            }
                            ("POST", "/api/v1/vault/rotate") => {
                                guard.revision += 1;
                                let mut env = body_json["keyEnvelope"].clone();
                                env["id"] = Value::String("vault-test-1".into());
                                let kv = env["keyVersion"].as_u64().unwrap_or(2);
                                guard.vault = Some(env);
                                let mut d = body_json["document"].clone();
                                d["revision"] = Value::String(guard.revision.to_string());
                                guard.doc = Some(d);
                                (
                                    "200 OK",
                                    json!({
                                        "id": "vault-test-1",
                                        "keyVersion": kv,
                                        "revision": guard.revision.to_string(),
                                        "updatedAt": "2026-01-01T00:00:00Z"
                                    }),
                                )
                            }
                            _ => ("404 Not Found", json!({ "error": "not found" })),
                        }
                    };

                    let payload = serde_json::to_string(&resp_body).unwrap();
                    let response = format!(
                        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
                        payload.len()
                    );
                    let _ = sock.write_all(response.as_bytes()).await;
                });
            }
        });

        (format!("http://{addr}"), state)
    }

    #[tokio::test]
    async fn end_to_end_encrypted_password_sync_and_key_rotation() {
        let (server_url, server_state) = spawn_mock_sync_server().await;
        let tmp_a = std::env::temp_dir().join(format!("orbit-sync-a-{}", Uuid::new_v4()));
        let tmp_b = std::env::temp_dir().join(format!("orbit-sync-b-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp_a).unwrap();
        std::fs::create_dir_all(&tmp_b).unwrap();

        let db_a = Arc::new(OrbitDb::open(&tmp_a.join("a.sqlite"), Arc::new(TestVault)).unwrap());
        let db_b = Arc::new(OrbitDb::open(&tmp_b.join("b.sqlite"), Arc::new(TestVault)).unwrap());
        let noop_events: SyncEventSink = Arc::new(|_| {});

        // Device A saves a host with a password
        let saved_host = db_a
            .save_host(&HostInput {
                id: None,
                name: "Cloud Prod".into(),
                address: "192.168.10.5".into(),
                port: 2222,
                username: "deploy".into(),
                auth: AuthKind::Password,
                keepalive: 30,
                group: "Prod".into(),
                notes: "".into(),
                favorite: false,
                password: Some("SuperSecretSSH#2026".into()),
                save_password: true,
                clear_password: false,
            })
            .unwrap();

        let svc_a = SyncService::new(
            Arc::clone(&db_a),
            Arc::clone(&noop_events),
            Arc::new(DiagnosticLog::new(&tmp_a)),
        );
        svc_a
            .register(SyncRegisterInput {
                server_url: server_url.clone(),
                allow_insecure_http: false,
                email: "alice@example.com".into(),
                password: "AccountPass#12345".into(),
                invite_code: None,
                remember_email: true,
                keep_signed_in: true,
                device_name: Some("DeviceA".into()),
            })
            .await
            .unwrap();

        let created = svc_a
            .create_vault(SyncVaultCreateInput {
                master_password: "VaultMaster#2026".into(),
            })
            .await
            .unwrap();
        assert!(created.recovery_key.starts_with("SPM1-"));
        assert_eq!(created.status.phase, "synced");

        // Enable encrypted cloud password sync -> pushes encrypted password to mock server
        let pref_on = svc_a
            .update_preferences(SyncPreferencesUpdate {
                server_url: None,
                allow_insecure_http: None,
                remember_email: None,
                keep_signed_in: None,
                auto_sync: None,
                write_mode: None,
                sync_passwords: Some(true),
                master_password: None,
                current_account_password: None,
            })
            .await
            .unwrap();
        assert!(pref_on.status.sync_passwords);

        // Verify mock server NEVER sees plaintext password in stored ciphertext!
        {
            let guard = server_state.lock();
            let raw_stored = serde_json::to_string(&guard.doc).unwrap();
            assert!(!raw_stored.contains("SuperSecretSSH#2026"));
            assert!(!raw_stored.contains("Cloud Prod"));
        }

        let initial_revision = server_state.lock().revision;
        let background_group = db_a
            .save_group(&orbit_core::models::HostGroupInput {
                id: None,
                name: "Background sync".into(),
                color: "#d4af63".into(),
            })
            .unwrap();
        svc_a.notify_local_mutation();
        svc_a.set_ui_backgrounded(true);
        tokio::time::sleep(Duration::from_millis(AUTO_SYNC_DEBOUNCE_MS + 100)).await;
        assert_eq!(server_state.lock().revision, initial_revision);
        assert!(svc_a.build_status().pending_changes);

        svc_a.set_ui_backgrounded(false);
        tokio::time::timeout(Duration::from_secs(8), async {
            loop {
                let status = svc_a.build_status();
                if !status.pending_changes && status.phase == "synced" {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        })
        .await
        .expect("deferred auto-sync should finish after restoring the window");
        assert!(server_state.lock().revision > initial_revision);

        // Device B logs in, unlocks vault with Master Password, and receives host + decrypted password!
        let svc_b = SyncService::new(
            Arc::clone(&db_b),
            Arc::clone(&noop_events),
            Arc::new(DiagnosticLog::new(&tmp_b)),
        );
        svc_b
            .login(SyncLoginInput {
                server_url: server_url.clone(),
                allow_insecure_http: false,
                email: "alice@example.com".into(),
                password: "AccountPass#12345".into(),
                remember_email: true,
                keep_signed_in: false,
                device_name: Some("DeviceB".into()),
            })
            .await
            .unwrap();

        let unlocked_b = svc_b
            .unlock_vault(SyncVaultUnlockInput {
                master_password: "VaultMaster#2026".into(),
            })
            .await
            .unwrap();
        assert_eq!(unlocked_b.phase, "synced");
        assert!(unlocked_b.sync_passwords);
        assert!(db_b
            .list_groups()
            .unwrap()
            .iter()
            .any(|group| group.id == background_group.id));

        let b_hosts = db_b.list_hosts().unwrap();
        assert_eq!(b_hosts.len(), 1);
        assert_eq!(b_hosts[0].id, saved_host.id);
        assert_eq!(b_hosts[0].name, "Cloud Prod");
        assert!(b_hosts[0].has_password);
        assert_eq!(
            db_b.get_host_password(&saved_host.id).unwrap().as_deref(),
            Some("SuperSecretSSH#2026")
        );

        // Device A disables password sync -> triggers Vault Key Rotation (v1 -> v2) and returns new recovery key
        let pref_off = svc_a
            .update_preferences(SyncPreferencesUpdate {
                server_url: None,
                allow_insecure_http: None,
                remember_email: None,
                keep_signed_in: None,
                auto_sync: None,
                write_mode: None,
                sync_passwords: Some(false),
                master_password: Some("VaultMaster#2026".into()),
                current_account_password: Some("AccountPass#12345".into()),
            })
            .await
            .unwrap();
        assert!(!pref_off.status.sync_passwords);
        assert_eq!(pref_off.status.key_version, 2);
        assert!(pref_off
            .rotated_recovery_key
            .as_deref()
            .is_some_and(|k| k.starts_with("SPM1-")));

        let _ = std::fs::remove_dir_all(&tmp_a);
        let _ = std::fs::remove_dir_all(&tmp_b);
    }
}
