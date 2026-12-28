package com.carriez.sehcontrol

import android.annotation.SuppressLint
import android.content.Context
import android.content.res.Configuration.ORIENTATION_LANDSCAPE
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.Process
import android.util.DisplayMetrics
import android.util.Log
import android.view.Surface
import android.view.WindowManager
import ffi.FFI
import kotlin.math.max
import kotlin.math.min

/**
 * The one screen capture of the app.
 *
 * Android ends the running capture when another one starts, so remote control
 * (MainService) and ScreenCam (ScreenCamService) cannot have one each. They are
 * independent of one another and only meet here: the capture runs while either
 * needs it, and neither starts, stops or shows the other.
 *
 * Calls into the two services are made with the lock held. They must not wait
 * for another thread that uses this object.
 */
object ScreenCapture {
    interface RemoteSide {
        /** There is permission to capture, whoever asked for it. */
        fun onPermissionGranted()
        fun onPermissionLost()
        fun requestPermission()
        /** A recording that remote control takes part in. */
        fun onRecordingStarted(projection: MediaProjection)
        fun onRecordingStopped()
    }

    private const val TAG = "ScreenCapture"

    /** Set while remote control has its service started. */
    var remoteSide: RemoteSide? = null
        @Synchronized set
    /** Told that Android took the permission back. */
    var onScreenCamPermissionLost: (() -> Unit)? = null
        @Synchronized set

    @Volatile
    var projection: MediaProjection? = null
        private set
    @Volatile
    var isStart = false
        private set
    @Volatile
    private var usedByRemote = false
    @Volatile
    private var usedByScreenCam = false
    // The permission was given for ScreenCam: it outlives remote control.
    private var grantedToScreenCam = false
    private var revoked = false
    private val screenCamAudio = ScreenCamAudio()

    val isRemoteStart: Boolean
        get() = isStart && usedByRemote
    val isScreenCamStart: Boolean
        get() = isStart && usedByScreenCam
    val isScreenCamAudioStart: Boolean
        get() = screenCamAudio.isRunning

    // Android 14 asks the user again for every new virtual display.
    private val reuseVirtualDisplay = Build.VERSION.SDK_INT > 33
    private var virtualDisplay: VirtualDisplay? = null
    private var imageReader: ImageReader? = null
    private var surface: Surface? = null
    private var halfScale: Boolean? = null
    // Came too soon for ScreenCam. Kept because it may be the final content of
    // a screen that then stops changing.
    private var owedImage: Image? = null

    private val handler: Handler by lazy {
        val thread = HandlerThread("ScreenCapture", Process.THREAD_PRIORITY_BACKGROUND)
        thread.start()
        Handler(thread.looper)
    }

    // ---- permission ----

