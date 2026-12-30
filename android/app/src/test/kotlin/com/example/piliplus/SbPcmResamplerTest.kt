package com.example.piliplus

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

class SbPcmResamplerTest {
    @Test
    fun preservesPassbandAndSuppressesDownsamplingAliasAcrossSampleRates() {
        for (sourceRate in intArrayOf(22_050, 32_000, 44_100, 48_000, 96_000)) {
            val source = FloatArray(sourceRate * 2) { i ->
                (
                    0.22 * sin(2.0 * PI * 1_000 * i / sourceRate) +
                        0.10 * sin(2.0 * PI * 5_000 * i / sourceRate) +
                        0.08 * sin(2.0 * PI * 7_000 * i / sourceRate) +
                        0.18 * sin(2.0 * PI * 10_000 * i / sourceRate)
                    ).toFloat()
            }

            val output = resample(source, sourceRate, intArrayOf(source.size))

            assertEquals(
                "duration at $sourceRate Hz",
                (source.size.toDouble() * 16_000 / sourceRate).toInt(),
                output.size,
            )
            assertTrue("5 kHz passband at $sourceRate Hz", amplitude(output, 5_000.0) > 0.099)
            assertTrue("7 kHz passband at $sourceRate Hz", amplitude(output, 7_000.0) > 0.074)
            assertTrue("10 kHz alias at $sourceRate Hz", amplitude(output, 6_000.0) < 0.002)
        }
    }

    @Test
    fun outputDoesNotDependOnMediaCodecBufferBoundaries() {
        val sourceRate = 48_000
        val source = FloatArray(sourceRate * 2 + 37) { i ->
            (
                0.22 * sin(2.0 * PI * 1_000 * i / sourceRate) +
                    0.12 * sin(2.0 * PI * 5_000 * i / sourceRate) +
                    0.18 * sin(2.0 * PI * 10_000 * i / sourceRate)
                ).toFloat()
        }

        val whole = resample(source, sourceRate, intArrayOf(source.size))
        val split = resample(source, sourceRate, intArrayOf(1, 17, 193, 4_096, 37, 8_191))

        assertEquals(whole.size, split.size)
        assertTrue(whole.indices.maxOf { abs(whole[it] - split[it]) } < 1e-6f)
    }

    @Test
    fun roundedPhaseAdvancesCenterBeforeCheckingLookahead() {
        // At 47999 Hz output 1 rounds to phase 1024, i.e. input index 3.
        val impulse = FloatArray(200) { if (it == 3) 1f else 0f }
        val whole = resample(impulse, 47_999, intArrayOf(200))
        val split = resample(impulse, 47_999, intArrayOf(66, 1, 13))
        assertTrue(whole[1] > 0.32f)
        assertTrue(whole.contentEquals(split))
    }

    @Test
    fun handlesShortFinalChunkAndEmptyInput() {
        assertEquals(0, resample(floatArrayOf(), 48_000, intArrayOf(1)).size)
        val output = resample(floatArrayOf(1f, -1f, 0.5f), 48_000, intArrayOf(1))
        assertEquals(1, output.size)
        assertTrue(output.all(Float::isFinite))
    }

    private fun resample(input: FloatArray, sourceRate: Int, chunkSizes: IntArray): FloatArray {
        val output = ArrayList<Float>()
        val resampler = SbPcmResampler(sourceRate, 16_000)
        var offset = 0
        var chunk = 0
        while (offset < input.size) {
            val end = minOf(input.size, offset + chunkSizes[chunk++ % chunkSizes.size])
            resampler.process(input.copyOfRange(offset, end), output::add)
            offset = end
        }
        resampler.finish(output::add)
        return output.toFloatArray()
    }

    private fun amplitude(samples: FloatArray, hz: Double, skipSeconds: Double = 0.05): Double {
        val start = (skipSeconds * 16_000).toInt()
        val count = samples.size - start * 2
        var re = 0.0
        var im = 0.0
        for (i in 0 until count) {
            val phase = 2.0 * PI * hz * i / 16_000
            val sample = samples[start + i]
            re += sample * cos(phase)
            im -= sample * sin(phase)
        }
        return 2.0 * sqrt(re * re + im * im) / count
    }
}
