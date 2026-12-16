use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use thiserror::Error;
use url::Url;

pub const SYNC_MIN_SCHEMA_VERSION: u32 = 1;
pub const SYNC_SCHEMA_VERSION: u32 = 2;
pub const MAX_SYNC_SCHEMA_VERSION_ENVELOPE: u32 = 1000;
pub const SYNC_AES_ALGORITHM: &str = "AES-256-GCM";
pub const SYNC_GCM_NONCE_BYTES: usize = 12;
pub const SYNC_GCM_TAG_BYTES: usize = 16;
pub const SYNC_SALT_BYTES: usize = 16;
pub const SYNC_A2_MEMORY_KIB: u32 = 65_536;
pub const SYNC_A2_ITERATIONS: u32 = 3;
pub const SYNC_A2_PARALLELISM: u32 = 1;
pub const SYNC_A2_TAG_LENGTH: usize = 32;
pub const SYNC_RECOVERY_PREFIX: &str = "SPM1";
/// Upper bound matching server max configurable account quota (default 2 MiB, admin up to 20 MiB).
pub const MAX_SYNC_DOCUMENT_BYTES: usize = 20 * 1024 * 1024;
pub const MAX_SYNC_HOSTS: usize = 5000;
pub const MAX_SYNC_TUNNELS: usize = 10_000;
pub const MAX_SYNC_GROUPS: usize = 2000;
pub const MAX_PRIVATE_KEY_BYTES: usize = 256 * 1024;

pub const SYNC_AAD_DOMAIN_DOCUMENT: &str = "ssh-port-mapper/sync-document/v1";
pub const SYNC_AAD_DOMAIN_PASSWORD_WRAP: &str = "ssh-port-mapper/vault-key/password/v1";
pub const SYNC_AAD_DOMAIN_RECOVERY_WRAP: &str = "ssh-port-mapper/vault-key/recovery/v1";
pub const SYNC_HKDF_RECOVERY_INFO: &str = "ssh-port-mapper/recovery-kek/v1";

pub const SYNC_KEY_CAPABILITY_MESSAGE: &str =
    "桌面端通过系统 OpenSSH Agent 使用私钥，不上传本地私钥内容；远端其他设备同步的私钥字段会无损保留。";

#[derive(Debug, Error)]
pub enum SyncError {
    #[error("{0}")]
    Validation(String),
    #[error("{0}")]
    Crypto(String),
    #[error("{0}")]
    Network(String),
    #[error("{message}")]
    Http {
        status: u16,
        message: String,
        code: Option<String>,
    },
    #[error("{0}")]
    Storage(String),
}

pub fn is_loopback_host(hostname: &str) -> bool {
    let lower = hostname.trim().to_ascii_lowercase();
    lower == "localhost"
        || lower == "127.0.0.1"
        || lower == "::1"
        || lower == "[::1]"
        || lower.ends_with(".localhost")
}

pub fn is_insecure_http_url(raw: &str) -> bool {
    let Ok(parsed) = Url::parse(raw.trim()) else {
        return false;
    };
    parsed.scheme() == "http"
        && parsed
            .host_str()
            .map(|h| !is_loopback_host(h))
            .unwrap_or(false)
}

