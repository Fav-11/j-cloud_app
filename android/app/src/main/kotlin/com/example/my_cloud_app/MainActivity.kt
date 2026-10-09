package com.example.my_cloud_app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

class MainActivity : FlutterActivity() {

    // F10 Phase 4: the Save as waiting for the user's choice.
    private var pendingSave: MethodChannel.Result? = null
    private var pendingSaveFile: File? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                val path = call.argument<String>("path")
                when (call.method) {
                    "share" -> share(path, result)
                    "saveAs" -> saveAs(path, result)
                    else -> result.notImplemented()
                }
            }
    }

    private fun share(path: String?, result: MethodChannel.Result) {
        val file = path?.let { File(it) }
        val uri = file?.let { SharedFileProvider.uriFor(this, it) }
        if (file == null || uri == null) {
            result.error("missing", "The downloaded file could not be found.", null)
            return
        }
        val send = Intent(Intent.ACTION_SEND).apply {
            type = SharedFileProvider.mimeFor(file.name)
            putExtra(Intent.EXTRA_STREAM, uri)
            clipData = ClipData.newRawUri(file.name, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            startActivity(Intent.createChooser(send, "Share ${file.name}"))
            result.success(true)
        } catch (e: ActivityNotFoundException) {
            result.error("no_app", "No app on this phone can receive this file.", null)
        }
    }

    private fun saveAs(path: String?, result: MethodChannel.Result) {
        if (pendingSave != null) {
            result.error("busy", "Finish the other Save as first.", null)
            return
        }
        val file = path?.let { File(it) }
        if (file == null || !file.isFile) {
            result.error("missing", "The downloaded file could not be found.", null)
            return
        }
        val pick = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = SharedFileProvider.mimeFor(file.name)
            putExtra(Intent.EXTRA_TITLE, file.name)
        }
        pendingSave = result
        pendingSaveFile = file
        try {
            startActivityForResult(pick, SAVE_AS_REQUEST)
        } catch (e: ActivityNotFoundException) {
            pendingSave = null
            pendingSaveFile = null
            result.error("no_app", "This phone has no file picker for Save as.", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != SAVE_AS_REQUEST) return
        val result = pendingSave ?: return
        val file = pendingSaveFile
        pendingSave = null
        pendingSaveFile = null
        val target = data?.data
        if (resultCode != Activity.RESULT_OK || target == null || file == null) {
            result.success("cancelled")
            return
        }
        Thread {
            try {
                file.inputStream().use { input ->
                    val output = contentResolver.openOutputStream(target, "w")
                        ?: throw IOException("The chosen place can't be written to.")
                    output.use { input.copyTo(it, 64 * 1024) }
                }
                runOnUiThread { result.success("saved") }
            } catch (e: Exception) {
                // Don't leave a half-written file behind.
                try {
                    DocumentsContract.deleteDocument(contentResolver, target)
                } catch (ignored: Exception) {
                }
                runOnUiThread {
                    result.error("save_failed", e.message ?: "The file could not be saved.", null)
                }
            }
        }.start()
    }

    companion object {
        private const val CHANNEL = "com.jcloud.mycloud/hand_over"
        private const val SAVE_AS_REQUEST = 47123
    }
}
