use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};

use orbit_core::models::LocalShellProfile;
use orbit_core::terminal::{terminal_adapter_catalog, TerminalAdapterProfile};

/// Auto-sniffs available local terminal shell environments tailored to the
/// current OS/device (Windows: PowerShell 7 / Windows PowerShell / CMD /
/// Git Bash / Git CMD / WSL distros / MSYS2 / Nushell; Linux & macOS: `$SHELL`
/// + `/etc/shells` + zsh/bash/fish/nu/pwsh/sh; Android: Termux / system sh).
pub fn detect_local_shells() -> Vec<LocalShellProfile> {
    #[cfg(windows)]
    {
        detect_windows_shells()
    }
    #[cfg(target_os = "macos")]
    {
        detect_unix_shells("macos")
    }
    #[cfg(target_os = "android")]
    {
        detect_android_shells()
    }
    #[cfg(all(unix, not(target_os = "macos"), not(target_os = "android")))]
    {
        detect_unix_shells("linux")
    }
}

/// Detects optional local terminal frontends without starting them.  The
/// catalog is stable so Flutter can render a useful launch menu even when a
/// frontend is not installed, while `available` prevents accidental launches.
pub fn detect_terminal_adapters() -> Vec<TerminalAdapterProfile> {
    terminal_adapter_catalog()
        .into_iter()
        .map(|mut adapter| {
            adapter.available = command_available(&adapter.command);
            adapter
        })
        .collect()
}

fn command_available(command: &str) -> bool {
    let command = command.trim();
    if command.is_empty() {
        return false;
    }
    let has_path = command.contains('/') || command.contains('\\');
    if has_path {
        return std::path::Path::new(command).is_file();
    }
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(command);
        if candidate.is_file() {
            return true;
        }
        #[cfg(windows)]
        for suffix in [".exe", ".cmd", ".bat"] {
            if dir.join(format!("{command}{suffix}")).is_file() {
                return true;
            }
        }
    }
    false
}

/// Decodes raw bytes from `wsl.exe --list --quiet` (UTF-16LE on Windows, or
/// UTF-8 when `WSL_UTF8=1`), stripping BOM/nulls and filtering out non-shell
/// Docker/Rancher helper VHD distributions.
pub fn parse_wsl_distro_output(raw: &[u8]) -> Vec<String> {
    let text = decode_utf16le_or_utf8(raw);
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for line in text.lines() {
        let cleaned = line
            .trim()
            .trim_start_matches('\u{feff}')
            .trim_start_matches('*')
            .trim();
        if cleaned.is_empty() {
            continue;
        }
        // Skip internal non-interactive container engine distributions.
        let lower = cleaned.to_ascii_lowercase();
        if lower == "docker-desktop"
            || lower == "docker-desktop-data"
            || lower == "rancher-desktop"
            || lower == "rancher-desktop-data"
        {
            continue;
        }
        // Ignore localized error/info sentences when WSL has no installed distros
        // (e.g. "Windows Subsystem for Linux has no installed distributions."),
        // while preserving valid versioned distro names like "Ubuntu-24.04".
        if cleaned.contains(':')
            || cleaned.contains('：')
            || cleaned.ends_with('.')
            || cleaned.ends_with('。')
            || cleaned.split_whitespace().count() > 2
        {
            continue;
        }
        if seen.insert(lower) {
            out.push(cleaned.to_string());
        }
    }
    out
}

fn decode_utf16le_or_utf8(raw: &[u8]) -> String {
    if raw.is_empty() {
        return String::new();
    }
    let has_utf16le_bom = raw.len() >= 2 && raw[0] == 0xFF && raw[1] == 0xFE;
    let odd_nulls = raw.iter().skip(1).step_by(2).filter(|&&b| b == 0).count();
    let looks_utf16le = has_utf16le_bom || (raw.len() >= 4 && odd_nulls * 3 >= raw.len() / 2);
    if looks_utf16le {
        let slice = if has_utf16le_bom { &raw[2..] } else { raw };
        let units: Vec<u16> = slice
            .chunks_exact(2)
            .map(|c| u16::from_le_bytes([c[0], c[1]]))
            .collect();
        String::from_utf16_lossy(&units)
    } else {
        String::from_utf8_lossy(raw).into_owned()
    }
}

