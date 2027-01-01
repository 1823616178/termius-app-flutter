use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use chrono::Utc;
use parking_lot::Mutex;
use regex::Regex;
use std::sync::LazyLock as Lazy;

const MAX_LOG_BYTES: u64 = 2 * 1024 * 1024;

pub struct DiagnosticLog {
    path: PathBuf,
    lock: Mutex<()>,
}

impl DiagnosticLog {
    pub fn new(app_data_dir: &Path) -> Self {
        let _ = fs::create_dir_all(app_data_dir);
        Self {
            path: app_data_dir.join("diagnostics.log"),
            lock: Mutex::new(()),
        }
    }

    pub fn write(&self, scope: &str, message: &str) {
        let _guard = self.lock.lock();
        if let Ok(meta) = fs::metadata(&self.path) {
            if meta.len() >= MAX_LOG_BYTES {
                let backup = self.path.with_extension("log.1");
                let _ = fs::rename(&self.path, backup);
            }
        }
        let sanitized = scrub_secrets(message);
        if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&self.path) {
            let _ = writeln!(file, "[{}] [{}] {}", Utc::now().to_rfc3339(), scope, sanitized);
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

/// Redacts credentials and key material before a line reaches `diagnostics.log`.
///
/// Log lines come from network/protocol errors, so they may echo passwords,
/// bearer tokens, URL userinfo or PEM private keys. Everything is rewritten
/// in place instead of dropping the line, keeping the log diagnosable.
fn scrub_secrets(input: &str) -> String {
    let flattened = input.replace(['\r', '\n'], " ");
    let bounded: String = flattened.chars().take(2048).collect();
    let mut out = bounded;

    // PEM private key blocks (multi-line keys are already flattened above).
    out = PEM_BLOCK_RE
        .replace_all(&out, "[REDACTED PRIVATE KEY]")
        .into_owned();
    // scheme://user:password@host -> scheme://[REDACTED]@host
    out = URL_USERINFO_RE
        .replace_all(&out, "${scheme}[REDACTED]@")
        .into_owned();
    // Authorization: Bearer <token> / Basic <token>
    out = AUTH_HEADER_RE
        .replace_all(&out, "${prefix}[REDACTED]")
        .into_owned();
    // key=value / key: value pairs whose key looks like a credential.
    out = SECRET_ASSIGN_RE
        .replace_all(&out, "${key}${sep}[REDACTED]")
        .into_owned();
    // sshpass -p <password>
    out = SSHPASS_RE
        .replace_all(&out, "${prefix}[REDACTED]")
        .into_owned();
    out
}

static URL_USERINFO_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"(?P<scheme>[a-zA-Z][a-zA-Z0-9+.\-]*://)([^\s/,;]+)@")
        .expect("valid url userinfo regex")
});

static AUTH_HEADER_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(
        r#"(?i)(?P<prefix>["']?(?:authorization|proxy-authorization)["']?\s*[:=]\s*)(?P<value>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|(?:bearer|basic|token)\s+[^\s,;&"'\}\]\)]+|[^\s,;&"'\}\]\)]+)"#,
    )
    .expect("valid auth header regex")
});

static SECRET_ASSIGN_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(
        r#"(?i)(?P<key>["']?[\w.\-]*(?:password|passwd|passphrase|secret|token|api[_-]?key|private[_-]?key|recovery[_-]?key|vault[_-]?key|credential|authorization|cookie|session[_-]?id)[\w.\-]*["']?\s*)(?P<sep>[:=]\s*)(?P<value>\[REDACTED(?: PRIVATE KEY)?\]|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|(?:bearer|basic|token)\s+[^\s,;&"'\}\]\)]+|[^\s,;&"'\}\]\)]+)"#,
    )
    .expect("valid secret assignment regex")
});

static SSHPASS_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r#"(?i)(?P<prefix>sshpass\s+-p\s*)(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\S+)"#)
        .expect("valid sshpass regex")
});

