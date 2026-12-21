use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use chrono::Utc;
use parking_lot::Mutex;
use rusqlite::{params, Connection, OptionalExtension};
use thiserror::Error;
use uuid::Uuid;

use crate::models::{
    AppPreferences, AuthKind, Host, HostGroup, HostGroupInput, HostInput, HostSyncExtrasRow,
    KnownHostEntry, LegacyImportResult, Snippet, SnippetInput, SshKeyMeta, SyncAccountPatch,
    SyncAccountRow, SyncCommitPayload, TunnelRule, TunnelRuleInput, TunnelSyncExtrasRow,
    TunnelType,
};
use crate::validation::{
    normalize_ssh_host, validate_host_input, validate_tunnel_input, ValidationError,
};
use crate::vault::{SecretVault, VaultError};

#[derive(Debug, Error)]
pub enum DbError {
    #[error("数据库错误: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("{0}")]
    Validation(#[from] ValidationError),
    #[error("{0}")]
    Vault(#[from] VaultError),
    #[error("记录不存在: {0}")]
    NotFound(String),
    #[error("序列化错误: {0}")]
    Serde(#[from] serde_json::Error),
}

pub struct OrbitDb {
    conn: Mutex<Connection>,
    vault: Arc<dyn SecretVault>,
}

impl OrbitDb {
    pub fn open(db_path: &Path, vault: Arc<dyn SecretVault>) -> Result<Self, DbError> {
        if let Some(parent) = db_path.parent().filter(|p| !p.as_os_str().is_empty()) {
            #[cfg(unix)]
            let existed = parent.exists();
            let _ = std::fs::create_dir_all(parent);
            #[cfg(unix)]
            if !existed || parent.file_name().is_some_and(|n| n == "orbit-flutter") {
                restrict_unix_mode(parent, 0o700);
            }
        }
        let conn = Connection::open(db_path)?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        conn.pragma_update(None, "foreign_keys", "ON")?;
        #[cfg(unix)]
        {
            restrict_unix_mode(db_path, 0o600);
            let raw = db_path.as_os_str();
            for suffix in ["-wal", "-shm"] {
                let mut sidecar = raw.to_os_string();
                sidecar.push(suffix);
                restrict_unix_mode(Path::new(&sidecar), 0o600);
            }
        }
        conn.execute_batch(
            r#"
            CREATE TABLE IF NOT EXISTS hosts (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                address TEXT NOT NULL,
                port INTEGER NOT NULL DEFAULT 22,
                username TEXT NOT NULL,
                auth TEXT NOT NULL CHECK (auth IN ('password', 'agent', 'key')),
                private_key_id TEXT,
                jump_host_id TEXT,
                proxy_type TEXT NOT NULL DEFAULT 'none',
                proxy_host TEXT NOT NULL DEFAULT '',
                proxy_port INTEGER NOT NULL DEFAULT 0,
                proxy_username TEXT NOT NULL DEFAULT '',
                proxy_password_cipher BLOB,
                keepalive INTEGER NOT NULL DEFAULT 30,
                group_id TEXT,
                group_name TEXT NOT NULL DEFAULT '',
                notes TEXT NOT NULL DEFAULT '',
                favorite INTEGER NOT NULL DEFAULT 0,
                secret_cipher BLOB,
                last_used_at TEXT,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS ssh_keys (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                algorithm TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                public_key TEXT NOT NULL,
                private_key_cipher BLOB NOT NULL,
                passphrase_cipher BLOB,
                notes TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS snippets (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                group_name TEXT NOT NULL DEFAULT '',
                command TEXT NOT NULL,
                description TEXT NOT NULL DEFAULT '',
                auto_execute INTEGER NOT NULL DEFAULT 0,
                favorite INTEGER NOT NULL DEFAULT 0,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS host_groups (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL UNIQUE,
                color TEXT NOT NULL DEFAULT '#d4af63',
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS known_hosts (
                host_key TEXT PRIMARY KEY,
                algorithm TEXT NOT NULL,
                fingerprint TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS app_preferences (
                key TEXT PRIMARY KEY,
                value_json TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS sync_account (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                server_url TEXT NOT NULL DEFAULT '',
                allow_insecure_http INTEGER NOT NULL DEFAULT 0,
                email TEXT NOT NULL DEFAULT '',
                remember_email INTEGER NOT NULL DEFAULT 1,
                keep_signed_in INTEGER NOT NULL DEFAULT 0,
                auto_sync INTEGER NOT NULL DEFAULT 1,
                write_mode TEXT NOT NULL DEFAULT 'realtime',
                device_id TEXT NOT NULL DEFAULT '',
                device_name TEXT NOT NULL DEFAULT '',
                vault_id TEXT,
                key_version INTEGER NOT NULL DEFAULT 1,
                sync_passwords INTEGER NOT NULL DEFAULT 0,
                sync_private_keys INTEGER NOT NULL DEFAULT 0,
                last_revision TEXT,
                last_etag TEXT,
                last_sync_at TEXT,
                pending_changes INTEGER NOT NULL DEFAULT 0,
                read_only_remote_schema INTEGER NOT NULL DEFAULT 0,
                remote_schema_version INTEGER,
                encrypted_refresh_token BLOB,
                encrypted_vault_key BLOB,
                base_doc_cipher BLOB,
                doc_extra_json TEXT,
                preserved_tunnels_json TEXT
            );

            CREATE TABLE IF NOT EXISTS host_sync_extras (
                host_id TEXT PRIMARY KEY,
                raw_auth_type TEXT,
                server_extra_json TEXT,
                profile_extra_json TEXT,
                secrets_cipher BLOB
            );

            CREATE TABLE IF NOT EXISTS group_sync_extras (
                group_id TEXT PRIMARY KEY,
                unknown_extra_json TEXT
            );

            CREATE TABLE IF NOT EXISTS tunnels (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                host_id TEXT NOT NULL,
                group_id TEXT,
                tunnel_type TEXT NOT NULL CHECK (tunnel_type IN ('L', 'R', 'D')),
                listen_host TEXT NOT NULL DEFAULT '127.0.0.1',
                listen_port INTEGER NOT NULL DEFAULT 0,
                dest_host TEXT NOT NULL DEFAULT '',
                dest_port INTEGER NOT NULL DEFAULT 0,
                dest_server_id TEXT NOT NULL DEFAULT '',
                auto_reconnect INTEGER NOT NULL DEFAULT 1,
                enabled INTEGER NOT NULL DEFAULT 0,
                notes TEXT NOT NULL DEFAULT '',
                updated_at TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS tunnel_sync_extras (
                tunnel_id TEXT PRIMARY KEY,
                raw_tunnel_type TEXT,
                unknown_extra_json TEXT
            );
            "#,
        )?;
        ensure_hosts_group_id_and_backfill(&conn)?;
        ensure_hosts_key_jump_proxy_schema(&conn)?;
        ensure_tunnel_sync_extras_raw_type(&conn)?;
        migrate_preserved_tunnels_once(&conn)?;
        Ok(Self {
            conn: Mutex::new(conn),
            vault,
        })
    }

    pub fn vault(&self) -> &Arc<dyn SecretVault> {
        &self.vault
    }

    pub fn list_hosts(&self) -> Result<Vec<Host>, DbError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT h.id, h.name, h.address, h.port, h.username, h.auth, h.keepalive,
                    h.group_id, COALESCE(g.name, h.group_name), h.notes,
                    h.favorite, h.secret_cipher IS NOT NULL, h.last_used_at, h.updated_at,
                    h.private_key_id, h.jump_host_id, h.proxy_type, h.proxy_host,
                    h.proxy_port, h.proxy_username, h.proxy_password_cipher IS NOT NULL
             FROM hosts h
             LEFT JOIN host_groups g ON g.id = h.group_id
             ORDER BY h.favorite DESC, COALESCE(h.last_used_at, '') DESC, h.name COLLATE NOCASE ASC",
        )?;
        let rows = stmt.query_map([], map_host_row)?;
        let mut result = Vec::new();
        for row in rows {
            result.push(row?);
        }
        Ok(result)
    }

    pub fn get_host(&self, id: &str) -> Result<Host, DbError> {
        let conn = self.conn.lock();
        conn.query_row(
            "SELECT h.id, h.name, h.address, h.port, h.username, h.auth, h.keepalive,
                    h.group_id, COALESCE(g.name, h.group_name), h.notes,
                    h.favorite, h.secret_cipher IS NOT NULL, h.last_used_at, h.updated_at,
                    h.private_key_id, h.jump_host_id, h.proxy_type, h.proxy_host,
                    h.proxy_port, h.proxy_username, h.proxy_password_cipher IS NOT NULL
             FROM hosts h
             LEFT JOIN host_groups g ON g.id = h.group_id
             WHERE h.id = ?1",
            params![id],
            map_host_row,
        )
        .optional()?
        .ok_or_else(|| DbError::NotFound(format!("主机 {id}")))
    }

    pub fn get_host_password(&self, id: &str) -> Result<Option<String>, DbError> {
        let cipher: Option<Vec<u8>> = {
            let conn = self.conn.lock();
            conn.query_row(
                "SELECT secret_cipher FROM hosts WHERE id = ?1",
                params![id],
                |row| row.get(0),
            )
            .optional()?
            .flatten()
        };
        match cipher {
            Some(blob) if !blob.is_empty() => Ok(Some(self.vault.decrypt(&blob)?)),
            _ => Ok(None),
        }
    }

    pub fn get_host_proxy_password(&self, id: &str) -> Result<Option<String>, DbError> {
        let cipher: Option<Vec<u8>> = {
            let conn = self.conn.lock();
            conn.query_row(
                "SELECT proxy_password_cipher FROM hosts WHERE id = ?1",
                params![id],
                |row| row.get(0),
            )
            .optional()?
            .flatten()
        };
        match cipher {
            Some(blob) if !blob.is_empty() => Ok(Some(self.vault.decrypt(&blob)?)),
            _ => Ok(None),
        }
    }

    pub fn save_host(&self, input: &HostInput) -> Result<Host, DbError> {
        validate_host_input(input)?;
        let now = Utc::now().to_rfc3339();
        let id = input
            .id
            .clone()
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        let address = normalize_ssh_host(&input.address);
        let name = input.name.trim().to_string();
        let username = input.username.trim().to_string();
        let group = input.group.trim().to_string();
        let private_key_id = if input.auth == AuthKind::Key {
            input
                .private_key_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
        } else {
            None
        };
        let jump_host_id = input
            .jump_host_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != id)
            .map(ToString::to_string);
        let proxy_type_raw = input.proxy_type.trim().to_ascii_lowercase();
        let proxy_type = if proxy_type_raw == "socks5" || proxy_type_raw == "http" {
            proxy_type_raw
        } else {
            "none".to_string()
        };
        let (proxy_host, proxy_port, proxy_username) = if proxy_type == "none" {
            (String::new(), 0u16, String::new())
        } else {
            (
                normalize_ssh_host(&input.proxy_host),
                input.proxy_port,
                input.proxy_username.trim().to_string(),
            )
        };

        let conn = self.conn.lock();
        let (group_id, group_name) =
            resolve_or_create_host_group(&conn, input.group_id.as_deref(), &group, &now)?;
        let existing_ciphers: Option<(Option<Vec<u8>>, Option<Vec<u8>>)> = conn
            .query_row(
                "SELECT secret_cipher, proxy_password_cipher FROM hosts WHERE id = ?1",
                params![id],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )
            .optional()?;
        let (existing_cipher, existing_proxy_cipher) = existing_ciphers.unwrap_or((None, None));

        let next_cipher: Option<Vec<u8>> = if input.auth != AuthKind::Password || input.clear_password {
            None
        } else if input.save_password {
            match input.password.as_deref() {
                Some(pwd) if !pwd.is_empty() => Some(self.vault.encrypt(pwd)?),
                _ => existing_cipher,
            }
        } else {
            existing_cipher
        };

        let next_proxy_cipher: Option<Vec<u8>> =
            if proxy_type == "none" || input.clear_proxy_password {
                None
            } else if input.save_proxy_password {
                match input.proxy_password.as_deref() {
                    Some(pwd) if !pwd.is_empty() => Some(self.vault.encrypt(pwd)?),
                    _ => existing_proxy_cipher,
                }
            } else {
                existing_proxy_cipher
            };

        conn.execute(
            "INSERT INTO hosts (
                id, name, address, port, username, auth, private_key_id, jump_host_id,
                proxy_type, proxy_host, proxy_port, proxy_username, proxy_password_cipher,
                keepalive, group_id, group_name, notes, favorite, secret_cipher, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20)
             ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                address = excluded.address,
                port = excluded.port,
                username = excluded.username,
                auth = excluded.auth,
                private_key_id = excluded.private_key_id,
                jump_host_id = excluded.jump_host_id,
                proxy_type = excluded.proxy_type,
                proxy_host = excluded.proxy_host,
                proxy_port = excluded.proxy_port,
                proxy_username = excluded.proxy_username,
                proxy_password_cipher = excluded.proxy_password_cipher,
                keepalive = excluded.keepalive,
                group_id = excluded.group_id,
                group_name = excluded.group_name,
                notes = excluded.notes,
                favorite = excluded.favorite,
                secret_cipher = excluded.secret_cipher,
                updated_at = excluded.updated_at",
            params![
                id,
                name,
                address,
                i64::from(input.port),
                username,
                input.auth.as_str(),
                private_key_id,
                jump_host_id,
                proxy_type,
                proxy_host,
                i64::from(proxy_port),
                proxy_username,
                next_proxy_cipher,
                i64::from(input.keepalive),
                group_id,
                group_name,
                input.notes,
                i64::from(input.favorite),
                next_cipher,
                now,
            ],
        )?;
        drop(conn);
        self.get_host(&id)
    }

    pub fn delete_host(&self, id: &str) -> Result<bool, DbError> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        tx.execute(
            "UPDATE hosts SET jump_host_id = NULL WHERE jump_host_id = ?1",
            params![id],
        )?;
        tx.execute(
            "DELETE FROM tunnel_sync_extras WHERE tunnel_id IN (SELECT id FROM tunnels WHERE host_id = ?1)",
            params![id],
        )?;
        tx.execute("DELETE FROM tunnels WHERE host_id = ?1", params![id])?;
        tx.execute(
            "DELETE FROM host_sync_extras WHERE host_id = ?1",
            params![id],
        )?;
        let count = tx.execute("DELETE FROM hosts WHERE id = ?1", params![id])?;
        tx.commit()?;
        Ok(count > 0)
    }

    pub fn list_ssh_keys(&self) -> Result<Vec<SshKeyMeta>, DbError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT id, name, algorithm, fingerprint, public_key,
                    passphrase_cipher IS NOT NULL, notes, created_at, updated_at
             FROM ssh_keys
             ORDER BY name COLLATE NOCASE ASC",
        )?;
        let rows = stmt.query_map([], map_ssh_key_row)?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn get_ssh_key_meta(&self, id: &str) -> Result<SshKeyMeta, DbError> {
        let conn = self.conn.lock();
        conn.query_row(
            "SELECT id, name, algorithm, fingerprint, public_key,
                    passphrase_cipher IS NOT NULL, notes, created_at, updated_at
             FROM ssh_keys WHERE id = ?1",
            params![id],
            map_ssh_key_row,
        )
        .optional()?
        .ok_or_else(|| DbError::NotFound(format!("私钥 {id}")))
    }

    pub fn get_ssh_key_secret(&self, id: &str) -> Result<Option<(String, Option<String>)>, DbError> {
        let row: Option<(Vec<u8>, Option<Vec<u8>>)> = {
            let conn = self.conn.lock();
            conn.query_row(
                "SELECT private_key_cipher, passphrase_cipher FROM ssh_keys WHERE id = ?1",
                params![id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?
        };
        let Some((key_blob, pass_blob)) = row else {
            return Ok(None);
        };
        let pem = self.vault.decrypt(&key_blob)?;
        let passphrase = match pass_blob {
            Some(b) if !b.is_empty() => Some(self.vault.decrypt(&b)?),
            _ => None,
        };
        Ok(Some((pem, passphrase)))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn save_ssh_key_record(
        &self,
        id: Option<&str>,
        name: &str,
        algorithm: &str,
        fingerprint: &str,
        public_key: &str,
        private_key_pem: Option<&str>,
        passphrase: Option<&str>,
        clear_passphrase: bool,
        notes: &str,
    ) -> Result<SshKeyMeta, DbError> {
        let name = name.trim();
        if name.is_empty() || name.chars().count() > 80 {
            return Err(DbError::Validation(ValidationError::Invalid(
                "私钥名称长度需在 1–80 个字符之间".into(),
            )));
        }
        let now = Utc::now().to_rfc3339();
        let key_id = id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .unwrap_or_else(|| Uuid::new_v4().to_string());

        let conn = self.conn.lock();
        let existing: Option<(Vec<u8>, Option<Vec<u8>>, String, String, String, String)> = conn
            .query_row(
                "SELECT private_key_cipher, passphrase_cipher, algorithm, fingerprint, public_key, created_at
                 FROM ssh_keys WHERE id = ?1",
                params![key_id],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                    ))
                },
            )
            .optional()?;

        let (key_cipher, eff_alg, eff_fp, eff_pub, created_at, existing_pass) =
            if let Some(pem) = private_key_pem.filter(|s| !s.trim().is_empty()) {
                let encrypted = self.vault.encrypt(pem)?;
                let (created, prev_pass) = existing
                    .map(|(_, p, _, _, _, c)| (c, p))
                    .unwrap_or_else(|| (now.clone(), None));
                (
                    encrypted,
                    algorithm.to_string(),
                    fingerprint.to_string(),
                    public_key.to_string(),
                    created,
                    prev_pass,
                )
            } else if let Some((kc, pc, a, fp, pk, c)) = existing {
                (kc, a, fp, pk, c, pc)
            } else {
                return Err(DbError::Validation(ValidationError::Invalid(
                    "新建私钥时必须提供 PEM / OpenSSH 私钥内容".into(),
                )));
            };

        let pass_cipher = if clear_passphrase {
            None
        } else if let Some(p) = passphrase.filter(|s| !s.is_empty()) {
            Some(self.vault.encrypt(p)?)
        } else {
            existing_pass
        };

        conn.execute(
            "INSERT INTO ssh_keys (
                id, name, algorithm, fingerprint, public_key,
                private_key_cipher, passphrase_cipher, notes, created_at, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
             ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                algorithm = excluded.algorithm,
                fingerprint = excluded.fingerprint,
                public_key = excluded.public_key,
                private_key_cipher = excluded.private_key_cipher,
                passphrase_cipher = excluded.passphrase_cipher,
                notes = excluded.notes,
                updated_at = excluded.updated_at",
            params![
                key_id,
                name,
                eff_alg,
                eff_fp,
                eff_pub,
                key_cipher,
                pass_cipher,
                notes,
                created_at,
                now,
            ],
        )?;
        drop(conn);
        self.get_ssh_key_meta(&key_id)
    }

    pub fn delete_ssh_key(&self, id: &str) -> Result<bool, DbError> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        tx.execute(
            "UPDATE hosts SET private_key_id = NULL WHERE private_key_id = ?1",
            params![id],
        )?;
        let count = tx.execute("DELETE FROM ssh_keys WHERE id = ?1", params![id])?;
        tx.commit()?;
        Ok(count > 0)
    }

    pub fn list_snippets(&self) -> Result<Vec<Snippet>, DbError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT id, name, group_name, command, description, auto_execute, favorite, updated_at
             FROM snippets
             ORDER BY favorite DESC, group_name COLLATE NOCASE ASC, name COLLATE NOCASE ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            let auto_raw: i64 = row.get(5)?;
            let fav_raw: i64 = row.get(6)?;
            Ok(Snippet {
                id: row.get(0)?,
                name: row.get(1)?,
                group: row.get(2)?,
                command: row.get(3)?,
                description: row.get(4)?,
                auto_execute: auto_raw != 0,
                favorite: fav_raw != 0,
                updated_at: row.get(7)?,
            })
        })?;
        let mut out = Vec::new();
        for r in rows {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn save_snippet(&self, input: &SnippetInput) -> Result<Snippet, DbError> {
        let name = input.name.trim();
        if name.is_empty() || name.chars().count() > 80 {
            return Err(DbError::Validation(ValidationError::Invalid(
                "命令片段名称长度需在 1–80 个字符之间".into(),
            )));
        }
        if input.command.trim().is_empty() || input.command.len() > 64 * 1024 {
            return Err(DbError::Validation(ValidationError::Invalid(
                "命令内容不能为空且不能超过 64 KiB".into(),
            )));
        }
        let now = Utc::now().to_rfc3339();
        let id = input
            .id
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        let group = input.group.trim().to_string();
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO snippets (
                id, name, group_name, command, description, auto_execute, favorite, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                group_name = excluded.group_name,
                command = excluded.command,
                description = excluded.description,
                auto_execute = excluded.auto_execute,
                favorite = excluded.favorite,
                updated_at = excluded.updated_at",
            params![
                id,
                name,
                group,
                input.command,
                input.description.trim(),
                i64::from(input.auto_execute),
                i64::from(input.favorite),
                now,
            ],
        )?;
        Ok(Snippet {
            id,
            name: name.to_string(),
            group,
            command: input.command.clone(),
            description: input.description.trim().to_string(),
            auto_execute: input.auto_execute,
            favorite: input.favorite,
            updated_at: now,
        })
    }

    pub fn delete_snippet(&self, id: &str) -> Result<bool, DbError> {
        let conn = self.conn.lock();
        let count = conn.execute("DELETE FROM snippets WHERE id = ?1", params![id])?;
        Ok(count > 0)
    }

    pub fn touch_host_last_used(&self, id: &str) -> Result<(), DbError> {
        let now = Utc::now().to_rfc3339();
        let conn = self.conn.lock();
        conn.execute(
            "UPDATE hosts SET last_used_at = ?2 WHERE id = ?1",
            params![id, now],
        )?;
        Ok(())
    }

    pub fn list_groups(&self) -> Result<Vec<HostGroup>, DbError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT id, name, color, updated_at FROM host_groups ORDER BY name COLLATE NOCASE ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(HostGroup {
                id: row.get(0)?,
                name: row.get(1)?,
                color: row.get(2)?,
                updated_at: row.get(3)?,
            })
        })?;
        let mut result = Vec::new();
        for row in rows {
            result.push(row?);
        }
        Ok(result)
    }

    pub fn save_group(&self, input: &HostGroupInput) -> Result<HostGroup, DbError> {
        let name = input.name.trim();
        if name.is_empty() || name.chars().count() > 60 {
            return Err(ValidationError::Invalid("分组名称长度需在 1–60 个字符之间".into()).into());
        }
        let color_raw = input.color.trim();
        let color = if color_raw.is_empty() {
            "#d4af63".to_string()
        } else if is_valid_hex_color(color_raw) {
            color_raw.to_string()
        } else {
            return Err(
                ValidationError::Invalid("分组颜色需为 6 位十六进制颜色值（如 #4F8CFF）".into())
                    .into(),
            );
        };
        let requested_id = input
            .id
            .clone()
            .map(|v| v.trim().to_string())
            .filter(|v| !v.is_empty());
        let now = Utc::now().to_rfc3339();
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let final_id = if let Some(id) = requested_id {
            tx.execute(
                "INSERT INTO host_groups (id, name, color, updated_at)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    color = excluded.color,
                    updated_at = excluded.updated_at",
                params![id, name, color, now],
            )?;
            tx.execute(
                "UPDATE hosts SET group_name = ?2 WHERE group_id = ?1",
                params![id, name],
            )?;
            id
        } else if let Some(existing_id) = tx
            .query_row(
                "SELECT id FROM host_groups WHERE name = ?1",
                params![name],
                |row| row.get::<_, String>(0),
            )
            .optional()?
        {
            tx.execute(
                "UPDATE host_groups SET color = ?2, updated_at = ?3 WHERE id = ?1",
                params![existing_id, color, now],
            )?;
            tx.execute(
                "UPDATE hosts SET group_id = ?1 WHERE group_id IS NULL AND group_name = ?2",
                params![existing_id, name],
            )?;
            existing_id
        } else {
            let new_id = Uuid::new_v4().to_string();
            tx.execute(
                "INSERT INTO host_groups (id, name, color, updated_at) VALUES (?1, ?2, ?3, ?4)",
                params![new_id, name, color, now],
            )?;
            tx.execute(
                "UPDATE hosts SET group_id = ?1 WHERE group_id IS NULL AND group_name = ?2",
                params![new_id, name],
            )?;
            new_id
        };
        tx.commit()?;
        Ok(HostGroup {
            id: final_id,
            name: name.to_string(),
            color,
            updated_at: now,
        })
    }

    pub fn delete_group(&self, id: &str) -> Result<bool, DbError> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let existing_name: Option<String> = tx
            .query_row(
                "SELECT name FROM host_groups WHERE id = ?1",
                params![id],
                |row| row.get(0),
            )
            .optional()?;
        if let Some(ref name) = existing_name {
            tx.execute(
                "UPDATE hosts SET group_id = NULL, group_name = ''
                 WHERE group_id = ?1 OR (group_id IS NULL AND group_name = ?2)",
                params![id, name],
            )?;
        } else {
            tx.execute(
                "UPDATE hosts SET group_id = NULL, group_name = '' WHERE group_id = ?1",
                params![id],
            )?;
        }
        tx.execute(
            "UPDATE tunnels SET group_id = NULL WHERE group_id = ?1",
            params![id],
        )?;
        tx.execute(
            "DELETE FROM group_sync_extras WHERE group_id = ?1",
            params![id],
        )?;
        let count = tx.execute("DELETE FROM host_groups WHERE id = ?1", params![id])?;
        tx.commit()?;
        Ok(count > 0)
    }

    pub fn list_tunnels(&self) -> Result<Vec<TunnelRule>, DbError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT id, name, host_id, group_id, tunnel_type, listen_host, listen_port,
                    dest_host, dest_port, dest_server_id, auto_reconnect, enabled, notes, updated_at
             FROM tunnels
             ORDER BY name COLLATE NOCASE ASC, listen_port ASC",
        )?;
        let rows = stmt.query_map([], map_tunnel_row)?;
        let mut result = Vec::new();
        for row in rows {
            result.push(row?);
        }
        Ok(result)
    }

    pub fn get_tunnel(&self, id: &str) -> Result<TunnelRule, DbError> {
        let conn = self.conn.lock();
        conn.query_row(
            "SELECT id, name, host_id, group_id, tunnel_type, listen_host, listen_port,
                    dest_host, dest_port, dest_server_id, auto_reconnect, enabled, notes, updated_at
             FROM tunnels WHERE id = ?1",
            params![id],
            map_tunnel_row,
        )
        .optional()?
        .ok_or_else(|| DbError::NotFound(format!("隧道 {id}")))
    }

    pub fn save_tunnel(&self, input: &TunnelRuleInput) -> Result<TunnelRule, DbError> {
        validate_tunnel_input(input, true)?;
        let now = Utc::now().to_rfc3339();
        let id = input
            .id
            .clone()
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        let name = input.name.trim().to_string();
        let host_id = input.host_id.trim().to_string();
        let group_id = input
            .group_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        let listen_host_raw = input.listen_host.trim();
        let listen_host = if listen_host_raw.is_empty() {
            "127.0.0.1".to_string()
        } else {
            normalize_ssh_host(listen_host_raw)
        };
        let (dest_host, dest_port) = match input.tunnel_type {
            TunnelType::Dynamic => (String::new(), 0u16),
            TunnelType::Local | TunnelType::Remote => {
                (normalize_ssh_host(&input.dest_host), input.dest_port)
            }
        };
        let dest_server_id = input.dest_server_id.trim().to_string();
        let notes = input.notes.trim().to_string();

        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO tunnels (
                id, name, host_id, group_id, tunnel_type, listen_host, listen_port,
                dest_host, dest_port, dest_server_id, auto_reconnect, enabled, notes, updated_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
             ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                host_id = excluded.host_id,
                group_id = excluded.group_id,
                tunnel_type = excluded.tunnel_type,
                listen_host = excluded.listen_host,
                listen_port = excluded.listen_port,
                dest_host = excluded.dest_host,
                dest_port = excluded.dest_port,
                dest_server_id = excluded.dest_server_id,
                auto_reconnect = excluded.auto_reconnect,
                enabled = excluded.enabled,
                notes = excluded.notes,
                updated_at = excluded.updated_at",
            params![
                id,
                name,
                host_id,
                group_id,
                input.tunnel_type.as_str(),
                listen_host,
                i64::from(input.listen_port),
                dest_host,
                i64::from(dest_port),
                dest_server_id,
                i64::from(input.auto_reconnect),
                i64::from(input.enabled),
                notes,
                now,
            ],
        )?;
        drop(conn);
        self.get_tunnel(&id)
    }

    pub fn delete_tunnel(&self, id: &str) -> Result<bool, DbError> {
        let conn = self.conn.lock();
        conn.execute("DELETE FROM tunnel_sync_extras WHERE tunnel_id = ?1", params![id])?;
        let count = conn.execute("DELETE FROM tunnels WHERE id = ?1", params![id])?;
        Ok(count > 0)
    }

    pub fn list_tunnel_sync_extras(&self) -> Result<HashMap<String, TunnelSyncExtrasRow>, DbError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT tunnel_id, raw_tunnel_type, unknown_extra_json FROM tunnel_sync_extras",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<String>>(1)?,
                row.get::<_, Option<String>>(2)?,
            ))
        })?;
        let mut map = HashMap::new();
        for row in rows {
            let (tunnel_id, raw_tunnel_type, unknown_extra_json) = row?;
            if raw_tunnel_type.is_some() || unknown_extra_json.is_some() {
                map.insert(
                    tunnel_id.clone(),
                    TunnelSyncExtrasRow {
                        tunnel_id,
                        raw_tunnel_type,
                        unknown_extra_json,
                    },
                );
            }
        }
        Ok(map)
    }

    pub fn list_db_known_hosts(&self) -> Result<Vec<KnownHostEntry>, DbError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT host_key, algorithm, fingerprint, updated_at
             FROM known_hosts
             ORDER BY updated_at DESC, host_key ASC",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok(KnownHostEntry {
                host_key: row.get(0)?,
                algorithm: row.get(1)?,
                fingerprint: row.get(2)?,
                source: "orbit".to_string(),
                updated_at: row.get(3)?,
            })
        })?;
        let mut result = Vec::new();
        for row in rows {
            result.push(row?);
        }
        Ok(result)
    }

    pub fn lookup_db_known_host(&self, host_key: &str) -> Result<Option<KnownHostEntry>, DbError> {
        let conn = self.conn.lock();
        conn.query_row(
            "SELECT host_key, algorithm, fingerprint, updated_at FROM known_hosts WHERE host_key = ?1",
            params![host_key],
            |row| {
                Ok(KnownHostEntry {
                    host_key: row.get(0)?,
                    algorithm: row.get(1)?,
                    fingerprint: row.get(2)?,
                    source: "orbit".to_string(),
                    updated_at: row.get(3)?,
                })
            },
        )
        .optional()
        .map_err(DbError::from)
    }

    pub fn upsert_db_known_host(
        &self,
        host_key: &str,
        algorithm: &str,
        fingerprint: &str,
    ) -> Result<(), DbError> {
        let now = Utc::now().to_rfc3339();
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO known_hosts (host_key, algorithm, fingerprint, updated_at)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(host_key) DO UPDATE SET
                algorithm = excluded.algorithm,
                fingerprint = excluded.fingerprint,
                updated_at = excluded.updated_at",
            params![host_key, algorithm, fingerprint, now],
        )?;
        Ok(())
    }

    pub fn remove_db_known_host(&self, host_key: &str) -> Result<bool, DbError> {
        let conn = self.conn.lock();
        let count = conn.execute("DELETE FROM known_hosts WHERE host_key = ?1", params![host_key])?;
        Ok(count > 0)
    }

    pub fn load_preferences(&self) -> Result<AppPreferences, DbError> {
        let conn = self.conn.lock();
        let raw: Option<String> = conn
            .query_row(
                "SELECT value_json FROM app_preferences WHERE key = 'app'",
                [],
                |row| row.get(0),
            )
            .optional()?;
        match raw {
            Some(json) => Ok(serde_json::from_str(&json).unwrap_or_default()),
            None => Ok(AppPreferences::default()),
        }
    }

    pub fn save_preferences(&self, prefs: &AppPreferences) -> Result<(), DbError> {
        let json = serde_json::to_string(prefs)?;
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO app_preferences (key, value_json) VALUES ('app', ?1)
             ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json",
            params![json],
        )?;
        Ok(())
    }

    /// Reads hosts and groups from an existing Electron `orbit.sqlite` without mutating it.
    pub fn import_legacy_electron_db(&self, legacy_path: &Path) -> Result<LegacyImportResult, DbError> {
        let legacy = Connection::open_with_flags(
            legacy_path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        let mut imported_hosts = 0usize;
        let mut skipped_hosts = 0usize;
        let mut imported_groups = 0usize;

        if table_exists(&legacy, "hosts")? {
            let mut stmt = legacy.prepare(
                "SELECT id, name, address, port, username, auth,
                        COALESCE(keepalive, 30), COALESCE(group_name, ''), COALESCE(notes, ''),
                        COALESCE(favorite, 0), COALESCE(updated_at, '')
                 FROM hosts",
            )?;
            let rows = stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, i64>(3)?,
                    row.get::<_, String>(4)?,
                    row.get::<_, String>(5)?,
                    row.get::<_, i64>(6)?,
                    row.get::<_, String>(7)?,
                    row.get::<_, String>(8)?,
                    row.get::<_, i64>(9)?,
                    row.get::<_, String>(10)?,
                ))
            })?;
            let conn = self.conn.lock();
            for row in rows {
                let Ok((id, name, address, port, username, auth, keepalive, group_name, notes, fav, updated_at)) =
                    row
                else {
                    skipped_hosts += 1;
                    continue;
                };
                let inserted = conn.execute(
                    "INSERT OR IGNORE INTO hosts (
                        id, name, address, port, username, auth, keepalive, group_name, notes,
                        favorite, secret_cipher, updated_at
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, NULL, ?11)",
                    params![
                        id,
                        name,
                        address,
                        port.clamp(1, 65535),
                        username,
                        AuthKind::from_db(&auth).as_str(),
                        keepalive.clamp(0, 3600),
                        group_name,
                        notes,
                        i64::from(fav != 0),
                        if updated_at.is_empty() {
                            Utc::now().to_rfc3339()
                        } else {
                            updated_at
                        },
                    ],
                )?;
                if inserted > 0 {
                    imported_hosts += 1;
                } else {
                    skipped_hosts += 1;
                }
            }
        }

        if table_exists(&legacy, "sync_groups")? {
            let mut stmt = legacy.prepare(
                "SELECT id, name, COALESCE(color, '#d4af63'), COALESCE(updated_at, '') FROM sync_groups",
            )?;
            let rows = stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                ))
            })?;
            let conn = self.conn.lock();
            for row in rows.flatten() {
                let updated = if row.3.is_empty() {
                    Utc::now().to_rfc3339()
                } else {
                    row.3
                };
                if conn.execute(
                    "INSERT OR IGNORE INTO host_groups (id, name, color, updated_at) VALUES (?1, ?2, ?3, ?4)",
                    params![row.0, row.1, row.2, updated],
                )? > 0
                {
                    imported_groups += 1;
                }
            }
        }

        {
            let conn = self.conn.lock();
            backfill_host_group_ids(&conn)?;
        }

        Ok(LegacyImportResult {
            imported_hosts,
            skipped_hosts,
            imported_groups,
        })
    }

    // ---- Cloud Sync Persistence ----

    pub fn get_sync_account(&self) -> Result<Option<SyncAccountRow>, DbError> {
        let conn = self.conn.lock();
        conn.query_row(
            "SELECT server_url, allow_insecure_http, email, remember_email, keep_signed_in,
                    auto_sync, write_mode, device_id, device_name, vault_id, key_version,
                    sync_passwords, sync_private_keys, last_revision, last_etag, last_sync_at,
                    pending_changes, read_only_remote_schema, remote_schema_version,
                    encrypted_refresh_token, encrypted_vault_key, base_doc_cipher,
                    doc_extra_json, preserved_tunnels_json
             FROM sync_account WHERE id = 1",
            [],
            map_sync_account_row,
        )
        .optional()
        .map_err(DbError::from)
    }

    pub fn upsert_sync_account(&self, patch: &SyncAccountPatch) -> Result<SyncAccountRow, DbError> {
        let existing = self.get_sync_account()?;
        let mut row = existing.unwrap_or_else(|| SyncAccountRow {
            server_url: String::new(),
            allow_insecure_http: false,
            email: String::new(),
            remember_email: true,
            keep_signed_in: false,
            auto_sync: true,
            write_mode: "realtime".to_string(),
            device_id: Uuid::new_v4().to_string(),
            device_name: "Orbit Desktop".to_string(),
            vault_id: None,
            key_version: 1,
            sync_passwords: false,
            sync_private_keys: false,
            last_revision: None,
            last_etag: None,
            last_sync_at: None,
            pending_changes: false,
            read_only_remote_schema: false,
            remote_schema_version: None,
            encrypted_refresh_token: None,
            encrypted_vault_key: None,
            base_doc_cipher: None,
            doc_extra_json: None,
            preserved_tunnels_json: None,
        });

        if let Some(v) = &patch.server_url {
            row.server_url = v.clone();
        }
        if let Some(v) = patch.allow_insecure_http {
            row.allow_insecure_http = v;
        }
        if let Some(v) = &patch.email {
            row.email = v.clone();
        }
        if let Some(v) = patch.remember_email {
            row.remember_email = v;
        }
        if let Some(v) = patch.keep_signed_in {
            row.keep_signed_in = v;
        }
        if let Some(v) = patch.auto_sync {
            row.auto_sync = v;
        }
        if let Some(v) = &patch.write_mode {
            row.write_mode = v.clone();
        }
        if let Some(v) = &patch.device_id {
            row.device_id = v.clone();
        }
        if let Some(v) = &patch.device_name {
            row.device_name = v.clone();
        }
        if let Some(v) = &patch.vault_id {
            row.vault_id = v.clone();
        }
        if let Some(v) = patch.key_version {
            row.key_version = v;
        }
        if let Some(v) = patch.sync_passwords {
            row.sync_passwords = v;
        }
        if let Some(v) = patch.sync_private_keys {
            row.sync_private_keys = v;
        }
        if let Some(v) = patch.pending_changes {
            row.pending_changes = v;
        }
        if let Some(v) = &patch.encrypted_refresh_token {
            row.encrypted_refresh_token = v.clone();
        }
        if let Some(v) = &patch.encrypted_vault_key {
            row.encrypted_vault_key = v.clone();
        }
        if patch.reset_sync_cursor {
            row.last_revision = None;
            row.last_etag = None;
            row.last_sync_at = None;
            row.pending_changes = false;
            row.read_only_remote_schema = false;
            row.remote_schema_version = None;
            row.base_doc_cipher = None;
            row.doc_extra_json = None;
            row.preserved_tunnels_json = None;
        }

        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO sync_account (
                id, server_url, allow_insecure_http, email, remember_email, keep_signed_in,
                auto_sync, write_mode, device_id, device_name, vault_id, key_version,
                sync_passwords, sync_private_keys, last_revision, last_etag, last_sync_at,
                pending_changes, read_only_remote_schema, remote_schema_version,
                encrypted_refresh_token, encrypted_vault_key, base_doc_cipher,
                doc_extra_json, preserved_tunnels_json
             ) VALUES (
                1, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11,
                ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22, ?23, ?24
             )
             ON CONFLICT(id) DO UPDATE SET
                server_url = excluded.server_url,
                allow_insecure_http = excluded.allow_insecure_http,
                email = excluded.email,
                remember_email = excluded.remember_email,
                keep_signed_in = excluded.keep_signed_in,
                auto_sync = excluded.auto_sync,
                write_mode = excluded.write_mode,
                device_id = excluded.device_id,
                device_name = excluded.device_name,
                vault_id = excluded.vault_id,
                key_version = excluded.key_version,
                sync_passwords = excluded.sync_passwords,
                sync_private_keys = excluded.sync_private_keys,
                last_revision = excluded.last_revision,
                last_etag = excluded.last_etag,
                last_sync_at = excluded.last_sync_at,
                pending_changes = excluded.pending_changes,
                read_only_remote_schema = excluded.read_only_remote_schema,
                remote_schema_version = excluded.remote_schema_version,
                encrypted_refresh_token = excluded.encrypted_refresh_token,
                encrypted_vault_key = excluded.encrypted_vault_key,
                base_doc_cipher = excluded.base_doc_cipher,
                doc_extra_json = excluded.doc_extra_json,
                preserved_tunnels_json = excluded.preserved_tunnels_json",
            params![
                row.server_url,
                i64::from(row.allow_insecure_http),
                row.email,
                i64::from(row.remember_email),
                i64::from(row.keep_signed_in),
                i64::from(row.auto_sync),
                row.write_mode,
                row.device_id,
                row.device_name,
                row.vault_id,
                i64::from(row.key_version),
                i64::from(row.sync_passwords),
                i64::from(row.sync_private_keys),
                row.last_revision,
                row.last_etag,
                row.last_sync_at,
                i64::from(row.pending_changes),
                i64::from(row.read_only_remote_schema),
                row.remote_schema_version.map(i64::from),
                row.encrypted_refresh_token,
                row.encrypted_vault_key,
                row.base_doc_cipher,
                row.doc_extra_json,
                row.preserved_tunnels_json,
            ],
        )?;
        Ok(row)
    }

    pub fn clear_sync_auth(&self) -> Result<Option<SyncAccountRow>, DbError> {
        let Some(existing) = self.get_sync_account()? else {
            return Ok(None);
        };
        let email = if existing.remember_email {
            existing.email
        } else {
            String::new()
        };
        let conn = self.conn.lock();
        conn.execute(
            "UPDATE sync_account SET
                email = ?1,
                encrypted_refresh_token = NULL,
                encrypted_vault_key = NULL
             WHERE id = 1",
            params![email],
        )?;
        drop(conn);
        self.get_sync_account()
    }

    pub fn clear_sync_account_all(&self) -> Result<(), DbError> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        tx.execute("DELETE FROM sync_account", [])?;
        tx.execute("DELETE FROM host_sync_extras", [])?;
        tx.execute("DELETE FROM group_sync_extras", [])?;
        tx.execute("DELETE FROM tunnel_sync_extras", [])?;
        tx.commit()?;
        Ok(())
    }

    pub fn mark_sync_pending(&self) -> Result<(), DbError> {
        let conn = self.conn.lock();
        conn.execute("UPDATE sync_account SET pending_changes = 1 WHERE id = 1", [])?;
        Ok(())
    }

    pub fn set_sync_read_only_schema(&self, remote_version: u32) -> Result<(), DbError> {
        let conn = self.conn.lock();
        conn.execute(
            "UPDATE sync_account SET read_only_remote_schema = 1, remote_schema_version = ?1 WHERE id = 1",
            params![i64::from(remote_version)],
        )?;
        Ok(())
    }

    pub fn clear_sync_read_only_schema(&self) -> Result<(), DbError> {
        let conn = self.conn.lock();
        conn.execute(
            "UPDATE sync_account SET read_only_remote_schema = 0, remote_schema_version = NULL WHERE id = 1",
            [],
        )?;
        Ok(())
    }

    pub fn record_sync_checkpoint(
        &self,
        revision: Option<&str>,
        etag: Option<&str>,
        base_doc_json: Option<&str>,
        doc_extra_json: Option<&str>,
        preserved_tunnels_json: Option<&str>,
        key_version: Option<u32>,
        sync_passwords: Option<bool>,
    ) -> Result<(), DbError> {
        let base_cipher = match base_doc_json.filter(|s| !s.is_empty()) {
            Some(json) if self.vault.status().available => Some(self.vault.encrypt(json)?),
            _ => None,
        };
        let now = Utc::now().to_rfc3339();
        let conn = self.conn.lock();
        conn.execute(
            "UPDATE sync_account SET
                last_revision = COALESCE(?1, last_revision),
                last_etag = COALESCE(?2, last_etag),
                last_sync_at = ?3,
                base_doc_cipher = COALESCE(?4, base_doc_cipher),
                doc_extra_json = ?5,
                preserved_tunnels_json = ?6,
                key_version = COALESCE(?7, key_version),
                sync_passwords = COALESCE(?8, sync_passwords),
                pending_changes = 0,
                read_only_remote_schema = 0
             WHERE id = 1",
            params![
                revision,
                etag,
                now,
                base_cipher,
                doc_extra_json,
                preserved_tunnels_json,
                key_version.map(i64::from),
                sync_passwords.map(i64::from),
            ],
        )?;
        Ok(())
    }

    pub fn list_host_secret_plaintexts(&self) -> Result<HashMap<String, String>, DbError> {
        let blobs: Vec<(String, Vec<u8>)> = {
            let conn = self.conn.lock();
            let mut stmt =
                conn.prepare("SELECT id, secret_cipher FROM hosts WHERE secret_cipher IS NOT NULL")?;
            let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
            let mut list = Vec::new();
            for row in rows {
                list.push(row?);
            }
            list
        };
        let mut out = HashMap::new();
        if !self.vault.status().available {
            return Ok(out);
        }
        for (id, blob) in blobs {
            if !blob.is_empty() {
                if let Ok(plain) = self.vault.decrypt(&blob) {
                    if !plain.is_empty() {
                        out.insert(id, plain);
                    }
                }
            }
        }
        Ok(out)
    }

    pub fn list_host_sync_extras(&self) -> Result<HashMap<String, HostSyncExtrasRow>, DbError> {
        let rows_raw: Vec<(String, Option<String>, Option<String>, Option<String>, Option<Vec<u8>>)> = {
            let conn = self.conn.lock();
            let mut stmt = conn.prepare(
                "SELECT host_id, raw_auth_type, server_extra_json, profile_extra_json, secrets_cipher
                 FROM host_sync_extras",
            )?;
            let rows = stmt.query_map([], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?))
            })?;
            let mut list = Vec::new();
            for r in rows {
                list.push(r?);
            }
            list
        };
        let can_decrypt = self.vault.status().available;
        let mut map = HashMap::new();
        for (host_id, raw_auth_type, server_extra_json, profile_extra_json, secrets_cipher) in rows_raw
        {
            let secrets_json = match secrets_cipher {
                Some(blob) if !blob.is_empty() && can_decrypt => self.vault.decrypt(&blob).ok(),
                _ => None,
            };
            map.insert(
                host_id.clone(),
                HostSyncExtrasRow {
                    host_id,
                    raw_auth_type,
                    server_extra_json,
                    profile_extra_json,
                    secrets_json,
                },
            );
        }
        Ok(map)
    }

    pub fn list_group_sync_extras(&self) -> Result<HashMap<String, String>, DbError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare("SELECT group_id, unknown_extra_json FROM group_sync_extras")?;
        let rows = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, Option<String>>(1)?)))?;
        let mut map = HashMap::new();
        for row in rows {
            let (id, extra) = row?;
            if let Some(json) = extra {
                map.insert(id, json);
            }
        }
        Ok(map)
    }

    pub fn apply_sync_commit(&self, commit: &SyncCommitPayload) -> Result<(), DbError> {
        let vault_available = self.vault.status().available;
        let mut encrypted_passwords: HashMap<String, Option<Vec<u8>>> = HashMap::new();
        let mut encrypted_extra_secrets: HashMap<String, Option<Vec<u8>>> = HashMap::new();

        for row in &commit.hosts {
            if row.password_touched {
                let blob = match row.plaintext_password.as_deref().filter(|s| !s.is_empty()) {
                    Some(pw) => {
                        if !vault_available {
                            return Err(DbError::Vault(VaultError::Unavailable));
                        }
                        Some(self.vault.encrypt(pw)?)
                    }
                    None => None,
                };
                encrypted_passwords.insert(row.host.id.clone(), blob);
            }
            let extra_blob = match row.extras.secrets_json.as_deref().filter(|s| !s.is_empty()) {
                Some(sec) if vault_available => Some(self.vault.encrypt(sec)?),
                _ => None,
            };
            encrypted_extra_secrets.insert(row.host.id.clone(), extra_blob);
        }

        let base_doc_cipher = match commit.base_doc_json.as_deref().filter(|s| !s.is_empty()) {
            Some(json) if vault_available => Some(self.vault.encrypt(json)?),
            _ => None,
        };

        let now = Utc::now().to_rfc3339();
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;

        for del_id in &commit.deleted_host_ids {
            tx.execute("DELETE FROM hosts WHERE id = ?1", params![del_id])?;
            tx.execute(
                "DELETE FROM host_sync_extras WHERE host_id = ?1",
                params![del_id],
            )?;
        }

        for row in &commit.hosts {
            let h = &row.host;
            let existing_cipher: Option<Vec<u8>> = tx
                .query_row(
                    "SELECT secret_cipher FROM hosts WHERE id = ?1",
                    params![h.id],
                    |r| r.get(0),
                )
                .optional()?
                .flatten();

            let next_cipher = if row.password_touched {
                encrypted_passwords.get(&h.id).cloned().flatten()
            } else {
                existing_cipher
            };

            tx.execute(
                "INSERT INTO hosts (
                    id, name, address, port, username, auth, keepalive, group_id, group_name, notes,
                    favorite, secret_cipher, last_used_at, updated_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
                 ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    address = excluded.address,
                    port = excluded.port,
                    username = excluded.username,
                    auth = excluded.auth,
                    keepalive = excluded.keepalive,
                    group_id = excluded.group_id,
                    group_name = excluded.group_name,
                    secret_cipher = excluded.secret_cipher,
                    updated_at = excluded.updated_at",
                params![
                    h.id,
                    h.name,
                    h.address,
                    i64::from(h.port),
                    h.username,
                    h.auth.as_str(),
                    i64::from(h.keepalive),
                    h.group_id,
                    h.group,
                    h.notes,
                    i64::from(h.favorite),
                    next_cipher,
                    h.last_used_at,
                    h.updated_at,
                ],
            )?;

            let sec_blob = encrypted_extra_secrets.get(&h.id).cloned().flatten();
            tx.execute(
                "INSERT INTO host_sync_extras (
                    host_id, raw_auth_type, server_extra_json, profile_extra_json, secrets_cipher
                 ) VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(host_id) DO UPDATE SET
                    raw_auth_type = excluded.raw_auth_type,
                    server_extra_json = excluded.server_extra_json,
                    profile_extra_json = excluded.profile_extra_json,
                    secrets_cipher = excluded.secrets_cipher",
                params![
                    h.id,
                    row.extras.raw_auth_type,
                    row.extras.server_extra_json,
                    row.extras.profile_extra_json,
                    sec_blob,
                ],
            )?;
        }

        // Reconcile groups cleanly without UNIQUE(name) conflicts
        tx.execute("DELETE FROM host_groups", [])?;
        tx.execute("DELETE FROM group_sync_extras", [])?;
        for g in &commit.groups {
            tx.execute(
                "INSERT OR REPLACE INTO host_groups (id, name, color, updated_at)
                 VALUES (?1, ?2, ?3, ?4)",
                params![g.group.id, g.group.name, g.group.color, g.group.updated_at],
            )?;
            if let Some(extra) = &g.unknown_extra_json {
                tx.execute(
                    "INSERT INTO group_sync_extras (group_id, unknown_extra_json) VALUES (?1, ?2)",
                    params![g.group.id, extra],
                )?;
            }
        }

        for del_id in &commit.deleted_tunnel_ids {
            tx.execute("DELETE FROM tunnels WHERE id = ?1", params![del_id])?;
            tx.execute(
                "DELETE FROM tunnel_sync_extras WHERE tunnel_id = ?1",
                params![del_id],
            )?;
        }
        for row in &commit.tunnels {
            let t = &row.tunnel;
            tx.execute(
                "INSERT INTO tunnels (
                    id, name, host_id, group_id, tunnel_type, listen_host, listen_port,
                    dest_host, dest_port, dest_server_id, auto_reconnect, enabled, notes, updated_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
                 ON CONFLICT(id) DO UPDATE SET
                    name = excluded.name,
                    host_id = excluded.host_id,
                    group_id = excluded.group_id,
                    tunnel_type = excluded.tunnel_type,
                    listen_host = excluded.listen_host,
                    listen_port = excluded.listen_port,
                    dest_host = excluded.dest_host,
                    dest_port = excluded.dest_port,
                    dest_server_id = excluded.dest_server_id,
                    auto_reconnect = excluded.auto_reconnect,
                    enabled = excluded.enabled,
                    updated_at = excluded.updated_at",
                params![
                    t.id,
                    t.name,
                    t.host_id,
                    t.group_id,
                    t.tunnel_type.as_str(),
                    t.listen_host,
                    i64::from(t.listen_port),
                    t.dest_host,
                    i64::from(t.dest_port),
                    t.dest_server_id,
                    i64::from(t.auto_reconnect),
                    i64::from(t.enabled),
                    t.notes,
                    t.updated_at,
                ],
            )?;
            if row.raw_tunnel_type.is_some() || row.unknown_extra_json.is_some() {
                tx.execute(
                    "INSERT INTO tunnel_sync_extras (tunnel_id, raw_tunnel_type, unknown_extra_json)
                     VALUES (?1, ?2, ?3)
                     ON CONFLICT(tunnel_id) DO UPDATE SET
                        raw_tunnel_type = excluded.raw_tunnel_type,
                        unknown_extra_json = excluded.unknown_extra_json",
                    params![t.id, row.raw_tunnel_type, row.unknown_extra_json],
                )?;
            } else {
                tx.execute(
                    "DELETE FROM tunnel_sync_extras WHERE tunnel_id = ?1",
                    params![t.id],
                )?;
            }
        }

        for fp in &commit.fingerprints {
            tx.execute(
                "INSERT OR IGNORE INTO known_hosts (host_key, algorithm, fingerprint, updated_at)
                 VALUES (?1, 'sync', ?2, ?3)",
                params![fp.host_key, fp.fingerprint, now],
            )?;
        }

        tx.execute(
            "UPDATE sync_account SET
                sync_passwords = ?1,
                sync_private_keys = ?2,
                last_revision = ?3,
                last_etag = ?4,
                last_sync_at = ?5,
                pending_changes = 0,
                read_only_remote_schema = 0,
                remote_schema_version = NULL,
                base_doc_cipher = COALESCE(?6, base_doc_cipher),
                doc_extra_json = ?7,
                preserved_tunnels_json = ?8
             WHERE id = 1",
            params![
                i64::from(commit.sync_passwords),
                i64::from(commit.sync_private_keys),
                commit.revision,
                commit.etag,
                now,
                base_doc_cipher,
                commit.doc_extra_json,
                commit.preserved_tunnels_json,
            ],
        )?;

        tx.commit()?;
        Ok(())
    }
}

