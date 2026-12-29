package com.example.video_compress

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import org.json.JSONObject
import java.io.File

class Utility(private val channelName: String) {

    fun isLandscapeImage(orientation: Int) = orientation != 90 && orientation != 270

    fun deleteFile(file: File) {
        if (file.exists()) {
            file.delete()
        }
    }

    fun timeStrToTimestamp(time: String): Long {
        val timeArr = time.split(":")
        val hour = Integer.parseInt(timeArr[0])
        val min = Integer.parseInt(timeArr[1])
        val secArr = timeArr[2].split(".")
        val sec = Integer.parseInt(secArr[0])
        val mSec = Integer.parseInt(secArr[1])

        val timeStamp = (hour * 3600 + min * 60 + sec) * 1000 + mSec
        return timeStamp.toLong()
    }

    fun getMediaInfoJson(context: Context, path: String): JSONObject {
        val file = File(path)
        val retriever = MediaMetadataRetriever()

        try {
            retriever.setDataSource(context, Uri.fromFile(file))

            val durationStr = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
            val title = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE) ?: ""
            val author = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_AUTHOR) ?: ""
            val widthStr = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
            val heightStr = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
            val duration = checkNotNull(durationStr).toLong()
            var width = checkNotNull(widthStr).toLong()
            var height = checkNotNull(heightStr).toLong()
            val filesize = file.length()
            val orientation = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.JELLY_BEAN_MR1) {
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
            } else {
                null
            }
            val ori = orientation?.toIntOrNull()
            if (ori != null && !isLandscapeImage(ori)) {
                val tmp = width
                width = height
                height = tmp
            }

            val json = JSONObject()

            json.put("path", path)
            json.put("title", title)
            json.put("author", author)
            json.put("width", width)
            json.put("height", height)
            json.put("duration", duration)
            json.put("filesize", filesize)
            if (ori != null) {
                json.put("orientation", ori)
            }

            return json
        } finally {
            retriever.release()
        }
    }

    fun getBitmap(path: String, position: Long): Bitmap {
        val retriever = MediaMetadataRetriever()
        val bitmap = try {
            retriever.setDataSource(path)
            checkNotNull(retriever.getFrameAtTime(position, MediaMetadataRetriever.OPTION_CLOSEST_SYNC))
        } finally {
            retriever.release()
        }
        val max = maxOf(bitmap.width, bitmap.height)
        if (max <= THUMBNAIL_LIMIT) return bitmap
        val scale = THUMBNAIL_LIMIT.toFloat() / max
        return Bitmap.createScaledBitmap(bitmap, Math.round(scale * bitmap.width),
            Math.round(scale * bitmap.height), true)
    }

    fun getFileNameWithGifExtension(path: String): String {
        val file = File(path)
        var fileName = ""
        val gifSuffix = "gif"
        val dotGifSuffix = ".$gifSuffix"

        if (file.exists()) {
            val name = file.name
            fileName = name.replaceAfterLast(".", gifSuffix)

            if (!fileName.endsWith(dotGifSuffix)) {
                fileName += dotGifSuffix
            }
        }
        return fileName
    }

    fun deleteAllCache(context: Context) = context.getExternalFilesDir(channelName)?.deleteRecursively()

    companion object {
        private const val THUMBNAIL_LIMIT = 512
    }
}
