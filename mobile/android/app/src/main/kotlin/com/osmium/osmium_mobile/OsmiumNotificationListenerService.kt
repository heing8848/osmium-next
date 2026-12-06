package com.osmium.osmium_mobile

import android.app.Notification
import android.content.ComponentName
import android.content.pm.PackageManager
import android.os.Build
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import java.util.ArrayDeque

class OsmiumNotificationListenerService : NotificationListenerService() {
    companion object {
        private const val MAX_BUFFERED = 16
        private val bufferLock = Any()
        private val pendingBuffer = ArrayDeque<Map<String, Any>>()

        @Volatile
        var isConnected: Boolean = false
            private set

        @Volatile
        var onNotificationPostedCallback: ((Map<String, Any>) -> Unit)? = null

        fun enqueueOrDispatch(payload: Map<String, Any>) {
            val cb = onNotificationPostedCallback
            if (cb != null) {
                cb.invoke(payload)
                return
            }
            synchronized(bufferLock) {
                while (pendingBuffer.size >= MAX_BUFFERED) {
                    pendingBuffer.removeFirst()
                }
                pendingBuffer.addLast(payload)
            }
        }

        fun drainPendingNotifications(): List<Map<String, Any>> {
            synchronized(bufferLock) {
                if (pendingBuffer.isEmpty()) return emptyList()
                val out = ArrayList<Map<String, Any>>(pendingBuffer.size)
                while (pendingBuffer.isNotEmpty()) {
                    out.add(pendingBuffer.removeFirst())
                }
                return out
            }
        }
    }

    override fun onListenerConnected() {
        super.onListenerConnected()
        isConnected = true
    }

    override fun onListenerDisconnected() {
        isConnected = false
        super.onListenerDisconnected()
        // Mirror NectarLink's auto-rebind pattern so MIUI/HyperOS/ColorOS/OneUI reconnect promptly.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            try {
                requestRebind(ComponentName(this, OsmiumNotificationListenerService::class.java))
            } catch (_: Exception) {
            }
        }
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
        val title = (extras.getCharSequence(Notification.EXTRA_TITLE_BIG)
            ?: extras.getCharSequence(Notification.EXTRA_TITLE))?.toString()?.trim() ?: ""
        val text = (extras.getCharSequence(Notification.EXTRA_BIG_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_SUMMARY_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_SUB_TEXT))?.toString()?.trim() ?: ""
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
        enqueueOrDispatch(payload)
    }
}
