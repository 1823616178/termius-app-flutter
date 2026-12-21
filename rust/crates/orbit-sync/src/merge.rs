use std::collections::{BTreeMap, BTreeSet, HashMap};

use orbit_core::models::{AuthKind, Host, HostGroup};
use serde_json::{Map, Value};
use uuid::Uuid;

use crate::models::{
    SyncConflict, SyncDocument, SyncError, WireGroup, WirePreferences, WireServer,
    WireServerProfile, WireServerSecrets, WireTunnel, MAX_PRIVATE_KEY_BYTES, MAX_SYNC_GROUPS,
    MAX_SYNC_HOSTS, MAX_SYNC_TUNNELS, SYNC_MIN_SCHEMA_VERSION, SYNC_SCHEMA_VERSION,
};

#[derive(Debug, Clone, Default)]
pub struct HostSyncExtras {
    pub raw_auth_type: Option<String>,
    pub server_extra: Map<String, Value>,
    pub profile_extra: Map<String, Value>,
    pub secrets: WireServerSecrets,
}

#[derive(Debug, Clone)]
pub struct LocalSyncSource {
    pub hosts: Vec<Host>,
    pub host_extras: HashMap<String, HostSyncExtras>,
    pub plaintext_passwords: HashMap<String, String>,
    pub known_fingerprints: HashMap<String, String>,
    pub groups: Vec<HostGroup>,
    pub group_extras: HashMap<String, Map<String, Value>>,
    pub preserved_tunnels: Vec<WireTunnel>,
    pub sync_passwords: bool,
    pub sync_private_keys: bool,
    pub doc_extra: Map<String, Value>,
}

#[derive(Debug, Clone)]
pub struct LocalMergedHost {
    pub host: Host,
    pub sync_extras: HostSyncExtras,
    pub plaintext_password: Option<String>,
    pub password_touched: bool,
}

#[derive(Debug, Clone)]
pub struct LocalMergedGroup {
    pub group: HostGroup,
    pub unknown_extra: Map<String, Value>,
}

#[derive(Debug, Clone)]
pub struct RemoteHostFingerprint {
    pub address: String,
    pub port: u16,
    pub fingerprint: String,
}

#[derive(Debug, Clone)]
pub struct MergeResult {
    pub merged: SyncDocument,
    pub conflicts: Vec<SyncConflict>,
    pub needs_upload: bool,
    pub local_host_updates: Vec<LocalMergedHost>,
    pub deleted_host_ids: Vec<String>,
    pub local_groups: Vec<LocalMergedGroup>,
    pub preserved_tunnels: Vec<WireTunnel>,
    pub deleted_tunnel_ids: Vec<String>,
    pub next_sync_passwords: bool,
    pub next_sync_private_keys: bool,
    pub remote_host_fingerprints: Vec<RemoteHostFingerprint>,
}

fn canonical_json<T: serde::Serialize>(value: &T) -> String {
    match serde_json::to_value(value) {
        Ok(v) => serde_json::to_string(&sort_value(v)).unwrap_or_default(),
        Err(_) => String::new(),
    }
}

fn sort_value(v: Value) -> Value {
    match v {
        Value::Array(arr) => Value::Array(arr.into_iter().map(sort_value).collect()),
        Value::Object(map) => {
            let mut sorted: Vec<(String, Value)> = map.into_iter().collect();
            sorted.sort_by(|a, b| a.0.cmp(&b.0));
            let mut out = Map::new();
            for (k, val) in sorted {
                out.insert(k, sort_value(val));
            }
            Value::Object(out)
        }
        other => other,
    }
}

pub fn canonical_equals<T: serde::Serialize>(a: &T, b: &T) -> bool {
    canonical_json(a) == canonical_json(b)
}

pub fn documents_logically_equal(a: &SyncDocument, b: &SyncDocument) -> bool {
    let mut ca = a.clone();
    let mut cb = b.clone();
    ca.updated_at.clear();
    cb.updated_at.clear();
    ca.servers.sort_by(|x, y| x.profile.id.cmp(&y.profile.id));
    cb.servers.sort_by(|x, y| x.profile.id.cmp(&y.profile.id));
    ca.groups.sort_by(|x, y| x.id.cmp(&y.id));
    cb.groups.sort_by(|x, y| x.id.cmp(&y.id));
    ca.tunnels.sort_by(|x, y| x.id.cmp(&y.id));
    cb.tunnels.sort_by(|x, y| x.id.cmp(&y.id));
    canonical_equals(&ca, &cb)
}

pub fn normalize_wire_tunnel_type(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "r" | "remote" => "remote".to_string(),
        "d" | "dynamic" | "socks5" => "dynamic".to_string(),
        "relay" => "relay".to_string(),
        _ => "local".to_string(),
    }
}

fn normalize_wire_auth_type(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "password" => "password".to_string(),
        "agent" => "agent".to_string(),
        "key" => "key".to_string(),
        _ => "password".to_string(),
    }
}

pub fn validate_sync_document(doc: &SyncDocument) -> Result<(), SyncError> {
    if !(SYNC_MIN_SCHEMA_VERSION..=SYNC_SCHEMA_VERSION).contains(&doc.schema_version) {
        return Err(SyncError::Validation(format!(
            "不支持的同步文档版本 v{}",
            doc.schema_version
        )));
    }
    if doc.servers.len() > MAX_SYNC_HOSTS {
        return Err(SyncError::Validation(format!(
            "同步主机数量 {} 超出上限 {MAX_SYNC_HOSTS}",
            doc.servers.len()
        )));
    }
    if doc.tunnels.len() > MAX_SYNC_TUNNELS {
        return Err(SyncError::Validation(format!(
            "同步隧道数量 {} 超出上限 {MAX_SYNC_TUNNELS}",
            doc.tunnels.len()
        )));
    }
    if doc.groups.len() > MAX_SYNC_GROUPS {
        return Err(SyncError::Validation(format!(
            "同步分组数量 {} 超出上限 {MAX_SYNC_GROUPS}",
            doc.groups.len()
        )));
    }

    let mut group_ids = BTreeSet::new();
    for g in &doc.groups {
        if g.id.trim().is_empty() {
            return Err(SyncError::Validation("同步分组缺少有效的 id".into()));
        }
        if !group_ids.insert(g.id.as_str()) {
            return Err(SyncError::Validation(format!("同步分组 id 重复：{}", g.id)));
        }
        if g.name.trim().is_empty() {
            return Err(SyncError::Validation(format!(
                "同步分组 {} 名称不能为空",
                g.id
            )));
        }
        if !is_hex_color(&g.color) {
            return Err(SyncError::Validation(format!(
                "同步分组 {} 颜色格式无效：{}",
                g.name, g.color
            )));
        }
    }

    let mut server_ids = BTreeSet::new();
    for s in &doc.servers {
        let p = &s.profile;
        if p.id.trim().is_empty() {
            return Err(SyncError::Validation("同步主机缺少有效的 id".into()));
        }
        if !server_ids.insert(p.id.as_str()) {
            return Err(SyncError::Validation(format!("同步主机 id 重复：{}", p.id)));
        }
        if p.name.trim().is_empty() || p.host.trim().is_empty() || p.username.trim().is_empty() {
            return Err(SyncError::Validation(format!(
                "同步主机 {} 缺少必填连接字段",
                p.id
            )));
        }
        if p.port == 0 {
            return Err(SyncError::Validation(format!(
                "同步主机 {} 端口无效",
                p.name
            )));
        }
        if p.keepalive > 3600 {
            return Err(SyncError::Validation(format!(
                "同步主机 {} 保活间隔超出 0~3600 范围",
                p.name
            )));
        }
        if !matches!(p.auth_type.as_str(), "password" | "key" | "agent") {
            return Err(SyncError::Validation(format!(
                "同步主机 {} 认证方式无效：{}",
                p.name, p.auth_type
            )));
        }
        if doc.schema_version >= 2 {
            if let Some(gid) = p.group_id.as_deref() {
                if !group_ids.contains(gid) {
                    return Err(SyncError::Validation(format!(
                        "同步主机 {} 引用了不存在的分组 {gid}",
                        p.name
                    )));
                }
            }
        }
        if let Some(pk) = s.secrets.as_ref().and_then(|m| m.get("privateKey")) {
            if pk.len() > MAX_PRIVATE_KEY_BYTES {
                return Err(SyncError::Validation(format!(
                    "主机 {} 的私钥体积超过 256 KiB 限制",
                    p.name
                )));
            }
        }
    }

    let mut tunnel_ids = BTreeSet::new();
    for t in &doc.tunnels {
        if t.id.trim().is_empty() {
            return Err(SyncError::Validation("同步隧道缺少有效的 id".into()));
        }
        if !tunnel_ids.insert(t.id.as_str()) {
            return Err(SyncError::Validation(format!("同步隧道 id 重复：{}", t.id)));
        }
        if !server_ids.contains(t.server_id.as_str()) {
            return Err(SyncError::Validation(format!(
                "同步隧道 {} 引用了不存在的主机 {}",
                t.name, t.server_id
            )));
        }
        if let Some(gid) = t.group_id.as_deref() {
            if !group_ids.contains(gid) {
                return Err(SyncError::Validation(format!(
                    "同步隧道 {} 引用了不存在的分组 {gid}",
                    t.name
                )));
            }
        }
        if !matches!(t.tunnel_type.as_str(), "local" | "remote" | "dynamic" | "relay") {
            return Err(SyncError::Validation(format!(
                "同步隧道 {} 类型无效：{}",
                t.name, t.tunnel_type
            )));
        }
        if t.tunnel_type == "relay" && !server_ids.contains(t.dest_server_id.as_str()) {
            return Err(SyncError::Validation(format!(
                "中继隧道 {} 引用了不存在的目标主机 {}",
                t.name, t.dest_server_id
            )));
        }
    }

    Ok(())
}