    @Synchronized
    fun useProjection(granted: MediaProjection, forScreenCam: Boolean) {
        if (isStart) stopRecording()
        releaseVirtualDisplay()
        projection = granted
        // Replacing the permission ScreenCam had must not take it away.
        grantedToScreenCam = forScreenCam || grantedToScreenCam
        revoked = false
        granted.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() {
                onProjectionStopped(granted)
            }
        }, Handler(Looper.getMainLooper()))
        remoteSide?.onPermissionGranted()
        // Whoever was capturing with the previous permission goes on.
        if (usedByRemote || usedByScreenCam) startRecording()
        syncScreenCamAudio()
    }

    /** Android took the permission back: the user, or the lock screen. */
    @Synchronized
    private fun onProjectionStopped(stopped: MediaProjection) {
        // Also the end of a permission already replaced by a newer one.
        if (projection !== stopped) return
        Log.w(TAG, "screen capture permission revoked")
        if (isStart) stopRecording()
        permissionLost()
    }

    private fun permissionLost() {
        releaseVirtualDisplay()
        projection = null
        grantedToScreenCam = false
        revoked = true
        syncScreenCamAudio()
        remoteSide?.onPermissionLost()
        onScreenCamPermissionLost?.invoke()
    }

    private fun endProjection() {
        releaseVirtualDisplay()
        val ended = projection
        projection = null
        grantedToScreenCam = false
        revoked = false
        try {
            ended?.stop()
        } catch (e: Exception) {
            Log.w(TAG, "could not end the permission: $e")
        }
    }

    // ---- who needs it ----

    @Synchronized
    fun startRemote(): Boolean {
        if (projection == null && revoked) remoteSide?.requestPermission()
        return setUsers(true, usedByScreenCam)
    }

    /** The last remote session left. */
    @Synchronized
    fun stopRemote() {
        setUsers(false, usedByScreenCam)
    }

    /** The service of remote control stops, and with it its permission. */
    @Synchronized
    fun leaveRemote() {
        setUsers(false, usedByScreenCam)
        remoteSide = null
        if (usedByScreenCam) {
            grantedToScreenCam = projection != null
        } else if (!grantedToScreenCam) {
            endProjection()
        }
    }

    @Synchronized
    fun startScreenCam(): Boolean =
        setUsers(usedByRemote, true).also { syncScreenCamAudio() }

    /** Keeps the permission, so that the panel can switch it on again. */
    @Synchronized
    fun stopScreenCam() {
        setUsers(usedByRemote, false)
        syncScreenCamAudio()
    }

    @Synchronized
    fun leaveScreenCam() {
        setUsers(usedByRemote, false)
        syncScreenCamAudio()
        onScreenCamPermissionLost = null
        grantedToScreenCam = false
        if (remoteSide == null) endProjection()
    }

    /**
     * To call after its setting changes too. Turning the phone restarts the
     * capture of the picture, but not this.
     */
    @Synchronized
    fun syncScreenCamAudio() {
        val wanted = usedByScreenCam && ScreenCamAudio.isEnabled(appContext)
        screenCamAudio.sync(if (wanted) projection else null)
    }

    /**
     * A change restarts the capture: whoever joins needs a first image, which a
     * still screen would not deliver, and only remote control records audio.
     */
    private fun setUsers(remote: Boolean, screenCam: Boolean): Boolean {
        val wanted = remote || screenCam
        if (remote == usedByRemote && screenCam == usedByScreenCam && isStart == wanted) {
            return true
        }
        if (isStart) stopRecording()
        usedByRemote = remote
        usedByScreenCam = screenCam
        // Asked for by the remote side, and only for its own benefit.
        if (!remote) halfScale = null
        if (!wanted) return true
        if (startRecording()) return true
        // Already asked for the permission again: useProjection resumes these.
        if (!revoked) {
            usedByRemote = false
            usedByScreenCam = false
        }
        return false
    }

    // ---- recording ----

    @SuppressLint("WrongConstant")
    private fun startRecording(): Boolean {
        if (isStart) return true
        val granted = projection ?: run {
            Log.w(TAG, "no permission to capture")
            return false
        }
        updateScreenInfo()
        Log.d(TAG, "Start Capture, screen info:$SCREEN_INFO")
        val reader = ImageReader.newInstance(
            SCREEN_INFO.width, SCREEN_INFO.height, PixelFormat.RGBA_8888, 4
        )
        reader.setOnImageAvailableListener({ source ->
            try {
                // If not call acquireLatestImage, listener will not be called again
                source.acquireLatestImage()?.let { deliver(it) }
            } catch (ignored: Exception) {
            }
        }, handler)
        imageReader = reader
        surface = reader.surface
        try {
            showOn(granted, reader.surface)
        } catch (e: SecurityException) {
            Log.w(TAG, "the permission is no longer valid: $e")
            releaseReader()
            permissionLost()
            if (usedByRemote) remoteSide?.requestPermission()
            return false
        }
        isStart = true
        FFI.setFrameRawEnable("video", usedByRemote)
        if (usedByRemote) remoteSide?.onRecordingStarted(granted)
        return true
    }

    private fun showOn(granted: MediaProjection, target: Surface) {
        virtualDisplay?.let {
            it.resize(SCREEN_INFO.width, SCREEN_INFO.height, SCREEN_INFO.dpi)
            it.setSurface(target)
        } ?: run {
            virtualDisplay = granted.createVirtualDisplay(
                "SehcontrolVD",
                SCREEN_INFO.width, SCREEN_INFO.height, SCREEN_INFO.dpi,
                VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, target, null, null
            )
        }
    }

    private fun stopRecording() {
        Log.d(TAG, "Stop Capture")
        FFI.setFrameRawEnable("video", false)
        isStart = false
        dropOwedImage()
        if (reuseVirtualDisplay) {
            // Pauses it, without giving up the permission.
            virtualDisplay?.setSurface(null)
        } else {
            releaseVirtualDisplay()
        }
        releaseReader()
        if (usedByRemote) remoteSide?.onRecordingStopped()
    }

    private fun releaseReader() {
        // The surface goes after the reader, which may still be using it.
        // https://github.com/rustdesk/rustdesk/issues/4118#issuecomment-1515666629
        imageReader?.close()
        imageReader = null
        surface?.release()
        surface = null
    }

    private fun releaseVirtualDisplay() {
        virtualDisplay?.release()
        virtualDisplay = null
    }

    // ---- images ----

    @Synchronized
    private fun deliver(image: Image) {
        if (!isStart) {
            image.close()
            return
        }
        dropOwedImage()
        if (usedByRemote) {
            val buffer = image.planes[0].buffer
            buffer.rewind()
            FFI.onVideoFrameUpdate(buffer)
        }
        if (usedByScreenCam && !offerToScreenCam(image)) {
            owedImage = image
            handler.postDelayed(retryOwedImage, 40)
        } else {
            image.close()
        }
    }

    private fun offerToScreenCam(image: Image): Boolean {
        val plane = image.planes[0]
        val buffer = plane.buffer
        buffer.rewind()
        return FFI.onScreenCamFrame(buffer, image.width, image.height, plane.rowStride)
    }

    private val retryOwedImage = Runnable { retryOwed() }

    @Synchronized
    private fun retryOwed() {
        val image = owedImage ?: return
        val taken = try {
            offerToScreenCam(image)
        } catch (e: Exception) {
            true
        }
        if (taken) {
            dropOwedImage()
        } else {
            handler.postDelayed(retryOwedImage, 40)
        }
    }

    private fun dropOwedImage() {
        owedImage?.let {
            handler.removeCallbacks(retryOwedImage)
            it.close()
        }
        owedImage = null
    }

    // ---- screen ----

    private lateinit var appContext: Context

    /** Before anything else, by whichever service comes first. */
    @Synchronized
    fun init(context: Context) {
        appContext = context.applicationContext
        updateScreenInfo()
    }

    @Synchronized
    fun setHalfScale(half: Boolean) {
        if (halfScale == half) return
        halfScale = half
        updateScreenInfo()
    }

    /** Both services report a turn of the phone. The second one changes nothing. */
    @Synchronized
    fun updateScreenInfo(
        orientation: Int = appContext.resources.configuration.orientation
    ) {
        var w: Int
        var h: Int
        var dpi: Int
        val windowManager = appContext.getSystemService(Context.WINDOW_SERVICE) as WindowManager

        @Suppress("DEPRECATION")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val m = windowManager.maximumWindowMetrics
            w = m.bounds.width()
            h = m.bounds.height()
            dpi = appContext.resources.configuration.densityDpi
        } else {
            val dm = DisplayMetrics()
            windowManager.defaultDisplay.getRealMetrics(dm)
            w = dm.widthPixels
            h = dm.heightPixels
            dpi = dm.densityDpi
        }

        val max = max(w, h)
        val min = min(w, h)
        if (orientation == ORIENTATION_LANDSCAPE) {
            w = max
            h = min
        } else {
            w = min
            h = max
        }
        Log.d(TAG, "updateScreenInfo:w:$w,h:$h")
        if (w == 0 || h == 0) return
        var scale = 1
        if (halfScale == true && (w > MAX_SCREEN_SIZE || h > MAX_SCREEN_SIZE)) {
            scale = 2
            w /= scale
            h /= scale
            dpi /= scale
        }
        if (SCREEN_INFO.width == w) return
        // Stopped with the old size still in place, started again with the new.
        val restart = isStart
        if (restart) stopRecording()
        SCREEN_INFO.width = w
        SCREEN_INFO.height = h
        SCREEN_INFO.scale = scale
        SCREEN_INFO.dpi = dpi
        FFI.refreshScreen()
        if (restart) startRecording()
    }
}
