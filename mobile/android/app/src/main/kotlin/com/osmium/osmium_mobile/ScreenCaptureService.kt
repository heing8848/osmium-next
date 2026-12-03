package com.osmium.osmium_mobile

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.util.DisplayMetrics
import android.view.Surface
import android.view.WindowManager
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.max
import kotlin.math.min

class ScreenCaptureService : Service() {
    companion object {
        private const val CHANNEL_ID = "osmium_host_capture"
        private const val NOTIF_ID = 4101
        const val ACTION_START = "com.osmium.osmium_mobile.HOST_CAPTURE_START"
        const val ACTION_STOP = "com.osmium.osmium_mobile.HOST_CAPTURE_STOP"
        const val ACTION_REQUEST_IDR = "com.osmium.osmium_mobile.HOST_CAPTURE_IDR"
        const val EXTRA_RESULT_CODE = "result_code"
        const val EXTRA_RESULT_DATA = "result_data"
        const val EXTRA_FPS = "fps"
        const val EXTRA_BITRATE = "bitrate"

        @Volatile
        var pendingProjectionResultCode: Int = 0
        @Volatile
        var pendingProjectionData: Intent? = null
        @Volatile
        var currentInstance: ScreenCaptureService? = null
        @Volatile
        var isStreamingActive: Boolean = false
        @Volatile
        var streamWidth: Int = 720
        @Volatile
        var streamHeight: Int = 1280

        init {
            try {
                System.loadLibrary("osmium_mobile_engine")
            } catch (_: Throwable) {
            }
        }

        @JvmStatic
        external fun nativePushH264(
            data: ByteArray,
            offset: Int,
            length: Int,
            width: Int,
            height: Int,
            flags: Int,
            ptsUs: Long
        ): Boolean
    }

    private var projection: MediaProjection? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var encoder: MediaCodec? = null
    private var inputSurface: Surface? = null
    private val running = AtomicBoolean(false)
    private var drainThread: Thread? = null

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            stopCaptureInternal()
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        currentInstance = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                stopCaptureInternal()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_REQUEST_IDR -> {
                requestSyncFrame()
                return START_STICKY
            }
            ACTION_START -> {
                val resCode = intent.getIntExtra(EXTRA_RESULT_CODE, pendingProjectionResultCode)
                val resData: Intent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(EXTRA_RESULT_DATA)
                } ?: pendingProjectionData
                val fps = intent.getIntExtra(EXTRA_FPS, 30).coerceIn(15, 60)
                val bitrate = intent.getIntExtra(EXTRA_BITRATE, 3_500_000).coerceIn(800_000, 12_000_000)

                startForegroundCompat()
                if (resCode == Activity.RESULT_OK && resData != null) {
                    startCaptureInternal(resCode, resData, fps, bitrate)
                } else {
                    stopSelf()
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun startForegroundCompat() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(
                CHANNEL_ID,
                "Osmium 远控屏幕共享",
                NotificationManager.IMPORTANCE_LOW
            )
            nm.createNotificationChannel(ch)
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        val notif = builder
            .setContentTitle("Osmium 正在共享本机屏幕")
            .setContentText("远端设备正在控制此手机，随时可在 Osmium 中断开")
            .setSmallIcon(R.mipmap.ic_launcher)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    private fun computeEncoderResolution(): Triple<Int, Int, Int> {
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        var rawW = 1080
        var rawH = 2400
        var density = 320
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val b = wm.maximumWindowMetrics.bounds
            if (b.width() > 0 && b.height() > 0) {
                rawW = b.width()
                rawH = b.height()
            }
            density = resources.displayMetrics.densityDpi
        } else {
            val dm = DisplayMetrics()
            @Suppress("DEPRECATION")
            wm.defaultDisplay?.getRealMetrics(dm)
            if (dm.widthPixels > 0 && dm.heightPixels > 0) {
                rawW = dm.widthPixels
                rawH = dm.heightPixels
                density = dm.densityDpi
            }
        }
        val maxLong = 1280
        val longEdge = max(rawW, rawH)
        val scale = if (longEdge > maxLong) maxLong.toFloat() / longEdge.toFloat() else 1f
        val encW = ((rawW * scale).toInt() and 0xFFFE).coerceIn(360, 1920)
        val encH = ((rawH * scale).toInt() and 0xFFFE).coerceIn(360, 1920)
        return Triple(encW, encH, max(120, density))
    }

    private fun startCaptureInternal(resultCode: Int, data: Intent, fps: Int, bitrate: Int) {
        stopCaptureInternal()
        try {
            val mpm = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            val proj = mpm.getMediaProjection(resultCode, data) ?: return
            projection = proj
            proj.registerCallback(projectionCallback, null)

            val (encW, encH, density) = computeEncoderResolution()
            streamWidth = encW
            streamHeight = encH

            val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, encW, encH).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    setInteger(MediaFormat.KEY_OPERATING_RATE, fps)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                }
            }

            val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val surface = codec.createInputSurface()
            codec.start()

            encoder = codec
            inputSurface = surface
            virtualDisplay = proj.createVirtualDisplay(
                "OsmiumHostScreen",
                encW,
                encH,
                density,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                surface,
                null,
                null
            )

            running.set(true)
            isStreamingActive = true
            drainThread = Thread({ drainEncoderLoop(codec, encW, encH) }, "OsmiumHostEncoder").apply {
                start()
            }
        } catch (_: Throwable) {
            stopCaptureInternal()
        }
    }

    private fun drainEncoderLoop(codec: MediaCodec, w: Int, h: Int) {
        val info = MediaCodec.BufferInfo()
        var scratch = ByteArray(256 * 1024)
        while (running.get()) {
            try {
                val outIdx = codec.dequeueOutputBuffer(info, 25_000)
                if (outIdx >= 0) {
                    val outBuf = codec.getOutputBuffer(outIdx)
                    if (outBuf != null && info.size > 0) {
                        if (scratch.size < info.size) {
                            scratch = ByteArray(max(info.size, scratch.size * 2))
                        }
                        outBuf.position(info.offset)
                        outBuf.limit(info.offset + info.size)
                        outBuf.get(scratch, 0, info.size)

                        val frameFlags = when {
                            (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0 -> 2
                            (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0 -> 1
                            else -> 0
                        }
                        nativePushH264(scratch, 0, info.size, w, h, frameFlags, info.presentationTimeUs)
                    }
                    codec.releaseOutputBuffer(outIdx, false)
                }
            } catch (_: Throwable) {
                if (!running.get()) break
            }
        }
    }

    fun requestSyncFrame() {
        try {
            val params = Bundle().apply {
                putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
            }
            encoder?.setParameters(params)
        } catch (_: Throwable) {
        }
    }

    private fun stopCaptureInternal() {
        running.set(false)
        isStreamingActive = false
        try { drainThread?.join(500) } catch (_: Throwable) {}
        drainThread = null
        try { virtualDisplay?.release() } catch (_: Throwable) {}
        virtualDisplay = null
        try { encoder?.stop() } catch (_: Throwable) {}
        try { encoder?.release() } catch (_: Throwable) {}
        encoder = null
        try { inputSurface?.release() } catch (_: Throwable) {}
        inputSurface = null
        try {
            projection?.unregisterCallback(projectionCallback)
            projection?.stop()
        } catch (_: Throwable) {}
        if (projection != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            // Android 14+ MediaProjection tokens are single-use per projection session.
            pendingProjectionData = null
            pendingProjectionResultCode = 0
        }
        projection = null
    }

    override fun onDestroy() {
        stopCaptureInternal()
        if (currentInstance === this) currentInstance = null
        super.onDestroy()
    }
}
