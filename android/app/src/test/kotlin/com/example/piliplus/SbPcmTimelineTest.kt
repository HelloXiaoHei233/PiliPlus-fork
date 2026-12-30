package com.example.piliplus

import org.junit.Assert.assertTrue
import org.junit.Test

class SbPcmTimelineTest {
    private fun runs(timeline: SbPcmTimeline) =
        timeline.result(byteArrayOf())["runs"] as LongArray

    @Test
    fun negativePreRollKeepsIntervalsEvenIfTheCodecDropsPackets() {
        for (raw in listOf(
            listOf(-21333L, 0L, 21333L),
            listOf(-42667L, -21333L, 0L, 21333L),
        )) {
            for (skip in 0..raw.indexOf(0L)) {
                val timeline = SbPcmTimeline(16000)
                val queued = raw.map(timeline::input)
                assertTrue(queued == raw.map { it - raw.first() })
                for (pts in queued.drop(skip)) timeline.output(pts, 1024, 48000)
                timeline.output(0L, 0, 48000)
                assertTrue(timeline.result(byteArrayOf())["firstInputUs"] == raw.first())
                assertTrue(runs(timeline).contentEquals(longArrayOf(0, raw[skip] - raw.first())))
            }
        }
    }

    @Test
    fun duplicateTimestampsAreNotRepaired() {
        val timeline = SbPcmTimeline(16000)
        timeline.output(timeline.input(-21333L), 1024, 48000)
        assertTrue(runCatching { timeline.output(timeline.input(-21333L), 1024, 48000) }.isFailure)

        val rounded = SbPcmTimeline(16000)
        rounded.output(rounded.input(0L), 1024, 48000)
        assertTrue(runCatching { rounded.output(19332L, 1024, 48000) }.isFailure)
    }

    @Test
    fun mergedFramesAndRoundingAreNotGaps() {
        val timeline = SbPcmTimeline(16000)
        timeline.input(2_000_000)
        var frames = 0L
        repeat(300) { i ->
            val count = if (i % 2 == 0) 2048 else 4096
            val jitter = if (i == 0) 0L else if (i % 2 == 0) 1750L else -1750L
            timeline.output(2_035_000L + frames * 1_000_000L / 44100 + jitter, count, 44100)
            frames += count
        }
        timeline.output(0, 0, 44100)
        assertTrue(runs(timeline).contentEquals(longArrayOf(0, 35000)))
    }

    @Test
    fun equalSampleCountsDistinguishMissingPaddingAndCoreGap() {
        fun trace(gap: Long): LongArray {
            val timeline = SbPcmTimeline(16000)
            timeline.input(25_000_000)
            timeline.input(26_000_000)
            timeline.output(25_000_000, 15 * 48000, 48000)
            timeline.output(40_000_000 + gap, 24 * 48000, 48000)
            return runs(timeline)
        }
        assertTrue(trace(0).contentEquals(longArrayOf(0, 0)))
        assertTrue(trace(1_000_000).contentEquals(longArrayOf(0, 0, 240000, 16000000)))
        assertTrue(runCatching { trace(-100_000) }.isFailure)
    }
}
