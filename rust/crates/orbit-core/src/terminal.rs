//! Shared terminal launch adapters.
//!
//! Adapters are deliberately data-only.  Local PTYs execute the command and
//! SSH sessions type the same command into an already allocated shell.  This
//! keeps tmux and coding-agent integration out of the transport implementations
//! and gives both transports identical validation and session naming rules.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TerminalAdapterProfile {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub badge: String,
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    pub description: String,
    #[serde(default)]
    pub available: bool,
    #[serde(default = "default_true")]
    pub local: bool,
    #[serde(default = "default_true")]
    pub remote: bool,
}

const fn default_true() -> bool {
    true
}

/// Built-in terminal frontends.  The executable is intentionally passed as an
/// argv item to local PTYs.  Remote startup uses `remote_command`, which quotes
/// every item before writing it to the remote shell.
pub fn terminal_adapter_catalog() -> Vec<TerminalAdapterProfile> {
    vec![
        TerminalAdapterProfile {
            id: "tmux".into(),
            name: "tmux 持久会话".into(),
            kind: "multiplexer".into(),
            badge: "TMUX".into(),
            command: "tmux".into(),
            args: vec!["new-session".into(), "-A".into()],
            description: "连接到已有 tmux 会话，或创建一个可恢复的新会话".into(),
            available: false,
            local: true,
            remote: true,
        },
        TerminalAdapterProfile {
            id: "codex".into(),
            name: "OpenAI Codex".into(),
            kind: "agent".into(),
            badge: "CODEX".into(),
            command: "codex".into(),
            args: Vec::new(),
            description: "启动 Codex CLI 交互终端".into(),
            available: false,
            local: true,
            remote: true,
        },
        TerminalAdapterProfile {
            id: "claude".into(),
            name: "Claude Code".into(),
            kind: "agent".into(),
            badge: "CLAUDE".into(),
            command: "claude".into(),
            args: Vec::new(),
            description: "启动 Claude Code 交互终端".into(),
            available: false,
            local: true,
            remote: true,
        },
        TerminalAdapterProfile {
            id: "aider".into(),
            name: "Aider".into(),
            kind: "agent".into(),
            badge: "AIDER".into(),
            command: "aider".into(),
            args: Vec::new(),
            description: "启动 Aider 交互终端".into(),
            available: false,
            local: true,
            remote: true,
        },
        TerminalAdapterProfile {
            id: "cursor-agent".into(),
            name: "Cursor Agent".into(),
            kind: "agent".into(),
            badge: "CURSOR".into(),
            command: "cursor-agent".into(),
            args: Vec::new(),
            description: "启动 Cursor Agent CLI 交互终端".into(),
            available: false,
            local: true,
            remote: true,
        },
        TerminalAdapterProfile {
            id: "gemini".into(),
            name: "Gemini CLI".into(),
            kind: "agent".into(),
            badge: "GEMINI".into(),
            command: "gemini".into(),
            args: Vec::new(),
            description: "启动 Gemini CLI 交互终端".into(),
            available: false,
            local: true,
            remote: true,
        },
        TerminalAdapterProfile {
            id: "opencode".into(),
            name: "OpenCode".into(),
            kind: "agent".into(),
            badge: "OPEN".into(),
            command: "opencode".into(),
            args: Vec::new(),
            description: "启动 OpenCode 交互终端".into(),
            available: false,
            local: true,
            remote: true,
        },
    ]
}

pub fn terminal_adapter(id: &str) -> Option<TerminalAdapterProfile> {
    let id = id.trim().to_ascii_lowercase();
    terminal_adapter_catalog()
        .into_iter()
        .find(|item| item.id == id)
}

/// Returns the local executable and argv for an adapter.
pub fn local_adapter_command(
    id: &str,
    session_id: &str,
    requested_session: Option<&str>,
) -> Option<(String, Vec<String>)> {
    let adapter = terminal_adapter(id)?;
    let mut args = adapter.args;
    if adapter.id == "tmux" {
        args.push("-s".into());
        args.push(tmux_session_name(session_id, requested_session));
    }
    Some((adapter.command, args))
}

/// Returns a shell-safe command for a remote interactive shell.
pub fn remote_adapter_command(
    id: &str,
    session_id: &str,
    requested_session: Option<&str>,
) -> Option<String> {
    let (command, args) = local_adapter_command(id, session_id, requested_session)?;
    let quoted_command = shell_quote(&command);
    let mut words = Vec::with_capacity(args.len() + 1);
    words.push(quoted_command.clone());
    words.extend(args.iter().map(|arg| shell_quote(arg)));
    let label = shell_quote(&format!("Orbit adapter {} not found", id.trim()));
    Some(format!(
        "command -v {quoted_command} >/dev/null 2>&1 || {{ printf '%s\\n' {label} >&2; exit 127; }}; exec {}",
        words.join(" ")
    ))
}

/// Limit the tmux name to characters accepted consistently by tmux versions
/// and shells.  A caller-provided name is optional and never interpreted as a
/// shell fragment.
pub fn tmux_session_name(session_id: &str, requested: Option<&str>) -> String {
    let requested = requested.map(str::trim).filter(|value| !value.is_empty());
    let source = requested.unwrap_or(session_id);
    let mut name: String = source
        .chars()
        .filter(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '.' | '_' | '-'))
        .take(48)
        .collect();
    if name.is_empty() {
        name = "orbit".into();
    }
    if !name.starts_with("orbit-") && requested.is_none() {
        name.insert_str(0, "orbit-");
    }
    name
}

/// POSIX shell single-quote escaping.  This is used only for fixed adapter
/// commands and generated session names, never for arbitrary shell scripts.
pub fn shell_quote(value: &str) -> String {
    if value.is_empty() {
        return "''".into();
    }
    let mut out = String::with_capacity(value.len() + 2);
    out.push('\'');
    for ch in value.chars() {
        if ch == '\'' {
            out.push_str("'\\''");
        } else {
            out.push(ch);
        }
    }
    out.push('\'');
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tmux_names_are_stable_and_shell_safe() {
        assert_eq!(tmux_session_name("ssh:abc/123", None), "orbit-sshabc123");
        assert_eq!(
            tmux_session_name("ignored", Some("prod; rm -rf /")),
            "prodrm-rf"
        );
        assert!(remote_adapter_command("tmux", "sid", Some("a'b"))
            .unwrap()
            .contains("'ab'"));
        assert!(remote_adapter_command("tmux", "sid", None)
            .unwrap()
            .contains("exec 'tmux'"));
    }

    #[test]
    fn every_catalog_entry_has_a_launch_command() {
        for adapter in terminal_adapter_catalog() {
            let (command, _) = local_adapter_command(&adapter.id, "sid", None).unwrap();
            assert_eq!(command, adapter.command);
        }
    }
}
