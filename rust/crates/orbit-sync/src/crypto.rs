use aes_gcm::{
    aead::{Aead, KeyInit, Payload},
    Aes256Gcm, Nonce,
};
use argon2::{Algorithm, Argon2, Params, Version};
use base64::{
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
    Engine as _,
};
use hkdf::Hkdf;
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use zeroize::Zeroizing;

use crate::merge::validate_sync_document;
use crate::models::{
    SyncDocument, SyncDocumentEnvelope, SyncError, VaultKdfParameters, VaultMetadataWire,
    MAX_SYNC_DOCUMENT_BYTES, MAX_SYNC_SCHEMA_VERSION_ENVELOPE, SYNC_A2_ITERATIONS,
    SYNC_A2_MEMORY_KIB, SYNC_A2_PARALLELISM, SYNC_A2_TAG_LENGTH, SYNC_AAD_DOMAIN_DOCUMENT,
    SYNC_AAD_DOMAIN_PASSWORD_WRAP, SYNC_AAD_DOMAIN_RECOVERY_WRAP, SYNC_AES_ALGORITHM,
    SYNC_GCM_NONCE_BYTES, SYNC_GCM_TAG_BYTES, SYNC_HKDF_RECOVERY_INFO, SYNC_MIN_SCHEMA_VERSION,
    SYNC_RECOVERY_PREFIX, SYNC_SALT_BYTES, SYNC_SCHEMA_VERSION,
};

#[derive(Debug, Clone)]
pub struct PackedAesGcmBox {
    pub nonce: String,
    pub ciphertext: String,
    pub ciphertext_hash: String,
}

#[derive(Debug, Clone)]
pub struct DecryptedRemoteDocument {
    pub schema_version: u32,
    pub read_only_schema: bool,
    pub raw_document: Map<String, Value>,
}

pub struct CreatedVaultMaterial {
    pub vault_key: Zeroizing<[u8; 32]>,
    pub recovery_key: String,
    pub envelope: VaultMetadataWire,
}

pub struct RecoveredVaultMaterial {
    pub vault_key: Zeroizing<[u8; 32]>,
    pub updated_envelope: Option<VaultMetadataWire>,
}

fn fill_random(buf: &mut [u8]) -> Result<(), SyncError> {
    getrandom::fill(buf).map_err(|e| SyncError::Crypto(format!("系统随机数生成失败: {e}")))
}

pub fn decode_base64_flexible(encoded: &str) -> Result<Vec<u8>, SyncError> {
    let clean = encoded.trim();
    if clean.is_empty() {
        return Err(SyncError::Crypto("加密字段不能为空".into()));
    }
    let normalized = clean.replace('-', "+").replace('_', "/");
    let pad = (4 - (normalized.len() % 4)) % 4;
    let padded = format!("{normalized}{}", "=".repeat(pad));
    STANDARD
        .decode(padded.as_bytes())
        .map_err(|_| SyncError::Crypto("Base64 密文字段解码失败".into()))
}

/// Builds length-prefixed UTF-8 AAD: `domain|{utf8ByteLen}:{field}|...`
pub fn build_aad(domain: &str, fields: &[&str]) -> Vec<u8> {
    let mut parts = Vec::with_capacity(fields.len() + 1);
    parts.push(domain.to_string());
    for f in fields {
        parts.push(format!("{}:{f}", f.len()));
    }
    parts.join("|").into_bytes()
}

pub fn aes_gcm_encrypt(
    key: &[u8; 32],
    plaintext: &[u8],
    aad: &[u8],
    fixed_nonce: Option<&[u8; SYNC_GCM_NONCE_BYTES]>,
) -> Result<PackedAesGcmBox, SyncError> {
    let mut nonce_bytes = [0u8; SYNC_GCM_NONCE_BYTES];
    if let Some(fixed) = fixed_nonce {
        nonce_bytes.copy_from_slice(fixed);
    } else {
        fill_random(&mut nonce_bytes)?;
    }

    let cipher = Aes256Gcm::new_from_slice(key)
        .map_err(|_| SyncError::Crypto("AES-256-GCM 密钥初始化失败".into()))?;
    let nonce = Nonce::from(nonce_bytes);
    // aes-gcm outputs ciphertext || 16-byte GCM tag, matching HarmonyOS C++ & Electron wire format.
    let combined = cipher
        .encrypt(&nonce, Payload { msg: plaintext, aad })
        .map_err(|_| SyncError::Crypto("AES-256-GCM 加密失败".into()))?;

    let hash = hex::encode(Sha256::digest(&combined));
    Ok(PackedAesGcmBox {
        nonce: STANDARD.encode(nonce_bytes),
        ciphertext: STANDARD.encode(&combined),
        ciphertext_hash: hash,
    })
}

