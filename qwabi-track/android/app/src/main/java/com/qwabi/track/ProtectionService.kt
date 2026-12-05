package com.qwabi.track

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.app.admin.DevicePolicyManager
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.location.Location
import android.location.LocationManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.ParcelUuid
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.security.MessageDigest
import java.time.Instant
import java.util.concurrent.Executor

/**
 * The always-on heart of the app. While enrolled it keeps a foreground service
 * alive (visible, persistent notification = the user's standing notice that the
 * phone is reporting) and, on fixed cadences:
 *   - every 60s  : post a GPS/network fix              -> /api/v1/device/location
 *   - every 60s  : sync + pull commands                -> /api/v1/device/sync
 *   - every 180s : scan nearby Wi-Fi + BLE as context  -> /api/v1/device/scan
 *                  and, if opted in, report heard Qwabi beacons -> /relay
 *   - continuously (only while reported lost): advertise this phone's rotating
 *     opaque beacon so other enrolled phones can relay its position.
 */
class ProtectionService : Service() {
    private lateinit var cfg: QwabiConfig
    private lateinit var api: QwabiApi
    private lateinit var dpm: DevicePolicyManager
    private val thread = HandlerThread("qwabi-protect")
    private lateinit var handler: Handler
    private lateinit var executor: Executor
    private var started = false

