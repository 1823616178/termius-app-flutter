//! Pure POSIX command builders and output parsers for tmux session management.
//!
//! Works identically over SSH `exec` channels and local shells (Linux / macOS / WSL).

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use crate::terminal::shell_quote;

const MARKER_NOT_INSTALLED: &str = "__ORBIT_TMUX_NOT_INSTALLED__";
const MARKER_VERSION: &str = "__ORBIT_TMUX_VER__";
const MARKER_NO_SERVER: &str = "__ORBIT_TMUX_NO_SERVER__";
const MARKER_SESSIONS_START: &str = "__ORBIT_TMUX_SESSIONS_START__";
const MARKER_WINDOWS_START: &str = "__ORBIT_TMUX_WINDOWS_START__";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TmuxWindowInfo {
    pub id: String,
    pub index: u32,
    pub name: String,
    pub active: bool,
    pub panes: u32,
    pub current_command: String,
    pub current_path: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TmuxSessionInfo {
    pub id: String,
    pub name: String,
    pub windows_count: u32,
    pub attached: u32,
    pub created_epoch: i64,
    pub activity_epoch: i64,
    pub windows: Vec<TmuxWindowInfo>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TmuxListResult {
    pub installed: bool,
    pub server_running: bool,
    pub version: Option<String>,
    pub sessions: Vec<TmuxSessionInfo>,
    pub error: Option<String>,
}

/// Validates a tmux session/window target or new session name.
/// Rejects empty values, control characters, and tabs/newlines.
pub fn validate_tmux_identifier(raw: &str, field: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(format!("{field}不能为空"));
    }
    if trimmed.len() > 128 {
        return Err(format!("{field}长度不能超过 128 个字符"));
    }
    if trimmed.chars().any(|c| c.is_control()) {
        return Err(format!("{field}不能包含控制字符或换行符"));
    }
    Ok(trimmed.to_string())
}

/// Single-RTT POSIX script that discovers tmux installation, version, sessions, and windows.
pub fn build_list_tmux_command() -> &'static str {
    concat!(
        "if ! command -v tmux >/dev/null 2>&1; then ",
        "printf '__ORBIT_TMUX_NOT_INSTALLED__\\n'; exit 0; ",
        "fi; ",
        "printf '__ORBIT_TMUX_VER__%s\\n' \"$(tmux -V 2>/dev/null || true)\"; ",
        "printf '__ORBIT_TMUX_SESSIONS_START__\\n'; ",
        "if ! tmux list-sessions -F '#{session_id}\t#{session_name}\t#{session_windows}\t#{session_attached}\t#{session_created}\t#{session_activity}' 2>/dev/null; then ",
        "printf '__ORBIT_TMUX_NO_SERVER__\\n'; exit 0; ",
        "fi; ",
        "printf '__ORBIT_TMUX_WINDOWS_START__\\n'; ",
        "tmux list-windows -a -F '#{session_id}\t#{window_id}\t#{window_index}\t#{window_name}\t#{window_active}\t#{window_panes}\t#{pane_current_command}\t#{pane_current_path}' 2>/dev/null || true"
    )
}

pub fn build_create_tmux_command(name: &str, cwd: Option<&str>) -> Result<String, String> {
    let name = validate_tmux_identifier(name, "会话名称")?;
    let mut cmd = format!("tmux new-session -d -s {}", shell_quote(&name));
    if let Some(dir) = cwd.map(str::trim).filter(|s| !s.is_empty()) {
        if dir.chars().any(|c| c.is_control()) {
            return Err("工作目录不能包含控制字符".into());
        }
        cmd.push_str(" -c ");
        cmd.push_str(&shell_quote(dir));
    }
    Ok(cmd)
}

pub fn build_rename_tmux_command(target: &str, new_name: &str) -> Result<String, String> {
    let target = validate_tmux_identifier(target, "目标会话")?;
    let new_name = validate_tmux_identifier(new_name, "新会话名称")?;
    Ok(format!(
        "tmux rename-session -t {} {}",
        shell_quote(&target),
        shell_quote(&new_name)
    ))
}

pub fn build_kill_tmux_command(target: &str) -> Result<String, String> {
    let target = validate_tmux_identifier(target, "目标会话")?;
    Ok(format!("tmux kill-session -t {}", shell_quote(&target)))
}

