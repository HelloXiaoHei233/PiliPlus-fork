package com.example.piliplus

import android.app.Service
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Message
import android.os.Messenger
import android.os.RemoteException
import android.util.Log
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OnnxJavaType
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import ai.onnxruntime.TensorInfo
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.min

/** Native ONNX Runtime is kept in :sb_ort so JNI crashes cannot take down playback. */
class SbOrtIsolatedService : Service() {
    private lateinit var workerThread: HandlerThread
    private lateinit var messenger: Messenger
    private lateinit var ortEnvironment: OrtEnvironment
    private val sessions = ConcurrentHashMap<String, OrtSession>()

    override fun onCreate() {
        super.onCreate()
        cleanupOldOutputs()
        workerThread = HandlerThread("sb-ort-isolated").apply {
            priority = Thread.NORM_PRIORITY - 1
            start()
        }
        ortEnvironment = OrtEnvironment.getEnvironment()
        messenger = Messenger(Handler(workerThread.looper, ::handleMessage))
    }

    override fun onBind(intent: Intent?): IBinder = messenger.binder

    override fun onDestroy() {
        sessions.values.forEach { runCatching { it.close() } }
        sessions.clear()
        workerThread.quitSafely()
        super.onDestroy()
    }

    private fun handleMessage(message: Message): Boolean {
        val replyTo = message.replyTo
        val requestId = message.data.getInt(KEY_REQUEST_ID)
        val response = Message.obtain(null, message.what)
        response.data = Bundle().apply { putInt(KEY_REQUEST_ID, requestId) }
        try {
            when (message.what) {
                OP_CREATE_SESSION -> createSession(message.data, response.data)
                OP_RUN -> runInference(message.data, response.data)
                OP_CLOSE_SESSION -> closeSession(message.data, response.data)
                else -> throw IllegalArgumentException("Unknown ORT operation ${message.what}")
            }
        } catch (t: Throwable) {
            response.data.putString(KEY_ERROR, t.message ?: t.javaClass.simpleName)
            Log.e(TAG, "Isolated ORT operation failed", t)
        }
        try {
            replyTo?.send(response)
        } catch (_: RemoteException) {
            cleanupResponseOutputs(response.data)
        }
        return true
    }

    private fun createSession(request: Bundle, response: Bundle) {
        val model = File(request.getString(KEY_MODEL_PATH) ?: error("Missing modelPath"))
        require(model.isFile && model.length() in 1..MAX_MODEL_BYTES) { "Model file missing, empty, or too large" }
        val role = request.getString(KEY_ROLE) ?: ""
        require(role == "encoder" || role == "head") { "Unknown model role" }
        val options = OrtSession.SessionOptions()
        options.setIntraOpNumThreads(request.getInt(KEY_THREADS, 1).coerceIn(1, 2))
        options.setInterOpNumThreads(1)
        options.setCPUArenaAllocator(true)
        options.setMemoryPatternOptimization(true)
        val session = try {
            ortEnvironment.createSession(model.absolutePath, options)
        } finally {
            options.close()
        }
        try {
            val inputNames = session.inputNames
            val outputNames = session.outputNames
            val valid = if (role == "encoder") {
                inputNames.containsAll(listOf("speech", "speech_lengths")) && outputNames.contains("encoder_out")
            } else {
                inputNames.containsAll(listOf("feats", "pos_feats", "mask")) && outputNames.contains("frame_probs")
            }
            require(valid) { "$role model input/output signature mismatch" }
            for ((name, node) in session.inputInfo) {
                val info = node.info as? TensorInfo ?: error("Non-tensor input $name")
                require(info.type == OnnxJavaType.FLOAT || info.type == OnnxJavaType.INT32) {
                    "Unsupported input type ${info.type} for $name"
                }
            }
            val id = UUID.randomUUID().toString()
            sessions[id] = session
            response.putString(KEY_SESSION_ID, id)
            response.putStringArrayList(KEY_INPUT_NAMES, ArrayList(inputNames))
            response.putStringArrayList(KEY_OUTPUT_NAMES, ArrayList(outputNames))
        } catch (t: Throwable) {
            runCatching { session.close() }
            throw t
        }
    }

