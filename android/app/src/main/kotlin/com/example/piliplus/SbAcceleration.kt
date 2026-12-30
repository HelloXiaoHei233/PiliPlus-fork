package com.example.piliplus

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtProvider
import ai.onnxruntime.OrtSession
import ai.onnxruntime.providers.NNAPIFlags
import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.os.PowerManager
import java.io.File
import java.nio.FloatBuffer
import java.nio.IntBuffer
import java.util.EnumSet
import java.util.UUID
import kotlin.math.abs
import kotlin.math.sqrt

/** DEV only. A provider being registered is not evidence it ran any nodes.
 * Probe with synthetic features only. Never profile the user's audio. */
internal object SbAcceleration {
    fun pressure(context: Context): String {
        val memory = ActivityManager.MemoryInfo()
        (context.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager).getMemoryInfo(memory)
        if (memory.lowMemory) return "memory"
        if (Build.VERSION.SDK_INT >= 29) {
            val power = context.getSystemService(Context.POWER_SERVICE) as PowerManager
            if (power.currentThermalStatus >= PowerManager.THERMAL_STATUS_SEVERE) return "thermal"
        }
        return "ok"
    }

    data class Trial(val session: OrtSession?, val detail: String)

    fun tryEncoder(
        context: Context, env: OrtEnvironment, model: File, threads: Int,
        job: SbNativeJobs.Job,
    ): Trial {
        if (Build.VERSION.SDK_INT < 29 || !OrtEnvironment.getAvailableProviders().contains(OrtProvider.NNAPI)) {
            return Trial(null, "本机不支持 NNAPI，使用 CPU")
        }
        if (pressure(context) != "ok") return Trial(null,"设备繁忙，使用 CPU")
        val prefix = File(context.cacheDir, "sb-trial-${UUID.randomUUID()}")
        var candidate: OrtSession? = null
        var accepted = false
        try {
            val session = OrtSession.SessionOptions().use { opts ->
                opts.setIntraOpNumThreads(threads.coerceIn(1, 4))
                opts.setInterOpNumThreads(1)
                opts.addNnapi(EnumSet.of(NNAPIFlags.CPU_DISABLED))
                opts.enableProfiling(prefix.absolutePath)
                env.createSession(model.absolutePath, opts)
            }
            candidate = session
            val frames = 567
            val features = FloatArray(frames * 560) { ((it * 37 % 1021) - 510) / 512f }
            val shape = longArrayOf(1, frames.toLong(), 560)
            OnnxTensor.createTensor(env, FloatBuffer.wrap(features), shape).use { input ->
                OnnxTensor.createTensor(env, IntBuffer.wrap(intArrayOf(frames)), longArrayOf(1)).use { count ->
                    val inputs = mapOf("speech" to input, "speech_lengths" to count)
                    fun evaluate(target: OrtSession): FloatArray = OrtSession.RunOptions().use { opts ->
                        job.interruptible({ opts.setTerminate(true) }) {
                            target.run(inputs,opts).use { output ->
                                val encoded = output.get("encoder_out").get() as OnnxTensor
                                check(encoded.info.shape.contentEquals(longArrayOf(1, frames.toLong(), 512)))
                                FloatArray(frames * 512).also { encoded.floatBuffer.get(it) }
                            }
                        }
                    }
                    val actual = evaluate(session)
                    val profile = File(session.endProfiling())
                    check(profile.parentFile == prefix.parentFile && profile.name.startsWith(prefix.name))
                    val dispatched = profile.useLines { lines -> lines.any(::dispatchedToNnapi) }
                    if (!dispatched) return Trial(null, "模型未分配到 NNAPI，使用 CPU")
                    job.checkActive()
                    if (pressure(context) != "ok") return Trial(null, "设备繁忙，使用 CPU")
                    fun measure(target: OrtSession): Long = List(3) {
                        val start = System.nanoTime()
                        evaluate(target)
                        (System.nanoTime() - start) / 1_000_000
                    }.sorted()[1]
                    // This temporary reference belongs only to the experiment;
                    // the playback CPU session remains usable after a timeout.
                    val cpuMs = OrtSession.SessionOptions().use { opts ->
                        opts.setIntraOpNumThreads(threads.coerceIn(1, 4))
                        opts.setInterOpNumThreads(1)
                        env.createSession(model.absolutePath, opts).use { reference ->
                            if (!compatible(evaluate(reference), actual)) {
                                return Trial(null, "输出校验未通过，使用 CPU")
                            }
                            measure(reference)
                        }
                    }
                    val hardwareMs = measure(session)
                    val timing = "NNAPI ${hardwareMs}ms · CPU ${cpuMs}ms"
                    if (hardwareMs >= cpuMs) return Trial(null, "$timing · 继续使用 CPU")
                    accepted = true
                    return Trial(session, "$timing · 已启用混合加速")
                }
            }
        } finally {
            if (!accepted) runCatching { candidate?.close() }
            // ORT appends a timestamp. Remove only this self-test's profile.
            prefix.parentFile?.listFiles()?.filter { it.name.startsWith(prefix.name) && it.extension == "json" }
                ?.forEach { it.delete() }
        }
    }

    private val provider = Regex(""""provider"\s*:\s*"NnapiExecutionProvider"""", RegexOption.IGNORE_CASE)

    internal fun dispatchedToNnapi(line: String): Boolean = provider.containsMatchIn(line)

    internal fun compatible(cpu: FloatArray, trial: FloatArray): Boolean {
        if (cpu.size != trial.size) return false
        var error = 0.0
        var energy = 0.0
        for (i in cpu.indices) {
            val x = cpu[i].toDouble()
            val delta = x - trial[i]
            if (!delta.isFinite() || abs(delta) > 0.1) return false
            error += delta * delta
            energy += x * x
        }
        return energy > 0 && sqrt(error / energy) <= 0.001
    }
}
