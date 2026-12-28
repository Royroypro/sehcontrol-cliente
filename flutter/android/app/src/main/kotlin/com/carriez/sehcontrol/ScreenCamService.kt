package com.carriez.sehcontrol

import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlarmManager
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.IBinder
import android.os.SystemClock
import android.util.Log
import androidx.annotation.Keep
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import ffi.FFI
import io.flutter.embedding.android.FlutterActivity
import org.json.JSONObject

// Client notifications start at NOTIFY_ID_OFFSET (100).
private const val SCREENCAM_NOTIFY_ID = 91
private const val LISTENING_CHANNEL = "ScreenCam"
private const val PERMISSION_CHANNEL = "ScreenCamPermission"

/**
 * ScreenCam: the phone's screen as an IP camera, ordered from the panel.
 *
 * Most of the time it only keeps the connection to the panel open. It has
 * nothing to do with sharing the screen for remote control, which is
 * MainService: neither starts, stops nor needs the other.
 */
class ScreenCamService : Service() {
    companion object {
        private const val TAG = "ScreenCamService"
        private const val EXT_PERMISSION = "PERMISSION"
        private const val WATCH_INTERVAL = 15 * 60_000L

        /** Starts listening to the panel. Safe to repeat. Captures nothing. */
        fun listen(context: Context) = start(context, Intent(context, ScreenCamService::class.java))

        /** What the user just granted in Android's dialog. */
        fun usePermission(context: Context, permission: Intent) = start(
            context,
            Intent(context, ScreenCamService::class.java).putExtra(EXT_PERMISSION, permission)
        )

        /**
         * Some manufacturers end the process to save energy and do not recreate
         * its services. Android keeps the alarm, and starts it again.
         */
        private fun watch(context: Context, delay: Long) {
            val alarm = keepListening(context)
            val manager = context.getSystemService(ALARM_SERVICE) as AlarmManager
            val at = SystemClock.elapsedRealtime() + delay
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                    manager.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, alarm)
                } else {
                    manager.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, alarm)
                }
            } catch (e: Exception) {
                Log.w(TAG, "could not set the alarm: $e")
            }
        }

        private fun keepListening(context: Context): PendingIntent = PendingIntent.getBroadcast(
            context, 0,
            Intent(context, BootReceiver::class.java).setAction(ACTION_KEEP_LISTENING),
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            } else {
                PendingIntent.FLAG_UPDATE_CURRENT
            }
        )

        /** Until whoever holds the phone switches it on in the app. */
        fun isStopped(context: Context): Boolean = context
            .getSharedPreferences(KEY_SHARED_PREFERENCES, MODE_PRIVATE)
            .getBoolean(KEY_SCREENCAM_STOPPED, true)

        /** Stopped, it obeys no order and does not come back by itself. */
        fun setStopped(context: Context, stopped: Boolean) {
            context.getSharedPreferences(KEY_SHARED_PREFERENCES, MODE_PRIVATE).edit()
                .putBoolean(KEY_SCREENCAM_STOPPED, stopped).apply()
            if (!stopped) {
                listen(context)
                return
            }
            (context.getSystemService(ALARM_SERVICE) as AlarmManager).cancel(keepListening(context))
            context.stopService(Intent(context, ScreenCamService::class.java))
        }

        /** Adds the sound of the phone to what is transmitted, or removes it. */
        fun setAudio(context: Context, enabled: Boolean) {
            ScreenCamAudio.setEnabled(context, enabled)
            ScreenCapture.syncScreenCamAudio()
            // So that the notification says it.
            listen(context)
        }

        private fun start(context: Context, intent: Intent) {
            // Sehcontrol shares this code, but leaves it to the ScreenCam app.
            if (!context.resources.getBoolean(R.bool.is_screencam_app)) return
            if (isStopped(context)) return
            watch(context, WATCH_INTERVAL)
            // Without it the native side would not find its settings. The app
            // stores it the first time it is opened.
            if (appDir(context).isEmpty()) return
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (e: Exception) {
                Log.w(TAG, "could not start the service: $e")
            }
        }

        private fun appDir(context: Context): String = context
            .getSharedPreferences(KEY_SHARED_PREFERENCES, FlutterActivity.MODE_PRIVATE)
            .getString(KEY_APP_DIR_CONFIG_PATH, "") ?: ""
    }

    private val screenCam by lazy { ScreenCam(this) }

    @Volatile
    private var destroyed = false

    override fun onCreate() {
        super.onCreate()
        Log.d(TAG, "onCreate")
        createChannels()
        ScreenCapture.init(this)
        ScreenCapture.onScreenCamPermissionLost = {
            screenCam.letSleep()
            show(false)
        }
        FFI.initScreenCam(this)
        // Before anything that translates: the first text loads the settings, and
        // without their folder it loads none and the next change erases them.
        FFI.startScreenCam(appDir(this))
        show(false)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Android demands it after every startForegroundService.
        show(ScreenCapture.isScreenCamStart)
        @Suppress("DEPRECATION")
        intent?.getParcelableExtra<Intent>(EXT_PERMISSION)?.let { usePermission(it) }
        // Unlike MainService, it can go on by itself after Android ends it.
        return START_STICKY
    }

    private fun usePermission(permission: Intent) {
        try {
            // Android wants the service to declare it before using it.
            show(false, holdsPermission = true)
            val manager = getSystemService(MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
            manager.getMediaProjection(Activity.RESULT_OK, permission)?.let {
                ScreenCapture.useProjection(it, true)
            }
        } catch (e: Exception) {
            Log.w(TAG, "could not use the permission: $e")
        }
        screenCam.permissionSettled()
    }

    override fun onDestroy() {
        destroyed = true
        ScreenCapture.leaveScreenCam()
        screenCam.letSleep()
        screenCam.permissionSettled()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        ScreenCapture.updateScreenInfo(newConfig.orientation)
    }

    // This service keeps the process alive after the app is swiped away. See
    // the same method in MainService.
    override fun onTaskRemoved(rootIntent: Intent?) {
        FFI.closeAllSessions()
        // Some phones end the process along with the window.
        watch(this, 5_000)
        super.onTaskRemoved(rootIntent)
    }

    // ---- from Rust, on its own threads ----

    @Keep
    fun rustGet(name: String): String = when (name) {
        "state" -> JSONObject().apply {
            put("permission", ScreenCapture.projection != null)
            put("capturing", ScreenCapture.isScreenCamStart)
            put("audio", ScreenCapture.isScreenCamAudioStart)
            put("screen_off", screenCam.isScreenOff())
        }.toString()
        "encoder" -> screenCam.encoder()
        "local_ip" -> screenCam.localIp()
        else -> ""
    }

    @Keep
    fun rustSet(name: String) {
        if (destroyed) return
        when (name) {
            "start" -> startCapture()
            "stop" -> stopCapture()
            "idle_image" -> screenCam.drawIdleImage()
        }
    }

    /** Repeated until it captures. */
    private fun startCapture() {
        if (ScreenCapture.isScreenCamStart) return
        if (ScreenCapture.projection == null) {
            screenCam.askForPermission(PERMISSION_CHANNEL)
            return
        }
        // Before capturing: the permission may be the one of remote control,
        // whose service can stop at any moment.
        show(true)
        if (ScreenCapture.startScreenCam()) {
            screenCam.keepAwake()
            screenCam.permissionSettled()
        } else {
            show(false)
        }
    }

    private fun stopCapture() {
        ScreenCapture.stopScreenCam()
        screenCam.letSleep()
        screenCam.permissionSettled()
        show(false)
    }

    // ---- notification ----

    private fun createChannels() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(LISTENING_CHANNEL, "ScreenCam", NotificationManager.IMPORTANCE_LOW)
                .apply { setShowBadge(false) }
        )
        manager.createNotificationChannel(
            NotificationChannel(
                PERMISSION_CHANNEL, "ScreenCam: permiso", NotificationManager.IMPORTANCE_HIGH
            )
        )
    }

    /** Whoever holds the phone must always be able to tell. */
    @SuppressLint("InlinedApi")
    private fun show(
        capturing: Boolean,
        holdsPermission: Boolean = capturing || ScreenCapture.projection != null
    ) {
        val open = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        // One short line: it stays for as long as the service does.
        val title = when {
            !capturing -> "ScreenCam"
            ScreenCamAudio.isEnabled(this) ->
                "ScreenCam: ${translate("screencam_status_running_audio")}"
            else -> "ScreenCam: ${translate("screencam_status_running")}"
        }
        val notification = NotificationCompat.Builder(this, LISTENING_CHANNEL)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setSmallIcon(R.mipmap.ic_stat_logo)
            .setColor(ContextCompat.getColor(this, R.color.primary))
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setContentTitle(title)
            .setContentIntent(PendingIntent.getActivity(this, 0, open, flags))
            // Android 14 lets it be swiped away although the service goes on.
            .setDeleteIntent(keepListening(this))
            .build()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                var type = ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
                if (holdsPermission) {
                    type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
                }
                startForeground(SCREENCAM_NOTIFY_ID, notification, type)
            } else {
                startForeground(SCREENCAM_NOTIFY_ID, notification)
            }
        } catch (e: Exception) {
            Log.w(TAG, "could not stay in the foreground: $e")
        }
    }
}