fn map_sync_account_row(row: &rusqlite::Row<'_>) -> Result<SyncAccountRow, rusqlite::Error> {
    let key_version: i64 = row.get(10)?;
    let remote_schema: Option<i64> = row.get(18)?;
    Ok(SyncAccountRow {
        server_url: row.get(0)?,
        allow_insecure_http: row.get::<_, i64>(1)? != 0,
        email: row.get(2)?,
        remember_email: row.get::<_, i64>(3)? != 0,
        keep_signed_in: row.get::<_, i64>(4)? != 0,
        auto_sync: row.get::<_, i64>(5)? != 0,
        write_mode: row.get(6)?,
        device_id: row.get(7)?,
        device_name: row.get(8)?,
        vault_id: row.get(9)?,
        key_version: u32::try_from(key_version).unwrap_or(1),
        sync_passwords: row.get::<_, i64>(11)? != 0,
        sync_private_keys: row.get::<_, i64>(12)? != 0,
        last_revision: row.get(13)?,
        last_etag: row.get(14)?,
        last_sync_at: row.get(15)?,
        pending_changes: row.get::<_, i64>(16)? != 0,
        read_only_remote_schema: row.get::<_, i64>(17)? != 0,
        remote_schema_version: remote_schema.and_then(|v| u32::try_from(v).ok()),
        encrypted_refresh_token: row.get(19)?,
        encrypted_vault_key: row.get(20)?,
        base_doc_cipher: row.get(21)?,
        doc_extra_json: row.get(22)?,
        preserved_tunnels_json: row.get(23)?,
    })
}

