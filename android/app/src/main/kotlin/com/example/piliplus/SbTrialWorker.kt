package com.example.piliplus

import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/** A vendor call need not honor RunOptions. Never block the CPU executor or
 * close a session on another thread while an abandoned run still owns it. */
internal class SbTrialWorker {
    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "sb-nnapi-trial").apply { isDaemon = true; priority = Thread.NORM_PRIORITY - 1 }
    }
    @Volatile private var timedOut = false

    fun retire(close: () -> Unit) {
        executor.execute { runCatching(close) }
    }

    fun <T> bounded(
        job: SbNativeJobs.Job,
        timeoutMs: Long,
        discard: (T) -> Unit = {},
        work: () -> T,
    ): T {
        if (timedOut) throw TimeoutException()
        val result = CompletableFuture<T>()
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(timeoutMs)
        executor.execute {
            try {
                job.checkActive()
                if (!result.isDone) {
                    val value = work()
                    if (!result.complete(value)) discard(value)
                }
            } catch (t: Throwable) {
                result.completeExceptionally(t)
            }
        }
        try {
            while (System.nanoTime() < deadline) {
                job.checkActive()
                try {
                    return result.get(50, TimeUnit.MILLISECONDS)
                } catch (_: TimeoutException) {
                    // Recheck ownership even if native inference is stalled.
                }
            }
            timedOut = true
            throw TimeoutException()
        } catch (e: Exception) {
            if (!result.completeExceptionally(e)) {
                result.thenAccept { value -> retire { discard(value) } }
            }
            throw e
        }
    }
}