    private fun runInference(request: Bundle, response: Bundle) {
        val id = request.getString(KEY_SESSION_ID) ?: error("Missing sessionId")
        val session = sessions[id] ?: error("ORT session was lost; recreate it")
        val feeds = org.json.JSONArray(request.getString(KEY_FEEDS_JSON) ?: error("Missing feeds"))
        val tensors = LinkedHashMap<String, OnnxTensor>()
        val outputs = linkedMapOf<String, Pair<File, LongArray>>()
        try {
            for (i in 0 until feeds.length()) {
                val item = feeds.getJSONObject(i)
                val name = item.getString("name")
                val type = item.getString("type")
                require(type == "float32" || type == "int32") { "Unsupported input type $type" }
                val input = File(item.getString("path"))
                val shapeJson = item.getJSONArray("shape")
                require(shapeJson.length() in 1..TensorInfo.MAX_DIMENSIONS) { "Invalid rank for $name" }
                val shape = LongArray(shapeJson.length()) { shapeJson.getLong(it) }
                val elements = checkedElements(shape)
                val expectedType = if (type == "int32") OnnxJavaType.INT32 else OnnxJavaType.FLOAT
                val modelInfo = session.inputInfo[name]?.info as? TensorInfo ?: error("Unknown input $name")
                require(modelInfo.type == expectedType) { "Input type mismatch for $name" }
                require(modelInfo.shape.size == shape.size) { "Input rank mismatch for $name" }
                modelInfo.shape.forEachIndexed { idx, dim -> require(dim < 0 || dim == shape[idx]) { "Input shape mismatch for $name" } }
                val expectedBytes = elements * 4L
                require(expectedBytes <= MAX_TENSOR_BYTES && input.isFile && input.length() == expectedBytes) {
                    "Tensor $name byte length/shape mismatch"
                }
                val buffer = ByteBuffer.allocateDirect(expectedBytes.toInt()).order(ByteOrder.LITTLE_ENDIAN)
                FileInputStream(input).channel.use { channel ->
                    while (buffer.hasRemaining()) require(channel.read(buffer) >= 0) { "Short tensor read: $name" }
                }
                buffer.flip()
                tensors[name] = if (type == "int32") {
                    OnnxTensor.createTensor(ortEnvironment, buffer.asIntBuffer(), shape)
                } else {
                    OnnxTensor.createTensor(ortEnvironment, buffer.asFloatBuffer(), shape)
                }
            }

            val result = session.run(tensors)
            try {
                for ((name, raw) in result) {
                    val value = raw as? OnnxTensor ?: continue
                    val info = value.info as? TensorInfo ?: error("Output $name is not a tensor")
                    require(info.type == OnnxJavaType.FLOAT) { "Unsupported output type ${info.type} for $name" }
                    require(checkedElements(info.shape) * 4L <= MAX_TENSOR_BYTES) { "Output $name exceeds limit" }
                    val file = File.createTempFile("sb_ort_out_", ".f32", cacheDir)
                    outputs[name] = file to info.shape.copyOf()
                    FileOutputStream(file).channel.use { channel ->
                        val src = value.floatBuffer.duplicate()
                        val scratch = ByteBuffer.allocateDirect(256 * 1024).order(ByteOrder.LITTLE_ENDIAN)
                        while (src.hasRemaining()) {
                            scratch.clear()
                            val count = min(src.remaining(), scratch.capacity() / 4)
                            repeat(count) { scratch.putFloat(src.get()) }
                            scratch.flip()
                            while (scratch.hasRemaining()) channel.write(scratch)
                        }
                    }
                }
            } finally {
                result.close()
            }
            val manifest = org.json.JSONArray()
            outputs.forEach { (name, pair) ->
                manifest.put(org.json.JSONObject().apply {
                    put("name", name)
                    put("path", pair.first.absolutePath)
                    put("shape", org.json.JSONArray(pair.second.toList()))
                })
            }
            response.putString(KEY_OUTPUTS_JSON, manifest.toString())
        } catch (t: Throwable) {
            outputs.values.forEach { runCatching { it.first.delete() } }
            throw t
        } finally {
            tensors.values.forEach { runCatching { it.close() } }
            for (i in 0 until feeds.length()) runCatching { File(feeds.getJSONObject(i).optString("path")).delete() }
        }
    }

    private fun checkedElements(shape: LongArray): Long = shape.fold(1L) { acc, dim ->
        require(dim > 0 && acc <= MAX_TENSOR_ELEMENTS / dim) { "Invalid or oversized tensor dimensions" }
        acc * dim
    }

    private fun closeSession(request: Bundle, response: Bundle) {
        request.getString(KEY_SESSION_ID)?.let { sessions.remove(it)?.close() }
        response.putBoolean(KEY_CLOSED, true)
    }

    private fun cleanupResponseOutputs(data: Bundle) {
        runCatching {
            val manifest = org.json.JSONArray(data.getString(KEY_OUTPUTS_JSON) ?: return)
            for (i in 0 until manifest.length()) File(manifest.getJSONObject(i).optString("path")).delete()
        }
    }

    private fun cleanupOldOutputs() {
        val cutoff = System.currentTimeMillis() - 24L * 60 * 60 * 1000
        cacheDir.listFiles()?.filter { it.name.startsWith("sb_ort_out_") && it.lastModified() < cutoff }
            ?.forEach { runCatching { it.delete() } }
    }

    companion object {
        private const val TAG = "PiliPlusSbORT"
        const val CHANNEL = "com.example.piliplus/sb_ort_isolated"
        const val KEY_REQUEST_ID = "requestId"
        const val KEY_ERROR = "error"
        const val KEY_MODEL_PATH = "modelPath"
        const val KEY_THREADS = "threads"
        const val KEY_ROLE = "role"
        const val KEY_SESSION_ID = "sessionId"
        const val KEY_INPUT_NAMES = "inputNames"
        const val KEY_OUTPUT_NAMES = "outputNames"
        const val KEY_FEEDS_JSON = "feedsJson"
        const val KEY_OUTPUTS_JSON = "outputsJson"
        const val KEY_CLOSED = "closed"
        const val OP_CREATE_SESSION = 1
        const val OP_RUN = 2
        const val OP_CLOSE_SESSION = 3
        private const val MAX_MODEL_BYTES = 1024L * 1024 * 1024
        private const val MAX_TENSOR_ELEMENTS = 32L * 1024 * 1024
        private const val MAX_TENSOR_BYTES = 128L * 1024 * 1024
    }
}
