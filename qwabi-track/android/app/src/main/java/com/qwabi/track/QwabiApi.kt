package com.qwabi.track

import android.util.Log
import org.json.JSONObject
import java.io.BufferedReader
import java.net.HttpURLConnection
import java.net.URL

/**
 * Thin HTTP client for the dashboard's device endpoints under /api/v1/device. Uses
 * HttpURLConnection so the service pulls in no extra dependency. Every call adds
 * the device id + token and the shared app-key header; the server and database
 * do the real authorization.
 */
class QwabiApi(private val cfg: QwabiConfig) {

    data class Result(val status: Int, val body: JSONObject?)

    fun post(path: String, payload: JSONObject): Result {
        payload.put("device_id", cfg.deviceId)
        payload.put("token", cfg.deviceToken)
        val url = cfg.baseUrl.trimEnd('/') + path
        var conn: HttpURLConnection? = null
        return try {
            conn = (URL(url).openConnection() as HttpURLConnection).apply {
                requestMethod = "POST"
                connectTimeout = 15000
                readTimeout = 20000
                doOutput = true
                setRequestProperty("Content-Type", "application/json")
                if (cfg.appKey.isNotEmpty()) setRequestProperty("x-qwabi-app-key", cfg.appKey)
            }
            conn.outputStream.use { it.write(payload.toString().toByteArray(Charsets.UTF_8)) }
            val status = conn.responseCode
            val stream = if (status in 200..299) conn.inputStream else conn.errorStream
            val text = stream?.bufferedReader()?.use(BufferedReader::readText).orEmpty()
            val json = if (text.isNotBlank()) runCatching { JSONObject(text) }.getOrNull() else null
            Result(status, json)
        } catch (e: Exception) {
            Log.w(TAG, "POST $path failed: ${e.message}")
            Result(0, null)
        } finally {
            conn?.disconnect()
        }
    }

    companion object {
        private const val TAG = "QwabiApi"
    }
}