fn strip_keys(map: &Map<String, Value>, skip: &[&str]) -> Map<String, Value> {
    let mut out = Map::new();
    for (k, v) in map {
        if !skip.contains(&k.as_str()) {
            out.insert(k.clone(), v.clone());
        }
    }
    out
}

fn merge_extra_maps(remote: &Map<String, Value>, local: &Map<String, Value>) -> Map<String, Value> {
    let mut out = remote.clone();
    for (k, v) in local {
        out.insert(k.clone(), v.clone());
    }
    out
}

fn sanitize_secrets(raw: WireServerSecrets) -> Option<WireServerSecrets> {
    let mut out = WireServerSecrets::new();
    for (k, v) in raw {
        if !v.is_empty() {
            out.insert(k, v);
        }
    }
    if out.is_empty() {
        None
    } else {
        Some(out)
    }
}

pub fn strip_password_from_secrets(secrets: Option<&WireServerSecrets>) -> Option<WireServerSecrets> {
    let s = secrets?;
    let mut next = s.clone();
    next.remove("password");
    next.remove("passphrase");
    sanitize_secrets(next)
}

pub fn build_local_wire_document(
    source: &LocalSyncSource,
    updated_at: &str,
) -> Result<SyncDocument, SyncError> {
    if source.hosts.len() > MAX_SYNC_HOSTS {
        return Err(SyncError::Validation(format!(
            "同步主机数量 {} 超出上限 {MAX_SYNC_HOSTS}",
            source.hosts.len()
        )));
    }

    let mut sorted_groups = source.groups.clone();
    sorted_groups.sort_by(|a, b| a.id.cmp(&b.id));
    let mut groups: Vec<WireGroup> = sorted_groups
        .into_iter()
        .map(|g| {
            let extra = source.group_extras.get(&g.id).cloned().unwrap_or_default();
            let color = if is_hex_color(g.color.trim()) {
                g.color.trim().to_string()
            } else {
                "#d4af63".to_string()
            };
            WireGroup {
                id: g.id,
                name: g.name,
                color,
                extra,
            }
        })
        .collect();

    let mut group_ids: BTreeSet<String> = groups.iter().map(|g| g.id.clone()).collect();
    let mut group_id_by_name: HashMap<String, String> = groups
        .iter()
        .map(|g| (g.name.trim().to_string(), g.id.clone()))
        .collect();

    let mut sorted_hosts = source.hosts.clone();
    sorted_hosts.sort_by(|a, b| a.id.cmp(&b.id));

    let mut servers = Vec::with_capacity(sorted_hosts.len());
    for host in &sorted_hosts {
        let extras = source.host_extras.get(&host.id);
        let mut profile_extra = extras.map(|e| e.profile_extra.clone()).unwrap_or_default();
        profile_extra.remove("groupId");
        let server_extra = extras.map(|e| e.server_extra.clone()).unwrap_or_default();

        let fp = source
            .known_fingerprints
            .get(&format!("{}:{}", host.address, host.port))
            .cloned()
            .or_else(|| {
                profile_extra
                    .get("hostFingerprint")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
            })
            .unwrap_or_default();
        profile_extra.remove("hostFingerprint");

        let auth_type = if host.auth == AuthKind::Password {
            "password".to_string()
        } else if host.auth == AuthKind::Key {
            "key".to_string()
        } else {
            extras
                .and_then(|e| e.raw_auth_type.as_deref())
                .filter(|s| matches!(*s, "key" | "agent"))
                .map(ToString::to_string)
                .unwrap_or_else(|| "agent".to_string())
        };

        let resolved_group_id = if let Some(gid) = host
            .group_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && group_ids.contains(*s))
        {
            Some(gid.to_string())
        } else {
            let trimmed_name = host.group.trim();
            if trimmed_name.is_empty() {
                None
            } else if let Some(existing_id) = group_id_by_name.get(trimmed_name) {
                Some(existing_id.clone())
            } else {
                let new_id = Uuid::new_v4().to_string();
                groups.push(WireGroup {
                    id: new_id.clone(),
                    name: trimmed_name.to_string(),
                    color: "#d4af63".to_string(),
                    extra: Map::new(),
                });
                group_ids.insert(new_id.clone());
                group_id_by_name.insert(trimmed_name.to_string(), new_id.clone());
                Some(new_id)
            }
        };

        let mut next_secrets = extras.map(|e| e.secrets.clone()).unwrap_or_default();
        if source.sync_passwords {
            if let Some(plain_pw) = source.plaintext_passwords.get(&host.id).filter(|p| !p.is_empty())
            {
                next_secrets.insert("password".to_string(), plain_pw.clone());
            } else {
                next_secrets.remove("password");
            }
        } else {
            next_secrets.remove("password");
            next_secrets.remove("passphrase");
        }
        if let Some(pk) = next_secrets.get("privateKey") {
            if pk.len() > MAX_PRIVATE_KEY_BYTES {
                return Err(SyncError::Validation(format!(
                    "主机 {} 的私钥体积超过 256 KiB 限制",
                    host.name
                )));
            }
        }

        servers.push(WireServer {
            profile: WireServerProfile {
                id: host.id.clone(),
                name: host.name.clone(),
                host: host.address.clone(),
                port: host.port,
                username: host.username.clone(),
                auth_type,
                host_fingerprint: fp,
                keepalive: host.keepalive,
                group_id: resolved_group_id,
                extra: profile_extra,
            },
            secrets: sanitize_secrets(next_secrets),
            extra: server_extra,
        });
    }

    groups.sort_by(|a, b| a.id.cmp(&b.id));
    let server_ids: BTreeSet<&str> = servers.iter().map(|s| s.profile.id.as_str()).collect();

    let mut tunnels: Vec<WireTunnel> = source
        .preserved_tunnels
        .iter()
        .cloned()
        .filter_map(|mut t| {
            t.tunnel_type = normalize_wire_tunnel_type(&t.tunnel_type);
            if !server_ids.contains(t.server_id.as_str()) {
                return None;
            }
            if t.tunnel_type == "relay" && !server_ids.contains(t.dest_server_id.as_str()) {
                return None;
            }
            if let Some(ref gid) = t.group_id {
                if !group_ids.contains(gid) {
                    t.group_id = None;
                }
            }
            Some(t)
        })
        .collect();
    tunnels.sort_by(|a, b| a.id.cmp(&b.id));

    let doc = SyncDocument {
        schema_version: SYNC_SCHEMA_VERSION,
        updated_at: updated_at.to_string(),
        preferences: WirePreferences {
            sync_passwords: source.sync_passwords,
            sync_private_keys: source.sync_private_keys,
            extra: Map::new(),
        },
        servers,
        tunnels,
        groups,
        extra: source.doc_extra.clone(),
    };
    validate_sync_document(&doc)?;
    Ok(doc)
}

