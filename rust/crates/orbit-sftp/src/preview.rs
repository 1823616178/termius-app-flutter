use std::fmt::Write as _;
use std::io::SeekFrom;

use base64::Engine as _;
use orbit_core::models::{SftpEntry, SftpEntryKind, SftpFilePreview};
use orbit_core::validation::{
    format_unix_permissions, normalize_remote_posix_path, remote_base_name,
};
use russh_sftp::client::SftpSession;
use russh_sftp::protocol::{FileAttributes, FileType, OpenFlags};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use uuid::Uuid;

use crate::{build_remote_sibling_path, map_file_type, replace_remote_file, SftpError};

pub const DEFAULT_PREVIEW_MAX_BYTES: usize = 2 * 1024 * 1024;
pub const TAIL_PREVIEW_BYTES: usize = 128 * 1024;
pub const MAX_IMAGE_PREVIEW_BYTES: usize = 8 * 1024 * 1024;
const BINARY_HEX_PREVIEW_BYTES: usize = 4096;

pub async fn read_remote_preview(
    sftp: &SftpSession,
    raw_path: &str,
    max_bytes: Option<usize>,
    tail_mode: bool,
) -> Result<SftpFilePreview, SftpError> {
    let path = normalize_remote_posix_path(raw_path).map_err(|e| SftpError::Path(e.to_string()))?;
    let meta = sftp
        .metadata(path.as_str())
        .await
        .map_err(|e| SftpError::Protocol(format!("读取远端文件属性失败 ({path}): {e}")))?;
    if meta.file_type() == FileType::Dir {
        return Err(SftpError::Path("不能对目录执行文件内容预览".into()));
    }
    let name = remote_base_name(&path).unwrap_or_else(|_| "file".into());
    let size = meta.size.unwrap_or(0);
    let mtime = i64::from(meta.mtime.unwrap_or(0));
    let mode = meta.permissions.unwrap_or(0o644);
    let permissions = format_unix_permissions(mode, SftpEntryKind::File);

    if let Some(mime) = detect_image_mime(&name) {
        if size as usize <= MAX_IMAGE_PREVIEW_BYTES {
            let bytes = sftp
                .read(path.as_str())
                .await
                .map_err(|e| SftpError::Protocol(format!("读取远端图片失败: {e}")))?;
            let encoded = base64::engine::general_purpose::STANDARD.encode(&bytes);
            return Ok(SftpFilePreview {
                path,
                name,
                size,
                mtime,
                mode,
                permissions,
                kind: "image".into(),
                truncated: false,
                tail_mode: false,
                editable: false,
                content: None,
                base64_bytes: Some(encoded),
                mime: Some(mime.into()),
            });
        }
    }

    let cap = max_bytes
        .unwrap_or(if tail_mode {
            TAIL_PREVIEW_BYTES
        } else {
            DEFAULT_PREVIEW_MAX_BYTES
        })
        .clamp(4096, 8 * 1024 * 1024);

    let mut file = sftp
        .open(path.as_str())
        .await
        .map_err(|e| SftpError::Protocol(format!("打开远端文件失败: {e}")))?;

    let use_tail = tail_mode && size > cap as u64;
    let start_offset = if use_tail {
        let off = size - cap as u64;
        file.seek(SeekFrom::Start(off))
            .await
            .map_err(|e| SftpError::Protocol(format!("定位文件尾部失败: {e}")))?;
        off
    } else {
        0
    };

    let to_read = (size.saturating_sub(start_offset) as usize).min(cap);
    let mut raw = Vec::with_capacity(to_read.min(256 * 1024));
    let mut chunk = vec![0u8; 64 * 1024];
    while raw.len() < to_read {
        let want = (to_read - raw.len()).min(chunk.len());
        let n = file
            .read(&mut chunk[..want])
            .await
            .map_err(|e| SftpError::Protocol(format!("读取文件内容失败: {e}")))?;
        if n == 0 {
            break;
        }
        raw.extend_from_slice(&chunk[..n]);
    }
    let _ = file.close().await;

    let truncated = use_tail || (size as usize > raw.len());
    let decoded = decode_preview_payload(&raw, use_tail, truncated);

    match decoded {
        PreviewDecoded::Text(mut text) => {
            let editable = !truncated && !use_tail && size as usize <= DEFAULT_PREVIEW_MAX_BYTES;
            if use_tail {
                if let Some(nl) = text.find('\n') {
                    if nl < 256 {
                        text.drain(..=nl);
                    }
                }
            }
            Ok(SftpFilePreview {
                path,
                name,
                size,
                mtime,
                mode,
                permissions,
                kind: "text".into(),
                truncated,
                tail_mode: use_tail,
                editable,
                content: Some(text),
                base64_bytes: None,
                mime: Some("text/plain".into()),
            })
        }
        PreviewDecoded::Binary => {
            let hex = format_hex_preview(&raw[..raw.len().min(BINARY_HEX_PREVIEW_BYTES)], start_offset);
            Ok(SftpFilePreview {
                path,
                name,
                size,
                mtime,
                mode,
                permissions,
                kind: "binary".into(),
                truncated: size as usize > BINARY_HEX_PREVIEW_BYTES,
                tail_mode: use_tail,
                editable: false,
                content: Some(hex),
                base64_bytes: None,
                mime: Some("application/octet-stream".into()),
            })
        }
    }
}