    private var advertiser: BluetoothLeAdvertiser? = null
    private var advertiseCallback: AdvertiseCallback? = null
    private var advertisedBucket = Long.MIN_VALUE

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        cfg = QwabiConfig(this)
        api = QwabiApi(cfg)
        dpm = getSystemService(Context.DEVICE_POLICY_SERVICE) as DevicePolicyManager
        thread.start()
        handler = Handler(thread.looper)
        executor = Executor { r -> handler.post(r) }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForegroundNotice()
        if (intent?.action == ACTION_REPORT_NOW) {
            handler.post { reportLocation() }
        }
        if (!started) {
            started = true
            handler.post(syncLoop)
            handler.post(locationLoop)
            handler.postDelayed(scanLoop, 5_000)
        }
        return START_STICKY
    }

    override fun onDestroy() {
        stopAdvertising()
        handler.removeCallbacksAndMessages(null)
        thread.quitSafely()
        super.onDestroy()
    }

    // ---- loops ----------------------------------------------------------------

    private val syncLoop = object : Runnable {
        override fun run() {
            try {
                sync()
            } finally {
                handler.postDelayed(this, SYNC_MS)
            }
        }
    }
    private val locationLoop = object : Runnable {
        override fun run() {
            try {
                reportLocation()
            } finally {
                handler.postDelayed(this, LOCATION_MS)
            }
        }
    }
    private val scanLoop = object : Runnable {
        override fun run() {
            try {
                scanAndReport()
            } finally {
                handler.postDelayed(this, SCAN_MS)
            }
        }
    }

    // ---- sync + commands ------------------------------------------------------

    private fun sync() {
        if (!cfg.enrolled) return
        val res = api.post("/api/v1/device/sync", JSONObject())
        val data = res.body?.optJSONObject("data") ?: return
        cfg.lost = data.optBoolean("lost", false)
        updateAdvertising()
        val commands = data.optJSONArray("commands") ?: JSONArray()
        for (i in 0 until commands.length()) {
            val cmd = commands.optJSONObject(i) ?: continue
            runCommand(cmd.optString("id"), cmd.optString("kind"), cmd.optString("message"))
        }
    }

    private fun runCommand(id: String, kind: String, message: String?) {
        if (id.isEmpty()) return
        var ok = true
        var detail: String? = null
        try {
            when (kind) {
                "report_location" -> reportLocation()
                "clear_lost" -> {
                    cfg.lost = false
                    updateAdvertising()
                }
                "lock" -> lockDevice()
                "wipe" -> {
                    ack(id, true, "wiping")
                    wipeDevice()
                    return // device is going away; ack already sent
                }
                "release" -> {
                    // Server revokes the token when this ack lands; then stand down.
                    ack(id, true, "released")
                    stopSelfAndDisenroll()
                    return
                }
                else -> {
                    ok = false
                    detail = "unknown command"
                }
            }
        } catch (e: Exception) {
            ok = false
            detail = e.message
            Log.w(TAG, "command $kind failed: ${e.message}")
        }
        ack(id, ok, detail)
    }

    private fun ack(id: String, ok: Boolean, detail: String?) {
        val body = JSONObject().put("command_id", id).put("ok", ok)
        if (detail != null) body.put("detail", detail)
        api.post("/api/v1/device/ack", body)
    }

    // ---- location -------------------------------------------------------------

    private fun reportLocation() {
        if (!cfg.enrolled) return
        getFreshLocation { loc, source ->
            if (loc == null) return@getFreshLocation
            val body = JSONObject()
                .put("lat", loc.latitude)
                .put("lng", loc.longitude)
                .put("accuracy_m", if (loc.hasAccuracy()) loc.accuracy.toDouble() else JSONObject.NULL)
                .put("source", source)
                .put("captured_at", Instant.now().toString())
            api.post("/api/v1/device/location", body)
        }
    }

    private fun getFreshLocation(cb: (Location?, String) -> Unit) {
        if (!hasPerm(Manifest.permission.ACCESS_FINE_LOCATION)) {
            cb(null, "gps"); return
        }
        val lm = getSystemService(Context.LOCATION_SERVICE) as LocationManager
        val provider = when {
            lm.isProviderEnabled(LocationManager.GPS_PROVIDER) -> LocationManager.GPS_PROVIDER
            lm.isProviderEnabled(LocationManager.NETWORK_PROVIDER) -> LocationManager.NETWORK_PROVIDER
            else -> null
        }
        val source = if (provider == LocationManager.NETWORK_PROVIDER) "network" else "gps"
        if (provider == null) {
            cb(lastKnown(lm), source); return
        }
        try {
            lm.getCurrentLocation(provider, null, executor) { loc ->
                cb(loc ?: lastKnown(lm), source)
            }
        } catch (e: SecurityException) {
            cb(null, source)
        }
    }

    private fun lastKnown(lm: LocationManager): Location? {
        if (!hasPerm(Manifest.permission.ACCESS_FINE_LOCATION)) return null
        return try {
            lm.getLastKnownLocation(LocationManager.GPS_PROVIDER)
                ?: lm.getLastKnownLocation(LocationManager.NETWORK_PROVIDER)
        } catch (e: SecurityException) {
            null
        }
    }

    // ---- scan (wifi + ble) + relay -------------------------------------------

    private fun scanAndReport() {
        if (!cfg.enrolled) return
        val wifi = collectWifi()
        collectBle { ble, beacons ->
            val body = JSONObject().put("wifi", wifi).put("ble", ble).put("captured_at", Instant.now().toString())
            api.post("/api/v1/device/scan", body)
            if (cfg.relayOptIn && beacons.length() > 0) {
                getFreshLocation { loc, _ ->
                    if (loc == null) return@getFreshLocation
                    val relay = JSONObject()
                        .put("beacons", beacons)
                        .put("lat", loc.latitude)
                        .put("lng", loc.longitude)
                        .put("accuracy_m", if (loc.hasAccuracy()) loc.accuracy.toDouble() else JSONObject.NULL)
                        .put("captured_at", Instant.now().toString())
                    api.post("/api/v1/device/relay", relay)
                }
            }
        }
    }

    private fun collectWifi(): JSONArray {
        val out = JSONArray()
        if (!hasPerm(Manifest.permission.ACCESS_FINE_LOCATION)) return out
        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        try {
            @Suppress("DEPRECATION")
            for (r in wm.scanResults) {
                out.put(
                    JSONObject()
                        .put("ssid", r.SSID ?: "")
                        .put("bssid_hash", sha256Hex(r.BSSID ?: ""))
                        .put("rssi", r.level),
                )
            }
        } catch (e: SecurityException) {
            Log.w(TAG, "wifi scan denied")
        }
        return out
    }

    private fun collectBle(done: (JSONArray, JSONArray) -> Unit) {
        val ble = JSONArray()
        val beacons = JSONArray()
        val scanner = bleAdapter()?.bluetoothLeScanner
        if (scanner == null || !hasPerm(bleScanPermission())) {
            done(ble, beacons); return
        }
        val seenBeacons = HashSet<String>()
        val callback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                val rssi = result.rssi
                val name = result.scanRecord?.deviceName
                ble.put(JSONObject().put("name", name ?: JSONObject.NULL).put("rssi", rssi))
                val data = result.scanRecord?.getServiceData(ParcelUuid.fromString(QwabiConfig.SERVICE_UUID))
                if (data != null && data.size >= BeaconToken.TOKEN_BYTES) {
                    val hex = BeaconToken.hex(data.copyOfRange(0, BeaconToken.TOKEN_BYTES))
                    if (seenBeacons.add(hex) && beacons.length() < 32) beacons.put(hex)
                }
            }
        }
        try {
            val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_POWER).build()
            scanner.startScan(null, settings, callback)
            handler.postDelayed({
                try {
                    scanner.stopScan(callback)
                } catch (_: Exception) {
                }
                done(ble, beacons)
            }, BLE_WINDOW_MS)
        } catch (e: SecurityException) {
            done(ble, beacons)
        }
    }

    // ---- beacon advertising (only while lost) --------------------------------

    private fun updateAdvertising() {
        if (cfg.lost) startOrRotateAdvertising() else stopAdvertising()
    }

    private fun startOrRotateAdvertising() {
        val bucket = BeaconToken.currentBucket()
        if (advertiseCallback != null && bucket == advertisedBucket) return
        stopAdvertising()
        val secretHex = cfg.beaconSecretHex
        if (secretHex.isEmpty()) return
        val adv = bleAdapter()?.bluetoothLeAdvertiser ?: return
        if (!hasPerm(bleAdvertisePermission())) return
        val token = BeaconToken.token(BeaconToken.fromHex(secretHex), bucket)
        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .setConnectable(false)
            .build()
        val data = AdvertiseData.Builder()
            .addServiceUuid(ParcelUuid.fromString(QwabiConfig.SERVICE_UUID))
            .addServiceData(ParcelUuid.fromString(QwabiConfig.SERVICE_UUID), token)
            .build()
        val cb = object : AdvertiseCallback() {
            override fun onStartFailure(errorCode: Int) {
                Log.w(TAG, "advertise failed: $errorCode")
            }
        }
        try {
            adv.startAdvertising(settings, data, cb)
            advertiser = adv
            advertiseCallback = cb
            advertisedBucket = bucket
        } catch (e: SecurityException) {
            Log.w(TAG, "advertise denied")
        }
    }

    private fun stopAdvertising() {
        val cb = advertiseCallback ?: return
        try {
            if (hasPerm(bleAdvertisePermission())) advertiser?.stopAdvertising(cb)
        } catch (_: Exception) {
        }
        advertiseCallback = null
        advertisedBucket = Long.MIN_VALUE
    }

    // ---- device actions -------------------------------------------------------

    private fun lockDevice() {
        if (dpm.isAdminActive(AdminReceiver.componentName(this))) dpm.lockNow()
    }

    private fun wipeDevice() {
        if (!dpm.isDeviceOwnerApp(packageName)) return
        if (Build.VERSION.SDK_INT >= 34) {
            dpm.wipeDevice(0)
        } else {
            @Suppress("DEPRECATION")
            dpm.wipeData(0)
        }
    }

    private fun stopSelfAndDisenroll() {
        cfg.clear()
        stopAdvertising()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    // ---- helpers --------------------------------------------------------------

    private fun bleAdapter(): BluetoothAdapter? =
        (getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    private fun bleScanPermission(): String =
        if (Build.VERSION.SDK_INT >= 31) Manifest.permission.BLUETOOTH_SCAN else Manifest.permission.ACCESS_FINE_LOCATION

    private fun bleAdvertisePermission(): String =
        if (Build.VERSION.SDK_INT >= 31) Manifest.permission.BLUETOOTH_ADVERTISE else Manifest.permission.BLUETOOTH_ADMIN

    private fun hasPerm(perm: String): Boolean =
        ContextCompat.checkSelfPermission(this, perm) == PackageManager.PERMISSION_GRANTED

    private fun sha256Hex(s: String): String {
        val d = MessageDigest.getInstance("SHA-256").digest(s.lowercase().toByteArray(Charsets.UTF_8))
        return BeaconToken.hex(d)
    }

    private fun startForegroundNotice() {
        val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= 26 && mgr.getNotificationChannel(CHANNEL) == null) {
            mgr.createNotificationChannel(
                NotificationChannel(CHANNEL, "Theft protection", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Shows while Qwabi Track is protecting this phone."
                },
            )
        }
        val notif: Notification = NotificationCompat.Builder(this, CHANNEL)
            .setContentTitle("Qwabi Track is protecting this phone")
            .setContentText("Sharing location with the owner for recovery.")
            .setSmallIcon(android.R.drawable.ic_menu_mylocation)
            .setOngoing(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .build()
        val type = if (Build.VERSION.SDK_INT >= 30) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION or ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
        } else {
            0
        }
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIF_ID, notif, type)
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    companion object {
        private const val TAG = "QwabiService"
        private const val CHANNEL = "qwabi_protection"
        private const val NOTIF_ID = 4201
        private const val SYNC_MS = 60_000L
        private const val LOCATION_MS = 60_000L
        private const val SCAN_MS = 180_000L
        private const val BLE_WINDOW_MS = 6_000L
        const val ACTION_REPORT_NOW = "com.qwabi.track.REPORT_NOW"

        fun start(context: Context, reportNow: Boolean = false) {
            val intent = Intent(context, ProtectionService::class.java)
            if (reportNow) intent.action = ACTION_REPORT_NOW
            ContextCompat.startForegroundService(context, intent)
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, ProtectionService::class.java))
        }
    }
}
