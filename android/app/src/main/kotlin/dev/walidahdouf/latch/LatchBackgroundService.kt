package dev.walidahdouf.latch

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/// Keeps the process alive and visible while a batch runs, so leaving the app
/// (or swiping it from recents) does not stop the job. The Flutter engine is
/// cached separately in MainActivity; this service only owns the ongoing
/// notification and its tap-to-return action.
class LatchBackgroundService : Service() {

    companion object {
        const val ACTION_START = "com.latch.latch.action.START"
        const val ACTION_UPDATE = "com.latch.latch.action.UPDATE"
        const val ACTION_STOP = "com.latch.latch.action.STOP"
        const val CHANNEL_ID = "latch_job"
        const val NOTIFICATION_ID = 4242

        @Volatile
        var isRunning = false
            private set

        /// Whether a MainActivity is currently resumed. A completion
        /// notification is only posted when the user is not looking at Latch.
        @Volatile
        var uiVisible = false

        fun intent(context: Context, action: String): Intent =
            Intent(context, LatchBackgroundService::class.java).setAction(action)
    }

    private var inForeground = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        isRunning = true
        createChannel()
    }

    override fun onDestroy() {
        isRunning = false
        inForeground = false
        super.onDestroy()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action
        if (intent == null || action == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        when (action) {
            ACTION_START, ACTION_UPDATE -> {
                val title = intent.getStringExtra("title") ?: "Latch"
                val text = intent.getStringExtra("text") ?: ""
                val progress = intent.getIntExtra("progress", -1)
                val notification = buildNotification(title, text, progress, ongoing = true)
                if (!inForeground || action == ACTION_START) {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        startForeground(
                            NOTIFICATION_ID,
                            notification,
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
                        )
                    } else {
                        startForeground(NOTIFICATION_ID, notification)
                    }
                    inForeground = true
                } else {
                    getSystemService(NotificationManager::class.java)
                        .notify(NOTIFICATION_ID, notification)
                }
            }
            ACTION_STOP -> {
                val doneTitle = intent.getStringExtra("finishedTitle")
                val doneText = intent.getStringExtra("finishedText") ?: ""
                val nm = getSystemService(NotificationManager::class.java)
                if (doneTitle != null && !uiVisible) {
                    nm.notify(
                        NOTIFICATION_ID,
                        buildNotification(doneTitle, doneText, -1, ongoing = false),
                    )
                    if (inForeground) stopForegroundCompat(detach = true)
                } else {
                    if (inForeground) stopForegroundCompat(detach = false)
                    nm.cancel(NOTIFICATION_ID)
                }
                stopSelf()
            }
            else -> stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun stopForegroundCompat(detach: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(if (detach) STOP_FOREGROUND_DETACH else STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(detach)
        }
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Running jobs",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Progress while Latch locks or unlocks files."
            setShowBadge(false)
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    private fun buildNotification(
        title: String,
        text: String,
        progress: Int,
        ongoing: Boolean,
    ): Notification {
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
            .setContentTitle(title)
            .setContentText(text)
            .setSmallIcon(R.drawable.ic_stat_latch)
            .setContentIntent(open)
            .setOngoing(ongoing)
            .setAutoCancel(!ongoing)
            .setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_PROGRESS)
            .setVisibility(Notification.VISIBILITY_SECRET)
        if (ongoing) {
            if (progress in 0..100) {
                builder.setProgress(100, progress, false)
                builder.setSubText("$progress%")
            } else {
                builder.setProgress(0, 0, true)
            }
        }
        return builder.build()
    }
}
