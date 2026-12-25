use thiserror::Error;

use crate::models::{AppPreferences, HostInput, SftpEntryKind, TunnelRuleInput, TunnelType};

pub const MAX_KEEPALIVE_SECS: u32 = 3600;
pub const MAX_KEEPALIVE_COUNT: u8 = 20;
pub const MAX_KEEPALIVE_DURATION_MINUTES: u32 = 10_080;

#[derive(Debug, Error)]
pub enum ValidationError {
    #[error("{0}")]
    Invalid(String),
}

pub fn normalize_ssh_host(address: &str) -> String {
    let trimmed = address.trim();
    if trimmed.starts_with('[') && trimmed.ends_with(']') && trimmed.len() >= 2 {
        trimmed[1..trimmed.len() - 1].trim().to_string()
    } else {
        trimmed.to_string()
    }
}

/// Formats `host` and `port` as `host:port`, bracketing bare IPv6 literals as `[host]:port`.
pub fn format_host_port(host: &str, port: u16) -> String {
    let normalized = normalize_ssh_host(host);
    if normalized.contains(':') {
        format!("[{normalized}]:{port}")
    } else {
        format!("{normalized}:{port}")
    }
}

/// Canonicalizes bare IPv6 addresses (preserving optional `%zone` suffix) while
/// lowercasing hostnames so known_hosts and endpoint comparisons treat
/// `2001:0db8::1` and `2001:db8::1` identically.
pub fn canonicalize_ssh_host(address: &str) -> String {
    let normalized = normalize_ssh_host(address);
    let (ip_part, zone_part) = match normalized.split_once('%') {
        Some((ip, zone)) => (ip, Some(zone)),
        None => (normalized.as_str(), None),
    };
    if let Ok(v6) = ip_part.parse::<std::net::Ipv6Addr>() {
        match zone_part {
            Some(zone) if !zone.is_empty() => format!("{v6}%{zone}"),
            _ => v6.to_string(),
        }
    } else {
        normalized.to_ascii_lowercase()
    }
}

pub fn resolve_keepalive_interval_ms(keepalive: u32) -> u64 {
    if keepalive == 0 {
        0
    } else {
        u64::from(keepalive.min(MAX_KEEPALIVE_SECS)) * 1000
    }
}

pub fn clamp_keepalive_preferences(prefs: &mut AppPreferences) {
    prefs.ssh_keepalive_interval = prefs.ssh_keepalive_interval.min(MAX_KEEPALIVE_SECS);
    prefs.ssh_keepalive_max_count = prefs.ssh_keepalive_max_count.min(MAX_KEEPALIVE_COUNT);
    prefs.ssh_keepalive_max_duration_minutes = prefs
        .ssh_keepalive_max_duration_minutes
        .min(MAX_KEEPALIVE_DURATION_MINUTES);
}

pub const MAX_MONITOR_ALERT_COOLDOWN_SECS: u32 = 86_400;
pub const MIN_MONITOR_ALERT_POLL_SECS: u32 = 5;
pub const MAX_MONITOR_ALERT_POLL_SECS: u32 = 3_600;
pub const MAX_MONITOR_ALERT_RULES: usize = 200;

/// Bounds user-supplied alert settings so a malformed sync payload or an old
/// database row can never spin the polling timer or grow the rule list unbounded.
pub fn clamp_monitor_alert_preferences(prefs: &mut AppPreferences) {
    prefs.monitor_alert_cooldown_secs = prefs
        .monitor_alert_cooldown_secs
        .min(MAX_MONITOR_ALERT_COOLDOWN_SECS);
    prefs.monitor_alert_poll_secs = prefs
        .monitor_alert_poll_secs
        .clamp(MIN_MONITOR_ALERT_POLL_SECS, MAX_MONITOR_ALERT_POLL_SECS);
    if prefs.monitor_alert_rules.len() > MAX_MONITOR_ALERT_RULES {
        prefs.monitor_alert_rules.truncate(MAX_MONITOR_ALERT_RULES);
    }
    for rule in &mut prefs.monitor_alert_rules {
        if !rule.threshold.is_finite() {
            rule.threshold = 0.0;
        }
        if rule.op != "gte" && rule.op != "lte" {
            rule.op = "gte".to_string();
        }
    }
}