pub async fn write_remote_file_atomic(
    sftp: &SftpSession,
    raw_path: &str,
    content: &[u8],
    expected_mtime: Option<i64>,
    force: bool,
) -> Result<SftpEntry, SftpError> {
    let target_path =
        normalize_remote_posix_path(raw_path).map_err(|e| SftpError::Path(e.to_string()))?;
    if target_path == "/" {
        return Err(SftpError::Path("禁止直接写入根目录".into()));
    }

    let existing_meta = sftp.metadata(target_path.as_str()).await.ok();
    if let Some(meta) = &existing_meta {
        if meta.file_type() == FileType::Dir {
            return Err(SftpError::Path("目标路径是一个目录，无法作为文件写入".into()));
        }
        if !force {
            if let Some(exp) = expected_mtime {
                let current_mtime = i64::from(meta.mtime.unwrap_or(0));
                if exp > 0 && current_mtime > 0 && current_mtime != exp {
                    return Err(SftpError::Conflict(format!(
                        "远端文件已在其他终端被修改（远端时间 {} != 打开时 {}），请刷新后重试或选择强制覆盖",
                        current_mtime, exp
                    )));
                }
            }
        }
    }

    let tx_token = format!("edit-{}", Uuid::new_v4().simple());
    let temp_path = build_remote_sibling_path(&target_path, &tx_token, "orbit-part")?;
    let mut remote_file = sftp
        .open_with_flags(
            temp_path.as_str(),
            OpenFlags::CREATE | OpenFlags::EXCLUDE | OpenFlags::WRITE,
        )
        .await
        .map_err(|e| SftpError::Protocol(format!("创建远端暂存文件失败: {e}")))?;

    let write_res: Result<(), SftpError> = async {
        let mut pos = 0usize;
        while pos < content.len() {
            let n = remote_file
                .write(&content[pos..])
                .await
                .map_err(|e| SftpError::Protocol(format!("写入远端暂存文件失败: {e}")))?;
            if n == 0 {
                return Err(SftpError::Protocol("远端返回 0 字节写入".into()));
            }
            pos += n;
        }
        if let Some(meta) = &existing_meta {
            if let Some(perms) = meta.permissions {
                let _ = remote_file
                    .set_metadata(FileAttributes {
                        permissions: Some(perms & 0o7777),
                        ..Default::default()
                    })
                    .await;
            }
        }
        remote_file
            .flush()
            .await
            .map_err(|e| SftpError::Protocol(format!("刷新远端文件缓冲失败: {e}")))?;
        Ok(())
    }
    .await;

    if let Err(err) = write_res {
        let _ = remote_file.close().await;
        let _ = sftp.remove_file(temp_path.as_str()).await;
        return Err(err);
    }
    if let Err(e) = remote_file.close().await {
        let _ = sftp.remove_file(temp_path.as_str()).await;
        return Err(SftpError::Protocol(format!("关闭远端暂存文件失败: {e}")));
    }

    if let Err(err) = replace_remote_file(sftp, &temp_path, &target_path, &tx_token).await {
        let _ = sftp.remove_file(temp_path.as_str()).await;
        return Err(err);
    }

    build_entry_snapshot(sftp, &target_path).await
}

pub async fn create_remote_file(sftp: &SftpSession, raw_path: &str) -> Result<SftpEntry, SftpError> {
    let path = normalize_remote_posix_path(raw_path).map_err(|e| SftpError::Path(e.to_string()))?;
    let file = sftp
        .open_with_flags(
            path.as_str(),
            OpenFlags::CREATE | OpenFlags::EXCLUDE | OpenFlags::WRITE,
        )
        .await
        .map_err(|e| SftpError::Protocol(format!("创建文件失败 ({path}): {e}")))?;
    file.close()
        .await
        .map_err(|e| SftpError::Protocol(format!("关闭新建文件失败: {e}")))?;
    build_entry_snapshot(sftp, &path).await
}

pub async fn create_remote_symlink(
    sftp: &SftpSession,
    link_path: &str,
    target_path: &str,
) -> Result<(), SftpError> {
    let norm_link =
        normalize_remote_posix_path(link_path).map_err(|e| SftpError::Path(e.to_string()))?;
    if target_path.trim().is_empty() || target_path.contains('\0') {
        return Err(SftpError::Path("符号链接目标路径非法".into()));
    }
    sftp.symlink(norm_link.as_str(), target_path.trim())
        .await
        .map_err(|e| SftpError::Protocol(format!("创建符号链接失败: {e}")))
}