fn find_in_path(binary_name: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(binary_name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

#[cfg(unix)]
fn normalize_dedup_key(path: &Path) -> String {
    let resolved = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    resolved.to_string_lossy().into_owned()
}

fn default_home_dir() -> Option<String> {
    dirs::home_dir()
        .filter(|p| p.is_dir())
        .map(|p| p.to_string_lossy().into_owned())
}

#[cfg(windows)]
fn detect_windows_shells() -> Vec<LocalShellProfile> {
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};
    use std::time::Duration;

    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    let mut profiles: Vec<LocalShellProfile> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    let home = default_home_dir();

    let push_profile = |profiles: &mut Vec<LocalShellProfile>,
                        seen_ids: &mut HashSet<String>,
                        profile: LocalShellProfile| {
        if seen_ids.insert(profile.id.clone()) {
            profiles.push(profile);
        }
    };

    let system_root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".to_string());
    let program_files =
        std::env::var("ProgramFiles").unwrap_or_else(|_| r"C:\Program Files".to_string());
    let program_files_x86 = std::env::var("ProgramFiles(x86)")
        .unwrap_or_else(|_| r"C:\Program Files (x86)".to_string());
    let local_app_data = std::env::var("LOCALAPPDATA").unwrap_or_default();
    let user_profile = std::env::var("USERPROFILE").unwrap_or_default();

    // 1. PowerShell 7+ (pwsh.exe)
    let pwsh_candidates: Vec<PathBuf> = [
        find_in_path("pwsh.exe"),
        Some(PathBuf::from(&program_files).join(r"PowerShell\7\pwsh.exe")),
        Some(PathBuf::from(&program_files).join(r"PowerShell\7-preview\pwsh.exe")),
        (!local_app_data.is_empty())
            .then(|| PathBuf::from(&local_app_data).join(r"Microsoft\WindowsApps\pwsh.exe")),
    ]
    .into_iter()
    .flatten()
    .collect();
    if let Some(exe) = pwsh_candidates.into_iter().find(|p| p.is_file()) {
        let exe_str = exe.to_string_lossy().into_owned();
        push_profile(
            &mut profiles,
            &mut seen_ids,
            LocalShellProfile {
                id: "pwsh".into(),
                name: "PowerShell 7".into(),
                kind: "powershell".into(),
                badge: "PS7".into(),
                executable: exe_str.clone(),
                args: vec!["-NoLogo".into()],
                env: BTreeMap::new(),
                cwd: home.clone(),
                platform: "windows".into(),
                description: exe_str,
                is_default: false,
            },
        );
    }

    // 2. Windows PowerShell 5.1 (powershell.exe)
    let win_ps_candidates: Vec<PathBuf> = [
        Some(
            PathBuf::from(&system_root)
                .join(r"System32\WindowsPowerShell\v1.0\powershell.exe"),
        ),
        find_in_path("powershell.exe"),
    ]
    .into_iter()
    .flatten()
    .collect();
    if let Some(exe) = win_ps_candidates.into_iter().find(|p| p.is_file()) {
        let exe_str = exe.to_string_lossy().into_owned();
        push_profile(
            &mut profiles,
            &mut seen_ids,
            LocalShellProfile {
                id: "powershell".into(),
                name: "Windows PowerShell".into(),
                kind: "powershell".into(),
                badge: "PS".into(),
                executable: exe_str.clone(),
                args: vec!["-NoLogo".into()],
                env: BTreeMap::new(),
                cwd: home.clone(),
                platform: "windows".into(),
                description: exe_str,
                is_default: false,
            },
        );
    }

    // 3. Command Prompt (cmd.exe)
    let cmd_candidates: Vec<PathBuf> = [
        std::env::var_os("ComSpec").map(PathBuf::from),
        Some(PathBuf::from(&system_root).join(r"System32\cmd.exe")),
        find_in_path("cmd.exe"),
    ]
    .into_iter()
    .flatten()
    .collect();
    if let Some(exe) = cmd_candidates.into_iter().find(|p| p.is_file()) {
        let exe_str = exe.to_string_lossy().into_owned();
        push_profile(
            &mut profiles,
            &mut seen_ids,
            LocalShellProfile {
                id: "cmd".into(),
                name: "命令提示符 (CMD)".into(),
                kind: "cmd".into(),
                badge: "CMD".into(),
                executable: exe_str.clone(),
                args: Vec::new(),
                env: BTreeMap::new(),
                cwd: home.clone(),
                platform: "windows".into(),
                description: exe_str,
                is_default: false,
            },
        );
    }

    // 4. Git for Windows (Git Bash + Git CMD)
    let mut git_roots: Vec<PathBuf> = Vec::new();
    if let Some(git_exe) = find_in_path("git.exe") {
        // Typical layout: <GitRoot>\cmd\git.exe or <GitRoot>\bin\git.exe or <GitRoot>\mingw64\bin\git.exe
        if let Some(parent) = git_exe.parent() {
            if let Some(grandparent) = parent.parent() {
                git_roots.push(grandparent.to_path_buf());
                if let Some(great) = grandparent.parent() {
                    git_roots.push(great.to_path_buf());
                }
            }
        }
    }
    git_roots.push(PathBuf::from(&program_files).join("Git"));
    git_roots.push(PathBuf::from(&program_files_x86).join("Git"));
    if !local_app_data.is_empty() {
        git_roots.push(PathBuf::from(&local_app_data).join(r"Programs\Git"));
    }
    if !user_profile.is_empty() {
        git_roots.push(PathBuf::from(&user_profile).join(r"scoop\apps\git\current"));
    }

    // Git Bash: invoke <GitRoot>\bin\bash.exe (or usr\bin\bash.exe) directly so it
    // runs natively inside ConPTY instead of spawning an external mintty window.
    let mut git_bash_exe: Option<PathBuf> = None;
    let mut git_cmd_exe: Option<PathBuf> = None;
    for root in &git_roots {
        if git_bash_exe.is_none() {
            for rel in [r"bin\bash.exe", r"usr\bin\bash.exe"] {
                let candidate = root.join(rel);
                if candidate.is_file() {
                    git_bash_exe = Some(candidate);
                    break;
                }
            }
        }
        if git_cmd_exe.is_none() {
            let candidate = root.join("git-cmd.exe");
            if candidate.is_file() {
                git_cmd_exe = Some(candidate);
            }
        }
    }

    if let Some(exe) = git_bash_exe {
        let exe_str = exe.to_string_lossy().into_owned();
        let mut env = BTreeMap::new();
        env.insert("CHERE_INVOKING".into(), "1".into());
        push_profile(
            &mut profiles,
            &mut seen_ids,
            LocalShellProfile {
                id: "git-bash".into(),
                name: "Git Bash".into(),
                kind: "git-bash".into(),
                badge: "BASH".into(),
                executable: exe_str.clone(),
                args: vec!["--login".into(), "-i".into()],
                env,
                cwd: home.clone(),
                platform: "windows".into(),
                description: exe_str,
                is_default: false,
            },
        );
    }

    if let Some(exe) = git_cmd_exe {
        let exe_str = exe.to_string_lossy().into_owned();
        push_profile(
            &mut profiles,
            &mut seen_ids,
            LocalShellProfile {
                id: "git-cmd".into(),
                name: "Git CMD".into(),
                kind: "git-cmd".into(),
                badge: "GIT".into(),
                executable: exe_str.clone(),
                args: vec!["--no-cd".into()],
                env: BTreeMap::new(),
                cwd: home.clone(),
                platform: "windows".into(),
                description: exe_str,
                is_default: false,
            },
        );
    }

    // 5. WSL (Windows Subsystem for Linux) — enumerate all installed distributions
    let wsl_candidates: Vec<PathBuf> = [
        Some(PathBuf::from(&system_root).join(r"System32\wsl.exe")),
        find_in_path("wsl.exe"),
    ]
    .into_iter()
    .flatten()
    .collect();
    if let Some(wsl_exe) = wsl_candidates.into_iter().find(|p| p.is_file()) {
        let wsl_str = wsl_exe.to_string_lossy().into_owned();
        let distros = probe_wsl_distros(&wsl_exe, Duration::from_millis(1600));
        for (idx, distro) in distros.into_iter().enumerate() {
            let desc = if idx == 0 {
                format!("WSL 默认发行版 · {distro}")
            } else {
                format!("WSL 发行版 · {distro}")
            };
            push_profile(
                &mut profiles,
                &mut seen_ids,
                LocalShellProfile {
                    id: format!("wsl:{distro}"),
                    name: format!("WSL · {distro}"),
                    kind: "wsl".into(),
                    badge: "WSL".into(),
                    executable: wsl_str.clone(),
                    args: vec!["-d".into(), distro, "--cd".into(), "~".into()],
                    env: BTreeMap::new(),
                    cwd: home.clone(),
                    platform: "windows".into(),
                    description: desc,
                    is_default: false,
                },
            );
        }
    }

    // 6. MSYS2 (UCRT64 / MINGW64) if installed
    let msys_bash = PathBuf::from(r"C:\msys64\usr\bin\bash.exe");
    if msys_bash.is_file() {
        let exe_str = msys_bash.to_string_lossy().into_owned();
        let mut env = BTreeMap::new();
        env.insert("MSYSTEM".into(), "UCRT64".into());
        env.insert("CHERE_INVOKING".into(), "1".into());
        push_profile(
            &mut profiles,
            &mut seen_ids,
            LocalShellProfile {
                id: "msys2-ucrt64".into(),
                name: "MSYS2 UCRT64".into(),
                kind: "msys2".into(),
                badge: "MSYS".into(),
                executable: exe_str.clone(),
                args: vec!["--login".into(), "-i".into()],
                env,
                cwd: home.clone(),
                platform: "windows".into(),
                description: exe_str,
                is_default: false,
            },
        );
    }

    // 7. Nushell if installed on PATH
    if let Some(nu_exe) = find_in_path("nu.exe") {
        let exe_str = nu_exe.to_string_lossy().into_owned();
        push_profile(
            &mut profiles,
            &mut seen_ids,
            LocalShellProfile {
                id: "nushell".into(),
                name: "Nushell".into(),
                kind: "nushell".into(),
                badge: "NU".into(),
                executable: exe_str.clone(),
                args: Vec::new(),
                env: BTreeMap::new(),
                cwd: home.clone(),
                platform: "windows".into(),
                description: exe_str,
                is_default: false,
            },
        );
    }

    // Mark the first (highest-priority: PowerShell 7 > Windows PowerShell > CMD) shell as default.
    if let Some(first) = profiles.first_mut() {
        first.is_default = true;
    }

    fn probe_wsl_distros(wsl_exe: &Path, timeout: Duration) -> Vec<String> {
        let exe = wsl_exe.to_path_buf();
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::Builder::new()
            .name("orbit-wsl-sniff".into())
            .spawn(move || {
                let mut child = match Command::new(&exe)
                    .args(["--list", "--quiet"])
                    .stdin(Stdio::null())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .creation_flags(CREATE_NO_WINDOW)
                    .spawn()
                {
                    Ok(c) => c,
                    Err(_) => return,
                };
                let start = std::time::Instant::now();
                loop {
                    match child.try_wait() {
                        Ok(Some(status)) => {
                            if status.success() {
                                if let Ok(out) = child.wait_with_output() {
                                    let _ = tx.send(parse_wsl_distro_output(&out.stdout));
                                }
                            }
                            return;
                        }
                        Ok(None) => {
                            if start.elapsed() >= timeout {
                                let _ = child.kill();
                                let _ = child.wait();
                                return;
                            }
                            std::thread::sleep(Duration::from_millis(25));
                        }
                        Err(_) => return,
                    }
                }
            })
            .ok();
        rx.recv_timeout(timeout + Duration::from_millis(120))
            .unwrap_or_default()
    }

    profiles
}

#[cfg(all(unix, not(target_os = "android")))]
fn detect_unix_shells(platform_tag: &str) -> Vec<LocalShellProfile> {
    let mut profiles: Vec<LocalShellProfile> = Vec::new();
    let mut seen_paths: HashSet<String> = HashSet::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    let home = default_home_dir();

    let mut try_add = |path: PathBuf, is_default: bool| {
        if !path.is_file() {
            return;
        }
        let dedup = normalize_dedup_key(&path);
        if !seen_paths.insert(dedup) {
            return;
        }
        let bin = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("sh")
            .to_ascii_lowercase();
        let (kind, badge, display, args) = match bin.as_str() {
            "zsh" => ("zsh", "ZSH", "Zsh", vec!["-l".to_string()]),
            "bash" => ("bash", "BASH", "Bash", vec!["-l".to_string()]),
            "fish" => ("fish", "FISH", "Fish", vec!["-l".to_string()]),
            "nu" => ("nushell", "NU", "Nushell", Vec::new()),
            "pwsh" => ("powershell", "PS7", "PowerShell", vec!["-NoLogo".to_string()]),
            "dash" => ("sh", "SH", "Dash", Vec::new()),
            "sh" => ("sh", "SH", "POSIX Shell (sh)", Vec::new()),
            "tcsh" | "csh" => ("sh", "CSH", "C Shell", Vec::new()),
            "ksh" | "mksh" => ("sh", "KSH", "KornShell", Vec::new()),
            _ => return,
        };
        let mut id = bin.clone();
        if !seen_ids.insert(id.clone()) {
            let mut n = 2usize;
            while !seen_ids.insert(format!("{bin}-{n}")) {
                n += 1;
            }
            id = format!("{bin}-{n}");
        }
        let exe_str = path.to_string_lossy().into_owned();
        profiles.push(LocalShellProfile {
            id,
            name: display.to_string(),
            kind: kind.to_string(),
            badge: badge.to_string(),
            executable: exe_str.clone(),
            args,
            env: BTreeMap::new(),
            cwd: home.clone(),
            platform: platform_tag.to_string(),
            description: exe_str,
            is_default,
        });
    };

    // 1. User's configured login shell ($SHELL) takes top priority.
    if let Ok(env_shell) = std::env::var("SHELL") {
        let trimmed = env_shell.trim();
        if !trimmed.is_empty() {
            try_add(PathBuf::from(trimmed), true);
        }
    }

    // 2. Well-known interactive shells across macOS (Homebrew/Apple) & Linux.
    let candidates = [
        "/opt/homebrew/bin/zsh",
        "/usr/local/bin/zsh",
        "/bin/zsh",
        "/usr/bin/zsh",
        "/opt/homebrew/bin/bash",
        "/usr/local/bin/bash",
        "/bin/bash",
        "/usr/bin/bash",
        "/opt/homebrew/bin/fish",
        "/usr/local/bin/fish",
        "/usr/bin/fish",
        "/opt/homebrew/bin/nu",
        "/usr/local/bin/nu",
        "/usr/bin/nu",
        "/opt/homebrew/bin/pwsh",
        "/usr/local/bin/pwsh",
        "/usr/bin/pwsh",
        "/bin/sh",
        "/usr/bin/sh",
    ];
    for c in candidates {
        try_add(PathBuf::from(c), false);
    }

    // 3. Also inspect PATH and /etc/shells for custom installations (e.g. ~/.cargo/bin/nu).
    for bin in ["zsh", "bash", "fish", "nu", "pwsh"] {
        if let Some(found) = find_in_path(bin) {
            try_add(found, false);
        }
    }
    if let Ok(content) = std::fs::read_to_string("/etc/shells") {
        for line in content.lines() {
            let t = line.trim();
            if t.is_empty() || t.starts_with('#') {
                continue;
            }
            try_add(PathBuf::from(t), false);
        }
    }

    if !profiles.iter().any(|p| p.is_default) {
        if let Some(first) = profiles.first_mut() {
            first.is_default = true;
        }
    }

    profiles
}

#[cfg(target_os = "android")]
fn detect_android_shells() -> Vec<LocalShellProfile> {
    let mut profiles: Vec<LocalShellProfile> = Vec::new();
    let mut seen_paths: HashSet<String> = HashSet::new();
    let cwd = std::env::var("HOME")
        .ok()
        .filter(|p| Path::new(p).is_dir())
        .or_else(|| Path::new("/sdcard").is_dir().then(|| "/sdcard".to_string()))
        .or_else(|| Some("/".to_string()));

    let candidates: &[(&str, &str, &str, &str, &str, &[&str])] = &[
        (
            "termux-zsh",
            "Termux Zsh",
            "zsh",
            "ZSH",
            "/data/data/com.termux/files/usr/bin/zsh",
            &["-l"],
        ),
        (
            "termux-bash",
            "Termux Bash",
            "bash",
            "BASH",
            "/data/data/com.termux/files/usr/bin/bash",
            &["-l"],
        ),
        (
            "termux-fish",
            "Termux Fish",
            "fish",
            "FISH",
            "/data/data/com.termux/files/usr/bin/fish",
            &["-l"],
        ),
        (
            "android-bash",
            "Android Bash",
            "bash",
            "BASH",
            "/system/xbin/bash",
            &[],
        ),
        (
            "android-sh",
            "Android Shell (sh)",
            "sh",
            "SH",
            "/system/bin/sh",
            &[],
        ),
    ];

    for (id, name, kind, badge, path_str, args) in candidates {
        let path = PathBuf::from(path_str);
        if !path.is_file() {
            continue;
        }
        if !seen_paths.insert(normalize_dedup_key(&path)) {
            continue;
        }
        profiles.push(LocalShellProfile {
            id: (*id).to_string(),
            name: (*name).to_string(),
            kind: (*kind).to_string(),
            badge: (*badge).to_string(),
            executable: (*path_str).to_string(),
            args: args.iter().map(|s| (*s).to_string()).collect(),
            env: BTreeMap::new(),
            cwd: cwd.clone(),
            platform: "android".to_string(),
            description: (*path_str).to_string(),
            is_default: profiles.is_empty(),
        });
    }

    profiles
}