#[cfg(unix)]
fn restrict_unix_mode(path: &Path, mode: u32) {
    use std::os::unix::fs::PermissionsExt;

    if path.exists() {
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode));
    }
}

pub fn default_legacy_electron_db_path() -> Option<PathBuf> {
    #[cfg(target_os = "android")]
    {
        None
    }
    #[cfg(not(target_os = "android"))]
    {
        dirs::config_dir().map(|dir| dir.join("graphite-orbit").join("orbit.sqlite"))
    }
}

fn table_exists(conn: &Connection, table: &str) -> Result<bool, rusqlite::Error> {
    let exists: Option<i64> = conn
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1",
            params![table],
            |row| row.get(0),
        )
        .optional()?;
    Ok(exists.is_some())
}

fn migrate_preserved_tunnels_once(conn: &Connection) -> Result<(), DbError> {
    let migrated: Option<String> = conn
        .query_row(
            "SELECT value_json FROM app_preferences WHERE key = 'tunnels_migrated_v1'",
            [],
            |row| row.get(0),
        )
        .optional()?;
    if migrated.is_some() {
        return Ok(());
    }
    let existing_count: i64 = conn.query_row("SELECT COUNT(*) FROM tunnels", [], |row| row.get(0))?;
    if existing_count == 0 {
        let raw: Option<String> = conn
            .query_row(
                "SELECT preserved_tunnels_json FROM sync_account WHERE id = 1",
                [],
                |row| row.get(0),
            )
            .optional()?
            .flatten();
        if let Some(json_str) = raw.filter(|s| !s.trim().is_empty()) {
            if let Ok(items) = serde_json::from_str::<Vec<serde_json::Value>>(&json_str) {
                let now = Utc::now().to_rfc3339();
                for item in items {
                    let Some(obj) = item.as_object() else {
                        continue;
                    };
                    let id = obj.get("id").and_then(|v| v.as_str()).unwrap_or("").trim();
                    if id.is_empty() {
                        continue;
                    }
                    let name = obj
                        .get("name")
                        .and_then(|v| v.as_str())
                        .unwrap_or("未命名隧道")
                        .trim();
                    let host_id = obj
                        .get("serverId")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim();
                    let group_id = obj
                        .get("groupId")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    let tunnel_type = TunnelType::from_db(
                        obj.get("type").and_then(|v| v.as_str()).unwrap_or("L"),
                    );
                    let listen_host = obj
                        .get("listenHost")
                        .and_then(|v| v.as_str())
                        .unwrap_or("127.0.0.1");
                    let listen_port = obj
                        .get("listenPort")
                        .and_then(|v| v.as_i64())
                        .unwrap_or(0)
                        .clamp(0, 65535);
                    let dest_host = obj
                        .get("destHost")
                        .and_then(|v| v.as_str())
                        .unwrap_or("127.0.0.1");
                    let dest_port = obj
                        .get("destPort")
                        .and_then(|v| v.as_i64())
                        .unwrap_or(0)
                        .clamp(0, 65535);
                    let dest_server_id = obj
                        .get("destServerId")
                        .and_then(|v| v.as_str())
                        .unwrap_or("");
                    let auto_reconnect = obj
                        .get("autoReconnect")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(true);
                    let enabled = obj
                        .get("enabled")
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    let _ = conn.execute(
                        "INSERT OR IGNORE INTO tunnels (
                            id, name, host_id, group_id, tunnel_type, listen_host, listen_port,
                            dest_host, dest_port, dest_server_id, auto_reconnect, enabled, notes, updated_at
                         ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, '', ?13)",
                        params![
                            id,
                            name,
                            host_id,
                            group_id,
                            tunnel_type.as_str(),
                            listen_host,
                            listen_port,
                            dest_host,
                            dest_port,
                            dest_server_id,
                            i64::from(auto_reconnect),
                            i64::from(enabled),
                            now,
                        ],
                    );
                }
            }
        }
    }
    conn.execute(
        "INSERT OR REPLACE INTO app_preferences (key, value_json) VALUES ('tunnels_migrated_v1', 'true')",
        [],
    )?;
    Ok(())
}

