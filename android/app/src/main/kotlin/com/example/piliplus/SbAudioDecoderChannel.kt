package com.example.piliplus

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaDataSource
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.TimeoutException
import java.util.concurrent.Executors
import kotlin.math.min

/**
 * In-memory Android MediaExtractor + MediaCodec audio slice decoder.
 * Decodes fMP4 / MP4 / M4A / FLAC / OGG / WebM audio chunks directly from memory into
 * 16kHz mono 16-bit little-endian PCM bytes with zero temporary files on disk.
 */
object SbAudioDecoderChannel {
    private const val CHANNEL = "com.example.piliplus/sb_audio_decoder"
    private const val TARGET_SAMPLE_RATE = 16000

    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "sb-audio-decoder").apply {
            isDaemon = true
            priority = Thread.NORM_PRIORITY - 1
        }
    }
    private val mainHandler = Handler(Looper.getMainLooper())

    private val jobs = SbNativeJobs()

    fun register(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "cancelDecode" -> {
                        jobs.cancel(call.argument<Number>("requestId")?.toLong())
                        result.success(null)
                    }
                    "decodeBytesTo16kMonoPcm" -> {
                        val timed = call.argument<Boolean>("includeTiming") == true
                        val initBytes = call.argument<ByteArray>("initBytes") ?: ByteArray(0)
                        val mediaBytes = call.argument<ByteArray>("mediaBytes")
                        if (mediaBytes == null || mediaBytes.isEmpty()) {
                            result.error("INVALID_ARGS", "Missing mediaBytes", null)
                            return@setMethodCallHandler
                        }
                        val job = jobs.register(call.argument<Number>("requestId")?.toLong())
                        executor.execute {
                            try {
                                job.checkActive()
                                val timeline = if (timed) SbPcmTimeline(TARGET_SAMPLE_RATE) else null
                                val pcm = decodeBytesTo16kMonoS16Le(initBytes, mediaBytes, job, timeline)
                                val reply = timeline?.result(pcm) ?: pcm
                                job.checkActive()
                                mainHandler.post { result.success(reply) }
                            } catch (t: Throwable) {
                                mainHandler.post {
                                    val code = if (t is TimeoutException) "DECODE_TIMEOUT" else "DECODE_FAILED"
                                    result.error(code, t.message ?: t.toString(), null)
                                }
                            } finally {
                                jobs.finish(job)
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private class ConcatMediaDataSource(
        private val header: ByteArray,
        private val body: ByteArray,
    ) : MediaDataSource() {
        private val totalSize: Long = header.size.toLong() + body.size.toLong()

        override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
            if (position < 0L || size < 0 || position >= totalSize) return -1
            if (size == 0) return 0
            val avail = min(size.toLong(), totalSize - position).toInt()
            var copied = 0
            var curPos = position
            if (curPos < header.size) {
                val n = min(avail, header.size - curPos.toInt())
                System.arraycopy(header, curPos.toInt(), buffer, offset, n)
                copied += n
                curPos += n
            }
            if (copied < avail) {
                val bodyOff = (curPos - header.size).toInt()
                val n = avail - copied
                System.arraycopy(body, bodyOff, buffer, offset + copied, n)
                copied += n
            }
            return copied
        }

        override fun getSize(): Long = totalSize

        override fun close() {}
    }

    private fun decodeBytesTo16kMonoS16Le(
        initBytes: ByteArray,
        mediaBytes: ByteArray,
        job: SbNativeJobs.Job,
        timeline: SbPcmTimeline?,
    ): ByteArray {
        val extractor = MediaExtractor()
        val dataSource = ConcatMediaDataSource(initBytes, mediaBytes)
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(dataSource)
            var audioTrackIndex = -1
            var trackFormat: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: ""
                if (mime.startsWith("audio/")) {
                    audioTrackIndex = i
                    trackFormat = format
                    break
                }
            }
            if (audioTrackIndex < 0 || trackFormat == null) {
                throw IllegalStateException("No audio track found in media slice")
            }

            extractor.selectTrack(audioTrackIndex)
            val mime = trackFormat.getString(MediaFormat.KEY_MIME)!!
            var srcSampleRate = trackFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var srcChannels = trackFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            var pcmEncoding = AudioFormat.ENCODING_PCM_16BIT

            job.checkActive()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                trackFormat.setInteger(MediaFormat.KEY_PCM_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
            }
            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(trackFormat, null, null, 0)
            codec.start()

            val estCapacity = (mediaBytes.size * 3).coerceIn(65536, 3 * 1024 * 1024)
            val pcmOut = ByteArrayOutputStream(estCapacity)
            val bufferInfo = MediaCodec.BufferInfo()
            val clock = timeline ?: SbPcmTimeline(TARGET_SAMPLE_RATE)
            var sawInputEOS = false
            var sawOutputEOS = false

            var activeSampleRate: Int? = null
            var resampler: SbPcmResampler? = null
            var emittedSamples = 0L
            val outByteBuf = ByteBuffer.allocate(16384).order(ByteOrder.LITTLE_ENDIAN)

            fun flushOutBuf() {
                if (outByteBuf.position() > 0) {
                    pcmOut.write(outByteBuf.array(), 0, outByteBuf.position())
                    outByteBuf.clear()
                }
            }

            fun writeSample(sample: Float) {
                if ((emittedSamples and 0x0fffL) == 0L) job.checkActive()
                if (outByteBuf.remaining() < 2) flushOutBuf()
                outByteBuf.putShort(floatToS16(sample))
                emittedSamples++
            }

            val watchdog = SbDecodeProgress()
            while (!sawOutputEOS) {
                job.checkActive()
                var progressed = false
                if (!sawInputEOS) {
                    val inIdx = codec.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        progressed = true
                        val inBuf = codec.getInputBuffer(inIdx)!!
                        val sampleSize = extractor.readSampleData(inBuf, 0)
                        if (sampleSize < 0) {
                            codec.queueInputBuffer(
                                inIdx,
                                0,
                                0,
                                0L,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM
                            )
                            sawInputEOS = true
                        } else {
                            val pts = clock.input(extractor.sampleTime)
                            codec.queueInputBuffer(inIdx, 0, sampleSize, pts, 0)
                            extractor.advance()
                        }
                    }
                }

                val outIdx = codec.dequeueOutputBuffer(bufferInfo, 10_000)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        progressed = true
                        val outFmt = codec.outputFormat
                        if (outFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            val outputRate = outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                            require(activeSampleRate == null || activeSampleRate == outputRate) {
                                "PCM sample rate changed during decode"
                            }
                            srcSampleRate = outputRate
                        }
                        if (outFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            srcChannels = outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                        }
                        if (outFmt.containsKey(MediaFormat.KEY_PCM_ENCODING)) {
                            pcmEncoding = outFmt.getInteger(MediaFormat.KEY_PCM_ENCODING)
                        }
                    }
                    outIdx >= 0 -> {
                        if ((bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            sawOutputEOS = true
                        }
                        val outBuf = codec.getOutputBuffer(outIdx)
                        if (outBuf != null && bufferInfo.size > 0) {
                            progressed = true
                            outBuf.position(bufferInfo.offset)
                            outBuf.limit(bufferInfo.offset + bufferInfo.size)
                            outBuf.order(ByteOrder.LITTLE_ENDIAN)

                            require(srcSampleRate > 0) { "Invalid PCM sample rate: $srcSampleRate" }
                            val monoFrames = extractMonoFloats(
                                outBuf,
                                bufferInfo.size,
                                srcChannels,
                                pcmEncoding,
                            )
                            val nFrames = monoFrames.size
                            if (nFrames > 0) {
                                val previousRate = activeSampleRate
                                require(previousRate == null || previousRate == srcSampleRate) {
                                    "PCM sample rate changed during decode"
                                }
                                activeSampleRate = srcSampleRate
                                timeline?.output(bufferInfo.presentationTimeUs, nFrames, srcSampleRate)
                                if (srcSampleRate == TARGET_SAMPLE_RATE) {
                                    require(resampler == null) {
                                        "PCM sample rate changed during decode"
                                    }
                                    for (sample in monoFrames) writeSample(sample)
                                } else {
                                    val filter = resampler
                                        ?: SbPcmResampler(srcSampleRate, TARGET_SAMPLE_RATE)
                                            .also { resampler = it }
                                    filter.process(monoFrames, ::writeSample)
                                }
                            }
                        }
                        codec.releaseOutputBuffer(outIdx, false)
                    }
                }
                watchdog.poll(progressed || sawOutputEOS)
            }
            resampler?.finish(::writeSample)
            flushOutBuf()
            return pcmOut.toByteArray()
        } finally {
            runCatching { codec?.stop() }
            runCatching { codec?.release() }
            runCatching { extractor.release() }
            runCatching { dataSource.close() }
        }
    }

    private fun extractMonoFloats(
        buf: ByteBuffer,
        byteLen: Int,
        channels: Int,
        encoding: Int,
    ): FloatArray {
        require(channels > 0) { "Invalid PCM channel count: $channels" }
        val ch = channels
        val invCh = 1.0f / ch
        return when (encoding) {
            AudioFormat.ENCODING_PCM_FLOAT -> {
                val totalFloats = byteLen / 4
                val frames = totalFloats / ch
                val out = FloatArray(frames)
                val fb = buf.asFloatBuffer()
                var idx = 0
                for (f in 0 until frames) {
                    var sum = 0f
                    for (c in 0 until ch) {
                        val v = fb.get(idx++)
                        if (v.isFinite()) sum += v
                    }
                    out[f] = (sum * invCh).coerceIn(-1f, 1f)
                }
                out
            }
            AudioFormat.ENCODING_PCM_8BIT -> {
                val frames = byteLen / ch
                val out = FloatArray(frames)
                val basePos = buf.position()
                var idx = 0
                for (f in 0 until frames) {
                    var sum = 0f
                    for (c in 0 until ch) {
                        val u = buf.get(basePos + idx++).toInt() and 0xFF
                        sum += (u - 128) / 128f
                    }
                    out[f] = (sum * invCh).coerceIn(-1f, 1f)
                }
                out
            }
            AudioFormat.ENCODING_PCM_24BIT_PACKED -> {
                var off = buf.position()
                FloatArray(byteLen / 3 / ch) {
                    var sum = 0f
                    repeat(ch) {
                        val lo = buf.get(off++).toInt() and 0xff
                        val mid = buf.get(off++).toInt() and 0xff
                        val hi = buf.get(off++).toInt() // Sign-extend the high byte.
                        sum += (lo or (mid shl 8) or (hi shl 16)) / 8388608f
                    }
                    (sum * invCh).coerceIn(-1f, 1f)
                }
            }
            AudioFormat.ENCODING_PCM_32BIT -> {
                val samples = buf.asIntBuffer()
                FloatArray(byteLen / 4 / ch) {
                    var sum = 0f
                    repeat(ch) { sum += samples.get() / 2147483648f }
                    (sum * invCh).coerceIn(-1f, 1f)
                }
            }
            AudioFormat.ENCODING_PCM_16BIT -> {
                val totalShorts = byteLen / 2
                val frames = totalShorts / ch
                val out = FloatArray(frames)
                val sb = buf.asShortBuffer()
                var idx = 0
                for (f in 0 until frames) {
                    var sum = 0f
                    for (c in 0 until ch) {
                        sum += sb.get(idx++) / 32768f
                    }
                    out[f] = (sum * invCh).coerceIn(-1f, 1f)
                }
                out
            }
            else -> throw IllegalArgumentException("Unsupported PCM encoding: $encoding")
        }
    }

    private fun floatToS16(v: Float): Short {
        val clamped = if (v.isFinite()) v.coerceIn(-1f, 1f) else 0f
        val scaled = if (clamped < 0f) (clamped * 32768f).toInt() else (clamped * 32767f).toInt()
        return scaled.coerceIn(-32768, 32767).toShort()
    }
}
