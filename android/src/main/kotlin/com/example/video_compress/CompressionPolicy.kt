package com.example.video_compress

import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt

internal object CompressionPolicy {
    const val DEFAULT_MAX_SHORT_SIDE = 720
    const val DEFAULT_FRAME_RATE = 30
    const val KEY_FRAME_INTERVAL = 2f
    const val AUDIO_BITRATE = 128_000
    const val PROGRESS_INTERVAL_MS = 250L
    const val COMPLETE = 100.0
    const val MS_PER_SECOND = 1000L
    const val US_PER_SECOND = 1_000_000L
    private const val WIDE_MAJOR = 16
    private const val WIDE_MINOR = 9
    private const val EVEN = 2

    fun maxLongSide(shortSide: Int) = shortSide * WIDE_MAJOR / WIDE_MINOR

    fun outputSize(width: Float, height: Float, limit: Int): Pair<Int, Int> {
        val scale = minOf(1f, limit / minOf(width, height), maxLongSide(limit) / maxOf(width, height))
        fun even(value: Float): Int {
            val rounded = (value * scale).roundToInt()
            return (rounded - rounded % EVEN).coerceAtLeast(EVEN)
        }
        return even(width) to even(height)
    }

    fun frameRate(input: Float, limit: Int): Float =
        if (input > 0) minOf(input, limit.toFloat()) else limit.toFloat()

    fun endPositionMs(durationMs: Long, trimEndSeconds: Int?): Long? =
        if (durationMs > 0 && trimEndSeconds != null && trimEndSeconds > 0) {
            (durationMs - trimEndSeconds * MS_PER_SECOND).coerceAtLeast(0L)
        } else null
}

internal class CbrAttempt(private val disabled: AtomicBoolean = disabledForProcess) {
    @Volatile private var usingCbr = false

    fun <T : Any> create(api: Int, bitrate: Int?, direct: (Int) -> T, fallback: () -> T): T {
        if (api >= ANDROID_12 && bitrate != null && !disabled.get()) {
            try {
                val encoder = direct(bitrate)
                usingCbr = true
                return encoder
            } catch (_: Exception) {
                disabled.set(true)
            }
        }
        return fallback()
    }

    fun onExportFailure() {
        if (usingCbr) disabled.set(true)
    }

    companion object {
        private const val ANDROID_12 = 31
        private val disabledForProcess = AtomicBoolean()
    }
}

internal class FrameSelector(private val limit: Int) {
    private var firstUs: Long? = null
    private var lastSlot = -1L

    fun keep(timeUs: Long): Boolean {
        val start = firstUs ?: timeUs.also { firstUs = it }
        val slot = (timeUs - start + ROUNDING_US) * limit / CompressionPolicy.US_PER_SECOND
        if (slot <= lastSlot) return false
        lastSlot = slot
        return true
    }

    companion object {
        private const val ROUNDING_US = 1L
    }
}

internal enum class Engine { MEDIA3, MEDIA3_AS_SDR, TRANSCODER }

internal class CompressionState(hasBitrate: Boolean, private val hasEdit: Boolean) {
    var engine = if (hasBitrate || hasEdit) Engine.MEDIA3 else Engine.TRANSCODER
        private set
    var cancelled = false
        private set
    private var replied = false
    private var lastProgress: Double? = null
    private var lastTimeMs = 0L

    fun accepts(attempt: Engine) = !cancelled && !replied && attempt == engine

    fun retry(attempt: Engine, hdr: Boolean): Boolean {
        if (!accepts(attempt)) return false
        engine = when {
            attempt == Engine.MEDIA3 && hdr -> Engine.MEDIA3_AS_SDR
            attempt != Engine.TRANSCODER && !hasEdit -> Engine.TRANSCODER
            else -> return false
        }
        return true
    }

    fun cancel(): Boolean {
        if (cancelled || replied) return false
        cancelled = true
        return true
    }

    fun replyOnce(reply: () -> Unit) {
        if (replied) return
        replied = true
        reply()
    }

    fun report(percent: Double, nowMs: Long): Boolean {
        if (cancelled || replied || !percent.isFinite()) return false
        val previous = lastProgress
        if (previous != null && (percent <= previous ||
                percent < CompressionPolicy.COMPLETE && nowMs - lastTimeMs < CompressionPolicy.PROGRESS_INTERVAL_MS)) {
            return false
        }
        lastProgress = percent
        lastTimeMs = nowMs
        return true
    }
}
