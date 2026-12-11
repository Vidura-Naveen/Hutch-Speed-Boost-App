package com.hutch.hutch_boost

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.TimeUnit
import kotlin.math.min

/**
 * Keep-alive foreground service.
 *
 * Scheduling is chosen per situation, because that is where nearly all of the battery
 * cost lives:
 *
 *  - Screen on                   -> plain [Handler] loop. The CPU is awake anyway, so
 *                                   these pings are close to free.
 *  - Screen off, interval > 60s  -> [AlarmManager] tick with a short timed wakelock
 *                                   around each ping. The CPU sleeps in between.
 *  - Screen off, interval <= 60s -> [Handler] loop with a held wakelock. Needed for a
 *                                   tethering session, where a dozing CPU would stall
 *                                   the pings entirely. Bounded by the session limit.
 *
 * Nothing holds a wakelock while paused, there is no watchdog alarm, and every boost
 * has an automatic stop time.
 */
class BoostService : Service() {

    private lateinit var notificationManager: NotificationManager
    private var pingThread: HandlerThread? = null
    private var pingHandler: Handler? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile private var failStreak = 0
    private var lastNotificationText = ""
    private var lastNotificationAt = 0L
    private var wakeLock: PowerManager.WakeLock? = null

    private val pingRunnable = Runnable { runPing(fromAlarm = false) }

    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_ON -> onScreenStateChanged(true)
                Intent.ACTION_SCREEN_OFF -> onScreenStateChanged(false)
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        createNotificationChannel()

        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
        }
        // Screen on/off are protected system broadcasts, but API 34+ wants the
        // export intent stated explicitly rather than inferred.
        ContextCompat.registerReceiver(
            this, screenReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED
        )

        val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
        BoostState.screenOn = powerManager.isInteractive

        pingThread = HandlerThread("hutch-boost-ping").also {
            it.start()
            pingHandler = Handler(it.looper)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Always go foreground first: Android gives us only a few seconds after
        // startForegroundService() before it kills the process with ANR.
        startForegroundCompat()

        when (intent?.action) {
            BoostState.ACTION_STOP -> {
                stopBoost()
                return START_NOT_STICKY
            }

            BoostState.ACTION_TICK -> {
                if (BoostState.running) {
                    runPing(fromAlarm = true)
                } else {
                    BoostAlarmReceiver.releaseWakeLock()
                    stopBoost()
                    return START_NOT_STICKY
                }
            }

            BoostState.ACTION_UPDATE_CONFIG -> {
                readConfig(intent)
                persistConfig(running = true)
                reschedule(immediate = true)
                emitState()
            }

            else -> {
                // ACTION_START, or a system restart with a null intent.
                if (intent != null) readConfig(intent) else restoreConfig()
                BoostState.running = true
                BoostState.sessionStartedAt = SystemClock.elapsedRealtime()
                persistConfig(running = true)
                failStreak = 0
                refreshHotspotState()
                reschedule(immediate = true)
                emitState()
            }
        }

        // START_STICKY so the OS brings the service back if it is killed for memory,
        // but only while the user actually wants it running (stopSelf clears this).
        return START_STICKY
    }

    private fun emitState() = BoostState.emitState(SystemClock.elapsedRealtime())

    // ---------------------------------------------------------------- config

    private fun readConfig(intent: Intent) {
        BoostState.targetUrl = intent.getStringExtra(BoostState.KEY_URL)
            ?: BoostState.targetUrl
        BoostState.intervalSeconds = intent
            .getIntExtra(BoostState.KEY_INTERVAL, BoostState.intervalSeconds)
            .coerceIn(5, 600)
        BoostState.screenOffMode = intent.getStringExtra(BoostState.KEY_SCREEN_OFF_MODE)
            ?: BoostState.screenOffMode
        BoostState.sessionLimitMinutes = intent
            .getIntExtra(BoostState.KEY_SESSION_LIMIT, BoostState.sessionLimitMinutes)
            .coerceIn(0, BoostState.MAX_SESSION_LIMIT_MINUTES)
    }

    private fun restoreConfig() {
        val prefs = getSharedPreferences(BoostState.PREFS, Context.MODE_PRIVATE)
        BoostState.targetUrl = prefs.getString(BoostState.KEY_URL, BoostState.DEFAULT_URL)
            ?: BoostState.DEFAULT_URL
        BoostState.intervalSeconds =
            prefs.getInt(BoostState.KEY_INTERVAL, BoostState.DEFAULT_INTERVAL).coerceIn(5, 600)
        BoostState.screenOffMode =
            prefs.getString(BoostState.KEY_SCREEN_OFF_MODE, BoostState.MODE_HOTSPOT)
                ?: BoostState.MODE_HOTSPOT
        BoostState.sessionLimitMinutes = prefs
            .getInt(BoostState.KEY_SESSION_LIMIT, BoostState.DEFAULT_SESSION_LIMIT_MINUTES)
            .coerceIn(0, BoostState.MAX_SESSION_LIMIT_MINUTES)
    }

    private fun persistConfig(running: Boolean) {
        getSharedPreferences(BoostState.PREFS, Context.MODE_PRIVATE).edit()
            .putString(BoostState.KEY_URL, BoostState.targetUrl)
            .putInt(BoostState.KEY_INTERVAL, BoostState.intervalSeconds)
            .putString(BoostState.KEY_SCREEN_OFF_MODE, BoostState.screenOffMode)
            .putInt(BoostState.KEY_SESSION_LIMIT, BoostState.sessionLimitMinutes)
            .putBoolean(BoostState.KEY_WAS_RUNNING, running)
            .apply()
    }

    // ------------------------------------------------------------ scheduling

    private fun onScreenStateChanged(on: Boolean) {
        if (BoostState.screenOn == on) return
        BoostState.screenOn = on
        if (!BoostState.running) return
        failStreak = 0
        // The hotspot may have come up or gone down while we were not looking.
        refreshHotspotState()
        reschedule(immediate = on)
        emitState()
    }

    private fun refreshHotspotState() {
        BoostState.hotspotActive = TetherDetector.isTethering()
    }

    /**
     * Why the keep-alive should not be sending pings right now, or null when it
     * should carry on.
     */
    private fun pauseReasonOrNull(): String? {
        if (BoostState.screenOn) return null
        return when (BoostState.screenOffMode) {
            BoostState.MODE_ALWAYS -> null
            BoostState.MODE_HOTSPOT ->
                if (BoostState.hotspotActive) null else "Screen off, no hotspot - paused"
            else -> "Screen off - saving battery"
        }
    }

    /** Cancels any pending work and schedules the next ping for the current state. */
    private fun reschedule(immediate: Boolean) {
        pingHandler?.removeCallbacks(pingRunnable)
        cancelAlarm()

        if (!BoostState.running) {
            releaseWakeLock()
            return
        }

        if (sessionExpired()) {
            stopBoost(reason = "Stopped: ${sessionLimitLabel()} session limit reached")
            return
        }

        val pauseReason = pauseReasonOrNull()
        if (pauseReason != null) {
            BoostState.paused = true
            BoostState.pauseReason = pauseReason
            releaseWakeLock()
            updateNotification()
            return
        }

        BoostState.paused = false
        BoostState.pauseReason = ""

        val delay = if (immediate) 0L else nextDelayMs()

        if (needsHeldWakeLock()) {
            // Fast screen-off pings only land on time if the CPU stays up. Bounded by
            // the session limit and released the moment we pause or stop.
            acquireWakeLock()
            pingHandler?.postDelayed(pingRunnable, delay)
        } else {
            releaseWakeLock()
            if (BoostState.screenOn) {
                pingHandler?.postDelayed(pingRunnable, delay)
            } else {
                scheduleAlarm(delay)
            }
        }
        updateNotification()
    }

    /**
     * True when the screen is off and the interval is too short to survive the CPU
     * dozing between pings.
     */
    private fun needsHeldWakeLock(): Boolean =
        !BoostState.screenOn &&
            effectiveIntervalSeconds() <= BoostState.SLEEP_BETWEEN_PINGS_THRESHOLD

    /** The interval actually in force, after the mode-specific floor. */
    private fun effectiveIntervalSeconds(): Int = when {
        BoostState.screenOn -> BoostState.intervalSeconds
        BoostState.screenOffMode == BoostState.MODE_ALWAYS ->
            maxOf(BoostState.intervalSeconds, BoostState.ALWAYS_MIN_INTERVAL)
        // Hotspot mode honours the user's interval: there is a real client on the
        // other side that benefits from the connection staying warm.
        else -> BoostState.intervalSeconds
    }

    /** Backs off exponentially while pings keep failing, up to 8x, capped at 10 min. */
    private fun nextDelayMs(): Long {
        val multiplier = min(1 shl min(failStreak, 3), 8)
        return min(
            effectiveIntervalSeconds().toLong() * multiplier * 1000L,
            TimeUnit.MINUTES.toMillis(10)
        )
    }

    private fun sessionExpired(): Boolean =
        BoostState.sessionRemainingMs(SystemClock.elapsedRealtime()) == 0L

    private fun sessionLimitLabel(): String {
        val minutes = BoostState.sessionLimitMinutes
        return if (minutes >= 60) "${minutes / 60}h" else "${minutes}m"
    }

    private fun alarmIntent(): PendingIntent {
        val intent = Intent(this, BoostAlarmReceiver::class.java)
            .setAction(BoostState.ACTION_TICK)
        return PendingIntent.getBroadcast(
            this, 0, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    private fun scheduleAlarm(delayMs: Long) {
        val alarmManager = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        // setAndAllowWhileIdle lets Doze batch us instead of forcing an exact wakeup.
        // It is rate limited by the OS, which is what we want for the slow path.
        alarmManager.setAndAllowWhileIdle(
            AlarmManager.RTC_WAKEUP,
            System.currentTimeMillis() + delayMs,
            alarmIntent()
        )
    }

    private fun cancelAlarm() {
        val alarmManager = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        alarmManager.cancel(alarmIntent())
    }

    // ------------------------------------------------------------- wakelock

    private fun acquireWakeLock() {
        val existing = wakeLock
        if (existing != null && existing.isHeld) return

        val remaining = BoostState.sessionRemainingMs(SystemClock.elapsedRealtime())
        // Never unbounded, and never longer than what is left of the session, so a
        // crashed service cannot pin the CPU awake the way the old plugin did.
        val timeout = if (remaining >= 0) {
            min(remaining + 10_000L, TimeUnit.HOURS.toMillis(6))
        } else {
            TimeUnit.HOURS.toMillis(6)
        }

        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "hutch_boost:session")
            .apply {
                setReferenceCounted(false)
                acquire(timeout)
            }
        BoostState.holdingWakeLock = true
    }

    private fun releaseWakeLock() {
        try {
            wakeLock?.takeIf { it.isHeld }?.release()
        } catch (e: Exception) {
            Log.w(TAG, "wakelock release failed: ${e.message}")
        }
        wakeLock = null
        BoostState.holdingWakeLock = false
    }

    // ----------------------------------------------------------------- ping

    private fun runPing(fromAlarm: Boolean) {
        val handler = pingHandler
        if (handler == null || !BoostState.running) {
            BoostAlarmReceiver.releaseWakeLock()
            return
        }

        handler.post {
            try {
                if (!BoostState.running) return@post

                // Cheap enough to re-check every ping, and it is how a hotspot that
                // dropped mid-session gets noticed so we can pause.
                refreshHotspotState()

                if (!hasNetwork()) {
                    failStreak = min(failStreak + 1, 3)
                    recordPing(0, 0, false)
                } else {
                    val result = executeHead()
                    failStreak = if (result.success) 0 else min(failStreak + 1, 3)
                    recordPing(result.statusCode, result.latencyMs, result.success)
                }

                updateNotification()
            } finally {
                if (fromAlarm) BoostAlarmReceiver.releaseWakeLock()
                // Schedule the next tick after this one finishes so pings never overlap.
                if (BoostState.running) {
                    mainHandler.post { reschedule(immediate = false) }
                }
            }
        }
    }

    private class PingResult(val statusCode: Int, val latencyMs: Int, val success: Boolean)

    private fun executeHead(): PingResult {
        val start = SystemClock.elapsedRealtime()
        var connection: HttpURLConnection? = null
        return try {
            connection = (URL(BoostState.targetUrl).openConnection() as HttpURLConnection)
                .apply {
                    requestMethod = "HEAD"
                    connectTimeout = 5000
                    readTimeout = 5000
                    instanceFollowRedirects = true
                    setRequestProperty("User-Agent", "HutchBoost/1.0")
                    setRequestProperty("Accept-Encoding", "identity")
                }
            val statusCode = connection.responseCode
            // Anything the server answers proves the link is alive, but only a
            // non-error response counts as a healthy ping. The connection is left
            // undisconnected so it stays pooled for reuse - no fresh TCP+TLS
            // handshake on every single ping.
            PingResult(
                statusCode,
                (SystemClock.elapsedRealtime() - start).toInt(),
                statusCode in 100..399
            )
        } catch (e: Exception) {
            connection?.disconnect()
            PingResult(0, (SystemClock.elapsedRealtime() - start).toInt(), false)
        }
    }

    private fun hasNetwork(): Boolean {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        val caps = cm.getNetworkCapabilities(cm.activeNetwork ?: return false) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
    }

    private fun recordPing(statusCode: Int, latencyMs: Int, success: Boolean) {
        BoostState.totalPings += 1
        if (success) BoostState.successPings += 1 else BoostState.failedPings += 1
        BoostState.lastLatencyMs = latencyMs
        BoostState.lastStatusCode = statusCode

        BoostState.emit(
            mapOf(
                "type" to "ping",
                "timestamp" to System.currentTimeMillis(),
                "url" to BoostState.targetUrl,
                "statusCode" to statusCode,
                "latencyMs" to latencyMs,
                "success" to success,
                "totalPings" to BoostState.totalPings,
                "successPings" to BoostState.successPings,
                "failedPings" to BoostState.failedPings,
                "hotspotActive" to BoostState.hotspotActive,
                "sessionRemainingMs" to
                    BoostState.sessionRemainingMs(SystemClock.elapsedRealtime())
            )
        )
    }

    // --------------------------------------------------------- notification

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            BoostState.CHANNEL_ID,
            "Hutch Speed Boost",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "Keep-alive status"
            setShowBadge(false)
            enableVibration(false)
            enableLights(false)
            setSound(null, null)
        }
        notificationManager.createNotificationChannel(channel)
    }

    private fun buildNotification(text: String): Notification {
        val openIntent = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_NEW_TASK),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val stopIntent = PendingIntent.getService(
            this, 1,
            Intent(this, BoostService::class.java).setAction(BoostState.ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, BoostState.CHANNEL_ID)
            .setContentTitle("Hutch Boost")
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setSmallIcon(R.drawable.ic_stat_boost)
            .setOngoing(true)
            .setSilent(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setContentIntent(openIntent)
            .addAction(0, "Stop", stopIntent)
            .build()
    }

    private fun startForegroundCompat() {
        val notification = buildNotification(notificationText())
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    BoostState.NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                )
            } else {
                startForeground(BoostState.NOTIFICATION_ID, notification)
            }
        } catch (e: Exception) {
            // Most likely a missing POST_NOTIFICATIONS grant or a background start
            // restriction. Report it instead of dying silently.
            Log.w(TAG, "startForeground failed: ${e.message}")
            BoostState.running = false
            BoostState.paused = true
            BoostState.pauseReason = "Could not start foreground service"
            emitState()
            stopSelf()
        }
    }

    private fun notificationText(): String {
        if (!BoostState.running) return "Idle"

        val suffix = remainingLabel()?.let { " - $it left" } ?: ""
        if (BoostState.paused) return BoostState.pauseReason + suffix

        val head = when {
            BoostState.totalPings == 0 -> "Starting keep-alive..."
            BoostState.lastStatusCode > 0 ->
                "${BoostState.lastStatusCode} - ${BoostState.lastLatencyMs}ms - " +
                    "${BoostState.successPings}/${BoostState.totalPings} ok"
            else -> "No response - retrying"
        }
        val mode = if (!BoostState.screenOn && BoostState.hotspotActive) " - hotspot" else ""
        return head + mode + suffix
    }

    private fun remainingLabel(): String? {
        val remaining = BoostState.sessionRemainingMs(SystemClock.elapsedRealtime())
        if (remaining < 0) return null
        val minutes = TimeUnit.MILLISECONDS.toMinutes(remaining)
        return if (minutes >= 60) "${minutes / 60}h ${minutes % 60}m" else "${minutes}m"
    }

    private fun updateNotification() {
        val text = notificationText()
        val now = SystemClock.elapsedRealtime()
        // Redraw at most every 5s unless the text actually changed, so a 5s interval
        // does not turn into a notification-rebuild storm.
        if (text == lastNotificationText && now - lastNotificationAt < 5_000) return
        lastNotificationText = text
        lastNotificationAt = now
        try {
            notificationManager.notify(BoostState.NOTIFICATION_ID, buildNotification(text))
        } catch (e: Exception) {
            Log.w(TAG, "notify failed: ${e.message}")
        }
    }

    // ------------------------------------------------------------- shutdown

    private fun stopBoost(reason: String = "") {
        BoostState.running = false
        BoostState.paused = false
        BoostState.pauseReason = reason
        BoostState.sessionStartedAt = 0L
        pingHandler?.removeCallbacks(pingRunnable)
        cancelAlarm()
        releaseWakeLock()
        persistConfig(running = false)
        emitState()

        if (reason.isNotEmpty()) {
            // A session that ended on its own should not do so silently. Separate id
            // so it survives the ongoing notification being removed below.
            try {
                notificationManager.notify(
                    BoostState.NOTIFICATION_ID + 1,
                    NotificationCompat.Builder(this, BoostState.CHANNEL_ID)
                        .setContentTitle("Hutch Boost stopped")
                        .setContentText(reason)
                        .setSmallIcon(R.drawable.ic_stat_boost)
                        .setAutoCancel(true)
                        .setSilent(true)
                        .build()
                )
            } catch (e: Exception) {
                Log.w(TAG, "stop notice failed: ${e.message}")
            }
        }

        stopForegroundCompat()
        stopSelf()
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }

    /**
     * Android 15+ caps dataSync foreground services at 6 hours per day. When the
     * budget runs out we must stop within seconds or the OS crashes the process
     * with ForegroundServiceDidNotStopInTimeException.
     */
    override fun onTimeout(startId: Int) {
        handleTimeout()
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        handleTimeout()
    }

    private fun handleTimeout() {
        Log.w(TAG, "Foreground service timed out - stopping")
        stopBoost(reason = "Stopped: Android daily background limit reached")
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        pingHandler?.removeCallbacks(pingRunnable)
        cancelAlarm()
        releaseWakeLock()
        pingThread?.quitSafely()
        pingThread = null
        pingHandler = null
        try {
            unregisterReceiver(screenReceiver)
        } catch (_: IllegalArgumentException) {
        }
        BoostState.running = false
        BoostState.sessionStartedAt = 0L
        emitState()
        super.onDestroy()
    }

    /** The user swiped the app away. Keep boosting - that is the whole point. */
    override fun onTaskRemoved(rootIntent: Intent?) {
        super.onTaskRemoved(rootIntent)
    }

    companion object {
        private const val TAG = "BoostService"

        fun start(
            context: Context,
            url: String,
            intervalSeconds: Int,
            screenOffMode: String,
            sessionLimitMinutes: Int
        ) {
            context.startForegroundService(
                configIntent(context, BoostState.ACTION_START, url, intervalSeconds,
                    screenOffMode, sessionLimitMinutes)
            )
        }

        fun updateConfig(
            context: Context,
            url: String,
            intervalSeconds: Int,
            screenOffMode: String,
            sessionLimitMinutes: Int
        ) {
            if (!BoostState.running) return
            context.startForegroundService(
                configIntent(context, BoostState.ACTION_UPDATE_CONFIG, url, intervalSeconds,
                    screenOffMode, sessionLimitMinutes)
            )
        }

        private fun configIntent(
            context: Context,
            action: String,
            url: String,
            intervalSeconds: Int,
            screenOffMode: String,
            sessionLimitMinutes: Int
        ): Intent = Intent(context, BoostService::class.java)
            .setAction(action)
            .putExtra(BoostState.KEY_URL, url)
            .putExtra(BoostState.KEY_INTERVAL, intervalSeconds)
            .putExtra(BoostState.KEY_SCREEN_OFF_MODE, screenOffMode)
            .putExtra(BoostState.KEY_SESSION_LIMIT, sessionLimitMinutes)

        fun stop(context: Context) {
            // Flip the flag before the intent so an in-flight ping bails out early.
            BoostState.running = false
            val intent = Intent(context, BoostService::class.java)
                .setAction(BoostState.ACTION_STOP)
            try {
                context.startService(intent)
            } catch (e: Exception) {
                // Service was not running; nothing to stop.
                context.stopService(Intent(context, BoostService::class.java))
            }
        }
    }
}

/** Delivers the slow screen-off keep-alive tick and holds a wakelock across it. */
class BoostAlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (!BoostState.running) return
        acquireWakeLock(context)
        try {
            context.startForegroundService(
                Intent(context, BoostService::class.java).setAction(BoostState.ACTION_TICK)
            )
        } catch (e: Exception) {
            releaseWakeLock()
        }
    }

    companion object {
        private const val TAG = "BoostAlarmReceiver"
        private var wakeLock: PowerManager.WakeLock? = null

        @Synchronized
        fun acquireWakeLock(context: Context) {
            if (wakeLock?.isHeld == true) return
            val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = pm.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "hutch_boost:ping"
            ).apply {
                setReferenceCounted(false)
                // Hard timeout so a hung ping can never pin the CPU awake.
                acquire(20_000L)
            }
        }

        @Synchronized
        fun releaseWakeLock() {
            try {
                wakeLock?.takeIf { it.isHeld }?.release()
            } catch (e: Exception) {
                Log.w(TAG, "wakelock release failed: ${e.message}")
            }
            wakeLock = null
        }
    }
}
