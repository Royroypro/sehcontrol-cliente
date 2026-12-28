package com.carriez.sehcontrol

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import ffi.FFI
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.concurrent.thread

/**
 * What the phone plays, for ScreenCam. Never the microphone, although Android
 * asks for the same permission. Each app decides whether it can be recorded,
 * and calls never are.
 */
class ScreenCamAudio {
    companion object {
        private const val TAG = "ScreenCamAudio"
        // Both known to the native side, which brings it down to what is sent.
        private const val SAMPLE_RATE = 48000
        private const val CHUNK_BYTES = SAMPLE_RATE / 50 * 2

        val isSupported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q

        /** Off until whoever knows the account's password switches it on. */
        fun isEnabled(context: Context): Boolean = isSupported && context
            .getSharedPreferences(KEY_SHARED_PREFERENCES, Context.MODE_PRIVATE)
            .getBoolean(KEY_SCREENCAM_AUDIO, false) && isAllowed(context)

        fun setEnabled(context: Context, enabled: Boolean) = context
            .getSharedPreferences(KEY_SHARED_PREFERENCES, Context.MODE_PRIVATE).edit()
            .putBoolean(KEY_SCREENCAM_AUDIO, enabled).apply()

        private fun isAllowed(context: Context) = ContextCompat.checkSelfPermission(
            context, Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED
    }

    private class Recording(val projection: MediaProjection, private val recorder: AudioRecord) {
        @Volatile
        var running = true
            private set

        fun start() {
            recorder.startRecording()
            thread(name = "ScreenCamAudio") {
                val buffer = ByteBuffer.allocateDirect(CHUNK_BYTES).order(ByteOrder.nativeOrder())
                while (running) {
                    val read = recorder.read(buffer, CHUNK_BYTES)
                    if (read < 0) {
                        Log.w(TAG, "recording ended: $read")
                        break
                    }
                    if (running && read > 0) FFI.onScreenCamAudio(buffer, read)
                }
                running = false
                recorder.release()
            }
        }

        /** Does not wait: the thread ends, and releases, by itself. */
        fun stop() {
            running = false
            try {
                // It may be waiting for sound.
                recorder.stop()
            } catch (ignored: IllegalStateException) {
                // Released already.
            }
        }
    }

    @Volatile
    private var recording: Recording? = null

    val isRunning: Boolean
        get() = recording?.running == true

    /** Records with this permission, or nothing with `null`. Safe to repeat. */
    fun sync(projection: MediaProjection?) {
        if (recording?.projection === projection) return
        recording?.stop()
        recording = null
        if (projection == null || !isSupported) return
        try {
            recording = open(projection).also { it.start() }
        } catch (e: Exception) {
            // The picture goes on without it.
            recording = null
            Log.w(TAG, "could not record the sound: $e")
        }
    }

    // Checked by isEnabled.
    @SuppressLint("MissingPermission")
    @RequiresApi(Build.VERSION_CODES.Q)
    private fun open(projection: MediaProjection): Recording {
        val channel = AudioFormat.CHANNEL_IN_MONO
        val encoding = AudioFormat.ENCODING_PCM_16BIT
        val recorder = AudioRecord.Builder()
            .setAudioFormat(
                AudioFormat.Builder()
                    .setEncoding(encoding)
                    .setSampleRate(SAMPLE_RATE)
                    .setChannelMask(channel)
                    .build()
            )
            .setBufferSizeInBytes(
                maxOf(AudioRecord.getMinBufferSize(SAMPLE_RATE, channel, encoding), CHUNK_BYTES * 10)
            )
            .setAudioPlaybackCaptureConfig(
                AudioPlaybackCaptureConfiguration.Builder(projection)
                    .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                    .addMatchingUsage(AudioAttributes.USAGE_GAME)
                    .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                    .build()
            )
            .build()
        return Recording(projection, recorder)
    }
}