fn map_tunnel_row(row: &rusqlite::Row<'_>) -> Result<TunnelRule, rusqlite::Error> {
    let type_raw: String = row.get(4)?;
    let listen_port_raw: i64 = row.get(6)?;
    let dest_port_raw: i64 = row.get(8)?;
    let auto_reconnect_raw: i64 = row.get(10)?;
    let enabled_raw: i64 = row.get(11)?;
    Ok(TunnelRule {
        id: row.get(0)?,
        name: row.get(1)?,
        host_id: row.get(2)?,
        group_id: row.get(3)?,
        tunnel_type: TunnelType::from_db(&type_raw),
        listen_host: row.get(5)?,
        listen_port: u16::try_from(listen_port_raw).unwrap_or(0),
        dest_host: row.get(7)?,
        dest_port: u16::try_from(dest_port_raw).unwrap_or(0),
        dest_server_id: row.get(9)?,
        auto_reconnect: auto_reconnect_raw != 0,
        enabled: enabled_raw != 0,
        notes: row.get(12)?,
        updated_at: row.get(13)?,
    })
}

fn table_has_column(conn: &Connection, table: &str, column: &str) -> Result<bool, rusqlite::Error> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let name: String = row.get(1)?;
        if name == column {
            return Ok(true);
        }
    }
    Ok(false)
}

