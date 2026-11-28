use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD};
use base64::Engine;
use hmac::{Hmac, Mac};
use regex::Regex;
use sha1::Sha1;
use sha2::{Digest, Sha256};

use crate::models::KnownHostEntry;
use crate::validation::normalize_ssh_host;

type HmacSha1 = Hmac<Sha1>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenSshKnownHostMatch {
    pub fingerprint: String,
    pub algorithm: String,
    pub matched_pattern: String,
}

pub fn format_host_for_known_hosts(host: &str, port: u16) -> String {
    let normalized = normalize_ssh_host(host).to_ascii_lowercase();
    if port == 22 {
        normalized
    } else {
        format!("[{normalized}]:{port}")
    }
}

pub fn default_openssh_known_hosts_path() -> Option<PathBuf> {
    #[cfg(target_os = "android")]
    {
        None
    }
    #[cfg(not(target_os = "android"))]
    {
        dirs::home_dir().map(|home| home.join(".ssh").join("known_hosts"))
    }
}

pub fn fingerprint_from_key_bytes(key_bytes: &[u8]) -> Option<String> {
    if key_bytes.len() < 8 {
        return None;
    }
    let digest = Sha256::digest(key_bytes);
    Some(format!("SHA256:{}", STANDARD_NO_PAD.encode(digest)))
}

pub fn fingerprint_from_openssh_key_base64(key_b64: &str) -> Option<String> {
    let bytes = STANDARD.decode(key_b64).ok()?;
    fingerprint_from_key_bytes(&bytes)
}

fn match_hashed_host(pattern: &str, target: &str) -> bool {
    let Some(rest) = pattern.strip_prefix("|1|") else {
        return false;
    };
    let mut parts = rest.split('|');
    let (Some(salt_b64), Some(digest_b64), None) = (parts.next(), parts.next(), parts.next()) else {
        return false;
    };
    let Ok(salt) = STANDARD.decode(salt_b64) else {
        return false;
    };
    let Ok(expected) = STANDARD.decode(digest_b64) else {
        return false;
    };
    let Ok(mut mac) = HmacSha1::new_from_slice(&salt) else {
        return false;
    };
    mac.update(target.as_bytes());
    mac.verify_slice(&expected).is_ok()
}

pub fn match_openssh_host_pattern(pattern_list: &str, host: &str, port: u16) -> bool {
    let target = format_host_for_known_hosts(host, port);
    let raw_host = normalize_ssh_host(host).to_ascii_lowercase();
    let mut positive_match = false;

    for raw_token in pattern_list.split(',').map(str::trim).filter(|t| !t.is_empty()) {
        let (negated, pattern) = match raw_token.strip_prefix('!') {
            Some(p) => (true, p),
            None => (false, raw_token),
        };
        if pattern.is_empty() {
            continue;
        }
        let matched = if pattern.starts_with("|1|") {
            match_hashed_host(pattern, &target)
        } else if pattern.contains('*') || pattern.contains('?') {
            let escaped = regex::escape(&pattern.to_ascii_lowercase())
                .replace("\\*", ".*")
                .replace("\\?", ".");
            Regex::new(&format!("^{escaped}$"))
                .map(|re| re.is_match(&target) || (port == 22 && re.is_match(&raw_host)))
                .unwrap_or(false)
        } else {
            let lower = pattern.to_ascii_lowercase();
            lower == target || (port == 22 && lower == raw_host)
        };

        if matched {
            if negated {
                return false;
            }
            positive_match = true;
        }
    }
    positive_match
}

pub fn parse_openssh_known_hosts(content: &str, host: &str, port: u16) -> Vec<OpenSshKnownHostMatch> {
    let mut matches = Vec::new();
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let fields: Vec<&str> = trimmed.split_whitespace().collect();
        let mut idx = 0;
        if let Some(first) = fields.first() {
            if first.starts_with('@') {
                if *first == "@revoked" || *first == "@cert-authority" {
                    continue;
                }
                idx = 1;
            }
        }
        let (Some(host_field), Some(algorithm), Some(key_b64)) =
            (fields.get(idx), fields.get(idx + 1), fields.get(idx + 2))
        else {
            continue;
        };
        if !match_openssh_host_pattern(host_field, host, port) {
            continue;
        }
        if let Some(fingerprint) = fingerprint_from_openssh_key_base64(key_b64) {
            matches.push(OpenSshKnownHostMatch {
                fingerprint,
                algorithm: (*algorithm).to_string(),
                matched_pattern: (*host_field).to_string(),
            });
        }
    }
    matches
}

pub fn lookup_openssh_known_host(
    host: &str,
    port: u16,
    presented_fingerprint: Option<&str>,
    presented_algorithm: Option<&str>,
    paths: &[PathBuf],
) -> Option<OpenSshKnownHostMatch> {
    let mut first_match: Option<OpenSshKnownHostMatch> = None;
    for path in paths {
        let Ok(content) = fs::read_to_string(path) else {
            continue;
        };
        let matches = parse_openssh_known_hosts(&content, host, port);
        if matches.is_empty() {
            continue;
        }
        if let Some(fp) = presented_fingerprint {
            if let Some(exact) = matches.iter().find(|m| {
                m.fingerprint == fp && presented_algorithm.map_or(true, |alg| m.algorithm == alg)
            }) {
                return Some(exact.clone());
            }
        }
        if first_match.is_none() {
            first_match = matches.into_iter().next();
        }
    }
    first_match
}

pub fn list_openssh_known_hosts(path: &Path) -> Vec<KnownHostEntry> {
    let Ok(content) = fs::read_to_string(path) else {
        return Vec::new();
    };
    let mut entries = Vec::new();
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let fields: Vec<&str> = trimmed.split_whitespace().collect();
        let idx = if fields.first().is_some_and(|f| f.starts_with('@')) {
            if fields[0] == "@revoked" || fields[0] == "@cert-authority" {
                continue;
            }
            1
        } else {
            0
        };
        let (Some(host_field), Some(algorithm), Some(key_b64)) =
            (fields.get(idx), fields.get(idx + 1), fields.get(idx + 2))
        else {
            continue;
        };
        if let Some(fingerprint) = fingerprint_from_openssh_key_base64(key_b64) {
            entries.push(KnownHostEntry {
                host_key: (*host_field).to_string(),
                algorithm: (*algorithm).to_string(),
                fingerprint,
                source: "openssh".to_string(),
                updated_at: None,
            });
        }
    }
    entries
}

pub fn append_openssh_known_host(
    path: &Path,
    host: &str,
    port: u16,
    algorithm: &str,
    key_bytes: &[u8],
) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let host_token = format_host_for_known_hosts(host, port);
    let key_b64 = STANDARD.encode(key_bytes);
    let mut file = OpenOptions::new().create(true).append(true).open(path)?;
    writeln!(file, "{host_token} {algorithm} {key_b64}")
}

pub fn remove_openssh_known_host(path: &Path, host_key: &str) -> std::io::Result<bool> {
    let Ok(content) = fs::read_to_string(path) else {
        return Ok(false);
    };
    let mut removed = false;
    let kept: Vec<&str> = content
        .lines()
        .filter(|line| {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                return true;
            }
            let fields: Vec<&str> = trimmed.split_whitespace().collect();
            let idx = usize::from(fields.first().is_some_and(|f| f.starts_with('@')));
            if fields.get(idx).is_some_and(|field| *field == host_key) {
                removed = true;
                false
            } else {
                true
            }
        })
        .collect();
    if removed {
        let mut next = kept.join("\n");
        if !next.is_empty() {
            next.push('\n');
        }
        fs::write(path, next)?;
    }
    Ok(removed)
}
