package com.carriez.sehcontrol

import android.Manifest.permission.READ_EXTERNAL_STORAGE
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import android.util.Size
import androidx.annotation.RequiresApi
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Photos and videos of this phone, as its gallery shows them: by date and by album.
 *
 * Called from rust (src/server/gallery.rs) on background threads. Lists are returned as json,
 * problems as {"error": "..."}; nothing here may throw.
 */
class GalleryProvider(private val context: Context) {
    private val logTag = "GalleryProvider"

    private class Media(
        val id: Long,
        val path: String,
        val size: Long,
        val modifiedSeconds: Long,
        val takenMillis: Long,
        val isVideo: Boolean,
        val duration: Long,
        val isFavorite: Boolean,
        val bucketId: String,
        val bucketName: String,
    )

    // The whole index, newest first. It is sorted and paged here because Android 11+ rejects
    // LIMIT and expressions in a MediaStore query. Listing the albums reads it again.
    private var index: List<Media>? = null

    fun albums(): String = answer {
        val all = loadIndex(true)
        val albums = JSONArray()
        fun add(id: String, name: String, items: List<Media>) {
            if (items.isEmpty()) return
            albums.put(JSONObject().apply {
                put("id", id)
                put("name", name)
                put("count", items.size)
                put("cover_id", items[0].id)
                put("cover_is_video", items[0].isVideo)
            })
        }
        // The names of these three are translated by the viewer.
        add(ALL, "", all)
        add(FAVORITES, "", all.filter { it.isFavorite })
        add(VIDEOS, "", all.filter { it.isVideo })
        // `all` is sorted, so the albums with the latest photos come first.
        all.groupBy { it.bucketId }.forEach { (id, items) ->
            add(BUCKET_PREFIX + id, items[0].bucketName, items)
        }
        put("albums", albums)
    }

    fun items(albumId: String, offset: Int, limit: Int): String = answer {
        val all = loadIndex(false)
        val album = when {
            albumId == ALL -> all
            albumId == FAVORITES -> all.filter { it.isFavorite }
            albumId == VIDEOS -> all.filter { it.isVideo }
            albumId.startsWith(BUCKET_PREFIX) -> {
                val bucketId = albumId.removePrefix(BUCKET_PREFIX)
                all.filter { it.bucketId == bucketId }
            }
            else -> emptyList()
        }
        val items = JSONArray()
        album.asSequence().drop(offset).take(limit).forEach {
            items.put(JSONObject().apply {
                put("id", it.id)
                put("path", it.path)
                put("size", it.size)
                put("modified_time", it.modifiedSeconds)
                put("taken_time", it.takenMillis)
                put("is_video", it.isVideo)
                put("duration", it.duration)
                put("is_favorite", it.isFavorite)
            })
        }
        put("items", items)
        put("total", album.size)
    }

    /** A jpeg whose longest side is at most [size], or an empty array. */
    fun thumbnail(id: Long, isVideo: Boolean, size: Int): ByteArray {
        try {
            if (!hasPermission()) return ByteArray(0)
            val source = systemThumbnail(id, isVideo, size)
                ?: (if (isVideo) null else decodeSampled(id, size))
                ?: return ByteArray(0)
            val bitmap = scaleDown(source, size)
            return ByteArrayOutputStream().use {
                bitmap.compress(Bitmap.CompressFormat.JPEG, 80, it)
                it.toByteArray()
            }
        } catch (e: Throwable) {
            // Throwable: decoding may run out of memory
            Log.w(logTag, "thumbnail of $id failed: $e")
            return ByteArray(0)
        }
    }

    private fun answer(fill: JSONObject.() -> Unit): String {
        return try {
            if (hasPermission()) {
                JSONObject().apply(fill).toString()
            } else {
                error("gallery-no-permission")
            }
        } catch (e: Throwable) {
            Log.e(logTag, "failed to read the gallery", e)
            error("gallery-read-failed")
        }
    }

    private fun error(message: String) = JSONObject().put("error", message).toString()

