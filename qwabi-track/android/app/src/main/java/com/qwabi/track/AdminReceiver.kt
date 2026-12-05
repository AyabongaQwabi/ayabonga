package com.qwabi.track

import android.app.admin.DeviceAdminReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.util.Log

/**
 * Device Owner admin component. Provisioned either with
 *   adb shell dpm set-device-owner com.qwabi.track/.AdminReceiver
 * on a fresh/reset device, or via QR provisioning at the welcome screen.
 */
class AdminReceiver : DeviceAdminReceiver() {
    override fun onEnabled(context: Context, intent: Intent) {
        Log.i(TAG, "Device admin enabled")
    }

    override fun onDisableRequested(context: Context, intent: Intent): CharSequence {
        return "Disabling Qwabi Track removes theft protection from this phone."
    }

    companion object {
        private const val TAG = "QwabiAdmin"
        fun componentName(context: Context): ComponentName =
            ComponentName(context.applicationContext, AdminReceiver::class.java)
    }
}