pub fn resolve_effective_keepalive_secs(
    host_keepalive: u32,
    is_saved_host: bool,
    prefs: &AppPreferences,
) -> u32 {
    if !is_saved_host || prefs.ssh_keepalive_override_host {
        prefs.ssh_keepalive_interval.min(MAX_KEEPALIVE_SECS)
    } else {
        host_keepalive.min(MAX_KEEPALIVE_SECS)
    }
}

pub fn validate_host_input(input: &HostInput) -> Result<(), ValidationError> {
    let name = input.name.trim();
    if name.is_empty() || name.chars().count() > 80 {
        return Err(ValidationError::Invalid("主机名称长度需在 1–80 个字符之间".into()));
    }
    let address = input.address.trim();
    if address.is_empty() || address.len() > 253 {
        return Err(ValidationError::Invalid("主机地址长度需在 1–253 个字符之间".into()));
    }
    if address
        .chars()
        .any(|c| c.is_whitespace() || c == '/' || c == '\\' || (c as u32) < 0x20)
    {
        return Err(ValidationError::Invalid("地址不能包含空格、路径或控制字符".into()));
    }
    if address.contains('@') {
        return Err(ValidationError::Invalid(
            "地址只需填写主机名或 IP，用户名请填在下方字段".into(),
        ));
    }
    validate_bracketed_host_syntax(address, "主机地址")?;
    if input.port == 0 {
        return Err(ValidationError::Invalid("请输入 1–65535 的有效端口".into()));
    }
    let username = input.username.trim();
    if username.is_empty() || username.chars().count() > 128 {
        return Err(ValidationError::Invalid("用户名长度需在 1–128 个字符之间".into()));
    }
    if input.keepalive > MAX_KEEPALIVE_SECS {
        return Err(ValidationError::Invalid("保活间隔不能超过 3600 秒".into()));
    }
    if input.group.trim().chars().count() > 60 {
        return Err(ValidationError::Invalid("分组名称最多 60 个字符".into()));
    }
    if input.notes.chars().count() > 2000 {
        return Err(ValidationError::Invalid("备注最多 2000 个字符".into()));
    }
    if let Some(pwd) = &input.password {
        if pwd.len() > 16384 {
            return Err(ValidationError::Invalid("密码长度超出限制".into()));
        }
        if input.clear_password && !pwd.is_empty() {
            return Err(ValidationError::Invalid(
                "输入新密码时不能同时勾选移除已保存密码".into(),
            ));
        }
    }
    let pt = input.proxy_type.trim().to_ascii_lowercase();
    if !pt.is_empty() && pt != "none" {
        if pt != "socks5" && pt != "http" {
            return Err(ValidationError::Invalid("代理类型仅支持 none / socks5 / http".into()));
        }
        validate_endpoint_host(&input.proxy_host, "代理地址")?;
        if input.proxy_port == 0 {
            return Err(ValidationError::Invalid("代理端口需为 1–65535 的整数".into()));
        }
    }
    if let (Some(id), Some(jump)) = (
        input.id.as_deref().map(str::trim).filter(|s| !s.is_empty()),
        input.jump_host_id.as_deref().map(str::trim).filter(|s| !s.is_empty()),
    ) {
        if id == jump {
            return Err(ValidationError::Invalid("主机不能将自身设为跳板机".into()));
        }
    }
    Ok(())
}

