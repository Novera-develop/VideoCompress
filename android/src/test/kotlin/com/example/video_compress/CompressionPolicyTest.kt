package com.example.video_compress

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicBoolean

class CompressionPolicyTest {
    @Test fun readsTrackMimeTypesWithoutAssumingTrackOrderOrAudio() {
        assertEquals(AVC to AAC, Utility.trackCodecs(listOf(AAC, AVC)))
        assertEquals(HEVC to null, Utility.trackCodecs(listOf(HEVC)))
        assertNull(Utility.trackCodecs(listOf(AVC, null)))
        assertNull(Utility.trackCodecs(listOf(AVC, AAC, OPUS)))
        assertNull(Utility.trackCodecs(listOf(AVC, HEVC))?.first)
    }

    @Test fun bitrateUsesWholeFileAndRequiresPositiveSizeAndDuration() {
        assertEquals(TARGET.toLong(), Utility.averageBitrate(FILE_BYTES, CLIP_MS))
        assertNull(Utility.averageBitrate(FILE_BYTES, 0))
        assertNull(Utility.averageBitrate(0, CLIP_MS))
    }

    @Test fun cbrRequiresAndroid12AndABitrate() {
        val disabled = AtomicBoolean()
        fun usesCbr(api: Int, bitrate: Int?) = CbrAttempt(disabled).create(
            api, bitrate, direct = { it == TARGET }, fallback = { false },
        )
        assertFalse(usesCbr(ANDROID_11, TARGET))
        assertFalse(usesCbr(ANDROID_12, null))
        assertTrue(usesCbr(ANDROID_12, TARGET))
        assertTrue(usesCbr(ANDROID_13, TARGET))
    }

    @Test fun failedCbrCreationFallsBackOnceAndSkipsLaterAttemptsInThisProcess() {
        val disabled = AtomicBoolean()
        var directCalls = 0
        var defaultCalls = 0
        fun create() = CbrAttempt(disabled).create(ANDROID_13, TARGET,
            direct = {
                directCalls++
                throw IllegalArgumentException()
            },
            fallback = { ++defaultCalls },
        )
        assertEquals(1, create())
        assertEquals(2, create())
        assertEquals(1, directCalls)
    }

    @Test fun failedCbrExportUsesDefaultForHdrRetryAndLaterRequests() {
        val disabled = AtomicBoolean()
        val state = CompressionState(hasBitrate = true, hasEdit = false)
        val first = CbrAttempt(disabled)
        fun usesCbr(attempt: CbrAttempt) =
            attempt.create(ANDROID_13, TARGET, direct = { true }, fallback = { false })
        assertTrue(usesCbr(first))
        first.onExportFailure()
        assertTrue(state.retry(Engine.MEDIA3, hdr = true))
        assertEquals(Engine.MEDIA3_AS_SDR, state.engine)
        assertFalse(usesCbr(CbrAttempt(disabled)))
        assertTrue(state.retry(Engine.MEDIA3_AS_SDR, hdr = true))
        assertEquals(Engine.TRANSCODER, state.engine)
        assertFalse(usesCbr(CbrAttempt(disabled)))
        assertTrue(usesCbr(CbrAttempt(AtomicBoolean())))
    }

    @Test fun errorBeforeVideoEncodingDoesNotDisableCbr() {
        val disabled = AtomicBoolean()
        CbrAttempt(disabled).onExportFailure()
        assertFalse(disabled.get())
    }

    @Test fun defaultFactoryFailureIsPassedToExistingRetryLogic() {
        val attempt = CbrAttempt(AtomicBoolean())
        assertThrows(IllegalStateException::class.java) {
            attempt.create<Boolean>(ANDROID_13, TARGET,
                direct = { throw IllegalArgumentException() },
                fallback = { throw IllegalStateException() },
            )
        }
    }

    @Test fun scalesLandscapeAndPortraitWithoutUpscaling() {
        assertEquals(1280 to 720, CompressionPolicy.outputSize(1920f, 1080f, 720))
        assertEquals(720 to 1280, CompressionPolicy.outputSize(1080f, 1920f, 720))
        assertEquals(320 to 240, CompressionPolicy.outputSize(320f, 240f, 1080))
    }

    @Test fun boundsLongSideAndAlignsOddDimensions() {
        assertEquals(1280 to 320, CompressionPolicy.outputSize(2560f, 640f, 720))
        assertEquals(638 to 478, CompressionPolicy.outputSize(639f, 479f, 720))
        assertEquals(720 to 720, CompressionPolicy.outputSize(1081f, 1081f, 720))
    }

    @Test fun capsOnlyFasterSources() {
        assertEquals(30f, CompressionPolicy.frameRate(60f, CompressionPolicy.DEFAULT_FRAME_RATE))
        assertEquals(24f, CompressionPolicy.frameRate(60f, 24))
        assertEquals(23.976f, CompressionPolicy.frameRate(23.976f, 30))
        assertEquals(30f, CompressionPolicy.frameRate(-1f, 30))
    }

