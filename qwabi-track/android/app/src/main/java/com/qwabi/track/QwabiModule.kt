package com.qwabi.track

import android.app.admin.DevicePolicyManager
import android.app.admin.FactoryResetProtectionPolicy
import android.content.Context
import android.os.Build
import com.facebook.react.bridge.Arguments
import com.facebook.react.bridge.Promise
import com.facebook.react.bridge.ReactApplicationContext
import com.facebook.react.bridge.ReactContextBaseJavaModule
import com.facebook.react.bridge.ReactMethod
import com.facebook.react.bridge.ReadableArray
import com.facebook.react.bridge.ReadableMap

/**
 * Bridge the JS layer uses to drive the system-level pieces React Native can't
 * reach: Device Owner state, FRP, self-granted runtime permissions, lock/wipe,
 * and starting/stopping the protection service. Telemetry itself runs natively
 * in ProtectionService, so it survives with no JS alive.
 */
class QwabiModule(private val reactContext: ReactApplicationContext) :
    ReactContextBaseJavaModule(reactContext) {

    private val dpm get() = reactContext.getSystemService(Context.DEVICE_POLICY_SERVICE) as DevicePolicyManager
    private val admin get() = AdminReceiver.componentName(reactContext)
    private val cfg get() = QwabiConfig(reactContext)

    override fun getName() = "QwabiTrack"

    @ReactMethod
    fun isDeviceOwner(promise: Promise) {
        promise.resolve(dpm.isDeviceOwnerApp(reactContext.packageName))
    }

    @ReactMethod
    fun getOwnerState(promise: Promise) {
        val c = cfg
        val map = Arguments.createMap().apply {
            putBoolean("deviceOwner", dpm.isDeviceOwnerApp(reactContext.packageName))
            putBoolean("adminActive", dpm.isAdminActive(admin))
            putBoolean("enrolled", c.enrolled)
            putString("deviceId", c.deviceId)
            putBoolean("lost", c.lost)
            putBoolean("relayOptIn", c.relayOptIn)
            putBoolean("mapOptIn", c.mapOptIn)
        }
        promise.resolve(map)
    }

    @ReactMethod
    fun setEndpoints(opts: ReadableMap, promise: Promise) {
        val c = cfg
        if (opts.hasKey("baseUrl")) c.baseUrl = opts.getString("baseUrl") ?: ""
        if (opts.hasKey("appKey")) c.appKey = opts.getString("appKey") ?: ""
        promise.resolve(true)
    }

    @ReactMethod
    fun saveEnrollment(opts: ReadableMap, promise: Promise) {
        val c = cfg
        c.deviceId = opts.getString("deviceId") ?: ""
        c.deviceToken = opts.getString("deviceToken") ?: ""
        c.beaconSecretHex = opts.getString("beaconSecret") ?: ""
        c.relayOptIn = opts.hasKey("relayOptIn") && opts.getBoolean("relayOptIn")
        c.mapOptIn = opts.hasKey("mapOptIn") && opts.getBoolean("mapOptIn")
        promise.resolve(c.enrolled)
    }

    /** Device Owner self-grants the runtime permissions the service needs. */
    @ReactMethod
    fun grantRuntimePermissions(promise: Promise) {
        if (!dpm.isDeviceOwnerApp(reactContext.packageName)) {
            promise.resolve(false); return
        }
        val pkg = reactContext.packageName
        val perms = mutableListOf(
            "android.permission.ACCESS_FINE_LOCATION",
            "android.permission.ACCESS_COARSE_LOCATION",
            "android.permission.ACCESS_BACKGROUND_LOCATION",
        )
        if (Build.VERSION.SDK_INT >= 31) {
            perms += listOf(
                "android.permission.BLUETOOTH_SCAN",
                "android.permission.BLUETOOTH_ADVERTISE",
                "android.permission.BLUETOOTH_CONNECT",
            )
        }
        if (Build.VERSION.SDK_INT >= 33) {
            perms += listOf(
                "android.permission.POST_NOTIFICATIONS",
                "android.permission.NEARBY_WIFI_DEVICES",
            )
        }
        val canSensors = Build.VERSION.SDK_INT < 31 || dpm.canAdminGrantSensorsPermissions()
        for (p in perms) {
            val isSensor = p.contains("LOCATION")
            if (isSensor && !canSensors) continue
            try {
                dpm.setPermissionGrantState(admin, pkg, p, DevicePolicyManager.PERMISSION_GRANT_STATE_GRANTED)
            } catch (_: Exception) {
            }
        }
        promise.resolve(canSensors)
    }

    /**
     * Enable Factory Reset Protection bound to the given account identifiers.
     * The accounts are interpreted by the device's FRP agent (on Google devices,
     * obfuscated Google account ids), so the exact value is OEM-specific; pass an
     * empty list to enable FRP without re-binding accounts.
     */
    @ReactMethod
    fun applyFactoryResetProtection(accounts: ReadableArray, promise: Promise) {
        if (!dpm.isDeviceOwnerApp(reactContext.packageName)) {
            promise.reject("not_device_owner", "App is not Device Owner")
            return
        }
        val list = ArrayList<String>()
        for (i in 0 until accounts.size()) accounts.getString(i)?.let { list.add(it) }
        try {
            val builder = FactoryResetProtectionPolicy.Builder().setFactoryResetProtectionEnabled(true)
            if (list.isNotEmpty()) builder.setFactoryResetProtectionAccounts(list)
            dpm.setFactoryResetProtectionPolicy(admin, builder.build())
            promise.resolve(true)
        } catch (e: Exception) {
            promise.reject("frp_failed", e.message, e)
        }
    }

    @ReactMethod
    fun startProtection(promise: Promise) {
        ProtectionService.start(reactContext, reportNow = true)
        promise.resolve(true)
    }

    @ReactMethod
    fun stopProtection(promise: Promise) {
        ProtectionService.stop(reactContext)
        promise.resolve(true)
    }

    @ReactMethod
    fun reportNow(promise: Promise) {
        ProtectionService.start(reactContext, reportNow = true)
        promise.resolve(true)
    }

    @ReactMethod
    fun remoteLock(promise: Promise) {
        if (dpm.isAdminActive(admin)) {
            dpm.lockNow()
            promise.resolve(true)
        } else {
            promise.reject("no_admin", "Device admin not active")
        }
    }

    @ReactMethod
    fun remoteWipe(promise: Promise) {
        if (!dpm.isDeviceOwnerApp(reactContext.packageName)) {
            promise.reject("not_device_owner", "App is not Device Owner")
            return
        }
        try {
            if (Build.VERSION.SDK_INT >= 34) dpm.wipeDevice(0) else @Suppress("DEPRECATION") dpm.wipeData(0)
            promise.resolve(true)
        } catch (e: Exception) {
            promise.reject("wipe_failed", e.message, e)
        }
    }
}
