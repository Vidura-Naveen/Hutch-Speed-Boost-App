package com.hutch.hutch_boost

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    private var methodChannel: MethodChannel? = null
    private var eventChannel: EventChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        methodChannel = MethodChannel(messenger, METHOD_CHANNEL).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        BoostService.start(
                            applicationContext,
                            call.argument<String>("url") ?: BoostState.DEFAULT_URL,
                            call.argument<Int>("intervalSeconds") ?: BoostState.DEFAULT_INTERVAL,
                            call.argument<String>("screenOffMode") ?: BoostState.MODE_PAUSE,
                            call.argument<Int>("sessionLimitMinutes")
                                ?: BoostState.DEFAULT_SESSION_LIMIT_MINUTES
                        )
                        result.success(true)
                    }

                    "stop" -> {
                        BoostService.stop(applicationContext)
                        result.success(true)
                    }

                    "updateConfig" -> {
                        BoostService.updateConfig(
                            applicationContext,
                            call.argument<String>("url") ?: BoostState.targetUrl,
                            call.argument<Int>("intervalSeconds") ?: BoostState.intervalSeconds,
                            call.argument<String>("screenOffMode") ?: BoostState.screenOffMode,
                            call.argument<Int>("sessionLimitMinutes")
                                ?: BoostState.sessionLimitMinutes
                        )
                        result.success(true)
                    }

                    "status" ->
                        result.success(BoostState.snapshot(SystemClock.elapsedRealtime()))

                    "resetStats" -> {
                        BoostState.resetStats()
                        BoostState.emitState(SystemClock.elapsedRealtime())
                        result.success(true)
                    }

                    // Real minimize: keeps the activity alive in Recents instead of
                    // finishing it the way SystemNavigator.pop() does.
                    "moveToBackground" -> result.success(moveTaskToBack(true))

                    // Real exit: drops the task from Recents too, so "Stop & Exit"
                    // leaves nothing of the app behind.
                    "exitApp" -> {
                        result.success(true)
                        finishAndRemoveTask()
                    }

                    "isIgnoringBatteryOptimizations" ->
                        result.success(isIgnoringBatteryOptimizations())

                    "openBatteryOptimizationSettings" -> {
                        openBatteryOptimizationSettings()
                        result.success(true)
                    }

                    else -> result.notImplemented()
                }
            }
        }

        eventChannel = EventChannel(messenger, EVENT_CHANNEL).also { channel ->
            channel.setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    BoostState.attachSink(events)
                    BoostState.emitState(SystemClock.elapsedRealtime())
                }

                override fun onCancel(arguments: Any?) {
                    BoostState.attachSink(null)
                }
            })
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        BoostState.attachSink(null)
        methodChannel?.setMethodCallHandler(null)
        eventChannel?.setStreamHandler(null)
        methodChannel = null
        eventChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        return pm.isIgnoringBatteryOptimizations(packageName)
    }

    private fun openBatteryOptimizationSettings() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        // The per-app dialog needs REQUEST_IGNORE_BATTERY_OPTIMIZATIONS; if the OEM
        // blocks it, fall back to the system-wide list, which always resolves.
        val direct = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
            .setData(Uri.parse("package:$packageName"))
        try {
            startActivity(direct)
        } catch (e: Exception) {
            try {
                startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
            } catch (_: Exception) {
            }
        }
    }

    companion object {
        private const val METHOD_CHANNEL = "com.hutch.hutch_boost/boost"
        private const val EVENT_CHANNEL = "com.hutch.hutch_boost/boost_events"
    }
}
