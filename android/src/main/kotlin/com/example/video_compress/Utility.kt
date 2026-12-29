package com.example.video_compress

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import org.json.JSONObject
import java.io.File
import java.io.FileDescriptor
import kotlin.math.roundToLong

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
        return checkNotNull(context.contentResolver.openFileDescriptor(Uri.fromFile(file), READ_ONLY)).use {
            readMediaInfo(file, path, it.fileDescriptor)
        }
    }

    private fun readMediaInfo(file: File, path: String, descriptor: FileDescriptor): JSONObject {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(descriptor)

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
            json.put(BITRATE, averageBitrate(filesize, duration))
            val codecs = try {
                readCodecs(descriptor)
            } catch (_: Exception) {
                null
            }
            json.put(VIDEO_CODEC, codecs?.first)
            json.put(AUDIO_CODEC, codecs?.second)
            if (ori != null) {
                json.put("orientation", ori)
            }

            return json
        } finally {
            retriever.release()
        }
    }

    private fun readCodecs(descriptor: FileDescriptor): Pair<String?, String?>? {
        val extractor = MediaExtractor()
        try {
            extractor.setDataSource(descriptor)
            return trackCodecs(List(extractor.trackCount) {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)
            })
        } finally {
            extractor.release()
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
        private const val READ_ONLY = "r"
        private const val VIDEO_CODEC = "videoCodec"
        private const val AUDIO_CODEC = "audioCodec"
        private const val BITRATE = "bitrate"
        private const val VIDEO_PREFIX = "video/"
        private const val AUDIO_PREFIX = "audio/"
        private const val BITS_PER_BYTE_MS = 8_000.0

        internal fun averageBitrate(bytes: Long, durationMs: Long): Long? =
            if (bytes > 0 && durationMs > 0) (bytes * BITS_PER_BYTE_MS / durationMs).roundToLong() else null

        internal fun trackCodecs(types: List<String?>): Pair<String?, String?>? {
            if (types.any { it.isNullOrBlank() }) return null
            val distinct = types.filterNotNull().distinct()
            val video = distinct.filter { it.startsWith(VIDEO_PREFIX) }.singleOrNull()
            val audio = distinct.filter { it.startsWith(AUDIO_PREFIX) }
            if (audio.isNotEmpty() && audio.singleOrNull() == null) return null
            return video to audio.singleOrNull()
        }

        private const val THUMBNAIL_LIMIT = 512
    }
}
