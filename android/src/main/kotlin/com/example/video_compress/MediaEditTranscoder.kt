package com.example.video_compress

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.RectF
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.OverlaySettings
import androidx.media3.effect.BitmapOverlay
import androidx.media3.effect.Crop
import androidx.media3.effect.OverlayEffect
import androidx.media3.effect.Presentation
import androidx.media3.effect.ScaleAndRotateTransformation
import androidx.media3.effect.SingleColorLut
import androidx.media3.effect.StaticOverlaySettings
import androidx.media3.effect.TextureOverlay
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * 영상 위에서 되풀이해 움직이는 덧그림 하나(KIT-1130-1). 장면마다 투명 PNG 한 장.
 */
class VideoEditMotionSpec(
    val framePaths: List<String>,
    /** 장면마다 머무는 시간(ms). */
    val durationsMs: List<Int>,
    /** 자른 화면 기준 0~1(왼쪽 위 기준). */
    val rect: RectF,
    /** 보이는 구간(결과 영상 기준 ms, 끝은 포함하지 않음). null 이면 처음부터·끝까지. */
    val startMs: Int? = null,
    val endMs: Int? = null,
    /** 구간 처음·끝에서 서서히 나타나고 사라지는 시간(ms). 0 이면 바로. */
    val fadeMs: Int = 0,
) {
    companion object {
        fun from(map: Map<*, *>): VideoEditMotionSpec? {
            val paths = (map["framePaths"] as? List<*>)?.filterIsInstance<String>() ?: return null
            val durations = (map["durationsMs"] as? List<*>)?.mapNotNull { (it as? Number)?.toInt() } ?: return null
            val left = (map["left"] as? Number)?.toFloat() ?: return null
            val top = (map["top"] as? Number)?.toFloat() ?: return null
            val width = (map["width"] as? Number)?.toFloat() ?: return null
            val height = (map["height"] as? Number)?.toFloat() ?: return null
            if (paths.isEmpty() || paths.size != durations.size || width <= 0f || height <= 0f) return null
            return VideoEditMotionSpec(
                paths,
                durations.map { max(it, 1) },
                RectF(left, top, left + width, top + height),
                (map["startMs"] as? Number)?.toInt(),
                (map["endMs"] as? Number)?.toInt(),
                max((map["fadeMs"] as? Number)?.toInt() ?: 0, 0),
            )
        }
    }
}

/**
 * 되풀이해 움직이는 덧그림. 장면 그림은 처음에 한 번, 놓일 크기(출력 화면 픽셀)로 읽어 둔다.
 */
private class MotionBitmapOverlay(
    private val frames: List<Bitmap>,
    private val durationsMs: List<Int>,
    private val anchorX: Float,
    private val anchorY: Float,
    private val startMs: Int?,
    private val endMs: Int?,
    private val fadeMs: Int,
) : BitmapOverlay() {
    private val totalMs = max(durationsMs.sum(), 1)

    /** 불투명도 단계(0~ALPHA_STEPS)마다 만들어 둔 설정. */
    private val settingsByStep = HashMap<Int, OverlaySettings>()

    /** 구간 밖이면 0, 구간 처음·끝의 [fadeMs] 동안은 0~1 사이. */
    private fun alphaAt(presentationTimeUs: Long): Float {
        val elapsedMs = presentationTimeUs / US_PER_MS
        if (startMs != null && elapsedMs < startMs) return 0f
        if (endMs != null && elapsedMs >= endMs) return 0f
        if (fadeMs <= 0) return 1f
        var value = 1f
        if (startMs != null) value = min(value, (elapsedMs - startMs).toFloat() / fadeMs)
        if (endMs != null) value = min(value, (endMs - elapsedMs).toFloat() / fadeMs)
        return value.coerceIn(0f, 1f)
    }

    override fun getBitmap(presentationTimeUs: Long): Bitmap {
        // 장면은 구간이 시작한 때부터 센다.
        var rest = ((presentationTimeUs / US_PER_MS - (startMs ?: 0)) % totalMs).toInt()
        if (rest < 0) rest += totalMs
        for (i in durationsMs.indices) {
            rest -= durationsMs[i]
            if (rest < 0) return frames[i]
        }
        return frames.last()
    }

    /** 보이는 구간 밖에서는 투명하게, 구간 처음·끝에서는 서서히. */
    override fun getOverlaySettings(presentationTimeUs: Long): OverlaySettings {
        val step = (alphaAt(presentationTimeUs) * ALPHA_STEPS).roundToInt()
        return settingsByStep.getOrPut(step) {
            StaticOverlaySettings.Builder()
                .setBackgroundFrameAnchor(anchorX, anchorY)
                .setAlphaScale(step.toFloat() / ALPHA_STEPS)
                .build()
        }
    }

    companion object {
        private const val US_PER_MS = 1000L
        private const val ALPHA_STEPS = 20

        /** [output] 은 출력 화면(픽셀). 장면을 하나도 못 읽으면 null. */
        fun create(spec: VideoEditMotionSpec, output: Pair<Int, Int>): MotionBitmapOverlay? {
            val width = max((spec.rect.width() * output.first).roundToInt(), 1)
            val height = max((spec.rect.height() * output.second).roundToInt(), 1)
            val frames = mutableListOf<Bitmap>()
            val durations = mutableListOf<Int>()
            spec.framePaths.forEachIndexed { index, path ->
                val decoded = BitmapFactory.decodeFile(path) ?: return@forEachIndexed
                frames += Bitmap.createScaledBitmap(decoded, width, height, true)
                durations += spec.durationsMs[index]
            }
            if (frames.isEmpty()) return null
            // 덧그림 가운데를 자리의 가운데(NDC -1~1, 위가 +)에 놓는다.
            return MotionBitmapOverlay(
                frames,
                durations,
                spec.rect.centerX() * 2 - 1,
                1 - spec.rect.centerY() * 2,
                spec.startMs,
                spec.endMs,
                spec.fadeMs,
            )
        }
    }
}

