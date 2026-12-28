package com.carriez.sehcontrol

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.net.wifi.WifiManager
import android.os.Build
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import ffi.FFI
import org.json.JSONObject
import java.net.Inet4Address
import java.net.NetworkInterface
import java.nio.ByteBuffer

// Client notifications start at NOTIFY_ID_OFFSET (100).
const val SCREENCAM_PERMISSION_NOTIFY_ID = 90

/**
 * What ScreenCam (the phone's screen as an IP camera) needs from Android,
 * besides the capture itself, which is in ScreenCapture.
 */
class ScreenCam(private val context: Context) {
    private val logTag = "ScreenCam"
    private var permissionRequested = false

    private val cpuLock: PowerManager.WakeLock by lazy {
        powerManager.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "sehcontrol:screencam")
            .apply { setReferenceCounted(false) }
    }
    private val powerManager by lazy {
        context.getSystemService(Context.POWER_SERVICE) as PowerManager
    }
    private val wifiManager by lazy {
        context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    }
    @Suppress("DEPRECATION")
    private val wifiLock: WifiManager.WifiLock by lazy {
        wifiManager.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "sehcontrol:screencam")
            .apply { setReferenceCounted(false) }
    }
    // Without it Android drops the multicast queries recorders use to find cameras.
    private val multicastLock: WifiManager.MulticastLock by lazy {
        wifiManager.createMulticastLock("sehcontrol:screencam")
            .apply { setReferenceCounted(false) }
    }

    @SuppressLint("WakelockTimeout")
    fun keepAwake() {
        try {
            cpuLock.acquire()
            wifiLock.acquire()
            multicastLock.acquire()
        } catch (e: Exception) {
            Log.w(logTag, "could not keep the device awake: $e")
        }
    }

    fun letSleep() {
        try {
            if (cpuLock.isHeld) cpuLock.release()
            if (wifiLock.isHeld) wifiLock.release()
            if (multicastLock.isHeld) multicastLock.release()
        } catch (e: Exception) {
            Log.w(logTag, "could not release locks: $e")
        }
    }

    /** Also while it only shows the clock on an otherwise dark screen. */
    fun isScreenOff(): Boolean = !powerManager.isInteractive

    /** Sent in place of the screen while it is off. */
    fun drawIdleImage() {
        val image = Bitmap.createBitmap(1280, 720, Bitmap.Config.ARGB_8888)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.LTGRAY
            textSize = 56f
            textAlign = Paint.Align.CENTER
        }
        Canvas(image).apply {
            drawColor(Color.rgb(24, 24, 24))
            drawText(translate("screencam_screen_off"), width / 2f, height / 2f, paint)
        }
        // In memory it is RGBA, like the screen.
        val pixels = ByteBuffer.allocateDirect(image.byteCount)
        image.copyPixelsToBuffer(pixels)
        FFI.onScreenCamIdleImage(pixels, image.width, image.height)
        image.recycle()
    }

    /** A new order from the panel may ask again, even if the last was declined. */
    fun forgetRequest() {
        permissionRequested = false
        PermissionRequestTransparentActivity.declined = false
    }

    /**
     * Android only lets the person holding the phone authorize the capture.
     * Shows its dialog at most once per order. The notification stays for when
     * the dialog was declined, or Android does not let it appear.
     */
    @SuppressLint("MissingPermission")
    fun askForPermission(channel: String) {
        if (permissionRequested || PermissionRequestTransparentActivity.showing) return
        permissionRequested = true
        val intent = Intent(context, PermissionRequestTransparentActivity::class.java).apply {
            action = ACT_REQUEST_MEDIA_PROJECTION
            putExtra(EXT_FOR_SCREENCAM, true)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val notification = NotificationCompat.Builder(context, channel)
            .setSmallIcon(R.mipmap.ic_stat_logo)
            .setColor(ContextCompat.getColor(context, R.color.primary))
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setContentTitle("ScreenCam")
            .setContentText(translate("screencam_authorize_tip"))
            .setContentIntent(PendingIntent.getActivity(context, 0, intent, flags))
            .setAutoCancel(true)
            .build()
        try {
            NotificationManagerCompat.from(context)
                .notify(SCREENCAM_PERMISSION_NOTIFY_ID, notification)
        } catch (e: Exception) {
            Log.w(logTag, "could not notify: $e")
        }
        if (PermissionRequestTransparentActivity.declined) return
        try {
            context.startActivity(intent)
        } catch (e: Exception) {
            Log.w(logTag, "could not show the permission dialog: $e")
        }
    }

    fun permissionSettled() {
        forgetRequest()
        NotificationManagerCompat.from(context).cancel(SCREENCAM_PERMISSION_NOTIFY_ID)
    }

    /**
     * The address a recorder can reach, empty without a local network. By
     * interface: the default route may be mobile data or a VPN.
     */
    fun localIp(): String {
        return try {
            val up = NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().filter { it.isUp }
            // The WiFi or cable it joined first, then its own hotspot.
            listOf("wlan", "eth", "swlan", "ap").firstNotNullOfOrNull { prefix ->
                up.filter { it.name.startsWith(prefix) }.sortedBy { it.name }
                    .flatMap { it.inetAddresses.toList() }
                    .firstOrNull { it is Inet4Address && !it.isLoopbackAddress && !it.isLinkLocalAddress }
                    ?.hostAddress
            }.orEmpty()
        } catch (e: Exception) {
            Log.w(logTag, "could not read the local address: $e")
            ""
        }
    }

    /**
     * The hardware H.264 encoder and the largest of our two image sizes it
     * takes. Asked here and not through setCodecInfo, which only keeps encoders
     * able to handle the phone's own, taller, screen.
     */
    fun encoder(): String {
        val encoders = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter {
            it.isEncoder && isHardware(it) &&
                it.supportedTypes.any { type -> type.equals(MediaFormat.MIMETYPE_VIDEO_AVC, true) }
        }
        for ((width, height) in listOf(Pair(1920, 1080), Pair(1280, 720))) {
            for (codec in encoders) {
                val caps = codec.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
                @Suppress("DEPRECATION")
                val nv12 = caps.colorFormats.contains(
                    MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420SemiPlanar
                )
                if (nv12 && caps.videoCapabilities.isSizeSupported(width, height)) {
                    return JSONObject().apply {
                        put("name", codec.name)
                        put("width", width)
                        put("height", height)
                    }.toString()
                }
            }
        }
        return ""
    }

    private fun isHardware(codec: MediaCodecInfo): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            return codec.isHardwareAccelerated
        }
        // Same prefixes as MainActivity.setCodecInfo.
        return listOf(
            "c2.qti", "OMX.qcom.video", "OMX.Exynos", "OMX.hisi", "OMX.MTK", "OMX.Intel", "OMX.Nvidia"
        ).any { codec.name.startsWith(it, true) }
    }
}
