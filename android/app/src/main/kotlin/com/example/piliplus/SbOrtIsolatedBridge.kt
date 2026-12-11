package com.example.piliplus

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Message
import android.os.Messenger
import android.os.RemoteException
import android.content.Context
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** Flutter MethodChannel to an ONNX Runtime service hosted in the :sb_ort process. */
object SbOrtIsolatedBridge : MethodChannel.MethodCallHandler {
    private const val CHANNEL = SbOrtIsolatedService.CHANNEL
    private val io = Executors.newSingleThreadExecutor { r ->
        Thread(r, "sb-ort-bridge").apply { isDaemon = true }
    }
    private val mainHandler = Handler(android.os.Looper.getMainLooper())
    private val nextId = AtomicInteger(1)
    private val pending = ConcurrentHashMap<Int, MethodChannel.Result>()
    private val clientThread = HandlerThread("sb-ort-client").apply { start() }
    private val clientMessenger = Messenger(Handler(clientThread.looper) { msg ->
        val id = msg.data.getInt(SbOrtIsolatedService.KEY_REQUEST_ID)
        val result = pending.remove(id) ?: return@Handler true
        val error = msg.data.getString(SbOrtIsolatedService.KEY_ERROR)
        mainHandler.post {
            if (error != null) {
                result.error("ORT_SERVICE_ERROR", error, null)
            } else {
                val map = HashMap<String, Any>()
                msg.data.keySet().forEach { key ->
                    if (key != SbOrtIsolatedService.KEY_REQUEST_ID) {
                        msg.data.get(key)?.let { map[key] = it }
                    }
                }
                result.success(map)
            }
        }
        true
    })

    @Volatile private var serviceMessenger: Messenger? = null
    @Volatile private var bindInProgress = false
    @Volatile private var appContext: Context? = null
    private val bindLock = Object()

    private val serviceConnection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            synchronized(bindLock) {
                serviceMessenger = binder?.let(::Messenger)
                bindInProgress = false
                bindLock.notifyAll()
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            synchronized(bindLock) {
                serviceMessenger = null
                bindInProgress = false
                bindLock.notifyAll()
            }
            failPending("Isolated ORT process exited; a new service can be started")
        }

        override fun onBindingDied(name: ComponentName?) {
            synchronized(bindLock) {
                serviceMessenger = null
                bindInProgress = false
                bindLock.notifyAll()
            }
            failPending("Isolated ORT process binding died")
        }

        override fun onNullBinding(name: ComponentName?) {
            synchronized(bindLock) {
                serviceMessenger = null
                bindInProgress = false
                bindLock.notifyAll()
            }
            failPending("Isolated ORT service returned a null binding")
        }
    }

    fun register(engine: FlutterEngine, context: Context) {
        appContext = context.applicationContext
        MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        io.execute {
            try {
                val response = when (call.method) {
                    "createSession" -> {
                        val args = call.arguments as? Map<*, *> ?: error("Missing arguments")
                        request(
                            SbOrtIsolatedService.OP_CREATE_SESSION,
                            Bundle().apply {
                                putString(SbOrtIsolatedService.KEY_MODEL_PATH, args["modelPath"] as String)
                                putInt(SbOrtIsolatedService.KEY_THREADS, (args["threads"] as? Number)?.toInt() ?: 1)
                                putString(SbOrtIsolatedService.KEY_ROLE, args["role"] as? String ?: "")
                            },
                        )
                    }
                    "run" -> {
                        val args = call.arguments as? Map<*, *> ?: error("Missing arguments")
                        val inputs = args["inputs"] as? List<*> ?: error("Missing inputs")
                        val feedArray = JSONArray()
                        inputs.forEach { raw ->
                            val input = raw as Map<*, *>
                            feedArray.put(JSONObject().apply {
                                put("name", input["name"] as String)
                                put("type", input["type"] as String)
                                put("path", input["path"] as String)
                                put("shape", JSONArray(input["shape"] as List<*>))
                            })
                        }
                        request(
                            SbOrtIsolatedService.OP_RUN,
                            Bundle().apply {
                                putString(SbOrtIsolatedService.KEY_SESSION_ID, args["sessionId"] as String)
                                putString(SbOrtIsolatedService.KEY_FEEDS_JSON, feedArray.toString())
                            },
                        )
                    }
                    "closeSession" -> request(
                        SbOrtIsolatedService.OP_CLOSE_SESSION,
                        Bundle().apply {
                            putString(SbOrtIsolatedService.KEY_SESSION_ID, call.argument<String>("sessionId"))
                        },
                    )
                    else -> {
                        mainHandler.post { result.notImplemented() }
                        return@execute
                    }
                }
                mainHandler.post { result.success(response) }
            } catch (t: Throwable) {
                mainHandler.post {
                    result.error("ORT_SERVICE_ERROR", t.message ?: t.toString(), null)
                }
            }
        }
    }

    private fun request(what: Int, data: Bundle): Map<String, Any> {
        val messenger = ensureBound()
        val id = nextId.getAndIncrement()
        val response = android.os.ConditionVariable()
        var value: Map<String, Any>? = null
        var error: Throwable? = null
        val result = object : MethodChannel.Result {
            override fun success(resultValue: Any?) {
                @Suppress("UNCHECKED_CAST")
                value = resultValue as? Map<String, Any>
                response.open()
            }
            override fun error(code: String, message: String?, details: Any?) {
                error = IllegalStateException("$code: ${message ?: "unknown"}")
                response.open()
            }
            override fun notImplemented() {
                error = UnsupportedOperationException("Operation not implemented")
                response.open()
            }
        }
        pending[id] = result
        val msg = Message.obtain(null, what).apply {
            this.data = data.apply { putInt(SbOrtIsolatedService.KEY_REQUEST_ID, id) }
            replyTo = clientMessenger
        }
        try {
            messenger.send(msg)
        } catch (e: RemoteException) {
            pending.remove(id)
            synchronized(bindLock) { serviceMessenger = null }
            throw IllegalStateException("Could not reach isolated ORT process", e)
        }
        if (!response.block(120_000)) {
            pending.remove(id)
            throw java.util.concurrent.TimeoutException("Isolated ORT request timed out")
        }
        error?.let { throw it }
        return value ?: emptyMap()
    }

    private fun ensureBound(): Messenger {
        serviceMessenger?.let { return it }
        val context = appContext ?: error("ORT bridge is not registered")
        synchronized(bindLock) {
            serviceMessenger?.let { return it }
            if (!bindInProgress) {
                bindInProgress = true
                val intent = Intent(context, SbOrtIsolatedService::class.java)
                val bound = context.bindService(intent, serviceConnection, Context.BIND_AUTO_CREATE)
                if (!bound) {
                    bindInProgress = false
                    error("Could not bind isolated ORT process")
                }
            }
            val deadline = System.currentTimeMillis() + 15_000
            while (serviceMessenger == null && bindInProgress) {
                val remaining = deadline - System.currentTimeMillis()
                if (remaining <= 0) {
                    bindInProgress = false
                    error("Timed out binding isolated ORT process")
                }
                bindLock.wait(remaining)
            }
            return serviceMessenger ?: error("Isolated ORT process is unavailable")
        }
    }

    private fun failPending(message: String) {
        pending.entries.toList().forEach { (id, result) ->
            if (pending.remove(id, result)) {
                result.error("ORT_SERVICE_DIED", message, null)
            }
        }
    }
}
