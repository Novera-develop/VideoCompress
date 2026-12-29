package com.example.video_compress

import android.content.Context
import android.graphics.Bitmap
import java.io.ByteArrayOutputStream
import java.io.File

class ThumbnailUtility(private val channelName: String) {
    private val utility = Utility(channelName)

    fun getByteThumbnail(path: String, quality: Int, position: Long): ByteArray {
        val bmp = utility.getBitmap(path, position)
        try {
            val stream = ByteArrayOutputStream()
            check(bmp.compress(Bitmap.CompressFormat.JPEG, quality, stream))
            return stream.toByteArray()
        } finally {
            bmp.recycle()
        }
    }

    fun getFileThumbnail(context: Context, path: String, quality: Int, position: Long): String {
        val bytes = getByteThumbnail(path, quality, position)
        val dir = checkNotNull(context.getExternalFilesDir(channelName))
        val file = File(dir, File(path).nameWithoutExtension + JPEG_SUFFIX)
        file.writeBytes(bytes)
        return file.absolutePath
    }

    companion object {
        private const val JPEG_SUFFIX = ".jpg"
    }
}
