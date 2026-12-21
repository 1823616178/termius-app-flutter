//! Async SOCKS5 (RFC 1928 / RFC 1929) and HTTP CONNECT proxy tunnel clients,
//! plus OpenSSH private key inspection & Ed25519 generation helpers.

use std::net::IpAddr;

use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use orbit_core::known_hosts::fingerprint_from_key_bytes;
use russh::keys::ssh_key::private::Ed25519Keypair;
use russh::keys::{decode_secret_key, PrivateKey, PublicKeyBase64};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

use crate::SshError;

#[derive(Debug, Clone)]
pub struct ProxyConfig {
    pub kind: String, // "socks5" | "http"
    pub host: String,
    pub port: u16,
    pub username: Option<String>,
    pub password: Option<String>,
}

/// Establishes a TCP stream to `target_host:target_port` via a SOCKS5 or HTTP CONNECT proxy.
pub async fn connect_via_proxy(
    proxy: &ProxyConfig,
    target_host: &str,
    target_port: u16,
) -> Result<TcpStream, SshError> {
    let kind = proxy.kind.trim().to_ascii_lowercase();
    let mut stream = TcpStream::connect((proxy.host.as_str(), proxy.port))
        .await
        .map_err(|e| {
            SshError::Connect(format!(
                "无法连接到代理服务器 {}:{} ({e})",
                proxy.host, proxy.port
            ))
        })?;
    let _ = stream.set_nodelay(true);

    match kind.as_str() {
        "socks5" => {
            socks5_handshake(
                &mut stream,
                target_host,
                target_port,
                proxy.username.as_deref(),
                proxy.password.as_deref(),
            )
            .await?;
            Ok(stream)
        }
        "http" => {
            http_connect_handshake(
                &mut stream,
                target_host,
                target_port,
                proxy.username.as_deref(),
                proxy.password.as_deref(),
            )
            .await?;
            Ok(stream)
        }
        other => Err(SshError::Connect(format!("不支持的代理协议: {other}"))),
    }
}

