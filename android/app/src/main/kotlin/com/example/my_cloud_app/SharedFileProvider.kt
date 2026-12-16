package com.example.my_cloud_app

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileNotFoundException

/**
 * F10 Phase 4. Lets the app chosen in the share sheet read one
 * downloaded file. Not exported: another app can only read a file through
 * the one-time read permission attached to that share. Read-only, and only
 * files inside this app's private data folder.
 */
class SharedFileProvider : ContentProvider() {

    override fun onCreate(): Boolean = true

    private fun fileFor(uri: Uri): File {
        val ctx = context ?: throw FileNotFoundException("Not ready")
        val segments = uri.pathSegments
        if (segments.size < 2 || segments[0] != "f") {
            throw FileNotFoundException("Unknown address")
        }
        val root = File(ctx.applicationInfo.dataDir).canonicalFile
        val file = File(root, segments.drop(1).joinToString("/")).canonicalFile
        if (!file.path.startsWith(root.path + File.separator) || !file.isFile) {
            throw FileNotFoundException("File not available")
        }
        return file
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?
    ): Cursor? {
        val file = fileFor(uri)
        val wanted = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val names = ArrayList<String>()
        val values = ArrayList<Any?>()
        for (column in wanted) {
            when (column) {
                OpenableColumns.DISPLAY_NAME -> {
                    names.add(column)
                    values.add(file.name)
                }
                OpenableColumns.SIZE -> {
                    names.add(column)
                    values.add(file.length())
                }
            }
        }
        val cursor = MatrixCursor(names.toTypedArray(), 1)
        cursor.addRow(values.toTypedArray())
        return cursor
    }

    override fun getType(uri: Uri): String = mimeFor(uri.lastPathSegment ?: "")

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor? {
        if (mode != "r") throw SecurityException("Read-only")
        return ParcelFileDescriptor.open(fileFor(uri), ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? =
        throw UnsupportedOperationException("Read-only")

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException("Read-only")

    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?
    ): Int = throw UnsupportedOperationException("Read-only")

    companion object {
        fun mimeFor(name: String): String {
            val ext = name.substringAfterLast('.', "").lowercase()
            if (ext.isEmpty()) return "application/octet-stream"
            // Explicit: an OEM MIME table gap must never mislabel an APK.
            if (ext == "apk") return "application/vnd.android.package-archive"
            return MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
                ?: "application/octet-stream"
        }

        /** Address for [file], or null if it isn't a file inside the app's data folder. */
        fun uriFor(ctx: Context, file: File): Uri? {
            val root = File(ctx.applicationInfo.dataDir).canonicalFile
            val target = file.canonicalFile
            if (!target.path.startsWith(root.path + File.separator) || !target.isFile) {
                return null
            }
            val builder = Uri.Builder()
                .scheme("content")
                .authority(ctx.packageName + ".files")
                .appendPath("f")
            target.path.substring(root.path.length + 1)
                .split(File.separatorChar)
                .forEach { builder.appendPath(it) }
            return builder.build()
        }
    }
}