pub fn normalize_remote_document(raw: &Map<String, Value>, fallback_now: &str) -> SyncDocument {
    let raw_schema_version = raw
        .get("schemaVersion")
        .and_then(Value::as_u64)
        .and_then(|v| u32::try_from(v).ok())
        .filter(|&v| v >= SYNC_MIN_SCHEMA_VERSION)
        .unwrap_or(SYNC_MIN_SCHEMA_VERSION);

    let raw_prefs = raw
        .get("preferences")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    let preferences = WirePreferences {
        sync_passwords: raw_prefs
            .get("syncPasswords")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        sync_private_keys: raw_prefs
            .get("syncPrivateKeys")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        extra: strip_keys(&raw_prefs, &["syncPasswords", "syncPrivateKeys"]),
    };

    let mut servers = Vec::new();
    if let Some(arr) = raw.get("servers").and_then(Value::as_array) {
        for item in arr {
            let Some(obj) = item.as_object() else {
                continue;
            };
            let raw_profile = obj
                .get("profile")
                .and_then(Value::as_object)
                .unwrap_or(obj);
            let id = raw_profile
                .get("id")
                .or_else(|| obj.get("id"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let host = raw_profile
                .get("host")
                .or_else(|| raw_profile.get("address"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            if id.is_empty() || host.is_empty() {
                continue;
            }
            let name: String = raw_profile
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("未命名主机")
                .chars()
                .take(80)
                .collect();
            let port = raw_profile
                .get("port")
                .and_then(Value::as_u64)
                .filter(|&p| (1..=65535).contains(&p))
                .map(|p| p as u16)
                .unwrap_or(22);
            let keepalive = raw_profile
                .get("keepalive")
                .and_then(Value::as_u64)
                .filter(|&k| k <= 3600)
                .map(|k| k as u32)
                .unwrap_or(30);
            let username = raw_profile
                .get("username")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("root")
                .to_string();
            let auth_type = normalize_wire_auth_type(
                raw_profile
                    .get("authType")
                    .and_then(Value::as_str)
                    .unwrap_or("password"),
            );
            let host_fingerprint = raw_profile
                .get("hostFingerprint")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            // v1 documents do not carry host groupId -> normalize in-memory to None (null).
            let group_id = if raw_schema_version >= 2 {
                raw_profile
                    .get("groupId")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
            } else {
                None
            };

            let profile_extra = strip_keys(
                raw_profile,
                &[
                    "id",
                    "name",
                    "host",
                    "port",
                    "username",
                    "authType",
                    "hostFingerprint",
                    "keepalive",
                    "groupId",
                ],
            );
            let server_extra = strip_keys(
                obj,
                &[
                    "id",
                    "profile",
                    "secrets",
                    "password",
                    "privateKey",
                    "keyPassphrase",
                ],
            );

            let mut raw_secrets = WireServerSecrets::new();
            if let Some(sec_obj) = obj.get("secrets").and_then(Value::as_object) {
                for (k, v) in sec_obj {
                    if let Some(s) = v.as_str().filter(|s| !s.is_empty()) {
                        raw_secrets.insert(k.clone(), s.to_string());
                    }
                }
            }
            // Legacy flat secret fields compatibility
            if !raw_secrets.contains_key("password") {
                if let Some(pw) = obj.get("password").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    raw_secrets.insert("password".to_string(), pw.to_string());
                }
            }
            if !raw_secrets.contains_key("privateKey") {
                if let Some(pk) = obj.get("privateKey").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    raw_secrets.insert("privateKey".to_string(), pk.to_string());
                }
            }
            if !raw_secrets.contains_key("passphrase") {
                if let Some(pp) = obj.get("keyPassphrase").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                    raw_secrets.insert("passphrase".to_string(), pp.to_string());
                }
            }

            servers.push(WireServer {
                profile: WireServerProfile {
                    id,
                    name,
                    host,
                    port,
                    username,
                    auth_type,
                    host_fingerprint,
                    keepalive,
                    group_id,
                    extra: profile_extra,
                },
                secrets: sanitize_secrets(raw_secrets),
                extra: server_extra,
            });
        }
    }

    let mut groups = Vec::new();
    if let Some(arr) = raw.get("groups").and_then(Value::as_array) {
        for item in arr {
            let Some(obj) = item.as_object() else {
                continue;
            };
            let id = obj.get("id").and_then(Value::as_str).unwrap_or("").to_string();
            if id.is_empty() {
                continue;
            }
            let name: String = obj
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("默认分组")
                .chars()
                .take(60)
                .collect();
            let color = obj
                .get("color")
                .and_then(Value::as_str)
                .filter(|c| is_hex_color(c))
                .unwrap_or("#3B82F6")
                .to_string();
            groups.push(WireGroup {
                id,
                name,
                color,
                extra: strip_keys(obj, &["id", "name", "color"]),
            });
        }
    }

    let mut tunnels = Vec::new();
    if let Some(arr) = raw.get("tunnels").and_then(Value::as_array) {
        for item in arr {
            let Some(obj) = item.as_object() else {
                continue;
            };
            let id = obj.get("id").and_then(Value::as_str).unwrap_or("").to_string();
            if id.is_empty() {
                continue;
            }
            let name: String = obj
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("未命名隧道")
                .chars()
                .take(80)
                .collect();
            tunnels.push(WireTunnel {
                id,
                name,
                server_id: obj
                    .get("serverId")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                group_id: obj
                    .get("groupId")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string),
                tunnel_type: normalize_wire_tunnel_type(
                    obj.get("type").and_then(Value::as_str).unwrap_or("local"),
                ),
                listen_host: obj
                    .get("listenHost")
                    .and_then(Value::as_str)
                    .unwrap_or("127.0.0.1")
                    .to_string(),
                listen_port: obj.get("listenPort").and_then(Value::as_i64).unwrap_or(0),
                dest_host: obj
                    .get("destHost")
                    .and_then(Value::as_str)
                    .unwrap_or("127.0.0.1")
                    .to_string(),
                dest_port: obj.get("destPort").and_then(Value::as_i64).unwrap_or(0),
                dest_server_id: obj
                    .get("destServerId")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                auto_reconnect: obj
                    .get("autoReconnect")
                    .and_then(Value::as_bool)
                    .unwrap_or(true),
                enabled: obj.get("enabled").and_then(Value::as_bool).unwrap_or(false),
                extra: strip_keys(
                    obj,
                    &[
                        "id",
                        "name",
                        "serverId",
                        "groupId",
                        "type",
                        "listenHost",
                        "listenPort",
                        "destHost",
                        "destPort",
                        "destServerId",
                        "autoReconnect",
                        "enabled",
                    ],
                ),
            });
        }
    }

    let updated_at = raw
        .get("updatedAt")
        .and_then(Value::as_str)
        .unwrap_or(fallback_now)
        .to_string();

    SyncDocument {
        schema_version: raw_schema_version,
        updated_at,
        preferences,
        servers,
        tunnels,
        groups,
        extra: strip_keys(
            raw,
            &[
                "schemaVersion",
                "updatedAt",
                "preferences",
                "servers",
                "tunnels",
                "groups",
            ],
        ),
    }
}

fn is_hex_color(s: &str) -> bool {
    let bytes = s.as_bytes();
    bytes.len() == 7 && bytes[0] == b'#' && bytes[1..].iter().all(|b| b.is_ascii_hexdigit())
}

fn mask_display(val: &str, is_secret: bool) -> String {
    if is_secret {
        if val.is_empty() {
            "（未设置）".to_string()
        } else {
            format!("已设置（••••••，{} 位）", val.chars().count())
        }
    } else if val.is_empty() {
        "（空）".to_string()
    } else {
        val.to_string()
    }
}

struct FieldMergeCtx<'a> {
    entity_type: &'a str,
    entity_id: &'a str,
    entity_name: &'a str,
    has_base: bool,
    conflicts: &'a mut Vec<SyncConflict>,
    resolutions: &'a HashMap<String, String>,
}

fn merge_field<T, F>(
    ctx: &mut FieldMergeCtx<'_>,
    field: &str,
    field_label: &str,
    base_val: Option<&T>,
    local_val: T,
    remote_val: T,
    is_secret: bool,
    to_display: F,
) -> T
where
    T: PartialEq + Clone,
    F: Fn(&T) -> String,
{
    if local_val == remote_val {
        return local_val;
    }
    let conflict_id = format!("{}:{}:{field}", ctx.entity_type, ctx.entity_id);
    if !ctx.has_base {
        if let Some(choice) = ctx.resolutions.get(&conflict_id) {
            return if choice == "remote" {
                remote_val
            } else {
                local_val
            };
        }
        ctx.conflicts.push(SyncConflict {
            id: conflict_id,
            entity_type: ctx.entity_type.to_string(),
            entity_id: ctx.entity_id.to_string(),
            entity_name: ctx.entity_name.to_string(),
            field: field.to_string(),
            field_label: field_label.to_string(),
            is_secret,
            local_display: mask_display(&to_display(&local_val), is_secret),
            remote_display: mask_display(&to_display(&remote_val), is_secret),
        });
        return local_val;
    }

    let local_changed = base_val.map(|b| b != &local_val).unwrap_or(true);
    let remote_changed = base_val.map(|b| b != &remote_val).unwrap_or(true);
    if local_changed && !remote_changed {
        return local_val;
    }
    if !local_changed && remote_changed {
        return remote_val;
    }
    if !local_changed && !remote_changed {
        return local_val;
    }

    if let Some(choice) = ctx.resolutions.get(&conflict_id) {
        return if choice == "remote" {
            remote_val
        } else {
            local_val
        };
    }

    ctx.conflicts.push(SyncConflict {
        id: conflict_id,
        entity_type: ctx.entity_type.to_string(),
        entity_id: ctx.entity_id.to_string(),
        entity_name: ctx.entity_name.to_string(),
        field: field.to_string(),
        field_label: field_label.to_string(),
        is_secret,
        local_display: mask_display(&to_display(&local_val), is_secret),
        remote_display: mask_display(&to_display(&remote_val), is_secret),
    });
    local_val
}

