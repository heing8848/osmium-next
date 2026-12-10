package com.osmium.osmium_mobile

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import androidx.core.app.NotificationCompat

/**
 * Always-on foreground service (`remoteMessaging` — no 6-hour limit on Android 15/16)
 * that keeps Osmium's cached FlutterEngine, TCP/UDP 47991 listener, signaling WebSocket,
 * and NotificationListenerService alive in the background even when MainActivity is closed
 * or swiped away from Recents.
 */
class NotificationSyncService : Service() {
    companion object {
        init {
            try {
                System.loadLibrary("osmium_mobile_engine")
            } catch (_: Throwable) {
            }
        }

        @JvmStatic
        external fun nativeEmergencyDisconnectAll()

        const val ACTION_START = "com.osmium.osmium_mobile.NOTIFY_SYNC_START"
        const val ACTION_STOP = "com.osmium.osmium_mobile.NOTIFY_SYNC_STOP"
        private const val CHANNEL_ID = "osmium_notify_sync_service"
        private const val NOTIFICATION_ID = 47991

        @Volatile
        var isRunning: Boolean = false
            private set
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var multicastLock: WifiManager.MulticastLock? = null
    private var connectivityManager: ConnectivityManager? = null
    private var networkCallbackRegistered = false
    private val pendingNetworkEmit = Runnable {
        OsmiumNotificationBridge.emitNetworkChanged("network_changed")
    }

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = scheduleNetworkRefresh()
        override fun onLost(network: Network) = scheduleNetworkRefresh()
        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) =
            scheduleNetworkRefresh()
    }

    private fun scheduleNetworkRefresh() {
        mainHandler.removeCallbacks(pendingNetworkEmit)
        mainHandler.postDelayed(pendingNetworkEmit, 800L)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            isRunning = false
            releaseBackgroundResources()
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                    stopForeground(STOP_FOREGROUND_REMOVE)
                } else {
                    @Suppress("DEPRECATION")
                    stopForeground(true)
                }
            } catch (_: Exception) {
            }
            stopSelf()
            return START_NOT_STICKY
        }

        ensureChannel()
        val openIntent = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            putExtra(OsmiumNotificationBridge.EXTRA_OPEN_TAB, "notifications")
        }
        val piFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pi = PendingIntent.getActivity(this, 101, openIntent, piFlags)

        val notif = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_osmium_notify)
            .setContentTitle("Osmium 跨设备通知同步运行中")
            .setContentText("后台直连监听已就绪 · 实时接收电脑与 AI 通知")
            .setOngoing(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_MIN)
            .setContentIntent(pi)
            .build()

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(
                    NOTIFICATION_ID,
                    notif,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING
                )
            } else {
                startForeground(NOTIFICATION_ID, notif)
            }
            isRunning = true
        } catch (_: Exception) {
            // Fallback to generic foreground service if OEM ROM restricts specific FGS type
            try {
                startForeground(NOTIFICATION_ID, notif)
                isRunning = true
            } catch (_: Exception) {
                isRunning = false
                stopSelf()
                return START_NOT_STICKY
            }
        }

        acquireBackgroundResources()
        // Keep the cached FlutterEngine running headlessly even if Android restarted this service
        // after process death or swipe-away from Recents.
        OsmiumApplication.ensureFlutterEngineAsync(applicationContext)

        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // When the user swipes Osmium away from Recents, NotificationSyncService may keep
        // notification mirroring alive, but ANY active remote desktop or file-transfer session
        // MUST terminate cleanly & immediately so the host PC is never left thinking it is controlled.
        OsmiumNotificationBridge.emitLifecycleEvent("task_removed")
        try {
            nativeEmergencyDisconnectAll()
        } catch (_: Throwable) {
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Defensive Android 15+ handler: cleanly stop instead of throwing RemoteServiceException
        isRunning = false
        releaseBackgroundResources()
        try {
            stopSelf(startId)
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        isRunning = false
        releaseBackgroundResources()
        super.onDestroy()
    }

    private fun acquireBackgroundResources() {
        try {
            if (multicastLock == null) {
                val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                multicastLock = wm?.createMulticastLock("Osmium:LanDiscovery")?.apply {
                    setReferenceCounted(false)
                }
            }
            if (multicastLock?.isHeld == false) {
                multicastLock?.acquire()
            }
        } catch (_: Exception) {
        }

        if (!networkCallbackRegistered) {
            try {
                val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                connectivityManager = cm
                if (cm != null) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        cm.registerDefaultNetworkCallback(networkCallback)
                    } else {
                        cm.registerNetworkCallback(NetworkRequest.Builder().build(), networkCallback)
                    }
                    networkCallbackRegistered = true
                }
            } catch (_: Exception) {
            }
        }
    }

    private fun releaseBackgroundResources() {
        mainHandler.removeCallbacks(pendingNetworkEmit)
        try {
            if (multicastLock?.isHeld == true) {
                multicastLock?.release()
            }
        } catch (_: Exception) {
        }
        multicastLock = null

        if (networkCallbackRegistered) {
            try {
                connectivityManager?.unregisterNetworkCallback(networkCallback)
            } catch (_: Exception) {
            }
            networkCallbackRegistered = false
        }
        connectivityManager = null
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val ch = NotificationChannel(
            CHANNEL_ID,
            "跨设备通知同步常驻服务",
            NotificationManager.IMPORTANCE_MIN
        ).apply {
            description = "保持 Osmium 局域网/Tailscale 跨设备通知同步在后台持续接收"
            setShowBadge(false)
        }
        nm.createNotificationChannel(ch)
    }
}
