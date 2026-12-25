//! Async SOCKS5 (RFC 1928 / RFC 1929) and HTTP CONNECT proxy tunnel clients,
//! plus OpenSSH private key inspection & Ed25519 generation helpers.

use std::net::{IpAddr, SocketAddr};
use std::time::Duration;

use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use orbit_core::known_hosts::fingerprint_from_key_bytes;
use orbit_core::validation::{format_host_port, normalize_ssh_host};
use russh::keys::ssh_key::private::Ed25519Keypair;
use russh::keys::{decode_secret_key, PrivateKey, PublicKeyBase64};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{lookup_host, TcpStream};
use tokio::task::JoinSet;

use crate::SshError;

const HAPPY_EYEBALLS_STAGGER: Duration = Duration::from_millis(250);

/// Interleaves IPv6 and IPv4 socket addresses per RFC 8305 (Happy Eyeballs v2),
/// preserving the OS-preferred first family while alternating families so a
/// blackholed IPv6 or IPv4 route never stalls dual-stack connections.
pub fn interleave_socket_addrs(addrs: Vec<SocketAddr>) -> Vec<SocketAddr> {
    let mut v6 = Vec::new();
    let mut v4 = Vec::new();
    let first_is_v6 = addrs.first().is_some_and(SocketAddr::is_ipv6);
    for addr in addrs {
        if addr.is_ipv6() {
            if !v6.contains(&addr) {
                v6.push(addr);
            }
        } else if !v4.contains(&addr) {
            v4.push(addr);
        }
    }
    let mut out = Vec::with_capacity(v6.len() + v4.len());
    let mut i6 = v6.into_iter();
    let mut i4 = v4.into_iter();
    loop {
        let progressed = if first_is_v6 {
            let a = i6.next().inspect(|addr| out.push(*addr)).is_some();
            let b = i4.next().inspect(|addr| out.push(*addr)).is_some();
            a || b
        } else {
            let a = i4.next().inspect(|addr| out.push(*addr)).is_some();
            let b = i6.next().inspect(|addr| out.push(*addr)).is_some();
            a || b
        };
        if !progressed {
            break;
        }
    }
    out
}

/// Resolves and connects a TCP stream supporting bare IPv6 (`2001:db8::1`),
/// bracketed IPv6 (`[2001:db8::1]`), link-local IPv6 with zone ID (`fe80::1%eth0`),
/// IPv4, and dual-stack hostnames using RFC 8305 Happy Eyeballs concurrency.
pub async fn connect_tcp_dual_stack(host: &str, port: u16) -> std::io::Result<TcpStream> {
    let normalized = normalize_ssh_host(host);
    if normalized.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "主机地址不能为空",
        ));
    }

    // Fast path for bare IPv4 / IPv6 literals (no DNS lookup needed).
    if let Ok(ip) = normalized.parse::<IpAddr>() {
        let stream = TcpStream::connect(SocketAddr::new(ip, port)).await?;
        let _ = stream.set_nodelay(true);
        return Ok(stream);
    }

    let resolved: Vec<SocketAddr> = lookup_host((normalized.as_str(), port))
        .await?
        .collect();
    if resolved.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::AddrNotAvailable,
            format!("无法解析主机地址: {}", format_host_port(&normalized, port)),
        ));
    }

    connect_socket_addrs(resolved).await
}

