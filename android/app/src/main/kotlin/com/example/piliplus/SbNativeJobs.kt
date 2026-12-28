package com.example.piliplus

import java.util.concurrent.CancellationException
import java.util.concurrent.TimeoutException

/** One registry per native channel. Include queued jobs so that a timeout
 * before execution does not start expensive work later. */
internal class SbNativeJobs {
    private val pending = mutableSetOf<Job>()

    @Synchronized
    fun register(id: Long?): Job = Job(id).also { pending.add(it) }

    @Synchronized
    fun cancel(id: Long?) {
        // A seek or page exit cancels the whole current generation. A Dart
        // deadline only targets the call that actually timed out.
        for (job in pending) if (id == null || job.id == id) job.cancel()
    }

    @Synchronized
    fun finish(job: Job) {
        pending.remove(job)
    }

    class Job(val id: Long?) {
        @Volatile private var cancelled = false
        private var terminate: (() -> Unit)? = null

        fun checkActive() {
            if (cancelled) throw CancellationException("Request cancelled")
        }

        @Synchronized
        fun cancel() {
            if (cancelled) return
            cancelled = true
            terminate?.invoke()
        }

        fun <T> interruptible(stop: () -> Unit, run: () -> T): T {
            synchronized(this) {
                checkActive()
                terminate = stop
            }
            try {
                return run().also { checkActive() }
            } finally {
                // Detach before RunOptions.close(), even when cancellation races return.
                synchronized(this) { terminate = null }
            }
        }
    }
}

internal class SbDecodeProgress(private var lastNanos: Long = System.nanoTime()) {
    fun poll(progress: Boolean, nowNanos: Long = System.nanoTime()) {
        if (progress) lastNanos = nowNanos
        else if (nowNanos - lastNanos >= 5_000_000_000L) {
            throw TimeoutException("Audio decoder stalled")
        }
    }
}