fn validate_bracketed_host_syntax(trimmed: &str, label: &str) -> Result<(), ValidationError> {
    let has_open = trimmed.contains('[');
    let has_close = trimmed.contains(']');
    if has_open || has_close {
        if !(trimmed.starts_with('[') && trimmed.ends_with(']') && trimmed.len() > 2) {
            return Err(ValidationError::Invalid(format!(
                "{label}中的 IPv6 方括号格式无效（应为 [2001:db8::1] 或不带方括号的 2001:db8::1）"
            )));
        }
        let inner = trimmed[1..trimmed.len() - 1].trim();
        let ip_part = inner.split_once('%').map_or(inner, |(ip, _)| ip);
        if inner.contains('[')
            || inner.contains(']')
            || ip_part.parse::<std::net::Ipv6Addr>().is_err()
        {
            return Err(ValidationError::Invalid(format!("{label}中的 IPv6 地址格式无效")));
        }
    }
    Ok(())
}

fn validate_endpoint_host(raw: &str, label: &str) -> Result<(), ValidationError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 253 {
        return Err(ValidationError::Invalid(format!(
            "{label}长度需在 1–253 个字符之间"
        )));
    }
    if trimmed
        .chars()
        .any(|c| c.is_whitespace() || c == '/' || c == '\\' || c == '@' || (c as u32) < 0x20)
    {
        return Err(ValidationError::Invalid(format!(
            "{label}不能包含空格、@、路径或控制字符"
        )));
    }
    validate_bracketed_host_syntax(trimmed, label)?;
    Ok(())
}

pub fn validate_tunnel_input(
    input: &TunnelRuleInput,
    require_host_id: bool,
) -> Result<(), ValidationError> {
    let name = input.name.trim();
    if name.is_empty() || name.chars().count() > 80 {
        return Err(ValidationError::Invalid("隧道名称长度需在 1–80 个字符之间".into()));
    }
    if require_host_id && input.host_id.trim().is_empty() {
        return Err(ValidationError::Invalid("请选择关联的 SSH 主机".into()));
    }
    let listen_host = input.listen_host.trim();
    if !listen_host.is_empty() {
        validate_endpoint_host(listen_host, "监听地址")?;
    }
    match input.tunnel_type {
        TunnelType::Local => {
            if input.listen_port == 0 {
                return Err(ValidationError::Invalid("本地监听端口需为 1–65535 的整数".into()));
            }
            validate_endpoint_host(&input.dest_host, "目标地址")?;
            if input.dest_port == 0 {
                return Err(ValidationError::Invalid("目标端口需为 1–65535 的整数".into()));
            }
        }
        TunnelType::Remote => {
            validate_endpoint_host(&input.dest_host, "本地目标地址")?;
            if input.dest_port == 0 {
                return Err(ValidationError::Invalid("本地目标端口需为 1–65535 的整数".into()));
            }
        }
        TunnelType::Dynamic => {
            if input.listen_port == 0 {
                return Err(ValidationError::Invalid("SOCKS5 监听端口需为 1–65535 的整数".into()));
            }
        }
    }
    if input.notes.chars().count() > 500 {
        return Err(ValidationError::Invalid("备注最多 500 个字符".into()));
    }
    Ok(())
}

fn normalize_segments<'a>(parts: impl Iterator<Item = &'a str>) -> Vec<&'a str> {
    let mut stack = Vec::new();
    for part in parts {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." {
            stack.pop();
            continue;
        }
        stack.push(part);
    }
    stack
}

pub fn normalize_remote_posix_path(input: &str) -> Result<String, ValidationError> {
    if input.contains('\0') {
        return Err(ValidationError::Invalid("路径不能包含空字符".into()));
    }
    let replaced = input.trim().replace('\\', "/");
    if replaced.is_empty() {
        return Ok("/".to_string());
    }
    if replaced == "~" {
        return Ok("~".to_string());
    }
    if let Some(rest) = replaced.strip_prefix("~/") {
        let segs = normalize_segments(rest.split('/'));
        return if segs.is_empty() {
            Ok("~".to_string())
        } else {
            Ok(format!("~/{}", segs.join("/")))
        };
    }
    let segs = normalize_segments(replaced.split('/'));
    Ok(format!("/{}", segs.join("/")))
}

