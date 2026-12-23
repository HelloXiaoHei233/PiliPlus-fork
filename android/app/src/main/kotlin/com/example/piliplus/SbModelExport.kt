package com.example.piliplus

import android.app.Activity
import android.content.Intent
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import kotlin.concurrent.thread

/** Stream a prepared ZIP to the user's chosen document. Never send the
 * complete archive through a MethodChannel (a package can be hundreds of MB).
 */
internal class SbModelExport(private val activity: Activity) {
    private val requestCode = 0x5312
    private var pending: Pair<File, MethodChannel.Result>? = null
    private var channel: MethodChannel? = null

    fun register(engine: FlutterEngine) {
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, "com.example.piliplus/sb_model_export")
        channel!!.setMethodCallHandler { call, result ->
            if (call.method != "saveZip") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            if (pending != null) {
                result.error("BUSY", "An export is in progress", null)
                return@setMethodCallHandler
            }
            try {
                val name = requireNotNull(call.argument<String>("name"))
                require(Regex("""piliplus-custom-[0-9]+\.zip""").matches(name))
                val cache = activity.cacheDir.canonicalFile
                val file = File(cache, name).canonicalFile
                require(file.parentFile == cache && file.isFile)
                val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                    addCategory(Intent.CATEGORY_OPENABLE)
                    type = "application/zip"
                    putExtra(Intent.EXTRA_TITLE, name)
                }
                pending = file to result
                activity.startActivityForResult(intent, requestCode)
            } catch (e: Exception) {
                pending = null
                result.error("EXPORT_FAILED", "Cannot open document picker", null)
            }
        }
    }

    fun finish(request: Int, code: Int, data: Intent?): Boolean {
        if (request != requestCode) return false
        val (file, result) = pending ?: return false
        pending = null
        val uri = data?.data
        if (code != Activity.RESULT_OK || uri == null) {
            result.success(false)
            return true
        }
        val resolver = activity.applicationContext.contentResolver
        val main = Handler(Looper.getMainLooper())
        thread(name = "sb-export-model") {
            try {
                require(uri.scheme == "content")
                checkNotNull(resolver.openOutputStream(uri, "wt")).use { output ->
                    file.inputStream().use { input -> input.copyTo(output, 65536) }
                }
                main.post { result.success(true) }
            } catch (e: Exception) {
                main.post { result.error("EXPORT_FAILED", "Cannot save model ZIP", null) }
            }
        }
        return true
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
        pending?.second?.success(false)
        pending = null
    }
}