fn is_valid_hex_color(s: &str) -> bool {
    let bytes = s.as_bytes();
    bytes.len() == 7 && bytes[0] == b'#' && bytes[1..].iter().all(|b| b.is_ascii_hexdigit())
}

fn resolve_or_create_host_group(
    conn: &Connection,
    requested_group_id: Option<&str>,
    typed_name: &str,
    now: &str,
) -> Result<(Option<String>, String), DbError> {
    let clean_id = requested_group_id
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let clean_name = typed_name.trim();

    if let Some(gid) = clean_id {
        if let Some(existing_name) = conn
            .query_row(
                "SELECT name FROM host_groups WHERE id = ?1",
                params![gid],
                |row| row.get::<_, String>(0),
            )
            .optional()?
        {
            if clean_name.is_empty() || clean_name == existing_name {
                return Ok((Some(gid.to_string()), existing_name));
            }
        }
    }

    if clean_name.is_empty() {
        return Ok((None, String::new()));
    }

    if let Some(existing_id) = conn
        .query_row(
            "SELECT id FROM host_groups WHERE name = ?1",
            params![clean_name],
            |row| row.get::<_, String>(0),
        )
        .optional()?
    {
        return Ok((Some(existing_id), clean_name.to_string()));
    }

    let new_id = Uuid::new_v4().to_string();
    conn.execute(
        "INSERT INTO host_groups (id, name, color, updated_at) VALUES (?1, ?2, '#d4af63', ?3)",
        params![new_id, clean_name, now],
    )?;
    Ok((Some(new_id), clean_name.to_string()))
}

