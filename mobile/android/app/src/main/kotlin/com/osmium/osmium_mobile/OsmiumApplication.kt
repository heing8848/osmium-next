package com.osmium.osmium_mobile

import android.app.Application
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import java.util.Date
import kotlin.system.exitProcess

class OsmiumApplication : Application() {
    companion object {
        const val ENGINE_ID = "osmium_main_engine"
        private val engineLock = Any()
        private val mainHandler = Handler(Looper.getMainLooper())

        /**
         * Ensures Osmium's single persistent FlutterEngine exists in FlutterEngineCache.
         * Must be invoked on the main thread (automatically posts to main thread if called
         * from a binder/background thread via [ensureFlutterEngineAsync]).
         */
        fun ensureFlutterEngine(context: Context): FlutterEngine {
            val cache = FlutterEngineCache.getInstance()
            cache.get(ENGINE_ID)?.let { existing ->
                OsmiumNotificationBridge.attachToEngine(context.applicationContext, existing)
                return existing
            }
            synchronized(engineLock) {
                cache.get(ENGINE_ID)?.let { existing ->
                    OsmiumNotificationBridge.attachToEngine(context.applicationContext, existing)
                    return existing
                }
                val appCtx = context.applicationContext
                val engine = FlutterEngine(appCtx)
                OsmiumNotificationBridge.attachToEngine(appCtx, engine)
                engine.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint.createDefault()
                )
                cache.put(ENGINE_ID, engine)
                return engine
            }
        }

        fun ensureFlutterEngineAsync(context: Context) {
            val appCtx = context.applicationContext
            if (Looper.myLooper() == Looper.getMainLooper()) {
                try {
                    ensureFlutterEngine(appCtx)
                } catch (_: Exception) {
                }
            } else {
                mainHandler.post {
                    try {
                        ensureFlutterEngine(appCtx)
                    } catch (_: Exception) {
                    }
                }
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        OsmiumNotificationBridge.ensureMirroredChannel(this)
        val previousHandler = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            try {
                filesDir.resolve("jvm-crash.log").writeText(
                    "[${Date()}] Thread=${thread.name}\n${error.stackTraceToString()}"
                )
            } catch (_: Exception) {
                // Keep the original exception when local logging fails.
            } finally {
                if (previousHandler != null) {
                    previousHandler.uncaughtException(thread, error)
                } else {
                    Process.killProcess(Process.myPid())
                    exitProcess(10)
                }
            }
        }
    }
}
