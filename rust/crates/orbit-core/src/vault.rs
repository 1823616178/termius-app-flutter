use thiserror::Error;

use crate::models::EncryptionStatus;

#[derive(Debug, Error)]
pub enum VaultError {
    #[error("系统安全凭据保护不可用")]
    Unavailable,
    #[error("凭据加密失败: {0}")]
    Encrypt(String),
    #[error("凭据解密失败: {0}")]
    Decrypt(String),
}

pub trait SecretVault: Send + Sync {
    fn status(&self) -> EncryptionStatus;
    fn encrypt(&self, plaintext: &str) -> Result<Vec<u8>, VaultError>;
    fn decrypt(&self, ciphertext: &[u8]) -> Result<String, VaultError>;
}

#[derive(Debug, Default)]
pub struct SystemVault;

impl SystemVault {
    pub fn new() -> Self {
        Self
    }
}

#[cfg(windows)]
impl SecretVault for SystemVault {
    fn status(&self) -> EncryptionStatus {
        EncryptionStatus {
            available: true,
            backend: "dpapi".to_string(),
        }
    }

    fn encrypt(&self, plaintext: &str) -> Result<Vec<u8>, VaultError> {
        use std::ptr::{null, null_mut};
        use windows_sys::Win32::Foundation::LocalFree;
        use windows_sys::Win32::Security::Cryptography::{
            CryptProtectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
        };

        let bytes = plaintext.as_bytes();
        let mut input = CRYPT_INTEGER_BLOB {
            cbData: u32::try_from(bytes.len()).map_err(|_| VaultError::Encrypt("长度溢出".into()))?,
            pbData: bytes.as_ptr() as *mut u8,
        };
        let mut output = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: null_mut(),
        };

        // SAFETY: input points to valid UTF-8 bytes for the duration of the Win32 call;
        // output buffer allocated by Windows is freed via LocalFree before returning.
        let ok = unsafe {
            CryptProtectData(
                &mut input,
                null(),
                null(),
                null_mut(),
                null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        };
        if ok == 0 || output.pbData.is_null() {
            return Err(VaultError::Encrypt("DPAPI CryptProtectData 返回失败".into()));
        }
        let result = unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) }.to_vec();
        unsafe {
            LocalFree(output.pbData as _);
        }
        Ok(result)
    }

    fn decrypt(&self, ciphertext: &[u8]) -> Result<String, VaultError> {
        use std::ptr::{null, null_mut};
        use windows_sys::Win32::Foundation::LocalFree;
        use windows_sys::Win32::Security::Cryptography::{
            CryptUnprotectData, CRYPTPROTECT_UI_FORBIDDEN, CRYPT_INTEGER_BLOB,
        };

        if ciphertext.is_empty() {
            return Ok(String::new());
        }
        let mut input = CRYPT_INTEGER_BLOB {
            cbData: u32::try_from(ciphertext.len())
                .map_err(|_| VaultError::Decrypt("长度溢出".into()))?,
            pbData: ciphertext.as_ptr() as *mut u8,
        };
        let mut output = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: null_mut(),
        };

        // SAFETY: input points to valid ciphertext bytes; output is freed via LocalFree.
        let ok = unsafe {
            CryptUnprotectData(
                &mut input,
                null_mut(),
                null(),
                null_mut(),
                null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        };
        if ok == 0 || output.pbData.is_null() {
            return Err(VaultError::Decrypt("DPAPI CryptUnprotectData 返回失败".into()));
        }
        let raw = unsafe { std::slice::from_raw_parts(output.pbData, output.cbData as usize) }.to_vec();
        unsafe {
            LocalFree(output.pbData as _);
        }
        String::from_utf8(raw).map_err(|e| VaultError::Decrypt(e.to_string()))
    }
}

#[cfg(not(windows))]
impl SecretVault for SystemVault {
    fn status(&self) -> EncryptionStatus {
        EncryptionStatus {
            available: false,
            backend: "unavailable".to_string(),
        }
    }

    fn encrypt(&self, _plaintext: &str) -> Result<Vec<u8>, VaultError> {
        Err(VaultError::Unavailable)
    }

    fn decrypt(&self, _ciphertext: &[u8]) -> Result<String, VaultError> {
        Err(VaultError::Unavailable)
    }
}

/// AES-256-GCM vault backed by an OS-protected 32-byte master key (e.g. Android Keystore).
pub struct KeyedAesGcmVault {
    backend: String,
    key: zeroize::Zeroizing<[u8; 32]>,
}

impl KeyedAesGcmVault {
    const MAGIC: &'static [u8; 4] = b"OGCM";
    const NONCE_LEN: usize = 12;
    const TAG_LEN: usize = 16;

