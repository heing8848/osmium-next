package com.osmium.osmium_mobile

import android.app.Notification
import android.content.pm.PackageManager
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification

class OsmiumNotificationListenerService : NotificationListenerService() {
    companion object {
        @Volatile
        var onNotificationPostedCallback: ((Map<String, Any>) -> Unit)? = null
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        val pkg = sbn.packageName ?: return
        // Ignore Osmium's own notifications (including mirrored ones) to prevent echo loops.
        if (pkg == applicationContext.packageName) return
        val notification = sbn.notification ?: return
        val flags = notification.flags
        // Skip ongoing foreground-service bars & group summary headers.
        if ((flags and Notification.FLAG_ONGOING_EVENT) != 0) return
        if ((flags and Notification.FLAG_GROUP_SUMMARY) != 0) return

        val extras = notification.extras ?: return
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()?.trim() ?: ""
        val text = (extras.getCharSequence(Notification.EXTRA_BIG_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_TEXT))?.toString()?.trim() ?: ""
        if (title.isEmpty() && text.isEmpty()) return

        val appName = try {
            val ai = packageManager.getApplicationInfo(pkg, 0)
            packageManager.getApplicationLabel(ai)?.toString()?.trim() ?: pkg
        } catch (_: PackageManager.NameNotFoundException) {
            pkg
        } catch (_: Exception) {
            pkg
        }

        val payload = hashMapOf<String, Any>(
            "pkg" to pkg,
            "appName" to appName,
            "title" to title,
            "body" to text,
            "ts" to sbn.postTime
        )
        onNotificationPostedCallback?.invoke(payload)
    }
}