pub fn aes_gcm_decrypt(
    key: &[u8; 32],
    nonce_b64: &str,
    ciphertext_b64: &str,
    ciphertext_hash: Option<&str>,
    aad: &[u8],
) -> Result<Vec<u8>, SyncError> {
    let nonce_vec = decode_base64_flexible(nonce_b64)?;
    let combined = decode_base64_flexible(ciphertext_b64)?;
    if nonce_vec.len() != SYNC_GCM_NONCE_BYTES {
        return Err(SyncError::Crypto("GCM Nonce 长度无效".into()));
    }
    if combined.len() < SYNC_GCM_TAG_BYTES {
        return Err(SyncError::Crypto("GCM 密文长度无效".into()));
    }
    if let Some(expected_hash) = ciphertext_hash.filter(|s| !s.trim().is_empty()) {
        let actual_hash = hex::encode(Sha256::digest(&combined));
        if actual_hash != expected_hash.trim().to_ascii_lowercase() {
            return Err(SyncError::Crypto(
                "解密失败：密文校验和与服务端记录不一致".into(),
            ));
        }
    }
    let mut nonce_arr = [0u8; SYNC_GCM_NONCE_BYTES];
    nonce_arr.copy_from_slice(&nonce_vec);
    let cipher = Aes256Gcm::new_from_slice(key)
        .map_err(|_| SyncError::Crypto("AES-256-GCM 密钥初始化失败".into()))?;
    let nonce = Nonce::from(nonce_arr);
    cipher
        .decrypt(
            &nonce,
            Payload {
                msg: &combined,
                aad,
            },
        )
        .map_err(|_| {
            SyncError::Crypto("解密失败：主密码/恢复密钥不匹配或密文校验未通过".into())
        })
}

/// SHA-256(ASCII("SPM1") || raw32)[0..12) upper hex
pub fn compute_recovery_checksum(secret_bytes: &[u8; 32]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(SYNC_RECOVERY_PREFIX.as_bytes());
    hasher.update(secret_bytes);
    let digest_hex = hex::encode(hasher.finalize());
    digest_hex[..12].to_ascii_uppercase()
}

pub fn format_recovery_key(secret_bytes: &[u8; 32]) -> String {
    let payload = URL_SAFE_NO_PAD.encode(secret_bytes);
    format!(
        "{SYNC_RECOVERY_PREFIX}-{payload}-{}",
        compute_recovery_checksum(secret_bytes)
    )
}

pub fn generate_recovery_key() -> Result<String, SyncError> {
    let mut secret = Zeroizing::new([0u8; 32]);
    fill_random(secret.as_mut())?;
    Ok(format_recovery_key(&secret))
}

pub fn parse_recovery_key_secret(raw_key: &str) -> Result<Zeroizing<[u8; 32]>, SyncError> {
    let trimmed = raw_key.trim();
    let rest = trimmed
        .strip_prefix(&format!("{SYNC_RECOVERY_PREFIX}-"))
        .ok_or_else(|| {
            SyncError::Crypto("恢复密钥格式无效，应为 SPM1-<43位载荷>-<12位校验和>".into())
        })?;
    let (payload, checksum) = rest.rsplit_once('-').ok_or_else(|| {
        SyncError::Crypto("恢复密钥格式无效，应为 SPM1-<43位载荷>-<12位校验和>".into())
    })?;
    if payload.len() != 43
        || checksum.len() != 12
        || !payload
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        || !checksum.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(SyncError::Crypto(
            "恢复密钥格式无效，应为 SPM1-<43位载荷>-<12位校验和>".into(),
        ));
    }

    let decoded = URL_SAFE_NO_PAD
        .decode(payload.as_bytes())
        .map_err(|_| SyncError::Crypto("恢复密钥载荷解码失败".into()))?;
    if decoded.len() != 32 || URL_SAFE_NO_PAD.encode(&decoded) != payload {
        return Err(SyncError::Crypto("恢复密钥载荷解码失败".into()));
    }
    let mut secret = Zeroizing::new([0u8; 32]);
    secret.copy_from_slice(&decoded);
    let expected = compute_recovery_checksum(&secret);
    if expected != checksum.to_ascii_uppercase() {
        return Err(SyncError::Crypto(
            "恢复密钥校验和未通过，请检查是否拼写有误".into(),
        ));
    }
    Ok(secret)
}

