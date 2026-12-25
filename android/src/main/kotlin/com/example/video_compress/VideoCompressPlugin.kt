package com.example.video_compress

import android.content.Context
import android.net.Uri
import android.util.Log
import com.otaliastudios.transcoder.Transcoder
import com.otaliastudios.transcoder.TranscoderListener
import com.otaliastudios.transcoder.resize.AtMostResizer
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
import java.text.SimpleDateFormat
import java.util.*
import java.util.concurrent.Future

/**
 * VideoCompressPlugin
 */
class VideoCompressPlugin : MethodCallHandler, FlutterPlugin {


    private var _context: Context? = null
    private var _channel: MethodChannel? = null
    private val TAG = "VideoCompressPlugin"
    private val LOG = Logger(TAG)
    private var transcodeFuture:Future<Void>? = null
    // 편집이 있을 때 쓰는 Media3 경로와 그 결과 콜백(취소 때 null 로 답한다).
    private var editTranscoder: MediaEditTranscoder? = null
    private var editResult: MethodChannel.Result? = null
    var channelName = "video_compress"

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = _context;
        val channel = _channel;

        if (context == null || channel == null) {
            Log.w(TAG, "Calling VideoCompress plugin before initialization")
            return
        }

        when (call.method) {
            "getByteThumbnail" -> {
                val path = call.argument<String>("path")
                val quality = call.argument<Int>("quality")!!
                val position = call.argument<Int>("position")!! // to long
                ThumbnailUtility(channelName).getByteThumbnail(path!!, quality, position.toLong(), result)
            }
            "getFileThumbnail" -> {
                val path = call.argument<String>("path")
                val quality = call.argument<Int>("quality")!!
                val position = call.argument<Int>("position")!! // to long
                ThumbnailUtility("video_compress").getFileThumbnail(context, path!!, quality,
                        position.toLong(), result)
            }
            "getMediaInfo" -> {
                val path = call.argument<String>("path")
                result.success(Utility(channelName).getMediaInfoJson(context, path!!).toString())
            }
            "deleteAllCache" -> {
                result.success(Utility(channelName).deleteAllCache(context, result));
            }
            "setLogLevel" -> {
                val logLevel = call.argument<Int>("logLevel")!!
                Logger.setLogLevel(logLevel)
                result.success(true);
            }
            "cancelCompression" -> {
                transcodeFuture?.cancel(true)
                editTranscoder?.cancel()
                editTranscoder = null
                editResult?.success(null)
                editResult = null
                result.success(false);
            }
            "compressVideo" -> {
                val path = call.argument<String>("path")!!
                val quality = call.argument<Int>("quality")!!
                val deleteOrigin = call.argument<Boolean>("deleteOrigin")!!
                val startTime = call.argument<Int>("startTime")
                val duration = call.argument<Int>("duration")
                val includeAudio = call.argument<Boolean>("includeAudio") ?: true
                val frameRate = if (call.argument<Int>("frameRate")==null) 30 else call.argument<Int>("frameRate")
                val targetBitrate = call.argument<Int>("targetBitrate")
                val maxShortSide = call.argument<Int>("maxShortSide")
                val edit = VideoEditSpec.from(call.argument<Map<*, *>>("edit"))

                val tempDir: String = context.getExternalFilesDir("video_compress")!!.absolutePath
                val out = SimpleDateFormat("yyyy-MM-dd hh-mm-ss").format(Date())
                val destPath: String = tempDir + File.separator + "VID_" + out + path.hashCode() + ".mp4"

                if (edit != null && !edit.isIdentity) {
                    startEditTranscode(context, channel, result, path, destPath, edit, startTime, duration,
                        includeAudio, targetBitrate, maxShortSide ?: DEFAULT_MAX_SHORT_SIDE, deleteOrigin)
                    return
                }

                var videoTrackStrategy: TrackStrategy = DefaultVideoStrategy.atMost(340).build();
                val audioTrackStrategy: TrackStrategy

                when (quality) {

                    0 -> {
                      videoTrackStrategy = DefaultVideoStrategy.atMost(720).build()
                    }

                    1 -> {
                        videoTrackStrategy = DefaultVideoStrategy.atMost(360).build()
                    }
                    2 -> {
                        videoTrackStrategy = DefaultVideoStrategy.atMost(640).build()
                    }
                    3 -> {

                        assert(value = frameRate != null)
                        videoTrackStrategy = DefaultVideoStrategy.Builder()
                                .keyFrameInterval(3f)
                                .bitRate(1280 * 720 * 4.toLong())
                                .frameRate(frameRate!!) // will be capped to the input frameRate
                                .build()
                    }
                    4 -> {
                        videoTrackStrategy = DefaultVideoStrategy.atMost(480, 640).build()
                    }
                    5 -> {
                        videoTrackStrategy = DefaultVideoStrategy.atMost(540, 960).build()
                    }
                    6 -> {
                        videoTrackStrategy = DefaultVideoStrategy.atMost(720, 1280).build()
                    }
                    7 -> {
                        videoTrackStrategy = DefaultVideoStrategy.atMost(1080, 1920).build()
                    }                    
                }

                if (targetBitrate != null) {
                    // 프리셋 대신 평균 비트레이트를 지정한다. 짧은 변 maxShortSide,
                    // 긴 변은 그 16:9 비율 이하(원본보다 키우지 않음).
                    val minor = maxShortSide ?: DEFAULT_MAX_SHORT_SIDE
                    val major = minor * WIDE_MAJOR / WIDE_MINOR
                    videoTrackStrategy = DefaultVideoStrategy.Builder()
                        .addResizer(AtMostResizer(minor, major))
                        .bitRate(targetBitrate.toLong())
                        .frameRate(frameRate!!) // will be capped to the input frameRate
                        .keyFrameInterval(TARGET_KEY_FRAME_INTERVAL)
                        .build()
                }

                audioTrackStrategy = if (includeAudio) {
                    val sampleRate = DefaultAudioStrategy.SAMPLE_RATE_AS_INPUT
                    val channels = DefaultAudioStrategy.CHANNELS_AS_INPUT

                    val audioBuilder = DefaultAudioStrategy.builder()
                        .channels(channels)
                        .sampleRate(sampleRate)
                    if (targetBitrate != null) audioBuilder.bitRate(TARGET_AUDIO_BITRATE)
                    audioBuilder.build()
                } else {
                    RemoveTrackStrategy()
                }

                val dataSource = if (startTime != null || duration != null){
                    val source = UriDataSource(context, Uri.parse(path))
                    TrimDataSource(source, (1000 * 1000 * (startTime ?: 0)).toLong(), (1000 * 1000 * (duration ?: 0)).toLong())
                }else{
                    UriDataSource(context, Uri.parse(path))
                }


                transcodeFuture = Transcoder.into(destPath!!)
                        .addDataSource(dataSource)
                        .setAudioTrackStrategy(audioTrackStrategy)
                        .setVideoTrackStrategy(videoTrackStrategy)
                        .setListener(object : TranscoderListener {
                            override fun onTranscodeProgress(progress: Double) {
                                channel.invokeMethod("updateProgress", progress * 100.00)
                            }
                            override fun onTranscodeCompleted(successCode: Int) {
                                channel.invokeMethod("updateProgress", 100.00)
                                val json = Utility(channelName).getMediaInfoJson(context, destPath)
                                json.put("isCancel", false)
                                result.success(json.toString())
                                if (deleteOrigin) {
                                    File(path).delete()
                                }
                            }

                            override fun onTranscodeCanceled() {
                                // 쓰다 만 결과를 지운 뒤에 답한다(답을 받으면 다음 압축이 시작된다).
                                File(destPath).delete()
                                result.success(null)
                            }

                            override fun onTranscodeFailed(exception: Throwable) {
                                File(destPath).delete()
                                result.success(null)
                            }
                        }).transcode()
            }
            else -> {
                result.notImplemented()
            }
        }
    }

    /** 편집(자르기·회전·색·덧그림)이 있으면 Media3 로 굽는다. 결과 JSON 은 기존 경로와 같다. */
    private fun startEditTranscode(
        context: Context, channel: MethodChannel, result: MethodChannel.Result,
        path: String, destPath: String, edit: VideoEditSpec, startTime: Int?, duration: Int?,
        includeAudio: Boolean, targetBitrate: Int?, maxShortSide: Int, deleteOrigin: Boolean,
    ) {
        editResult = result
        val transcoder = MediaEditTranscoder(
            context, path, destPath, edit, startTime, duration, includeAudio, targetBitrate, maxShortSide,
            object : MediaEditTranscoder.Listener {
                override fun onProgress(percent: Double) {
                    channel.invokeMethod("updateProgress", percent)
                }

                override fun onCompleted() {
                    channel.invokeMethod("updateProgress", 100.00)
                    val json = Utility(channelName).getMediaInfoJson(context, destPath)
                    json.put("isCancel", false)
                    editResult?.success(json.toString())
                    editResult = null
                    editTranscoder = null
                    if (deleteOrigin) File(path).delete()
                }

                override fun onFailed(error: Throwable) {
                    Log.e(TAG, "edit transcode failed", error)
                    File(destPath).delete()
                    editResult?.success(null)
                    editResult = null
                    editTranscoder = null
                }
            },
        )
        editTranscoder = transcoder
        try {
            transcoder.start()
        } catch (error: Exception) {
            Log.e(TAG, "edit transcode start failed", error)
            File(destPath).delete()
            editResult?.success(null)
            editResult = null
            editTranscoder = null
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        init(binding.applicationContext, binding.binaryMessenger)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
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
        private const val DEFAULT_MAX_SHORT_SIDE = 720
        private const val WIDE_MAJOR = 16
        private const val WIDE_MINOR = 9
        private const val TARGET_KEY_FRAME_INTERVAL = 2f
        private const val TARGET_AUDIO_BITRATE = 128_000L
    }

}