    pub fn new(backend: impl Into<String>, key: zeroize::Zeroizing<[u8; 32]>) -> Self {
        Self {
            backend: backend.into(),
            key,
        }
    }
}

impl SecretVault for KeyedAesGcmVault {
    fn status(&self) -> EncryptionStatus {
        EncryptionStatus {
            available: true,
            backend: self.backend.clone(),
        }
    }

    fn encrypt(&self, plaintext: &str) -> Result<Vec<u8>, VaultError> {
        use aes_gcm::{
            aead::{Aead, KeyInit},
            Aes256Gcm, Nonce,
        };

        let mut nonce_bytes = [0u8; Self::NONCE_LEN];
        getrandom::fill(&mut nonce_bytes)
            .map_err(|e| VaultError::Encrypt(format!("随机数生成失败: {e}")))?;

        let cipher = Aes256Gcm::new_from_slice(&*self.key)
            .map_err(|_| VaultError::Encrypt("AES-256-GCM 密钥初始化失败".into()))?;
        let nonce = Nonce::from(nonce_bytes);
        let body = cipher
            .encrypt(&nonce, plaintext.as_bytes())
            .map_err(|_| VaultError::Encrypt("AES-256-GCM 加密失败".into()))?;

        let mut out = Vec::with_capacity(Self::MAGIC.len() + Self::NONCE_LEN + body.len());
        out.extend_from_slice(Self::MAGIC);
        out.extend_from_slice(&nonce_bytes);
        out.extend_from_slice(&body);
        Ok(out)
    }

    fn decrypt(&self, ciphertext: &[u8]) -> Result<String, VaultError> {
        use aes_gcm::{
            aead::{Aead, KeyInit},
            Aes256Gcm, Nonce,
        };

        if ciphertext.is_empty() {
            return Ok(String::new());
        }
        let min_len = Self::MAGIC.len() + Self::NONCE_LEN + Self::TAG_LEN;
        if ciphertext.len() < min_len || &ciphertext[..Self::MAGIC.len()] != Self::MAGIC {
            return Err(VaultError::Decrypt("凭据密文格式无效".into()));
        }
        let nonce_start = Self::MAGIC.len();
        let body_start = nonce_start + Self::NONCE_LEN;
        let mut nonce_bytes = [0u8; Self::NONCE_LEN];
        nonce_bytes.copy_from_slice(&ciphertext[nonce_start..body_start]);

        let cipher = Aes256Gcm::new_from_slice(&*self.key)
            .map_err(|_| VaultError::Decrypt("AES-256-GCM 密钥初始化失败".into()))?;
        let nonce = Nonce::from(nonce_bytes);
        let raw = cipher
            .decrypt(&nonce, &ciphertext[body_start..])
            .map_err(|_| VaultError::Decrypt("AES-256-GCM 解密校验失败".into()))?;
        String::from_utf8(raw).map_err(|e| VaultError::Decrypt(e.to_string()))
    }
}

/// Deterministic reversible vault for cross-platform unit tests.
#[derive(Debug, Default)]
pub struct TestVault;

impl SecretVault for TestVault {
    fn status(&self) -> EncryptionStatus {
        EncryptionStatus {
            available: true,
            backend: "test-xor".to_string(),
        }
    }

    fn encrypt(&self, plaintext: &str) -> Result<Vec<u8>, VaultError> {
        Ok(plaintext.as_bytes().iter().map(|b| b ^ 0xA5).collect())
    }

    fn decrypt(&self, ciphertext: &[u8]) -> Result<String, VaultError> {
        let raw: Vec<u8> = ciphertext.iter().map(|b| b ^ 0xA5).collect();
        String::from_utf8(raw).map_err(|e| VaultError::Decrypt(e.to_string()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keyed_aes_gcm_vault_roundtrips_and_rejects_tampering() {
        let key = zeroize::Zeroizing::new([0x42u8; 32]);
        let vault = KeyedAesGcmVault::new("android-keystore", key);
        assert!(vault.status().available);
        assert_eq!(vault.status().backend, "android-keystore");

        let c1 = vault.encrypt("OrbitMobileSecret!2026").unwrap();
        let c2 = vault.encrypt("OrbitMobileSecret!2026").unwrap();
        assert_ne!(c1, c2); // Random nonce each time
        assert_eq!(vault.decrypt(&c1).unwrap(), "OrbitMobileSecret!2026");
        assert_eq!(vault.decrypt(&c2).unwrap(), "OrbitMobileSecret!2026");

        let mut tampered = c1.clone();
        let last = tampered.len() - 1;
        tampered[last] ^= 0x01;
        assert!(vault.decrypt(&tampered).is_err());
    }
}
