package com.osmium.osmium_mobile

import android.Manifest
import android.app.Activity
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.provider.OpenableColumns
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Base64
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.content.pm.PackageInfoCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger
import kotlin.math.min

class MainActivity : FlutterActivity() {
    private var surfaceBridge: VideoSurfaceBridge? = null
    private val inputBridge = InputCaptureBridge()
    private val ioExecutor = Executors.newFixedThreadPool(2)
    private var pointerCaptureActive = false
    private var initialDeepLink: String? = null
    private var deepLinkSink: EventChannel.EventSink? = null
    private var pendingSharedFiles: List<String>? = null
    private var sharedFilesSink: EventChannel.EventSink? = null
    private var clipboardSink: EventChannel.EventSink? = null
    private var clipboardManagerRef: ClipboardManager? = null
    private var clipboardListenerRegistered = false
    @Volatile private var lastSelfClipboardWriteMs: Long = 0L
    private var lastClipboardEmitMs: Long = 0L
    private var lowLatencyWifiLock: WifiManager.WifiLock? = null
    private var pendingProjectionResult: MethodChannel.Result? = null
    private var pendingPostNotifPermResult: MethodChannel.Result? = null
    private var voiceSink: EventChannel.EventSink? = null
    private var speechRecognizer: SpeechRecognizer? = null
    private var pendingVoiceLocale: String? = null
    private var pendingVoiceResult: MethodChannel.Result? = null
    private var lastAndroidVoicePartial: String = ""

    companion object {
        init {
            try {
                System.loadLibrary("osmium_mobile_engine")
            } catch (_: Throwable) {
            }
        }

        @JvmStatic
        external fun nativeEmergencyDisconnectAll()

        private const val REQUEST_MEDIA_PROJECTION = 4201
        private const val REQUEST_POST_NOTIFICATIONS = 4202
        private const val REQUEST_RECORD_AUDIO_VOICE = 4203
    }

    override fun getCachedEngineId(): String = OsmiumApplication.ENGINE_ID

    override fun shouldDestroyEngineWithHost(): Boolean = false