pub fn derive_recovery_kek(recovery_key: &str) -> Result<Zeroizing<[u8; 32]>, SyncError> {
    let secret = parse_recovery_key_secret(recovery_key)?;
    let hk = Hkdf::<Sha256>::new(Some(&[]), secret.as_ref());
    let mut okm = Zeroizing::new([0u8; 32]);
    hk.expand(SYNC_HKDF_RECOVERY_INFO.as_bytes(), okm.as_mut())
        .map_err(|_| SyncError::Crypto("HKDF 密钥派生失败".into()))?;
    Ok(okm)
}

pub fn derive_password_kek(
    master_password: &str,
    kdf: &VaultKdfParameters,
    salt_b64: &str,
) -> Result<Zeroizing<[u8; 32]>, SyncError> {
    if kdf.algorithm != "argon2id" {
        return Err(SyncError::Crypto(format!(
            "不支持的 KDF 算法：{}",
            kdf.algorithm
        )));
    }
    if !(8_192..=1_048_576).contains(&kdf.memory)
        || !(1..=20).contains(&kdf.iterations)
        || !(1..=16).contains(&kdf.parallelism)
    {
        return Err(SyncError::Crypto("Argon2id 参数超出安全允许范围".into()));
    }
    let salt = decode_base64_flexible(salt_b64)?;
    if !(8..=64).contains(&salt.len()) {
        return Err(SyncError::Crypto("Argon2id Salt 长度无效".into()));
    }
    let params = Params::new(
        kdf.memory,
        kdf.iterations,
        kdf.parallelism,
        Some(SYNC_A2_TAG_LENGTH),
    )
    .map_err(|e| SyncError::Crypto(format!("Argon2id 参数初始化失败: {e}")))?;
    let argon2 = Argon2::new(Algorithm::Argon2id, Version::V0x13, params);
    let mut out = Zeroizing::new([0u8; 32]);
    argon2
        .hash_password_into(master_password.as_bytes(), &salt, out.as_mut())
        .map_err(|e| SyncError::Crypto(format!("Argon2id 密钥派生失败: {e}")))?;
    Ok(out)
}

fn wrap_vault_key_with_password(
    vault_key: &[u8; 32],
    key_version: u32,
    master_password: &str,
) -> Result<(String, String, String, VaultKdfParameters), SyncError> {
    let kdf_parameters = VaultKdfParameters {
        algorithm: "argon2id".to_string(),
        memory: SYNC_A2_MEMORY_KIB,
        iterations: SYNC_A2_ITERATIONS,
        parallelism: SYNC_A2_PARALLELISM,
    };
    let mut salt = [0u8; SYNC_SALT_BYTES];
    fill_random(&mut salt)?;
    let kdf_salt = STANDARD.encode(salt);
    let kek = derive_password_kek(master_password, &kdf_parameters, &kdf_salt)?;
    let kv = key_version.to_string();
    let aad = build_aad(SYNC_AAD_DOMAIN_PASSWORD_WRAP, &[&kv]);
    let boxed = aes_gcm_encrypt(&kek, vault_key, &aad, None)?;
    Ok((boxed.ciphertext, boxed.nonce, kdf_salt, kdf_parameters))
}

fn wrap_vault_key_with_recovery(
    vault_key: &[u8; 32],
    key_version: u32,
    recovery_key: &str,
) -> Result<(String, String), SyncError> {
    let kek = derive_recovery_kek(recovery_key)?;
    let kv = key_version.to_string();
    let aad = build_aad(SYNC_AAD_DOMAIN_RECOVERY_WRAP, &[&kv]);
    let boxed = aes_gcm_encrypt(&kek, vault_key, &aad, None)?;
    Ok((boxed.ciphertext, boxed.nonce))
}

