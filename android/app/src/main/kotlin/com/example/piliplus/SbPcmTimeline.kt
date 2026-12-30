package com.example.piliplus

/**
 * Consecutive PCM output on the decoder's PTS clock. Each pair is
 * (offset in resampled PCM, microseconds relative to the first input PTS).
 * Compare with the accumulated source-frame count, not an assumed AAC size.
 */
internal class SbPcmTimeline(private val targetRate: Int) {
    private val runs = ArrayList<Long>()
    private var frames = 0L
    private var anchorFrame = 0L
    private var anchorUs = 0L
    private var sourceRate = 0
    private var inputUs: Long? = null

    // MediaCodec may require non-negative PTS. Translate the entire slice,
    // never clamp individual priming packets onto the same timestamp.
    private var shiftUs = 0L
    fun input(ptsUs: Long): Long {
        if (inputUs == null) {
            inputUs = ptsUs
            shiftUs = -minOf(ptsUs, 0L)
        }
        return (ptsUs + shiftUs).also { require(it >= 0) { "Invalid audio PTS" } }
    }

    fun output(codecPtsUs: Long, count: Int, rate: Int) {
        if (count == 0) return // Empty EOS buffers have no timeline.
        val ptsUs = codecPtsUs - shiftUs
        require(count > 0 && rate > 0 && (sourceRate == 0 || sourceRate == rate))
        val firstInput = checkNotNull(inputUs) { "Output before audio input" }
        sourceRate = rate
        val expected = anchorUs + ((frames - anchorFrame) * 1_000_000L + rate / 2) / rate
        // Check on the source clock before rounding frame offsets to 16 kHz.
        require(frames == 0L || ptsUs >= expected - 2_000L) { "PCM timestamp rewind" }
        if (frames == 0L || ptsUs > expected + 2_000L) {
            runs.add((frames * targetRate + rate / 2) / rate)
            runs.add(ptsUs - firstInput)
            anchorUs = ptsUs
            anchorFrame = frames
        }
        frames += count
    }

    fun result(pcm: ByteArray): Map<String, Any> {
        check(runs.isNotEmpty()) { "Missing PCM timestamps" }
        return mapOf(
            "pcm" to pcm,
            "firstInputUs" to checkNotNull(inputUs),
            "runs" to runs.toLongArray(),
        )
    }
}