pub fn join_remote_posix_path(base: &str, part: &str) -> Result<String, ValidationError> {
    let normalized_base = normalize_remote_posix_path(if base.is_empty() { "/" } else { base })?;
    if part.contains('\0') {
        return Err(ValidationError::Invalid("路径不能包含空字符".into()));
    }
    if normalized_base == "~" || normalized_base.starts_with("~/") {
        let mut merged: Vec<String> = normalized_base
            .strip_prefix("~/")
            .unwrap_or("")
            .split('/')
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .collect();
        for seg in part.replace('\\', "/").split('/') {
            if seg.is_empty() || seg == "." {
                continue;
            }
            if seg == ".." {
                merged.pop();
            } else {
                merged.push(seg.to_string());
            }
        }
        return if merged.is_empty() {
            Ok("~".to_string())
        } else {
            Ok(format!("~/{}", merged.join("/")))
        };
    }
    normalize_remote_posix_path(&format!("{normalized_base}/{part}"))
}

pub fn parent_remote_posix_path(remote_path: &str) -> Result<String, ValidationError> {
    let normalized = normalize_remote_posix_path(remote_path)?;
    if normalized == "/" || normalized == "~" {
        return Ok(normalized);
    }
    match normalized.rfind('/') {
        Some(0) | None => Ok(if normalized.starts_with("~/") {
            "~".to_string()
        } else {
            "/".to_string()
        }),
        Some(idx) => Ok(normalized[..idx].to_string()),
    }
}

pub fn remote_base_name(remote_path: &str) -> Result<String, ValidationError> {
    let normalized = normalize_remote_posix_path(remote_path)?;
    if normalized == "/" || normalized == "~" {
        return Ok(String::new());
    }
    Ok(normalized
        .rfind('/')
        .map(|i| normalized[i + 1..].to_string())
        .unwrap_or(normalized))
}

pub fn sanitize_download_filename(raw_name: &str) -> String {
    let no_null = raw_name.replace('\0', "");
    let leaf = no_null
        .split(['/', '\\'])
        .rfind(|seg| !seg.is_empty())
        .unwrap_or("");
    let mut cleaned: String = leaf
        .chars()
        .map(|c| {
            if matches!(c, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*') || (c as u32) < 0x20 {
                '_'
            } else {
                c
            }
        })
        .collect();
    while cleaned.ends_with('.') || cleaned.ends_with(' ') {
        cleaned.pop();
    }
    if cleaned.is_empty() || cleaned == "." || cleaned == ".." {
        cleaned = "downloaded_file".to_string();
    }
    let stem = cleaned.split('.').next().unwrap_or("").to_ascii_lowercase();
    let is_reserved = matches!(
        stem.as_str(),
        "con"
            | "prn"
            | "aux"
            | "nul"
            | "com1"
            | "com2"
            | "com3"
            | "com4"
            | "com5"
            | "com6"
            | "com7"
            | "com8"
            | "com9"
            | "lpt1"
            | "lpt2"
            | "lpt3"
            | "lpt4"
            | "lpt5"
            | "lpt6"
            | "lpt7"
            | "lpt8"
            | "lpt9"
    );
    if is_reserved {
        cleaned = format!("_{cleaned}");
    }
    cleaned.chars().take(240).collect()
}

pub fn format_octal_mode(mode: u32) -> String {
    format!("{:04o}", mode & 0o7777)
}

/// Safely quotes a remote POSIX path for pasting/executing in a Bourne/POSIX shell.
pub fn quote_posix_shell_arg(raw: &str) -> String {
    if !raw.is_empty()
        && raw.bytes().all(|b| {
            b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b'/' | b':' | b'@' | b'+')
        })
    {
        return raw.to_string();
    }
    format!("'{}'", raw.replace('\'', "'\\''"))
}

