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
    rewrap_vault_key_with_password, rotate_vault_key_materials, unlock_vault_with_password,
};
use crate::merge::{
    build_local_wire_document, documents_logically_equal, normalize_remote_document,
    normalize_wire_tunnel_type, three_way_merge, HostSyncExtras, LocalSyncSource, MergeResult,
};
use crate::models::{
    validate_sync_server_url, SyncCapabilities, SyncChangePasswordInput, SyncChangePasswordResult,
    SyncChangeVaultPasswordInput, SyncClearRevisionsResult, SyncConflict,
    SyncConflictResolutionItem, SyncDeleteAccountInput, SyncDeleteVaultInput, SyncDevice,
    SyncDocument, SyncDocumentEnvelope, SyncError, SyncFormDefaults, SyncLoginInput,
    SyncLogoutAllResult, SyncLogoutInput, SyncPreferencesResult, SyncPreferencesUpdate,
    SyncRegisterInput, SyncRenameDeviceInput, SyncRevisionInfo, SyncRevisionPagination,
    SyncRevisionsPage, SyncRevisionsQuery, SyncRotateVaultInput, SyncRotateVaultResult,
    SyncServerMeta, SyncStatusSnapshot, SyncVaultCreateInput, SyncVaultCreateResult,
    SyncVaultRecoverInput, SyncVaultUnlockInput, VaultMetadataWire, WireTunnel,
    SYNC_AES_ALGORITHM, SYNC_KEY_CAPABILITY_MESSAGE, SYNC_MIN_SCHEMA_VERSION, SYNC_SCHEMA_VERSION,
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

#[derive(Debug, Default, Clone)]
struct HttpResponseMeta {
    etag: Option<String>,
    sync_revision: Option<String>,
    key_version: Option<u32>,
}

enum HeadDocumentProbe {
    Present {
        revision: String,
        key_version: Option<u32>,
        etag: Option<String>,
    },
    DocumentNotFound,
    VaultNotFound,
    FallbackToGet,
}

struct RemoteDocumentFetch {
    revision: String,
    etag: Option<String>,
    envelope: SyncDocumentEnvelope,
}

pub struct SyncService {
    db: Arc<OrbitDb>,
    client: SyncMutex<Client>,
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
        let client = build_http_client(true);

        let svc = Arc::new(Self {
            db,
            client: SyncMutex::new(client),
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
        let mut account = self.db.get_sync_account().ok().flatten();
        let stale_supported_protection = account.as_ref().is_some_and(|acc| {
            acc.read_only_remote_schema
                && acc.remote_schema_version.is_some_and(|version| {
                    (SYNC_MIN_SCHEMA_VERSION..=SYNC_SCHEMA_VERSION).contains(&version)
                })
        });
        if stale_supported_protection {
            match self.db.clear_sync_read_only_schema() {
                Ok(()) => {
                    if let Some(acc) = account.as_mut() {
                        acc.read_only_remote_schema = false;
                        acc.remote_schema_version = None;
                    }
                }
                Err(err) => self.diagnostics.write(
                    "sync",
                    &format!("failed to clear supported schema read-only protection: {err}"),
                ),
            }
        }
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

    pub async fn fetch_server_meta(
        &self,
        server_url: &str,
        allow_insecure_http: bool,
    ) -> Result<SyncServerMeta, SyncError> {
        let normalized = validate_sync_server_url(server_url, allow_insecure_http)?;
        let (data, _) = self
            .request_json_with_meta(
                &normalized,
                "/api/v1/meta",
                Method::GET,
                None,
                HashMap::new(),
                false,
                false,
                Some(allow_insecure_http),
            )
            .await?;
        let meta = serde_json::from_value::<SyncServerMeta>(data).unwrap_or(SyncServerMeta {
            maintenance_mode: false,
            client_announcement: String::new(),
            registration_enabled: true,
            invitation_required: false,
        });
        Ok(meta)
    }

    pub async fn logout(&self, input: SyncLogoutInput) -> Result<SyncStatusSnapshot, SyncError> {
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
                    Some(json!({ "revokeDevice": input.revoke_device })),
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

    pub async fn logout_all(&self) -> Result<SyncLogoutAllResult, SyncError> {
        let _guard = self.op_lock.lock().await;
        self.cancel_auto_sync();
        let server_url = self.require_signed_in_server_url()?;
        let (data, _) = self
            .request_json_with_meta(
                &server_url,
                "/api/v1/auth/logout-all",
                Method::POST,
                Some(json!({})),
                HashMap::new(),
                true,
                true,
                None,
            )
            .await?;
        let revoked_devices = data
            .get("revokedDevices")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let revoked_refresh_tokens = data
            .get("revokedRefreshTokens")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        self.clear_local_auth_state();
        {
            let mut st = self.state.lock();
            st.last_error = None;
            st.offline = false;
        }
        let status = self.build_status();
        self.emit_status();
        Ok(SyncLogoutAllResult {
            status,
            revoked_devices,
            revoked_refresh_tokens,
        })
    }

    pub async fn change_password(
        &self,
        input: SyncChangePasswordInput,
    ) -> Result<SyncChangePasswordResult, SyncError> {
        if input.current_password.is_empty() {
            return Err(SyncError::Validation("请输入当前账号登录密码".into()));
        }
        if input.new_password.len() < 10 {
            return Err(SyncError::Validation("新登录密码至少需要 10 位".into()));
        }
        if input.new_password == input.current_password {
            return Err(SyncError::Validation("新密码不能与当前密码相同".into()));
        }
        let _guard = self.op_lock.lock().await;
        self.cancel_auto_sync();
        let server_url = self.require_signed_in_server_url()?;
        let (data, _) = self
            .request_json_with_meta(
                &server_url,
                "/api/v1/auth/change-password",
                Method::POST,
                Some(json!({
                    "currentPassword": input.current_password,
                    "newPassword": input.new_password,
                })),
                HashMap::new(),
                true,
                true,
                None,
            )
            .await?;
        let reauthentication_required = data
            .get("reauthenticationRequired")
            .and_then(Value::as_bool)
            .unwrap_or(true);
        if reauthentication_required {
            self.clear_local_auth_state();
            let mut st = self.state.lock();
            st.last_error = None;
            st.offline = false;
        }
        let status = self.build_status();
        self.emit_status();
        Ok(SyncChangePasswordResult {
            status,
            reauthentication_required,
        })
    }

    pub async fn delete_account(
        &self,
        input: SyncDeleteAccountInput,
    ) -> Result<SyncStatusSnapshot, SyncError> {
        if input.current_password.is_empty() {
            return Err(SyncError::Validation("请输入当前账号登录密码以确认注销".into()));
        }
        if input.confirmation.trim() != "DELETE" {
            return Err(SyncError::Validation(
                "请输入大写 DELETE 确认永久注销同步账号".into(),
            ));
        }
        let _guard = self.op_lock.lock().await;
        self.cancel_auto_sync();
        let server_url = self.require_signed_in_server_url()?;
        self.request_json_with_meta(
            &server_url,
            "/api/v1/me",
            Method::DELETE,
            Some(json!({
                "currentPassword": input.current_password,
                "confirmation": "DELETE",
            })),
            HashMap::new(),
            true,
            true,
            None,
        )
        .await?;
        self.db.clear_sync_account_all().map_err(map_db_err)?;
        {
            let mut st = self.state.lock();
            st.account = None;
            st.access_token = None;
            st.refresh_token = None;
            st.vault_key = None;
            st.vault_metadata = None;
            st.pending_conflicts.clear();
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
        let mut resumed_from_offline = false;
        let needs_resume = {
            let st = self.state.lock();
            st.access_token.is_none()
                && (st.refresh_token.is_some()
                    || st.account.as_ref().is_some_and(|a| {
                        a.keep_signed_in && a.encrypted_refresh_token.is_some()
                    }))
        };
        if needs_resume {
            self.try_restore_offline_session_locked().await?;
            resumed_from_offline = true;
        }
        let _ = self.require_signed_in_server_url()?;
        {
            let st = self.state.lock();
            if st.vault_key.is_none() {
                if resumed_from_offline {
                    drop(st);
                    let status = self.build_status();
                    self.emit_status();
                    return Ok(status);
                }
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

    async fn try_restore_offline_session_locked(&self) -> Result<(), SyncError> {
        if self.state.lock().account.is_none() {
            self.init_from_db();
        }
        let has_refresh = self.state.lock().refresh_token.is_some();
        if !has_refresh {
            let acc = self
                .state
                .lock()
                .account
                .clone()
                .ok_or_else(|| SyncError::Validation("请先登录同步账号".into()))?;
            if !acc.keep_signed_in || acc.encrypted_refresh_token.is_none() {
                return Err(SyncError::Validation("请先登录同步账号".into()));
            }
            if !self.db.vault().status().available {
                self.clear_local_auth_state();
                self.emit_status();
                return Err(SyncError::Storage("系统凭据保护不可用，请重新登录。".into()));
            }
            let token = acc
                .encrypted_refresh_token
                .as_deref()
                .and_then(|b| self.db.vault().decrypt(b).ok())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    self.clear_local_auth_state();
                    self.emit_status();
                    SyncError::Storage("本地保持登录凭据无法解密，请重新登录。".into())
                })?;
            self.state.lock().refresh_token = Some(token);
        }

        if let Err(err) = self.refresh_access_token_single_flight().await {
            self.record_resume_error(err);
            self.emit_status();
            return Err(SyncError::Network(
                self.state
                    .lock()
                    .last_error
                    .clone()
                    .unwrap_or_else(|| "重新连接同步服务器失败，请稍后重试。".into()),
            ));
        }
        if let Err(err) = self.fetch_me_and_vault_status().await {
            self.record_resume_error(err);
            self.emit_status();
            return Err(SyncError::Network(
                self.state
                    .lock()
                    .last_error
                    .clone()
                    .unwrap_or_else(|| "拉取账号与保管库状态失败，请稍后重试。".into()),
            ));
        }
        {
            let mut st = self.state.lock();
            st.offline = false;
            st.last_error = None;
        }
        Ok(())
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

    pub async fn change_vault_master_password(
        &self,
        input: SyncChangeVaultPasswordInput,
    ) -> Result<SyncStatusSnapshot, SyncError> {
        if input.current_account_password.is_empty() {
            return Err(SyncError::Validation(
                "修改保管库主密码需要输入当前账号登录密码以验证身份".into(),
            ));
        }
        if input.new_master_password.len() < 8 {
            return Err(SyncError::Validation("新保管库主密码至少需要 8 位".into()));
        }
        let _guard = self.op_lock.lock().await;
        let server_url = self.require_signed_in_server_url()?;
        let (vault_key, _vault_id, _acc) = self.require_unlocked_vault()?;
        let meta = self.ensure_vault_metadata(&server_url).await?;
        let meta_clone = meta.clone();
        let vk_clone = vault_key.clone();
        let new_pw = input.new_master_password;
        let updated_env = tokio::task::spawn_blocking(move || {
            rewrap_vault_key_with_password(&vk_clone, &meta_clone, &new_pw)
        })
        .await
        .map_err(|e| SyncError::Crypto(format!("密钥重包装线程异常: {e}")))??;

        let mut body_val = serde_json::to_value(&updated_env)
            .map_err(|e| SyncError::Crypto(e.to_string()))?;
        if let Some(obj) = body_val.as_object_mut() {
            obj.remove("id");
            obj.insert(
                "currentPassword".to_string(),
                Value::String(input.current_account_password),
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
        let effective_meta = if let Ok(saved_meta) = serde_json::from_value::<VaultMetadataWire>(saved_val) {
            VaultMetadataWire {
                id: saved_meta.id.or(meta.id.clone()),
                ..saved_meta
            }
        } else {
            updated_env
        };

        {
            let mut st = self.state.lock();
            st.vault_metadata = Some(effective_meta);
            st.last_error = None;
        }
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    pub async fn rotate_vault(
        &self,
        input: SyncRotateVaultInput,
    ) -> Result<SyncRotateVaultResult, SyncError> {
        let _guard = self.op_lock.lock().await;
        self.cancel_auto_sync();
        let acc = self
            .state
            .lock()
            .account
            .clone()
            .ok_or_else(|| SyncError::Validation("请先登录同步账号".into()))?;
        let recovery_key = self
            .rotate_vault_locked(
                &acc,
                acc.sync_passwords,
                input.new_master_password,
                input.current_account_password,
            )
            .await?;
        let status = self.build_status();
        self.emit_status();
        Ok(SyncRotateVaultResult {
            status,
            recovery_key,
        })
    }

    pub async fn delete_vault(
        &self,
        input: SyncDeleteVaultInput,
    ) -> Result<SyncStatusSnapshot, SyncError> {
        if input.current_account_password.is_empty() {
            return Err(SyncError::Validation(
                "删除云端保管库需要输入当前账号登录密码以验证身份".into(),
            ));
        }
        let _guard = self.op_lock.lock().await;
        self.cancel_auto_sync();
        let server_url = self.require_signed_in_server_url()?;
        self.request_json_with_meta(
            &server_url,
            "/api/v1/vault",
            Method::DELETE,
            Some(json!({ "currentPassword": input.current_account_password })),
            HashMap::new(),
            true,
            true,
            None,
        )
        .await?;
        let updated_acc = self
            .db
            .upsert_sync_account(&SyncAccountPatch {
                vault_id: Some(None),
                key_version: Some(1),
                sync_passwords: Some(false),
                sync_private_keys: Some(false),
                encrypted_vault_key: Some(None),
                reset_sync_cursor: true,
                ..Default::default()
            })
            .map_err(map_db_err)?;
        {
            let mut st = self.state.lock();
            st.vault_key = None;
            st.vault_metadata = None;
            st.pending_conflicts.clear();
            st.last_error = None;
            st.account = Some(updated_acc);
        }
        let status = self.build_status();
        self.emit_status();
        Ok(status)
    }

    async fn rotate_vault_locked(
        &self,
        acc: &SyncAccountRow,
        next_sync_passwords: bool,
        master_password: String,
        current_account_password: String,
    ) -> Result<String, SyncError> {
        let server_url = self.require_signed_in_server_url()?;
        let current_vault_key = self
            .state
            .lock()
            .vault_key
            .clone()
            .ok_or_else(|| SyncError::Validation("轮换保管库密钥前，请先解锁保管库".into()))?;
        if acc.read_only_remote_schema {
            let remote_version = acc
                .remote_schema_version
                .map(|version| version.to_string())
                .unwrap_or_else(|| "未知".into());
            return Err(SyncError::Validation(format!(
                "远端同步文档版本 v{remote_version} 处于只读保护，禁止轮换密钥或覆盖云端数据。"
            )));
        }
        if master_password.len() < 8 {
            return Err(SyncError::Validation(
                "请输入保管库主密码（至少 8 位）以加密新密钥。".into(),
            ));
        }
        if current_account_password.is_empty() {
            return Err(SyncError::Validation(
                "轮换密钥需要向服务端验证账号身份，请输入当前账号登录密码。".into(),
            ));
        }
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

        let pw_clone = master_password.clone();
        let rotated = tokio::task::spawn_blocking(move || {
            rotate_vault_key_materials(next_key_version, &pw_clone)
        })
        .await
        .map_err(|e| SyncError::Crypto(format!("密钥轮换线程异常: {e}")))??;

        for _attempt in 0..MAX_CONFLICT_RACE_RETRIES {
            let source = self.build_local_sync_source(acc, next_sync_passwords)?;
            let now_iso = utc_now_iso();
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
            if let Some(remote) = current_head.as_ref() {
                let decrypted =
                    decrypt_sync_document(&current_vault_key, &vault_id, &remote.envelope)?;
                if decrypted.read_only_schema {
                    self.db
                        .set_sync_read_only_schema(decrypted.schema_version)
                        .map_err(map_db_err)?;
                    self.state.lock().account =
                        self.db.get_sync_account().map_err(map_db_err)?;
                    return Err(SyncError::Validation(format!(
                        "远端同步文档版本 v{} 高于当前支持版本 v{SYNC_SCHEMA_VERSION}，已进入只读保护，禁止轮换密钥。",
                        decrypted.schema_version
                    )));
                }
            }
            let base_rev = current_head
                .as_ref()
                .map(|r| r.revision.as_str())
                .or(acc.last_revision.as_deref())
                .unwrap_or("0");

            let mut headers = HashMap::new();
            headers.insert("Idempotency-Key".to_string(), Uuid::new_v4().to_string());
            headers.insert("If-Match".to_string(), format_revision_if_match(base_rev));

            let body = json!({
                "currentPassword": current_account_password,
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

            match self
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
                .await
            {
                Ok((rotate_res, _)) => {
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
                            Some(next_sync_passwords),
                        )
                        .map_err(map_db_err)?;

                    let enc_vk = self.encrypt_vault_key_if_available(&rotated.vault_key);
                    let refreshed_acc = self
                        .db
                        .upsert_sync_account(&SyncAccountPatch {
                            encrypted_vault_key: Some(enc_vk),
                            key_version: Some(committed_kv),
                            sync_passwords: Some(next_sync_passwords),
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
                    return Ok(rotated.recovery_key);
                }
                Err(SyncError::Http {
                    status: 409,
                    ref code,
                    ..
                }) if code.as_deref() == Some("SYNC_REVISION_CONFLICT") => {
                    continue;
                }
                Err(other) => return Err(other),
            }
        }

        Err(SyncError::Http {
            status: 409,
            message: "轮换密钥时远端文档发生并发更新，请稍后重试。".into(),
            code: Some("SYNC_REVISION_CONFLICT".into()),
        })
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
            let key = self
                .rotate_vault_locked(&acc, false, master_pw, account_pw)
                .await?;
            rotated_recovery_key = Some(key);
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

    pub async fn rename_device(
        &self,
        input: SyncRenameDeviceInput,
    ) -> Result<Vec<SyncDevice>, SyncError> {
        let device_id = input.device_id.trim();
        let new_name = input.name.trim();
        if device_id.is_empty() {
            return Err(SyncError::Validation("缺少设备 ID".into()));
        }
        if new_name.is_empty() || new_name.chars().count() > 80 {
            return Err(SyncError::Validation("设备名称长度需在 1–80 个字符之间".into()));
        }
        let server_url = self.require_signed_in_server_url()?;
        let current_device_id = self
            .state
            .lock()
            .account
            .as_ref()
            .map(|a| a.device_id.clone())
            .unwrap_or_default();
        let encoded = encode_path_segment(device_id);
        let (data, _) = self
            .request_json_with_meta(
                &server_url,
                &format!("/api/v1/devices/{encoded}"),
                Method::PATCH,
                Some(json!({ "name": new_name })),
                HashMap::new(),
                true,
                true,
                None,
            )
            .await?;

        if device_id == current_device_id {
            let final_name = data
                .pointer("/device/name")
                .and_then(Value::as_str)
                .map(ToString::to_string)
                .unwrap_or_else(|| new_name.to_string());
            if let Ok(updated) = self.db.upsert_sync_account(&SyncAccountPatch {
                device_name: Some(final_name),
                ..Default::default()
            }) {
                self.state.lock().account = Some(updated);
                self.emit_status();
            }
        }
        self.list_devices().await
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
        Ok(self
            .list_revisions_page(SyncRevisionsQuery::default())
            .await?
            .items)
    }

    pub async fn list_revisions_page(
        &self,
        query: SyncRevisionsQuery,
    ) -> Result<SyncRevisionsPage, SyncError> {
        let server_url = self.require_signed_in_server_url()?;
        let limit = query.limit.unwrap_or(20).clamp(1, 100);
        let mut path = format!("/api/v1/sync/revisions?limit={limit}");
        if let Some(before) = query
            .before_revision
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            if !before.bytes().all(|b| b.is_ascii_digit()) {
                return Err(SyncError::Validation("无效的分页游标 beforeRevision".into()));
            }
            path.push_str(&format!("&beforeRevision={before}"));
        }
        let (data, _) = self
            .request_json_with_meta(
                &server_url,
                &path,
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

        let mut items = Vec::new();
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
            items.push(SyncRevisionInfo {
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

        let pag_obj = data.get("pagination").and_then(Value::as_object);
        let pagination = SyncRevisionPagination {
            limit: pag_obj
                .and_then(|p| p.get("limit"))
                .and_then(Value::as_u64)
                .map(|v| v as u32)
                .unwrap_or(limit),
            has_more: pag_obj
                .and_then(|p| p.get("hasMore"))
                .and_then(Value::as_bool)
                .unwrap_or(false),
            next_before_revision: pag_obj
                .and_then(|p| p.get("nextBeforeRevision"))
                .and_then(|v| json_revision_to_string(Some(v))),
        };
        Ok(SyncRevisionsPage { items, pagination })
    }

    pub async fn clear_revisions(&self) -> Result<SyncClearRevisionsResult, SyncError> {
        let _guard = self.op_lock.lock().await;
        let server_url = self.require_signed_in_server_url()?;
        let last_known_rev = self
            .state
            .lock()
            .account
            .as_ref()
            .and_then(|a| a.last_revision.clone());

        for _attempt in 0..MAX_CONFLICT_RACE_RETRIES {
            let base_rev = match self.head_remote_document(&server_url).await? {
                HeadDocumentProbe::Present { revision, .. } => revision,
                HeadDocumentProbe::DocumentNotFound => {
                    return Ok(SyncClearRevisionsResult {
                        current_revision: "0".to_string(),
                        deleted_revisions: 0,
                    });
                }
                HeadDocumentProbe::VaultNotFound => {
                    return Err(SyncError::Validation("云端尚未创建加密保管库".into()));
                }
                HeadDocumentProbe::FallbackToGet => self
                    .fetch_remote_document(&server_url)
                    .await?
                    .map(|h| h.revision)
                    .or_else(|| last_known_rev.clone())
                    .unwrap_or_else(|| "0".to_string()),
            };

            let mut headers = HashMap::new();
            headers.insert("If-Match".to_string(), format_revision_if_match(&base_rev));

            match self
                .request_json_with_meta(
                    &server_url,
                    "/api/v1/sync/revisions",
                    Method::DELETE,
                    None,
                    headers,
                    true,
                    true,
                    None,
                )
                .await
            {
                Ok((data, _)) => {
                    let current_revision = json_revision_to_string(data.get("currentRevision"))
                        .unwrap_or(base_rev);
                    let deleted_revisions = data
                        .get("deletedRevisions")
                        .and_then(Value::as_u64)
                        .unwrap_or(0);
                    return Ok(SyncClearRevisionsResult {
                        current_revision,
                        deleted_revisions,
                    });
                }
                Err(SyncError::Http {
                    status: 409,
                    ref code,
                    ..
                }) if code.as_deref() == Some("SYNC_REVISION_CONFLICT") => {
                    continue;
                }
                Err(other) => return Err(other),
            }
        }

        Err(SyncError::Http {
            status: 409,
            message: "清空历史版本时远端文档发生并发更新，请稍后重试。".into(),
            code: Some("SYNC_REVISION_CONFLICT".into()),
        })
    }

    pub async fn restore_revision(&self, revision: &str) -> Result<SyncStatusSnapshot, SyncError> {
        if revision.is_empty() || !revision.bytes().all(|b| b.is_ascii_digit()) {
            return Err(SyncError::Validation("无效的历史版本号".into()));
        }
        let _guard = self.op_lock.lock().await;
        let server_url = self.require_signed_in_server_url()?;
        let (vault_key, vault_id, acc) = self.require_unlocked_vault()?;

        let mut restored_ok = false;
        for _attempt in 0..MAX_CONFLICT_RACE_RETRIES {
            let base_rev = match self.head_remote_document(&server_url).await? {
                HeadDocumentProbe::Present { revision, .. } => revision,
                HeadDocumentProbe::DocumentNotFound => "0".to_string(),
                HeadDocumentProbe::VaultNotFound => {
                    return Err(SyncError::Validation("云端尚未创建加密保管库".into()));
                }
                HeadDocumentProbe::FallbackToGet => self
                    .fetch_remote_document(&server_url)
                    .await?
                    .map(|h| h.revision)
                    .or_else(|| acc.last_revision.clone())
                    .unwrap_or_else(|| "0".to_string()),
            };

            let mut headers = HashMap::new();
            headers.insert("Idempotency-Key".to_string(), Uuid::new_v4().to_string());
            headers.insert("If-Match".to_string(), format_revision_if_match(&base_rev));

            match self
                .request_json_with_meta(
                    &server_url,
                    &format!("/api/v1/sync/revisions/{revision}/restore"),
                    Method::POST,
                    Some(json!({})),
                    headers,
                    true,
                    true,
                    None,
                )
                .await
            {
                Ok(_) => {
                    restored_ok = true;
                    break;
                }
                Err(SyncError::Http {
                    status: 409,
                    ref code,
                    ..
                }) if code.as_deref() == Some("SYNC_REVISION_CONFLICT") => {
                    continue;
                }
                Err(other) => return Err(other),
            }
        }
        if !restored_ok {
            return Err(SyncError::Http {
                status: 409,
                message: "恢复历史版本时远端文档发生并发更新，请稍后重试。".into(),
                code: Some("SYNC_REVISION_CONFLICT".into()),
            });
        }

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

        let now_iso = utc_now_iso();
        let remote_doc = normalize_remote_document(&decrypted.raw_document, &now_iso);
        let source = self.build_local_sync_source(&acc, remote_doc.preferences.sync_passwords)?;
        // Force remote-authoritative restore: resolve all conflicts to remote and drop local-only entities.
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

        let restored_host_ids: std::collections::HashSet<&str> = remote_doc
            .servers
            .iter()
            .map(|s| s.profile.id.as_str())
            .collect();
        for h in &source.hosts {
            if !restored_host_ids.contains(h.id.as_str())
                && !merged.deleted_host_ids.contains(&h.id)
            {
                merged.deleted_host_ids.push(h.id.clone());
            }
        }
        merged
            .local_host_updates
            .retain(|u| restored_host_ids.contains(u.host.id.as_str()));

        let restored_group_ids: std::collections::HashSet<&str> =
            remote_doc.groups.iter().map(|g| g.id.as_str()).collect();
        merged
            .local_groups
            .retain(|g| restored_group_ids.contains(g.group.id.as_str()));

        let restored_tunnel_ids: std::collections::HashSet<&str> =
            remote_doc.tunnels.iter().map(|t| t.id.as_str()).collect();
        for t in &source.preserved_tunnels {
            if !restored_tunnel_ids.contains(t.id.as_str())
                && !merged.deleted_tunnel_ids.contains(&t.id)
            {
                merged.deleted_tunnel_ids.push(t.id.clone());
            }
        }
        merged
            .preserved_tunnels
            .retain(|t| restored_tunnel_ids.contains(t.id.as_str()));
        merged.merged = remote_doc;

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
            let snapshot_epoch = self.local_mutation_epoch.load(Ordering::SeqCst);
            let now_iso = utc_now_iso();
            let base_doc = self.decrypt_base_doc_if_present(&acc);

            // Fast-path: probe HEAD /api/v1/sync/document to avoid downloading ciphertext
            // when neither remote revision nor local state changed (api-v1 Section 6.1 & 8.2).
            let mut remote_known_absent = false;
            if resolutions.is_none() {
                match self.head_remote_document(&server_url).await? {
                    HeadDocumentProbe::Present {
                        revision,
                        key_version,
                        etag,
                    } => {
                        if let Some(kv) = key_version {
                            if kv != acc.key_version {
                                let latest_meta = self.try_fetch_vault_metadata(&server_url).await?;
                                if latest_meta
                                    .as_ref()
                                    .is_some_and(|m| m.key_version > acc.key_version)
                                {
                                    self.handle_remote_key_version_mismatch(
                                        &server_url,
                                        latest_meta,
                                    )
                                    .await?;
                                }
                            }
                        }
                        let can_skip_get = !acc.pending_changes
                            && acc.last_revision.as_deref() == Some(revision.as_str())
                            && key_version.map(|kv| kv == acc.key_version).unwrap_or(true)
                            && base_doc
                                .as_ref()
                                .is_some_and(|b| b.schema_version == SYNC_SCHEMA_VERSION);
                        if can_skip_get {
                            let source =
                                self.build_local_sync_source(&acc, acc.sync_passwords)?;
                            if let (Some(base), Ok(local_wire)) = (
                                base_doc.as_ref(),
                                build_local_wire_document(&source, &now_iso),
                            ) {
                                if documents_logically_equal(&local_wire, base) {
                                    let _ = self.db.record_sync_checkpoint(
                                        Some(&revision),
                                        etag.as_deref(),
                                        None,
                                        acc.doc_extra_json.as_deref(),
                                        acc.preserved_tunnels_json.as_deref(),
                                        None,
                                        None,
                                    );
                                    let mut st = self.state.lock();
                                    st.pending_conflicts.clear();
                                    st.account = self.db.get_sync_account().ok().flatten();
                                    return Ok(());
                                }
                            }
                        }
                    }
                    HeadDocumentProbe::DocumentNotFound => {
                        remote_known_absent = true;
                    }
                    HeadDocumentProbe::VaultNotFound => {
                        let mut st = self.state.lock();
                        st.vault_key = None;
                        st.vault_metadata = None;
                        return Err(SyncError::Validation(
                            "云端尚未创建或已重置保管库，请重新创建或同步保管库状态。".into(),
                        ));
                    }
                    HeadDocumentProbe::FallbackToGet => {}
                }
            }

            let remote = if remote_known_absent {
                None
            } else {
                self.fetch_remote_document(&server_url).await?
            };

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
        let mut tunnel_extras: HashMap<String, (Option<String>, Map<String, Value>)> = HashMap::new();
        for (id, row) in raw_tunnel_extras {
            let extra_map = row
                .unknown_extra_json
                .as_deref()
                .and_then(|s| serde_json::from_str::<Map<String, Value>>(s).ok())
                .unwrap_or_default();
            tunnel_extras.insert(id, (row.raw_tunnel_type, extra_map));
        }
        let preserved_tunnels: Vec<WireTunnel> = local_tunnels
            .into_iter()
            .map(|t| {
                let (raw_type, extra) = tunnel_extras.remove(&t.id).unwrap_or_default();
                let wire_type = if raw_type.as_deref() == Some("relay") {
                    "relay".to_string()
                } else {
                    normalize_wire_tunnel_type(t.tunnel_type.as_str())
                };
                WireTunnel {
                    id: t.id.clone(),
                    name: t.name,
                    server_id: t.host_id,
                    group_id: t.group_id,
                    tunnel_type: wire_type,
                    listen_host: t.listen_host,
                    listen_port: i64::from(t.listen_port),
                    dest_host: t.dest_host,
                    dest_port: i64::from(t.dest_port),
                    dest_server_id: t.dest_server_id,
                    auto_reconnect: t.auto_reconnect,
                    enabled: t.enabled,
                    extra,
                }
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

        let now_iso = utc_now_iso();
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
                raw_tunnel_type: if t.tunnel_type == "relay" {
                    Some("relay".to_string())
                } else {
                    None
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

    async fn head_remote_document(
        &self,
        server_url: &str,
    ) -> Result<HeadDocumentProbe, SyncError> {
        match self
            .request_json_with_meta(
                server_url,
                "/api/v1/sync/document",
                Method::HEAD,
                None,
                HashMap::new(),
                true,
                true,
                None,
            )
            .await
        {
            Ok((_, meta)) => {
                let revision = meta
                    .sync_revision
                    .or_else(|| meta.etag.as_deref().and_then(parse_revision_from_etag));
                match revision {
                    Some(rev) => Ok(HeadDocumentProbe::Present {
                        etag: meta.etag.or_else(|| Some(format_revision_if_match(&rev))),
                        revision: rev,
                        key_version: meta.key_version,
                    }),
                    None => Ok(HeadDocumentProbe::FallbackToGet),
                }
            }
            Err(SyncError::Http {
                status: 404,
                ref code,
                ..
            }) => match code.as_deref() {
                Some("VAULT_NOT_FOUND") => Ok(HeadDocumentProbe::VaultNotFound),
                Some("SYNC_DOCUMENT_NOT_FOUND") => Ok(HeadDocumentProbe::DocumentNotFound),
                // Standard HTTP HEAD 404 has no body, so fall back to GET to read exact data.code.
                _ => Ok(HeadDocumentProbe::FallbackToGet),
            },
            Err(SyncError::Http { status: 405, .. }) => Ok(HeadDocumentProbe::FallbackToGet),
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
            Ok((val, meta)) => {
                if val.is_null() {
                    return Ok(None);
                }
                let revision = json_revision_to_string(val.get("revision"))
                    .or(meta.sync_revision)
                    .unwrap_or_else(|| "0".to_string());
                let schema_version = val
                    .get("schemaVersion")
                    .and_then(Value::as_u64)
                    .unwrap_or(1) as u32;
                let key_version = val
                    .get("keyVersion")
                    .and_then(Value::as_u64)
                    .map(|v| v as u32)
                    .or(meta.key_version)
                    .unwrap_or(1);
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

                let final_etag = meta.etag.or_else(|| Some(format_revision_if_match(&revision)));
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
        let (data, meta) = self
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

        let next_rev = json_revision_to_string(data.get("revision"))
            .or(meta.sync_revision)
            .unwrap_or_else(|| "1".to_string());
        let final_etag = meta.etag.or_else(|| Some(format_revision_if_match(&next_rev)));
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
    ) -> Result<(Value, HttpResponseMeta), SyncError> {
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
            let bearer_token = if with_auth {
                let token = self
                    .state
                    .lock()
                    .access_token
                    .clone()
                    .ok_or_else(|| SyncError::Http {
                        status: 401,
                        message: "尚未登录或会话已过期".into(),
                        code: Some("AUTH_TOKEN_EXPIRED".into()),
                    })?;
                Some(token)
            } else {
                None
            };

            let resp = self
                .send_with_transport_recovery(
                    &url,
                    path,
                    &method,
                    body.as_ref(),
                    &extra_headers,
                    bearer_token.as_deref(),
                )
                .await?;

            let status = resp.status();
            let meta = HttpResponseMeta {
                etag: resp
                    .headers()
                    .get(header::ETAG)
                    .and_then(|v| v.to_str().ok())
                    .map(ToString::to_string),
                sync_revision: resp
                    .headers()
                    .get("x-sync-revision")
                    .and_then(|v| v.to_str().ok())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string),
                key_version: resp
                    .headers()
                    .get("x-key-version")
                    .and_then(|v| v.to_str().ok())
                    .and_then(|s| s.trim().parse::<u32>().ok()),
            };
            let retry_after = resp
                .headers()
                .get(header::RETRY_AFTER)
                .and_then(|v| v.to_str().ok())
                .map(ToString::to_string);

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
                let server_msg = nested
                    .and_then(|d| d.get("message"))
                    .and_then(Value::as_str)
                    .or_else(|| parsed.get("error").and_then(Value::as_str))
                    .or_else(|| parsed.get("message").and_then(Value::as_str))
                    .map(ToString::to_string);

                if status.as_u16() == 401 {
                    // Never trigger token refresh or logout when an endpoint rejects currentPassword!
                    if matches!(
                        code.as_deref(),
                        Some("AUTH_CURRENT_PASSWORD_INVALID") | Some("AUTH_INVALID_CREDENTIALS")
                    ) {
                        return Err(SyncError::Http {
                            status: 401,
                            message: format_api_error_message(
                                401,
                                code.as_deref(),
                                server_msg.as_deref(),
                            ),
                            code,
                        });
                    }
                    // Device revoked or refresh token reuse detected -> immediately invalidate local session.
                    if matches!(
                        code.as_deref(),
                        Some("AUTH_DEVICE_REVOKED") | Some("AUTH_TOKEN_REUSED")
                    ) {
                        if with_auth {
                            self.clear_local_auth_state();
                            self.emit_status();
                        }
                        return Err(SyncError::Http {
                            status: 401,
                            message: format_api_error_message(
                                401,
                                code.as_deref(),
                                server_msg.as_deref(),
                            ),
                            code,
                        });
                    }
                    // Access token expired (or unspecified 401 on authenticated call) -> refresh once & retry.
                    if with_auth && allow_retry_auth {
                        let has_refresh = self.state.lock().refresh_token.is_some();
                        if has_refresh {
                            if let Err(refresh_err) =
                                Box::pin(self.refresh_access_token_single_flight()).await
                            {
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
                }

                let message =
                    format_api_error_message(status.as_u16(), code.as_deref(), server_msg.as_deref());
                return Err(SyncError::Http {
                    status: status.as_u16(),
                    message,
                    code,
                });
            }

            return Ok((parsed, meta));
        }

        Err(SyncError::Http {
            status: 429,
            message: "同步服务器限流，请稍后再试。".into(),
            code: Some("RATE_LIMITED".into()),
        })
    }

    fn build_request(
        &self,
        client: &Client,
        url: &str,
        method: &Method,
        body: Option<&Value>,
        extra_headers: &HashMap<String, String>,
        bearer_token: Option<&str>,
    ) -> reqwest::RequestBuilder {
        let mut req = client
            .request(method.clone(), url)
            .header(header::ACCEPT, "application/json");
        for (k, v) in extra_headers {
            req = req.header(k.as_str(), v.as_str());
        }
        if let Some(token) = bearer_token {
            req = req.bearer_auth(token);
        }
        if let Some(payload) = body {
            req = req.json(payload);
        }
        req
    }

    async fn send_with_transport_recovery(
        &self,
        url: &str,
        path: &str,
        method: &Method,
        body: Option<&Value>,
        extra_headers: &HashMap<String, String>,
        bearer_token: Option<&str>,
    ) -> Result<reqwest::Response, SyncError> {
        let current_client = self.client.lock().clone();
        let first_err = match self
            .build_request(&current_client, url, method, body, extra_headers, bearer_token)
            .send()
            .await
        {
            Ok(resp) => return Ok(resp),
            Err(err) => err,
        };

        self.diagnostics.write(
            "sync",
            &format!(
                "HTTP {method} {path} transport error: {}",
                summarize_reqwest_error(&first_err)
            ),
        );

        // Retry only when the connection was never established, or for idempotent calls
        // that failed due to a stale keep-alive socket / changed proxy environment.
        let is_idempotent = matches!(*method, Method::GET | Method::HEAD)
            || extra_headers
                .keys()
                .any(|k| k.eq_ignore_ascii_case("idempotency-key"));
        let safe_to_retry = first_err.is_connect() || (!first_err.is_timeout() && is_idempotent);
        if !safe_to_retry {
            return Err(map_transport_error(&first_err));
        }

        // Step 1: Rebuild client so reqwest re-reads the live OS system proxy settings
        // (Windows Registry / macOS SCDynamicStore / env vars) and drops stale pools.
        let refreshed_client = build_http_client(true);
        *self.client.lock() = refreshed_client.clone();
        let second_err = match self
            .build_request(
                &refreshed_client,
                url,
                method,
                body,
                extra_headers,
                bearer_token,
            )
            .send()
            .await
        {
            Ok(resp) => {
                self.diagnostics.write(
                    "sync",
                    &format!("HTTP {method} {path} recovered after refreshing HTTP client/system proxy"),
                );
                return Ok(resp);
            }
            Err(err) => err,
        };

        self.diagnostics.write(
            "sync",
            &format!(
                "HTTP {method} {path} retry with refreshed system proxy failed: {}",
                summarize_reqwest_error(&second_err)
            ),
        );

        // Step 2: If connecting through the active system proxy still fails (e.g. a dead
        // local proxy port left enabled in OS settings, or proxy refusing LAN/custom ports),
        // attempt one direct (no_proxy) fallback before surfacing offline error.
        if first_err.is_connect() || second_err.is_connect() {
            let direct_client = build_http_client(false);
            match self
                .build_request(
                    &direct_client,
                    url,
                    method,
                    body,
                    extra_headers,
                    bearer_token,
                )
                .send()
                .await
            {
                Ok(resp) => {
                    *self.client.lock() = direct_client;
                    self.diagnostics.write(
                        "sync",
                        &format!(
                            "HTTP {method} {path} recovered via direct connection (bypassing unreachable system proxy)"
                        ),
                    );
                    return Ok(resp);
                }
                Err(third_err) => {
                    self.diagnostics.write(
                        "sync",
                        &format!(
                            "HTTP {method} {path} direct fallback failed: {}",
                            summarize_reqwest_error(&third_err)
                        ),
                    );
                    return Err(map_transport_error(&third_err));
                }
            }
        }

        Err(map_transport_error(&second_err))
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

    fn decrypt_base_doc_if_present(&self, acc: &SyncAccountRow) -> Option<SyncDocument> {
        let cipher = acc.base_doc_cipher.as_deref()?;
        if cipher.is_empty() || !self.db.vault().status().available {
            return None;
        }
        let json_str = self.db.vault().decrypt(cipher).ok()?;
        let val: Value = serde_json::from_str(&json_str).ok()?;
        let obj = val.as_object()?;
        Some(normalize_remote_document(obj, &utc_now_iso()))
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
                host_group_sync_supported: true,
                supported_schema_version: SYNC_SCHEMA_VERSION,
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
fn build_http_client(use_system_proxy: bool) -> Client {
    let mut builder = Client::builder()
        .timeout(Duration::from_secs(REQUEST_TIMEOUT_SECS))
        .connect_timeout(Duration::from_secs(6))
        .user_agent(format!("GraphiteOrbit/{APP_VERSION}"));
    if !use_system_proxy {
        builder = builder.no_proxy();
    }
    builder.build().unwrap_or_else(|_| Client::new())
}

#[cfg(target_os = "android")]
fn build_http_client(use_system_proxy: bool) -> Client {
    let mut root_store = rustls::RootCertStore::empty();
    root_store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut builder = Client::builder()
        .timeout(Duration::from_secs(REQUEST_TIMEOUT_SECS))
        .connect_timeout(Duration::from_secs(6))
        .user_agent(format!("GraphiteOrbit/{APP_VERSION}"));
    if !use_system_proxy {
        builder = builder.no_proxy();
    }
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

fn summarize_reqwest_error(err: &reqwest::Error) -> String {
    use std::error::Error as _;
    let mut parts = Vec::new();
    let kind = if err.is_timeout() {
        "timeout"
    } else if err.is_connect() {
        "connect"
    } else if err.is_request() {
        "request"
    } else if err.is_body() {
        "body"
    } else if err.is_decode() {
        "decode"
    } else {
        "transport"
    };
    parts.push(kind.to_string());
    let mut cur: Option<&(dyn std::error::Error + 'static)> = err.source();
    let mut depth = 0usize;
    while let Some(src) = cur {
        if depth >= 4 {
            break;
        }
        let s = src.to_string();
        if !s.is_empty() && !parts.iter().any(|p| p == &s) {
            parts.push(s);
        }
        cur = src.source();
        depth += 1;
    }
    parts.join(" -> ")
}

fn map_transport_error(err: &reqwest::Error) -> SyncError {
    if err.is_timeout() {
        return SyncError::Network("同步服务器请求超时，当前已保留本地离线数据。".into());
    }
    let summary = summarize_reqwest_error(err).to_ascii_lowercase();
    let hint = if summary.contains("dns")
        || summary.contains("failed to lookup")
        || summary.contains("no such host")
        || summary.contains("known host")
    {
        "（DNS 域名解析失败）"
    } else if summary.contains("certificate")
        || summary.contains("tls")
        || summary.contains("ssl")
        || summary.contains("handshake")
    {
        "（TLS/证书握手失败）"
    } else if summary.contains("proxy") {
        "（代理连接异常）"
    } else if summary.contains("refused") || summary.contains("actively refused") {
        "（目标端口或代理拒绝连接）"
    } else {
        ""
    };
    SyncError::Network(format!(
        "无法连接同步服务器，请检查网络或服务地址（本地数据不受影响）{hint}。"
    ))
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

fn utc_now_iso() -> String {
    Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

fn parse_revision_from_etag(etag: &str) -> Option<String> {
    let clean = etag.trim().trim_matches('"');
    let rest = clean.strip_prefix("revision-")?;
    if !rest.is_empty() && rest.bytes().all(|b| b.is_ascii_digit()) {
        Some(rest.to_string())
    } else {
        None
    }
}

fn format_api_error_message(status: u16, code: Option<&str>, server_msg: Option<&str>) -> String {
    let clean_server = server_msg.map(str::trim).filter(|s| !s.is_empty());
    match code {
        Some("AUTH_TOKEN_REUSED") => {
            "检测到登录令牌被重复使用，服务端已撤销该会话链，请重新登录。".to_string()
        }
        Some("AUTH_DEVICE_REVOKED") => "当前设备会话已被吊销，请重新登录。".to_string(),
        Some("AUTH_TOKEN_EXPIRED") => "登录会话已过期，请重新登录。".to_string(),
        Some("AUTH_CURRENT_PASSWORD_INVALID") => "当前账号登录密码不正确，请重新输入。".to_string(),
        Some("AUTH_INVALID_CREDENTIALS") => "邮箱或密码错误，请检查后重试。".to_string(),
        Some("AUTH_PASSWORD_UNCHANGED") => "新密码不能与当前密码相同。".to_string(),
        Some("REGISTRATION_DISABLED") => "同步服务端当前未开放新账号注册。".to_string(),
        Some("AUTH_INVITATION_REQUIRED") => "当前同步服务端已开启邀请码注册，请填写邀请码。".to_string(),
        Some("AUTH_INVITATION_INVALID") => "邀请码无效或已过期，请核对后重试。".to_string(),
        Some("AUTH_EMAIL_EXISTS") => "该邮箱已注册，请直接登录。".to_string(),
        Some("DEVICE_QUOTA_EXCEEDED") => {
            "已达到账号最大设备数上限，请在其他已登录设备的设备管理中吊销旧设备后再登录。"
                .to_string()
        }
        Some("DEVICE_CURRENT") => {
            "不能直接吊销当前正在使用的设备，请使用“退出登录”断开连接。".to_string()
        }
        Some("DEVICE_NOT_FOUND") => "目标设备不存在或已被吊销。".to_string(),
        Some("VAULT_EXISTS") => {
            "云端已存在加密保管库，请使用主密码解锁或使用恢复密钥恢复。".to_string()
        }
        Some("VAULT_NOT_FOUND") => "云端尚未创建加密保管库，请先创建保管库。".to_string(),
        Some("VAULT_KEY_VERSION_MISMATCH") => {
            "密钥版本与云端不一致（可能已在其他设备轮换密钥），请刷新后重试。".to_string()
        }
        Some("SYNC_DOCUMENT_TOO_LARGE") => {
            "同步文档体积超过账号配额限制，请精简配置数据后重试。".to_string()
        }
        Some("SYNC_DOCUMENT_INVALID") => "同步文档校验失败（密文哈希或信封格式无效）。".to_string(),
        Some("SYNC_REVISION_REQUIRED") => "缺少有效的同步版本锁（If-Match），请重试。".to_string(),
        Some("SYNC_REVISION_CONFLICT") => clean_server
            .map(ToString::to_string)
            .unwrap_or_else(|| "云端同步版本发生并发冲突，请重试。".to_string()),
        Some("SYNC_REVISION_LIMIT_REACHED") => "云端同步版本号已达上限。".to_string(),
        Some("SYNC_REVISION_NOT_FOUND") => "目标历史快照不存在或已被清理。".to_string(),
        Some("IDEMPOTENCY_KEY_REUSED") => "幂等键冲突，请重新发起本次操作。".to_string(),
        Some("ACCOUNT_DELETE_CONFLICT") => "账号注销存在并发冲突，请稍后重试。".to_string(),
        Some("MAINTENANCE_MODE") => clean_server
            .map(ToString::to_string)
            .unwrap_or_else(|| "同步服务器当前处于维护模式，请稍后再试。".to_string()),
        Some("RATE_LIMITED") => "请求过于频繁触发服务端限流，请稍后再试。".to_string(),
        _ => clean_server
            .map(ToString::to_string)
            .unwrap_or_else(|| format!("同步服务返回 HTTP {status}")),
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
    use orbit_core::models::{AuthKind, HostGroupInput, HostInput};
    use orbit_core::vault::TestVault;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[derive(Default)]
    struct MockServerState {
        email: String,
        password: String,
        maintenance_mode: bool,
        announcement: String,
        registration_enabled: bool,
        invitation_required: bool,
        devices: Vec<Value>,
        vault: Option<Value>,
        doc: Option<Value>,
        revisions: Vec<Value>,
        revision: u64,
        head_count: usize,
        get_doc_count: usize,
        refresh_count: usize,
        last_logout_revoke_device: Option<bool>,
    }

    async fn spawn_mock_sync_server() -> (String, Arc<SyncMutex<MockServerState>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let state = Arc::new(SyncMutex::new(MockServerState {
            registration_enabled: true,
            announcement: "Scheduled upgrade at 03:00".into(),
            ..Default::default()
        }));
        let state_bg = Arc::clone(&state);

        tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = listener.accept().await else {
                    break;
                };
                let st = Arc::clone(&state_bg);
                tokio::spawn(async move {
                    let mut raw = Vec::new();
                    let mut chunk = vec![0u8; 65536];
                    let mut content_len: Option<usize> = None;
                    let mut header_end: Option<usize> = None;
                    loop {
                        let n = match sock.read(&mut chunk).await {
                            Ok(n) if n > 0 => n,
                            _ => break,
                        };
                        raw.extend_from_slice(&chunk[..n]);
                        if header_end.is_none() {
                            if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                                header_end = Some(pos + 4);
                                let headers_str = String::from_utf8_lossy(&raw[..pos]);
                                for line in headers_str.split("\r\n").skip(1) {
                                    if let Some((k, v)) = line.split_once(':') {
                                        if k.eq_ignore_ascii_case("content-length") {
                                            content_len = v.trim().parse::<usize>().ok();
                                        }
                                    }
                                }
                            }
                        }
                        if let Some(he) = header_end {
                            let need = content_len.unwrap_or(0);
                            if raw.len() >= he + need {
                                break;
                            }
                        }
                    }
                    if raw.is_empty() {
                        return;
                    }
                    let req_str = String::from_utf8_lossy(&raw);
                    let (headers_part, body_str) = req_str
                        .split_once("\r\n\r\n")
                        .unwrap_or((req_str.as_ref(), ""));
                    let mut lines = headers_part.split("\r\n");
                    let req_line = lines.next().unwrap_or("");
                    let mut parts = req_line.split_whitespace();
                    let method = parts.next().unwrap_or("GET");
                    let full_path = parts.next().unwrap_or("/");
                    let (path, query_str) = full_path.split_once('?').unwrap_or((full_path, ""));
                    let mut req_headers: HashMap<String, String> = HashMap::new();
                    for line in lines {
                        if let Some((k, v)) = line.split_once(':') {
                            req_headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
                        }
                    }
                    let body_json: Value = serde_json::from_str(body_str).unwrap_or(Value::Null);

                    let (status, extra_headers, resp_body) = {
                        let mut guard = st.lock();
                        let api_err = |code: &str, msg: &str| {
                            json!({
                                "message": msg,
                                "data": { "code": code, "message": msg }
                            })
                        };
                        match (method, path) {
                            ("GET", "/api/v1/meta") => (
                                "200 OK",
                                vec![],
                                Some(json!({
                                    "maintenanceMode": guard.maintenance_mode,
                                    "clientAnnouncement": guard.announcement,
                                    "registrationEnabled": guard.registration_enabled,
                                    "invitationRequired": guard.invitation_required,
                                })),
                            ),
                            ("POST", "/api/v1/auth/register") | ("POST", "/api/v1/auth/login") => {
                                guard.email = body_json
                                    .get("email")
                                    .and_then(Value::as_str)
                                    .unwrap_or("u@example.com")
                                    .to_string();
                                if let Some(pw) = body_json.get("password").and_then(Value::as_str) {
                                    if guard.password.is_empty() || path.ends_with("/register") {
                                        guard.password = pw.to_string();
                                    }
                                }
                                let dev_name = body_json
                                    .pointer("/device/name")
                                    .and_then(Value::as_str)
                                    .unwrap_or("TestPC")
                                    .to_string();
                                let dev_id = format!("dev-{}", guard.devices.len() + 1);
                                guard.devices.push(json!({
                                    "id": dev_id,
                                    "name": dev_name,
                                    "platform": "win32",
                                    "appVersion": APP_VERSION,
                                    "createdAt": "2026-12-16T00:00:00.000Z",
                                    "lastSeenAt": "2026-12-16T00:00:00.000Z",
                                    "current": false
                                }));
                                let last_id = guard.devices.last().unwrap()["id"].as_str().unwrap().to_string();
                                let last_name = guard.devices.last().unwrap()["name"].as_str().unwrap().to_string();
                                (
                                    "200 OK",
                                    vec![],
                                    Some(json!({
                                        "accessToken": "tok-access-1",
                                        "refreshToken": "tok-refresh-1",
                                        "expiresIn": 900,
                                        "user": { "id": "u-1", "email": guard.email },
                                        "device": { "id": last_id, "name": last_name }
                                    })),
                                )
                            }
                            ("POST", "/api/v1/auth/refresh") => {
                                guard.refresh_count += 1;
                                (
                                    "200 OK",
                                    vec![],
                                    Some(json!({
                                        "accessToken": "tok-access-2",
                                        "refreshToken": "tok-refresh-2",
                                        "expiresIn": 900,
                                        "user": { "id": "u-1", "email": guard.email },
                                        "device": { "id": "dev-1", "name": "DeviceA" }
                                    })),
                                )
                            }
                            ("POST", "/api/v1/auth/logout") => {
                                guard.last_logout_revoke_device = body_json
                                    .get("revokeDevice")
                                    .and_then(Value::as_bool);
                                ("200 OK", vec![], Some(json!({ "ok": true })))
                            }
                            ("POST", "/api/v1/auth/logout-all") => {
                                let count = guard.devices.len() as u64;
                                guard.devices.clear();
                                (
                                    "200 OK",
                                    vec![],
                                    Some(json!({
                                        "revokedDevices": count,
                                        "revokedRefreshTokens": count + 1
                                    })),
                                )
                            }
                            ("POST", "/api/v1/auth/change-password") => {
                                let cur = body_json.get("currentPassword").and_then(Value::as_str).unwrap_or("");
                                let next = body_json.get("newPassword").and_then(Value::as_str).unwrap_or("");
                                if cur != guard.password {
                                    (
                                        "401 Unauthorized",
                                        vec![],
                                        Some(api_err("AUTH_CURRENT_PASSWORD_INVALID", "当前密码错误")),
                                    )
                                } else if cur == next {
                                    (
                                        "400 Bad Request",
                                        vec![],
                                        Some(api_err("AUTH_PASSWORD_UNCHANGED", "新旧密码相同")),
                                    )
                                } else {
                                    guard.password = next.to_string();
                                    (
                                        "200 OK",
                                        vec![],
                                        Some(json!({ "ok": true, "reauthenticationRequired": true })),
                                    )
                                }
                            }
                            ("GET", "/api/v1/me") => {
                                let dev_id = guard
                                    .devices
                                    .last()
                                    .and_then(|d| d.get("id"))
                                    .and_then(Value::as_str)
                                    .unwrap_or("dev-1")
                                    .to_string();
                                (
                                    "200 OK",
                                    vec![],
                                    Some(json!({
                                        "user": { "id": "u-1", "email": guard.email },
                                        "deviceId": dev_id
                                    })),
                                )
                            }
                            ("DELETE", "/api/v1/me") => {
                                let cur = body_json.get("currentPassword").and_then(Value::as_str).unwrap_or("");
                                let conf = body_json.get("confirmation").and_then(Value::as_str).unwrap_or("");
                                if cur != guard.password {
                                    (
                                        "401 Unauthorized",
                                        vec![],
                                        Some(api_err("AUTH_CURRENT_PASSWORD_INVALID", "当前密码错误")),
                                    )
                                } else if conf != "DELETE" {
                                    (
                                        "400 Bad Request",
                                        vec![],
                                        Some(api_err("VALIDATION_ERROR", "确认词错误")),
                                    )
                                } else {
                                    guard.vault = None;
                                    guard.doc = None;
                                    guard.revisions.clear();
                                    guard.devices.clear();
                                    (
                                        "200 OK",
                                        vec![],
                                        Some(json!({ "deleted": true, "sessionsInvalidated": true })),
                                    )
                                }
                            }
                            ("GET", "/api/v1/devices") => (
                                "200 OK",
                                vec![],
                                Some(json!({ "items": guard.devices })),
                            ),
                            ("PATCH", p) if p.starts_with("/api/v1/devices/") => {
                                let id = p.trim_start_matches("/api/v1/devices/");
                                let new_name = body_json.get("name").and_then(Value::as_str).unwrap_or("").to_string();
                                if let Some(dev) = guard.devices.iter_mut().find(|d| d["id"].as_str() == Some(id)) {
                                    dev["name"] = Value::String(new_name.clone());
                                    (
                                        "200 OK",
                                        vec![],
                                        Some(json!({ "device": { "id": id, "name": new_name } })),
                                    )
                                } else {
                                    (
                                        "404 Not Found",
                                        vec![],
                                        Some(api_err("DEVICE_NOT_FOUND", "设备不存在")),
                                    )
                                }
                            }
                            ("GET", "/api/v1/vault/key-envelope") => match &guard.vault {
                                Some(v) => ("200 OK", vec![], Some(v.clone())),
                                None => (
                                    "404 Not Found",
                                    vec![],
                                    Some(api_err("VAULT_NOT_FOUND", "保管库不存在")),
                                ),
                            },
                            ("PUT", "/api/v1/vault/key-envelope") => {
                                let cur = body_json.get("currentPassword").and_then(Value::as_str).unwrap_or("");
                                if cur != guard.password {
                                    (
                                        "401 Unauthorized",
                                        vec![],
                                        Some(api_err("AUTH_CURRENT_PASSWORD_INVALID", "当前密码错误")),
                                    )
                                } else {
                                    let mut env = body_json.clone();
                                    if let Some(obj) = env.as_object_mut() {
                                        obj.remove("currentPassword");
                                        obj.insert("id".into(), Value::String("vault-test-1".into()));
                                    }
                                    let kv = env["keyVersion"].as_u64().unwrap_or(1);
                                    guard.vault = Some(env);
                                    (
                                        "200 OK",
                                        vec![],
                                        Some(json!({ "id": "vault-test-1", "keyVersion": kv })),
                                    )
                                }
                            }
                            ("POST", "/api/v1/vault") => {
                                let mut v = body_json.clone();
                                v["id"] = Value::String("vault-test-1".into());
                                guard.vault = Some(v);
                                ("200 OK", vec![], Some(json!({ "id": "vault-test-1", "keyVersion": 1 })))
                            }
                            ("DELETE", "/api/v1/vault") => {
                                let cur = body_json.get("currentPassword").and_then(Value::as_str).unwrap_or("");
                                if cur != guard.password {
                                    (
                                        "401 Unauthorized",
                                        vec![],
                                        Some(api_err("AUTH_CURRENT_PASSWORD_INVALID", "当前密码错误")),
                                    )
                                } else {
                                    guard.vault = None;
                                    guard.doc = None;
                                    guard.revisions.clear();
                                    guard.revision = 0;
                                    (
                                        "200 OK",
                                        vec![],
                                        Some(json!({ "deleted": true, "vaultId": "vault-test-1" })),
                                    )
                                }
                            }
                            ("HEAD", "/api/v1/sync/document") => {
                                guard.head_count += 1;
                                if guard.vault.is_none() {
                                    ("404 Not Found", vec![], None)
                                } else if let Some(ref d) = guard.doc {
                                    let rev = d["revision"].as_str().unwrap_or("0").to_string();
                                    let kv = d["keyVersion"].as_u64().unwrap_or(1).to_string();
                                    (
                                        "200 OK",
                                        vec![
                                            format!("ETag: \"revision-{rev}\""),
                                            format!("X-Sync-Revision: {rev}"),
                                            format!("X-Key-Version: {kv}"),
                                        ],
                                        None,
                                    )
                                } else {
                                    ("404 Not Found", vec![], None)
                                }
                            }
                            ("GET", "/api/v1/sync/document") => {
                                guard.get_doc_count += 1;
                                if guard.vault.is_none() {
                                    (
                                        "404 Not Found",
                                        vec![],
                                        Some(api_err("VAULT_NOT_FOUND", "保管库不存在")),
                                    )
                                } else if let Some(ref d) = guard.doc {
                                    let rev = d["revision"].as_str().unwrap_or("0").to_string();
                                    let kv = d["keyVersion"].as_u64().unwrap_or(1).to_string();
                                    (
                                        "200 OK",
                                        vec![
                                            format!("ETag: \"revision-{rev}\""),
                                            format!("X-Sync-Revision: {rev}"),
                                            format!("X-Key-Version: {kv}"),
                                        ],
                                        Some(d.clone()),
                                    )
                                } else {
                                    (
                                        "404 Not Found",
                                        vec![],
                                        Some(api_err("SYNC_DOCUMENT_NOT_FOUND", "云端还没有同步配置")),
                                    )
                                }
                            }
                            ("PUT", "/api/v1/sync/document") => {
                                let expected_if_match = format!("\"revision-{}\"", guard.revision);
                                if req_headers.get("if-match").map(String::as_str) != Some(expected_if_match.as_str()) {
                                    (
                                        "409 Conflict",
                                        vec![],
                                        Some(api_err("SYNC_REVISION_CONFLICT", "版本冲突")),
                                    )
                                } else {
                                    if let Some(prev) = guard.doc.clone() {
                                        guard.revisions.push(prev);
                                    }
                                    guard.revision += 1;
                                    let mut d = body_json.clone();
                                    d["revision"] = Value::String(guard.revision.to_string());
                                    d["updatedAt"] = Value::String("2026-12-16T00:00:00.000Z".into());
                                    guard.doc = Some(d);
                                    (
                                        "200 OK",
                                        vec![format!("ETag: \"revision-{}\"", guard.revision)],
                                        Some(json!({
                                            "revision": guard.revision.to_string(),
                                            "updatedAt": "2026-12-16T00:00:00.000Z"
                                        })),
                                    )
                                }
                            }
                            ("GET", "/api/v1/sync/revisions") => {
                                let mut limit: usize = 20;
                                let mut before: Option<u64> = None;
                                for pair in query_str.split('&').filter(|s| !s.is_empty()) {
                                    if let Some((k, v)) = pair.split_once('=') {
                                        if k == "limit" {
                                            limit = v.parse().unwrap_or(20);
                                        } else if k == "beforeRevision" {
                                            before = v.parse().ok();
                                        }
                                    }
                                }
                                let mut revs: Vec<Value> = guard
                                    .revisions
                                    .iter()
                                    .rev()
                                    .filter(|r| {
                                        let rv = r["revision"].as_str().and_then(|s| s.parse::<u64>().ok()).unwrap_or(0);
                                        before.map(|b| rv < b).unwrap_or(true)
                                    })
                                    .cloned()
                                    .collect();
                                let has_more = revs.len() > limit;
                                revs.truncate(limit);
                                let next_cursor = if has_more {
                                    revs.last().and_then(|r| r["revision"].as_str()).map(ToString::to_string)
                                } else {
                                    None
                                };
                                let items: Vec<Value> = revs
                                    .into_iter()
                                    .map(|r| {
                                        json!({
                                            "revision": r["revision"],
                                            "schemaVersion": r["schemaVersion"],
                                            "keyVersion": r["keyVersion"],
                                            "algorithm": r["algorithm"],
                                            "ciphertextHash": r["ciphertextHash"],
                                            "createdAt": "2026-12-16T00:00:00.000Z",
                                            "createdByDevice": { "id": "dev-1", "name": "DeviceA", "platform": "win32", "appVersion": APP_VERSION }
                                        })
                                    })
                                    .collect();
                                (
                                    "200 OK",
                                    vec![],
                                    Some(json!({
                                        "items": items,
                                        "pagination": {
                                            "limit": limit,
                                            "hasMore": has_more,
                                            "nextBeforeRevision": next_cursor
                                        }
                                    })),
                                )
                            }
                            ("DELETE", "/api/v1/sync/revisions") => {
                                let expected_if_match = format!("\"revision-{}\"", guard.revision);
                                if req_headers.get("if-match").map(String::as_str) != Some(expected_if_match.as_str()) {
                                    (
                                        "409 Conflict",
                                        vec![],
                                        Some(api_err("SYNC_REVISION_CONFLICT", "版本冲突")),
                                    )
                                } else {
                                    let deleted = guard.revisions.len() as u64;
                                    guard.revisions.clear();
                                    (
                                        "200 OK",
                                        vec![],
                                        Some(json!({
                                            "ok": true,
                                            "currentRevision": guard.revision.to_string(),
                                            "deletedRevisions": deleted
                                        })),
                                    )
                                }
                            }
                            ("POST", p) if p.starts_with("/api/v1/sync/revisions/") && p.ends_with("/restore") => {
                                let target_rev = p
                                    .trim_start_matches("/api/v1/sync/revisions/")
                                    .trim_end_matches("/restore");
                                if let Some(found) = guard
                                    .revisions
                                    .iter()
                                    .find(|r| r["revision"].as_str() == Some(target_rev))
                                    .cloned()
                                {
                                    if let Some(prev) = guard.doc.clone() {
                                        guard.revisions.push(prev);
                                    }
                                    guard.revision += 1;
                                    let mut restored = found;
                                    restored["revision"] = Value::String(guard.revision.to_string());
                                    guard.doc = Some(restored);
                                    (
                                        "200 OK",
                                        vec![],
                                        Some(json!({
                                            "revision": guard.revision.to_string(),
                                            "restoredFromRevision": target_rev,
                                            "updatedAt": "2026-12-16T00:00:00.000Z"
                                        })),
                                    )
                                } else {
                                    (
                                        "404 Not Found",
                                        vec![],
                                        Some(api_err("SYNC_REVISION_NOT_FOUND", "历史版本不存在")),
                                    )
                                }
                            }
                            ("POST", "/api/v1/vault/rotate") => {
                                let cur = body_json.get("currentPassword").and_then(Value::as_str).unwrap_or("");
                                if cur != guard.password {
                                    (
                                        "401 Unauthorized",
                                        vec![],
                                        Some(api_err("AUTH_CURRENT_PASSWORD_INVALID", "当前密码错误")),
                                    )
                                } else {
                                    guard.revision += 1;
                                    guard.revisions.clear();
                                    let mut env = body_json["keyEnvelope"].clone();
                                    env["id"] = Value::String("vault-test-1".into());
                                    let kv = env["keyVersion"].as_u64().unwrap_or(2);
                                    guard.vault = Some(env);
                                    let mut d = body_json["document"].clone();
                                    d["revision"] = Value::String(guard.revision.to_string());
                                    guard.doc = Some(d);
                                    (
                                        "200 OK",
                                        vec![],
                                        Some(json!({
                                            "id": "vault-test-1",
                                            "keyVersion": kv,
                                            "revision": guard.revision.to_string(),
                                            "updatedAt": "2026-12-16T00:00:00.000Z"
                                        })),
                                    )
                                }
                            }
                            _ => (
                                "404 Not Found",
                                vec![],
                                Some(api_err("NOT_FOUND", "not found")),
                            ),
                        }
                    };

                    let payload = resp_body
                        .map(|v| serde_json::to_string(&v).unwrap())
                        .unwrap_or_default();
                    let extra_str = if extra_headers.is_empty() {
                        String::new()
                    } else {
                        format!("{}\r\n", extra_headers.join("\r\n"))
                    };
                    let body_out = if method == "HEAD" { "" } else { payload.as_str() };
                    let response = format!(
                        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{extra_str}Content-Length: {}\r\nConnection: close\r\n\r\n{body_out}",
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

        // Device A saves a host with a password AND group "Prod"
        let saved_host = db_a
            .save_host(&HostInput {
                id: None,
                name: "Cloud Prod".into(),
                address: "192.168.10.5".into(),
                port: 2222,
                username: "deploy".into(),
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
                keepalive: 30,
                group_id: None,
                group: "Prod".into(),
                notes: "".into(),
                favorite: false,
                password: Some("SuperSecretSSH#2026".into()),
                save_password: true,
                clear_password: false,
            })
            .unwrap();
        assert!(saved_host.group_id.is_some());
        assert_eq!(saved_host.group, "Prod");

        let svc_a = SyncService::new(
            Arc::clone(&db_a),
            Arc::clone(&noop_events),
            Arc::new(DiagnosticLog::new(&tmp_a)),
        );
        // GET /api/v1/meta works before sign-in
        let meta = svc_a.fetch_server_meta(&server_url, false).await.unwrap();
        assert!(!meta.maintenance_mode);
        assert!(meta.registration_enabled);
        assert_eq!(meta.client_announcement, "Scheduled upgrade at 03:00");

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
        assert_eq!(created.status.capabilities.supported_schema_version, 2);
        assert!(created.status.capabilities.host_group_sync_supported);
        // Cloud envelope must use schemaVersion = 2
        assert_eq!(server_state.lock().doc.as_ref().unwrap()["schemaVersion"], 2);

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

        // HEAD /sync/document fast-path skips GET when neither side changed
        let get_before = server_state.lock().get_doc_count;
        let head_before = server_state.lock().head_count;
        svc_a.sync_now().await.unwrap();
        assert!(server_state.lock().head_count > head_before);
        assert_eq!(server_state.lock().get_doc_count, get_before);

        let initial_revision = server_state.lock().revision;
        let background_group = db_a
            .save_group(&HostGroupInput {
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

        // Device B logs in, unlocks vault with Master Password, and receives host + GROUP + decrypted password!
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
        assert_eq!(b_hosts[0].group_id, saved_host.group_id);
        assert_eq!(b_hosts[0].group, "Prod");
        assert!(b_hosts[0].has_password);
        assert_eq!(
            db_b.get_host_password(&saved_host.id).unwrap().as_deref(),
            Some("SuperSecretSSH#2026")
        );

        // Device A renames group "Prod" -> "Production Core" and syncs; Device B gets updated host.group!
        db_a.save_group(&HostGroupInput {
            id: saved_host.group_id.clone(),
            name: "Production Core".into(),
            color: "#4F8CFF".into(),
        })
        .unwrap();
        svc_a.sync_now().await.unwrap();
        svc_b.sync_now().await.unwrap();
        let b_host_renamed = db_b.get_host(&saved_host.id).unwrap();
        assert_eq!(b_host_renamed.group_id, saved_host.group_id);
        assert_eq!(b_host_renamed.group, "Production Core");

        // Device A deletes the group -> Device B clears host.group_id & host.group!
        db_a.delete_group(saved_host.group_id.as_deref().unwrap())
            .unwrap();
        svc_a.sync_now().await.unwrap();
        svc_b.sync_now().await.unwrap();
        let b_host_ungrouped = db_b.get_host(&saved_host.id).unwrap();
        assert_eq!(b_host_ungrouped.group_id, None);
        assert_eq!(b_host_ungrouped.group, "");

        // Test paginated revisions listing & clearing revisions
        let page1 = svc_a
            .list_revisions_page(SyncRevisionsQuery {
                limit: Some(2),
                before_revision: None,
            })
            .await
            .unwrap();
        assert_eq!(page1.items.len(), 2);
        assert!(page1.pagination.has_more);
        assert!(page1.pagination.next_before_revision.is_some());
        let page2 = svc_a
            .list_revisions_page(SyncRevisionsQuery {
                limit: Some(2),
                before_revision: page1.pagination.next_before_revision.clone(),
            })
            .await
            .unwrap();
        assert!(!page2.items.is_empty());

        let cleared = svc_a.clear_revisions().await.unwrap();
        assert!(cleared.deleted_revisions >= 2);
        let after_clear = svc_a
            .list_revisions_page(SyncRevisionsQuery::default())
            .await
            .unwrap();
        assert!(after_clear.items.is_empty());

        // Test PATCH /devices/{id} rename updates current device name
        let cur_dev_id = svc_a.get_status().device_id;
        let devs = svc_a
            .rename_device(SyncRenameDeviceInput {
                device_id: cur_dev_id.clone(),
                name: "Workstation Pro".into(),
            })
            .await
            .unwrap();
        assert!(devs
            .iter()
            .any(|d| d.id == cur_dev_id && d.name == "Workstation Pro"));
        assert_eq!(svc_a.get_status().device_name, "Workstation Pro");

        // Wrong currentPassword must NOT trigger refresh token or clear session!
        let refreshes_before = server_state.lock().refresh_count;
        let bad_pw_err = svc_a
            .change_vault_master_password(SyncChangeVaultPasswordInput {
                current_account_password: "WrongAccountPassword".into(),
                new_master_password: "NewMaster#2026".into(),
            })
            .await
            .unwrap_err();
        assert!(bad_pw_err.to_string().contains("密码"));
        assert_eq!(server_state.lock().refresh_count, refreshes_before);
        assert!(svc_a.get_status().signed_in);

        // Correct currentPassword rewraps vault key via PUT /vault/key-envelope
        svc_a
            .change_vault_master_password(SyncChangeVaultPasswordInput {
                current_account_password: "AccountPass#12345".into(),
                new_master_password: "NewMaster#2026".into(),
            })
            .await
            .unwrap();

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
                master_password: Some("NewMaster#2026".into()),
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

        // Test DELETE /vault clears vault state while keeping local hosts intact
        let after_del_vault = svc_a
            .delete_vault(SyncDeleteVaultInput {
                current_account_password: "AccountPass#12345".into(),
            })
            .await
            .unwrap();
        assert!(after_del_vault.signed_in);
        assert!(!after_del_vault.vault_configured);
        assert_eq!(db_a.list_hosts().unwrap().len(), 1);

        // Test POST /auth/change-password signs out locally (reauthenticationRequired = true)
        let ch_pw = svc_a
            .change_password(SyncChangePasswordInput {
                current_password: "AccountPass#12345".into(),
                new_password: "NewAccountPass#999".into(),
            })
            .await
            .unwrap();
        assert!(ch_pw.reauthentication_required);
        assert!(!ch_pw.status.signed_in);

        // Re-login with new password and test logout with revokeDevice=true, logout-all, and DELETE /me
        svc_a
            .login(SyncLoginInput {
                server_url: server_url.clone(),
                allow_insecure_http: false,
                email: "alice@example.com".into(),
                password: "NewAccountPass#999".into(),
                remember_email: true,
                keep_signed_in: false,
                device_name: Some("DeviceA2".into()),
            })
            .await
            .unwrap();
        let logout_all_res = svc_a.logout_all().await.unwrap();
        assert!(!logout_all_res.status.signed_in);
        assert!(logout_all_res.revoked_devices >= 1);

        svc_a
            .login(SyncLoginInput {
                server_url: server_url.clone(),
                allow_insecure_http: false,
                email: "alice@example.com".into(),
                password: "NewAccountPass#999".into(),
                remember_email: true,
                keep_signed_in: false,
                device_name: Some("DeviceA3".into()),
            })
            .await
            .unwrap();
        let logged_out = svc_a
            .logout(SyncLogoutInput {
                revoke_device: true,
            })
            .await
            .unwrap();
        assert!(!logged_out.signed_in);
        assert_eq!(server_state.lock().last_logout_revoke_device, Some(true));

        // Login again and DELETE /me permanently deletes account but keeps local hosts
        svc_a
            .login(SyncLoginInput {
                server_url: server_url.clone(),
                allow_insecure_http: false,
                email: "alice@example.com".into(),
                password: "NewAccountPass#999".into(),
                remember_email: true,
                keep_signed_in: false,
                device_name: Some("DeviceA4".into()),
            })
            .await
            .unwrap();
        let deleted_acc = svc_a
            .delete_account(SyncDeleteAccountInput {
                current_password: "NewAccountPass#999".into(),
                confirmation: "DELETE".into(),
            })
            .await
            .unwrap();
        assert!(!deleted_acc.signed_in);
        assert_eq!(deleted_acc.phase, "unconfigured");
        assert_eq!(db_a.list_hosts().unwrap().len(), 1);

        let _ = std::fs::remove_dir_all(&tmp_a);
        let _ = std::fs::remove_dir_all(&tmp_b);
    }

    #[tokio::test]
    async fn reads_v1_cloud_document_upgrades_to_v2_and_restores_v1_revision() {
        let (server_url, server_state) = spawn_mock_sync_server().await;
        let tmp = std::env::temp_dir().join(format!("orbit-sync-v1-upgrade-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();
        let db = Arc::new(OrbitDb::open(&tmp.join("db.sqlite"), Arc::new(TestVault)).unwrap());
        let noop_events: SyncEventSink = Arc::new(|_| {});

        let svc = SyncService::new(
            Arc::clone(&db),
            Arc::clone(&noop_events),
            Arc::new(DiagnosticLog::new(&tmp)),
        );
        svc.register(SyncRegisterInput {
            server_url: server_url.clone(),
            allow_insecure_http: false,
            email: "legacy@example.com".into(),
            password: "AccountPass#12345".into(),
            invite_code: None,
            remember_email: true,
            keep_signed_in: false,
            device_name: Some("LegacyDevice".into()),
        })
        .await
        .unwrap();

        // Seed server with a vault + legacy v1 document (strict 8-field profile, no groupId)
        let created_mat = create_vault_material(1, "VaultMaster#2026").unwrap();
        let v1_doc = SyncDocument {
            schema_version: 1,
            updated_at: "2026-08-15T00:00:00.000Z".into(),
            preferences: crate::models::WirePreferences {
                sync_passwords: false,
                sync_private_keys: false,
                extra: Map::new(),
            },
            servers: vec![crate::models::WireServer {
                profile: crate::models::WireServerProfile {
                    id: "host-legacy-1".into(),
                    name: "Legacy Box".into(),
                    host: "10.0.0.9".into(),
                    port: 22,
                    username: "root".into(),
                    auth_type: "password".into(),
                    host_fingerprint: String::new(),
                    keepalive: 30,
                    group_id: None,
                    extra: Map::new(),
                },
                secrets: None,
                extra: Map::new(),
            }],
            tunnels: vec![],
            groups: vec![crate::models::WireGroup {
                id: "g-legacy".into(),
                name: "LegacyGroup".into(),
                color: "#4F8CFF".into(),
                extra: Map::new(),
            }],
            extra: Map::new(),
        };
        let v1_env = encrypt_sync_document(&created_mat.vault_key, "vault-test-1", 1, &v1_doc).unwrap();
        {
            let mut guard = server_state.lock();
            let mut v = serde_json::to_value(&created_mat.envelope).unwrap();
            v["id"] = Value::String("vault-test-1".into());
            guard.vault = Some(v);
            guard.revision = 1;
            let mut d = serde_json::to_value(&v1_env).unwrap();
            d["revision"] = Value::String("1".into());
            guard.doc = Some(d);
        }

        // Unlock vault on v2 client -> reads v1 cleanly and upgrades cloud to v2 (revision 2)
        let unlocked = svc
            .unlock_vault(SyncVaultUnlockInput {
                master_password: "VaultMaster#2026".into(),
            })
            .await
            .unwrap();
        assert_eq!(unlocked.phase, "synced");
        assert_eq!(server_state.lock().doc.as_ref().unwrap()["schemaVersion"], 2);
        assert_eq!(db.list_hosts().unwrap()[0].name, "Legacy Box");
        assert_eq!(db.list_hosts().unwrap()[0].group_id, None);

        // Assign host to LegacyGroup locally and sync (revision 3)
        db.save_host(&HostInput {
            id: Some("host-legacy-1".into()),
            name: "Legacy Box".into(),
            address: "10.0.0.9".into(),
            port: 22,
            username: "root".into(),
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
            keepalive: 30,
            group_id: Some("g-legacy".into()),
            group: "LegacyGroup".into(),
            notes: String::new(),
            favorite: false,
            password: None,
            save_password: false,
            clear_password: false,
        })
        .unwrap();
        svc.sync_now().await.unwrap();
        assert_eq!(
            db.get_host("host-legacy-1").unwrap().group_id.as_deref(),
            Some("g-legacy")
        );

        // Restore historical v1 revision (revision "1") -> succeeds and resets host to ungrouped!
        let restored = svc.restore_revision("1").await.unwrap();
        assert_eq!(restored.phase, "synced");
        let after_restore = db.get_host("host-legacy-1").unwrap();
        assert_eq!(after_restore.group_id, None);
        assert_eq!(after_restore.group, "");

        svc.update_preferences(SyncPreferencesUpdate {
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

        // Future v3 cloud document triggers read-only-schema protection without overwriting
        let v3_plain = json!({
            "schemaVersion": 3,
            "updatedAt": "2027-01-01T00:00:00.000Z",
            "preferences": { "syncPasswords": false, "syncPrivateKeys": false },
            "servers": [],
            "tunnels": [],
            "groups": []
        });
        let aad_v3 = crate::crypto::build_aad(
            crate::models::SYNC_AAD_DOMAIN_DOCUMENT,
            &["vault-test-1", "3", "1"],
        );
        let boxed_v3 = crate::crypto::aes_gcm_encrypt(
            &created_mat.vault_key,
            serde_json::to_string(&v3_plain).unwrap().as_bytes(),
            &aad_v3,
            None,
        )
        .unwrap();
        let rev_before_v3 = {
            let mut guard = server_state.lock();
            guard.revision += 1;
            let rev = guard.revision;
            guard.doc = Some(json!({
                "revision": rev.to_string(),
                "schemaVersion": 3,
                "keyVersion": 1,
                "algorithm": SYNC_AES_ALGORITHM,
                "nonce": boxed_v3.nonce,
                "ciphertext": boxed_v3.ciphertext,
                "ciphertextHash": boxed_v3.ciphertext_hash,
                "updatedAt": "2027-01-01T00:00:00.000Z"
            }));
            rev
        };
        let (doc_before_writes, vault_before_writes, revisions_before_writes) = {
            let guard = server_state.lock();
            (
                guard.doc.clone(),
                guard.vault.clone(),
                guard.revisions.clone(),
            )
        };
        let rotate_err = svc
            .rotate_vault(SyncRotateVaultInput {
                current_account_password: "AccountPass#12345".into(),
                new_master_password: "NewVaultMaster#2027".into(),
            })
            .await
            .expect_err("future-schema document must block vault rotation");
        assert!(rotate_err.to_string().contains("只读保护"));
        let status_v3 = svc.get_status();
        assert_eq!(status_v3.phase, "read-only-schema");
        assert!(status_v3.read_only_remote_schema);
        assert_eq!(status_v3.remote_schema_version, Some(3));
        {
            let guard = server_state.lock();
            assert_eq!(guard.revision, rev_before_v3);
            assert_eq!(guard.doc, doc_before_writes);
            assert_eq!(guard.vault, vault_before_writes);
            assert_eq!(guard.revisions, revisions_before_writes);
        }

        let disable_err = svc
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
            .expect_err("read-only schema must block password-sync rotation");
        assert!(disable_err.to_string().contains("只读保护"));
        {
            let guard = server_state.lock();
            assert_eq!(guard.revision, rev_before_v3);
            assert_eq!(guard.doc, doc_before_writes);
            assert_eq!(guard.vault, vault_before_writes);
            assert_eq!(guard.revisions, revisions_before_writes);
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn startup_reconciles_persisted_read_only_schema_with_current_support() {
        for remote_version in [
            0,
            crate::models::SYNC_MIN_SCHEMA_VERSION,
            SYNC_SCHEMA_VERSION,
            SYNC_SCHEMA_VERSION + 1,
        ] {
            let tmp = std::env::temp_dir().join(format!(
                "orbit-sync-schema-migration-{}-{}",
                remote_version,
                Uuid::new_v4()
            ));
            std::fs::create_dir_all(&tmp).unwrap();
            let db = Arc::new(
                OrbitDb::open(&tmp.join("db.sqlite"), Arc::new(TestVault)).unwrap(),
            );
            db.upsert_sync_account(&SyncAccountPatch {
                server_url: Some("https://sync.example.com".into()),
                email: Some("upgraded@example.com".into()),
                ..Default::default()
            })
            .unwrap();
            db.set_sync_read_only_schema(remote_version).unwrap();

            let svc = SyncService::new(
                Arc::clone(&db),
                Arc::new(|_| {}),
                Arc::new(DiagnosticLog::new(&tmp)),
            );
            let status = svc.get_status();
            let should_protect = !(crate::models::SYNC_MIN_SCHEMA_VERSION..=SYNC_SCHEMA_VERSION)
                .contains(&remote_version);
            assert_eq!(
                status.read_only_remote_schema, should_protect,
                "unexpected protection state for remote v{remote_version}"
            );
            assert_eq!(
                status.remote_schema_version,
                should_protect.then_some(remote_version)
            );
            assert_eq!(status.phase == "read-only-schema", should_protect);

            let persisted = db.get_sync_account().unwrap().unwrap();
            assert_eq!(persisted.read_only_remote_schema, should_protect);
            assert_eq!(
                persisted.remote_schema_version,
                should_protect.then_some(remote_version)
            );

            drop(svc);
            drop(db);
            let _ = std::fs::remove_dir_all(&tmp);
        }
    }

    #[tokio::test]
    async fn transport_recovers_from_dead_cached_proxy_client() {
        let (server_url, _server_state) = spawn_mock_sync_server().await;
        let dead_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let dead_port = dead_listener.local_addr().unwrap().port();
        drop(dead_listener);

        let tmp = std::env::temp_dir().join(format!("orbit-sync-proxy-recover-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();
        let db = Arc::new(OrbitDb::open(&tmp.join("db.sqlite"), Arc::new(TestVault)).unwrap());
        let diag = Arc::new(DiagnosticLog::new(&tmp));
        let svc = SyncService::new(Arc::clone(&db), Arc::new(|_| {}), Arc::clone(&diag));

        // Poison the cached HTTP client with a dead proxy (mimicking stale Windows
        // registry proxy captured at startup before Clash/TUN switched modes).
        let poisoned = Client::builder()
            .timeout(Duration::from_secs(4))
            .proxy(reqwest::Proxy::all(format!("http://127.0.0.1:{dead_port}")).unwrap())
            .build()
            .unwrap();
        *svc.client.lock() = poisoned;

        let meta = svc
            .fetch_server_meta(&server_url, true)
            .await
            .expect("sync client should automatically recover from dead cached proxy");
        assert!(meta.registration_enabled);
        assert_eq!(meta.client_announcement, "Scheduled upgrade at 03:00");

        let log_content = std::fs::read_to_string(diag.path()).unwrap_or_default();
        assert!(
            log_content.contains("transport error") && log_content.contains("recovered"),
            "diagnostics should record transport error and automatic recovery, got: {log_content}"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn sync_now_recovers_session_after_startup_offline_resume() {
        let (server_url, _server_state) = spawn_mock_sync_server().await;
        let tmp = std::env::temp_dir().join(format!("orbit-sync-offline-recover-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();
        let db = Arc::new(OrbitDb::open(&tmp.join("db.sqlite"), Arc::new(TestVault)).unwrap());
        let diag = Arc::new(DiagnosticLog::new(&tmp));

        // First session: register with keep_signed_in and create vault.
        let svc1 = SyncService::new(Arc::clone(&db), Arc::new(|_| {}), Arc::clone(&diag));
        svc1.register(SyncRegisterInput {
            server_url: server_url.clone(),
            allow_insecure_http: true,
            email: "offline-recover@example.com".into(),
            password: "AccountPass#12345".into(),
            invite_code: None,
            remember_email: true,
            keep_signed_in: true,
            device_name: Some("WinWorkstation".into()),
        })
        .await
        .unwrap();
        svc1.create_vault(SyncVaultCreateInput {
            master_password: "VaultMaster#2026".into(),
        })
        .await
        .unwrap();
        drop(svc1);

        // Point persisted server_url temporarily to a closed local port to simulate offline startup.
        let closed = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let closed_port = closed.local_addr().unwrap().port();
        drop(closed);
        db.upsert_sync_account(&SyncAccountPatch {
            server_url: Some(format!("http://127.0.0.1:{closed_port}")),
            allow_insecure_http: Some(true),
            ..Default::default()
        })
        .unwrap();

        let svc2 = SyncService::new(Arc::clone(&db), Arc::new(|_| {}), Arc::clone(&diag));
        svc2.resume_session().await;
        let offline_status = svc2.get_status();
        assert_eq!(offline_status.phase, "offline");
        assert!(!offline_status.signed_in);
        assert!(offline_status.last_error.is_some());

        // Restore connectivity to the live sync server and trigger manual retry via sync_now.
        let restored_acc = db
            .upsert_sync_account(&SyncAccountPatch {
                server_url: Some(server_url),
                allow_insecure_http: Some(true),
                ..Default::default()
            })
            .unwrap();
        svc2.state.lock().account = Some(restored_acc);

        let recovered = svc2
            .sync_now()
            .await
            .expect("sync_now should refresh session and sync once network returns");
        assert!(recovered.signed_in);
        assert!(recovered.vault_unlocked);
        assert_eq!(recovered.phase, "synced");
        assert!(recovered.last_error.is_none());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
