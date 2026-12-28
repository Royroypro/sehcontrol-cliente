package com.carriez.sehcontrol

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.AlertDialog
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
import android.util.Log
import androidx.annotation.Keep
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.hjq.permissions.XXPermissions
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

        /** Starts listening to the panel. Safe to repeat. Captures nothing. */
        fun listen(context: Context) = start(context, Intent(context, ScreenCamService::class.java))

        /** What the user just granted in Android's dialog. */
        fun usePermission(context: Context, permission: Intent) = start(
            context,
            Intent(context, ScreenCamService::class.java).putExtra(EXT_PERMISSION, permission)
        )

        private fun start(context: Context, intent: Intent) {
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
        show(false)
        ScreenCapture.init(this)
        ScreenCapture.onScreenCamPermissionLost = {
            screenCam.letSleep()
            show(false)
        }
        FFI.initScreenCam(this)
        FFI.startScreenCam(appDir(this))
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
        super.onTaskRemoved(rootIntent)
    }

    // ---- from Rust, on its own threads ----

    @Keep
    fun rustGet(name: String): String = when (name) {
        "state" -> JSONObject().apply {
            put("permission", ScreenCapture.projection != null)
            put("capturing", ScreenCapture.isScreenCamStart)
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
        val text = if (capturing) "screencam_recording_tip" else "screencam_listening_tip"
        val notification = NotificationCompat.Builder(this, LISTENING_CHANNEL)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setSmallIcon(R.mipmap.ic_stat_logo)
            .setColor(ContextCompat.getColor(this, R.color.primary))
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setContentTitle("ScreenCam")
            .setContentText(translate(text))
            .setContentIntent(PendingIntent.getActivity(this, 0, open, flags))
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

/**
 * Asks, once, for what an order from the panel needs when nobody has the app
 * open: showing Android's capture dialog, notifying, and not being put to sleep.
 */
fun prepareScreenCam(activity: Activity) {
    val prefs = activity.getSharedPreferences(KEY_SHARED_PREFERENCES, Context.MODE_PRIVATE)
    if (prefs.getBoolean(KEY_SCREENCAM_PREPARED, false) || activity.isFinishing) return
    val wanted = mutableListOf(
        Manifest.permission.SYSTEM_ALERT_WINDOW,
        Manifest.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
    )
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        wanted.add(0, Manifest.permission.POST_NOTIFICATIONS)
    }
    val missing = wanted.filterNot { XXPermissions.isGranted(activity, it) }
    val asked = { prefs.edit().putBoolean(KEY_SCREENCAM_PREPARED, true).apply() }
    if (missing.isEmpty()) {
        asked()
        return
    }
    AlertDialog.Builder(activity)
        .setTitle("ScreenCam")
        .setMessage(translate("screencam_prepare_tip"))
        .setPositiveButton(translate("OK")) { _, _ ->
            asked()
            XXPermissions.with(activity).permission(missing).request { _, _ -> }
        }
        .setNegativeButton(translate("Cancel")) { _, _ -> asked() }
        .show()
}