fn format_group_display(group_id: Option<&str>, group_names: &HashMap<String, String>) -> String {
    match group_id.map(str::trim).filter(|s| !s.is_empty()) {
        None => "未分组".to_string(),
        Some(gid) => group_names
            .get(gid)
            .cloned()
            .unwrap_or_else(|| gid.to_string()),
    }
}

fn merge_server(
    base: Option<&WireServer>,
    local: &WireServer,
    remote: &WireServer,
    has_base: bool,
    group_names: &HashMap<String, String>,
    conflicts: &mut Vec<SyncConflict>,
    resolutions: &HashMap<String, String>,
) -> WireServer {
    let entity_name = if !local.profile.name.is_empty() {
        local.profile.name.as_str()
    } else {
        remote.profile.name.as_str()
    };
    let mut ctx = FieldMergeCtx {
        entity_type: "server",
        entity_id: &local.profile.id,
        entity_name,
        has_base,
        conflicts,
        resolutions,
    };

    let get_sec = |s: Option<&WireServer>, k: &str| -> String {
        s.and_then(|srv| srv.secrets.as_ref())
            .and_then(|m| m.get(k))
            .cloned()
            .unwrap_or_default()
    };

    let base_pw = get_sec(base, "password");
    let merged_pw = merge_field(
        &mut ctx,
        "password",
        "SSH 密码",
        base.map(|_| &base_pw),
        get_sec(Some(local), "password"),
        get_sec(Some(remote), "password"),
        true,
        |v| v.clone(),
    );

    let base_pp = get_sec(base, "passphrase");
    let merged_pp = merge_field(
        &mut ctx,
        "keyPassphrase",
        "私钥口令",
        base.map(|_| &base_pp),
        get_sec(Some(local), "passphrase"),
        get_sec(Some(remote), "passphrase"),
        true,
        |v| v.clone(),
    );

    let base_pk = get_sec(base, "privateKey");
    let local_pk = get_sec(Some(local), "privateKey");
    let remote_pk = get_sec(Some(remote), "privateKey");
    let merged_pk = merge_field(
        &mut ctx,
        "privateKey",
        "远端私钥字段",
        base.map(|_| &base_pk),
        local_pk,
        remote_pk.clone(),
        true,
        |v| v.clone(),
    );

    let secret_src = if !merged_pk.is_empty() && merged_pk == remote_pk {
        remote.secrets.as_ref()
    } else {
        local.secrets.as_ref()
    };

    let mut next_secrets = WireServerSecrets::new();
    if let Some(rs) = remote.secrets.as_ref() {
        for (k, v) in rs {
            if !matches!(
                k.as_str(),
                "password"
                    | "passphrase"
                    | "privateKey"
                    | "privateKeyEncoding"
                    | "privateKeyFormat"
                    | "privateKeyFingerprint"
            ) {
                next_secrets.insert(k.clone(), v.clone());
            }
        }
    }
    if let Some(ls) = local.secrets.as_ref() {
        for (k, v) in ls {
            if !matches!(
                k.as_str(),
                "password"
                    | "passphrase"
                    | "privateKey"
                    | "privateKeyEncoding"
                    | "privateKeyFormat"
                    | "privateKeyFingerprint"
            ) {
                next_secrets.insert(k.clone(), v.clone());
            }
        }
    }
    if !merged_pk.is_empty() {
        if let Some(src) = secret_src {
            for k in [
                "privateKeyEncoding",
                "privateKeyFormat",
                "privateKeyFingerprint",
            ] {
                if let Some(v) = src.get(k) {
                    next_secrets.insert(k.to_string(), v.clone());
                }
            }
        }
    }
    if !merged_pw.is_empty() {
        next_secrets.insert("password".to_string(), merged_pw);
    }
    if !merged_pp.is_empty() {
        next_secrets.insert("passphrase".to_string(), merged_pp);
    }
    if !merged_pk.is_empty() {
        next_secrets.insert("privateKey".to_string(), merged_pk);
    }

    let profile = WireServerProfile {
        id: local.profile.id.clone(),
        name: merge_field(
            &mut ctx,
            "profile.name",
            "主机名称",
            base.map(|b| &b.profile.name),
            local.profile.name.clone(),
            remote.profile.name.clone(),
            false,
            |v| v.clone(),
        ),
        host: merge_field(
            &mut ctx,
            "profile.host",
            "服务器地址",
            base.map(|b| &b.profile.host),
            local.profile.host.clone(),
            remote.profile.host.clone(),
            false,
            |v| v.clone(),
        ),
        port: merge_field(
            &mut ctx,
            "profile.port",
            "端口",
            base.map(|b| &b.profile.port),
            local.profile.port,
            remote.profile.port,
            false,
            |v| v.to_string(),
        ),
        username: merge_field(
            &mut ctx,
            "profile.username",
            "用户名",
            base.map(|b| &b.profile.username),
            local.profile.username.clone(),
            remote.profile.username.clone(),
            false,
            |v| v.clone(),
        ),
        auth_type: merge_field(
            &mut ctx,
            "profile.authType",
            "认证方式",
            base.map(|b| &b.profile.auth_type),
            local.profile.auth_type.clone(),
            remote.profile.auth_type.clone(),
            false,
            |v| v.clone(),
        ),
        host_fingerprint: merge_field(
            &mut ctx,
            "profile.hostFingerprint",
            "主机指纹",
            base.map(|b| &b.profile.host_fingerprint),
            local.profile.host_fingerprint.clone(),
            remote.profile.host_fingerprint.clone(),
            false,
            |v| v.clone(),
        ),
        keepalive: merge_field(
            &mut ctx,
            "profile.keepalive",
            "保活间隔(秒)",
            base.map(|b| &b.profile.keepalive),
            local.profile.keepalive,
            remote.profile.keepalive,
            false,
            |v| v.to_string(),
        ),
        group_id: merge_field(
            &mut ctx,
            "groupId",
            "所属分组",
            base.map(|b| &b.profile.group_id),
            local.profile.group_id.clone(),
            remote.profile.group_id.clone(),
            false,
            |v| format_group_display(v.as_deref(), group_names),
        ),
        extra: merge_extra_maps(&remote.profile.extra, &local.profile.extra),
    };

    WireServer {
        profile,
        secrets: sanitize_secrets(next_secrets),
        extra: merge_extra_maps(&remote.extra, &local.extra),
    }
}

fn merge_group(
    base: Option<&WireGroup>,
    local: &WireGroup,
    remote: &WireGroup,
    has_base: bool,
    conflicts: &mut Vec<SyncConflict>,
    resolutions: &HashMap<String, String>,
) -> WireGroup {
    let entity_name = if !local.name.is_empty() {
        local.name.as_str()
    } else {
        remote.name.as_str()
    };
    let mut ctx = FieldMergeCtx {
        entity_type: "group",
        entity_id: &local.id,
        entity_name,
        has_base,
        conflicts,
        resolutions,
    };
    WireGroup {
        id: local.id.clone(),
        name: merge_field(
            &mut ctx,
            "name",
            "分组名称",
            base.map(|b| &b.name),
            local.name.clone(),
            remote.name.clone(),
            false,
            |v| v.clone(),
        ),
        color: merge_field(
            &mut ctx,
            "color",
            "分组颜色",
            base.map(|b| &b.color),
            local.color.clone(),
            remote.color.clone(),
            false,
            |v| v.clone(),
        ),
        extra: merge_extra_maps(&remote.extra, &local.extra),
    }
}

