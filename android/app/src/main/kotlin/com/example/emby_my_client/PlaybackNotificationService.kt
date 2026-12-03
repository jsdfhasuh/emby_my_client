package com.example.emby_my_client

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.IBinder

/** Gives Android media controls access to the existing Flutter player. */
class PlaybackNotificationService : Service() {
    companion object {
        private const val CHANNEL = "emby_playback"
        private const val NOTIFICATION = 4873
        var onAction: ((String) -> Unit)? = null
    }

    private lateinit var session: MediaSession
    private var playing = false

    override fun onCreate() {
        super.onCreate()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, "Emby 播放", NotificationManager.IMPORTANCE_LOW),
            )
        }
        session = MediaSession(this, "EmbyPlayback").apply {
            setCallback(object : MediaSession.Callback() {
                override fun onPlay() { if (!playing) onAction?.invoke("toggle") }
                override fun onPause() { if (playing) onAction?.invoke("toggle") }
                override fun onStop() { onAction?.invoke("close") }
                override fun onFastForward() { onAction?.invoke("forward") }
                override fun onRewind() { onAction?.invoke("back") }
            })
            isActive = true
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (onAction == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        intent?.action?.let { onAction?.invoke(it) }
        if (intent?.hasExtra("playing") == true) playing = intent.getBooleanExtra("playing", false)
        session.setPlaybackState(
            PlaybackState.Builder()
                .setActions(PlaybackState.ACTION_PLAY_PAUSE or PlaybackState.ACTION_PLAY or
                    PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_STOP or
                    PlaybackState.ACTION_FAST_FORWARD or PlaybackState.ACTION_REWIND)
                .setState(if (playing) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED,
                    PlaybackState.PLAYBACK_POSITION_UNKNOWN, if (playing) 1f else 0f)
                .build(),
        )
        val main = Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val open = PendingIntent.getActivity(this, 0, main, PendingIntent.FLAG_IMMUTABLE)
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL)
        } else {
            Notification.Builder(this)
        }
        startForeground(NOTIFICATION, builder
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle("Emby 播放")
            .setContentIntent(open)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setStyle(Notification.MediaStyle().setMediaSession(session.sessionToken).setShowActionsInCompactView(0, 1, 2))
            .addAction(button("back", android.R.drawable.ic_media_rew, "快退", 11))
            .addAction(button("toggle",
                if (playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                if (playing) "暂停" else "播放", 12))
            .addAction(button("forward", android.R.drawable.ic_media_ff, "快进", 13))
            .build())
        return START_NOT_STICKY
    }

    @Suppress("DEPRECATION")
    private fun button(action: String, icon: Int, title: String, code: Int): Notification.Action {
        val intent = Intent(this, PlaybackNotificationService::class.java).setAction(action)
        val pending = PendingIntent.getService(this, code, intent, PendingIntent.FLAG_IMMUTABLE)
        return Notification.Action.Builder(icon, title, pending).build()
    }

    override fun onDestroy() {
        session.isActive = false
        session.release()
        super.onDestroy()
    }
}
