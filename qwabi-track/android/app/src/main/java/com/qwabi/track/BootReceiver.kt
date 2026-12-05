package com.qwabi.track

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Restarts protection after reboot or app update. A Device Owner app is exempt
 * from the background foreground-service start restrictions, so starting the
 * location/connectedDevice service from here is allowed.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_LOCKED_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED -> {
                if (QwabiConfig(context).enrolled) {
                    ProtectionService.start(context)
                }
            }
        }
    }
}
