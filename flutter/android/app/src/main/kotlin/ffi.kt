// ffi.kt

package ffi

import android.content.Context
import java.nio.ByteBuffer

import com.carriez.sehcontrol.RdClipboardManager
import com.carriez.sehcontrol.ScreenCamService

object FFI {
    init {
        System.loadLibrary("sehcontrol")
    }

    external fun init(ctx: Context)
    external fun onAppStart(ctx: Context)
    external fun setClipboardManager(clipboardManager: RdClipboardManager)
    external fun startServer(app_dir: String, custom_client_config: String)
    external fun startService()
    external fun initScreenCam(service: ScreenCamService)
    external fun startScreenCam(app_dir: String)
    external fun onVideoFrameUpdate(buf: ByteBuffer)
    external fun onScreenCamFrame(buf: ByteBuffer, width: Int, height: Int, rowStride: Int): Boolean
    external fun onScreenCamIdleImage(buf: ByteBuffer, width: Int, height: Int)
    external fun onScreenCamAudio(buf: ByteBuffer, len: Int)
    external fun onAudioFrameUpdate(buf: ByteBuffer)
    external fun translateLocale(localeName: String, input: String): String
    external fun refreshScreen()
    external fun closeAllSessions()
    external fun setFrameRawEnable(name: String, value: Boolean)
    external fun setCodecInfo(info: String)
    external fun getLocalOption(key: String): String
    external fun getBuildinOption(key: String): String
    external fun onClipboardUpdate(clips: ByteBuffer)
    external fun isServiceClipboardEnabled(): Boolean
}
