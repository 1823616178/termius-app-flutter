package com.graphite.orbit.graphite_orbit

import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.view.RoundedCorner
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    companion object {
        private const val VAULT_CHANNEL = "com.graphite.orbit/android_vault"
        private const val DISPLAY_CHANNEL = "com.graphite.orbit/android_display"
        private const val SYSTEM_CHANNEL = "com.graphite.orbit/android_system"
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val KEK_ALIAS = "graphite_orbit_vault_kek_v1"
        private const val WRAPPED_KEY_FILE = "orbit_vault_master.key.enc"
        private const val GCM_IV_LEN = 12
        private const val GCM_TAG_BITS = 128
        private const val MASTER_KEY_LEN = 32
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = Color.TRANSPARENT
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, VAULT_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getOrCreateMasterKey" -> {
                        try {
                            result.success(getOrCreateMasterKey())
                        } catch (e: Exception) {
                            result.error("KEYSTORE_ERROR", e.message ?: "Keystore failure", null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DISPLAY_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getRoundedCornerInsets" -> result.success(getRoundedCornerInsetsDp())
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SYSTEM_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "openUrl" -> {
                        val url = call.argument<String>("url")
                        result.success(openExternalUrl(url))
                    }
                    "installApk" -> {
                        val path = call.argument<String>("path")
                        result.success(installApk(path))
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun openExternalUrl(rawUrl: String?): Boolean {
        val trimmed = rawUrl?.trim() ?: return false
        if (trimmed.isEmpty() || trimmed.length > 4096) return false
        val uri = try {
            Uri.parse(trimmed)
        } catch (_: Exception) {
            return false
        }
        val scheme = uri.scheme?.lowercase() ?: return false
        if (scheme !in setOf("http", "https", "ftp", "ftps", "mailto")) {
            return false
        }
        return try {
            val intent = Intent(Intent.ACTION_VIEW, uri).apply {
                addCategory(Intent.CATEGORY_BROWSABLE)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun installApk(rawPath: String?): Boolean {
        val file = rawPath?.trim()?.let(::File) ?: return false
        if (!file.isFile || !file.name.lowercase().endsWith(".apk")) return false
        return try {
            val uri = FileProvider.getUriForFile(
                this,
                "${applicationContext.packageName}.fileprovider",
                file,
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun getRoundedCornerInsetsDp(): Map<String, Double>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            return mapOf(
                "topLeft" to 0.0,
                "topRight" to 0.0,
                "bottomLeft" to 0.0,
                "bottomRight" to 0.0,
            )
        }
        val insets = window?.decorView?.rootWindowInsets ?: return null
        val density = resources.displayMetrics.density.takeIf { it > 0f } ?: 1f
        fun radiusDp(position: Int): Double {
            val corner = insets.getRoundedCorner(position) ?: return 0.0
            return corner.radius / density.toDouble()
        }
        return mapOf(
            "topLeft" to radiusDp(RoundedCorner.POSITION_TOP_LEFT),
            "topRight" to radiusDp(RoundedCorner.POSITION_TOP_RIGHT),
            "bottomLeft" to radiusDp(RoundedCorner.POSITION_BOTTOM_LEFT),
            "bottomRight" to radiusDp(RoundedCorner.POSITION_BOTTOM_RIGHT),
        )
    }

    private fun getOrCreateMasterKey(): ByteArray {
        val kek = getOrCreateKek()
        val wrappedFile = File(filesDir, WRAPPED_KEY_FILE)
        if (wrappedFile.exists()) {
            val payload = wrappedFile.readBytes()
            if (payload.size > GCM_IV_LEN) {
                val iv = payload.copyOfRange(0, GCM_IV_LEN)
                val ciphertext = payload.copyOfRange(GCM_IV_LEN, payload.size)
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.DECRYPT_MODE, kek, GCMParameterSpec(GCM_TAG_BITS, iv))
                val unwrapped = cipher.doFinal(ciphertext)
                if (unwrapped.size == MASTER_KEY_LEN) {
                    return unwrapped
                }
            }
        }

        val masterKey = ByteArray(MASTER_KEY_LEN)
        SecureRandom().nextBytes(masterKey)

        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, kek)
        val iv = cipher.iv
        val ciphertext = cipher.doFinal(masterKey)
        val combined = ByteArray(iv.size + ciphertext.size)
        System.arraycopy(iv, 0, combined, 0, iv.size)
        System.arraycopy(ciphertext, 0, combined, iv.size, ciphertext.size)

        val tmpFile = File(filesDir, "$WRAPPED_KEY_FILE.tmp")
        tmpFile.writeBytes(combined)
        if (!tmpFile.renameTo(wrappedFile)) {
            wrappedFile.writeBytes(combined)
            tmpFile.delete()
        }
        return masterKey
    }

    private fun getOrCreateKek(): SecretKey {
        val keyStore = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        val existing = keyStore.getKey(KEK_ALIAS, null) as? SecretKey
        if (existing != null) {
            return existing
        }
        val keyGenerator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
        val spec = KeyGenParameterSpec.Builder(
            KEK_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        keyGenerator.init(spec)
        return keyGenerator.generateKey()
    }
}
