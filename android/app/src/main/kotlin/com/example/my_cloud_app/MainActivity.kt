package com.example.my_cloud_app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.net.Inet4Address
import java.net.NetworkInterface

class MainActivity : FlutterActivity() {

    // F10 Phase 4: the Save as waiting for the user's choice.
    private var pendingSave: MethodChannel.Result? = null
    private var pendingSaveFile: File? = null

    // The download-folder picker waiting for the user's choice.
    private var pendingFolder: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                val path = call.argument<String>("path")
                when (call.method) {
                    "share" -> share(path, result)
                    "saveAs" -> saveAs(path, result)
                    "installApk" -> InstallBridge.installApk(this, path, result)
                    "supportsSelfUpdate" -> InstallBridge.supportsSelfUpdate(result)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DOWNLOAD_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickFolder" -> pickFolder(result)
                    "copyToFolder" -> copyToFolder(call, result)
                    "releaseFolder" -> releaseFolder(call, result)
                    "hasFolderPermission" -> hasFolderPermission(call, result)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NETWORK_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "ipv4Interfaces" -> result.success(ipv4Interfaces())
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * IPv4 addresses and REAL prefix lengths for Resume discovery.
     *
     * Dart's NetworkInterface.list exposes an address but not its
     * netmask, so the app cannot infer that a network is a /24. These
     * are standard Java APIs: no new dependency and no runtime
     * permission. Interfaces that cannot be read are skipped; the
     * Dart side waits rather than guessing a subnet.
     */
    private fun ipv4Interfaces(): List<Map<String, Any>> {
        val result = mutableListOf<Map<String, Any>>()
        try {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return result
            for (networkInterface in interfaces) {
                if (!networkInterface.isUp || networkInterface.isLoopback) continue
                for (interfaceAddress in networkInterface.interfaceAddresses) {
                    val address = interfaceAddress.address
                    if (address !is Inet4Address || address.isLoopbackAddress) continue
                    val host = address.hostAddress ?: continue
                    result.add(
                        mapOf(
                            "name" to networkInterface.name,
                            "address" to host,
                            "prefixLength" to interfaceAddress.networkPrefixLength.toInt()
                        )
                    )
                }
            }
        } catch (_: Exception) {
            // Enumeration is best-effort; the Dart side treats an empty
            // list as "cannot establish a subnet" and waits.
        }
        return result
    }

    // ------------------------------------------------------------
    // DOWNLOAD LOCATION (Storage Access Framework)
    //
    // The user picks one folder on the phone and the app keeps a
    // persistable permission for it, so finished downloads can be
    // written there without asking again. The Dart side is
    // lib/services/download_location_service.dart.
    // ------------------------------------------------------------

    private fun pickFolder(result: MethodChannel.Result) {
        if (pendingFolder != null) {
            result.error("busy", "Finish the other folder choice first.", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            )
        }
        pendingFolder = result
        try {
            startActivityForResult(intent, PICK_FOLDER_REQUEST)
        } catch (e: ActivityNotFoundException) {
            pendingFolder = null
            result.error("no_app", "This phone has no folder picker.", null)
        }
    }

    /**
     * Copies the file at [path] into the tree [treeUri] as [fileName].
     *
     * Returns the name the document ended up with, which may differ
     * from [fileName] when the folder already holds a file of that name.
     */
    private fun copyToFolder(call: MethodCall, result: MethodChannel.Result) {
        val tree = call.argument<String>("treeUri")
        val path = call.argument<String>("path")
        val fileName = call.argument<String>("fileName")
        if (tree.isNullOrEmpty() || path.isNullOrEmpty() || fileName.isNullOrEmpty()) {
            result.error("missing", "The download folder could not be found.", null)
            return
        }
        val source = File(path)
        if (!source.isFile) {
            result.error("missing", "The downloaded file could not be found.", null)
            return
        }
        val treeUri = Uri.parse(tree)
        Thread {
            var created: Uri? = null
            try {
                val parent = DocumentsContract.buildDocumentUriUsingTree(
                    treeUri,
                    DocumentsContract.getTreeDocumentId(treeUri)
                )
                // A folder cannot hold two files with the same name, so
                // the copy gets " (1)", " (2)" ... when the name is taken.
                val targetName = uniqueName(treeUri, fileName)
                created = DocumentsContract.createDocument(
                    contentResolver,
                    parent,
                    SharedFileProvider.mimeFor(targetName),
                    targetName
                ) ?: throw IOException("The chosen folder can't create files.")

                source.inputStream().use { input ->
                    val output = contentResolver.openOutputStream(created, "w")
                        ?: throw IOException("The chosen folder can't be written to.")
                    output.use { input.copyTo(it, 64 * 1024) }
                }
                runOnUiThread { result.success(displayName(created) ?: targetName) }
            } catch (e: Exception) {
                // Don't leave a half-written file behind.
                if (created != null) {
                    try {
                        DocumentsContract.deleteDocument(contentResolver, created)
                    } catch (ignored: Exception) {
                    }
                }
                runOnUiThread {
                    result.error(
                        "copy_failed",
                        e.message ?: "The file could not be saved to that folder.",
                        null
                    )
                }
            }
        }.start()
    }

    /**
     * A file name that is not taken in the tree [treeUri] yet.
     *
     * "report.pdf" becomes "report (1).pdf" and so on. The name is
     * returned unchanged when the folder has no such file.
     */
    private fun uniqueName(treeUri: Uri, fileName: String): String {
        val taken = try {
            contentResolver.query(
                treeUri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                val names = mutableSetOf<String>()
                val index = cursor.getColumnIndex(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME
                )
                if (index >= 0) {
                    while (cursor.moveToNext()) {
                        cursor.getString(index)?.let { names.add(it) }
                    }
                }
                names
            } ?: emptySet()
        } catch (e: Exception) {
            emptySet()
        }

        if (!taken.contains(fileName)) return fileName

        val dot = fileName.lastIndexOf('.')
        val stem = if (dot > 0) fileName.substring(0, dot) else fileName
        val extension = if (dot > 0) fileName.substring(dot) else ""
        var counter = 1
        while (counter < 1000) {
            val candidate = "$stem ($counter)$extension"
            if (!taken.contains(candidate)) return candidate
            counter++
        }
        return "$stem ($counter)$extension"
    }

    /**
     * True while the app still holds a persisted write permission for
     * [treeUri]. A saved URI whose grant was revoked is not usable.
     */
    private fun hasFolderPermission(call: MethodCall, result: MethodChannel.Result) {
        val tree = call.argument<String>("treeUri")
        if (tree.isNullOrEmpty()) {
            result.success(false)
            return
        }
        val target = try {
            Uri.parse(tree)
        } catch (e: Exception) {
            result.success(false)
            return
        }
        val granted = try {
            contentResolver.persistedUriPermissions.any {
                it.uri == target && it.isWritePermission
            }
        } catch (e: Exception) {
            false
        }
        result.success(granted)
    }

    /** Gives up the permission for a folder the user no longer wants. */
    private fun releaseFolder(call: MethodCall, result: MethodChannel.Result) {
        val tree = call.argument<String>("treeUri")
        if (tree.isNullOrEmpty()) {
            result.success(true)
            return
        }
        try {
            contentResolver.releasePersistableUriPermission(
                Uri.parse(tree),
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            )
        } catch (e: Exception) {
            // Losing the permission is not a failure the user needs to see.
        }
        result.success(true)
    }

    /** The folder's own name, e.g. "Download", or null when unreadable. */
    private fun displayName(uri: Uri): String? {
        return try {
            contentResolver.query(uri, null, null, null, null)?.use { cursor ->
                val index = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                if (index >= 0 && cursor.moveToFirst()) cursor.getString(index) else null
            }
        } catch (e: Exception) {
            null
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
        if (requestCode == PICK_FOLDER_REQUEST) {
            val folderResult = pendingFolder ?: return
            pendingFolder = null
            val target = data?.data
            if (resultCode != Activity.RESULT_OK || target == null) {
                folderResult.success(null)
                return
            }
            try {
                // Keep the permission across restarts, otherwise the
                // folder would have to be picked again on the next launch.
                contentResolver.takePersistableUriPermission(
                    target,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                )
            } catch (e: Exception) {
                // Some providers do not offer persistable permissions.
                // The folder still works for this session.
            }
            folderResult.success(
                mapOf(
                    "uri" to target.toString(),
                    "name" to (displayName(target) ?: "Selected folder")
                )
            )
            return
        }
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
        private const val DOWNLOAD_CHANNEL = "com.jcloud.mycloud/download_location"
        private const val NETWORK_CHANNEL = "com.jcloud.mycloud/network_prefix"
        private const val PICK_FOLDER_REQUEST = 47124
    }
}
