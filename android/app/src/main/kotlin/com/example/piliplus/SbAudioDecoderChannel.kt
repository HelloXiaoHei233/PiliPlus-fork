package com.example.piliplus

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min

/**
 * Native Android MediaExtractor + MediaCodec audio slice decoder.
 * Decodes fMP4 / MP4 / M4A / FLAC / OGG / WebM audio chunks into 16kHz mono 16-bit PCM (.pcm)
 * on a dedicated single-thread background pool with zero external library overhead.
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

    fun register(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "decodeTo16kMonoPcm" -> {
                        val inputPath = call.argument<String>("inputPath")
                        val outputPath = call.argument<String>("outputPath")
                        if (inputPath.isNullOrEmpty() || outputPath.isNullOrEmpty()) {
                            result.error("INVALID_ARGS", "Missing inputPath or outputPath", null)
                            return@setMethodCallHandler
                        }
                        executor.execute {
                            try {
                                val samples = decodeFileTo16kMonoS16Le(File(inputPath), File(outputPath))
                                mainHandler.post {
                                    result.success(mapOf("samples" to samples))
                                }
                            } catch (t: Throwable) {
                                mainHandler.post {
                                    result.error("DECODE_FAILED", t.message ?: t.toString(), null)
                                }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun decodeFileTo16kMonoS16Le(inputFile: File, outputFile: File): Int {
        if (!inputFile.exists() || inputFile.length() == 0L) {
            throw IllegalArgumentException("Input audio slice does not exist or is empty")
        }

        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(inputFile.absolutePath)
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
            var srcSampleRate = if (trackFormat.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                trackFormat.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else {
                48000
            }
            var srcChannels = if (trackFormat.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                trackFormat.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            } else {
                2
            }
            var pcmEncoding = AudioFormat.ENCODING_PCM_16BIT

            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(trackFormat, null, null, 0)
            codec.start()

            outputFile.parentFile?.mkdirs()
            FileOutputStream(outputFile).use { fos ->
                val bufferInfo = MediaCodec.BufferInfo()
                var sawInputEOS = false
                var sawOutputEOS = false

                // Linear resampler state across buffers
                var srcPos = 0.0
                var prevMonoSample = 0f
                var hasPrevSample = false
                var totalOutSamples = 0
                val outByteBuf = ByteBuffer.allocate(16384).order(ByteOrder.LITTLE_ENDIAN)

                fun flushOutBuf() {
                    if (outByteBuf.position() > 0) {
                        fos.write(outByteBuf.array(), 0, outByteBuf.position())
                        outByteBuf.clear()
                    }
                }

                while (!sawOutputEOS) {
                    if (!sawInputEOS) {
                        val inIdx = codec.dequeueInputBuffer(10_000)
                        if (inIdx >= 0) {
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
                                val pts = max(0L, extractor.sampleTime)
                                codec.queueInputBuffer(inIdx, 0, sampleSize, pts, 0)
                                extractor.advance()
                            }
                        }
                    }

                    val outIdx = codec.dequeueOutputBuffer(bufferInfo, 10_000)
                    when {
                        outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                            val outFmt = codec.outputFormat
                            if (outFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                                srcSampleRate = max(8000, outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE))
                            }
                            if (outFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                                srcChannels = max(1, outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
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
                                outBuf.position(bufferInfo.offset)
                                outBuf.limit(bufferInfo.offset + bufferInfo.size)
                                outBuf.order(ByteOrder.LITTLE_ENDIAN)

                                val monoFrames = extractMonoFloats(outBuf, bufferInfo.size, srcChannels, pcmEncoding)
                                val nFrames = monoFrames.size
                                if (nFrames > 0) {
                                    if (srcSampleRate == TARGET_SAMPLE_RATE) {
                                        for (i in 0 until nFrames) {
                                            if (outByteBuf.remaining() < 2) flushOutBuf()
                                            outByteBuf.putShort(floatToS16(monoFrames[i]))
                                            totalOutSamples++
                                        }
                                    } else {
                                        val step = srcSampleRate.toDouble() / TARGET_SAMPLE_RATE.toDouble()
                                        if (!hasPrevSample) {
                                            prevMonoSample = monoFrames[0]
                                            hasPrevSample = true
                                            srcPos = 0.0
                                        }
                                        // Continuity from previous buffer's last sample (-1..0) and within current [0..nFrames-1)
                                        while (srcPos < nFrames - 1) {
                                            val s: Float = if (srcPos < 0.0) {
                                                val frac = (srcPos + 1.0).toFloat().coerceIn(0f, 1f)
                                                prevMonoSample + frac * (monoFrames[0] - prevMonoSample)
                                            } else {
                                                val idx = srcPos.toInt()
                                                val frac = (srcPos - idx).toFloat()
                                                val a = monoFrames[idx]
                                                val b = monoFrames[min(nFrames - 1, idx + 1)]
                                                a + frac * (b - a)
                                            }
                                            if (outByteBuf.remaining() < 2) flushOutBuf()
                                            outByteBuf.putShort(floatToS16(s))
                                            totalOutSamples++
                                            srcPos += step
                                        }
                                        prevMonoSample = monoFrames[nFrames - 1]
                                        srcPos -= nFrames.toDouble()
                                    }
                                }
                            }
                            codec.releaseOutputBuffer(outIdx, false)
                        }
                    }
                }
                flushOutBuf()
                return totalOutSamples
            }
        } finally {
            try {
                codec?.stop()
            } catch (_: Throwable) {}
            try {
                codec?.release()
            } catch (_: Throwable) {}
            try {
                extractor.release()
            } catch (_: Throwable) {}
        }
    }

    private fun extractMonoFloats(
        buf: ByteBuffer,
        byteLen: Int,
        channels: Int,
        encoding: Int
    ): FloatArray {
        val ch = max(1, channels)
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
            else -> {
                // Default PCM_16BIT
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
        }
    }

    private fun floatToS16(v: Float): Short {
        val clamped = if (v.isFinite()) v.coerceIn(-1f, 1f) else 0f
        val scaled = if (clamped < 0f) (clamped * 32768f).toInt() else (clamped * 32767f).toInt()
        return scaled.coerceIn(-32768, 32767).toShort()
    }
}
