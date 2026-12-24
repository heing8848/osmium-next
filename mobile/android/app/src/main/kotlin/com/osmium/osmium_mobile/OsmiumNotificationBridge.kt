package com.osmium.osmium_mobile

import android.Manifest
import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkRequest
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.service.notification.NotificationListenerService
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicInteger

/**
 * Application-scoped bridge attached once to Osmium's cached persistent FlutterEngine.
 * Keeps bidirectional notification capture, mirrored toast display, foreground keep-alive,
 * battery-optimization checks, and network-change notifications working 24/7 even when
 * MainActivity is backgrounded or swiped away from Recents.
 */
object OsmiumNotificationBridge {
    const val MIRROR_NOTIF_CHANNEL_ID = "osmium_mirrored_notifications"
    const val SESSION_STATUS_CHANNEL_ID = "osmium_session_status"
    const val SESSION_STATUS_NOTIF_ID = 47992
    const val EXTRA_OPEN_TAB = "osmium_open_tab"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val mirrorNotifIdGen = AtomicInteger(5200)

    @Volatile
    private var attachedEngine: FlutterEngine? = null

    @Volatile
    private var notificationSink: EventChannel.EventSink? = null

    @Volatile
    private var networkSink: EventChannel.EventSink? = null

    @Volatile
    private var lifecycleSink: EventChannel.EventSink? = null

