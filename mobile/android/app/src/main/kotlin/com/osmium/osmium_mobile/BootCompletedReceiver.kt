package com.osmium.osmium_mobile

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import org.json.JSONObject

/**
 * Restores Osmium's lightweight background notification sync service automatically
 * after device reboot or app update when cross-device notification mirroring is enabled.
 */
class BootCompletedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED && action != Intent.ACTION_MY_PACKAGE_REPLACED) {
            return
        }
        if (!isNotificationMirroringEnabledInPrefs(context)) return
        try {
            OsmiumNotificationBridge.setNotificationSyncKeepAlive(context.applicationContext, true)
        } catch (_: Exception) {
        }
    }

    private fun isNotificationMirroringEnabledInPrefs(context: Context): Boolean {
        return try {
            val prefs = context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)
            val raw = prefs.getString("flutter.osmium_settings_v1", null) ?: return true
            val json = JSONObject(raw)
            val schema = json.optInt("settingsSchemaVersion", 1)
            if (schema < 4) return true
            json.optBoolean("enableNotificationMirroring", true)
        } catch (_: Exception) {
            true
        }
    }
}