pub fn create_vault_material(
    key_version: u32,
    master_password: &str,
) -> Result<CreatedVaultMaterial, SyncError> {
    let mut vault_key = Zeroizing::new([0u8; 32]);
    fill_random(vault_key.as_mut())?;
    let recovery_key = generate_recovery_key()?;
    let (password_wrapped_key, password_wrap_nonce, kdf_salt, kdf_parameters) =
        wrap_vault_key_with_password(&vault_key, key_version, master_password)?;
    let (recovery_wrapped_key, recovery_wrap_nonce) =
        wrap_vault_key_with_recovery(&vault_key, key_version, &recovery_key)?;

    Ok(CreatedVaultMaterial {
        vault_key,
        recovery_key,
        envelope: VaultMetadataWire {
            id: None,
            key_version,
            password_wrapped_key,
            password_wrap_nonce,
            kdf_salt,
            kdf_parameters,
            recovery_wrapped_key: Some(recovery_wrapped_key),
            recovery_wrap_nonce: Some(recovery_wrap_nonce),
        },
    })
}

pub fn rotate_vault_key_materials(
    new_key_version: u32,
    master_password: &str,
) -> Result<CreatedVaultMaterial, SyncError> {
    create_vault_material(new_key_version, master_password)
}

pub fn rewrap_vault_key_with_password(
    vault_key: &[u8; 32],
    envelope: &VaultMetadataWire,
    new_master_password: &str,
) -> Result<VaultMetadataWire, SyncError> {
    let (pw_ct, pw_nonce, kdf_salt, kdf_parameters) =
        wrap_vault_key_with_password(vault_key, envelope.key_version, new_master_password)?;
    let mut updated = envelope.clone();
    updated.password_wrapped_key = pw_ct;
    updated.password_wrap_nonce = pw_nonce;
    updated.kdf_salt = kdf_salt;
    updated.kdf_parameters = kdf_parameters;
    Ok(updated)
}

pub fn unlock_vault_with_password(
    envelope: &VaultMetadataWire,
    master_password: &str,
) -> Result<Zeroizing<[u8; 32]>, SyncError> {
    let kek = derive_password_kek(
        master_password,
        &envelope.kdf_parameters,
        &envelope.kdf_salt,
    )?;
    let kv = envelope.key_version.to_string();
    let aad = build_aad(SYNC_AAD_DOMAIN_PASSWORD_WRAP, &[&kv]);
    let raw = aes_gcm_decrypt(
        &kek,
        &envelope.password_wrap_nonce,
        &envelope.password_wrapped_key,
        None,
        &aad,
    )?;
    if raw.len() != 32 {
        return Err(SyncError::Crypto("Vault Key 长度异常".into()));
    }
    let mut vk = Zeroizing::new([0u8; 32]);
    vk.copy_from_slice(&raw);
    Ok(vk)
}

pub fn recover_vault_with_key(
    envelope: &VaultMetadataWire,
    recovery_key: &str,
    new_master_password: Option<&str>,
) -> Result<RecoveredVaultMaterial, SyncError> {
    let (Some(rec_ct), Some(rec_nonce)) = (
        envelope.recovery_wrapped_key.as_deref(),
        envelope.recovery_wrap_nonce.as_deref(),
    ) else {
        return Err(SyncError::Crypto("远端保管库未配置恢复密钥包裹数据".into()));
    };
    let kek = derive_recovery_kek(recovery_key)?;
    let kv = envelope.key_version.to_string();
    let aad = build_aad(SYNC_AAD_DOMAIN_RECOVERY_WRAP, &[&kv]);
    let raw = aes_gcm_decrypt(&kek, rec_nonce, rec_ct, None, &aad)?;
    if raw.len() != 32 {
        return Err(SyncError::Crypto("Vault Key 长度异常".into()));
    }
    let mut vk = Zeroizing::new([0u8; 32]);
    vk.copy_from_slice(&raw);

    let updated_envelope = if let Some(new_pw) = new_master_password.filter(|s| !s.is_empty()) {
        let (pw_ct, pw_nonce, kdf_salt, kdf_parameters) =
            wrap_vault_key_with_password(&vk, envelope.key_version, new_pw)?;
        let mut updated = envelope.clone();
        updated.password_wrapped_key = pw_ct;
        updated.password_wrap_nonce = pw_nonce;
        updated.kdf_salt = kdf_salt;
        updated.kdf_parameters = kdf_parameters;
        Some(updated)
    } else {
        None
    };

    Ok(RecoveredVaultMaterial {
        vault_key: vk,
        updated_envelope,
    })
}

