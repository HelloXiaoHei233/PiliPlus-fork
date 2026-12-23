package com.example.piliplus

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin
import java.util.LinkedHashMap

/** Streaming, band-limited sample-rate conversion for mono PCM. */
internal class SbPcmResampler(
    private val sourceRate: Int,
    private val targetRate: Int,
    private val baseTaps: Int = 63,
) {
    init {
        require(sourceRate > 0 && targetRate > 0) { "Sample rates must be positive" }
        require(baseTaps >= 15 && baseTaps % 2 == 1) { "The FIR tap count must be odd and at least 15" }
    }

    // Keep the transition width similar as the input rate rises; a fixed tap
    // count would noticeably attenuate upper-band speech/music at 96 kHz.
    private val decimation = max(
        if (sourceRate > targetRate) 2 else 1,
        ceil(sourceRate.toDouble() / targetRate / 1.5).toInt(),
    )
    private val taps = baseTaps * decimation + (if (decimation % 2 == 0) 1 else 0)
    private val halfTaps = taps / 2
    private val cutoff = 0.98 * min(1.0, targetRate.toDouble() / sourceRate)
    private val phases = min(targetRate / gcd(sourceRate, targetRate), MAX_PHASES)
    private val coefficients = coefficientTable(sourceRate, targetRate, taps, phases, cutoff)

    private var samples = FloatArray(0)
    private var size = 0
    private var bufferStart = 0L
    private var inputCount = 0L
    private var nextOutput = 0L
    private var finished = false

    /** Adds one decoded PCM block and emits only samples with complete right context. */
    fun process(input: FloatArray, emit: (Float) -> Unit) {
        check(!finished) { "The resampler is already finished" }
        if (input.isEmpty()) return
        val required = size + input.size
        if (required > samples.size) {
            samples = samples.copyOf(max(required, samples.size * 2))
        }
        input.copyInto(samples, size)
        size = required
        inputCount += input.size
        drain(outputLimit = Long.MAX_VALUE, padEnd = false, emit = emit)
    }

    /** Flushes the filter tail using zero padding and emits the duration-preserving final count. */
    fun finish(emit: (Float) -> Unit) {
        if (finished) return
        finished = true
        val outputLimit = (inputCount.toDouble() * targetRate / sourceRate).roundToLongCompat()
        drain(outputLimit = outputLimit, padEnd = true, emit = emit)
        size = 0
        samples = FloatArray(0)
    }

    private fun drain(outputLimit: Long, padEnd: Boolean, emit: (Float) -> Unit) {
        while (nextOutput < outputLimit) {
            val positionNumerator = nextOutput * sourceRate.toLong()
            var center = positionNumerator / targetRate
            val remainder = positionNumerator % targetRate
            var phase = (remainder.toDouble() * phases / targetRate).roundToInt()
            if (phase == phases) {
                phase = 0
                center++
            }
            if (!padEnd && center + halfTaps >= inputCount) break

            val kernel = coefficients[phase]
            var value = 0.0
            for (tap in kernel.indices) {
                val index = center + tap - halfTaps
                val sample = if (index < 0 || index >= inputCount) {
                    0f
                } else {
                    val local = index - bufferStart
                    check(local >= 0 && local < size) { "Resampler history was discarded too early" }
                    samples[local.toInt()]
                }
                value += sample * kernel[tap]
            }
            emit(value.toFloat().coerceIn(-1f, 1f))
            nextOutput++
        }
        trimHistory()
    }

    private fun trimHistory() {
        val numerator = nextOutput * sourceRate.toLong()
        val carry = ((numerator % targetRate).toDouble() * phases / targetRate).roundToInt() == phases
        val nextCenter = numerator / targetRate + if (carry) 1L else 0L
        val keepFrom = max(0L, nextCenter - halfTaps)
        val discard = min(size.toLong(), max(0L, keepFrom - bufferStart)).toInt()
        if (discard > 0) {
            samples.copyInto(samples, 0, discard, size)
            size -= discard
            bufferStart += discard
        }
    }

    private fun Double.roundToLongCompat(): Long = floor(this + 0.5).toLong()

    companion object {
        private const val MAX_PHASES = 1024
        private const val MAX_CACHED_TABLES = 4
        private val tableLock = Any()
        private val tables = LinkedHashMap<List<Int>, Array<FloatArray>>(8, 0.75f, true)

        private fun gcd(left: Int, right: Int): Int {
            var a = left
            var b = right
            while (b != 0) {
                val remainder = a % b
                a = b
                b = remainder
            }
            return a
        }

        private fun coefficientTable(
            sourceRate: Int,
            targetRate: Int,
            taps: Int,
            phases: Int,
            cutoff: Double,
        ): Array<FloatArray> {
            val key = listOf(sourceRate, targetRate, taps, phases)
            synchronized(tableLock) {
                val cached = tables[key]
                if (cached != null) return cached
                val table = Array(phases) { phase ->
                    val fraction = phase.toDouble() / phases
                    val half = taps / 2
                    val row = FloatArray(taps)
                    var sum = 0.0
                    for (tap in 0 until taps) {
                        val distance = (tap - half).toDouble() - fraction
                        val windowPosition = distance / (half + 1.0)
                        val window = if (abs(windowPosition) >= 1.0) {
                            0.0
                        } else {
                            0.42 + 0.5 * cos(PI * windowPosition) +
                                0.08 * cos(2.0 * PI * windowPosition)
                        }
                        val scaled = cutoff * distance
                        val sinc = if (abs(scaled) < 1e-12) {
                            1.0
                        } else {
                            sin(PI * scaled) / (PI * scaled)
                        }
                        val coefficient = cutoff * sinc * window
                        row[tap] = coefficient.toFloat()
                        sum += coefficient
                    }
                    for (tap in row.indices) row[tap] = (row[tap] / sum).toFloat()
                    row
                }
                tables[key] = table
                if (tables.size > MAX_CACHED_TABLES) {
                    val oldest = tables.entries.iterator()
                    oldest.next()
                    oldest.remove()
                }
                return table
            }
        }
    }
}