pub fn format_unix_permissions(mode: u32, kind: SftpEntryKind) -> String {
    let type_char = match kind {
        SftpEntryKind::Directory => 'd',
        SftpEntryKind::Symlink => 'l',
        _ => '-',
    };
    let bits = mode & 0o777;
    let mut out = String::with_capacity(10);
    out.push(type_char);
    out.push(if bits & 0o400 != 0 { 'r' } else { '-' });
    out.push(if bits & 0o200 != 0 { 'w' } else { '-' });
    out.push(match (bits & 0o100 != 0, mode & 0o4000 != 0) {
        (true, true) => 's',
        (true, false) => 'x',
        (false, true) => 'S',
        (false, false) => '-',
    });
    out.push(if bits & 0o040 != 0 { 'r' } else { '-' });
    out.push(if bits & 0o020 != 0 { 'w' } else { '-' });
    out.push(match (bits & 0o010 != 0, mode & 0o2000 != 0) {
        (true, true) => 's',
        (true, false) => 'x',
        (false, true) => 'S',
        (false, false) => '-',
    });
    out.push(if bits & 0o004 != 0 { 'r' } else { '-' });
    out.push(if bits & 0o002 != 0 { 'w' } else { '-' });
    out.push(match (bits & 0o001 != 0, mode & 0o1000 != 0) {
        (true, true) => 't',
        (true, false) => 'x',
        (false, true) => 'T',
        (false, false) => '-',
    });
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::{AuthKind, HostInput, TunnelRuleInput, TunnelType};

    fn sample_host(address: &str) -> HostInput {
        HostInput {
            id: None,
            name: "ipv6-box".into(),
            address: address.into(),
            port: 22,
            username: "root".into(),
            auth: AuthKind::Password,
            password: None,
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
            group: String::new(),
            notes: String::new(),
            favorite: false,
            save_password: false,
            clear_password: false,
        }
    }

    #[test]
    fn ipv6_host_normalization_formatting_and_canonicalization() {
        assert_eq!(normalize_ssh_host(" [2001:db8::1] "), "2001:db8::1");
        assert_eq!(normalize_ssh_host("fe80::1%eth0"), "fe80::1%eth0");
        assert_eq!(format_host_port("2001:db8::1", 2222), "[2001:db8::1]:2222");
        assert_eq!(format_host_port("[::1]", 22), "[::1]:22");
        assert_eq!(format_host_port("10.0.0.1", 22), "10.0.0.1:22");
        assert_eq!(canonicalize_ssh_host("2001:0DB8:0000::0001"), "2001:db8::1");
        assert_eq!(canonicalize_ssh_host("[0:0:0:0:0:0:0:1]"), "::1");
        assert_eq!(canonicalize_ssh_host("[FE80:0::1%Eth0]"), "fe80::1%Eth0");
        assert_eq!(canonicalize_ssh_host("Example.COM"), "example.com");
    }

    #[test]
    fn validates_ipv6_hosts_and_rejects_malformed_brackets() {
        assert!(validate_host_input(&sample_host("2001:db8::1")).is_ok());
        assert!(validate_host_input(&sample_host("[2001:db8::1]")).is_ok());
        assert!(validate_host_input(&sample_host("fe80::1%eth0")).is_ok());
        assert!(validate_host_input(&sample_host("[fe80::1%12]")).is_ok());

        assert!(validate_host_input(&sample_host("[2001:db8::1")).is_err());
        assert!(validate_host_input(&sample_host("2001:db8::1]")).is_err());
        assert!(validate_host_input(&sample_host("[example.com]")).is_err());
        assert!(validate_host_input(&sample_host("[]")).is_err());

        let tunnel = TunnelRuleInput {
            id: None,
            host_id: "h1".into(),
            group_id: None,
            name: "v6-fwd".into(),
            tunnel_type: TunnelType::Local,
            listen_host: "[::1]".into(),
            listen_port: 15432,
            dest_host: "2001:db8::5".into(),
            dest_port: 5432,
            dest_server_id: String::new(),
            auto_reconnect: false,
            enabled: false,
            notes: String::new(),
        };
        assert!(validate_tunnel_input(&tunnel, true).is_ok());
    }
}