fn backfill_host_group_ids(conn: &Connection) -> Result<(), DbError> {
    let now = Utc::now().to_rfc3339();
    // Clear dangling group_id values whose referenced group no longer exists.
    conn.execute(
        "UPDATE hosts SET group_id = NULL
         WHERE group_id IS NOT NULL
           AND group_id NOT IN (SELECT id FROM host_groups)",
        [],
    )?;
    let pending: Vec<(String, String)> = {
        let mut stmt = conn.prepare(
            "SELECT id, group_name FROM hosts
             WHERE group_id IS NULL AND TRIM(group_name) != ''",
        )?;
        let rows = stmt.query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })?;
        let mut list = Vec::new();
        for r in rows {
            list.push(r?);
        }
        list
    };
    for (host_id, raw_name) in pending {
        let (gid, canonical_name) = resolve_or_create_host_group(conn, None, &raw_name, &now)?;
        conn.execute(
            "UPDATE hosts SET group_id = ?2, group_name = ?3 WHERE id = ?1",
            params![host_id, gid, canonical_name],
        )?;
    }
    // Keep cached group_name aligned with host_groups.name for linked hosts.
    conn.execute(
        "UPDATE hosts
         SET group_name = (SELECT name FROM host_groups WHERE host_groups.id = hosts.group_id)
         WHERE group_id IS NOT NULL",
        [],
    )?;
    Ok(())
}

