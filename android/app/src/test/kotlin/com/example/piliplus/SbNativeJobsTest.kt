package com.example.piliplus

import java.util.concurrent.CancellationException
import java.util.concurrent.TimeoutException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SbNativeJobsTest {
    @Test
    fun timeoutTargetsOneJobAndSeekCancelsPendingJobs() {
        val jobs = SbNativeJobs()
        val first = jobs.register(1)
        val next = jobs.register(2)
        var stopped = 0
        val result = runCatching {
            first.interruptible({ stopped++ }) {
                jobs.cancel(1)
                jobs.cancel(1)
            }
        }
        assertTrue(result.exceptionOrNull() is CancellationException)
        assertEquals(1, stopped)
        jobs.finish(first)
        jobs.cancel(1)
        next.checkActive()
        jobs.cancel(null)
        assertTrue(runCatching { next.checkActive() }.exceptionOrNull() is CancellationException)
        jobs.finish(next)
        jobs.register(3).checkActive()
    }

    @Test
    fun queuedLoadCanExpireWithoutInterruptingAnotherSessionOrProbe() {
        val creates = SbNativeJobs()
        val runs = SbNativeJobs()
        val queued = creates.register(10)
        val probe = creates.register(11)
        val playing = runs.register(12)
        runs.cancel(null)
        assertTrue(runCatching { playing.checkActive() }.exceptionOrNull() is CancellationException)
        probe.checkActive()
        creates.cancel(10)
        var entered = false
        val result = runCatching {
            queued.interruptible({ error("not started") }) { entered = true }
        }
        assertTrue(result.exceptionOrNull() is CancellationException)
        assertTrue(!entered)
        probe.checkActive()
    }

    @Test
    fun progressExtendsDrainButEndlessEmptyBuffersTimeOut() {
        val watchdog = SbDecodeProgress(0)
        watchdog.poll(false, 4_999_999_999L)
        watchdog.poll(true, 5_000_000_000L)
        watchdog.poll(false, 9_999_999_999L)
        val failure = runCatching { watchdog.poll(false, 10_000_000_000L) }
        assertTrue(failure.exceptionOrNull() is TimeoutException)
    }
}