async fn build_entry_snapshot(sftp: &SftpSession, path: &str) -> Result<SftpEntry, SftpError> {
    let meta = sftp
        .metadata(path)
        .await
        .map_err(|e| SftpError::Protocol(format!("读取更新后文件信息失败: {e}")))?;
    let name = remote_base_name(path).unwrap_or_default();
    let kind = map_file_type(meta.file_type());
    let mode = meta.permissions.unwrap_or(0o644);
    Ok(SftpEntry {
        name,
        path: path.to_string(),
        kind,
        target_kind: None,
        link_target: None,
        size: meta.size.unwrap_or(0),
        mode,
        permissions: format_unix_permissions(mode, kind),
        mtime: i64::from(meta.mtime.unwrap_or(0)),
        uid: meta.uid.unwrap_or(0),
        gid: meta.gid.unwrap_or(0),
    })
}

enum PreviewDecoded {
    Text(String),
    Binary,
}

fn decode_preview_payload(raw: &[u8], trim_leading_partial: bool, trim_trailing_partial: bool) -> PreviewDecoded {
    if raw.is_empty() {
        return PreviewDecoded::Text(String::new());
    }
    let sample = &raw[..raw.len().min(8192)];
    if sample.contains(&0) {
        return PreviewDecoded::Binary;
    }

    let mut slice = raw;
    if trim_leading_partial {
        let mut start = 0;
        while start < slice.len().min(4) && (slice[start] & 0b1100_0000) == 0b1000_0000 {
            start += 1;
        }
        slice = &slice[start..];
    }

    match std::str::from_utf8(slice) {
        Ok(valid) => PreviewDecoded::Text(valid.to_string()),
        Err(err) if trim_trailing_partial && err.error_len().is_none() => {
            let valid = &slice[..err.valid_up_to()];
            match std::str::from_utf8(valid) {
                Ok(s) => PreviewDecoded::Text(s.to_string()),
                Err(_) => PreviewDecoded::Binary,
            }
        }
        Err(_) => PreviewDecoded::Binary,
    }
}

fn detect_image_mime(filename: &str) -> Option<&'static str> {
    let ext = filename.rsplit('.').next()?.to_ascii_lowercase();
    match ext.as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "gif" => Some("image/gif"),
        "webp" => Some("image/webp"),
        "bmp" => Some("image/bmp"),
        "ico" => Some("image/x-icon"),
        _ => None,
    }
}

pub fn format_hex_preview(bytes: &[u8], base_offset: u64) -> String {
    let mut out = String::with_capacity(bytes.len() * 4);
    for (row_idx, chunk) in bytes.chunks(16).enumerate() {
        let addr = base_offset + (row_idx as u64) * 16;
        let _ = write!(out, "{addr:08x}  ");
        for i in 0..16 {
            if i == 8 {
                out.push(' ');
            }
            if let Some(&b) = chunk.get(i) {
                let _ = write!(out, "{b:02x} ");
            } else {
                out.push_str("   ");
            }
        }
        out.push_str(" |");
        for &b in chunk {
            let ch = if (0x20..=0x7E).contains(&b) {
                b as char
            } else {
                '.'
            };
            out.push(ch);
        }
        out.push_str("|\n");
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn utf8_decoder_handles_truncated_multibyte_edges_and_detects_binary() {
        let text = "配置行1 = true\n中文边界测试";
        let bytes = text.as_bytes();
        // Cut right inside the last 3-byte CJK character.
        let cut_tail = &bytes[..bytes.len() - 1];
        match decode_preview_payload(cut_tail, false, true) {
            PreviewDecoded::Text(s) => assert_eq!(s, "配置行1 = true\n中文边界测"),
            PreviewDecoded::Binary => panic!("expected text"),
        }

        // Cut right after the first byte of a 3-byte CJK character (tail mode).
        let cjk_only = "中文日志尾部".as_bytes();
        let cut_head = &cjk_only[1..];
        match decode_preview_payload(cut_head, true, false) {
            PreviewDecoded::Text(s) => assert_eq!(s, "文日志尾部"),
            PreviewDecoded::Binary => panic!("expected text"),
        }

        // ELF binary header must classify as Binary.
        let elf = b"\x7fELF\x02\x01\x01\x00binary";
        assert!(matches!(
            decode_preview_payload(elf, false, false),
            PreviewDecoded::Binary
        ));
        let dump = format_hex_preview(elf, 0);
        assert!(dump.contains("00000000  7f 45 4c 46"));
        assert!(dump.contains("|.ELF....binary|"));
    }
}