fn ensure_hosts_group_id_and_backfill(conn: &Connection) -> Result<(), DbError> {
    if !table_has_column(conn, "hosts", "group_id")? {
        conn.execute("ALTER TABLE hosts ADD COLUMN group_id TEXT", [])?;
    }
    backfill_host_group_ids(conn)?;
    Ok(())
}

fn ensure_hosts_key_jump_proxy_schema(conn: &Connection) -> Result<(), DbError> {
    // If legacy hosts table has `CHECK (auth IN ('password', 'agent'))`, rebuild it to allow `'key'`.
    let table_sql: Option<String> = conn
        .query_row(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'hosts'",
            [],
            |r| r.get(0),
        )
        .optional()?;
    let needs_auth_rebuild = table_sql
        .as_deref()
        .is_some_and(|s| s.contains("CHECK") && !s.contains("'key'"));

    if needs_auth_rebuild {
        conn.execute_batch(
            r#"
            BEGIN IMMEDIATE;
            CREATE TABLE hosts_migrated (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                address TEXT NOT NULL,
                port INTEGER NOT NULL DEFAULT 22,
                username TEXT NOT NULL,
                auth TEXT NOT NULL CHECK (auth IN ('password', 'agent', 'key')),
                private_key_id TEXT,
                jump_host_id TEXT,
                proxy_type TEXT NOT NULL DEFAULT 'none',
                proxy_host TEXT NOT NULL DEFAULT '',
                proxy_port INTEGER NOT NULL DEFAULT 0,
                proxy_username TEXT NOT NULL DEFAULT '',
                proxy_password_cipher BLOB,
                keepalive INTEGER NOT NULL DEFAULT 30,
                group_id TEXT,
                group_name TEXT NOT NULL DEFAULT '',
                notes TEXT NOT NULL DEFAULT '',
                favorite INTEGER NOT NULL DEFAULT 0,
                secret_cipher BLOB,
                last_used_at TEXT,
                updated_at TEXT NOT NULL
            );
            INSERT INTO hosts_migrated (
                id, name, address, port, username, auth, keepalive, group_id, group_name,
                notes, favorite, secret_cipher, last_used_at, updated_at
            )
            SELECT
                id, name, address, port, username, auth, keepalive, group_id, group_name,
                notes, favorite, secret_cipher, last_used_at, updated_at
            FROM hosts;
            DROP TABLE hosts;
            ALTER TABLE hosts_migrated RENAME TO hosts;
            COMMIT;
            "#,
        )?;
        return Ok(());
    }

    if !table_has_column(conn, "hosts", "private_key_id")? {
        conn.execute("ALTER TABLE hosts ADD COLUMN private_key_id TEXT", [])?;
    }
    if !table_has_column(conn, "hosts", "jump_host_id")? {
        conn.execute("ALTER TABLE hosts ADD COLUMN jump_host_id TEXT", [])?;
    }
    if !table_has_column(conn, "hosts", "proxy_type")? {
        conn.execute("ALTER TABLE hosts ADD COLUMN proxy_type TEXT NOT NULL DEFAULT 'none'", [])?;
    }
    if !table_has_column(conn, "hosts", "proxy_host")? {
        conn.execute("ALTER TABLE hosts ADD COLUMN proxy_host TEXT NOT NULL DEFAULT ''", [])?;
    }
    if !table_has_column(conn, "hosts", "proxy_port")? {
        conn.execute("ALTER TABLE hosts ADD COLUMN proxy_port INTEGER NOT NULL DEFAULT 0", [])?;
    }
    if !table_has_column(conn, "hosts", "proxy_username")? {
        conn.execute("ALTER TABLE hosts ADD COLUMN proxy_username TEXT NOT NULL DEFAULT ''", [])?;
    }
    if !table_has_column(conn, "hosts", "proxy_password_cipher")? {
        conn.execute("ALTER TABLE hosts ADD COLUMN proxy_password_cipher BLOB", [])?;
    }
    Ok(())
}

