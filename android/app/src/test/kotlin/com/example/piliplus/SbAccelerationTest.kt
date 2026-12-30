package com.example.piliplus

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

class SbAccelerationTest {
    @Test
    fun abandonedTrialCannotBlockTheCpuQueueOrPublishItsSession() {
        val worker = SbTrialWorker()
        val jobs = SbNativeJobs()
        val release = CountDownLatch(1)
        val dropped = CountDownLatch(1)
        val result = runCatching {
            worker.bounded(jobs.register(1), 200, { _: String -> dropped.countDown() }) {
                release.await(3, TimeUnit.SECONDS)
                "late session"
            }
        }
        assertTrue(result.exceptionOrNull() is TimeoutException)
        assertTrue(runCatching {
            worker.bounded(jobs.register(2), 1000) { "must not run" }
        }.exceptionOrNull() is TimeoutException)
        release.countDown()
        assertTrue(dropped.await(2, TimeUnit.SECONDS))
    }

    @Test
    fun providerRegistrationAloneIsNotExecution() {
        assertFalse(SbAcceleration.dispatchedToNnapi("NnapiExecutionProvider"))
        assertFalse(SbAcceleration.dispatchedToNnapi("""{"provider":"CPUExecutionProvider"}"""))
        assertTrue(SbAcceleration.dispatchedToNnapi("""{"args":{"provider": "NnapiExecutionProvider"}}"""))
    }

    @Test
    fun CPUFallbackOnWrongSizeOrInvalidFeatures() {
        val cpu = floatArrayOf(-1f, 1f, 2f)
        assertTrue(SbAcceleration.compatible(cpu, floatArrayOf(-1f, 1.0001f, 2f)))
        assertFalse(SbAcceleration.compatible(cpu, floatArrayOf(-1f, 1f)))
        assertFalse(SbAcceleration.compatible(cpu, floatArrayOf(-1f, Float.NaN, 2f)))
        assertFalse(SbAcceleration.compatible(cpu, floatArrayOf(-1f, 1.01f, 2f)))
        assertFalse(SbAcceleration.compatible(FloatArray(3), FloatArray(3)))
    }
}