pub fn serialize_sync_document(document: &SyncDocument) -> Result<String, SyncError> {
    let mut value = serde_json::to_value(document)
        .map_err(|e| SyncError::Crypto(format!("同步文档序列化失败: {e}")))?;
    if document.schema_version == 1 {
        if let Some(servers) = value.get_mut("servers").and_then(Value::as_array_mut) {
            for srv in servers {
                if let Some(profile) = srv.get_mut("profile").and_then(Value::as_object_mut) {
                    profile.remove("groupId");
                }
            }
        }
    }
    serde_json::to_string(&value)
        .map_err(|e| SyncError::Crypto(format!("同步文档序列化失败: {e}")))
}

pub fn encrypt_sync_document(
    vault_key: &[u8; 32],
    vault_id: &str,
    key_version: u32,
    document: &SyncDocument,
) -> Result<SyncDocumentEnvelope, SyncError> {
    if !(SYNC_MIN_SCHEMA_VERSION..=SYNC_SCHEMA_VERSION).contains(&document.schema_version) {
        return Err(SyncError::Validation(format!(
            "不支持写入的同步文档版本 v{}",
            document.schema_version
        )));
    }
    validate_sync_document(document)?;
    let serialized = serialize_sync_document(document)?;
    let decoded_ciphertext_bytes = serialized.len() + SYNC_GCM_TAG_BYTES;
    if decoded_ciphertext_bytes > MAX_SYNC_DOCUMENT_BYTES {
        return Err(SyncError::Validation(format!(
            "加密后的同步文档体积 {:.2} MiB 超过服务端最大配额上限 20.00 MiB，请精简数据后重试",
            decoded_ciphertext_bytes as f64 / 1024.0 / 1024.0
        )));
    }
    let sv = document.schema_version.to_string();
    let kv = key_version.to_string();
    let aad = build_aad(SYNC_AAD_DOMAIN_DOCUMENT, &[vault_id, &sv, &kv]);
    let boxed = aes_gcm_encrypt(vault_key, serialized.as_bytes(), &aad, None)?;
    Ok(SyncDocumentEnvelope {
        revision: None,
        schema_version: document.schema_version,
        key_version,
        algorithm: SYNC_AES_ALGORITHM.to_string(),
        nonce: boxed.nonce,
        ciphertext: boxed.ciphertext,
        ciphertext_hash: boxed.ciphertext_hash,
        updated_by_device_id: None,
        updated_at: None,
    })
}