fn merge_tunnel(
    base: Option<&WireTunnel>,
    local: &WireTunnel,
    remote: &WireTunnel,
    has_base: bool,
    group_names: &HashMap<String, String>,
    conflicts: &mut Vec<SyncConflict>,
    resolutions: &HashMap<String, String>,
) -> WireTunnel {
    let entity_name = if !local.name.is_empty() {
        local.name.as_str()
    } else {
        remote.name.as_str()
    };
    let mut ctx = FieldMergeCtx {
        entity_type: "tunnel",
        entity_id: &local.id,
        entity_name,
        has_base,
        conflicts,
        resolutions,
    };
    WireTunnel {
        id: local.id.clone(),
        name: merge_field(
            &mut ctx,
            "name",
            "隧道名称",
            base.map(|b| &b.name),
            local.name.clone(),
            remote.name.clone(),
            false,
            |v| v.clone(),
        ),
        server_id: merge_field(
            &mut ctx,
            "serverId",
            "关联主机",
            base.map(|b| &b.server_id),
            local.server_id.clone(),
            remote.server_id.clone(),
            false,
            |v| v.clone(),
        ),
        group_id: merge_field(
            &mut ctx,
            "groupId",
            "分组",
            base.map(|b| &b.group_id),
            local.group_id.clone(),
            remote.group_id.clone(),
            false,
            |v| format_group_display(v.as_deref(), group_names),
        ),
        tunnel_type: merge_field(
            &mut ctx,
            "type",
            "转发类型",
            base.map(|b| &b.tunnel_type),
            local.tunnel_type.clone(),
            remote.tunnel_type.clone(),
            false,
            |v| v.clone(),
        ),
        listen_host: merge_field(
            &mut ctx,
            "listenHost",
            "监听地址",
            base.map(|b| &b.listen_host),
            local.listen_host.clone(),
            remote.listen_host.clone(),
            false,
            |v| v.clone(),
        ),
        listen_port: merge_field(
            &mut ctx,
            "listenPort",
            "监听端口",
            base.map(|b| &b.listen_port),
            local.listen_port,
            remote.listen_port,
            false,
            |v| v.to_string(),
        ),
        dest_host: merge_field(
            &mut ctx,
            "destHost",
            "目标地址",
            base.map(|b| &b.dest_host),
            local.dest_host.clone(),
            remote.dest_host.clone(),
            false,
            |v| v.clone(),
        ),
        dest_port: merge_field(
            &mut ctx,
            "destPort",
            "目标端口",
            base.map(|b| &b.dest_port),
            local.dest_port,
            remote.dest_port,
            false,
            |v| v.to_string(),
        ),
        dest_server_id: merge_field(
            &mut ctx,
            "destServerId",
            "目标主机",
            base.map(|b| &b.dest_server_id),
            local.dest_server_id.clone(),
            remote.dest_server_id.clone(),
            false,
            |v| v.clone(),
        ),
        auto_reconnect: merge_field(
            &mut ctx,
            "autoReconnect",
            "自动重连",
            base.map(|b| &b.auto_reconnect),
            local.auto_reconnect,
            remote.auto_reconnect,
            false,
            |v| if *v { "开启".into() } else { "关闭".into() },
        ),
        enabled: merge_field(
            &mut ctx,
            "enabled",
            "启用状态",
            base.map(|b| &b.enabled),
            local.enabled,
            remote.enabled,
            false,
            |v| if *v { "开启".into() } else { "关闭".into() },
        ),
        extra: merge_extra_maps(&remote.extra, &local.extra),
    }
}

fn merge_collection<T, FId, FName, FMerge>(
    entity_type: &str,
    get_id: FId,
    get_name: FName,
    base_list: &[T],
    local_list: &[T],
    remote_list: &[T],
    has_base: bool,
    mut merge_item: FMerge,
    conflicts: &mut Vec<SyncConflict>,
    resolutions: &HashMap<String, String>,
) -> (Vec<T>, Vec<String>)
where
    T: Clone + serde::Serialize,
    FId: Fn(&T) -> &str,
    FName: Fn(&T) -> &str,
    FMerge: FnMut(Option<&T>, &T, &T, &mut Vec<SyncConflict>) -> T,
{
    let base_map: BTreeMap<&str, &T> = base_list.iter().map(|i| (get_id(i), i)).collect();
    let local_map: BTreeMap<&str, &T> = local_list.iter().map(|i| (get_id(i), i)).collect();
    let remote_map: BTreeMap<&str, &T> = remote_list.iter().map(|i| (get_id(i), i)).collect();

    let mut all_ids = BTreeSet::new();
    for k in base_map.keys().chain(local_map.keys()).chain(remote_map.keys()) {
        all_ids.insert(*k);
    }

    let mut items = Vec::new();
    let mut deleted_local_ids = Vec::new();

    for id in all_ids {
        let b = base_map.get(id).copied();
        let l = local_map.get(id).copied();
        let r = remote_map.get(id).copied();

        match (l, r) {
            (Some(lv), Some(rv)) => {
                items.push(merge_item(b, lv, rv, conflicts));
            }
            (Some(lv), None) => {
                if !has_base || b.is_none() {
                    items.push(lv.clone());
                    continue;
                }
                if canonical_equals(lv, b.unwrap()) {
                    deleted_local_ids.push(id.to_string());
                    continue;
                }
                let conflict_id = format!("{entity_type}:{id}:__presence__");
                if let Some(choice) = resolutions.get(&conflict_id) {
                    if choice == "remote" {
                        deleted_local_ids.push(id.to_string());
                        continue;
                    }
                    items.push(lv.clone());
                    continue;
                }
                conflicts.push(SyncConflict {
                    id: conflict_id,
                    entity_type: entity_type.to_string(),
                    entity_id: id.to_string(),
                    entity_name: get_name(lv).to_string(),
                    field: "__presence__".to_string(),
                    field_label: "实体存在性".to_string(),
                    is_secret: false,
                    local_display: "本地已修改".to_string(),
                    remote_display: "远端已删除".to_string(),
                });
                items.push(lv.clone());
            }
            (None, Some(rv)) => {
                if !has_base || b.is_none() {
                    items.push(rv.clone());
                    continue;
                }
                if canonical_equals(rv, b.unwrap()) {
                    continue;
                }
                let conflict_id = format!("{entity_type}:{id}:__presence__");
                if let Some(choice) = resolutions.get(&conflict_id) {
                    if choice == "local" {
                        continue;
                    }
                    items.push(rv.clone());
                    continue;
                }
                conflicts.push(SyncConflict {
                    id: conflict_id,
                    entity_type: entity_type.to_string(),
                    entity_id: id.to_string(),
                    entity_name: get_name(rv).to_string(),
                    field: "__presence__".to_string(),
                    field_label: "实体存在性".to_string(),
                    is_secret: false,
                    local_display: "本地已删除".to_string(),
                    remote_display: "远端已修改".to_string(),
                });
                items.push(rv.clone());
            }
            (None, None) => {}
        }
    }

    (items, deleted_local_ids)
}