async fn socks5_handshake(
    stream: &mut TcpStream,
    target_host: &str,
    target_port: u16,
    username: Option<&str>,
    password: Option<&str>,
) -> Result<(), SshError> {
    let has_auth = username.is_some_and(|u| !u.is_empty());
    let greeting: Vec<u8> = if has_auth {
        vec![0x05, 0x02, 0x00, 0x02]
    } else {
        vec![0x05, 0x01, 0x00]
    };
    stream
        .write_all(&greeting)
        .await
        .map_err(|e| SshError::Connect(format!("SOCKS5 握手发送失败: {e}")))?;

    let mut resp = [0u8; 2];
    stream
        .read_exact(&mut resp)
        .await
        .map_err(|e| SshError::Connect(format!("SOCKS5 握手响应读取失败: {e}")))?;
    if resp[0] != 0x05 {
        return Err(SshError::Connect("代理服务器返回的不是有效的 SOCKS5 协议".into()));
    }

    match resp[1] {
        0x00 => {}
        0x02 => {
            let user = username.unwrap_or("").as_bytes();
            let pass = password.unwrap_or("").as_bytes();
            if user.len() > 255 || pass.len() > 255 {
                return Err(SshError::Connect("SOCKS5 代理用户名或密码过长".into()));
            }
            let mut auth_req = Vec::with_capacity(3 + user.len() + pass.len());
            auth_req.push(0x01);
            auth_req.push(user.len() as u8);
            auth_req.extend_from_slice(user);
            auth_req.push(pass.len() as u8);
            auth_req.extend_from_slice(pass);
            stream
                .write_all(&auth_req)
                .await
                .map_err(|e| SshError::Connect(format!("SOCKS5 认证发送失败: {e}")))?;
            let mut auth_resp = [0u8; 2];
            stream
                .read_exact(&mut auth_resp)
                .await
                .map_err(|e| SshError::Connect(format!("SOCKS5 认证响应读取失败: {e}")))?;
            if auth_resp[1] != 0x00 {
                return Err(SshError::Connect("SOCKS5 代理用户名或密码认证失败".into()));
            }
        }
        0xFF => {
            return Err(SshError::Connect("SOCKS5 代理拒绝了所有认证方式".into()));
        }
        method => {
            return Err(SshError::Connect(format!(
                "SOCKS5 代理要求不支持的认证方式: 0x{method:02x}"
            )));
        }
    }

    let mut req = Vec::with_capacity(6 + target_host.len());
    req.extend_from_slice(&[0x05, 0x01, 0x00]); // VER, CONNECT, RSV
    if let Ok(ip) = target_host.parse::<IpAddr>() {
        match ip {
            IpAddr::V4(v4) => {
                req.push(0x01);
                req.extend_from_slice(&v4.octets());
            }
            IpAddr::V6(v6) => {
                req.push(0x04);
                req.extend_from_slice(&v6.octets());
            }
        }
    } else {
        let host_bytes = target_host.as_bytes();
        if host_bytes.is_empty() || host_bytes.len() > 255 {
            return Err(SshError::Connect("目标主机名长度超出 SOCKS5 限制".into()));
        }
        req.push(0x03);
        req.push(host_bytes.len() as u8);
        req.extend_from_slice(host_bytes);
    }
    req.extend_from_slice(&target_port.to_be_bytes());
    stream
        .write_all(&req)
        .await
        .map_err(|e| SshError::Connect(format!("SOCKS5 CONNECT 发送失败: {e}")))?;

    let mut hdr = [0u8; 4];
    stream
        .read_exact(&mut hdr)
        .await
        .map_err(|e| SshError::Connect(format!("SOCKS5 CONNECT 响应读取失败: {e}")))?;
    if hdr[0] != 0x05 {
        return Err(SshError::Connect("SOCKS5 CONNECT 响应版本无效".into()));
    }
    if hdr[1] != 0x00 {
        let reason = match hdr[1] {
            0x01 => "代理服务器内部错误",
            0x02 => "代理规则禁止访问该目标",
            0x03 => "目标网络不可达",
            0x04 => "目标主机不可达",
            0x05 => "目标端口拒绝连接",
            0x06 => "TTL 超时",
            _ => "连接被拒绝",
        };
        return Err(SshError::Connect(format!(
            "SOCKS5 代理连接目标失败: {reason} (0x{:02x})",
            hdr[1]
        )));
    }
    // Drain bound address + port.
    match hdr[3] {
        0x01 => {
            let mut skip = [0u8; 6];
            stream.read_exact(&mut skip).await.map_err(|e| {
                SshError::Connect(format!("SOCKS5 绑定地址读取失败: {e}"))
            })?;
        }
        0x03 => {
            let mut len = [0u8; 1];
            stream.read_exact(&mut len).await.map_err(|e| {
                SshError::Connect(format!("SOCKS5 绑定域名长度读取失败: {e}"))
            })?;
            let mut skip = vec![0u8; usize::from(len[0]) + 2];
            stream.read_exact(&mut skip).await.map_err(|e| {
                SshError::Connect(format!("SOCKS5 绑定域名读取失败: {e}"))
            })?;
        }
        0x04 => {
            let mut skip = [0u8; 18];
            stream.read_exact(&mut skip).await.map_err(|e| {
                SshError::Connect(format!("SOCKS5 绑定 IPv6 读取失败: {e}"))
            })?;
        }
        _ => return Err(SshError::Connect("SOCKS5 返回未知地址类型".into())),
    }
    Ok(())
}