/// Connects to the first reachable socket address using RFC 8305 Happy Eyeballs
/// interleaving and concurrent stagger across address families.
pub async fn connect_socket_addrs(resolved: Vec<SocketAddr>) -> std::io::Result<TcpStream> {
    let candidates = interleave_socket_addrs(resolved);
    if candidates.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::AddrNotAvailable,
            "没有可用的目标地址",
        ));
    }
    if candidates.len() == 1 {
        let stream = TcpStream::connect(candidates[0]).await?;
        let _ = stream.set_nodelay(true);
        return Ok(stream);
    }

    let mut join_set: JoinSet<std::io::Result<TcpStream>> = JoinSet::new();
    let mut next_idx = 0usize;
    let mut last_err: Option<std::io::Error> = None;

    let spawn_next = |set: &mut JoinSet<std::io::Result<TcpStream>>, idx: &mut usize| {
        if *idx < candidates.len() {
            let addr = candidates[*idx];
            *idx += 1;
            set.spawn(async move { TcpStream::connect(addr).await });
            true
        } else {
            false
        }
    };

    spawn_next(&mut join_set, &mut next_idx);

    while !join_set.is_empty() {
        if next_idx < candidates.len() {
            tokio::select! {
                biased;
                res = join_set.join_next() => {
                    match res {
                        Some(Ok(Ok(stream))) => {
                            join_set.abort_all();
                            let _ = stream.set_nodelay(true);
                            return Ok(stream);
                        }
                        Some(Ok(Err(err))) => {
                            last_err = Some(err);
                            // Fast failure (e.g. ECONNREFUSED / ENETUNREACH / WSAEACCES): immediately start next candidate.
                            spawn_next(&mut join_set, &mut next_idx);
                        }
                        Some(Err(join_err)) => {
                            last_err = Some(std::io::Error::other(join_err.to_string()));
                            spawn_next(&mut join_set, &mut next_idx);
                        }
                        None => break,
                    }
                }
                _ = tokio::time::sleep(HAPPY_EYEBALLS_STAGGER) => {
                    spawn_next(&mut join_set, &mut next_idx);
                }
            }
        } else {
            match join_set.join_next().await {
                Some(Ok(Ok(stream))) => {
                    join_set.abort_all();
                    let _ = stream.set_nodelay(true);
                    return Ok(stream);
                }
                Some(Ok(Err(err))) => {
                    last_err = Some(err);
                }
                Some(Err(join_err)) => {
                    last_err = Some(std::io::Error::other(join_err.to_string()));
                }
                None => break,
            }
        }
    }

    Err(last_err.unwrap_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::NotConnected, "无法连接到任何解析出的目标地址")
    }))
}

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
    let proxy_host = normalize_ssh_host(&proxy.host);
    let target_host = normalize_ssh_host(target_host);
    let mut stream = connect_tcp_dual_stack(&proxy_host, proxy.port)
        .await
        .map_err(|e| {
            SshError::Connect(format!(
                "无法连接到代理服务器 {} ({e})",
                format_host_port(&proxy_host, proxy.port)
            ))
        })?;
    let _ = stream.set_nodelay(true);

    match kind.as_str() {
        "socks5" => {
            socks5_handshake(
                &mut stream,
                &target_host,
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
                &target_host,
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
    let authority = format_host_port(target_host, target_port);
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

    #[test]
    fn interleave_socket_addrs_alternates_address_families_rfc8305() {
        let v6_a: SocketAddr = "[2001:db8::1]:22".parse().unwrap();
        let v6_b: SocketAddr = "[2001:db8::2]:22".parse().unwrap();
        let v4_a: SocketAddr = "192.0.2.1:22".parse().unwrap();
        let v4_b: SocketAddr = "192.0.2.2:22".parse().unwrap();

        assert_eq!(
            interleave_socket_addrs(vec![v6_a, v6_b, v4_a, v4_b]),
            vec![v6_a, v4_a, v6_b, v4_b]
        );
        assert_eq!(
            interleave_socket_addrs(vec![v4_a, v4_b, v6_a]),
            vec![v4_a, v6_a, v4_b]
        );
    }

    #[tokio::test]
    async fn happy_eyeballs_falls_back_from_failing_ipv6_to_reachable_ipv4() {
        let v4_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let v4_addr = v4_listener.local_addr().unwrap();
        let srv = tokio::spawn(async move {
            let (mut sock, _) = v4_listener.accept().await.unwrap();
            sock.write_all(b"HEV2").await.unwrap();
        });

        // Closed/unreachable IPv6 loopback port listed first, reachable IPv4 second.
        let closed_v6: SocketAddr = "[::1]:1".parse().unwrap();
        let mut s = connect_socket_addrs(vec![closed_v6, v4_addr]).await.unwrap();
        let mut buf = [0u8; 4];
        s.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"HEV2");
        srv.await.unwrap();
    }

    #[tokio::test]
    async fn dual_stack_tcp_and_proxies_support_ipv6_hosts_and_targets() {
        // 1. HTTP CONNECT proxy to IPv6 target brackets authority properly (always runs).
        let http_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let http_port = http_listener.local_addr().unwrap().port();
        let http_srv = tokio::spawn(async move {
            let (mut sock, _) = http_listener.accept().await.unwrap();
            let mut buf = [0u8; 512];
            let n = sock.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]);
            assert!(req.starts_with("CONNECT [2001:db8::5]:2222 HTTP/1.1"));
            assert!(req.contains("Host: [2001:db8::5]:2222\r\n"));
            sock.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                .await
                .unwrap();
            sock.write_all(b"H6").await.unwrap();
        });
        let mut hs = connect_via_proxy(
            &ProxyConfig {
                kind: "http".into(),
                host: "127.0.0.1".into(),
                port: http_port,
                username: None,
                password: None,
            },
            "[2001:db8::5]",
            2222,
        )
        .await
        .unwrap();
        let mut hb = [0u8; 2];
        hs.read_exact(&mut hb).await.unwrap();
        assert_eq!(&hb, b"H6");
        http_srv.await.unwrap();

        // 2. SOCKS5 proxy to IPv6 target uses ATYP=0x04 (16-byte IPv6, always runs).
        let s5_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let s5_port = s5_listener.local_addr().unwrap().port();
        let s5_srv = tokio::spawn(async move {
            let (mut sock, _) = s5_listener.accept().await.unwrap();
            let mut g = [0u8; 3];
            sock.read_exact(&mut g).await.unwrap();
            assert_eq!(g, [0x05, 0x01, 0x00]);
            sock.write_all(&[0x05, 0x00]).await.unwrap();
            let mut req = [0u8; 22]; // 4 header + 16 IPv6 + 2 port
            sock.read_exact(&mut req).await.unwrap();
            assert_eq!(&req[..4], &[0x05, 0x01, 0x00, 0x04]);
            let target_ip: std::net::Ipv6Addr = "2001:db8::9".parse().unwrap();
            assert_eq!(&req[4..20], &target_ip.octets());
            assert_eq!(&req[20..22], &22u16.to_be_bytes());
            let mut reply = vec![0x05, 0x00, 0x00, 0x04];
            reply.extend_from_slice(&std::net::Ipv6Addr::LOCALHOST.octets());
            reply.extend_from_slice(&22u16.to_be_bytes());
            sock.write_all(&reply).await.unwrap();
            sock.write_all(b"S6").await.unwrap();
        });
        let mut s5 = connect_via_proxy(
            &ProxyConfig {
                kind: "socks5".into(),
                host: "127.0.0.1".into(),
                port: s5_port,
                username: None,
                password: None,
            },
            "[2001:db8::9]",
            22,
        )
        .await
        .unwrap();
        let mut sb = [0u8; 2];
        s5.read_exact(&mut sb).await.unwrap();
        assert_eq!(&sb, b"S6");
        s5_srv.await.unwrap();

        // 3. Real IPv6 loopback connect (bare `::1` and bracketed `[::1]`) when host permits IPv6 loopback.
        let Ok(listener) = TcpListener::bind("[::1]:0").await else {
            return;
        };
        let port = listener.local_addr().unwrap().port();
        let probe = connect_tcp_dual_stack("::1", port).await;
        match probe {
            Ok(mut first) => {
                let (mut peer, _) = listener.accept().await.unwrap();
                peer.write_all(b"V6OK").await.unwrap();
                let mut buf = [0u8; 4];
                first.read_exact(&mut buf).await.unwrap();
                assert_eq!(&buf, b"V6OK");

                let echo = tokio::spawn(async move {
                    let (mut sock, _) = listener.accept().await.unwrap();
                    sock.write_all(b"BRKT").await.unwrap();
                });
                let mut second = connect_tcp_dual_stack("[::1]", port).await.unwrap();
                second.read_exact(&mut buf).await.unwrap();
                assert_eq!(&buf, b"BRKT");
                echo.await.unwrap();
            }
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::PermissionDenied | std::io::ErrorKind::AddrNotAvailable
                ) =>
            {
                eprintln!("Skipping live [::1] loopback check due to host firewall/TUN policy: {e}");
            }
            Err(e) => panic!("unexpected IPv6 loopback error: {e}"),
        }
    }
}
