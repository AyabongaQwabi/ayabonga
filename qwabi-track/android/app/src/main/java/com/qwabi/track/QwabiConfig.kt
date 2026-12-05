package com.qwabi.track

import android.content.Context

/**
 * Small persistent store for the device's identity and endpoints. Written once at
 * enrolment from the JS layer, then read by the foreground service, which has no
 * JS runtime. On a Device Owner phone the app's private storage is already the
 * trust boundary; a production build should additionally wrap this in
 * EncryptedSharedPreferences (androidx.security).
 */
class QwabiConfig(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("qwabi_secure", Context.MODE_PRIVATE)

    var baseUrl: String
        get() = prefs.getString(K_BASE_URL, "") ?: ""
        set(v) = prefs.edit().putString(K_BASE_URL, v).apply()

    var appKey: String
        get() = prefs.getString(K_APP_KEY, "") ?: ""
        set(v) = prefs.edit().putString(K_APP_KEY, v).apply()

    var deviceId: String
        get() = prefs.getString(K_DEVICE_ID, "") ?: ""
        set(v) = prefs.edit().putString(K_DEVICE_ID, v).apply()

    var deviceToken: String
        get() = prefs.getString(K_DEVICE_TOKEN, "") ?: ""
        set(v) = prefs.edit().putString(K_DEVICE_TOKEN, v).apply()

    var beaconSecretHex: String
        get() = prefs.getString(K_BEACON_SECRET, "") ?: ""
        set(v) = prefs.edit().putString(K_BEACON_SECRET, v).apply()

    var relayOptIn: Boolean
        get() = prefs.getBoolean(K_RELAY, false)
        set(v) = prefs.edit().putBoolean(K_RELAY, v).apply()

    var mapOptIn: Boolean
        get() = prefs.getBoolean(K_MAP, false)
        set(v) = prefs.edit().putBoolean(K_MAP, v).apply()

    /** Set by the last /sync response; drives whether we advertise a beacon. */
    var lost: Boolean
        get() = prefs.getBoolean(K_LOST, false)
        set(v) = prefs.edit().putBoolean(K_LOST, v).apply()

    val enrolled: Boolean
        get() = deviceId.isNotEmpty() && deviceToken.isNotEmpty() && baseUrl.isNotEmpty()

    fun clear() = prefs.edit().clear().apply()

    companion object {
        private const val K_BASE_URL = "base_url"
        private const val K_APP_KEY = "app_key"
        private const val K_DEVICE_ID = "device_id"
        private const val K_DEVICE_TOKEN = "device_token"
        private const val K_BEACON_SECRET = "beacon_secret"
        private const val K_RELAY = "relay_opt_in"
        private const val K_MAP = "map_opt_in"
        private const val K_LOST = "lost"

        // Fixed 128-bit BLE service UUID for Qwabi beacons.
        const val SERVICE_UUID = "7137b1a0-0b17-4a1e-9b2a-9ab0a40b0b17"
    }
}
