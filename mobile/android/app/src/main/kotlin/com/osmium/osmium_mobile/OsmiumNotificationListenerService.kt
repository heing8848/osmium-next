package com.osmium.osmium_mobile

import android.app.Notification
import android.content.ComponentName
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.os.Build
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Base64
import android.util.LruCache
import java.io.ByteArrayOutputStream
import java.util.ArrayDeque

class OsmiumNotificationListenerService : NotificationListenerService() {
    companion object {
        private const val MAX_BUFFERED = 24
        private val bufferLock = Any()
        private val pendingBuffer = ArrayDeque<Map<String, Any>>()
        private val iconCache = LruCache<String, String>(64)

        private val IGNORED_PACKAGES = setOf(
            "android",
            "com.android.systemui",
            "com.android.providers.downloads",
            "com.android.vending",
            "com.google.android.gms",
            "com.thtbee.nectarlink"
        )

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
        // Wake the persistent headless FlutterEngine if Android bound this listener in background
        OsmiumApplication.ensureFlutterEngineAsync(applicationContext)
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
        if (IGNORED_PACKAGES.contains(pkg)) return

        val notification = sbn.notification ?: return
        val flags = notification.flags
        // Skip ongoing foreground-service bars, group summaries, and local-only system alerts.
        if ((flags and Notification.FLAG_ONGOING_EVENT) != 0) return
        if ((flags and Notification.FLAG_GROUP_SUMMARY) != 0) return
        if ((flags and Notification.FLAG_LOCAL_ONLY) != 0) return

        val extras = notification.extras ?: return
        var title = (extras.getCharSequence(Notification.EXTRA_TITLE_BIG)
            ?: extras.getCharSequence(Notification.EXTRA_TITLE))?.toString()?.trim() ?: ""
        var text = extractRichNotificationBody(extras)

        if (title.isEmpty() && text.isEmpty()) return

        val appName = try {
            val ai = packageManager.getApplicationInfo(pkg, 0)
            packageManager.getApplicationLabel(ai)?.toString()?.trim() ?: pkg
        } catch (_: PackageManager.NameNotFoundException) {
            pkg
        } catch (_: Exception) {
            pkg
        }

        // Ensure headless FlutterEngine and foreground notification-sync service stay alive
        // even after remote desktop sessions close or MainActivity is swiped away.
        if (onNotificationPostedCallback == null) {
            OsmiumApplication.ensureFlutterEngineAsync(applicationContext)
        }
        if (!NotificationSyncService.isRunning &&
            OsmiumNotificationBridge.isNotificationSyncKeepAlivePreferred(applicationContext)
        ) {
            OsmiumNotificationBridge.setNotificationSyncKeepAlive(applicationContext, true)
        }

        val iconData = resolveAppIconDataUri(pkg)
        val payload = hashMapOf<String, Any>(
            "pkg" to pkg,
            "appName" to appName,
            "title" to title,
            "body" to text,
            "ts" to sbn.postTime,
            "iconData" to iconData
        )
        enqueueOrDispatch(payload)
    }

    private fun resolveAppIconDataUri(pkg: String): String {
        iconCache.get(pkg)?.let { return it }
        val encoded = try {
            val drawable = packageManager.getApplicationIcon(pkg)
            drawableToDataUri(drawable, 40)
        } catch (_: Exception) {
            ""
        }
        iconCache.put(pkg, encoded)
        return encoded
    }

    private fun drawableToDataUri(drawable: Drawable, sizePx: Int): String {
        return try {
            val bmp = if (drawable is BitmapDrawable && drawable.bitmap != null) {
                Bitmap.createScaledBitmap(drawable.bitmap, sizePx, sizePx, true)
            } else {
                val out = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
                val canvas = Canvas(out)
                drawable.setBounds(0, 0, sizePx, sizePx)
                drawable.draw(canvas)
                out
            }
            val baos = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.PNG, 90, baos)
            val bytes = baos.toByteArray()
            if (bytes.isEmpty() || bytes.size > 14_000) "" else
                "data:image/png;base64," + Base64.encodeToString(bytes, Base64.NO_WRAP)
        } catch (_: Exception) {
            ""
        }
    }

    private fun extractRichNotificationBody(extras: Bundle): String {
        // 1. MessagingStyle (WeChat, QQ, Telegram, WhatsApp, SMS, Lark, Slack)
        try {
            @Suppress("DEPRECATION")
            val rawMsgs = extras.getParcelableArray(Notification.EXTRA_MESSAGES)
            if (rawMsgs != null && rawMsgs.isNotEmpty()) {
                val lastBundle = rawMsgs.lastOrNull() as? Bundle
                if (lastBundle != null) {
                    val msgText = lastBundle.getCharSequence("text")?.toString()?.trim() ?: ""
                    val sender = lastBundle.getCharSequence("sender")?.toString()?.trim() ?: ""
                    if (msgText.isNotEmpty()) {
                        return if (sender.isNotEmpty() && !msgText.startsWith(sender)) {
                            "$sender: $msgText"
                        } else {
                            msgText
                        }
                    }
                }
            }
        } catch (_: Exception) {
        }

        // 2. BigText / standard Text
        val direct = (extras.getCharSequence(Notification.EXTRA_BIG_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_TEXT))?.toString()?.trim()
        if (!direct.isNullOrEmpty()) return direct

        // 3. InboxStyle (multiple stacked lines)
        try {
            val lines = extras.getCharSequenceArray(Notification.EXTRA_TEXT_LINES)
            if (lines != null && lines.isNotEmpty()) {
                val joined = lines
                    .mapNotNull { it?.toString()?.trim() }
                    .filter { it.isNotEmpty() }
                    .takeLast(3)
                    .joinToString("\n")
                if (joined.isNotEmpty()) return joined
            }
        } catch (_: Exception) {
        }

        // 4. Summary / sub text fallback
        return (extras.getCharSequence(Notification.EXTRA_SUMMARY_TEXT)
            ?: extras.getCharSequence(Notification.EXTRA_SUB_TEXT))?.toString()?.trim() ?: ""
    }
}