fn ensure_tunnel_sync_extras_raw_type(conn: &Connection) -> Result<(), DbError> {
    if !table_has_column(conn, "tunnel_sync_extras", "raw_tunnel_type")? {
        conn.execute(
            "ALTER TABLE tunnel_sync_extras ADD COLUMN raw_tunnel_type TEXT",
            [],
        )?;
    }
    Ok(())
}

fn map_ssh_key_row(row: &rusqlite::Row<'_>) -> Result<SshKeyMeta, rusqlite::Error> {
    let has_pass_raw: i64 = row.get(5)?;
    Ok(SshKeyMeta {
        id: row.get(0)?,
        name: row.get(1)?,
        algorithm: row.get(2)?,
        fingerprint: row.get(3)?,
        public_key: row.get(4)?,
        has_passphrase: has_pass_raw != 0,
        notes: row.get(6)?,
        created_at: row.get(7)?,
        updated_at: row.get(8)?,
    })
}

fn map_host_row(row: &rusqlite::Row<'_>) -> Result<Host, rusqlite::Error> {
    let port_raw: i64 = row.get(3)?;
    let auth_raw: String = row.get(5)?;
    let keepalive_raw: i64 = row.get(6)?;
    let favorite_raw: i64 = row.get(10)?;
    let has_password_raw: i64 = row.get(11)?;
    let proxy_port_raw: i64 = row.get(18)?;
    let has_proxy_password_raw: i64 = row.get(20)?;
    Ok(Host {
        id: row.get(0)?,
        name: row.get(1)?,
        address: row.get(2)?,
        port: u16::try_from(port_raw).unwrap_or(22),
        username: row.get(4)?,
        auth: AuthKind::from_db(&auth_raw),
        private_key_id: row.get(14)?,
        jump_host_id: row.get(15)?,
        proxy_type: row.get(16)?,
        proxy_host: row.get(17)?,
        proxy_port: u16::try_from(proxy_port_raw).unwrap_or(0),
        proxy_username: row.get(19)?,
        has_proxy_password: has_proxy_password_raw != 0,
        keepalive: u32::try_from(keepalive_raw).unwrap_or(30),
        group_id: row.get(7)?,
        group: row.get(8)?,
        notes: row.get(9)?,
        favorite: favorite_raw != 0,
        has_password: has_password_raw != 0,
        last_used_at: row.get(12)?,
        updated_at: row.get(13)?,
    })
}