    // Without it Android returns an empty gallery rather than an error.
    private fun hasPermission(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && Environment.isExternalStorageManager()) {
            return true
        }
        return ContextCompat.checkSelfPermission(context, READ_EXTERNAL_STORAGE) ==
                PackageManager.PERMISSION_GRANTED
    }

    @Synchronized
    private fun loadIndex(reload: Boolean): List<Media> {
        val current = index
        if (current != null && !reload) return current
        return queryIndex().also { index = it }
    }

    private fun queryIndex(): List<Media> {
        val hasFavorites = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
        val projection = mutableListOf(
            COL_ID, COL_PATH, COL_SIZE, COL_MODIFIED, COL_TAKEN, COL_TYPE, COL_DURATION,
            COL_BUCKET_ID, COL_BUCKET_NAME
        )
        if (hasFavorites) projection.add(COL_FAVORITE)
        val res = ArrayList<Media>()
        val cursor = context.contentResolver.query(
            MediaStore.Files.getContentUri("external"),
            projection.toTypedArray(),
            "$COL_TYPE IN ($TYPE_IMAGE, $TYPE_VIDEO)",
            null,
            null
        ) ?: throw IllegalStateException("no cursor")
        cursor.use { c ->
            val id = c.getColumnIndexOrThrow(COL_ID)
            val path = c.getColumnIndexOrThrow(COL_PATH)
            val size = c.getColumnIndexOrThrow(COL_SIZE)
            val modified = c.getColumnIndexOrThrow(COL_MODIFIED)
            val taken = c.getColumnIndexOrThrow(COL_TAKEN)
            val type = c.getColumnIndexOrThrow(COL_TYPE)
            val duration = c.getColumnIndexOrThrow(COL_DURATION)
            val bucketId = c.getColumnIndexOrThrow(COL_BUCKET_ID)
            val bucketName = c.getColumnIndexOrThrow(COL_BUCKET_NAME)
            val favorite = if (hasFavorites) c.getColumnIndex(COL_FAVORITE) else -1
            while (c.moveToNext()) {
                // The path is what the existing file transfer needs to copy it.
                val filePath = c.getString(path)
                if (filePath.isNullOrEmpty()) continue
                val modifiedSeconds = max(0L, c.getLong(modified))
                val takenMillis = c.getLong(taken)
                val folder = File(filePath).parentFile
                res.add(
                    Media(
                        id = c.getLong(id),
                        path = filePath,
                        size = max(0L, c.getLong(size)),
                        modifiedSeconds = modifiedSeconds,
                        // Screenshots and downloads often have no capture date.
                        takenMillis = if (takenMillis > 0) takenMillis else modifiedSeconds * 1000,
                        isVideo = c.getInt(type) == TYPE_VIDEO,
                        duration = max(0L, c.getLong(duration)),
                        isFavorite = favorite >= 0 && c.getInt(favorite) != 0,
                        bucketId = c.getString(bucketId) ?: folder?.path ?: "",
                        bucketName = c.getString(bucketName) ?: folder?.name ?: "/",
                    )
                )
            }
        }
        res.sortWith(compareByDescending<Media> { it.takenMillis }.thenByDescending { it.id })
        return res
    }

    private fun contentUri(id: Long, isVideo: Boolean): Uri = ContentUris.withAppendedId(
        if (isVideo) MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        else MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
        id
    )

    private fun systemThumbnail(id: Long, isVideo: Boolean, size: Int): Bitmap? {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                loadThumbnail(id, isVideo, size)
            } else {
                legacyThumbnail(id, isVideo)
            }
        } catch (e: Exception) {
            Log.d(logTag, "no system thumbnail of $id: $e")
            null
        }
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun loadThumbnail(id: Long, isVideo: Boolean, size: Int): Bitmap =
        context.contentResolver.loadThumbnail(contentUri(id, isVideo), Size(size, size), null)

    @Suppress("DEPRECATION")
    private fun legacyThumbnail(id: Long, isVideo: Boolean): Bitmap? {
        val resolver = context.contentResolver
        if (isVideo) {
            return MediaStore.Video.Thumbnails.getThumbnail(
                resolver, id, MediaStore.Video.Thumbnails.MINI_KIND, null
            )
        }
        val bitmap = MediaStore.Images.Thumbnails.getThumbnail(
            resolver, id, MediaStore.Images.Thumbnails.MINI_KIND, null
        ) ?: return null
        return rotate(bitmap, orientation(id))
    }

    private fun decodeSampled(id: Long, size: Int): Bitmap? {
        val uri = contentUri(id, false)
        val resolver = context.contentResolver
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, options) }
        val longest = max(options.outWidth, options.outHeight)
        if (longest <= 0) return null
        options.inJustDecodeBounds = false
        options.inSampleSize = max(1, longest / size)
        val bitmap = resolver.openInputStream(uri)?.use {
            BitmapFactory.decodeStream(it, null, options)
        } ?: return null
        return rotate(bitmap, orientation(id))
    }

    private fun orientation(id: Long): Int {
        val cursor = context.contentResolver.query(
            contentUri(id, false), arrayOf(COL_ORIENTATION), null, null, null
        ) ?: return 0
        return cursor.use { if (it.moveToFirst()) it.getInt(0) else 0 }
    }

    private fun rotate(bitmap: Bitmap, degrees: Int): Bitmap {
        if (degrees % 360 == 0) return bitmap
        val matrix = Matrix().apply { postRotate(degrees.toFloat()) }
        return Bitmap.createBitmap(bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true)
    }

    private fun scaleDown(bitmap: Bitmap, size: Int): Bitmap {
        val longest = max(bitmap.width, bitmap.height)
        if (longest <= size) return bitmap
        val scale = size.toFloat() / longest
        return Bitmap.createScaledBitmap(
            bitmap,
            max(1, (bitmap.width * scale).roundToInt()),
            max(1, (bitmap.height * scale).roundToInt()),
            true
        )
    }

    companion object {
        // Album ids, also known by flutter/lib/models/gallery_model.dart
        private const val ALL = "all"
        private const val FAVORITES = "favorites"
        private const val VIDEOS = "videos"
        private const val BUCKET_PREFIX = "b:"

        private const val TYPE_IMAGE = MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE
        private const val TYPE_VIDEO = MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO

        // By name: the constants moved between classes over Android versions, the columns did not.
        private const val COL_ID = "_id"
        private const val COL_PATH = "_data"
        private const val COL_SIZE = "_size"
        private const val COL_MODIFIED = "date_modified"
        private const val COL_TAKEN = "datetaken"
        private const val COL_TYPE = "media_type"
        private const val COL_DURATION = "duration"
        private const val COL_BUCKET_ID = "bucket_id"
        private const val COL_BUCKET_NAME = "bucket_display_name"
        private const val COL_ORIENTATION = "orientation"
        private const val COL_FAVORITE = "is_favorite"
    }
}