pub fn validate_sync_server_url(raw: &str, allow_insecure_http: bool) -> Result<String, SyncError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(SyncError::Validation("同步服务器地址不能为空".into()));
    }
    let parsed = Url::parse(trimmed)
        .map_err(|_| SyncError::Validation("同步服务器地址格式无效，请填写完整 URL（如 https://sync.example.com）".into()))?;

    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(SyncError::Validation("同步服务器地址不允许包含内嵌账号密码".into()));
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err(SyncError::Validation("同步服务器地址不应包含查询参数或锚点".into()));
    }
    let host = parsed
        .host_str()
        .ok_or_else(|| SyncError::Validation("同步服务器地址缺少有效主机名".into()))?;

    match parsed.scheme() {
        "https" => {}
        "http" => {
            if !is_loopback_host(host) && !allow_insecure_http {
                return Err(SyncError::Validation(
                    "非本机回环地址禁止使用明文 HTTP；如确需连接局域网 HTTP 服务端，请先勾选风险确认。".into(),
                ));
            }
        }
        other => {
            return Err(SyncError::Validation(format!(
                "不支持的同步协议：{other}（仅支持 https:// 或本地 http://）"
            )));
        }
    }

    let normalized = parsed.as_str().trim_end_matches('/').to_string();
    Ok(normalized)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VaultKdfParameters {
    pub algorithm: String,
    pub memory: u32,
    pub iterations: u32,
    pub parallelism: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VaultMetadataWire {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    pub key_version: u32,
    pub password_wrapped_key: String,
    pub password_wrap_nonce: String,
    pub kdf_salt: String,
    pub kdf_parameters: VaultKdfParameters,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub recovery_wrapped_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub recovery_wrap_nonce: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncDocumentEnvelope {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub revision: Option<String>,
    pub schema_version: u32,
    pub key_version: u32,
    pub algorithm: String,
    pub nonce: String,
    pub ciphertext: String,
    pub ciphertext_hash: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub updated_by_device_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WirePreferences {
    pub sync_passwords: bool,
    pub sync_private_keys: bool,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WireServerProfile {
    pub id: String,
    pub name: String,
    pub host: String,
    pub port: u16,
    pub username: String,
    pub auth_type: String,
    #[serde(default)]
    pub host_fingerprint: String,
    pub keepalive: u32,
    pub group_id: Option<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

pub type WireServerSecrets = BTreeMap<String, String>;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WireServer {
    pub profile: WireServerProfile,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub secrets: Option<WireServerSecrets>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WireGroup {
    pub id: String,
    pub name: String,
    pub color: String,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WireTunnel {
    pub id: String,
    pub name: String,
    pub server_id: String,
    pub group_id: Option<String>,
    #[serde(rename = "type")]
    pub tunnel_type: String,
    pub listen_host: String,
    pub listen_port: i64,
    pub dest_host: String,
    pub dest_port: i64,
    pub dest_server_id: String,
    pub auto_reconnect: bool,
    pub enabled: bool,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncDocument {
    pub schema_version: u32,
    pub updated_at: String,
    pub preferences: WirePreferences,
    pub servers: Vec<WireServer>,
    pub tunnels: Vec<WireTunnel>,
    pub groups: Vec<WireGroup>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

pub type SyncDocumentV1 = SyncDocument;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncConflict {
    pub id: String,
    pub entity_type: String, // "server" | "tunnel" | "group" | "preferences"
    pub entity_id: String,
    pub entity_name: String,
    pub field: String,
    pub field_label: String,
    pub is_secret: bool,
    pub local_display: String,
    pub remote_display: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncConflictResolutionItem {
    pub conflict_id: String,
    pub choice: String, // "local" | "remote"
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncCapabilities {
    pub password_sync_supported: bool,
    pub private_key_sync_supported: bool,
    pub host_group_sync_supported: bool,
    pub supported_schema_version: u32,
    pub key_sync_reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncStatusSnapshot {
    pub phase: String, // "unconfigured" | "signed-out" | "vault-locked" | "syncing" | "synced" | "conflict" | "offline" | "read-only-schema" | "error"
    pub server_url: String,
    pub allow_insecure_http: bool,
    pub email: String,
    pub remember_email: bool,
    pub keep_signed_in: bool,
    pub auto_sync: bool,
    pub write_mode: String, // "realtime" | "local-only"
    pub signed_in: bool,
    pub vault_configured: bool,
    pub vault_unlocked: bool,
    pub vault_id: Option<String>,
    pub key_version: u32,
    pub device_id: String,
    pub device_name: String,
    pub sync_passwords: bool,
    pub sync_private_keys: bool,
    pub last_revision: Option<String>,
    pub last_sync_at: Option<String>,
    pub pending_changes: bool,
    pub read_only_remote_schema: bool,
    pub remote_schema_version: Option<u32>,
    pub last_error: Option<String>,
    pub conflicts: Vec<SyncConflict>,
    pub capabilities: SyncCapabilities,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncFormDefaults {
    pub server_url: String,
    pub allow_insecure_http: bool,
    pub email: String,
    pub remember_email: bool,
    pub keep_signed_in: bool,
    pub encryption_available: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRegisterInput {
    pub server_url: String,
    #[serde(default)]
    pub allow_insecure_http: bool,
    pub email: String,
    pub password: String,
    pub invite_code: Option<String>,
    #[serde(default = "default_true")]
    pub remember_email: bool,
    #[serde(default)]
    pub keep_signed_in: bool,
    pub device_name: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncLoginInput {
    pub server_url: String,
    #[serde(default)]
    pub allow_insecure_http: bool,
    pub email: String,
    pub password: String,
    #[serde(default = "default_true")]
    pub remember_email: bool,
    #[serde(default)]
    pub keep_signed_in: bool,
    pub device_name: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncVaultCreateInput {
    pub master_password: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncVaultCreateResult {
    pub status: SyncStatusSnapshot,
    pub recovery_key: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncVaultUnlockInput {
    pub master_password: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncVaultRecoverInput {
    pub recovery_key: String,
    pub new_master_password: Option<String>,
    pub current_account_password: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncPreferencesUpdate {
    pub server_url: Option<String>,
    pub allow_insecure_http: Option<bool>,
    pub remember_email: Option<bool>,
    pub keep_signed_in: Option<bool>,
    pub auto_sync: Option<bool>,
    pub write_mode: Option<String>,
    pub sync_passwords: Option<bool>,
    pub master_password: Option<String>,
    pub current_account_password: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncPreferencesResult {
    pub status: SyncStatusSnapshot,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rotated_recovery_key: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncDevice {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub platform: String,
    #[serde(default)]
    pub app_version: String,
    #[serde(default)]
    pub last_seen_at: String,
    #[serde(default)]
    pub created_at: String,
    #[serde(default)]
    pub current: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRevisionInfo {
    pub revision: String,
    pub schema_version: u32,
    pub key_version: u32,
    pub algorithm: String,
    pub ciphertext_hash: String,
    pub created_at: String,
    pub created_by_device_id: Option<String>,
    pub created_by_device_name: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncServerMeta {
    #[serde(default)]
    pub maintenance_mode: bool,
    #[serde(default)]
    pub client_announcement: String,
    #[serde(default = "default_true")]
    pub registration_enabled: bool,
    #[serde(default)]
    pub invitation_required: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncLogoutInput {
    #[serde(default = "default_true")]
    pub revoke_device: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncLogoutAllResult {
    pub status: SyncStatusSnapshot,
    pub revoked_devices: u64,
    pub revoked_refresh_tokens: u64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncChangePasswordInput {
    pub current_password: String,
    pub new_password: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncChangePasswordResult {
    pub status: SyncStatusSnapshot,
    pub reauthentication_required: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncDeleteAccountInput {
    pub current_password: String,
    pub confirmation: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRenameDeviceInput {
    pub device_id: String,
    pub name: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncChangeVaultPasswordInput {
    pub current_account_password: String,
    pub new_master_password: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRotateVaultInput {
    pub current_account_password: String,
    pub new_master_password: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRotateVaultResult {
    pub status: SyncStatusSnapshot,
    pub recovery_key: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncDeleteVaultInput {
    pub current_account_password: String,
}

#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRevisionsQuery {
    pub limit: Option<u32>,
    pub before_revision: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRevisionPagination {
    pub limit: u32,
    pub has_more: bool,
    pub next_before_revision: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncRevisionsPage {
    pub items: Vec<SyncRevisionInfo>,
    pub pagination: SyncRevisionPagination,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncClearRevisionsResult {
    pub current_revision: String,
    pub deleted_revisions: u64,
}

fn default_true() -> bool {
    true
}
