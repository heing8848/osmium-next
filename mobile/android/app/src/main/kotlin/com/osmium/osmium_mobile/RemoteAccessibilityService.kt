package com.osmium.osmium_mobile

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.DisplayMetrics
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

class RemoteAccessibilityService : AccessibilityService() {
    companion object {
        @Volatile
        var instance: RemoteAccessibilityService? = null
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastNormX = 0.5f
    private var lastNormY = 0.5f
    private var leftButtonDown = false
    private var dragStartX = 0f
    private var dragStartY = 0f
    private var dragStartMs = 0L

    private val activeTouchStart = HashMap<Int, Pair<Float, Float>>()
    private val activeTouchLast = HashMap<Int, Pair<Float, Float>>()
    private val activeTouchDownMs = HashMap<Int, Long>()

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        if (instance === this) instance = null
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
    }

    override fun onInterrupt() {
    }

    private fun getScreenDimensions(): Pair<Float, Float> {
        val wm = getSystemService(WINDOW_SERVICE) as? WindowManager
        if (wm != null) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val b = wm.maximumWindowMetrics.bounds
                if (b.width() > 0 && b.height() > 0) {
                    return Pair(b.width().toFloat(), b.height().toFloat())
                }
            } else {
                val dm = DisplayMetrics()
                @Suppress("DEPRECATION")
                wm.defaultDisplay?.getRealMetrics(dm)
                if (dm.widthPixels > 0 && dm.heightPixels > 0) {
                    return Pair(dm.widthPixels.toFloat(), dm.heightPixels.toFloat())
                }
            }
        }
        return Pair(1080f, 2400f)
    }

    fun handleInputJson(rawJson: String) {
        if (rawJson.isEmpty()) return
        mainHandler.post {
            try {
                val obj = JSONObject(rawJson)
                when (obj.optString("k")) {
                    "mm" -> handleMouseMove(obj)
                    "mb" -> handleMouseButton(obj)
                    "mw" -> handleMouseWheel(obj)
                    "tc" -> handleTouch(obj)
                    "ky" -> handleKey(obj)
                    "tx" -> handleUnicodeText(obj.optString("t"))
                }
            } catch (_: Exception) {
            }
        }
    }

    private fun handleMouseMove(obj: JSONObject) {
        val isAbs = obj.optInt("a", 1) != 0
        val x = obj.optDouble("x", 0.5).toFloat()
        val y = obj.optDouble("y", 0.5).toFloat()
        if (isAbs) {
            lastNormX = x.coerceIn(0f, 1f)
            lastNormY = y.coerceIn(0f, 1f)
        } else {
            val (w, h) = getScreenDimensions()
            lastNormX = (lastNormX + x / max(1f, w)).coerceIn(0f, 1f)
            lastNormY = (lastNormY + y / max(1f, h)).coerceIn(0f, 1f)
        }
    }

    private fun handleMouseButton(obj: JSONObject) {
        val button = obj.optInt("b", 1)
        val isDown = obj.optInt("d", 0) != 0
        val (w, h) = getScreenDimensions()
        val px = (lastNormX * w).coerceIn(1f, max(1f, w - 1f))
        val py = (lastNormY * h).coerceIn(1f, max(1f, h - 1f))

        // Right click = Android Back, Middle click = Android Home, X1 = Back, X2 = Recents
        if (button == 3 || button == 4) {
            if (isDown) performGlobalAction(GLOBAL_ACTION_BACK)
            return
        }
        if (button == 2) {
            if (isDown) performGlobalAction(GLOBAL_ACTION_HOME)
            return
        }
        if (button == 5) {
            if (isDown) performGlobalAction(GLOBAL_ACTION_RECENTS)
            return
        }

        if (button != 1) return
        if (isDown) {
            leftButtonDown = true
            dragStartX = px
            dragStartY = py
            dragStartMs = System.currentTimeMillis()
        } else if (leftButtonDown) {
            leftButtonDown = false
            val dist = abs(px - dragStartX) + abs(py - dragStartY)
            val elapsed = (System.currentTimeMillis() - dragStartMs).coerceIn(30L, 900L)
            if (dist < 18f) {
                dispatchTap(px, py, if (elapsed >= 450L) elapsed else 55L)
            } else {
                dispatchSwipe(dragStartX, dragStartY, px, py, elapsed.coerceIn(90L, 600L))
            }
        }
    }

    private fun handleMouseWheel(obj: JSONObject) {
        val dy = obj.optInt("dy", 0)
        if (dy == 0) return
        val (w, h) = getScreenDimensions()
        val cx = (lastNormX * w).coerceIn(w * 0.1f, w * 0.9f)
        val cy = (lastNormY * h).coerceIn(h * 0.25f, h * 0.75f)
        val delta = (h * 0.18f) * (if (dy > 0) 1f else -1f)
        val endY = (cy + delta).coerceIn(h * 0.08f, h * 0.92f)
        dispatchSwipe(cx, cy, cx, endY, 180L)
    }

    private fun handleTouch(obj: JSONObject) {
        val arr = obj.optJSONArray("c") ?: return
        val (w, h) = getScreenDimensions()
        for (i in 0 until arr.length()) {
            val c = arr.optJSONObject(i) ?: continue
            val id = c.optInt("i", 0)
            val phase = c.optInt("p", 0)
            val px = (c.optDouble("x", 0.5).toFloat().coerceIn(0f, 1f) * w).coerceIn(1f, max(1f, w - 1f))
            val py = (c.optDouble("y", 0.5).toFloat().coerceIn(0f, 1f) * h).coerceIn(1f, max(1f, h - 1f))
            when (phase) {
                1 -> { // Down
                    activeTouchStart[id] = Pair(px, py)
                    activeTouchLast[id] = Pair(px, py)
                    activeTouchDownMs[id] = System.currentTimeMillis()
                }
                2 -> { // Move
                    activeTouchLast[id] = Pair(px, py)
                }
                3 -> { // Up
                    val start = activeTouchStart.remove(id) ?: Pair(px, py)
                    activeTouchLast.remove(id)
                    val downMs = activeTouchDownMs.remove(id) ?: System.currentTimeMillis()
                    val dist = abs(px - start.first) + abs(py - start.second)
                    val dur = (System.currentTimeMillis() - downMs).coerceIn(35L, 800L)
                    if (dist < 18f) {
                        dispatchTap(px, py, if (dur >= 450L) dur else 55L)
                    } else {
                        dispatchSwipe(start.first, start.second, px, py, dur.coerceIn(90L, 550L))
                    }
                }
                4 -> { // Cancel
                    activeTouchStart.remove(id)
                    activeTouchLast.remove(id)
                    activeTouchDownMs.remove(id)
                }
            }
        }
    }

    private fun handleKey(obj: JSONObject) {
        val vk = obj.optInt("vk", 0)
        val isDown = obj.optInt("d", 0) != 0
        if (!isDown) return
        when (vk) {
            0x1B -> performGlobalAction(GLOBAL_ACTION_BACK) // Esc -> Back
            0x5B, 0x5C -> performGlobalAction(GLOBAL_ACTION_HOME) // Win -> Home
            0x08 -> deleteOneCharInFocusedNode() // Backspace
            0x0D -> submitOrNewlineInFocusedNode() // Enter
            0x26 -> scrollByRatio(0.22f) // Up arrow
            0x28 -> scrollByRatio(-0.22f) // Down arrow
            0x21 -> scrollByRatio(0.45f) // PageUp
            0x22 -> scrollByRatio(-0.45f) // PageDown
        }
    }

    private fun scrollByRatio(ratio: Float) {
        val (w, h) = getScreenDimensions()
        val cx = w * 0.5f
        val startY = h * 0.5f
        val endY = (startY + h * ratio).coerceIn(h * 0.1f, h * 0.9f)
        dispatchSwipe(cx, startY, cx, endY, 180L)
    }

    private fun handleUnicodeText(text: String) {
        if (text.isEmpty()) return
        val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return
        try {
            val existing = if (focused.text != null && !focused.isShowingHintText) {
                focused.text.toString()
            } else {
                ""
            }
            val args = Bundle().apply {
                putCharSequence(
                    AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                    existing + text
                )
            }
            focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        } finally {
            @Suppress("DEPRECATION")
            focused.recycle()
        }
    }

    private fun deleteOneCharInFocusedNode() {
        val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return
        try {
            val existing = if (focused.text != null && !focused.isShowingHintText) {
                focused.text.toString()
            } else {
                ""
            }
            if (existing.isEmpty()) return
            val next = existing.substring(0, existing.length - 1)
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, next)
            }
            focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        } finally {
            @Suppress("DEPRECATION")
            focused.recycle()
        }
    }

    private fun submitOrNewlineInFocusedNode() {
        val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                focused.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
            }
        } finally {
            @Suppress("DEPRECATION")
            focused.recycle()
        }
    }

    private fun dispatchTap(x: Float, y: Float, durationMs: Long) {
        val path = Path().apply { moveTo(x, y) }
        val stroke = GestureDescription.StrokeDescription(path, 0L, min(durationMs, 1000L))
        dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), null, null)
    }

    private fun dispatchSwipe(x1: Float, y1: Float, x2: Float, y2: Float, durationMs: Long) {
        val path = Path().apply {
            moveTo(x1, y1)
            lineTo(x2, y2)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, durationMs.coerceIn(60L, 900L))
        dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), null, null)
    }
}