    private val clipboardChangedListener = ClipboardManager.OnPrimaryClipChangedListener {
        val now = SystemClock.elapsedRealtime()
        if (now - lastSelfClipboardWriteMs < 750L) return@OnPrimaryClipChangedListener
        if (now - lastClipboardEmitMs < 150L) return@OnPrimaryClipChangedListener
        lastClipboardEmitMs = now
        val sink = clipboardSink ?: return@OnPrimaryClipChangedListener
        runOnUiThread { sink.success("changed") }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Ensure Osmium's persistent Application-scoped FlutterEngine exists before FlutterActivity attaches.
        OsmiumApplication.ensureFlutterEngine(applicationContext)
        super.onCreate(savedInstanceState)
        extractDeepLink(intent)?.let { initialDeepLink = it }
        handleIncomingShareIntent(intent)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes.layoutInDisplayCutoutMode =
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingShareIntent(intent)
        val link = extractDeepLink(intent) ?: return
        val sink = deepLinkSink
        if (sink != null) {
            runOnUiThread { sink.success(link) }
        } else {
            initialDeepLink = link
        }
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            val sink = clipboardSink ?: return
            runOnUiThread { sink.success("focus") }
        } else if (pointerCaptureActive) {
            inputBridge.releaseAllButtons()
        }
    }

    override fun onPointerCaptureChanged(hasCapture: Boolean) {
        super.onPointerCaptureChanged(hasCapture)
        if (!hasCapture) {
            inputBridge.releaseAllButtons()
        }
    }

    private fun extractDeepLink(intent: Intent?): String? {
        if (intent == null) return null
        val openTab = intent.getStringExtra(OsmiumNotificationBridge.EXTRA_OPEN_TAB)?.trim()
        if (!openTab.isNullOrEmpty()) {
            intent.removeExtra(OsmiumNotificationBridge.EXTRA_OPEN_TAB)
            return "osmium://open-tab/$openTab"
        }
        if (intent.action != Intent.ACTION_VIEW) return null
        val uri = intent.data ?: return null
        if (!uri.scheme.equals("osmium", ignoreCase = true)) return null
        return uri.toString()
    }

    private fun handleIncomingShareIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return

        val uris = ArrayList<Uri>()
        if (action == Intent.ACTION_SEND) {
            val streamUri: Uri? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_STREAM)
            }
            if (streamUri != null) {
                uris.add(streamUri)
            }
        } else if (action == Intent.ACTION_SEND_MULTIPLE) {
            val streamUris: ArrayList<Uri>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
            }
            if (streamUris != null) {
                uris.addAll(streamUris)
            }
        }

        if (uris.isEmpty()) {
            val clip = intent.clipData
            if (clip != null) {
                for (i in 0 until clip.itemCount) {
                    val u = clip.getItemAt(i)?.uri
                    if (u != null && !uris.contains(u)) {
                        uris.add(u)
                    }
                }
            }
        }

        val sharedText = if (uris.isEmpty()) intent.getStringExtra(Intent.EXTRA_TEXT)?.trim() else null
        if (uris.isEmpty() && sharedText.isNullOrEmpty()) return

        ioExecutor.execute {
            val stagedPaths = stageSharedPayload(uris, sharedText)
            if (stagedPaths.isEmpty()) return@execute
            runOnUiThread {
                val sink = sharedFilesSink
                if (sink != null) {
                    sink.success(stagedPaths)
                } else {
                    pendingSharedFiles = stagedPaths
                }
            }
        }
    }

    private fun stageSharedPayload(uris: List<Uri>, sharedText: String?): List<String> {
        val rootDir = File(cacheDir, "shared_incoming")
        if (!rootDir.exists()) rootDir.mkdirs()

        // Clean stale shared staging batches older than 6 hours.
        val cutoff = System.currentTimeMillis() - 6L * 3600L * 1000L
        rootDir.listFiles()?.forEach { child ->
            if (child.lastModified() < cutoff) {
                try { child.deleteRecursively() } catch (_: Exception) {}
            }
        }

        val batchDir = File(rootDir, "batch_${System.currentTimeMillis()}")
        if (!batchDir.exists()) batchDir.mkdirs()

        val result = ArrayList<String>()
        if (uris.isEmpty() && !sharedText.isNullOrEmpty()) {
            val outFile = File(batchDir, "shared_text_${System.currentTimeMillis()}.txt")
            try {
                outFile.writeText(sharedText, Charsets.UTF_8)
                result.add(outFile.absolutePath)
            } catch (_: Exception) {
            }
            return result
        }

        for ((index, uri) in uris.withIndex()) {
            try {
                val displayName = resolveSharedDisplayName(uri, index)
                val target = allocateUniqueFile(batchDir, displayName)
                contentResolver.openInputStream(uri)?.use { input ->
                    target.outputStream().use { output ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val read = input.read(buffer)
                            if (read <= 0) break
                            output.write(buffer, 0, read)
                        }
                        output.flush()
                    }
                } ?: continue
                if (target.exists() && target.isFile) {
                    result.add(target.absolutePath)
                }
            } catch (_: Exception) {
            }
        }
        return result
    }

    private fun resolveSharedDisplayName(uri: Uri, index: Int): String {
        var name: String? = null
        try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val col = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (col >= 0) {
                        name = cursor.getString(col)
                    }
                }
            }
        } catch (_: Exception) {
        }
        if (name.isNullOrBlank()) {
            name = uri.lastPathSegment?.substringAfterLast('/')
        }
        var sanitized = (name ?: "shared_${index + 1}")
            .replace(Regex("[\\\\/:*?\"<>|\\r\\n]"), "_")
            .trim()
        if (sanitized.isEmpty() || sanitized == "." || sanitized == "..") {
            sanitized = "shared_${index + 1}"
        }
        if (!sanitized.contains('.')) {
            val mime = try { contentResolver.getType(uri) } catch (_: Exception) { null }
            val ext = if (!mime.isNullOrBlank()) {
                MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
            } else {
                null
            }
            if (!ext.isNullOrBlank()) {
                sanitized = "$sanitized.$ext"
            }
        }
        return sanitized
    }

    private fun allocateUniqueFile(dir: File, name: String): File {
        var candidate = File(dir, name)
        if (!candidate.exists()) return candidate
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        var counter = 1
        while (candidate.exists()) {
            candidate = File(dir, "${stem}_$counter$ext")
            counter++
        }
        return candidate
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        surfaceBridge = VideoSurfaceBridge(flutterEngine.renderer) { handleId ->
            runOnUiThread {
                inputBridge.emitSurfaceChanged(handleId)
            }
        }

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/input_events"
        ).setStreamHandler(inputBridge)

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/deep_links"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                deepLinkSink = events
            }

            override fun onCancel(arguments: Any?) {
                deepLinkSink = null
            }
        })

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/shared_files"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                sharedFilesSink = events
                val pending = pendingSharedFiles
                if (pending != null && events != null) {
                    pendingSharedFiles = null
                    runOnUiThread { events.success(pending) }
                }
            }

            override fun onCancel(arguments: Any?) {
                sharedFilesSink = null
            }
        })

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/clipboard"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                clipboardSink = events
                registerClipboardListener()
            }

            override fun onCancel(arguments: Any?) {
                clipboardSink = null
                unregisterClipboardListener()
            }
        })

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/voice_events"
        ).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                voiceSink = events
            }

            override fun onCancel(arguments: Any?) {
                voiceSink = null
                stopAndroidVoiceInput(cancel = true)
            }
        })

        // Ensure Application-scoped notification & network bridges stay attached on the cached engine
        OsmiumNotificationBridge.attachToEngine(applicationContext, flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "com.osmium.mobile/native"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppVersionCode" -> {
                    @Suppress("DEPRECATION")
                    val info = packageManager.getPackageInfo(packageName, 0)
                    result.success(PackageInfoCompat.getLongVersionCode(info))
                }
                "getDeviceProfile" -> {
                    val sw = resources.configuration.smallestScreenWidthDp
                    val isTablet = sw >= 600
                    val model = (Build.MODEL ?: "").trim()
                    val deviceName = try {
                        Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME)?.trim()
                    } catch (_: Exception) {
                        null
                    }.takeUnless { it.isNullOrEmpty() }
                        ?: model.ifEmpty { if (isTablet) "Android Tablet" else "Android Phone" }
                    result.success(
                        mapOf(
                            "os" to "Android",
                            "idiom" to if (isTablet) "tablet" else "phone",
                            "platform" to "android",
                            "model" to model,
                            "deviceName" to deviceName,
                            "documentsDir" to "/storage/emulated/0",
                            "defaultDownloadDir" to "/storage/emulated/0/Download/Osmium"
                        )
                    )
                }
                "getInitialDeepLink" -> {
                    val link = initialDeepLink
                    initialDeepLink = null
                    result.success(link)
                }
                "getInitialSharedFiles" -> {
                    val files = pendingSharedFiles
                    pendingSharedFiles = null
                    result.success(files)
                }
                "markSelfClipboardWrite" -> {
                    lastSelfClipboardWriteMs = SystemClock.elapsedRealtime()
                    result.success(true)
                }
                "startVoiceInput" -> {
                    val locale = call.argument<String>("locale")?.trim().orEmpty().ifEmpty { "zh-CN" }
                    startAndroidVoiceInput(locale, result)
                }
                "stopVoiceInput" -> {
                    val cancel = call.argument<Boolean>("cancel") ?: false
                    stopAndroidVoiceInput(cancel = cancel)
                    result.success(true)
                }
                "openExternalUrl" -> {
                    val rawUrl = call.argument<String>("url")?.trim() ?: ""
                    val parsed = if (rawUrl.isNotEmpty()) Uri.parse(rawUrl) else null
                    val scheme = parsed?.scheme?.lowercase()
                    if (parsed != null && (scheme == "https" || scheme == "http")) {
                        try {
                            val intent = Intent(Intent.ACTION_VIEW, parsed).apply {
                                addCategory(Intent.CATEGORY_BROWSABLE)
                            }
                            startActivity(intent)
                            result.success(true)
                        } catch (_: Exception) {
                            result.success(false)
                        }
                    } else {
                        result.success(false)
                    }
                }
                "createSurface" -> {
                    val width = call.argument<Int>("width") ?: 1920
                    val height = call.argument<Int>("height") ?: 1080
                    val info = surfaceBridge?.createSurface(width, height)
                    result.success(info)
                }
                "resizeSurface" -> {
                    val width = call.argument<Int>("width") ?: 1920
                    val height = call.argument<Int>("height") ?: 1080
                    surfaceBridge?.resizeSurface(width, height)
                    result.success(true)
                }
                "rebindSurface" -> {
                    val handleId = surfaceBridge?.rebindCurrentSurface() ?: 0L
                    result.success(handleId)
                }
                "destroySurface" -> {
                    surfaceBridge?.destroySurface()
                    result.success(true)
                }
                "setPointerCapture" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    setPointerCaptureEnabled(enabled)
                    result.success(pointerCaptureActive)
                }
                "setImmersiveMode" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    setImmersiveSystemBars(enabled)
                    result.success(true)
                }
                "setOrientationLock" -> {
                    // 0 = system rotation setting, 1 = portrait, 2 = landscape
                    val mode = call.argument<Int>("mode") ?: 0
                    requestedOrientation = when (mode) {
                        1 -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
                        2 -> ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                        else -> ActivityInfo.SCREEN_ORIENTATION_USER
                    }
                    result.success(true)
                }
                "compressAvatar" -> {
                    val rawBytes = call.argument<ByteArray>("bytes")
                    if (rawBytes == null || rawBytes.isEmpty()) {
                        result.success(null)
                    } else {
                        ioExecutor.execute {
                            val dataUri = compressAvatarToDataUri(rawBytes)
                            runOnUiThread { result.success(dataUri) }
                        }
                    }
                }
                "readClipboardImage" -> {
                    val imageUri = readClipboardImageUriOnUiThread()
                    if (imageUri == null) {
                        result.success(null)
                    } else {
                        ioExecutor.execute {
                            val pngBytes = decodeUriToClipboardPng(imageUri)
                            runOnUiThread { result.success(pngBytes) }
                        }
                    }
                }
                "writeClipboardImage" -> {
                    val rawBytes = call.argument<ByteArray>("bytes")
                    if (rawBytes == null || rawBytes.isEmpty()) {
                        result.success(false)
                    } else {
                        ioExecutor.execute {
                            val outFile = saveClipboardImageFile(rawBytes)
                            runOnUiThread {
                                if (outFile == null) {
                                    result.success(false)
                                } else {
                                    result.success(setClipboardImageFileOnUiThread(outFile))
                                }
                            }
                        }
                    }
                }
                "openLocalFile" -> {
                    val filePath = call.argument<String>("path")?.trim() ?: ""
                    if (filePath.isEmpty()) {
                        result.success(false)
                    } else {
                        ioExecutor.execute {
                            val prepared = prepareLocalFileUri(filePath)
                            runOnUiThread {
                                if (prepared == null) {
                                    result.success(false)
                                } else {
                                    result.success(launchOpenLocalFileOnUiThread(prepared.first, prepared.second, prepared.third))
                                }
                            }
                        }
                    }
                }
                "shareLocalFile" -> {
                    val filePath = call.argument<String>("path")?.trim() ?: ""
                    if (filePath.isEmpty()) {
                        result.success(false)
                    } else {
                        ioExecutor.execute {
                            val prepared = prepareLocalFileUri(filePath)
                            runOnUiThread {
                                if (prepared == null || prepared.second == "resource/folder") {
                                    result.success(false)
                                } else {
                                    try {
                                        val share = Intent(Intent.ACTION_SEND).apply {
                                            type = prepared.second
                                            putExtra(Intent.EXTRA_STREAM, prepared.first)
                                            clipData = ClipData.newRawUri(prepared.third, prepared.first)
                                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                        }
                                        startActivity(Intent.createChooser(share, prepared.third))
                                        result.success(true)
                                    } catch (_: Exception) {
                                        result.success(false)
                                    }
                                }
                            }
                        }
                    }
                }
                "revealInFiles" -> {
                    val filePath = call.argument<String>("path")?.trim() ?: ""
                    val dirPath = try {
                        val f = File(filePath)
                        if (f.isDirectory) f.absolutePath else (f.parentFile?.absolutePath ?: "/storage/emulated/0/Download/Osmium")
                    } catch (_: Exception) {
                        "/storage/emulated/0/Download/Osmium"
                    }
                    ioExecutor.execute {
                        val prepared = prepareLocalFileUri(dirPath)
                        runOnUiThread {
                            result.success(
                                prepared != null && launchOpenLocalFileOnUiThread(prepared.first, prepared.second, prepared.third)
                            )
                        }
                    }
                }
                "saveToPhotos" -> {
                    result.success(false)
                }
                "showMirroredNotification" -> {
                    val title = call.argument<String>("title")?.trim() ?: ""
                    val body = call.argument<String>("body")?.trim() ?: ""
                    val appName = call.argument<String>("appName")?.trim() ?: ""
                    val fromDevice = call.argument<String>("fromDevice")?.trim() ?: ""
                    result.success(
                        OsmiumNotificationBridge.showMirroredNotification(
                            applicationContext, title, body, appName, fromDevice
                        )
                    )
                }
                "requestPostNotificationsPermission" -> {
                    requestPostNotificationsPermissionAsync(result)
                }
                "isPostNotificationsGranted" -> {
                    result.success(OsmiumNotificationBridge.isPostNotificationsGranted(applicationContext))
                }
                "setNotificationSyncKeepAlive" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    result.success(OsmiumNotificationBridge.setNotificationSyncKeepAlive(applicationContext, enabled))
                }
                "isNotificationListenerEnabled" -> {
                    result.success(OsmiumNotificationBridge.isNotificationListenerEnabled(applicationContext))
                }
                "openNotificationListenerSettings" -> {
                    result.success(OsmiumNotificationBridge.openNotificationListenerSettings(applicationContext))
                }
                "isAccessibilityEnabled" -> {
                    result.success(isRemoteAccessibilityEnabled())
                }
                "openAccessibilitySettings" -> {
                    try {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "isScreenCaptureReady" -> {
                    val ready = ScreenCaptureService.pendingProjectionResultCode == Activity.RESULT_OK &&
                        ScreenCaptureService.pendingProjectionData != null
                    result.success(ready)
                }
                "isHostStreaming" -> {
                    result.success(ScreenCaptureService.isStreamingActive)
                }
                "requestScreenCapturePermission" -> {
                    try {
                        val mpm = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
                        pendingProjectionResult?.success(false)
                        pendingProjectionResult = result
                        @Suppress("DEPRECATION")
                        startActivityForResult(mpm.createScreenCaptureIntent(), REQUEST_MEDIA_PROJECTION)
                    } catch (_: Exception) {
                        pendingProjectionResult = null
                        result.success(false)
                    }
                }
                "startHostScreenStream" -> {
                    val fps = call.argument<Int>("fps") ?: 30
                    val bitrate = call.argument<Int>("bitrate") ?: 3_500_000
                    val ok = startHostScreenStream(fps, bitrate)
                    result.success(ok)
                }
                "stopHostScreenStream" -> {
                    stopHostScreenStream()
                    result.success(true)
                }
                "requestHostKeyFrame" -> {
                    ScreenCaptureService.currentInstance?.requestSyncFrame()
                    result.success(true)
                }
                "injectRemoteInputJson" -> {
                    val json = call.argument<String>("json") ?: ""
                    val svc = RemoteAccessibilityService.instance
                    if (svc != null && json.isNotEmpty()) {
                        svc.handleInputJson(json)
                        result.success(true)
                    } else {
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun registerClipboardListener() {
        runOnUiThread {
            if (clipboardListenerRegistered) return@runOnUiThread
            try {
                val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return@runOnUiThread
                clipboardManagerRef = cm
                cm.addPrimaryClipChangedListener(clipboardChangedListener)
                clipboardListenerRegistered = true
            } catch (_: Exception) {
            }
        }
    }

    private fun unregisterClipboardListener() {
        runOnUiThread {
            if (!clipboardListenerRegistered) return@runOnUiThread
            try {
                clipboardManagerRef?.removePrimaryClipChangedListener(clipboardChangedListener)
            } catch (_: Exception) {
            }
            clipboardListenerRegistered = false
        }
    }

    private fun setPointerCaptureEnabled(enabled: Boolean) {
        val decor = window.decorView
        if (enabled) {
            decor.isFocusable = true
            decor.isFocusableInTouchMode = true
            decor.requestFocus()
            decor.setOnCapturedPointerListener { _, event ->
                inputBridge.handleCapturedPointerEvent(event)
            }
            decor.requestPointerCapture()
            pointerCaptureActive = true
        } else {
            inputBridge.releaseAllButtons()
            decor.releasePointerCapture()
            decor.setOnCapturedPointerListener(null)
            pointerCaptureActive = false
        }
    }

    private fun setImmersiveSystemBars(enabled: Boolean) {
        val controller = WindowCompat.getInsetsController(window, window.decorView)
        if (enabled) {
            controller.systemBarsBehavior =
                WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            controller.hide(WindowInsetsCompat.Type.systemBars())
            setLowLatencyWifiLock(true)
        } else {
            controller.show(WindowInsetsCompat.Type.systemBars())
            setLowLatencyWifiLock(false)
        }
    }

    @Suppress("DEPRECATION")
    private fun setLowLatencyWifiLock(enabled: Boolean) {
        try {
            if (enabled) {
                if (lowLatencyWifiLock == null) {
                    val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                    if (wm != null) {
                        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                        } else {
                            WifiManager.WIFI_MODE_FULL_HIGH_PERF
                        }
                        lowLatencyWifiLock = wm.createWifiLock(mode, "Osmium:LowLatencyStream").apply {
                            setReferenceCounted(false)
                        }
                    }
                }
                if (lowLatencyWifiLock?.isHeld == false) {
                    lowLatencyWifiLock?.acquire()
                }
            } else {
                if (lowLatencyWifiLock?.isHeld == true) {
                    lowLatencyWifiLock?.release()
                }
            }
        } catch (_: Exception) {
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        if (inputBridge.handleGamepadKeyEvent(event)) {
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean {
        if (inputBridge.handleGamepadMotionEvent(event)) {
            return true
        }
        return super.dispatchGenericMotionEvent(event)
    }

    private fun resolveMimeTypeForFile(file: File): String {
        val ext = file.extension.lowercase()
        if (ext.isEmpty()) return "*/*"
        val fallback = when (ext) {
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "gif" -> "image/gif"
            "webp" -> "image/webp"
            "bmp" -> "image/bmp"
            "heic", "heif" -> "image/heif"
            "svg" -> "image/svg+xml"
            "mp4", "m4v" -> "video/mp4"
            "mkv" -> "video/x-matroska"
            "mov" -> "video/quicktime"
            "webm" -> "video/webm"
            "avi" -> "video/x-msvideo"
            "mp3" -> "audio/mpeg"
            "wav" -> "audio/wav"
            "flac" -> "audio/flac"
            "aac" -> "audio/aac"
            "m4a" -> "audio/mp4"
            "ogg" -> "audio/ogg"
            "pdf" -> "application/pdf"
            "txt", "log", "md", "markdown" -> "text/plain"
            "csv" -> "text/csv"
            "json" -> "application/json"
            "xml" -> "application/xml"
            "html", "htm" -> "text/html"
            "doc" -> "application/msword"
            "docx" -> "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
            "xls" -> "application/vnd.ms-excel"
            "xlsx" -> "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            "ppt" -> "application/vnd.ms-powerpoint"
            "pptx" -> "application/vnd.openxmlformats-officedocument.presentationml.presentation"
            "zip" -> "application/zip"
            "rar" -> "application/vnd.rar"
            "7z" -> "application/x-7z-compressed"
            "tar" -> "application/x-tar"
            "gz" -> "application/gzip"
            "apk" -> "application/vnd.android.package-archive"
            else -> null
        }
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: fallback ?: "*/*"
    }

    private fun prepareLocalFileUri(path: String): Triple<Uri, String, String>? {
        return try {
            val src = File(path)
            if (!src.exists()) return null
            if (src.isDirectory) {
                val uri = Uri.fromFile(src)
                return Triple(uri, "resource/folder", src.name.ifEmpty { "Folder" })
            }
            if (!src.isFile) return null
            val uri = try {
                FileProvider.getUriForFile(this, "${packageName}.fileprovider", src)
            } catch (_: Exception) {
                val previewDir = File(cacheDir, "file_preview")
                if (!previewDir.exists()) previewDir.mkdirs()
                val copy = File(previewDir, src.name)
                src.copyTo(copy, overwrite = true)
                FileProvider.getUriForFile(this, "${packageName}.fileprovider", copy)
            }
            val mime = resolveMimeTypeForFile(src)
            Triple(uri, mime, src.name)
        } catch (_: Exception) {
            null
        }
    }

    private fun launchOpenLocalFileOnUiThread(uri: Uri, initialMime: String, displayName: String): Boolean {
        return try {
            if (initialMime == "resource/folder") {
                val folderIntent = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, "resource/folder")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                return try {
                    startActivity(Intent.createChooser(folderIntent, displayName).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    })
                    true
                } catch (_: Exception) {
                    false
                }
            }

            fun buildViewIntent(mime: String): Intent {
                return Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, mime)
                    clipData = ClipData.newRawUri(displayName, uri)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
            }

            var targetIntent = buildViewIntent(initialMime)
            val resolved = try {
                packageManager.queryIntentActivities(targetIntent, 0)
            } catch (_: Exception) {
                emptyList()
            }
            if (resolved.isEmpty() && initialMime != "*/*") {
                targetIntent = buildViewIntent("*/*")
            }

            val chooser = Intent.createChooser(targetIntent, displayName).apply {
                clipData = ClipData.newRawUri(displayName, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            try {
                startActivity(chooser)
                true
            } catch (_: Exception) {
                try {
                    targetIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    startActivity(targetIntent)
                    true
                } catch (_: Exception) {
                    false
                }
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun readClipboardImageUriOnUiThread(): Uri? {
        return try {
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return null
            val clip = cm.primaryClip ?: return null
            if (clip.itemCount <= 0) return null
            val descHasImage = try {
                clip.description?.hasMimeType("image/*") == true
            } catch (_: Exception) {
                false
            }
            for (i in 0 until clip.itemCount) {
                val uri = clip.getItemAt(i)?.uri ?: continue
                val mime = try { contentResolver.getType(uri) ?: "" } catch (_: Exception) { "" }
                val lower = uri.toString().lowercase()
                val looksLikeImage = descHasImage ||
                    mime.startsWith("image/", ignoreCase = true) ||
                    lower.endsWith(".png") || lower.endsWith(".jpg") ||
                    lower.endsWith(".jpeg") || lower.endsWith(".webp") ||
                    lower.endsWith(".bmp") || lower.endsWith(".gif") ||
                    lower.endsWith(".heic")
                if (looksLikeImage) {
                    return uri
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    private fun decodeUriToClipboardPng(uri: Uri): ByteArray? {
        return try {
            val raw = contentResolver.openInputStream(uri)?.use { it.readBytes() } ?: return null
            if (raw.isEmpty()) return null
            val bmp = BitmapFactory.decodeByteArray(raw, 0, raw.size) ?: return null
            val maxEdge = 2560
            val outBmp = if (bmp.width > maxEdge || bmp.height > maxEdge) {
                val scale = min(maxEdge.toFloat() / bmp.width, maxEdge.toFloat() / bmp.height)
                val scaled = Bitmap.createScaledBitmap(
                    bmp,
                    (bmp.width * scale).toInt().coerceAtLeast(1),
                    (bmp.height * scale).toInt().coerceAtLeast(1),
                    true
                )
                bmp.recycle()
                scaled
            } else {
                bmp
            }
            val out = ByteArrayOutputStream()
            outBmp.compress(Bitmap.CompressFormat.PNG, 100, out)
            outBmp.recycle()
            out.toByteArray()
        } catch (_: Exception) {
            null
        }
    }

    private fun saveClipboardImageFile(rawBytes: ByteArray): File? {
        return try {
            val bmp = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size) ?: return null
            val dir = File(cacheDir, "clipboard_images")
            if (!dir.exists()) dir.mkdirs()
            dir.listFiles()?.sortedByDescending { it.lastModified() }?.drop(5)?.forEach {
                try { it.delete() } catch (_: Exception) {}
            }
            val outFile = File(dir, "clip_${System.currentTimeMillis()}.png")
            outFile.outputStream().use { fos ->
                bmp.compress(Bitmap.CompressFormat.PNG, 100, fos)
            }
            bmp.recycle()
            outFile
        } catch (_: Exception) {
            null
        }
    }

    private fun setClipboardImageFileOnUiThread(outFile: File): Boolean {
        return try {
            val uri = FileProvider.getUriForFile(this, "${packageName}.fileprovider", outFile)
            val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return false
            val clip = ClipData.newUri(contentResolver, "Osmium Image", uri)
            lastSelfClipboardWriteMs = SystemClock.elapsedRealtime()
            cm.setPrimaryClip(clip)
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun compressAvatarToDataUri(rawBytes: ByteArray): String? {
        return try {
            val orientation = try {
                ExifInterface(ByteArrayInputStream(rawBytes)).getAttributeInt(
                    ExifInterface.TAG_ORIENTATION,
                    ExifInterface.ORIENTATION_NORMAL
                )
            } catch (_: Exception) {
                ExifInterface.ORIENTATION_NORMAL
            }

            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, bounds)
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

            var sampleSize = 1
            val minSide = min(bounds.outWidth, bounds.outHeight)
            while (minSide / (sampleSize * 2) >= 256) {
                sampleSize *= 2
            }

            val decodeOpts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
            var decoded = BitmapFactory.decodeByteArray(rawBytes, 0, rawBytes.size, decodeOpts)
                ?: return null

            val matrix = Matrix()
            when (orientation) {
                ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
                ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
                ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
                ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.preScale(-1f, 1f)
                ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.preScale(1f, -1f)
                ExifInterface.ORIENTATION_TRANSPOSE -> {
                    matrix.postRotate(90f)
                    matrix.preScale(-1f, 1f)
                }
                ExifInterface.ORIENTATION_TRANSVERSE -> {
                    matrix.postRotate(270f)
                    matrix.preScale(-1f, 1f)
                }
            }
            if (!matrix.isIdentity) {
                val oriented = Bitmap.createBitmap(
                    decoded,
                    0,
                    0,
                    decoded.width,
                    decoded.height,
                    matrix,
                    true
                )
                if (oriented != decoded) {
                    decoded.recycle()
                    decoded = oriented
                }
            }

            val side = min(decoded.width, decoded.height)
            val cropX = (decoded.width - side) / 2
            val cropY = (decoded.height - side) / 2
            val cropped = Bitmap.createBitmap(decoded, cropX, cropY, side, side)
            if (cropped != decoded) decoded.recycle()

            var scaled = Bitmap.createScaledBitmap(cropped, 128, 128, true)
            if (scaled != cropped) cropped.recycle()

            val targetMaxBytes = 48 * 1024
            val hardMaxBytes = 64 * 1024
            val out = ByteArrayOutputStream()
            var quality = 90
            while (quality >= 30) {
                out.reset()
                scaled.compress(Bitmap.CompressFormat.JPEG, quality, out)
                if (out.size() <= targetMaxBytes) break
                quality -= 8
            }

            if (out.size() > hardMaxBytes) {
                val smaller = Bitmap.createScaledBitmap(scaled, 96, 96, true)
                if (smaller != scaled) {
                    scaled.recycle()
                    scaled = smaller
                }
                out.reset()
                scaled.compress(Bitmap.CompressFormat.JPEG, 70, out)
            }

            scaled.recycle()
            val bytes = out.toByteArray()
            if (bytes.isEmpty() || bytes.size > hardMaxBytes) return null
            "data:image/jpeg;base64," + Base64.encodeToString(bytes, Base64.NO_WRAP)
        } catch (_: Exception) {
            null
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQUEST_MEDIA_PROJECTION) {
            val cb = pendingProjectionResult
            pendingProjectionResult = null
            if (resultCode == Activity.RESULT_OK && data != null) {
                ScreenCaptureService.pendingProjectionResultCode = resultCode
                ScreenCaptureService.pendingProjectionData = data
                cb?.success(true)
            } else {
                cb?.success(false)
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun requestPostNotificationsPermissionAsync(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            if (OsmiumNotificationBridge.isPostNotificationsGranted(applicationContext)) {
                result.success(true)
            } else {
                OsmiumNotificationBridge.openAppNotificationSettings(this)
                result.success(false)
            }
            return
        }
        val runtimeGranted = ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        if (runtimeGranted) {
            if (OsmiumNotificationBridge.isPostNotificationsGranted(applicationContext)) {
                result.success(true)
            } else {
                // Runtime permission granted, but system notification toggle or channel was muted
                OsmiumNotificationBridge.openAppNotificationSettings(this)
                result.success(false)
            }
            return
        }
        pendingPostNotifPermResult?.success(false)
        pendingPostNotifPermResult = result
        try {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                REQUEST_POST_NOTIFICATIONS
            )
        } catch (_: Exception) {
            pendingPostNotifPermResult = null
            OsmiumNotificationBridge.openAppNotificationSettings(this)
            result.success(false)
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (requestCode == REQUEST_POST_NOTIFICATIONS) {
            val cb = pendingPostNotifPermResult
            pendingPostNotifPermResult = null
            val runtimeGranted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            val effectiveGranted = runtimeGranted &&
                OsmiumNotificationBridge.isPostNotificationsGranted(applicationContext)
            if (!effectiveGranted && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                !ActivityCompat.shouldShowRequestPermissionRationale(this, Manifest.permission.POST_NOTIFICATIONS)
            ) {
                // Permanently denied or system toggle off -> open App Notification Settings directly
                OsmiumNotificationBridge.openAppNotificationSettings(this)
            }
            cb?.success(effectiveGranted)
            return
        }
        if (requestCode == REQUEST_RECORD_AUDIO_VOICE) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            val cb = pendingVoiceResult
            val loc = pendingVoiceLocale ?: "zh-CN"
            pendingVoiceResult = null
            pendingVoiceLocale = null
            if (granted) {
                startAndroidVoiceSessionOnMain(loc, cb)
            } else {
                emitVoiceEvent(mapOf("type" to "error", "code" to "mic_denied"))
                cb?.success(false)
            }
            return
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    private fun emitVoiceEvent(payload: Map<String, Any>) {
        runOnUiThread {
            try {
                voiceSink?.success(payload)
            } catch (_: Throwable) {
            }
        }
    }

    private fun startAndroidVoiceInput(locale: String, result: MethodChannel.Result) {
        if (!SpeechRecognizer.isRecognitionAvailable(this)) {
            emitVoiceEvent(mapOf("type" to "error", "code" to "unavailable"))
            result.success(false)
            return
        }
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            pendingVoiceLocale = locale
            pendingVoiceResult = result
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                REQUEST_RECORD_AUDIO_VOICE
            )
            return
        }
        startAndroidVoiceSessionOnMain(locale, result)
    }

    private fun startAndroidVoiceSessionOnMain(locale: String, result: MethodChannel.Result?) {
        runOnUiThread {
            stopAndroidVoiceInput(cancel = true)
            try {
                val sr = SpeechRecognizer.createSpeechRecognizer(this)
                lastAndroidVoicePartial = ""
                sr.setRecognitionListener(object : RecognitionListener {
                    override fun onReadyForSpeech(params: Bundle?) {
                        emitVoiceEvent(mapOf("type" to "ready"))
                    }
                    override fun onBeginningOfSpeech() {}
                    override fun onRmsChanged(rmsdB: Float) {}
                    override fun onBufferReceived(buffer: ByteArray?) {}
                    override fun onEndOfSpeech() {}
                    override fun onError(error: Int) {
                        val fallback = lastAndroidVoicePartial.trim()
                        if (fallback.isNotEmpty() &&
                            (error == SpeechRecognizer.ERROR_NO_MATCH ||
                                error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT)
                        ) {
                            emitVoiceEvent(mapOf("type" to "final", "text" to fallback))
                        } else {
                            val code = when (error) {
                                SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "mic_denied"
                                SpeechRecognizer.ERROR_NETWORK,
                                SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "network_error"
                                SpeechRecognizer.ERROR_NO_MATCH,
                                SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "no_speech"
                                else -> "unavailable"
                            }
                            emitVoiceEvent(mapOf("type" to "error", "code" to code))
                        }
                        destroyAndroidSpeechRecognizer()
                    }
                    override fun onResults(results: Bundle?) {
                        val matches = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        val text = matches?.firstOrNull()?.trim().orEmpty().ifEmpty { lastAndroidVoicePartial.trim() }
                        emitVoiceEvent(mapOf("type" to "final", "text" to text))
                        destroyAndroidSpeechRecognizer()
                    }
                    override fun onPartialResults(partialResults: Bundle?) {
                        val matches = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                        val text = matches?.firstOrNull()?.trim().orEmpty()
                        if (text.isNotEmpty()) {
                            lastAndroidVoicePartial = text
                            emitVoiceEvent(mapOf("type" to "partial", "text" to text))
                        }
                    }
                    override fun onEvent(eventType: Int, params: Bundle?) {}
                })
                val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE, locale)
                    putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, locale)
                    putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                    putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                }
                speechRecognizer = sr
                sr.startListening(intent)
                result?.success(true)
            } catch (_: Throwable) {
                destroyAndroidSpeechRecognizer()
                emitVoiceEvent(mapOf("type" to "error", "code" to "unavailable"))
                result?.success(false)
            }
        }
    }

    private fun stopAndroidVoiceInput(cancel: Boolean) {
        runOnUiThread {
            val sr = speechRecognizer ?: return@runOnUiThread
            try {
                if (cancel) {
                    sr.cancel()
                    destroyAndroidSpeechRecognizer()
                } else {
                    sr.stopListening()
                }
            } catch (_: Throwable) {
                destroyAndroidSpeechRecognizer()
            }
        }
    }

    private fun destroyAndroidSpeechRecognizer() {
        val sr = speechRecognizer ?: return
        speechRecognizer = null
        try {
            sr.destroy()
        } catch (_: Throwable) {
        }
    }

    private fun isRemoteAccessibilityEnabled(): Boolean {
        if (RemoteAccessibilityService.instance != null) return true
        return try {
            val enabled = Settings.Secure.getString(
                contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES
            ) ?: return false
            enabled.contains("${packageName}/${RemoteAccessibilityService::class.java.name}") ||
                enabled.contains("${packageName}/.RemoteAccessibilityService")
        } catch (_: Exception) {
            false
        }
    }

    private fun startHostScreenStream(fps: Int, bitrate: Int): Boolean {
        val resCode = ScreenCaptureService.pendingProjectionResultCode
        val resData = ScreenCaptureService.pendingProjectionData
        if (resCode != Activity.RESULT_OK || resData == null) return false
        return try {
            val intent = Intent(this, ScreenCaptureService::class.java).apply {
                action = ScreenCaptureService.ACTION_START
                putExtra(ScreenCaptureService.EXTRA_RESULT_CODE, resCode)
                putExtra(ScreenCaptureService.EXTRA_RESULT_DATA, resData)
                putExtra(ScreenCaptureService.EXTRA_FPS, fps)
                putExtra(ScreenCaptureService.EXTRA_BITRATE, bitrate)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun stopHostScreenStream() {
        try {
            val intent = Intent(this, ScreenCaptureService::class.java).apply {
                action = ScreenCaptureService.ACTION_STOP
            }
            startService(intent)
        } catch (_: Exception) {
        }
    }

    override fun onDestroy() {
        // NOTE: Do NOT clear OsmiumNotificationListenerService.onNotificationPostedCallback!
        // OsmiumNotificationBridge stays alive on the cached persistent FlutterEngine so
        // bidirectional notification mirroring keeps working after MainActivity closes.
        // HOWEVER, if MainActivity is genuinely exiting / swiped away (NOT a config rotation),
        // immediately terminate any active remote desktop or file-transfer session so the
        // persistent headless FlutterEngine NEVER leaves a zombie connection locking the host PC!
        if (!isChangingConfigurations) {
            OsmiumNotificationBridge.emitLifecycleEvent("task_removed")
            try {
                nativeEmergencyDisconnectAll()
            } catch (_: Throwable) {
            }
        }
        pendingProjectionResult?.success(false)
        pendingProjectionResult = null
        pendingPostNotifPermResult?.success(false)
        pendingPostNotifPermResult = null
        pendingVoiceResult?.success(false)
        pendingVoiceResult = null
        destroyAndroidSpeechRecognizer()
        unregisterClipboardListener()
        setLowLatencyWifiLock(false)
        lowLatencyWifiLock = null
        ioExecutor.shutdownNow()
        surfaceBridge?.destroySurface()
        super.onDestroy()
    }
}
