package com.example.video_compress

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import com.otaliastudios.transcoder.Transcoder
import com.otaliastudios.transcoder.TranscoderListener
import com.otaliastudios.transcoder.resize.AtMostResizer
import com.otaliastudios.transcoder.source.DataSourceWrapper
import com.otaliastudios.transcoder.source.TrimDataSource
import com.otaliastudios.transcoder.source.UriDataSource
import com.otaliastudios.transcoder.strategy.DefaultAudioStrategy
import com.otaliastudios.transcoder.strategy.DefaultVideoStrategy
import com.otaliastudios.transcoder.strategy.RemoveTrackStrategy
import com.otaliastudios.transcoder.strategy.TrackStrategy
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import com.otaliastudios.transcoder.internal.utils.Logger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.Future

/**
 * VideoCompressPlugin
 */
class VideoCompressPlugin : MethodCallHandler, FlutterPlugin {


    private var _context: Context? = null
    private var _channel: MethodChannel? = null
    private val main = Handler(Looper.getMainLooper())
    private var active: Compression? = null
    var channelName = "video_compress"

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = _context;
        val channel = _channel;

        if (context == null || channel == null) {
            Log.w(TAG, "Calling VideoCompress plugin before initialization")
            return
        }

        when (call.method) {
            BYTE_THUMBNAIL, FILE_THUMBNAIL -> background(result) {
                val path = call.argument<String>(PATH)!!
                val quality = call.argument<Int>(QUALITY)!!
                val position = call.argument<Int>(POSITION)!!.toLong()
                val thumbnails = ThumbnailUtility(channelName)
                if (call.method == BYTE_THUMBNAIL) thumbnails.getByteThumbnail(path, quality, position)
                else thumbnails.getFileThumbnail(context, path, quality, position)
            }
            "getMediaInfo" -> background(result) {
                Utility(channelName).getMediaInfoJson(context, call.argument<String>(PATH)!!).toString()
            }
            "deleteAllCache" -> background(result) { Utility(channelName).deleteAllCache(context) }
            "setLogLevel" -> {
                val logLevel = call.argument<Int>("logLevel")!!
                Logger.setLogLevel(logLevel)
                result.success(true);
            }
            "cancelCompression" -> {
                active?.cancel()
                result.success(false)
            }
            "compressVideo" -> {
                if (active != null) return result.success(null)
                val job = Compression(context, channel, call, result)
                active = job
                job.start()
            }
            else -> result.notImplemented()
        }
    }

    private fun background(result: MethodChannel.Result, action: () -> Any?) {
        io.execute {
            try {
                val value = action()
                main.post { result.success(value) }
            } catch (_: Exception) {
                main.post { result.error(channelName, MEDIA_ERROR, null) }
            }
        }
    }

    private inner class Compression(
        private val context: Context,
        private val channel: MethodChannel,
        call: MethodCall,
        private val result: MethodChannel.Result,
    ) {
        private val path = call.argument<String>(PATH)!!
        private val quality = call.argument<Int>(QUALITY)!!
        private val deleteOrigin = call.argument<Boolean>(DELETE_ORIGIN)!!
        private val startTime = call.argument<Int>(START_TIME)
        private val duration = call.argument<Int>(DURATION)
        private val includeAudio = call.argument<Boolean>(INCLUDE_AUDIO) ?: true
        private val frameRate = call.argument<Int>(FRAME_RATE)?.takeIf { it > 0 }
            ?: CompressionPolicy.DEFAULT_FRAME_RATE
        private val targetBitrate = call.argument<Int>(TARGET_BITRATE)
        private val legacyRate = call.argument<Boolean>(LEGACY_RATE) == true
        private val maxShortSide = call.argument<Int>(MAX_SHORT_SIDE) ?: CompressionPolicy.DEFAULT_MAX_SHORT_SIDE
        private val edit = VideoEditSpec.from(call.argument<Map<*, *>>(EDIT))?.takeUnless { it.isIdentity }
        private val state = CompressionState(targetBitrate != null, edit != null)
        private var output: File? = null
        private var media: MediaEditTranscoder? = null
        private var legacyRunning = false
        private var legacyFuture: Future<Void>? = null

        fun start() {
            io.execute {
                val file = try {
                    context.getExternalFilesDir(channelName)?.let {
                        File(it, OUTPUT_PREFIX + UUID.randomUUID() + OUTPUT_SUFFIX)
                    }
                } catch (_: Exception) {
                    null
                }
                main.post {
                    if (file == null) return@post reply(null)
                    output = file
                    if (!state.cancelled) runAttempt(file)
                }
            }
        }

        private fun runAttempt(file: File) {
            val attempt = state.engine
            Log.i(TAG, ENGINE_LOG + attempt.name)
            if (attempt == Engine.TRANSCODER) {
                legacyRunning = true
                io.execute {
                    try {
                        startLegacy(file)
                    } catch (_: Exception) {
                        main.post { legacyFinished(false) }
                    }
                }
                return
            }

            val encoder = MediaEditTranscoder(
                context, path, file.absolutePath, edit, frameRate, startTime, duration, includeAudio,
                targetBitrate, maxShortSide, legacyRate, object : MediaEditTranscoder.Listener {
                    override fun onProgress(percent: Double) = progress(attempt, percent)
                    override fun onCompleted() = completed(attempt, file)
                    override fun onFailed(error: Throwable) = failed(attempt)
                },
            )
            media = encoder
            io.execute {
                try {
                    val composition = encoder.prepare(attempt == Engine.MEDIA3_AS_SDR)
                    main.post {
                        if (!state.accepts(attempt)) return@post
                        try {
                            encoder.start(composition)
                        } catch (_: Exception) {
                            encoder.cancel()
                            failed(attempt)
                        }
                    }
                } catch (_: Exception) {
                    main.post { failed(attempt) }
                }
            }
        }

        fun cancel() {
            if (!state.cancel()) return
            if (legacyRunning) {
                legacyFuture?.cancel(true)
                return
            }
            media?.cancel()
            cleanUp()
        }

        private fun progress(attempt: Engine, percent: Double) {
            if (state.accepts(attempt) && percent < CompressionPolicy.COMPLETE &&
                state.report(percent, SystemClock.elapsedRealtime())) {
                channel.invokeMethod(UPDATE_PROGRESS, percent)
            }
        }

        private fun completed(attempt: Engine, file: File) {
            if (!state.accepts(attempt)) return
            io.execute {
                val json = try {
                    Utility(channelName).getMediaInfoJson(context, file.absolutePath).put(IS_CANCEL, false).toString()
                } catch (_: Exception) {
                    null
                }
                main.post {
                    if (!state.accepts(attempt)) return@post
                    if (json == null) return@post failed(attempt)
                    if (state.report(CompressionPolicy.COMPLETE, SystemClock.elapsedRealtime())) {
                        channel.invokeMethod(UPDATE_PROGRESS, CompressionPolicy.COMPLETE)
                    }
                    reply(json)
                }
            }
        }

        private fun failed(attempt: Engine) {
            if (!state.accepts(attempt)) return
            val retry = state.retry(attempt, media?.hdr == true)
            media = null
            cleanUp(retry)
        }

        private fun cleanUp(retry: Boolean = false) {
            val file = output
            io.execute {
                val removed = try {
                    file == null || file.delete() || !file.exists()
                } catch (_: SecurityException) {
                    false
                }
                main.post {
                    if (retry && !state.cancelled && removed && file != null) runAttempt(file)
                    else reply(null)
                }
            }
        }

        private fun reply(json: String?) {
            state.replyOnce {
                if (active === this) active = null
                if (json != null && deleteOrigin) io.execute { File(path).delete() }
                result.success(json)
            }
        }

        private fun legacyFinished(success: Boolean) {
            if (!legacyRunning) return
            legacyRunning = false
            legacyFuture = null
            if (success && !state.cancelled) completed(Engine.TRANSCODER, checkNotNull(output))
            else cleanUp()
        }

        private fun startLegacy(file: File) {
            val videoTrackStrategy = if (targetBitrate != null) {
                DefaultVideoStrategy.Builder()
                    .addResizer(AtMostResizer(maxShortSide, CompressionPolicy.maxLongSide(maxShortSide)))
                    .bitRate(targetBitrate.toLong())
                    .frameRate(frameRate)
                    .keyFrameInterval(CompressionPolicy.KEY_FRAME_INTERVAL)
                    .build()
            } else when (quality) {
                DEFAULT -> DefaultVideoStrategy.atMost(HD_HEIGHT).build()
                LOW -> DefaultVideoStrategy.atMost(LOW_SIDE).build()
                MEDIUM -> DefaultVideoStrategy.atMost(VGA_WIDTH).build()
                HIGHEST -> DefaultVideoStrategy.Builder()
                    .keyFrameInterval(PRESET_KEY_FRAME_INTERVAL)
                    .bitRate(PRESET_BITRATE)
                    .frameRate(frameRate)
                    .build()
                VGA -> DefaultVideoStrategy.atMost(VGA_HEIGHT, VGA_WIDTH).build()
                QHD -> DefaultVideoStrategy.atMost(QHD_HEIGHT, QHD_WIDTH).build()
                HD -> DefaultVideoStrategy.atMost(HD_HEIGHT, HD_WIDTH).build()
                FULL_HD -> DefaultVideoStrategy.atMost(FULL_HD_HEIGHT, FULL_HD_WIDTH).build()
                else -> DefaultVideoStrategy.atMost(FALLBACK_SIDE).build()
            }

            val audioTrackStrategy: TrackStrategy = if (includeAudio) {
                val sampleRate = DefaultAudioStrategy.SAMPLE_RATE_AS_INPUT
                val channels = DefaultAudioStrategy.CHANNELS_AS_INPUT

                val audioBuilder = DefaultAudioStrategy.builder()
                    .channels(channels)
                    .sampleRate(sampleRate)
                if (targetBitrate != null) audioBuilder.bitRate(CompressionPolicy.AUDIO_BITRATE.toLong())
                audioBuilder.build()
            } else {
                RemoveTrackStrategy()
            }
            val source = UriDataSource(context, Uri.parse(path))
            val trimmed = if (startTime != null || duration != null) {
                TrimDataSource(source, CompressionPolicy.US_PER_SECOND * (startTime ?: 0),
                    CompressionPolicy.US_PER_SECOND * (duration ?: 0))
            } else source

            lateinit var future: Future<Void>
            val dataSource = object : DataSourceWrapper(trimmed) {
                override fun initialize() {
                    io.execute {
                        main.post {
                            if (!legacyRunning) return@post
                            legacyFuture = future
                            if (state.cancelled) future.cancel(true)
                        }
                    }
                    super.initialize()
                }
            }
            future = Transcoder.into(file.absolutePath)
                .addDataSource(dataSource)
                .setAudioTrackStrategy(audioTrackStrategy)
                .setVideoTrackStrategy(videoTrackStrategy)
                .setListenerHandler(main)
                .setListener(object : TranscoderListener {
                    override fun onTranscodeProgress(progress: Double) =
                        progress(Engine.TRANSCODER, progress * CompressionPolicy.COMPLETE)
                    override fun onTranscodeCompleted(successCode: Int) = legacyFinished(true)
                    override fun onTranscodeCanceled() = legacyFinished(false)
                    override fun onTranscodeFailed(exception: Throwable) = legacyFinished(false)
                }).transcode()
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        init(binding.applicationContext, binding.binaryMessenger)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        active?.cancel()
        _channel?.setMethodCallHandler(null)
        _context = null
        _channel = null
    }

    private fun init(context: Context, messenger: BinaryMessenger) {
        val channel = MethodChannel(messenger, channelName)
        channel.setMethodCallHandler(this)
        _context = context
        _channel = channel
    }

    companion object {
        private const val TAG = "video_compress"
        private const val DEFAULT = 0
        private const val LOW = 1
        private const val MEDIUM = 2
        private const val HIGHEST = 3
        private const val VGA = 4
        private const val QHD = 5
        private const val HD = 6
        private const val FULL_HD = 7
        private const val FALLBACK_SIDE = 340
        private const val LOW_SIDE = 360
        private const val VGA_HEIGHT = 480
        private const val VGA_WIDTH = 640
        private const val QHD_HEIGHT = 540
        private const val QHD_WIDTH = 960
        private const val HD_HEIGHT = 720
        private const val HD_WIDTH = 1280
        private const val FULL_HD_HEIGHT = 1080
        private const val FULL_HD_WIDTH = 1920
        private const val PRESET_KEY_FRAME_INTERVAL = 3f
        private const val PRESET_BITRATE = 3_686_400L
        private const val PATH = "path"
        private const val QUALITY = "quality"
        private const val POSITION = "position"
        private const val BYTE_THUMBNAIL = "getByteThumbnail"
        private const val DELETE_ORIGIN = "deleteOrigin"
        private const val START_TIME = "startTime"
        private const val DURATION = "duration"
        private const val INCLUDE_AUDIO = "includeAudio"
        private const val FRAME_RATE = "frameRate"
        private const val TARGET_BITRATE = "targetBitrate"
        private const val LEGACY_RATE = "legacyRate"
        private const val MAX_SHORT_SIDE = "maxShortSide"
        private const val EDIT = "edit"
        private const val FILE_THUMBNAIL = "getFileThumbnail"
        private const val MEDIA_ERROR = "Media operation failed"
        private const val OUTPUT_PREFIX = "VID_"
        private const val OUTPUT_SUFFIX = ".mp4"
        private const val ENGINE_LOG = "engine="
        private const val UPDATE_PROGRESS = "updateProgress"
        private const val IS_CANCEL = "isCancel"
        private val io = Executors.newSingleThreadExecutor()
    }
}