pub fn three_way_merge(
    local_source: &LocalSyncSource,
    base_doc: Option<&SyncDocument>,
    remote_doc: Option<&SyncDocument>,
    resolutions: &HashMap<String, String>,
    now_iso: &str,
) -> Result<MergeResult, SyncError> {
    let local_doc = build_local_wire_document(local_source, now_iso)?;
    let local_host_map: HashMap<&str, &Host> = local_source
        .hosts
        .iter()
        .map(|h| (h.id.as_str(), h))
        .collect();

    let Some(remote) = remote_doc else {
        return Ok(build_result_from_merged(
            local_doc,
            None,
            Vec::new(),
            Vec::new(),
            Vec::new(),
            &local_host_map,
            local_source,
            now_iso,
        ));
    };

    let has_base = base_doc.is_some();
    let local_is_pristine = !has_base
        && local_doc.servers.is_empty()
        && local_doc.groups.is_empty()
        && local_doc.tunnels.is_empty()
        && !local_doc.preferences.sync_passwords;
    let mut conflicts = Vec::new();

    let merged_sync_passwords = if local_is_pristine {
        remote.preferences.sync_passwords
    } else {
        let mut pref_ctx = FieldMergeCtx {
            entity_type: "preferences",
            entity_id: "global",
            entity_name: "同步偏好",
            has_base,
            conflicts: &mut conflicts,
            resolutions,
        };
        merge_field(
            &mut pref_ctx,
            "syncPasswords",
            "密码加密同步",
            base_doc.map(|b| &b.preferences.sync_passwords),
            local_doc.preferences.sync_passwords,
            remote.preferences.sync_passwords,
            false,
            |v| if *v { "开启".into() } else { "关闭".into() },
        )
    };
    let merged_sync_private_keys = if let Some(base) = base_doc {
        if remote.preferences.sync_private_keys != base.preferences.sync_private_keys {
            remote.preferences.sync_private_keys
        } else {
            local_doc.preferences.sync_private_keys
        }
    } else {
        remote.preferences.sync_private_keys || local_doc.preferences.sync_private_keys
    };

    let merged_prefs = WirePreferences {
        sync_passwords: merged_sync_passwords,
        sync_private_keys: merged_sync_private_keys,
        extra: merge_extra_maps(&remote.preferences.extra, &local_doc.preferences.extra),
    };

    // Merge groups first so group names are available for server/tunnel groupId conflict labels
    // and for referential integrity convergence.
    let (mut merged_groups, _) = merge_collection(
        "group",
        |g| g.id.as_str(),
        |g| g.name.as_str(),
        base_doc.map(|b| b.groups.as_slice()).unwrap_or(&[]),
        &local_doc.groups,
        &remote.groups,
        has_base,
        |b, l, r, c| merge_group(b, l, r, has_base, c, resolutions),
        &mut conflicts,
        resolutions,
    );
    merged_groups.sort_by(|a, b| a.id.cmp(&b.id));

    let mut group_names: HashMap<String, String> = HashMap::new();
    if let Some(base) = base_doc {
        for g in &base.groups {
            group_names.insert(g.id.clone(), g.name.clone());
        }
    }
    for g in &remote.groups {
        group_names.insert(g.id.clone(), g.name.clone());
    }
    for g in &local_doc.groups {
        group_names.insert(g.id.clone(), g.name.clone());
    }
    for g in &merged_groups {
        group_names.insert(g.id.clone(), g.name.clone());
    }

    let (mut merged_servers, deleted_host_ids) = merge_collection(
        "server",
        |s| s.profile.id.as_str(),
        |s| s.profile.name.as_str(),
        base_doc.map(|b| b.servers.as_slice()).unwrap_or(&[]),
        &local_doc.servers,
        &remote.servers,
        has_base,
        |b, l, r, c| merge_server(b, l, r, has_base, &group_names, c, resolutions),
        &mut conflicts,
        resolutions,
    );
    merged_servers.sort_by(|a, b| a.profile.id.cmp(&b.profile.id));

    let (mut merged_tunnels, mut deleted_tunnel_ids) = merge_collection(
        "tunnel",
        |t| t.id.as_str(),
        |t| t.name.as_str(),
        base_doc.map(|b| b.tunnels.as_slice()).unwrap_or(&[]),
        &local_doc.tunnels,
        &remote.tunnels,
        has_base,
        |b, l, r, c| merge_tunnel(b, l, r, has_base, &group_names, c, resolutions),
        &mut conflicts,
        resolutions,
    );

    // Referential integrity convergence: clear dangling groupId on servers/tunnels and drop
    // tunnels referencing deleted servers so uploaded v2 documents always pass strict checks.
    let valid_group_ids: BTreeSet<&str> = merged_groups.iter().map(|g| g.id.as_str()).collect();
    for server in &mut merged_servers {
        if let Some(gid) = server.profile.group_id.as_deref() {
            if !valid_group_ids.contains(gid) {
                server.profile.group_id = None;
            }
        }
    }
    let valid_server_ids: BTreeSet<&str> =
        merged_servers.iter().map(|s| s.profile.id.as_str()).collect();
    let local_tunnel_ids: BTreeSet<&str> =
        local_doc.tunnels.iter().map(|t| t.id.as_str()).collect();
    merged_tunnels.retain_mut(|t| {
        if let Some(gid) = t.group_id.as_deref() {
            if !valid_group_ids.contains(gid) {
                t.group_id = None;
            }
        }
        let valid = valid_server_ids.contains(t.server_id.as_str())
            && (t.tunnel_type != "relay" || valid_server_ids.contains(t.dest_server_id.as_str()));
        if !valid && local_tunnel_ids.contains(t.id.as_str()) && !deleted_tunnel_ids.contains(&t.id)
        {
            deleted_tunnel_ids.push(t.id.clone());
        }
        valid
    });
    merged_tunnels.sort_by(|a, b| a.id.cmp(&b.id));

    if !merged_prefs.sync_passwords {
        for server in &mut merged_servers {
            server.secrets = strip_password_from_secrets(server.secrets.as_ref());
        }
    }

    let merged = SyncDocument {
        schema_version: SYNC_SCHEMA_VERSION,
        updated_at: now_iso.to_string(),
        preferences: merged_prefs,
        servers: merged_servers,
        tunnels: merged_tunnels,
        groups: merged_groups,
        extra: merge_extra_maps(&remote.extra, &local_doc.extra),
    };
    validate_sync_document(&merged)?;

    Ok(build_result_from_merged(
        merged,
        Some(remote),
        conflicts,
        deleted_host_ids,
        deleted_tunnel_ids,
        &local_host_map,
        local_source,
        now_iso,
    ))
}

