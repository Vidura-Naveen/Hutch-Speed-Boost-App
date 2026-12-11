package com.hutch.hutch_boost

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel

/**
 * Process-wide state shared between [BoostService] and [MainActivity].
 *
 * The service and the Flutter UI live in the same process, so a plain singleton is
 * enough - no IPC, no serialization. The UI may come and go while the service keeps
 * running, so the service always owns the authoritative numbers and the UI just
 * mirrors whatever it reads here.
 */
object BoostState {
    const val CHANNEL_ID = "hutch_boost_channel"
    const val NOTIFICATION_ID = 888

    const val ACTION_START = "com.hutch.hutch_boost.START"
    const val ACTION_STOP = "com.hutch.hutch_boost.STOP"
    const val ACTION_TICK = "com.hutch.hutch_boost.TICK"
    const val ACTION_UPDATE_CONFIG = "com.hutch.hutch_boost.UPDATE_CONFIG"

    const val PREFS = "hutch_boost_prefs"
    const val KEY_URL = "target_url"
    const val KEY_INTERVAL = "interval_seconds"
    const val KEY_SCREEN_OFF_MODE = "screen_off_mode"
    const val KEY_SESSION_LIMIT = "session_limit_minutes"
    const val KEY_WAS_RUNNING = "was_running"

    const val DEFAULT_URL = "https://oneapp.hutch.lk"
    const val DEFAULT_INTERVAL = 30

    /** Screen off: stop pinging entirely. Cheapest option. */
    const val MODE_PAUSE = "pause"

    /**
     * Screen off: keep pinging at the full interval, but only while a hotspot or USB
     * tether is actually up. There is a real consumer on the other side then, and the
     * Wi-Fi AP already costs far more power than our wakelock does.
     */
    const val MODE_HOTSPOT = "hotspot"

    /** Screen off: keep pinging regardless, throttled to [ALWAYS_MIN_INTERVAL]. */
    const val MODE_ALWAYS = "always"

    /**
     * Floor for MODE_ALWAYS. With nothing consuming the connection, waking the radio
     * faster than this is pure battery burn.
     */
    const val ALWAYS_MIN_INTERVAL = 60

    /**
     * Above this interval the CPU is allowed to sleep between pings (AlarmManager).
     * At or below it we must hold a wakelock, or postDelayed simply will not fire on
     * time once the device dozes.
     */
    const val SLEEP_BETWEEN_PINGS_THRESHOLD = 60

    const val DEFAULT_SESSION_LIMIT_MINUTES = 120

    /**
     * Android 15+ stops a dataSync foreground service after 6 hours in any 24h
     * window, so there is no point offering a longer session than that.
     */
    const val MAX_SESSION_LIMIT_MINUTES = 360

    @Volatile var running: Boolean = false
    @Volatile var paused: Boolean = false
    @Volatile var pauseReason: String = ""

    @Volatile var targetUrl: String = DEFAULT_URL
    @Volatile var intervalSeconds: Int = DEFAULT_INTERVAL
    @Volatile var screenOffMode: String = MODE_HOTSPOT
    @Volatile var sessionLimitMinutes: Int = DEFAULT_SESSION_LIMIT_MINUTES

    /** elapsedRealtime() when the current boost started; 0 when idle. */
    @Volatile var sessionStartedAt: Long = 0L

    @Volatile var hotspotActive: Boolean = false
    @Volatile var screenOn: Boolean = true
    @Volatile var holdingWakeLock: Boolean = false

    @Volatile var totalPings: Int = 0
    @Volatile var successPings: Int = 0
    @Volatile var failedPings: Int = 0
    @Volatile var lastLatencyMs: Int = 0
    @Volatile var lastStatusCode: Int = 0

    private val mainHandler = Handler(Looper.getMainLooper())

    /** Set by [MainActivity] while the UI is attached; null whenever the UI is gone. */
    @Volatile private var sink: EventChannel.EventSink? = null

    fun attachSink(newSink: EventChannel.EventSink?) {
        sink = newSink
    }

    fun resetStats() {
        totalPings = 0
        successPings = 0
        failedPings = 0
        lastLatencyMs = 0
        lastStatusCode = 0
    }

    /** Milliseconds left in the session, or -1 when there is no limit. */
    fun sessionRemainingMs(nowElapsed: Long): Long {
        if (sessionLimitMinutes <= 0 || sessionStartedAt == 0L) return -1L
        val limit = sessionLimitMinutes * 60_000L
        return (sessionStartedAt + limit - nowElapsed).coerceAtLeast(0L)
    }

    fun snapshot(nowElapsed: Long): HashMap<String, Any> = hashMapOf(
        "running" to running,
        "paused" to paused,
        "pauseReason" to pauseReason,
        "targetUrl" to targetUrl,
        "intervalSeconds" to intervalSeconds,
        "screenOffMode" to screenOffMode,
        "sessionLimitMinutes" to sessionLimitMinutes,
        "sessionRemainingMs" to sessionRemainingMs(nowElapsed),
        "hotspotActive" to hotspotActive,
        "screenOn" to screenOn,
        "holdingWakeLock" to holdingWakeLock,
        "totalPings" to totalPings,
        "successPings" to successPings,
        "failedPings" to failedPings,
        "lastLatencyMs" to lastLatencyMs,
        "lastStatusCode" to lastStatusCode
    )

    /** Emits an event to the Flutter UI. Safe to call from any thread; a no-op if no UI. */
    fun emit(event: Map<String, Any>) {
        val target = sink ?: return
        mainHandler.post {
            // The UI may have detached between the null-check and this callback.
            try {
                target.success(event)
            } catch (_: Exception) {
            }
        }
    }

    fun emitState(nowElapsed: Long) {
        val event = snapshot(nowElapsed)
        event["type"] = "state"
        emit(event)
    }
}