pub fn build_detach_tmux_command(target: &str) -> Result<String, String> {
    let target = validate_tmux_identifier(target, "目标会话")?;
    Ok(format!("tmux detach-client -s {}", shell_quote(&target)))
}

/// Command sent to a fresh interactive PTY shell to replace the shell with `tmux attach-session`.
/// A leading space avoids polluting bash/zsh history when `ignorespace` is enabled.
pub fn build_attach_tmux_exec_command(
    target: &str,
    window_id: Option<&str>,
) -> Result<String, String> {
    let target = validate_tmux_identifier(target, "目标会话")?;
    let q_target = shell_quote(&target);
    if let Some(win) = window_id.map(str::trim).filter(|s| !s.is_empty()) {
        let win = validate_tmux_identifier(win, "目标窗口")?;
        let q_win = shell_quote(&win);
        Ok(format!(
            " exec tmux select-window -t {q_win} ';' attach-session -t {q_target}"
        ))
    } else {
        Ok(format!(" exec tmux attach-session -t {q_target}"))
    }
}

/// Command typed into an already-running interactive shell (switches client if already inside tmux).
pub fn build_inline_attach_command(
    target: &str,
    window_id: Option<&str>,
) -> Result<String, String> {
    let target = validate_tmux_identifier(target, "目标会话")?;
    let q_target = shell_quote(&target);
    if let Some(win) = window_id.map(str::trim).filter(|s| !s.is_empty()) {
        let win = validate_tmux_identifier(win, "目标窗口")?;
        let q_win = shell_quote(&win);
        Ok(format!(
            "tmux select-window -t {q_win} 2>/dev/null; if [ -n \"$TMUX\" ]; then tmux switch-client -t {q_target}; else tmux attach-session -t {q_target}; fi"
        ))
    } else {
        Ok(format!(
            "if [ -n \"$TMUX\" ]; then tmux switch-client -t {q_target}; else tmux attach-session -t {q_target}; fi"
        ))
    }
}

