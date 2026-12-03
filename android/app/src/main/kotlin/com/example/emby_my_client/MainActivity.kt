package com.example.emby_my_client

import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.res.Configuration
import android.graphics.drawable.Icon
import android.os.Handler
import android.os.Looper
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.util.Rational
import java.io.File
import kotlin.math.roundToInt
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "emby_my_client/picture_in_picture"
        private const val ACTION_TOGGLE = "emby_my_client.PIP_TOGGLE"
        private const val ACTION_CLOSE = "emby_my_client.PIP_CLOSE"
        private const val ACTION_BACK = "emby_my_client.PIP_BACK"
        private const val ACTION_FORWARD = "emby_my_client.PIP_FORWARD"
        private const val SUBTITLE_REQUEST = 6130
    }

    private var channel: MethodChannel? = null
    private var updates: AppUpdateChannel? = null
    private var diagnostics: DiagnosticExportChannel? = null
    private var isPlaying = false
    private var automaticPip = false
    private var backgroundAudio = false
    private var playbackAspect = 16.0 / 9.0
    private var resumed = false
    private var pipModeGeneration = 0
    private var wasInPip = false
    private var pendingSubtitle: MethodChannel.Result? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val pipReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                ACTION_TOGGLE -> channel?.invokeMethod("pipAction", "toggle")
                ACTION_BACK -> channel?.invokeMethod("pipAction", "back")
                ACTION_FORWARD -> channel?.invokeMethod("pipAction", "forward")
                ACTION_CLOSE -> {
                    channel?.invokeMethod("pipAction", "close")
                    moveTaskToBack(true)
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val filter = IntentFilter().apply {
            addAction(ACTION_TOGGLE)
            addAction(ACTION_CLOSE)
            addAction(ACTION_BACK)
            addAction(ACTION_FORWARD)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(pipReceiver, filter, RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            registerReceiver(pipReceiver, filter)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        updates = AppUpdateChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        diagnostics = DiagnosticExportChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        channel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            CHANNEL,
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "isSupported" -> result.success(
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O,
                    )
                    "isActive" -> result.success(
                        Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && isInPictureInPictureMode,
                    )
                    "enter" -> {
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                            result.success(false)
                        } else {
                            result.success(
                                enterPictureInPictureMode(buildPipParams()),
                            )
                        }
                    }
                    "updatePlaying" -> {
                        isPlaying = call.arguments as? Boolean ?: false
                        updatePipParams()
                        updateBackgroundService()
                        result.success(null)
                    }
                    "configurePlayback" -> {
                        val ending = call.argument<Boolean>("ending") == true
                        if (ending) isPlaying = false
                        automaticPip = call.argument<Boolean>("automatic") == true
                        backgroundAudio = call.argument<Boolean>("backgroundAudio") == true
                        playbackAspect = call.argument<Number>("aspect")?.toDouble()
                            ?.takeIf { it.isFinite() && it > 0 } ?: 16.0 / 9.0
                        updatePipParams()
                        updateBackgroundService()
                        if (ending &&
                            Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && isInPictureInPictureMode
                        ) {
                            moveTaskToBack(true)
                        }
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        PlaybackNotificationService.onAction = { action ->
            channel?.invokeMethod("pipAction", action)
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "emby_my_client/player_presentation")
            .setMethodCallHandler { call, result ->
                if (call.method == "pickSubtitle") {
                    pickSubtitle(result)
                } else {
                    result.notImplemented()
                }
            }
    }

    private fun updatePipParams() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        try {
            setPictureInPictureParams(buildPipParams())
        } catch (_: IllegalStateException) {
            // The activity may be finishing while the previous frame reports playing.
        }
    }

    private fun updateBackgroundService() {
        val intent = Intent(this, PlaybackNotificationService::class.java)
            .putExtra("playing", isPlaying)
        if (!backgroundAudio) {
            stopService(intent)
            return
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
        } catch (_: IllegalStateException) {
            // Android can deny starting a foreground service after the task leaves.
        }
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        pipModeGeneration++
    }

    override fun onPause() {
        resumed = false
        super.onPause()
    }

    override fun onUserLeaveHint() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && automaticPip && isPlaying && !wasInPip) {
            channel?.invokeMethod("pipAutoEntering", null)
        }
        super.onUserLeaveHint()
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        val leftPip = wasInPip && !isInPictureInPictureMode
        wasInPip = isInPictureInPictureMode
        val transition = ++pipModeGeneration
        channel?.invokeMethod("pipModeChanged", isInPictureInPictureMode)
        if (leftPip) {
            mainHandler.postDelayed({
                if (transition == pipModeGeneration && !resumed && !wasInPip && !isChangingConfigurations) {
                    channel?.invokeMethod("pipAction", "close")
                }
            }, 450)
        }
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        PlaybackNotificationService.onAction = null
        stopService(Intent(this, PlaybackNotificationService::class.java))
        pendingSubtitle?.success(null)
        pendingSubtitle = null
        diagnostics?.close()
        diagnostics = null
        updates?.close()
        updates = null
        try {
            unregisterReceiver(pipReceiver)
        } catch (_: IllegalArgumentException) {
        }
        channel = null
        super.onDestroy()
    }

    @Deprecated("Activity result bridge retained for FlutterActivity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == SUBTITLE_REQUEST) {
            val result = pendingSubtitle
            pendingSubtitle = null
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null) {
                result?.success(null)
                return
            }
            try {
                val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                    ?.use { if (it.moveToFirst()) it.getString(0) else null }
                val extension = name?.substringAfterLast('.', "")?.lowercase()
                if (extension !in setOf("srt", "ass")) {
                    result?.error("SUBTITLE_FORMAT", "Choose an SRT or ASS file.", null)
                    return
                }
                val file = File.createTempFile("emby-subtitle-", ".$extension", cacheDir)
                try {
                    contentResolver.openInputStream(uri)?.use { input ->
                        file.outputStream().use { output ->
                            val buffer = ByteArray(8192)
                            var remaining = 10 * 1024 * 1024
                            while (true) {
                                val count = input.read(buffer)
                                if (count < 0) break
                                remaining -= count
                                if (remaining < 0) error("Subtitle exceeds import size")
                                output.write(buffer, 0, count)
                            }
                        }
                    } ?: error("Subtitle cannot be read")
                    result?.success(file.absolutePath)
                } catch (error: Exception) {
                    file.delete()
                    throw error
                }
            } catch (_: Exception) {
                result?.error("SUBTITLE_READ", "The subtitle could not be opened.", null)
            }
            return
        }
        if (diagnostics?.onActivityResult(requestCode, resultCode, data) == true) return
        super.onActivityResult(requestCode, resultCode, data)
    }

    @Suppress("DEPRECATION")
    private fun pickSubtitle(result: MethodChannel.Result) {
        if (pendingSubtitle != null) {
            result.error("SUBTITLE_BUSY", "A subtitle picker is already open.", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
            .setType("*/*")
        pendingSubtitle = result
        try {
            startActivityForResult(intent, SUBTITLE_REQUEST)
        } catch (_: Exception) {
            pendingSubtitle = null
            result.error("SUBTITLE_PICK", "The subtitle picker could not be opened.", null)
        }
    }

    private fun buildPipParams(): PictureInPictureParams {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            throw IllegalStateException("Picture-in-picture requires Android 8.0")
        }
        val toggleIcon = if (isPlaying) {
            android.R.drawable.ic_media_pause
        } else {
            android.R.drawable.ic_media_play
        }
        val toggleTitle = if (isPlaying) "暂停" else "播放"
        val ratio = playbackAspect.coerceIn(0.419, 2.39)
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(Rational((ratio * 10_000).roundToInt(), 10_000))
            .setActions(
                listOf(
                    remoteAction(ACTION_BACK, android.R.drawable.ic_media_rew, "快退", 3),
                    remoteAction(
                        ACTION_TOGGLE,
                        toggleIcon,
                        toggleTitle,
                        1,
                    ),
                    remoteAction(ACTION_FORWARD, android.R.drawable.ic_media_ff, "快进", 4),
                ),
            )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(automaticPip && isPlaying && !wasInPip)
        }
        return builder.build()
    }

    private fun remoteAction(
        action: String,
        iconResource: Int,
        title: String,
        requestCode: Int,
    ): RemoteAction {
        val intent = Intent(action).setPackage(packageName)
        val pendingIntent = PendingIntent.getBroadcast(
            this,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        return RemoteAction(
            Icon.createWithResource(this, iconResource),
            title,
            title,
            pendingIntent,
        )
    }
}