    private var appConnectivityManager: ConnectivityManager? = null
    @Volatile
    private var appNetworkCallbackRegistered = false
    private var initialNetworkEventSkipped = false
    private val pendingAppNetworkEmit = Runnable {
        emitNetworkChanged("network_changed")
    }
    private val appNetworkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = scheduleAppNetworkChanged()
        override fun onLost(network: Network) = scheduleAppNetworkChanged()
        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) =
            scheduleAppNetworkChanged()
    }

    private fun scheduleAppNetworkChanged() {
        if (!initialNetworkEventSkipped) {
            initialNetworkEventSkipped = true
            return
        }
        mainHandler.removeCallbacks(pendingAppNetworkEmit)
        mainHandler.postDelayed(pendingAppNetworkEmit, 500L)
    }

    private fun ensureAppNetworkCallback(ctx: Context) {
        if (appNetworkCallbackRegistered) return
        try {
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            appConnectivityManager = cm
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                cm.registerDefaultNetworkCallback(appNetworkCallback)
            } else {
                cm.registerNetworkCallback(NetworkRequest.Builder().build(), appNetworkCallback)
            }
            appNetworkCallbackRegistered = true
        } catch (_: Exception) {
        }
    }

    fun ensureMirroredChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            val ch = NotificationChannel(
                MIRROR_NOTIF_CHANNEL_ID,
                "跨设备通知同步",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "来自其他 Osmium 设备的通知、快捷消息与 AI Agent 提醒"
                enableVibration(true)
                setShowBadge(true)
            }
            nm.createNotificationChannel(ch)
        } catch (_: Exception) {
        }
    }

    fun attachToEngine(appContext: Context, engine: FlutterEngine) {
        if (attachedEngine === engine) return
        attachedEngine = engine
        val ctx = appContext.applicationContext
        ensureMirroredChannel(ctx)
        ensureAppNetworkCallback(ctx)

        EventChannel(
            engine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/notifications"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                notificationSink = events
                OsmiumNotificationListenerService.onNotificationPostedCallback = { payload ->
                    mainHandler.post {
                        try {
                            notificationSink?.success(payload)
                        } catch (_: Exception) {
                        }
                    }
                }
                if (events != null) {
                    val buffered = OsmiumNotificationListenerService.drainPendingNotifications()
                    if (buffered.isNotEmpty()) {
                        mainHandler.post {
                            for (item in buffered) {
                                try {
                                    notificationSink?.success(item)
                                } catch (_: Exception) {
                                }
                            }
                        }
                    }
                }
            }

            override fun onCancel(arguments: Any?) {
                notificationSink = null
                OsmiumNotificationListenerService.onNotificationPostedCallback = null
            }
        })

        EventChannel(
            engine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/network_events"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                networkSink = events
            }

            override fun onCancel(arguments: Any?) {
                networkSink = null
            }
        })

        EventChannel(
            engine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/lifecycle_events"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                lifecycleSink = events
            }

            override fun onCancel(arguments: Any?) {
                lifecycleSink = null
            }
        })

        MethodChannel(
            engine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/background_notifications"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "showMirroredNotification" -> {
                    val title = call.argument<String>("title")?.trim() ?: ""
                    val body = call.argument<String>("body")?.trim() ?: ""
                    val appName = call.argument<String>("appName")?.trim() ?: ""
                    val fromDevice = call.argument<String>("fromDevice")?.trim() ?: ""
                    result.success(showMirroredNotification(ctx, title, body, appName, fromDevice))
                }
                "isPostNotificationsGranted" -> {
                    result.success(isPostNotificationsGranted(ctx))
                }
                "openAppNotificationSettings" -> {
                    result.success(openAppNotificationSettings(ctx))
                }
                "setNotificationSyncKeepAlive" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    result.success(setNotificationSyncKeepAlive(ctx, enabled))
                }
                "isNotificationListenerEnabled" -> {
                    result.success(isNotificationListenerEnabled(ctx))
                }
                "isNotificationListenerConnected" -> {
                    result.success(OsmiumNotificationListenerService.isConnected)
                }
                "openNotificationListenerSettings" -> {
                    result.success(openNotificationListenerSettings(ctx))
                }
                "isIgnoringBatteryOptimizations" -> {
                    result.success(isIgnoringBatteryOptimizations(ctx))
                }
                "requestIgnoreBatteryOptimizations" -> {
                    result.success(requestIgnoreBatteryOptimizations(ctx))
                }
                "showSessionStatusNotification" -> {
                    val title = call.argument<String>("title")?.trim() ?: ""
                    val body = call.argument<String>("body")?.trim() ?: ""
                    val ongoing = call.argument<Boolean>("ongoing") ?: false
                    result.success(showSessionStatusNotification(ctx, title, body, ongoing))
                }
                "cancelSessionStatusNotification" -> {
                    result.success(cancelSessionStatusNotification(ctx))
                }
                else -> result.notImplemented()
            }
        }
    }

    fun emitNetworkChanged(reason: String = "network_changed") {
        mainHandler.post {
            try {
                networkSink?.success(reason)
            } catch (_: Exception) {
            }
        }
    }

    fun emitLifecycleEvent(event: String) {
        mainHandler.post {
            try {
                lifecycleSink?.success(event)
            } catch (_: Exception) {
            }
        }
    }

    fun showSessionStatusNotification(
        context: Context,
        title: String,
        body: String,
        ongoing: Boolean
    ): Boolean {
        return try {
            if (!isPostNotificationsGranted(context)) return false
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val ch = NotificationChannel(
                    SESSION_STATUS_CHANNEL_ID,
                    "远程连接状态",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "后台连接倒计时与断开提醒"
                    setSound(null, null)
                    enableVibration(false)
                }
                nm.createNotificationChannel(ch)
            }
            val openIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_NEW_TASK
            }
            val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            val pi = PendingIntent.getActivity(context, SESSION_STATUS_NOTIF_ID, openIntent, piFlags)
            val notif = NotificationCompat.Builder(context, SESSION_STATUS_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_osmium_notify)
                .setContentTitle(title.ifEmpty { "Osmium Next" })
                .setContentText(body)
                .setOngoing(ongoing)
                .setAutoCancel(!ongoing)
                .setSilent(true)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setContentIntent(pi)
                .build()
            nm.notify(SESSION_STATUS_NOTIF_ID, notif)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun cancelSessionStatusNotification(context: Context): Boolean {
        return try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return false
            nm.cancel(SESSION_STATUS_NOTIF_ID)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun isPostNotificationsGranted(context: Context): Boolean {
        val runtimeOk = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        if (!runtimeOk) return false
        if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) return false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            try {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                val ch = nm?.getNotificationChannel(MIRROR_NOTIF_CHANNEL_ID)
                if (ch != null && ch.importance == NotificationManager.IMPORTANCE_NONE) {
                    return false
                }
            } catch (_: Exception) {
            }
        }
        return true
    }

    fun openAppNotificationSettings(context: Context): Boolean {
        return try {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                }
            } else {
                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                    data = Uri.parse("package:${context.packageName}")
                }
            }
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun openNotificationListenerSettings(context: Context): Boolean {
        return try {
            val intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun isNotificationListenerEnabled(context: Context): Boolean {
        val enabledInSettings = try {
            val enabled = Settings.Secure.getString(
                context.contentResolver,
                "enabled_notification_listeners"
            ) ?: return false
            enabled.contains(context.packageName)
        } catch (_: Exception) {
            false
        }
        if (enabledInSettings && !OsmiumNotificationListenerService.isConnected &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.N
        ) {
            try {
                NotificationListenerService.requestRebind(
                    ComponentName(context, OsmiumNotificationListenerService::class.java)
                )
            } catch (_: Exception) {
            }
        }
        return enabledInSettings
    }

    fun isIgnoringBatteryOptimizations(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return try {
            val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return false
            pm.isIgnoringBatteryOptimizations(context.packageName)
        } catch (_: Exception) {
            false
        }
    }

    @SuppressLint("BatteryLife")
    fun requestIgnoreBatteryOptimizations(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        if (isIgnoringBatteryOptimizations(context)) return true
        return try {
            val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                data = Uri.parse("package:${context.packageName}")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            try {
                val fallback = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(fallback)
                true
            } catch (_: Exception) {
                false
            }
        }
    }

    private const val PREFS_NAME = "osmium_notify_bridge_prefs"
    private const val KEY_KEEP_ALIVE_ENABLED = "keep_alive_enabled"

    fun isNotificationSyncKeepAlivePreferred(context: Context): Boolean {
        return try {
            val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            prefs.getBoolean(KEY_KEEP_ALIVE_ENABLED, true)
        } catch (_: Exception) {
            true
        }
    }

    fun setNotificationSyncKeepAlive(context: Context, enabled: Boolean): Boolean {
        try {
            context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_KEEP_ALIVE_ENABLED, enabled)
                .apply()
        } catch (_: Exception) {
        }
        return try {
            val intent = Intent(context, NotificationSyncService::class.java).apply {
                action = if (enabled) NotificationSyncService.ACTION_START else NotificationSyncService.ACTION_STOP
            }
            if (enabled) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } else if (NotificationSyncService.isRunning) {
                context.startService(intent)
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    fun showMirroredNotification(
        context: Context,
        title: String,
        body: String,
        appName: String,
        fromDevice: String
    ): Boolean {
        return try {
            if (!isPostNotificationsGranted(context)) {
                return false
            }
            ensureMirroredChannel(context)
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val notifId = mirrorNotifIdGen.incrementAndGet()
            val openIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_NEW_TASK
                putExtra(EXTRA_OPEN_TAB, "notifications")
            }
            val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
            val pendingIntent = PendingIntent.getActivity(context, notifId, openIntent, piFlags)
            val prefix = buildString {
                if (fromDevice.isNotEmpty()) append("[").append(fromDevice).append("]")
                if (appName.isNotEmpty() && !title.contains(appName, ignoreCase = true)) {
                    if (isNotEmpty()) append(" ")
                    append(appName)
                }
            }
            val displayTitle = when {
                prefix.isNotEmpty() && title.isNotEmpty() -> "$prefix · $title"
                title.isNotEmpty() -> title
                prefix.isNotEmpty() -> prefix
                else -> "Osmium 跨设备通知"
            }
            val displayBody = body.ifEmpty { displayTitle }
            val builder = NotificationCompat.Builder(context, MIRROR_NOTIF_CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_osmium_notify)
                .setContentTitle(displayTitle)
                .setContentText(displayBody)
                .setStyle(NotificationCompat.BigTextStyle().bigText(displayBody))
                .setAutoCancel(true)
                .setCategory(NotificationCompat.CATEGORY_MESSAGE)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setDefaults(NotificationCompat.DEFAULT_ALL)
                .setContentIntent(pendingIntent)

            val otp = extractOtpCode(title, body)
            if (!otp.isNullOrEmpty()) {
                val copyIntent = Intent(context, NotificationActionReceiver::class.java).apply {
                    action = NotificationActionReceiver.ACTION_COPY_OTP
                    putExtra(NotificationActionReceiver.EXTRA_OTP, otp)
                    putExtra(NotificationActionReceiver.EXTRA_NOTIF_ID, notifId)
                }
                val copyPi = PendingIntent.getBroadcast(context, notifId + 10000, copyIntent, piFlags)
                builder.addAction(0, "复制验证码 $otp", copyPi)
            }

            nm.notify(notifId, builder.build())
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun extractOtpCode(title: String, body: String): String? {
        val combined = "$title\n$body"
        val lower = combined.lowercase()
        val keywords = listOf(
            "验证码", "校验码", "动态码", "确认码", "安全码", "认证码", "口令",
            "code", "otp", "pin", "passcode", "verification", "verify"
        )
        if (keywords.none { lower.contains(it) }) return null
        val specific = Regex(
            "(?:验证码|校验码|动态码|确认码|安全码|认证码|code|otp|pin|passcode)[\\s:：是为]*([0-9]{4,8})",
            RegexOption.IGNORE_CASE
        )
        specific.find(combined)?.groupValues?.getOrNull(1)?.let { return it }
        val generic = Regex("(?<!\\d)([0-9]{4,8})(?!\\d)")
        return generic.find(combined)?.groupValues?.getOrNull(1)
    }
}