static PEM_BLOCK_RE: Lazy<Regex> = Lazy::new(|| {
    Regex::new(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)")
        .expect("valid pem regex")
});

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scrub_secrets_redacts_passwords_tokens_and_keys() {
        let line = "login failed password=hunter2 for user bob";
        let scrubbed = scrub_secrets(line);
        assert!(!scrubbed.contains("hunter2"), "got: {scrubbed}");
        assert!(scrubbed.contains("password=[REDACTED]"), "got: {scrubbed}");
        assert!(scrubbed.contains("user bob"), "got: {scrubbed}");
    }

    #[test]
    fn scrub_secrets_redacts_url_userinfo_and_bearer_tokens() {
        let scrubbed = scrub_secrets(
            "GET https://alice:s3cret@sync.example.com/api?x=1 Authorization: Bearer abc.def.ghi",
        );
        assert!(!scrubbed.contains("s3cret"), "got: {scrubbed}");
        assert!(!scrubbed.contains("abc.def.ghi"), "got: {scrubbed}");
        assert!(scrubbed.contains("https://[REDACTED]@sync.example.com"), "got: {scrubbed}");
        assert!(scrubbed.contains("Authorization: [REDACTED]"), "got: {scrubbed}");
        assert!(!scrubbed.contains("[REDACTED]]"), "got: {scrubbed}");

        let at_in_pw = scrub_secrets(
            "https://alice:p@ss@sync.example.com/api?email=bob@example.com",
        );
        assert!(!at_in_pw.contains("p@ss"), "got: {at_in_pw}");
        assert!(
            at_in_pw.contains("https://[REDACTED]@sync.example.com/api?email=bob@example.com"),
            "got: {at_in_pw}"
        );
    }

    #[test]
    fn scrub_secrets_redacts_json_credentials_and_quoted_sshpass() {
        let json_line = r#"response {"password":"my \"secret\" pass","access_token": "eyJ.payload.sig", "Authorization": "Bearer tok_999", "recovery_key": "SPM1-ABCD", "user": "alice"}"#;
        let scrubbed = scrub_secrets(json_line);
        assert!(!scrubbed.contains("secret"), "got: {scrubbed}");
        assert!(!scrubbed.contains("eyJ.payload.sig"), "got: {scrubbed}");
        assert!(!scrubbed.contains("tok_999"), "got: {scrubbed}");
        assert!(!scrubbed.contains("SPM1-ABCD"), "got: {scrubbed}");
        assert!(scrubbed.contains(r#""password":[REDACTED]"#), "got: {scrubbed}");
        assert!(scrubbed.contains(r#""access_token": [REDACTED]"#), "got: {scrubbed}");
        assert!(scrubbed.contains(r#""Authorization": [REDACTED]"#), "got: {scrubbed}");
        assert!(scrubbed.contains(r#""user": "alice""#), "got: {scrubbed}");

        let sshpass_line = r#"exec sshpass -p "multi word secret" ssh root@10.0.0.1"#;
        let scrubbed_sshpass = scrub_secrets(sshpass_line);
        assert!(!scrubbed_sshpass.contains("multi"), "got: {scrubbed_sshpass}");
        assert!(!scrubbed_sshpass.contains("secret"), "got: {scrubbed_sshpass}");
        assert!(
            scrubbed_sshpass.contains("sshpass -p [REDACTED] ssh root@10.0.0.1"),
            "got: {scrubbed_sshpass}"
        );
    }

    #[test]
    fn scrub_secrets_flattens_pem_private_keys_and_newlines() {
        let scrubbed = scrub_secrets(
            "key dump\n-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaA==\n-----END OPENSSH PRIVATE KEY-----\nnext",
        );
        assert!(!scrubbed.contains("b3BlbnNzaA=="), "got: {scrubbed}");
        assert!(!scrubbed.contains('\n'), "got: {scrubbed}");
        assert!(scrubbed.contains("[REDACTED PRIVATE KEY]"), "got: {scrubbed}");

        let long_pem = format!(
            "-----BEGIN RSA PRIVATE KEY-----\n{}\n-----END RSA PRIVATE KEY-----",
            "A".repeat(3000)
        );
        let scrubbed_long = scrub_secrets(&long_pem);
        assert_eq!(scrubbed_long, "[REDACTED PRIVATE KEY]");
    }

    #[test]
    fn scrub_secrets_keeps_ordinary_messages_readable() {
        let line = "ssh handshake failed: connection reset by peer";
        assert_eq!(scrub_secrets(line), line);
        assert!(scrub_secrets(&"x".repeat(4096)).chars().count() <= 2048);
    }
}
