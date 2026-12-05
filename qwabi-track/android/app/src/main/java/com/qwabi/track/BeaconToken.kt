package com.qwabi.track

import java.nio.ByteBuffer
import java.nio.ByteOrder
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Rotating, opaque BLE beacon token. It must stay byte-for-byte identical to the
 * database function private.beacon_token in the Supabase migration, because the
 * backend resolves what this phone broadcasts.
 *
 * token = HMAC-SHA256(beaconSecret, int64_big_endian(bucket))[0..12)
 * bucket = unixSeconds / 900   (a new token every 15 minutes)
 */
object BeaconToken {
    const val EPOCH_SECONDS = 900L
    const val TOKEN_BYTES = 12

    fun bucketFor(unixSeconds: Long): Long = Math.floorDiv(unixSeconds, EPOCH_SECONDS)

    fun currentBucket(nowMillis: Long = System.currentTimeMillis()): Long = bucketFor(nowMillis / 1000L)

    fun token(secret: ByteArray, bucket: Long): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret, "HmacSHA256"))
        val input = ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).putLong(bucket).array()
        return mac.doFinal(input).copyOfRange(0, TOKEN_BYTES)
    }

    fun tokenHex(secret: ByteArray, bucket: Long): String = hex(token(secret, bucket))

    fun hex(bytes: ByteArray): String {
        val out = StringBuilder(bytes.size * 2)
        for (b in bytes) out.append("%02x".format(b.toInt() and 0xff))
        return out.toString()
    }

    fun fromHex(s: String): ByteArray {
        val clean = s.trim()
        val out = ByteArray(clean.length / 2)
        var i = 0
        while (i < out.size) {
            out[i] = ((Character.digit(clean[i * 2], 16) shl 4) + Character.digit(clean[i * 2 + 1], 16)).toByte()
            i++
        }
        return out
    }
}