async fn http_connect_handshake(
    stream: &mut TcpStream,
    target_host: &str,
    target_port: u16,
    username: Option<&str>,
    password: Option<&str>,
) -> Result<(), SshError> {
    let authority = if target_host.contains(':') && !target_host.starts_with('[') {
        format!("[{target_host}]:{target_port}")
    } else {
        format!("{target_host}:{target_port}")
    };
    let mut req = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n");
    if let Some(u) = username.filter(|s| !s.is_empty()) {
        let creds = format!("{u}:{}", password.unwrap_or(""));
        req.push_str(&format!("Proxy-Authorization: Basic {}\r\n", B64.encode(creds)));
    }
    req.push_str("Proxy-Connection: keep-alive\r\n\r\n");
    stream
        .write_all(req.as_bytes())
        .await
        .map_err(|e| SshError::Connect(format!("HTTP 代理 CONNECT 发送失败: {e}")))?;

    let mut buf = Vec::with_capacity(512);
    let mut byte = [0u8; 1];
    while buf.len() < 8192 {
        stream
            .read_exact(&mut byte)
            .await
            .map_err(|e| SshError::Connect(format!("HTTP 代理响应读取失败: {e}")))?;
        buf.push(byte[0]);
        if buf.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    let header_str = String::from_utf8_lossy(&buf);
    let status_line = header_str.lines().next().unwrap_or("");
    let status_code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    if status_code != 200 {
        return Err(SshError::Connect(format!(
            "HTTP 代理隧道建立失败: {status_line}"
        )));
    }
    Ok(())
}

#[derive(Debug, Clone)]
pub struct InspectedSshKey {
    pub algorithm: String,
    pub fingerprint: String,
    pub public_key: String,
}

#[derive(Debug, Clone)]
pub struct GeneratedSshKey {
    pub private_key_pem: String,
    pub algorithm: String,
    pub fingerprint: String,
    pub public_key: String,
}

pub fn inspect_private_key_pem(
    pem: &str,
    passphrase: Option<&str>,
) -> Result<InspectedSshKey, SshError> {
    let key = decode_secret_key(pem.trim(), passphrase.filter(|s| !s.is_empty())).map_err(|e| {
        SshError::AuthFailed(format!(
            "无法解析 SSH 私钥（请检查私钥格式或口令是否正确）: {e}"
        ))
    })?;
    let pub_key = key.public_key();
    let algorithm = pub_key.algorithm().as_str().to_string();
    let key_bytes = pub_key.public_key_bytes();
    let fingerprint = fingerprint_from_key_bytes(&key_bytes)
        .ok_or_else(|| SshError::AuthFailed("无法计算公钥指纹".into()))?;
    let public_key = pub_key
        .to_openssh()
        .map_err(|e| SshError::AuthFailed(format!("无法导出 OpenSSH 公钥: {e}")))?;
    Ok(InspectedSshKey {
        algorithm,
        fingerprint,
        public_key,
    })
}

pub fn generate_ed25519_keypair(
    passphrase: Option<&str>,
    comment: &str,
) -> Result<GeneratedSshKey, SshError> {
    let mut seed = [0u8; 32];
    getrandom::fill(&mut seed)
        .map_err(|e| SshError::AuthFailed(format!("系统安全随机数生成失败: {e}")))?;
    let kp = Ed25519Keypair::from_seed(&seed);
    let mut private_key = PrivateKey::from(kp);
    let clean_comment = comment.trim();
    if !clean_comment.is_empty() {
        private_key.set_comment(clean_comment);
    }

    let pub_key = private_key.public_key();
    let algorithm = pub_key.algorithm().as_str().to_string();
    let fingerprint = fingerprint_from_key_bytes(&pub_key.public_key_bytes())
        .ok_or_else(|| SshError::AuthFailed("无法计算生成公钥指纹".into()))?;
    let public_key = pub_key
        .to_openssh()
        .map_err(|e| SshError::AuthFailed(format!("无法编码 OpenSSH 公钥: {e}")))?;

    let final_key = if let Some(pass) = passphrase.filter(|s| !s.is_empty()) {
        let mut rng = getrandom::SysRng;
        private_key
            .encrypt(&mut rng, pass)
            .map_err(|e| SshError::AuthFailed(format!("私钥口令加密失败: {e}")))?
    } else {
        private_key
    };

    let pem = final_key
        .to_openssh(russh::keys::ssh_key::LineEnding::LF)
        .map_err(|e| SshError::AuthFailed(format!("导出 OpenSSH 私钥 PEM 失败: {e}")))?
        .to_string();

    Ok(GeneratedSshKey {
        private_key_pem: pem,
        algorithm,
        fingerprint,
        public_key,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::net::TcpListener;

    #[test]
    fn generates_and_inspects_ed25519_keypairs_with_and_without_passphrase() {
        let plain = generate_ed25519_keypair(None, "orbit-test").unwrap();
        assert_eq!(plain.algorithm, "ssh-ed25519");
        assert!(plain.fingerprint.starts_with("SHA256:"));
        assert!(plain.public_key.starts_with("ssh-ed25519 "));
        let inspected = inspect_private_key_pem(&plain.private_key_pem, None).unwrap();
        assert_eq!(inspected.fingerprint, plain.fingerprint);

        let enc = generate_ed25519_keypair(Some("MyPass!123"), "orbit-enc").unwrap();
        assert!(inspect_private_key_pem(&enc.private_key_pem, None).is_err());
        let ok = inspect_private_key_pem(&enc.private_key_pem, Some("MyPass!123")).unwrap();
        assert_eq!(ok.fingerprint, enc.fingerprint);
    }

    #[tokio::test]
    async fn http_connect_and_socks5_proxy_handshakes_succeed() {
        // Mock HTTP CONNECT proxy
        let http_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let http_port = http_listener.local_addr().unwrap().port();
        let http_srv = tokio::spawn(async move {
            let (mut sock, _) = http_listener.accept().await.unwrap();
            let mut buf = [0u8; 512];
            let n = sock.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(req.starts_with("CONNECT 10.0.0.5:22 HTTP/1.1"));
            assert!(req.contains("Proxy-Authorization: Basic "));
            sock.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                .await
                .unwrap();
            sock.write_all(b"HELLO").await.unwrap();
        });

        let mut s = connect_via_proxy(
            &ProxyConfig {
                kind: "http".into(),
                host: "127.0.0.1".into(),
                port: http_port,
                username: Some("alice".into()),
                password: Some("pw".into()),
            },
            "10.0.0.5",
            22,
        )
        .await
        .unwrap();
        let mut out = [0u8; 5];
        s.read_exact(&mut out).await.unwrap();
        assert_eq!(&out, b"HELLO");
        http_srv.await.unwrap();

        // Mock SOCKS5 proxy (no auth)
        let s5_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let s5_port = s5_listener.local_addr().unwrap().port();
        let s5_srv = tokio::spawn(async move {
            let (mut sock, _) = s5_listener.accept().await.unwrap();
            let mut g = [0u8; 3];
            sock.read_exact(&mut g).await.unwrap();
            assert_eq!(g, [0x05, 0x01, 0x00]);
            sock.write_all(&[0x05, 0x00]).await.unwrap();
            let mut req = [0u8; 10];
            sock.read_exact(&mut req).await.unwrap();
            assert_eq!(&req[..4], &[0x05, 0x01, 0x00, 0x01]);
            sock.write_all(&[0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 22])
                .await
                .unwrap();
            sock.write_all(b"WORLD").await.unwrap();
        });

        let mut s2 = connect_via_proxy(
            &ProxyConfig {
                kind: "socks5".into(),
                host: "127.0.0.1".into(),
                port: s5_port,
                username: None,
                password: None,
            },
            "10.0.0.8",
            22,
        )
        .await
        .unwrap();
        let mut out2 = [0u8; 5];
        s2.read_exact(&mut out2).await.unwrap();
        assert_eq!(&out2, b"WORLD");
        s5_srv.await.unwrap();
    }
}
