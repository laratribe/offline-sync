package com.laratribe.offlinesync

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Encrypts request bodies, headers, responses and tokens before they reach SQLite. */
interface PayloadCipher {
    /** [context] is authenticated, so a value cannot be moved to another row. */
    fun encrypt(plain: ByteArray, context: String): ByteArray
    fun decrypt(sealed: ByteArray, context: String): ByteArray
}

/** Nothing will ever decrypt this value again, unlike SECURE_STORAGE_UNAVAILABLE, which may pass. */
const val UNREADABLE = "PAYLOAD_UNREADABLE"

/** AES-256-GCM. The stored form is a 12-byte nonce followed by the ciphertext and tag. */
open class AesGcmCipher(private val key: () -> SecretKey) : PayloadCipher {
    override fun encrypt(plain: ByteArray, context: String): ByteArray = guard {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key())
        cipher.updateAAD(context.toByteArray())
        cipher.iv + cipher.doFinal(plain)
    }

    override fun decrypt(sealed: ByteArray, context: String): ByteArray = guard {
        if (sealed.size < 28) throw AEADBadTagException()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, sealed, 0, 12))
        cipher.updateAAD(context.toByteArray())
        cipher.doFinal(sealed, 12, sealed.size - 12)
    }

    private fun guard(block: () -> ByteArray): ByteArray = try {
        block()
    } catch (e: AEADBadTagException) {
        throw OfflineSyncError(UNREADABLE, "A stored value can no longer be decrypted.")
    } catch (e: KeyPermanentlyInvalidatedException) {
        throw OfflineSyncError(UNREADABLE, "The key of a stored value is gone.")
    } catch (e: Exception) {
        throw OfflineSyncError("SECURE_STORAGE_UNAVAILABLE", "Secure storage failed (${e.javaClass.simpleName}).")
    }
}

/** The key is generated in, and never leaves, the Android Keystore. */
class KeystoreCipher : AesGcmCipher({ secretKey() }) {
    companion object {
        private const val ALIAS = "laratribe.offline-sync"

        @Synchronized
        private fun secretKey(): SecretKey {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            (store.getKey(ALIAS, null) as? SecretKey)?.let { return it }

            return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
                init(
                    KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                        .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                        .setKeySize(256)
                        .build()
                )
                generateKey()
            }
        }
    }
}
