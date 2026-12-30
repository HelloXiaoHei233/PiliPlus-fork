package com.example.piliplus

import ai.onnxruntime.OnnxJavaType
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.nio.FloatBuffer
import java.nio.IntBuffer

/** Only run on installation. Use the same input layout as the playback pipeline. */
internal fun checkSbModel(
    env: OrtEnvironment,
    session: OrtSession,
    role: String,
    job: SbNativeJobs.Job,
) {
    val inputs = mutableMapOf<String, OnnxTensor>()
    fun floats(name: String, data: FloatArray, vararg shape: Long) {
        inputs[name] = OnnxTensor.createTensor(env, FloatBuffer.wrap(data), shape)
    }

    try {
        val frames = 100
        val steps = 24
        if (role == "encoder") {
            floats("speech", FloatArray(frames * 560), 1, frames.toLong(), 560)
            inputs["speech_lengths"] = OnnxTensor.createTensor(
                env, IntBuffer.wrap(intArrayOf(frames)), longArrayOf(1),
            )
        } else {
            floats("feats", FloatArray(steps * 512), 1, steps.toLong(), 512)
            floats("pos_feats", FloatArray(steps * 3), 1, steps.toLong(), 3)
            floats("mask", FloatArray(steps) { 1f }, 1, steps.toLong())
            if ("acoustic_feats" in session.inputNames) {
                floats("acoustic_feats", FloatArray(steps * 8), 1, steps.toLong(), 8)
            }
        }
        fun validate(result: OrtSession.Result) {
            fun checkOutput(name: String, vararg shape: Long) {
                val tensor = result.get(name).orElse(null) as? OnnxTensor
                require(tensor != null && tensor.info.type == OnnxJavaType.FLOAT &&
                    tensor.info.shape.contentEquals(shape)) { "Incompatible output: $name" }
                val data = tensor.floatBuffer
                while (data.hasRemaining()) require(data.get().isFinite()) { "Invalid output: $name" }
            }
            if (role == "encoder") {
                checkOutput("encoder_out", 1, frames.toLong(), 512)
            } else {
                checkOutput("frame_probs", 1, steps.toLong(), 5)
                for (name in listOf("boundary_probs", "offset_preds")) {
                    if (name in session.outputNames) checkOutput(name, 1, steps.toLong(), 5, 2)
                }
                if ("video_probs" in session.outputNames) checkOutput("video_probs", 1, 5)
            }
        }
        OrtSession.RunOptions().use { options ->
            job.interruptible({ options.setTerminate(true) }) {
                session.run(inputs, options).use(::validate)
            }
        }
    } finally {
        inputs.values.forEach { it.close() }
    }
}