    @Test fun selectsFramesByTimestampIncludingNonIntegerRatios() {
        fun count(rate: Int, limit: Int, frames: Int = rate): Int {
            val selector = FrameSelector(limit)
            return (0 until frames).count { selector.keep(500_000L + it * 1_000_000L / rate) }
        }
        assertEquals(30, count(60, 30))
        assertEquals(30, count(40, 30))
        assertEquals(24, count(60, 24))
        assertEquals(24, count(24, 30))
        assertEquals(15, count(60, 30, 30))
        assertEquals(1, count(60, 30, 1))
    }

    @Test fun trimsSecondsFromEndWithoutRoundingShortClips() {
        assertEquals(8500L, CompressionPolicy.endPositionMs(10500L, 2))
        assertNull(CompressionPolicy.endPositionMs(500L, 0))
        assertNull(CompressionPolicy.endPositionMs(500L, null))
        assertNull(CompressionPolicy.endPositionMs(0L, 1))
    }

    @Test fun presetStaysOnTranscoder() {
        val state = CompressionState(hasBitrate = false, hasEdit = false)
        assertEquals(Engine.TRANSCODER, state.engine)
        assertFalse(state.retry(Engine.TRANSCODER, hdr = true))
    }

    @Test fun bitrateRetriesOnceAndRejectsLateMedia3Callbacks() {
        val state = CompressionState(hasBitrate = true, hasEdit = false)
        assertEquals(Engine.MEDIA3, state.engine)
        assertTrue(state.retry(Engine.MEDIA3, hdr = false))
        assertFalse(state.accepts(Engine.MEDIA3))
        assertFalse(state.retry(Engine.MEDIA3, hdr = true))
        assertEquals(Engine.TRANSCODER, state.engine)
        assertFalse(state.retry(Engine.TRANSCODER, hdr = false))
    }

    @Test fun hdrUsesBothModesBeforeTranscoder() {
        val state = CompressionState(hasBitrate = true, hasEdit = false)
        assertTrue(state.retry(Engine.MEDIA3, hdr = true))
        assertEquals(Engine.MEDIA3_AS_SDR, state.engine)
        assertTrue(state.retry(Engine.MEDIA3_AS_SDR, hdr = true))
        assertEquals(Engine.TRANSCODER, state.engine)
        assertFalse(state.retry(Engine.TRANSCODER, hdr = true))
    }

    @Test fun neverDropsVisualEdits() {
        for (bitrate in listOf(true, false)) {
            val state = CompressionState(hasBitrate = bitrate, hasEdit = true)
            assertEquals(Engine.MEDIA3, state.engine)
            assertFalse(state.retry(Engine.MEDIA3, hdr = false))
            assertTrue(state.retry(Engine.MEDIA3, hdr = true))
            assertFalse(state.retry(Engine.MEDIA3_AS_SDR, hdr = true))
        }
    }

    @Test fun cancelDuringRetryDoesNotAffectNextRequest() {
        val previous = CompressionState(hasBitrate = true, hasEdit = false)
        previous.retry(Engine.MEDIA3, hdr = true)
        assertTrue(previous.cancel())
        assertFalse(previous.cancel())
        assertFalse(previous.retry(Engine.MEDIA3_AS_SDR, hdr = true))
        assertFalse(previous.report(100.0, 500L))
        val replies = mutableListOf<Boolean>()
        previous.replyOnce { replies += previous.cancelled }
        val next = CompressionState(hasBitrate = true, hasEdit = false)
        previous.replyOnce { replies += false }
        assertTrue(next.accepts(Engine.MEDIA3))
        next.replyOnce { replies += next.cancelled }
        assertEquals(listOf(true, false), replies)
    }

    @Test fun cancelAfterCompletionIsIgnored() {
        val state = CompressionState(hasBitrate = false, hasEdit = false)
        val replies = mutableListOf<Boolean>()
        state.replyOnce { replies += state.cancelled }
        assertFalse(state.cancel())
        assertFalse(state.accepts(Engine.TRANSCODER))
        state.replyOnce { replies += true }
        assertEquals(listOf(false), replies)
    }

    @Test fun filtersDuplicatesAndRegressionsButAlwaysReportsCompletion() {
        val state = CompressionState(hasBitrate = true, hasEdit = false)
        assertTrue(state.report(5.0, 0L))
        assertFalse(state.report(10.0, 249L))
        assertTrue(state.report(10.0, 250L))
        assertFalse(state.report(10.0, 500L))
        state.retry(Engine.MEDIA3, hdr = false)
        assertFalse(state.report(1.0, 501L))
        assertTrue(state.report(20.0, 502L))
        assertTrue(state.report(100.0, 503L))
        assertFalse(state.report(100.0, 504L))
    }

    companion object {
        private const val AVC = "video/avc"
        private const val HEVC = "video/hevc"
        private const val AAC = "audio/mp4a-latm"
        private const val OPUS = "audio/opus"
        private const val FILE_BYTES = 3_750_000L
        private const val CLIP_MS = 10_000L
        private const val TARGET = 3_000_000
        private const val ANDROID_11 = 30
        private const val ANDROID_12 = 31
        private const val ANDROID_13 = 33
    }
}
