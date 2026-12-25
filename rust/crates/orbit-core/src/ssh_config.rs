//! OpenSSH `~/.ssh/config` parser for one-click host & identity import.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshConfigCandidate {
    pub alias: String,
    pub address: String,
    pub port: u16,
    pub username: String,
    pub identity_file: Option<String>,
    pub identity_file_exists: bool,
    pub proxy_jump: Option<String>,
    pub keepalive: u32,
    pub already_exists: bool,
}

pub fn default_openssh_config_path() -> Option<PathBuf> {
    dirs::home_dir().map(|h| h.join(".ssh").join("config"))
}

pub fn expand_tilde_path(raw: &str) -> PathBuf {
    let trimmed = raw.trim().trim_matches('"').trim_matches('\'');
    if let Some(rest) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix("~\\"))
    {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

#[derive(Default, Clone)]
struct RawBlock {
    patterns: Vec<String>,
    hostname: Option<String>,
    user: Option<String>,
    port: Option<u16>,
    identity_file: Option<String>,
    proxy_jump: Option<String>,
    keepalive: Option<u32>,
}

pub fn parse_openssh_config_str(
    content: &str,
    existing_keys: &HashSet<(String, u16, String)>,
) -> Vec<SshConfigCandidate> {
    let mut blocks: Vec<RawBlock> = Vec::new();
    let mut current: Option<RawBlock> = None;

    for raw_line in content.lines() {
        let line = strip_comment(raw_line).trim();
        if line.is_empty() {
            continue;
        }
        let Some((key, val)) = split_directive(line) else {
            continue;
        };
        let key_lower = key.to_ascii_lowercase();
        if key_lower == "host" {
            if let Some(b) = current.take() {
                blocks.push(b);
            }
            let patterns = val
                .split_whitespace()
                .map(ToString::to_string)
                .collect::<Vec<_>>();
            current = Some(RawBlock {
                patterns,
                ..Default::default()
            });
            continue;
        }
        if key_lower == "match" {
            if let Some(b) = current.take() {
                blocks.push(b);
            }
            current = None;
            continue;
        }
        let Some(block) = current.as_mut() else {
            continue;
        };
        let v = val.trim().trim_matches('"');
        match key_lower.as_str() {
            "hostname" => {
                if block.hostname.is_none() && !v.is_empty() {
                    block.hostname = Some(v.to_string());
                }
            }
            "user" => {
                if block.user.is_none() && !v.is_empty() {
                    block.user = Some(v.to_string());
                }
            }
            "port" => {
                if block.port.is_none() {
                    if let Ok(p) = v.parse::<u16>() {
                        if p > 0 {
                            block.port = Some(p);
                        }
                    }
                }
            }
            "identityfile" => {
                if block.identity_file.is_none() && !v.is_empty() {
                    block.identity_file = Some(v.to_string());
                }
            }
            "proxyjump" => {
                if block.proxy_jump.is_none() && !v.is_empty() && !v.eq_ignore_ascii_case("none") {
                    block.proxy_jump = Some(v.to_string());
                }
            }
            "serveraliveinterval" => {
                if block.keepalive.is_none() {
                    if let Ok(k) = v.parse::<u32>() {
                        block.keepalive = Some(k.min(3600));
                    }
                }
            }
            _ => {}
        }
    }
    if let Some(b) = current.take() {
        blocks.push(b);
    }

    // Collect `Host *` global defaults.
    let mut default_user: Option<String> = None;
    let mut default_port: Option<u16> = None;
    let mut default_identity: Option<String> = None;
    let mut default_keepalive: Option<u32> = None;
    for b in &blocks {
        if b.patterns.iter().any(|p| p == "*") {
            default_user = default_user.or_else(|| b.user.clone());
            default_port = default_port.or(b.port);
            default_identity = default_identity.or_else(|| b.identity_file.clone());
            default_keepalive = default_keepalive.or(b.keepalive);
        }
    }

    let fallback_user = std::env::var("USER")
        .or_else(|_| std::env::var("USERNAME"))
        .unwrap_or_else(|_| "root".into());

    let mut seen_aliases: HashSet<String> = HashSet::new();
    let mut out = Vec::new();

    for b in &blocks {
        for pat in &b.patterns {
            if pat.contains('*') || pat.contains('?') || pat.starts_with('!') {
                continue;
            }
            if !seen_aliases.insert(pat.clone()) {
                continue;
            }
            let address = crate::validation::normalize_ssh_host(
                b.hostname.as_deref().unwrap_or(pat.as_str()),
            );
            let port = b.port.or(default_port).unwrap_or(22);
            let username = b
                .user
                .clone()
                .or_else(|| default_user.clone())
                .unwrap_or_else(|| fallback_user.clone());
            let raw_id = b.identity_file.clone().or_else(|| default_identity.clone());
            let (identity_file, identity_file_exists) = match raw_id {
                Some(raw) => {
                    let expanded = expand_tilde_path(&raw);
                    let exists = expanded.is_file();
                    (Some(expanded.to_string_lossy().into_owned()), exists)
                }
                None => (None, false),
            };
            let keepalive = b.keepalive.or(default_keepalive).unwrap_or(30);
            let already_exists = existing_keys.contains(&(
                address.to_ascii_lowercase(),
                port,
                username.clone(),
            ));
            out.push(SshConfigCandidate {
                alias: pat.clone(),
                address,
                port,
                username,
                identity_file,
                identity_file_exists,
                proxy_jump: b.proxy_jump.clone(),
                keepalive,
                already_exists,
            });
        }
    }

    out
}

pub fn load_openssh_config_file(
    path: &Path,
    existing_keys: &HashSet<(String, u16, String)>,
) -> Result<Vec<SshConfigCandidate>, std::io::Error> {
    let raw = std::fs::read_to_string(path)?;
    Ok(parse_openssh_config_str(&raw, existing_keys))
}

fn strip_comment(line: &str) -> &str {
    let mut in_quotes = false;
    for (idx, ch) in line.char_indices() {
        if ch == '"' {
            in_quotes = !in_quotes;
        } else if ch == '#' && !in_quotes {
            return &line[..idx];
        }
    }
    line
}

fn split_directive(line: &str) -> Option<(&str, &str)> {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() && !bytes[i].is_ascii_whitespace() && bytes[i] != b'=' {
        i += 1;
    }
    if i == 0 || i >= bytes.len() {
        return None;
    }
    let key = &line[..i];
    let rest = line[i..].trim_start();
    let rest = rest.strip_prefix('=').unwrap_or(rest).trim_start();
    if rest.is_empty() {
        return None;
    }
    Some((key, rest))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_openssh_config_with_wildcards_proxyjump_and_defaults() {
        let cfg = r#"
# Global defaults
Host *
    ServerAliveInterval 60
    User ops

Host bastion
    HostName 203.0.113.10
    Port 2222
    IdentityFile ~/.ssh/id_ed25519

Host prod-db prod-db-ro
    HostName 10.0.1.50
    User postgres
    ProxyJump bastion

Host *.internal
    User ignored-wildcard
"#;
        let mut existing = HashSet::new();
        existing.insert(("203.0.113.10".to_string(), 2222, "ops".to_string()));
        let res = parse_openssh_config_str(cfg, &existing);
        assert_eq!(res.len(), 3);

        assert_eq!(res[0].alias, "bastion");
        assert_eq!(res[0].address, "203.0.113.10");
        assert_eq!(res[0].port, 2222);
        assert_eq!(res[0].username, "ops");
        assert_eq!(res[0].keepalive, 60);
        assert!(res[0].already_exists);

        assert_eq!(res[1].alias, "prod-db");
        assert_eq!(res[1].address, "10.0.1.50");
        assert_eq!(res[1].username, "postgres");
        assert_eq!(res[1].proxy_jump.as_deref(), Some("bastion"));
        assert!(!res[1].already_exists);
    }

    #[test]
    fn parses_openssh_config_ipv6_hostnames() {
        let cfg = r#"
Host v6-bracketed
    HostName [2001:db8::10]
    Port 2200
    User admin

Host v6-bare
    HostName 2001:db8::20
"#;
        let res = parse_openssh_config_str(cfg, &HashSet::new());
        assert_eq!(res.len(), 2);
        assert_eq!(res[0].address, "2001:db8::10");
        assert_eq!(res[0].port, 2200);
        assert_eq!(res[1].address, "2001:db8::20");
        assert_eq!(res[1].port, 22);
    }
}
