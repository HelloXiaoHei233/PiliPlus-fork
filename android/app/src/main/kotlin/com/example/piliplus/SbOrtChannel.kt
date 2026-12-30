package com.example.piliplus

import android.os.Handler
import android.os.Looper
import ai.onnxruntime.OnnxJavaType
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import ai.onnxruntime.TensorInfo
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.FloatBuffer
import java.nio.IntBuffer
import java.nio.LongBuffer
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

object SbOrtChannel {
    private const val CHANNEL = "com.example.piliplus/sb_ort"

    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "sb-ort-worker").apply {
            isDaemon = true
            priority = Thread.NORM_PRIORITY - 1
        }
    }
    private val mainHandler = Handler(Looper.getMainLooper())
    private val runs = SbNativeJobs()
    // Seeking cancels inference, never an independent installation probe.
    private val creates = SbNativeJobs()
    private val sessions = ConcurrentHashMap<String, OrtSession>()

    @Volatile
    private var ortEnvironment: OrtEnvironment? = null

    private fun env(): OrtEnvironment {
        return ortEnvironment ?: synchronized(this) {
            ortEnvironment ?: OrtEnvironment.getEnvironment().also { ortEnvironment = it }
        }
    }

    fun register(flutterEngine: FlutterEngine) {
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "createSession" -> {
                        val modelPath = call.argument<String>("modelPath")
                        val threads = call.argument<Int>("threads") ?: 1
                        val role = call.argument<String>("role")
                        val verify = call.argument<Boolean>("verify") == true
                        if (modelPath.isNullOrEmpty()) {
                            result.error("INVALID_ARGS", "Missing modelPath", null)
                            return@setMethodCallHandler
                        }
                        val job = creates.register(call.argument<Number>("requestId")?.toLong())
                        executor.execute {
                            try {
                                job.checkActive()
                                val resp = createSession(modelPath, threads, role, verify, job)
                                mainHandler.post { result.success(resp) }
                            } catch (t: Throwable) {
                                mainHandler.post {
                                    val code = if (verify && t is IllegalArgumentException) "ORT_INCOMPATIBLE" else "ORT_CREATE_FAILED"
                                    result.error(code, t.message ?: t.toString(), null)
                                }
                            } finally {
                                creates.finish(job)
                            }
                        }
                    }

                    "cancelCreate" -> {
                        call.argument<Number>("requestId")?.let { creates.cancel(it.toLong()) }
                        result.success(null)
                    }

                    "cancelRun" -> {
                        runs.cancel(call.argument<Number>("requestId")?.toLong())
                        result.success(null)
                    }

                    "run" -> {
                        val sessionId = call.argument<String>("sessionId")
                        val inputs = call.argument<List<Map<String, Any?>>>("inputs")
                        if (sessionId.isNullOrEmpty() || inputs == null) {
                            result.error("INVALID_ARGS", "Missing sessionId or inputs", null)
                            return@setMethodCallHandler
                        }
                        val job = runs.register(call.argument<Number>("requestId")?.toLong())
                        executor.execute {
                            try {
                                job.checkActive()
                                val resp = OrtSession.RunOptions().use { options ->
                                    job.interruptible({ options.setTerminate(true) }) {
                                        runInference(sessionId, inputs, options)
                                    }
                                }
                                mainHandler.post { result.success(resp) }
                            } catch (t: Throwable) {
                                mainHandler.post {
                                    result.error("ORT_RUN_FAILED", t.message ?: t.toString(), null)
                                }
                            } finally {
                                runs.finish(job)
                            }
                        }
                    }

                    "closeSession", "closeAll" -> {
                        val all = call.method == "closeAll"
                        val id = if (all) null else call.argument<String>("sessionId")
                        executor.execute {
                            val ids = if (all) sessions.keys.toList() else listOfNotNull(id)
                            var failure: Exception? = null
                            for (key in ids) {
                                val session = sessions[key] ?: continue
                                try {
                                    session.close()
                                    sessions.remove(key)
                                } catch (e: Exception) {
                                    if (failure == null) failure = e else failure.addSuppressed(e)
                                }
                            }
                            val error = failure
                            mainHandler.post {
                                if (error == null) result.success(null)
                                else result.error("ORT_CLOSE_FAILED", error.message, null)
                            }
                        }
                    }

                    else -> result.notImplemented()
                }
            }
    }

    private fun createSession(
        modelPath: String,
        threads: Int,
        role: String?,
        verify: Boolean,
        job: SbNativeJobs.Job,
    ): Map<String, Any> {
        val file = File(modelPath)
        require(file.isFile && file.length() > 0L) { "Model file missing or empty: $modelPath" }

        val options = OrtSession.SessionOptions()
        val session = try {
            options.setIntraOpNumThreads(threads.coerceIn(1, 4))
            options.setInterOpNumThreads(1)
            options.setCPUArenaAllocator(true)
            options.setMemoryPatternOptimization(true)
            env().createSession(file.absolutePath, options)
        } finally {
            runCatching { options.close() }
        }

        try {
            job.checkActive()
            val inputNames = session.inputNames
            val outputNames = session.outputNames
            if (role == "encoder") {
                require(
                    inputNames.contains("speech") &&
                        inputNames.contains("speech_lengths") &&
                        outputNames.contains("encoder_out")
                ) { "Encoder model signature mismatch" }
            } else if (role == "head") {
                require(
                    inputNames.contains("feats") &&
                        inputNames.contains("pos_feats") &&
                        inputNames.contains("mask") &&
                        outputNames.contains("frame_probs")
                ) { "Head model signature mismatch" }
            }

            if (verify) checkSbModel(env(), session, requireNotNull(role), job)
            job.checkActive()

            val id = UUID.randomUUID().toString()
            sessions[id] = session
            return mapOf(
                "sessionId" to id,
                "inputNames" to ArrayList(inputNames),
                "outputNames" to ArrayList(outputNames),
            )
        } catch (t: Throwable) {
            runCatching { session.close() }
            throw t
        }
    }

    private fun runInference(
        sessionId: String,
        inputs: List<Map<String, Any?>>,
        options: OrtSession.RunOptions,
    ): Map<String, Map<String, Any>> {
        val session = sessions[sessionId]
            ?: throw IllegalStateException("ORT session not found: $sessionId")
        val ortEnv = env()
        val tensors = LinkedHashMap<String, OnnxTensor>(inputs.size)

        try {
            for (item in inputs) {
                val name = item["name"] as? String
                    ?: throw IllegalArgumentException("Missing input tensor name")
                val rawShape = item["shape"]
                val shape = when (rawShape) {
                    is IntArray -> LongArray(rawShape.size) { rawShape[it].toLong() }
                    is LongArray -> rawShape
                    is List<*> -> LongArray(rawShape.size) { (rawShape[it] as Number).toLong() }
                    else -> throw IllegalArgumentException("Invalid shape for tensor $name")
                }
                val data = item["data"]
                val tensor = when (data) {
                    is FloatArray -> OnnxTensor.createTensor(ortEnv, FloatBuffer.wrap(data), shape)
                    is IntArray -> OnnxTensor.createTensor(ortEnv, IntBuffer.wrap(data), shape)
                    is LongArray -> OnnxTensor.createTensor(ortEnv, LongBuffer.wrap(data), shape)
                    else -> throw IllegalArgumentException("Unsupported tensor buffer for $name")
                }
                tensors[name] = tensor
            }

            val ortResult = session.run(tensors, options)
            try {
                val outputs = HashMap<String, Map<String, Any>>()
                for ((outName, onnxVal) in ortResult) {
                    val outTensor = onnxVal as? OnnxTensor ?: continue
                    val info = outTensor.info as? TensorInfo ?: continue
                    if (info.type != OnnxJavaType.FLOAT) continue
                    val fb = outTensor.floatBuffer
                    val arr = FloatArray(fb.remaining())
                    fb.get(arr)
                    val shapeInts = IntArray(info.shape.size) { info.shape[it].toInt() }
                    outputs[outName] = mapOf(
                        "shape" to shapeInts,
                        "data" to arr,
                    )
                }
                return outputs
            } finally {
                runCatching { ortResult.close() }
            }
        } finally {
            tensors.values.forEach { runCatching { it.close() } }
        }
    }
}