/**
 * 앱이 넘긴 동영상 편집 값(채널 `edit` 맵). 계약은 KIT-1127-2 api.md:
 * 방향 맞춤 → 뒤집기 → 회전 → 자르기 → 색 행렬 → 덧그림 → 움직이는 덧그림 → 크기 맞춤.
 */
class VideoEditSpec(
    /** 시계 방향 각도. 90 배수가 아니면 회전한 그림을 덮는 상자가 자르기 기준. */
    val rotationDegrees: Float,
    val flipHorizontal: Boolean,
    /** 0~1 정규화(왼쪽 위 기준), 뒤집기·회전을 적용한 화면 기준. */
    val cropRect: RectF?,
    /** 4x5 행 우선 20개, Flutter ColorFilter.matrix 와 같은 형식(더하는 값 0~255). */
    val colorMatrix: FloatArray?,
    /** 투명 PNG. 자른 화면 전체에 늘려 얹는다. */
    val overlayPath: String?,
    /** 움직이는 덧그림들(멈춘 덧그림 위에 순서대로). */
    val motions: List<VideoEditMotionSpec> = emptyList(),
) {
    val isIdentity: Boolean
        get() {
            val fullCrop = cropRect == null || cropRect == RectF(0f, 0f, 1f, 1f)
            return fullCrop && rotationDegrees % FULL_TURN == 0f && !flipHorizontal &&
                colorMatrix == null && overlayPath == null && motions.isEmpty()
        }

    companion object {
        const val FULL_TURN = 360f
        private const val COLOR_MATRIX_COUNT = 20

        fun from(map: Map<*, *>?): VideoEditSpec? {
            if (map == null) return null
            val crop = (map["cropRect"] as? Map<*, *>)?.let { rect ->
                val left = (rect["left"] as? Number)?.toFloat()
                val top = (rect["top"] as? Number)?.toFloat()
                val width = (rect["width"] as? Number)?.toFloat()
                val height = (rect["height"] as? Number)?.toFloat()
                if (left == null || top == null || width == null || height == null || width <= 0f || height <= 0f) {
                    null
                } else {
                    RectF(max(0f, left), max(0f, top), min(1f, left + width), min(1f, top + height))
                }
            }
            val matrix = (map["colorMatrix"] as? List<*>)
                ?.mapNotNull { (it as? Number)?.toFloat() }
                ?.takeIf { it.size == COLOR_MATRIX_COUNT }
                ?.toFloatArray()
            val overlay = (map["overlayPath"] as? String)?.takeIf { it.isNotEmpty() }
            return VideoEditSpec(
                rotationDegrees = (map["rotationDegrees"] as? Number)?.toFloat() ?: 0f,
                flipHorizontal = map["flipHorizontal"] as? Boolean ?: false,
                cropRect = crop,
                colorMatrix = matrix,
                overlayPath = overlay,
                motions = (map["motions"] as? List<*>)
                    ?.mapNotNull { (it as? Map<*, *>)?.let(VideoEditMotionSpec::from) }
                    ?: emptyList(),
            )
        }
    }
}

