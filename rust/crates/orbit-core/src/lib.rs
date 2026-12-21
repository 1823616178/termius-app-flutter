pub mod db;
pub mod diagnostics;
pub mod known_hosts;
pub mod models;
pub mod monitor;
pub mod ssh_config;
pub mod terminal;
pub mod tmux;
pub mod validation;
pub mod vault;

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use tempfile::tempdir;

    use crate::db::OrbitDb;
    use crate::known_hosts::{
        append_openssh_known_host, fingerprint_from_key_bytes, list_openssh_known_hosts,
        lookup_openssh_known_host, match_openssh_host_pattern, remove_openssh_known_host,
    };
    use crate::models::{AuthKind, HostGroupInput, HostInput, SftpEntryKind};
    use crate::validation::{
        format_unix_permissions, join_remote_posix_path, normalize_remote_posix_path,
        parent_remote_posix_path, sanitize_download_filename, validate_host_input,
    };
    #[cfg(windows)]
    use crate::vault::{SecretVault, SystemVault};
    use crate::vault::TestVault;

    fn sample_host() -> HostInput {
        HostInput {
            id: None,
            name: "prod-db".into(),
            address: "10.0.1.12".into(),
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
            group_id: None,
            group: "Production".into(),
            notes: "primary".into(),
            favorite: true,
            password: Some("SuperSecret!42".into()),
            save_password: true,
            clear_password: false,
        }
    }

    #[test]
    fn validates_host_input_and_rejects_bad_addresses() {
        assert!(validate_host_input(&sample_host()).is_ok());
        let mut bad = sample_host();
        bad.address = "root@10.0.1.12".into();
        assert!(validate_host_input(&bad).is_err());

        let mut conflict = sample_host();
        conflict.clear_password = true;
        assert!(validate_host_input(&conflict).is_err());
    }

    #[test]
    fn crud_hosts_groups_known_hosts_and_secret_roundtrip() {
        let dir = tempdir().unwrap();
        let db = OrbitDb::open(&dir.path().join("orbit.sqlite"), Arc::new(TestVault)).unwrap();

        let saved = db.save_host(&sample_host()).unwrap();
        assert!(saved.has_password);
        assert_eq!(db.get_host_password(&saved.id).unwrap().as_deref(), Some("SuperSecret!42"));

        // Clearing password removes stored secret.
        let mut clear = sample_host();
        clear.id = Some(saved.id.clone());
        clear.password = None;
        clear.save_password = false;
        clear.clear_password = true;
        let cleared = db.save_host(&clear).unwrap();
        assert!(!cleared.has_password);
        assert_eq!(db.get_host_password(&saved.id).unwrap(), None);

        let group = db
            .save_group(&HostGroupInput {
                id: None,
                name: "Production".into(),
                color: "#5ec4a6".into(),
            })
            .unwrap();
        assert_eq!(db.list_groups().unwrap().len(), 1);
        assert!(db.delete_group(&group.id).unwrap());

        db.upsert_db_known_host("10.0.1.12", "ssh-ed25519", "SHA256:abc123")
            .unwrap();
        assert_eq!(db.list_db_known_hosts().unwrap().len(), 1);
        assert!(db.remove_db_known_host("10.0.1.12").unwrap());
        assert!(db.delete_host(&saved.id).unwrap());
    }

    #[cfg(windows)]
    #[test]
    fn windows_dpapi_vault_roundtrips_secrets() {
        let vault = SystemVault::new();
        assert!(vault.status().available);
        let cipher = vault.encrypt("OrbitDPAPI!2026").unwrap();
        assert_ne!(cipher, b"OrbitDPAPI!2026");
        assert_eq!(vault.decrypt(&cipher).unwrap(), "OrbitDPAPI!2026");
    }

    #[cfg(unix)]
    #[test]
    fn unix_db_sets_owner_only_permissions() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempdir().unwrap();
        let data_dir = dir.path().join("orbit-flutter");
        let db_path = data_dir.join("orbit.sqlite");
        let _db = OrbitDb::open(&db_path, Arc::new(TestVault)).unwrap();

        let dir_mode = std::fs::metadata(&data_dir).unwrap().permissions().mode() & 0o777;
        let db_mode = std::fs::metadata(&db_path).unwrap().permissions().mode() & 0o777;
        assert_eq!(dir_mode, 0o700);
        assert_eq!(db_mode, 0o600);
    }

    #[test]
    fn openssh_known_hosts_read_write_match_and_remove() {
        let dir = tempdir().unwrap();
        let kh = dir.path().join("known_hosts");
        let fake_key = b"ssh-ed25519-fake-public-key-bytes-0123456789";
        let expected_fp = fingerprint_from_key_bytes(fake_key).unwrap();
        append_openssh_known_host(&kh, "192.168.1.9", 2222, "ssh-ed25519", fake_key).unwrap();

        let matched = lookup_openssh_known_host(
            "192.168.1.9",
            2222,
            Some(&expected_fp),
            Some("ssh-ed25519"),
            &[kh.clone()],
        )
        .unwrap();
        assert_eq!(matched.fingerprint, expected_fp);
        assert_eq!(list_openssh_known_hosts(&kh).len(), 1);
        assert!(match_openssh_host_pattern("*.example.com,!bad.example.com", "ok.example.com", 22));
        assert!(!match_openssh_host_pattern("*.example.com,!bad.example.com", "bad.example.com", 22));

        assert!(remove_openssh_known_host(&kh, "[192.168.1.9]:2222").unwrap());
        assert!(list_openssh_known_hosts(&kh).is_empty());
    }

    #[test]
    fn sftp_path_and_filename_helpers_match_spec() {
        assert_eq!(normalize_remote_posix_path("/var/www/../log/./nginx").unwrap(), "/var/log/nginx");
        assert_eq!(join_remote_posix_path("~/deploy", "../app/dist").unwrap(), "~/app/dist");
        assert_eq!(parent_remote_posix_path("/var/log").unwrap(), "/var");
        assert_eq!(sanitize_download_filename("CON.txt"), "_CON.txt");
        assert_eq!(sanitize_download_filename("a/b/hello:world?.bin"), "hello_world_.bin");
        assert_eq!(format_unix_permissions(0o755, SftpEntryKind::Directory), "drwxr-xr-x");
    }

    #[test]
    fn tunnel_validation_and_sqlite_crud_roundtrip() {
        use crate::models::{TunnelRuleInput, TunnelType};
        use crate::validation::validate_tunnel_input;

        let dir = tempdir().unwrap();
        let db = OrbitDb::open(&dir.path().join("orbit.sqlite"), Arc::new(TestVault)).unwrap();

        let local_in = TunnelRuleInput {
            id: None,
            name: "Postgres Local".into(),
            host_id: "host-1".into(),
            group_id: None,
            tunnel_type: TunnelType::Local,
            listen_host: "127.0.0.1".into(),
            listen_port: 15432,
            dest_host: "127.0.0.1".into(),
            dest_port: 5432,
            dest_server_id: String::new(),
            auto_reconnect: true,
            enabled: false,
            notes: "dev db".into(),
        };
        assert!(validate_tunnel_input(&local_in, true).is_ok());

        let mut bad_local = local_in.clone();
        bad_local.listen_port = 0;
        assert!(validate_tunnel_input(&bad_local, true).is_err());

        let saved_local = db.save_tunnel(&local_in).unwrap();
        assert_eq!(saved_local.tunnel_type, TunnelType::Local);
        assert_eq!(saved_local.listen_port, 15432);
        assert_eq!(saved_local.dest_port, 5432);

        let socks_in = TunnelRuleInput {
            id: None,
            name: "SOCKS5 Proxy".into(),
            host_id: "host-1".into(),
            group_id: None,
            tunnel_type: TunnelType::Dynamic,
            listen_host: "127.0.0.1".into(),
            listen_port: 1080,
            dest_host: "ignored.example".into(),
            dest_port: 9999,
            dest_server_id: String::new(),
            auto_reconnect: true,
            enabled: false,
            notes: String::new(),
        };
        let saved_socks = db.save_tunnel(&socks_in).unwrap();
        assert_eq!(saved_socks.tunnel_type, TunnelType::Dynamic);
        assert_eq!(saved_socks.dest_host, "");
        assert_eq!(saved_socks.dest_port, 0);

        let remote_in = TunnelRuleInput {
            id: None,
            name: "Remote Webhook".into(),
            host_id: "host-1".into(),
            group_id: None,
            tunnel_type: TunnelType::Remote,
            listen_host: "0.0.0.0".into(),
            listen_port: 0, // server-assigned port allowed for -R
            dest_host: "127.0.0.1".into(),
            dest_port: 3000,
            dest_server_id: String::new(),
            auto_reconnect: false,
            enabled: false,
            notes: String::new(),
        };
        let saved_remote = db.save_tunnel(&remote_in).unwrap();
        assert_eq!(saved_remote.listen_port, 0);
        assert_eq!(saved_remote.dest_port, 3000);

        assert_eq!(db.list_tunnels().unwrap().len(), 3);
        assert!(db.delete_tunnel(&saved_local.id).unwrap());
        assert_eq!(db.list_tunnels().unwrap().len(), 2);
    }

    #[test]
    fn host_group_id_migration_rename_and_delete_cleanup() {
        use crate::models::{TunnelRuleInput, TunnelType};

        let dir = tempdir().unwrap();
        let db_path = dir.path().join("legacy_no_group_id.sqlite");

        // Create a pre-v2 hosts table lacking the group_id column.
        {
            let conn = rusqlite::Connection::open(&db_path).unwrap();
            conn.execute_batch(
                r#"
                CREATE TABLE hosts (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    address TEXT NOT NULL,
                    port INTEGER NOT NULL DEFAULT 22,
                    username TEXT NOT NULL,
                    auth TEXT NOT NULL,
                    keepalive INTEGER NOT NULL DEFAULT 30,
                    group_name TEXT NOT NULL DEFAULT '',
                    notes TEXT NOT NULL DEFAULT '',
                    favorite INTEGER NOT NULL DEFAULT 0,
                    secret_cipher BLOB,
                    last_used_at TEXT,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE host_groups (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE,
                    color TEXT NOT NULL DEFAULT '#d4af63',
                    updated_at TEXT NOT NULL
                );
                INSERT INTO host_groups (id, name, color, updated_at)
                    VALUES ('g-prod', 'Prod', '#4F8CFF', '2026-01-01T00:00:00Z');
                INSERT INTO hosts (id, name, address, port, username, auth, keepalive, group_name, updated_at)
                    VALUES
                        ('h-1', 'Web', '10.0.0.1', 22, 'root', 'password', 30, 'Prod', '2026-01-01T00:00:00Z'),
                        ('h-2', 'StagingBox', '10.0.0.2', 22, 'root', 'password', 30, 'Staging', '2026-01-01T00:00:00Z');
                "#,
            )
            .unwrap();
        }

        let db = OrbitDb::open(&db_path, Arc::new(TestVault)).unwrap();
        let h1 = db.get_host("h-1").unwrap();
        assert_eq!(h1.group_id.as_deref(), Some("g-prod"));
        assert_eq!(h1.group, "Prod");

        let h2 = db.get_host("h-2").unwrap();
        assert!(h2.group_id.is_some());
        assert_eq!(h2.group, "Staging");
        let staging_gid = h2.group_id.clone().unwrap();

        // Attach a tunnel to g-prod.
        let tunnel = db
            .save_tunnel(&TunnelRuleInput {
                id: None,
                name: "DB Forward".into(),
                host_id: "h-1".into(),
                group_id: Some("g-prod".into()),
                tunnel_type: TunnelType::Local,
                listen_host: "127.0.0.1".into(),
                listen_port: 15432,
                dest_host: "127.0.0.1".into(),
                dest_port: 5432,
                dest_server_id: String::new(),
                auto_reconnect: true,
                enabled: false,
                notes: String::new(),
            })
            .unwrap();
        assert_eq!(tunnel.group_id.as_deref(), Some("g-prod"));

        // Renaming g-prod updates associated host display name automatically.
        db.save_group(&HostGroupInput {
            id: Some("g-prod".into()),
            name: "Production Core".into(),
            color: "#4F8CFF".into(),
        })
        .unwrap();
        let h1_renamed = db.get_host("h-1").unwrap();
        assert_eq!(h1_renamed.group_id.as_deref(), Some("g-prod"));
        assert_eq!(h1_renamed.group, "Production Core");

        // Deleting g-prod clears both host.group_id/group and tunnel.group_id.
        assert!(db.delete_group("g-prod").unwrap());
        let h1_after_del = db.get_host("h-1").unwrap();
        assert_eq!(h1_after_del.group_id, None);
        assert_eq!(h1_after_del.group, "");
        let t_after_del = db.get_tunnel(&tunnel.id).unwrap();
        assert_eq!(t_after_del.group_id, None);

        // Staging group remains intact.
        assert_eq!(db.get_host("h-2").unwrap().group_id.as_deref(), Some(staging_gid.as_str()));

        // Deleting h-1 removes its dependent tunnel so no orphan serverId remains.
        assert!(db.delete_host("h-1").unwrap());
        assert!(db.list_tunnels().unwrap().is_empty());
    }

    #[test]
    fn migrates_legacy_hosts_auth_check_and_supports_ssh_keys_jump_and_proxy() {
        let dir = tempdir().unwrap();
        let db_path = dir.path().join("legacy_auth_check.sqlite");

        // Pre-Phase-3 schema with strict `CHECK (auth IN ('password', 'agent'))`
        {
            let conn = rusqlite::Connection::open(&db_path).unwrap();
            conn.execute_batch(
                r#"
                CREATE TABLE hosts (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    address TEXT NOT NULL,
                    port INTEGER NOT NULL DEFAULT 22,
                    username TEXT NOT NULL,
                    auth TEXT NOT NULL CHECK (auth IN ('password', 'agent')),
                    keepalive INTEGER NOT NULL DEFAULT 30,
                    group_id TEXT,
                    group_name TEXT NOT NULL DEFAULT '',
                    notes TEXT NOT NULL DEFAULT '',
                    favorite INTEGER NOT NULL DEFAULT 0,
                    secret_cipher BLOB,
                    last_used_at TEXT,
                    updated_at TEXT NOT NULL
                );
                CREATE TABLE host_groups (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE,
                    color TEXT NOT NULL DEFAULT '#d4af63',
                    updated_at TEXT NOT NULL
                );
                INSERT INTO hosts (id, name, address, port, username, auth, keepalive, updated_at)
                    VALUES ('bastion', 'Bastion', '1.2.3.4', 22, 'ops', 'agent', 30, '2026-01-01T00:00:00Z');
                "#,
            )
            .unwrap();
        }

        let db = OrbitDb::open(&db_path, Arc::new(TestVault)).unwrap();
        assert_eq!(db.get_host("bastion").unwrap().name, "Bastion");

        let key = db
            .save_ssh_key_record(
                None,
                "prod-key",
                "ssh-ed25519",
                "SHA256:testfp",
                "ssh-ed25519 AAAA test",
                Some("-----BEGIN OPENSSH PRIVATE KEY-----\nFAKE\n-----END OPENSSH PRIVATE KEY-----"),
                Some("pass123"),
                false,
                "prod",
            )
            .unwrap();
        assert!(key.has_passphrase);
        let (pem, pass) = db.get_ssh_key_secret(&key.id).unwrap().unwrap();
        assert!(pem.contains("OPENSSH PRIVATE KEY"));
        assert_eq!(pass.as_deref(), Some("pass123"));

        let mut target = sample_host();
        target.name = "internal-db".into();
        target.auth = AuthKind::Key;
        target.private_key_id = Some(key.id.clone());
        target.jump_host_id = Some("bastion".into());
        target.proxy_type = "socks5".into();
        target.proxy_host = "127.0.0.1".into();
        target.proxy_port = 1080;
        target.proxy_username = "u".into();
        target.proxy_password = Some("p".into());
        target.save_proxy_password = true;
        let saved = db.save_host(&target).unwrap();
        assert_eq!(saved.auth, AuthKind::Key);
        assert_eq!(saved.private_key_id.as_deref(), Some(key.id.as_str()));
        assert_eq!(saved.jump_host_id.as_deref(), Some("bastion"));
        assert_eq!(saved.proxy_type, "socks5");
        assert!(saved.has_proxy_password);
        assert_eq!(db.get_host_proxy_password(&saved.id).unwrap().as_deref(), Some("p"));

        // Deleting key clears host.private_key_id; deleting bastion clears host.jump_host_id
        assert!(db.delete_ssh_key(&key.id).unwrap());
        assert!(db.delete_host("bastion").unwrap());
        let reloaded = db.get_host(&saved.id).unwrap();
        assert_eq!(reloaded.private_key_id, None);
        assert_eq!(reloaded.jump_host_id, None);
    }
}