pub fn parse_tmux_list_output(stdout: &str, stderr: &str) -> TmuxListResult {
    let mut installed = true;
    let mut server_running = true;
    let mut version: Option<String> = None;
    let mut sessions: Vec<TmuxSessionInfo> = Vec::new();
    let mut windows_by_session: HashMap<String, Vec<TmuxWindowInfo>> = HashMap::new();

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Section {
        Header,
        Sessions,
        Windows,
    }
    let mut section = Section::Header;

    for raw_line in stdout.lines() {
        let line = raw_line.trim_end_matches('\r');
        if line == MARKER_NOT_INSTALLED {
            installed = false;
            server_running = false;
            break;
        }
        if let Some(ver) = line.strip_prefix(MARKER_VERSION) {
            let trimmed = ver.trim();
            if !trimmed.is_empty() {
                version = Some(trimmed.to_string());
            }
            continue;
        }
        if line == MARKER_SESSIONS_START {
            section = Section::Sessions;
            continue;
        }
        if line == MARKER_NO_SERVER {
            server_running = false;
            break;
        }
        if line == MARKER_WINDOWS_START {
            section = Section::Windows;
            continue;
        }
        if line.trim().is_empty() {
            continue;
        }

        match section {
            Section::Header => {}
            Section::Sessions => {
                let parts: Vec<&str> = line.split('\t').collect();
                if parts.len() >= 6 {
                    sessions.push(TmuxSessionInfo {
                        id: parts[0].to_string(),
                        name: parts[1].to_string(),
                        windows_count: parts[2].parse().unwrap_or(0),
                        attached: parts[3].parse().unwrap_or(0),
                        created_epoch: parts[4].parse().unwrap_or(0),
                        activity_epoch: parts[5].parse().unwrap_or(0),
                        windows: Vec::new(),
                    });
                }
            }
            Section::Windows => {
                let parts: Vec<&str> = line.split('\t').collect();
                if parts.len() >= 8 {
                    let sess_id = parts[0].to_string();
                    let win = TmuxWindowInfo {
                        id: parts[1].to_string(),
                        index: parts[2].parse().unwrap_or(0),
                        name: parts[3].to_string(),
                        active: parts[4] == "1",
                        panes: parts[5].parse().unwrap_or(1),
                        current_command: parts[6].to_string(),
                        current_path: parts[7..].join("\t"),
                    };
                    windows_by_session.entry(sess_id).or_default().push(win);
                }
            }
        }
    }

    for sess in &mut sessions {
        if let Some(mut wins) = windows_by_session.remove(&sess.id) {
            wins.sort_by_key(|w| w.index);
            if sess.windows_count == 0 {
                sess.windows_count = wins.len() as u32;
            }
            sess.windows = wins;
        }
    }

    // Sort: attached sessions first, then most recently active.
    sessions.sort_by(|a, b| {
        (b.attached > 0)
            .cmp(&(a.attached > 0))
            .then_with(|| b.activity_epoch.cmp(&a.activity_epoch))
            .then_with(|| a.name.cmp(&b.name))
    });

    let err_trimmed = stderr.trim();
    let error = if !installed || !server_running || !sessions.is_empty() || err_trimmed.is_empty() {
        None
    } else {
        Some(err_trimmed.to_string())
    };

    TmuxListResult {
        installed,
        server_running,
        version,
        sessions,
        error,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_full_tmux_sessions_and_windows() {
        let out = concat!(
            "__ORBIT_TMUX_VER__tmux 3.4\n",
            "__ORBIT_TMUX_SESSIONS_START__\n",
            "$0\tdev-api\t2\t1\t1700000000\t1700000500\n",
            "$1\ttrain model\t1\t0\t1700000100\t1700000900\n",
            "__ORBIT_TMUX_WINDOWS_START__\n",
            "$0\t@1\t1\tserver\t0\t2\tnode\t/srv/api\n",
            "$0\t@0\t0\teditor\t1\t1\tnvim\t/srv/api/src\n",
            "$1\t@2\t0\tgpu\t1\t1\tpython3\t/home/ml/proj\n",
        );
        let parsed = parse_tmux_list_output(out, "");
        assert!(parsed.installed);
        assert!(parsed.server_running);
        assert_eq!(parsed.version.as_deref(), Some("tmux 3.4"));
        assert_eq!(parsed.sessions.len(), 2);
        // Attached session sorts first.
        assert_eq!(parsed.sessions[0].name, "dev-api");
        assert_eq!(parsed.sessions[0].attached, 1);
        assert_eq!(parsed.sessions[0].windows.len(), 2);
        assert_eq!(parsed.sessions[0].windows[0].index, 0);
        assert_eq!(parsed.sessions[0].windows[0].current_command, "nvim");
        assert_eq!(parsed.sessions[0].windows[1].index, 1);
        assert_eq!(parsed.sessions[1].name, "train model");
        assert_eq!(parsed.sessions[1].windows[0].current_path, "/home/ml/proj");
    }

    #[test]
    fn parses_not_installed_and_no_server_cleanly() {
        let not_inst = parse_tmux_list_output("__ORBIT_TMUX_NOT_INSTALLED__\n", "");
        assert!(!not_inst.installed);
        assert!(!not_inst.server_running);
        assert!(not_inst.sessions.is_empty());

        let no_srv = parse_tmux_list_output(
            "__ORBIT_TMUX_VER__tmux 3.3a\n__ORBIT_TMUX_SESSIONS_START__\n__ORBIT_TMUX_NO_SERVER__\n",
            "",
        );
        assert!(no_srv.installed);
        assert!(!no_srv.server_running);
        assert_eq!(no_srv.version.as_deref(), Some("tmux 3.3a"));
        assert!(no_srv.sessions.is_empty());
    }

    #[test]
    fn quotes_and_validates_tmux_commands_safely() {
        let attach = build_attach_tmux_exec_command("my's;rm -rf /", Some("@2")).unwrap();
        assert!(attach.contains("select-window -t '@2'"));
        assert!(attach.contains("attach-session -t 'my'\\''s;rm -rf /'"));

        assert!(build_create_tmux_command("", None).is_err());
        assert!(build_create_tmux_command("bad\nname", None).is_err());
        let create = build_create_tmux_command("work-1", Some("/var/log")).unwrap();
        assert_eq!(create, "tmux new-session -d -s 'work-1' -c '/var/log'");
    }
}