#[allow(clippy::too_many_arguments)]
fn build_result_from_merged(
    mut merged: SyncDocument,
    remote_doc: Option<&SyncDocument>,
    conflicts: Vec<SyncConflict>,
    deleted_host_ids: Vec<String>,
    deleted_tunnel_ids: Vec<String>,
    local_host_map: &HashMap<&str, &Host>,
    source: &LocalSyncSource,
    now_iso: &str,
) -> MergeResult {
    let needs_upload = match remote_doc {
        None => true,
        Some(r) => !documents_logically_equal(&merged, r),
    };
    if !needs_upload {
        if let Some(r) = remote_doc {
            merged.updated_at = r.updated_at.clone();
        }
    }

    let group_name_by_id: HashMap<&str, &str> = merged
        .groups
        .iter()
        .map(|g| (g.id.as_str(), g.name.as_str()))
        .collect();

    let mut remote_host_fingerprints = Vec::new();
    let mut local_host_updates = Vec::with_capacity(merged.servers.len());

    for wire_server in &merged.servers {
        let server_id = &wire_server.profile.id;
        let existing = local_host_map.get(server_id.as_str()).copied();
        if !wire_server.profile.host_fingerprint.is_empty() {
            remote_host_fingerprints.push(RemoteHostFingerprint {
                address: wire_server.profile.host.clone(),
                port: wire_server.profile.port,
                fingerprint: wire_server.profile.host_fingerprint.clone(),
            });
        }

        let auth = if wire_server.profile.auth_type == "password" {
            AuthKind::Password
        } else {
            AuthKind::Agent
        };

        let mut profile_extra = wire_server.profile.extra.clone();
        if !wire_server.profile.host_fingerprint.is_empty() {
            profile_extra.insert(
                "hostFingerprint".to_string(),
                Value::String(wire_server.profile.host_fingerprint.clone()),
            );
        }
        let stored_extras_secrets =
            strip_password_from_secrets(wire_server.secrets.as_ref()).unwrap_or_default();

        let sync_extras = HostSyncExtras {
            raw_auth_type: if wire_server.profile.auth_type != "password" {
                Some(wire_server.profile.auth_type.clone())
            } else {
                None
            },
            server_extra: wire_server.extra.clone(),
            profile_extra,
            secrets: stored_extras_secrets,
        };

        let wire_password = wire_server
            .secrets
            .as_ref()
            .and_then(|s| s.get("password"))
            .filter(|s| !s.is_empty())
            .cloned();
        let local_existing_plain = source
            .plaintext_passwords
            .get(server_id)
            .filter(|s| !s.is_empty())
            .cloned();

        let effective_plain_password = if merged.preferences.sync_passwords {
            wire_password.clone()
        } else {
            local_existing_plain.clone()
        };
        let password_touched = if merged.preferences.sync_passwords {
            wire_password != local_existing_plain
        } else {
            false
        };

        let has_password = effective_plain_password.is_some()
            || (!merged.preferences.sync_passwords
                && existing.map(|h| h.has_password).unwrap_or(false))
            || wire_password.is_some();

        let resolved_group_id = wire_server
            .profile
            .group_id
            .as_deref()
            .filter(|gid| group_name_by_id.contains_key(*gid))
            .map(ToString::to_string);
        let resolved_group_name = resolved_group_id
            .as_deref()
            .and_then(|gid| group_name_by_id.get(gid).copied())
            .unwrap_or("")
            .to_string();

        let host = Host {
            id: server_id.clone(),
            name: wire_server.profile.name.clone(),
            address: wire_server.profile.host.clone(),
            port: wire_server.profile.port,
            username: wire_server.profile.username.clone(),
            auth,
            private_key_id: existing.and_then(|h| h.private_key_id.clone()),
            jump_host_id: existing.and_then(|h| h.jump_host_id.clone()),
            proxy_type: existing
                .map(|h| h.proxy_type.clone())
                .unwrap_or_else(|| "none".into()),
            proxy_host: existing.map(|h| h.proxy_host.clone()).unwrap_or_default(),
            proxy_port: existing.map(|h| h.proxy_port).unwrap_or(0),
            proxy_username: existing
                .map(|h| h.proxy_username.clone())
                .unwrap_or_default(),
            has_proxy_password: existing.map(|h| h.has_proxy_password).unwrap_or(false),
            keepalive: wire_server.profile.keepalive,
            group_id: resolved_group_id,
            group: resolved_group_name,
            notes: existing.map(|h| h.notes.clone()).unwrap_or_default(),
            favorite: existing.map(|h| h.favorite).unwrap_or(false),
            has_password,
            last_used_at: existing.and_then(|h| h.last_used_at.clone()),
            updated_at: existing
                .map(|h| h.updated_at.clone())
                .unwrap_or_else(|| now_iso.to_string()),
        };

        local_host_updates.push(LocalMergedHost {
            host,
            sync_extras,
            plaintext_password: effective_plain_password,
            password_touched,
        });
    }

    let local_groups = merged
        .groups
        .iter()
        .map(|g| LocalMergedGroup {
            group: HostGroup {
                id: g.id.clone(),
                name: g.name.clone(),
                color: g.color.clone(),
                updated_at: now_iso.to_string(),
            },
            unknown_extra: g.extra.clone(),
        })
        .collect();

    MergeResult {
        preserved_tunnels: merged.tunnels.clone(),
        deleted_tunnel_ids,
        next_sync_passwords: merged.preferences.sync_passwords,
        next_sync_private_keys: merged.preferences.sync_private_keys,
        merged,
        conflicts,
        needs_upload,
        local_host_updates,
        deleted_host_ids,
        local_groups,
        remote_host_fingerprints,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_host(id: &str, name: &str) -> Host {
        Host {
            id: id.into(),
            name: name.into(),
            address: "10.0.0.10".into(),
            port: 22,
            username: "root".into(),
            auth: AuthKind::Password,
            private_key_id: None,
            jump_host_id: None,
            proxy_type: "none".into(),
            proxy_host: String::new(),
            proxy_port: 0,
            proxy_username: String::new(),
            has_proxy_password: false,
            keepalive: 30,
            group_id: Some("g-1".into()),
            group: "Prod".into(),
            notes: "local note".into(),
            favorite: true,
            has_password: true,
            last_used_at: None,
            updated_at: "2026-01-01T00:00:00Z".into(),
        }
    }

    #[test]
    fn merges_passwords_when_enabled_and_preserves_remote_tunnels_and_private_keys() {
        let mut remote_raw: Map<String, Value> = serde_json::from_value(serde_json::json!({
            "schemaVersion": 1,
            "updatedAt": "2026-01-02T00:00:00Z",
            "preferences": { "syncPasswords": true, "syncPrivateKeys": true },
            "servers": [
                {
                    "profile": {
                        "id": "h-1",
                        "name": "Remote Prod",
                        "host": "10.0.0.10",
                        "port": 2222,
                        "username": "root",
                        "authType": "password",
                        "hostFingerprint": "SHA256:abc",
                        "keepalive": 30
                    },
                    "secrets": { "password": "cloud-secret-password" }
                },
                {
                    "profile": {
                        "id": "h-harmony",
                        "name": "Harmony Key Box",
                        "host": "10.0.0.20",
                        "port": 22,
                        "username": "ubuntu",
                        "authType": "key",
                        "hostFingerprint": null,
                        "keepalive": 30
                    },
                    "secrets": { "privateKey": "-----BEGIN OPENSSH PRIVATE KEY-----\nDEMO" }
                }
            ],
            "tunnels": [
                {
                    "id": "t-1",
                    "name": "DB Tunnel",
                    "serverId": "h-1",
                    "groupId": null,
                    "type": "L",
                    "listenHost": "127.0.0.1",
                    "listenPort": 5432,
                    "destHost": "127.0.0.1",
                    "destPort": 5432,
                    "destServerId": "",
                    "autoReconnect": true,
                    "enabled": true
                }
            ],
            "groups": [{ "id": "g-1", "name": "Prod", "color": "#D4AF63" }]
        }))
        .unwrap();

        let remote_doc = normalize_remote_document(&remote_raw, "2026-01-02T00:00:00Z");
        let source = LocalSyncSource {
            hosts: vec![sample_host("h-1", "Local Prod")],
            host_extras: HashMap::new(),
            plaintext_passwords: HashMap::from([("h-1".into(), "local-secret-pw".into())]),
            known_fingerprints: HashMap::new(),
            groups: vec![],
            group_extras: HashMap::new(),
            preserved_tunnels: vec![],
            sync_passwords: true,
            sync_private_keys: false,
            doc_extra: Map::new(),
        };

        // First sync without base detects conflicts on name, port, and masked password
        let first = three_way_merge(
            &source,
            None,
            Some(&remote_doc),
            &HashMap::new(),
            "2026-01-03T00:00:00Z",
        )
        .unwrap();
        assert!(!first.conflicts.is_empty());
        let pw_conflict = first
            .conflicts
            .iter()
            .find(|c| c.id == "server:h-1:password")
            .expect("password conflict expected");
        assert!(pw_conflict.is_secret);
        assert!(!pw_conflict.local_display.contains("local-secret-pw"));
        assert!(!pw_conflict.remote_display.contains("cloud-secret-password"));

        // Resolve all conflicts choosing remote
        let resolutions: HashMap<String, String> = first
            .conflicts
            .iter()
            .map(|c| (c.id.clone(), "remote".to_string()))
            .collect();
        let resolved = three_way_merge(
            &source,
            None,
            Some(&remote_doc),
            &resolutions,
            "2026-01-03T00:00:00Z",
        )
        .unwrap();
        assert!(resolved.conflicts.is_empty());
        assert_eq!(resolved.preserved_tunnels.len(), 1);
        assert_eq!(resolved.preserved_tunnels[0].id, "t-1");

        let h1 = resolved
            .local_host_updates
            .iter()
            .find(|u| u.host.id == "h-1")
            .unwrap();
        assert_eq!(h1.host.name, "Remote Prod");
        assert_eq!(h1.host.port, 2222);
        assert_eq!(h1.host.notes, "local note");
        assert_eq!(
            h1.plaintext_password.as_deref(),
            Some("cloud-secret-password")
        );
        assert!(h1.password_touched);

        let h_harmony = resolved
            .local_host_updates
            .iter()
            .find(|u| u.host.id == "h-harmony")
            .unwrap();
        assert_eq!(h_harmony.sync_extras.raw_auth_type.as_deref(), Some("key"));
        assert_eq!(
            h_harmony
                .sync_extras
                .secrets
                .get("privateKey")
                .map(String::as_str),
            Some("-----BEGIN OPENSSH PRIVATE KEY-----\nDEMO")
        );
        // Prevent unused mut warning
        remote_raw.clear();
    }

    #[test]
    fn non_empty_local_device_still_requires_conflict_confirmation_for_sync_passwords() {
        let remote_raw: Map<String, Value> = serde_json::from_value(serde_json::json!({
            "schemaVersion": 1,
            "updatedAt": "2026-01-02T00:00:00Z",
            "preferences": { "syncPasswords": true, "syncPrivateKeys": false },
            "servers": [],
            "tunnels": [],
            "groups": []
        }))
        .unwrap();
        let remote_doc = normalize_remote_document(&remote_raw, "2026-01-02T00:00:00Z");
        let source = LocalSyncSource {
            hosts: vec![sample_host("h-local", "Existing Local")],
            host_extras: HashMap::new(),
            plaintext_passwords: HashMap::from([("h-local".into(), "do-not-auto-upload".into())]),
            known_fingerprints: HashMap::new(),
            groups: vec![],
            group_extras: HashMap::new(),
            preserved_tunnels: vec![],
            sync_passwords: false,
            sync_private_keys: false,
            doc_extra: Map::new(),
        };
        let res = three_way_merge(
            &source,
            None,
            Some(&remote_doc),
            &HashMap::new(),
            "2026-01-03T00:00:00Z",
        )
        .unwrap();
        assert!(res
            .conflicts
            .iter()
            .any(|c| c.id == "preferences:global:syncPasswords"));
    }

    #[test]
    fn v1_to_v2_upgrade_preserves_local_host_group_without_conflict() {
        let v1_raw: Map<String, Value> = serde_json::from_value(serde_json::json!({
            "schemaVersion": 1,
            "updatedAt": "2026-08-15T00:00:00.000Z",
            "preferences": { "syncPasswords": false, "syncPrivateKeys": false },
            "servers": [{
                "profile": {
                    "id": "h-1",
                    "name": "prod-api-01",
                    "host": "10.0.0.10",
                    "port": 22,
                    "username": "root",
                    "authType": "password",
                    "hostFingerprint": "",
                    "keepalive": 30
                }
            }],
            "tunnels": [],
            "groups": [{ "id": "g-prod", "name": "生产环境", "color": "#4F8CFF" }]
        }))
        .unwrap();

        let base_doc = normalize_remote_document(&v1_raw, "2026-08-15T00:00:00.000Z");
        let remote_doc = normalize_remote_document(&v1_raw, "2026-08-15T00:00:00.000Z");
        assert_eq!(base_doc.schema_version, 1);
        assert_eq!(base_doc.servers[0].profile.group_id, None);

        let mut local_host = sample_host("h-1", "prod-api-01");
        local_host.group_id = Some("g-prod".into());
        local_host.group = "生产环境".into();

        let source = LocalSyncSource {
            hosts: vec![local_host],
            host_extras: HashMap::new(),
            plaintext_passwords: HashMap::new(),
            known_fingerprints: HashMap::new(),
            groups: vec![HostGroup {
                id: "g-prod".into(),
                name: "生产环境".into(),
                color: "#4F8CFF".into(),
                updated_at: "2026-08-15T00:00:00.000Z".into(),
            }],
            group_extras: HashMap::new(),
            preserved_tunnels: vec![],
            sync_passwords: false,
            sync_private_keys: false,
            doc_extra: Map::new(),
        };

        let merged = three_way_merge(
            &source,
            Some(&base_doc),
            Some(&remote_doc),
            &HashMap::new(),
            "2026-12-16T00:00:00.000Z",
        )
        .unwrap();

        assert!(merged.conflicts.is_empty());
        assert!(merged.needs_upload);
        assert_eq!(merged.merged.schema_version, 2);
        assert_eq!(
            merged.merged.servers[0].profile.group_id.as_deref(),
            Some("g-prod")
        );
        assert_eq!(
            merged.local_host_updates[0].host.group_id.as_deref(),
            Some("g-prod")
        );
        assert_eq!(merged.local_host_updates[0].host.group, "生产环境");
    }

    #[test]
    fn v2_concurrent_group_move_conflict_shows_names_and_group_delete_converges_to_null() {
        let base_raw: Map<String, Value> = serde_json::from_value(serde_json::json!({
            "schemaVersion": 2,
            "updatedAt": "2026-12-15T00:00:00.000Z",
            "preferences": { "syncPasswords": false, "syncPrivateKeys": false },
            "servers": [{
                "profile": {
                    "id": "h-1",
                    "name": "prod-api-01",
                    "host": "10.0.0.10",
                    "port": 22,
                    "username": "root",
                    "authType": "password",
                    "hostFingerprint": "",
                    "keepalive": 30,
                    "groupId": null
                }
            }],
            "tunnels": [],
            "groups": [
                { "id": "g-prod", "name": "生产环境", "color": "#4F8CFF" },
                { "id": "g-test", "name": "测试环境", "color": "#5EC4A6" }
            ]
        }))
        .unwrap();
        let base_doc = normalize_remote_document(&base_raw, "2026-12-15T00:00:00.000Z");

        // 1. Both sides move h-1 into different groups -> conflict displays human-readable names.
        let remote_move_raw: Map<String, Value> = serde_json::from_value(serde_json::json!({
            "schemaVersion": 2,
            "updatedAt": "2026-12-16T00:00:00.000Z",
            "preferences": { "syncPasswords": false, "syncPrivateKeys": false },
            "servers": [{
                "profile": {
                    "id": "h-1",
                    "name": "prod-api-01",
                    "host": "10.0.0.10",
                    "port": 22,
                    "username": "root",
                    "authType": "password",
                    "hostFingerprint": "",
                    "keepalive": 30,
                    "groupId": "g-test"
                }
            }],
            "tunnels": [],
            "groups": [
                { "id": "g-prod", "name": "生产环境", "color": "#4F8CFF" },
                { "id": "g-test", "name": "测试环境(重命名)", "color": "#5EC4A6" }
            ]
        }))
        .unwrap();
        let remote_move = normalize_remote_document(&remote_move_raw, "2026-12-16T00:00:00.000Z");

        let mut local_host = sample_host("h-1", "prod-api-01");
        local_host.group_id = Some("g-prod".into());
        local_host.group = "生产环境".into();
        let source = LocalSyncSource {
            hosts: vec![local_host.clone()],
            host_extras: HashMap::new(),
            plaintext_passwords: HashMap::new(),
            known_fingerprints: HashMap::new(),
            groups: vec![
                HostGroup {
                    id: "g-prod".into(),
                    name: "生产环境".into(),
                    color: "#4F8CFF".into(),
                    updated_at: "2026-12-15T00:00:00.000Z".into(),
                },
                HostGroup {
                    id: "g-test".into(),
                    name: "测试环境".into(),
                    color: "#5EC4A6".into(),
                    updated_at: "2026-12-15T00:00:00.000Z".into(),
                },
            ],
            group_extras: HashMap::new(),
            preserved_tunnels: vec![],
            sync_passwords: false,
            sync_private_keys: false,
            doc_extra: Map::new(),
        };

        let conflict_res = three_way_merge(
            &source,
            Some(&base_doc),
            Some(&remote_move),
            &HashMap::new(),
            "2026-12-16T00:01:00.000Z",
        )
        .unwrap();
        let group_conflict = conflict_res
            .conflicts
            .iter()
            .find(|c| c.id == "server:h-1:groupId")
            .expect("expected host groupId conflict");
        assert_eq!(group_conflict.local_display, "生产环境");
        assert_eq!(group_conflict.remote_display, "测试环境(重命名)");

        // Resolving to remote updates both host.group_id and renamed host.group!
        let resolved = three_way_merge(
            &source,
            Some(&base_doc),
            Some(&remote_move),
            &HashMap::from([("server:h-1:groupId".to_string(), "remote".to_string())]),
            "2026-12-16T00:01:00.000Z",
        )
        .unwrap();
        assert!(resolved.conflicts.is_empty());
        assert_eq!(
            resolved.local_host_updates[0].host.group_id.as_deref(),
            Some("g-test")
        );
        assert_eq!(
            resolved.local_host_updates[0].host.group,
            "测试环境(重命名)"
        );

        // 2. Concurrent delete of g-prod on remote while local moves h-1 into g-prod -> converges to null!
        let remote_del_raw: Map<String, Value> = serde_json::from_value(serde_json::json!({
            "schemaVersion": 2,
            "updatedAt": "2026-12-16T00:00:00.000Z",
            "preferences": { "syncPasswords": false, "syncPrivateKeys": false },
            "servers": [{
                "profile": {
                    "id": "h-1",
                    "name": "prod-api-01",
                    "host": "10.0.0.10",
                    "port": 22,
                    "username": "root",
                    "authType": "password",
                    "hostFingerprint": "",
                    "keepalive": 30,
                    "groupId": null
                }
            }],
            "tunnels": [],
            "groups": [
                { "id": "g-test", "name": "测试环境", "color": "#5EC4A6" }
            ]
        }))
        .unwrap();
        let remote_del = normalize_remote_document(&remote_del_raw, "2026-12-16T00:00:00.000Z");

        let converged = three_way_merge(
            &source,
            Some(&base_doc),
            Some(&remote_del),
            &HashMap::new(),
            "2026-12-16T00:02:00.000Z",
        )
        .unwrap();
        assert!(converged.conflicts.is_empty());
        assert_eq!(converged.merged.servers[0].profile.group_id, None);
        assert_eq!(converged.local_host_updates[0].host.group_id, None);
        assert_eq!(converged.local_host_updates[0].host.group, "");
        assert!(validate_sync_document(&converged.merged).is_ok());
    }

    #[test]
    fn validates_referential_integrity_and_normalizes_tunnel_types() {
        let raw_with_relay: Map<String, Value> = serde_json::from_value(serde_json::json!({
            "schemaVersion": 2,
            "updatedAt": "2026-12-16T00:00:00.000Z",
            "preferences": { "syncPasswords": false, "syncPrivateKeys": false },
            "servers": [
                {
                    "profile": {
                        "id": "h-1",
                        "name": "jump",
                        "host": "10.0.0.1",
                        "port": 22,
                        "username": "root",
                        "authType": "agent",
                        "hostFingerprint": "",
                        "keepalive": 30,
                        "groupId": "g-missing"
                    }
                },
                {
                    "profile": {
                        "id": "h-2",
                        "name": "target",
                        "host": "10.0.0.2",
                        "port": 22,
                        "username": "root",
                        "authType": "agent",
                        "hostFingerprint": "",
                        "keepalive": 30,
                        "groupId": null
                    }
                }
            ],
            "tunnels": [
                {
                    "id": "t-1",
                    "name": "Legacy L",
                    "serverId": "h-1",
                    "groupId": null,
                    "type": "L",
                    "listenHost": "127.0.0.1",
                    "listenPort": 8080,
                    "destHost": "127.0.0.1",
                    "destPort": 80,
                    "destServerId": "",
                    "autoReconnect": true,
                    "enabled": false
                },
                {
                    "id": "t-relay",
                    "name": "Relay Hop",
                    "serverId": "h-1",
                    "groupId": null,
                    "type": "relay",
                    "listenHost": "127.0.0.1",
                    "listenPort": 9090,
                    "destHost": "127.0.0.1",
                    "destPort": 22,
                    "destServerId": "h-2",
                    "autoReconnect": true,
                    "enabled": false
                }
            ],
            "groups": []
        }))
        .unwrap();

        let mut doc = normalize_remote_document(&raw_with_relay, "2026-12-16T00:00:00.000Z");
        assert_eq!(doc.tunnels[0].tunnel_type, "local");
        assert_eq!(doc.tunnels[1].tunnel_type, "relay");
        // Dangling server.profile.groupId must fail strict validation
        assert!(validate_sync_document(&doc).is_err());

        doc.servers[0].profile.group_id = None;
        assert!(validate_sync_document(&doc).is_ok());

        // Relay tunnel with missing destServerId must fail validation
        doc.tunnels[1].dest_server_id = "h-missing".into();
        assert!(validate_sync_document(&doc).is_err());
    }
}
