package com.osmium.osmium_mobile

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.widget.Toast

class NotificationActionReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_COPY_OTP = "com.osmium.osmium_mobile.ACTION_COPY_OTP"
        const val EXTRA_OTP = "extra_otp"
        const val EXTRA_NOTIF_ID = "extra_notif_id"
    }

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != ACTION_COPY_OTP) return
        val otp = intent.getStringExtra(EXTRA_OTP)?.trim() ?: return
        if (otp.isEmpty()) return

        try {
            val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            cm?.setPrimaryClip(ClipData.newPlainText("Osmium OTP", otp))
            Toast.makeText(context, "已复制验证码：$otp", Toast.LENGTH_SHORT).show()
            val notifId = intent.getIntExtra(EXTRA_NOTIF_ID, -1)
            if (notifId > 0) {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                nm?.cancel(notifId)
            }
        } catch (_: Exception) {
        }
    }
}
