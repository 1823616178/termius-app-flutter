use serde::{Deserialize, Serialize};

pub const MAX_SESSIONS: usize = 16;
pub const MAX_CLIPBOARD_BYTES: usize = 1024 * 1024;
pub const MAX_INPUT_BYTES_PER_SEC: usize = 1024 * 1024;
/// Maximum size of one FFI terminal input request.  The streaming writer still
/// applies the per-second budget after this request-level guard.
pub const MAX_INPUT_BYTES_PER_REQUEST: usize = 2 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum AuthKind {
    #[default]
    Password,
    Agent,
    Key,
}

impl AuthKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Password => "password",
            Self::Agent => "agent",
            Self::Key => "key",
        }
    }

    pub fn from_db(raw: &str) -> Self {
        match raw {
            "agent" => Self::Agent,
            "key" => Self::Key,
            _ => Self::Password,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Snippet {
    pub id: String,
    pub name: String,
    pub group: String,
    pub command: String,
    pub description: String,
    pub auto_execute: bool,
    pub favorite: bool,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SnippetInput {
    pub id: Option<String>,
    pub name: String,
    #[serde(default)]
    pub group: String,
    pub command: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub auto_execute: bool,
    #[serde(default)]
    pub favorite: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshKeyMeta {
    pub id: String,
    pub name: String,
    pub algorithm: String,
    pub fingerprint: String,
    pub public_key: String,
    pub has_passphrase: bool,
    pub notes: String,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshKeyInput {
    pub id: Option<String>,
    pub name: String,
    pub private_key_pem: Option<String>,
    pub passphrase: Option<String>,
    #[serde(default)]
    pub clear_passphrase: bool,
    #[serde(default)]
    pub notes: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Host {
    pub id: String,
    pub name: String,
    pub address: String,
    pub port: u16,
    pub username: String,
    pub auth: AuthKind,
    #[serde(default)]
    pub private_key_id: Option<String>,
    #[serde(default)]
    pub jump_host_id: Option<String>,
    #[serde(default)]
    pub proxy_type: String,
    #[serde(default)]
    pub proxy_host: String,
    #[serde(default)]
    pub proxy_port: u16,
    #[serde(default)]
    pub proxy_username: String,
    #[serde(default)]
    pub has_proxy_password: bool,
    pub keepalive: u32,
    #[serde(default)]
    pub group_id: Option<String>,
    pub group: String,
    pub notes: String,
    pub favorite: bool,
    pub has_password: bool,
    pub last_used_at: Option<String>,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostInput {
    pub id: Option<String>,
    pub name: String,
    pub address: String,
    #[serde(default = "default_ssh_port")]
    pub port: u16,
    pub username: String,
    #[serde(default)]
    pub auth: AuthKind,
    #[serde(default)]
    pub private_key_id: Option<String>,
    #[serde(default)]
    pub jump_host_id: Option<String>,
    #[serde(default)]
    pub proxy_type: String,
    #[serde(default)]
    pub proxy_host: String,
    #[serde(default)]
    pub proxy_port: u16,
    #[serde(default)]
    pub proxy_username: String,
    #[serde(default)]
    pub proxy_password: Option<String>,
    #[serde(default)]
    pub save_proxy_password: bool,
    #[serde(default)]
    pub clear_proxy_password: bool,
    #[serde(default = "default_keepalive")]
    pub keepalive: u32,
    #[serde(default)]
    pub group_id: Option<String>,
    #[serde(default)]
    pub group: String,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub favorite: bool,
    pub password: Option<String>,
    #[serde(default)]
    pub save_password: bool,
    #[serde(default)]
    pub clear_password: bool,
}

fn default_ssh_port() -> u16 {
    22
}

fn default_keepalive() -> u32 {
    30
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostGroup {
    pub id: String,
    pub name: String,
    pub color: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostGroupInput {
    pub id: Option<String>,
    pub name: String,
    #[serde(default = "default_group_color")]
    pub color: String,
}

fn default_group_color() -> String {
    "#d4af63".to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub enum TunnelType {
    #[default]
    #[serde(rename = "L")]
    Local,
    #[serde(rename = "R")]
    Remote,
    #[serde(rename = "D")]
    Dynamic,
}

impl TunnelType {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Local => "L",
            Self::Remote => "R",
            Self::Dynamic => "D",
        }
    }

    pub fn from_db(raw: &str) -> Self {
        match raw.trim().to_ascii_uppercase().as_str() {
            "R" | "REMOTE" => Self::Remote,
            "D" | "DYNAMIC" | "SOCKS5" => Self::Dynamic,
            _ => Self::Local,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TunnelRule {
    pub id: String,
    pub name: String,
    pub host_id: String,
    pub group_id: Option<String>,
    #[serde(rename = "type")]
    pub tunnel_type: TunnelType,
    pub listen_host: String,
    pub listen_port: u16,
    pub dest_host: String,
    pub dest_port: u16,
    #[serde(default)]
    pub dest_server_id: String,
    #[serde(default = "default_true")]
    pub auto_reconnect: bool,
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub notes: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TunnelRuleInput {
    pub id: Option<String>,
    pub name: String,
    #[serde(default)]
    pub host_id: String,
    pub group_id: Option<String>,
    #[serde(rename = "type", default)]
    pub tunnel_type: TunnelType,
    #[serde(default = "default_listen_host")]
    pub listen_host: String,
    #[serde(default)]
    pub listen_port: u16,
    #[serde(default = "default_dest_host")]
    pub dest_host: String,
    #[serde(default)]
    pub dest_port: u16,
    #[serde(default)]
    pub dest_server_id: String,
    #[serde(default = "default_true")]
    pub auto_reconnect: bool,
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub notes: String,
}

fn default_listen_host() -> String {
    "127.0.0.1".to_string()
}

fn default_dest_host() -> String {
    "127.0.0.1".to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum TunnelRuntimeState {
    #[default]
    Stopped,
    Stopping,
    Starting,
    Running,
    Reconnecting,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TunnelStatusEvent {
    #[serde(default)]
    pub run_id: u64,
    #[serde(default)]
    pub revision: u64,
    #[serde(default)]
    pub shared: bool,
    pub tunnel_id: String,
    pub host_id: Option<String>,
    pub ssh_session_id: Option<String>,
    pub name: String,
    #[serde(rename = "type")]
    pub tunnel_type: TunnelType,
    pub listen_host: String,
    pub listen_port: u16,
    pub bound_port: u16,
    pub dest_host: String,
    pub dest_port: u16,
    #[serde(default)]
    pub ephemeral: bool,
    pub state: TunnelRuntimeState,
    pub message: Option<String>,
    pub reason: Option<String>,
    pub active_connections: u32,
    pub total_connections: u64,
    pub bytes_up: u64,
    pub bytes_down: u64,
    pub started_at_ms: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KnownHostEntry {
    pub host_key: String,
    pub algorithm: String,
    pub fingerprint: String,
    pub source: String,
    pub updated_at: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostTrustChallenge {
    pub session_id: String,
    pub address: String,
    pub port: u16,
    pub algorithm: String,
    pub fingerprint: String,
    pub previous_fingerprint: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrayPreferences {
    #[serde(default)]
    pub minimize_to_tray: bool,
    #[serde(default = "default_close_action")]
    pub close_action: String,
    #[serde(default = "default_tray_visibility")]
    pub tray_visibility: String,
}

fn default_true() -> bool {
    true
}

fn default_close_action() -> String {
    "quit".to_string()
}

fn default_tray_visibility() -> String {
    "when-minimized".to_string()
}

impl Default for TrayPreferences {
    fn default() -> Self {
        Self {
            minimize_to_tray: false,
            close_action: default_close_action(),
            tray_visibility: default_tray_visibility(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppPreferences {
    #[serde(default = "default_locale")]
    pub locale: String,
    #[serde(default)]
    pub high_contrast: bool,
    #[serde(default = "default_terminal_theme")]
    pub terminal_theme: String,
    #[serde(default = "default_font_size")]
    pub terminal_font_size: f32,
    #[serde(default = "default_line_height")]
    pub terminal_line_height: f32,
    #[serde(default = "default_frame_rate")]
    pub terminal_frame_rate: u16,
    #[serde(default = "default_true")]
    pub terminal_ligatures: bool,
    #[serde(default = "default_true")]
    pub terminal_gpu_rendering: bool,
    #[serde(default)]
    pub terminal_typography: TerminalTypography,
    #[serde(default)]
    pub panel_typography: serde_json::Map<String, serde_json::Value>,
    #[serde(default)]
    pub copy_on_select: bool,
    #[serde(default)]
    pub confirm_multiline_paste: bool,
    #[serde(default = "default_true")]
    pub terminal_link_sniffing: bool,
    #[serde(default = "default_keepalive")]
    pub ssh_keepalive_interval: u32,
    #[serde(default)]
    pub ssh_keepalive_override_host: bool,
    #[serde(default = "default_ssh_keepalive_max_count")]
    pub ssh_keepalive_max_count: u8,
    #[serde(default)]
    pub ssh_keepalive_max_duration_minutes: u32,
    #[serde(default)]
    pub ssh_keepalive_anti_idle_nul: bool,
    #[serde(default)]
    pub sftp_show_hidden: bool,
    #[serde(default)]
    pub sftp_speed_limit_bps: u64,
    #[serde(default = "default_sftp_concurrency")]
    pub sftp_concurrency: u8,
    #[serde(default = "default_true")]
    pub sftp_preserve_mtime: bool,
    #[serde(default)]
    pub sftp_dual_pane: bool,
    #[serde(default)]
    pub sftp_bookmarks: std::collections::BTreeMap<String, Vec<String>>,
    #[serde(default)]
    pub tray: TrayPreferences,
    #[serde(default = "default_true")]
    pub auto_check_updates: bool,
    #[serde(default)]
    pub skipped_update_version: String,
    #[serde(default = "default_true")]
    pub monitor_alerts_enabled: bool,
    #[serde(default)]
    pub monitor_alerts_notify: bool,
    #[serde(default = "default_monitor_alert_cooldown_secs")]
    pub monitor_alert_cooldown_secs: u32,
    #[serde(default = "default_monitor_alert_poll_secs")]
    pub monitor_alert_poll_secs: u32,
    #[serde(default)]
    pub monitor_alert_rules: Vec<MonitorAlertRule>,
}

/// One user-defined threshold rule evaluated against a server monitor snapshot.
/// An empty `host_id` means the rule applies to every connected host.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct MonitorAlertRule {
    pub id: String,
    pub host_id: String,
    pub metric: String,
    pub op: String,
    pub threshold: f64,
    pub enabled: bool,
    pub label: String,
}

impl Default for MonitorAlertRule {
    fn default() -> Self {
        Self {
            id: String::new(),
            host_id: String::new(),
            metric: "cpuPercent".to_string(),
            op: "gte".to_string(),
            threshold: 90.0,
            enabled: true,
            label: String::new(),
        }
    }
}

fn default_monitor_alert_cooldown_secs() -> u32 {
    300
}

fn default_monitor_alert_poll_secs() -> u32 {
    15
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct TerminalTypography {
    pub minimum_contrast: f32,
    pub colors_enabled: bool,
    pub colors: std::collections::BTreeMap<String, String>,
    #[serde(flatten)]
    pub font_settings: serde_json::Map<String, serde_json::Value>,
}

impl Default for TerminalTypography {
    fn default() -> Self {
        Self {
            minimum_contrast: 4.5,
            colors_enabled: false,
            colors: Default::default(),
            font_settings: Default::default(),
        }
    }
}

fn default_locale() -> String {
    "zh-CN".to_string()
}

fn default_terminal_theme() -> String {
    "orbit-vivid".to_string()
}

fn default_font_size() -> f32 {
    14.0
}

fn default_line_height() -> f32 {
    1.28
}

fn default_frame_rate() -> u16 {
    120
}

pub fn default_sftp_concurrency() -> u8 {
    4
}

pub fn default_ssh_keepalive_max_count() -> u8 {
    3
}

impl Default for AppPreferences {
    fn default() -> Self {
        Self {
            locale: default_locale(),
            high_contrast: false,
            terminal_theme: default_terminal_theme(),
            terminal_font_size: default_font_size(),
            terminal_line_height: default_line_height(),
            terminal_frame_rate: default_frame_rate(),
            terminal_ligatures: true,
            terminal_gpu_rendering: true,
            terminal_typography: TerminalTypography::default(),
            panel_typography: Default::default(),
            copy_on_select: false,
            confirm_multiline_paste: false,
            terminal_link_sniffing: true,
            ssh_keepalive_interval: default_keepalive(),
            ssh_keepalive_override_host: false,
            ssh_keepalive_max_count: default_ssh_keepalive_max_count(),
            ssh_keepalive_max_duration_minutes: 0,
            ssh_keepalive_anti_idle_nul: false,
            sftp_show_hidden: false,
            sftp_speed_limit_bps: 0,
            sftp_concurrency: default_sftp_concurrency(),
            sftp_preserve_mtime: true,
            sftp_dual_pane: false,
            sftp_bookmarks: Default::default(),
            tray: TrayPreferences::default(),
            auto_check_updates: true,
            skipped_update_version: String::new(),
            monitor_alerts_enabled: true,
            monitor_alerts_notify: false,
            monitor_alert_cooldown_secs: default_monitor_alert_cooldown_secs(),
            monitor_alert_poll_secs: default_monitor_alert_poll_secs(),
            monitor_alert_rules: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EncryptionStatus {
    pub available: bool,
    pub backend: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalShellProfile {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub badge: String,
    pub executable: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    pub cwd: Option<String>,
    pub platform: String,
    pub description: String,
    #[serde(default)]
    pub is_default: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BootstrapSnapshot {
    pub platform: String,
    pub hosts: Vec<Host>,
    pub groups: Vec<HostGroup>,
    pub known_hosts: Vec<KnownHostEntry>,
    pub preferences: AppPreferences,
    pub encryption: EncryptionStatus,
    pub agent_available: bool,
    pub legacy_db_detected: bool,
    #[serde(default)]
    pub local_shells: Vec<LocalShellProfile>,
    #[serde(default)]
    pub terminal_adapters: Vec<crate::terminal::TerminalAdapterProfile>,
    #[serde(default)]
    pub tunnels: Vec<TunnelRule>,
    #[serde(default)]
    pub tunnel_statuses: Vec<TunnelStatusEvent>,
    #[serde(default)]
    pub ssh_keys: Vec<SshKeyMeta>,
    #[serde(default)]
    pub snippets: Vec<Snippet>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionInfo {
    pub id: String,
    pub host_id: Option<String>,
    pub title: String,
    pub address: String,
    pub port: u16,
    pub username: String,
    pub mode: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SessionState {
    Connecting,
    Verifying,
    Authenticating,
    Running,
    Exited,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionStateEvent {
    pub session_id: String,
    pub state: SessionState,
    pub message: Option<String>,
    pub exit_code: Option<i32>,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SftpEntryKind {
    File,
    Directory,
    Symlink,
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpEntry {
    pub name: String,
    pub path: String,
    pub kind: SftpEntryKind,
    pub target_kind: Option<SftpEntryKind>,
    pub link_target: Option<String>,
    pub size: u64,
    pub mode: u32,
    pub permissions: String,
    pub mtime: i64,
    pub uid: u32,
    pub gid: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpFsInfo {
    pub total_bytes: u64,
    pub free_bytes: u64,
    pub avail_bytes: u64,
    pub used_bytes: u64,
    pub readonly: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpListResult {
    pub path: String,
    pub parent_path: String,
    pub entries: Vec<SftpEntry>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fs_info: Option<SftpFsInfo>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpFilePreview {
    pub path: String,
    pub name: String,
    pub size: u64,
    pub mtime: i64,
    pub mode: u32,
    pub permissions: String,
    pub kind: String,
    pub truncated: bool,
    pub tail_mode: bool,
    pub editable: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub content: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base64_bytes: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SftpTransferDirection {
    Upload,
    Download,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SftpTransferStatus {
    Queued,
    Running,
    Completed,
    Failed,
    Cancelled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SftpConflictDecision {
    Overwrite,
    Skip,
    Rename,
    Resume,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpProgressEvent {
    pub transfer_id: String,
    pub session_id: String,
    pub direction: SftpTransferDirection,
    pub name: String,
    pub local_path: String,
    pub remote_path: String,
    pub total_bytes: u64,
    pub transferred_bytes: u64,
    pub speed_bps: u64,
    pub status: SftpTransferStatus,
    pub error: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub eta_secs: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub batch_id: Option<String>,
    #[serde(default)]
    pub resumable: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpConflictPrompt {
    pub prompt_id: String,
    pub transfer_id: String,
    pub direction: SftpTransferDirection,
    pub name: String,
    pub target_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub batch_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_size: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_mtime: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_size: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub target_mtime: Option<i64>,
    #[serde(default)]
    pub can_resume: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum CoreEvent {
    FrameDirty {
        #[serde(rename = "sessionId")]
        session_id: String,
        generation: u64,
    },
    TerminalClipboard {
        #[serde(rename = "sessionId")]
        session_id: String,
        text: String,
    },
    TerminalCwd {
        #[serde(rename = "sessionId")]
        session_id: String,
        cwd: String,
    },
    SessionState(SessionStateEvent),
    HostTrust(HostTrustChallenge),
    SftpProgress(SftpProgressEvent),
    SftpConflict(SftpConflictPrompt),
    TunnelStatus { status: TunnelStatusEvent },
    SyncStatus {
        status: serde_json::Value,
    },
    SyncDataChanged,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LegacyImportResult {
    pub imported_hosts: usize,
    pub skipped_hosts: usize,
    pub imported_groups: usize,
}

#[derive(Debug, Clone)]
pub struct SyncAccountRow {
    pub server_url: String,
    pub allow_insecure_http: bool,
    pub email: String,
    pub remember_email: bool,
    pub keep_signed_in: bool,
    pub auto_sync: bool,
    pub write_mode: String,
    pub device_id: String,
    pub device_name: String,
    pub vault_id: Option<String>,
    pub key_version: u32,
    pub sync_passwords: bool,
    pub sync_private_keys: bool,
    pub last_revision: Option<String>,
    pub last_etag: Option<String>,
    pub last_sync_at: Option<String>,
    pub pending_changes: bool,
    pub read_only_remote_schema: bool,
    pub remote_schema_version: Option<u32>,
    pub encrypted_refresh_token: Option<Vec<u8>>,
    pub encrypted_vault_key: Option<Vec<u8>>,
    pub base_doc_cipher: Option<Vec<u8>>,
    pub doc_extra_json: Option<String>,
    pub preserved_tunnels_json: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct SyncAccountPatch {
    pub server_url: Option<String>,
    pub allow_insecure_http: Option<bool>,
    pub email: Option<String>,
    pub remember_email: Option<bool>,
    pub keep_signed_in: Option<bool>,
    pub auto_sync: Option<bool>,
    pub write_mode: Option<String>,
    pub device_id: Option<String>,
    pub device_name: Option<String>,
    pub vault_id: Option<Option<String>>,
    pub key_version: Option<u32>,
    pub sync_passwords: Option<bool>,
    pub sync_private_keys: Option<bool>,
    pub pending_changes: Option<bool>,
    pub encrypted_refresh_token: Option<Option<Vec<u8>>>,
    pub encrypted_vault_key: Option<Option<Vec<u8>>>,
    pub reset_sync_cursor: bool,
}

#[derive(Debug, Clone, Default)]
pub struct HostSyncExtrasRow {
    pub host_id: String,
    pub raw_auth_type: Option<String>,
    pub server_extra_json: Option<String>,
    pub profile_extra_json: Option<String>,
    pub secrets_json: Option<String>,
}

#[derive(Debug, Clone)]
pub struct SyncCommitHostRow {
    pub host: Host,
    pub extras: HostSyncExtrasRow,
    pub plaintext_password: Option<String>,
    pub password_touched: bool,
}

#[derive(Debug, Clone)]
pub struct SyncCommitGroupRow {
    pub group: HostGroup,
    pub unknown_extra_json: Option<String>,
}

#[derive(Debug, Clone, Default)]
pub struct TunnelSyncExtrasRow {
    pub tunnel_id: String,
    pub raw_tunnel_type: Option<String>,
    pub unknown_extra_json: Option<String>,
}

#[derive(Debug, Clone)]
pub struct SyncCommitTunnelRow {
    pub tunnel: TunnelRule,
    pub raw_tunnel_type: Option<String>,
    pub unknown_extra_json: Option<String>,
}

#[derive(Debug, Clone)]
pub struct SyncCommitFingerprint {
    pub host_key: String,
    pub fingerprint: String,
}

#[derive(Debug, Clone)]
pub struct SyncCommitPayload {
    pub hosts: Vec<SyncCommitHostRow>,
    pub deleted_host_ids: Vec<String>,
    pub groups: Vec<SyncCommitGroupRow>,
    pub tunnels: Vec<SyncCommitTunnelRow>,
    pub deleted_tunnel_ids: Vec<String>,
    pub fingerprints: Vec<SyncCommitFingerprint>,
    pub sync_passwords: bool,
    pub sync_private_keys: bool,
    pub revision: Option<String>,
    pub etag: Option<String>,
    pub base_doc_json: Option<String>,
    pub doc_extra_json: Option<String>,
    pub preserved_tunnels_json: Option<String>,
}