/**
 * 편집이 있을 때만 쓰는 Media3 Transformer 경로. 편집 없는 압축은 기존 transcoder 그대로.
 * 메인(Looper) 스레드에서 만들고 시작·취소한다.
 */
class MediaEditTranscoder(
    private val context: Context,
    private val inputPath: String,
    private val outputPath: String,
    private val spec: VideoEditSpec,
    /** 시작(초). */
    private val startSeconds: Int?,
    /** 끝에서 잘라 낼 길이(초) — 기존 Android transcoder(TrimDataSource) 와 같은 뜻. */
    private val trimEndSeconds: Int?,
    private val includeAudio: Boolean,
    private val bitrate: Int?,
    private val maxShortSide: Int,
    private val listener: Listener,
) {
    interface Listener {
        /** 0~100. */
        fun onProgress(percent: Double)
        fun onCompleted()
        fun onFailed(error: Throwable)
    }

    private val handler = Handler(Looper.getMainLooper())
    private var transformer: Transformer? = null
    private var finished = false

    fun start() = start(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)

    /**
     * HDR 원본은 SDR 로 바꿔 내보낸다(색 표·덧그림이 SDR 만 지원, iOS 프리셋 경로와 같은 결과).
     * OpenGL 톤 매핑이 안 되는 기기(에뮬레이터 등)는 한 번만 HDR 을 SDR 로 읽는 방식으로 다시 한다
     * (색이 덜 정확하지만 편집은 들어감).
     */
    private fun start(hdrMode: Int) {
        val source = probe()
        val editedSize = editedSize(source)
        val outputSize = outputSize(editedSize)
        val effects = buildEffects(editedSize, outputSize)

        val clipping = MediaItem.ClippingConfiguration.Builder()
        startSeconds?.let { clipping.setStartPositionMs(it * MS_PER_SECOND) }
        trimEndSeconds?.let {
            if (it > 0 && source.durationMs > 0) clipping.setEndPositionMs(max(0L, source.durationMs - it * MS_PER_SECOND))
        }
        val mediaItem = MediaItem.Builder()
            .setUri(Uri.fromFile(java.io.File(inputPath)))
            .setClippingConfiguration(clipping.build())
            .build()
        val edited = EditedMediaItem.Builder(mediaItem)
            .setRemoveAudio(!includeAudio)
            .setEffects(Effects(listOf(), effects))
            .build()
        val composition = Composition.Builder(EditedMediaItemSequence.Builder(edited).build())
            .setHdrMode(hdrMode)
            .build()

        val encoderFactory = DefaultEncoderFactory.Builder(context.applicationContext).apply {
            bitrate?.let {
                setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(it).build())
            }
        }.build()
        val transformer = Transformer.Builder(context.applicationContext)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(encoderFactory)
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    finish { listener.onCompleted() }
                }

                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    if (hdrMode == Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL && !finished) {
                        handler.removeCallbacksAndMessages(null)
                        java.io.File(outputPath).delete()
                        start(Composition.HDR_MODE_EXPERIMENTAL_FORCE_INTERPRET_HDR_AS_SDR)
                        return
                    }
                    finish { listener.onFailed(exportException) }
                }
            })
            .build()
        this.transformer = transformer
        transformer.start(composition, outputPath)
        pollProgress()
    }

    /** 취소. 완료·실패 알림은 보내지 않는다. */
    fun cancel() {
        finished = true
        handler.removeCallbacksAndMessages(null)
        transformer?.cancel()
        java.io.File(outputPath).delete()
    }

    private fun finish(notify: () -> Unit) {
        if (finished) return
        finished = true
        handler.removeCallbacksAndMessages(null)
        notify()
    }

    private fun pollProgress() {
        val holder = ProgressHolder()
        handler.postDelayed(object : Runnable {
            override fun run() {
                if (finished) return
                if (transformer?.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
                    listener.onProgress(holder.progress.toDouble())
                }
                handler.postDelayed(this, PROGRESS_INTERVAL_MS)
            }
        }, PROGRESS_INTERVAL_MS)
    }

    // MARK: - 크기

    private class Source(val width: Int, val height: Int, val durationMs: Long)

    /** 보이는 방향의 원본 크기(회전 정보 적용)와 길이. */
    private fun probe(): Source {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(inputPath)
            val w = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
            val h = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
            val rotation = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            val duration = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
            val swap = rotation % HALF_TURN != 0
            return Source(if (swap) h else w, if (swap) w else h, duration)
        } finally {
            retriever.release()
        }
    }

    /** 뒤집기·회전(덮는 상자)·자르기 뒤 크기. */
    private fun editedSize(source: Source): Pair<Float, Float> {
        val radians = Math.toRadians(spec.rotationDegrees.toDouble())
        val c = abs(cos(radians)).toFloat()
        val s = abs(sin(radians)).toFloat()
        val w = source.width * c + source.height * s
        val h = source.width * s + source.height * c
        val crop = spec.cropRect ?: return Pair(w, h)
        return Pair(w * crop.width(), h * crop.height())
    }

    /** 기존 규칙과 같게 짧은 변 maxShortSide·긴 변 16:9 이하, 짝수. */
    private fun outputSize(edited: Pair<Float, Float>): Pair<Int, Int> {
        val (w, h) = edited
        val shortSide = min(w, h)
        val longSide = max(w, h)
        if (shortSide <= 0f) return Pair(even(w), even(h))
        val maxLongSide = maxShortSide * WIDE_MAJOR / WIDE_MINOR
        val scale = min(1f, min(maxShortSide / shortSide, maxLongSide / longSide))
        return Pair(even(w * scale), even(h * scale))
    }

    private fun even(value: Float): Int {
        val rounded = value.roundToInt()
        return max(rounded - rounded % EVEN, EVEN)
    }

    // MARK: - 효과

    private fun buildEffects(edited: Pair<Float, Float>, output: Pair<Int, Int>): List<Effect> {
        val effects = mutableListOf<Effect>()
        if (spec.flipHorizontal) {
            effects += ScaleAndRotateTransformation.Builder().setScale(-1f, 1f).build()
        }
        val turn = spec.rotationDegrees % VideoEditSpec.FULL_TURN
        if (turn != 0f) {
            // Media3 는 반시계 방향이 양수.
            effects += ScaleAndRotateTransformation.Builder()
                .setRotationDegrees(((VideoEditSpec.FULL_TURN - turn) % VideoEditSpec.FULL_TURN + VideoEditSpec.FULL_TURN) % VideoEditSpec.FULL_TURN)
                .build()
        }
        spec.cropRect?.let { rect ->
            // 정규화(왼쪽 위 기준) → NDC(-1~1, 위가 +).
            effects += Crop(
                rect.left * 2 - 1,
                rect.right * 2 - 1,
                1 - rect.bottom * 2,
                1 - rect.top * 2,
            )
        }
        spec.colorMatrix?.let { effects += SingleColorLut.createFromCube(lutCube(it)) }
        effects += Presentation.createForWidthAndHeight(output.first, output.second, Presentation.LAYOUT_SCALE_TO_FIT)
        val overlays = mutableListOf<TextureOverlay>()
        spec.overlayPath?.let { path ->
            BitmapFactory.decodeFile(path)?.let { bitmap ->
                // 출력 화면 크기로 맞춘 뒤 얹는다(가운데 기준, 꽉 채움).
                val fitted = Bitmap.createScaledBitmap(bitmap, output.first, output.second, true)
                overlays += BitmapOverlay.createStaticBitmapOverlay(fitted)
            }
        }
        spec.motions.forEach { motion -> MotionBitmapOverlay.create(motion, output)?.let { overlays += it } }
        if (overlays.isNotEmpty()) effects += OverlayEffect(overlays)
        return effects
    }

    /** Flutter ColorFilter.matrix(감마 공간)를 색 표로 굽는다. 표 축 순서는 [r][g][b]. */
    private fun lutCube(m: FloatArray): Array<Array<IntArray>> {
        val n = LUT_SIZE
        val step = COLOR_MAX / (n - 1)
        return Array(n) { ri ->
            Array(n) { gi ->
                IntArray(n) { bi ->
                    val r = ri * step
                    val g = gi * step
                    val b = bi * step
                    fun channel(row: Int): Int {
                        val o = row * 5
                        val v = m[o] * r + m[o + 1] * g + m[o + 2] * b + m[o + 3] * COLOR_MAX + m[o + 4]
                        return v.roundToInt().coerceIn(0, COLOR_MAX.toInt())
                    }
                    Color.argb(COLOR_MAX.toInt(), channel(0), channel(1), channel(2))
                }
            }
        }
    }

    companion object {
        private const val MS_PER_SECOND = 1000L
        private const val PROGRESS_INTERVAL_MS = 100L
        private const val HALF_TURN = 180
        private const val WIDE_MAJOR = 16
        private const val WIDE_MINOR = 9
        private const val EVEN = 2
        private const val LUT_SIZE = 33
        private const val COLOR_MAX = 255f
    }
}