pub fn decrypt_sync_document(
    vault_key: &[u8; 32],
    vault_id: &str,
    envelope: &SyncDocumentEnvelope,
) -> Result<DecryptedRemoteDocument, SyncError> {
    if !(SYNC_MIN_SCHEMA_VERSION..=MAX_SYNC_SCHEMA_VERSION_ENVELOPE)
        .contains(&envelope.schema_version)
    {
        return Err(SyncError::Crypto(format!(
            "远端同步文档信封 schemaVersion 无效：{}",
            envelope.schema_version
        )));
    }
    if !envelope.algorithm.is_empty() && envelope.algorithm != SYNC_AES_ALGORITHM {
        return Err(SyncError::Crypto(format!(
            "不支持的文档加密算法：{}",
            envelope.algorithm
        )));
    }
    let sv = envelope.schema_version.to_string();
    let kv = envelope.key_version.to_string();
    let aad = build_aad(SYNC_AAD_DOMAIN_DOCUMENT, &[vault_id, &sv, &kv]);
    let plaintext = aes_gcm_decrypt(
        vault_key,
        &envelope.nonce,
        &envelope.ciphertext,
        Some(&envelope.ciphertext_hash),
        &aad,
    )?;
    let parsed: Value = serde_json::from_slice(&plaintext)
        .map_err(|_| SyncError::Crypto("远端同步文档 JSON 解析失败".into()))?;
    let Value::Object(map) = parsed else {
        return Err(SyncError::Crypto("远端同步文档结构无效".into()));
    };
    let plaintext_version = map
        .get("schemaVersion")
        .and_then(Value::as_u64)
        .and_then(|v| u32::try_from(v).ok())
        .ok_or_else(|| SyncError::Crypto("远端同步文档缺少有效的 schemaVersion 字段".into()))?;
    if plaintext_version != envelope.schema_version {
        return Err(SyncError::Crypto(format!(
            "远端同步文档外层信封 schemaVersion (v{}) 与明文顶层 schemaVersion (v{}) 不一致",
            envelope.schema_version, plaintext_version
        )));
    }
    Ok(DecryptedRemoteDocument {
        schema_version: plaintext_version,
        read_only_schema: plaintext_version > SYNC_SCHEMA_VERSION,
        raw_document: map,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn matches_frozen_harmonyos_and_electron_golden_vectors() {
        let salt = hex::decode("000102030405060708090a0b0c0d0e0f").unwrap();
        let nonce_vec = hex::decode("101112131415161718191a1b").unwrap();
        let mut nonce = [0u8; 12];
        nonce.copy_from_slice(&nonce_vec);

        let rec_vec =
            hex::decode("202122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f")
                .unwrap();
        let mut rec_raw = [0u8; 32];
        rec_raw.copy_from_slice(&rec_vec);

        // 1. Recovery key formatting + checksum
        let expected_recovery_key =
            "SPM1-ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8-EF4ED88BE4A3";
        assert_eq!(format_recovery_key(&rec_raw), expected_recovery_key);
        let parsed_secret = parse_recovery_key_secret(expected_recovery_key).unwrap();
        assert_eq!(parsed_secret.as_ref(), &rec_raw);

        // 2. HKDF-SHA256 recovery KEK
        let rec_kek = derive_recovery_kek(expected_recovery_key).unwrap();
        assert_eq!(
            hex::encode(rec_kek.as_ref()),
            "3f564907fd98e07730ff9bb5d79dcab819bb80c11c2d0cba51c723edb83220a5"
        );

        // 3. Argon2id password KEK
        let kdf = VaultKdfParameters {
            algorithm: "argon2id".into(),
            memory: SYNC_A2_MEMORY_KIB,
            iterations: SYNC_A2_ITERATIONS,
            parallelism: SYNC_A2_PARALLELISM,
        };
        let salt_b64 = STANDARD.encode(&salt);
        let vault_key = derive_password_kek("s2-golden-password", &kdf, &salt_b64).unwrap();
        assert_eq!(
            hex::encode(vault_key.as_ref()),
            "86b05fc972d63bcc7c33b0df2420f23484adbab54b923533983ec93b9783a7ec"
        );

        // 4. Length-prefixed AAD (including CJK byte-length test)
        let cjk_aad = build_aad(SYNC_AAD_DOMAIN_DOCUMENT, &["v-1", "1", "主机"]);
        assert_eq!(
            String::from_utf8(cjk_aad).unwrap(),
            "ssh-port-mapper/sync-document/v1|3:v-1|1:1|6:主机"
        );

        // 5. AES-256-GCM ciphertext || tag16 + SHA-256 ciphertextHash
        let aad = build_aad(SYNC_AAD_DOMAIN_DOCUMENT, &["vault-golden", "1", "1"]);
        let boxed = aes_gcm_encrypt(&vault_key, b"s2-golden-plaintext", &aad, Some(&nonce)).unwrap();
        let combined = decode_base64_flexible(&boxed.ciphertext).unwrap();
        assert_eq!(
            hex::encode(&combined),
            "636005c373efaad17c396e443e30b26fde0c00ab78b6442183407832d6f8acb47fe631"
        );
        assert_eq!(
            boxed.ciphertext_hash,
            "7642985e1b19ef5784767564e06c2dce7c3ca7322acbf33865c1de03bf9a73c8"
        );

        let dec = aes_gcm_decrypt(
            &vault_key,
            &boxed.nonce,
            &boxed.ciphertext,
            Some(&boxed.ciphertext_hash),
            &aad,
        )
        .unwrap();
        assert_eq!(dec, b"s2-golden-plaintext");
    }

    #[test]
    fn vault_create_unlock_recover_rotate_lifecycle() {
        let created = create_vault_material(1, "MasterPass#2026!").unwrap();
        assert!(created.recovery_key.starts_with("SPM1-"));

        // Unlock with right password
        let unlocked = unlock_vault_with_password(&created.envelope, "MasterPass#2026!").unwrap();
        assert_eq!(unlocked.as_ref(), created.vault_key.as_ref());

        // Wrong password must fail
        assert!(unlock_vault_with_password(&created.envelope, "WrongPass#2026!").is_err());

        // Corrupted checksum must fail
        let mut bad_recovery = created.recovery_key.clone();
        let last = bad_recovery.pop().unwrap();
        bad_recovery.push(if last == '0' { '1' } else { '0' });
        assert!(parse_recovery_key_secret(&bad_recovery).is_err());

        // Recover & reset master password
        let recovered =
            recover_vault_with_key(&created.envelope, &created.recovery_key, Some("NewMaster#9999"))
                .unwrap();
        assert_eq!(recovered.vault_key.as_ref(), created.vault_key.as_ref());
        let updated_env = recovered.updated_envelope.unwrap();
        let unlocked_new = unlock_vault_with_password(&updated_env, "NewMaster#9999").unwrap();
        assert_eq!(unlocked_new.as_ref(), created.vault_key.as_ref());

        // Key rotation yields distinct key & version 2
        let rotated = rotate_vault_key_materials(2, "NewMaster#9999").unwrap();
        assert_eq!(rotated.envelope.key_version, 2);
        assert_ne!(rotated.vault_key.as_ref(), created.vault_key.as_ref());

        // Rewrap vault key keeps keyVersion and recovery key intact while updating master password
        let rewrapped =
            rewrap_vault_key_with_password(&rotated.vault_key, &rotated.envelope, "Rewrapped#2026")
                .unwrap();
        assert_eq!(rewrapped.key_version, 2);
        assert_eq!(rewrapped.recovery_wrapped_key, rotated.envelope.recovery_wrapped_key);
        let unlocked_rewrapped = unlock_vault_with_password(&rewrapped, "Rewrapped#2026").unwrap();
        assert_eq!(unlocked_rewrapped.as_ref(), rotated.vault_key.as_ref());
        assert!(unlock_vault_with_password(&rewrapped, "NewMaster#9999").is_err());
    }

    #[test]
    fn v2_aad_roundtrip_and_schema_mismatch_and_v3_readonly_protection() {
        use crate::models::{WireGroup, WirePreferences, WireServer, WireServerProfile};

        let created = create_vault_material(1, "MasterPass#2026!").unwrap();
        let doc_v2 = SyncDocument {
            schema_version: 2,
            updated_at: "2026-12-16T00:00:00.000Z".into(),
            preferences: WirePreferences {
                sync_passwords: false,
                sync_private_keys: false,
                extra: Map::new(),
            },
            servers: vec![
                WireServer {
                    profile: WireServerProfile {
                        id: "550e8400-e29b-41d4-a716-446655440000".into(),
                        name: "prod-api-01".into(),
                        host: "10.0.0.10".into(),
                        port: 22,
                        username: "root".into(),
                        auth_type: "password".into(),
                        host_fingerprint: String::new(),
                        keepalive: 30,
                        group_id: Some("770e8400-e29b-41d4-a716-446655440000".into()),
                        extra: Map::new(),
                    },
                    secrets: None,
                    extra: Map::new(),
                },
                WireServer {
                    profile: WireServerProfile {
                        id: "550e8400-e29b-41d4-a716-446655440001".into(),
                        name: "ungrouped-box".into(),
                        host: "10.0.0.11".into(),
                        port: 22,
                        username: "root".into(),
                        auth_type: "agent".into(),
                        host_fingerprint: String::new(),
                        keepalive: 30,
                        group_id: None,
                        extra: Map::new(),
                    },
                    secrets: None,
                    extra: Map::new(),
                },
            ],
            tunnels: vec![],
            groups: vec![WireGroup {
                id: "770e8400-e29b-41d4-a716-446655440000".into(),
                name: "生产环境".into(),
                color: "#4F8CFF".into(),
                extra: Map::new(),
            }],
            extra: Map::new(),
        };

        // v2 roundtrip preserves explicit null groupId and binds schemaVersion="2" into AAD
        let env_v2 = encrypt_sync_document(&created.vault_key, "vault-1", 1, &doc_v2).unwrap();
        assert_eq!(env_v2.schema_version, 2);
        let dec_v2 = decrypt_sync_document(&created.vault_key, "vault-1", &env_v2).unwrap();
        assert_eq!(dec_v2.schema_version, 2);
        assert!(!dec_v2.read_only_schema);
        let servers_arr = dec_v2.raw_document["servers"].as_array().unwrap();
        let ungrouped_profile = servers_arr[1]["profile"].as_object().unwrap();
        assert!(ungrouped_profile.contains_key("groupId"));
        assert!(ungrouped_profile["groupId"].is_null());
        assert_eq!(ungrouped_profile["hostFingerprint"].as_str(), Some(""));

        // Tampering outer envelope schemaVersion breaks AAD authentication
        let mut tampered_env = env_v2.clone();
        tampered_env.schema_version = 1;
        assert!(decrypt_sync_document(&created.vault_key, "vault-1", &tampered_env).is_err());

        // Plaintext schemaVersion mismatch against outer envelope must be rejected even with matching AAD
        let mismatched_plain = serde_json::json!({
            "schemaVersion": 1,
            "updatedAt": "2026-12-16T00:00:00.000Z",
            "preferences": { "syncPasswords": false, "syncPrivateKeys": false },
            "servers": [],
            "tunnels": [],
            "groups": []
        });
        let aad_v2 = build_aad(SYNC_AAD_DOMAIN_DOCUMENT, &["vault-1", "2", "1"]);
        let mismatch_box = aes_gcm_encrypt(
            &created.vault_key,
            serde_json::to_string(&mismatched_plain).unwrap().as_bytes(),
            &aad_v2,
            None,
        )
        .unwrap();
        let mismatch_env = SyncDocumentEnvelope {
            revision: Some("1".into()),
            schema_version: 2,
            key_version: 1,
            algorithm: SYNC_AES_ALGORITHM.into(),
            nonce: mismatch_box.nonce,
            ciphertext: mismatch_box.ciphertext,
            ciphertext_hash: mismatch_box.ciphertext_hash,
            updated_by_device_id: None,
            updated_at: None,
        };
        assert!(decrypt_sync_document(&created.vault_key, "vault-1", &mismatch_env).is_err());

        // Future v3 document triggers read-only protection
        let future_plain = serde_json::json!({
            "schemaVersion": 3,
            "updatedAt": "2027-01-01T00:00:00.000Z",
            "preferences": { "syncPasswords": false, "syncPrivateKeys": false },
            "servers": [],
            "tunnels": [],
            "groups": []
        });
        let aad_v3 = build_aad(SYNC_AAD_DOMAIN_DOCUMENT, &["vault-1", "3", "1"]);
        let v3_box = aes_gcm_encrypt(
            &created.vault_key,
            serde_json::to_string(&future_plain).unwrap().as_bytes(),
            &aad_v3,
            None,
        )
        .unwrap();
        let v3_env = SyncDocumentEnvelope {
            revision: Some("2".into()),
            schema_version: 3,
            key_version: 1,
            algorithm: SYNC_AES_ALGORITHM.into(),
            nonce: v3_box.nonce,
            ciphertext: v3_box.ciphertext,
            ciphertext_hash: v3_box.ciphertext_hash,
            updated_by_device_id: None,
            updated_at: None,
        };
        let dec_v3 = decrypt_sync_document(&created.vault_key, "vault-1", &v3_env).unwrap();
        assert_eq!(dec_v3.schema_version, 3);
        assert!(dec_v3.read_only_schema);

        // Argon2id parameter boundary check (8192 KiB, parallelism 16)
        let kdf_edge = VaultKdfParameters {
            algorithm: "argon2id".into(),
            memory: 8_192,
            iterations: 1,
            parallelism: 16,
        };
        let salt_b64 = STANDARD.encode([7u8; 16]);
        assert!(derive_password_kek("edge-pass", &kdf_edge, &salt_b64).is_ok());
    }
}
