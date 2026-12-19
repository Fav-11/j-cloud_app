package com.example.my_cloud_app

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * Phase 1 sideload update system.
 *
 * Hands a verified APK inside the app's private data folder to
 * Android's own package installer. The file is exposed through the
 * existing non-exported read-only [SharedFileProvider]; J-Cloud never
 * installs anything itself and Android always asks the user to confirm.
 *
 * Present only in the `sideload` flavor. The `play` flavor supplies a
 * stub because Play-distributed apps may not self-update.
 */
object InstallBridge {
    private const val APK_MIME = "application/vnd.android.package-archive"

    fun installApk(activity: Activity, path: String?, result: MethodChannel.Result) {
        val file = path?.let { File(it) }
        if (file == null || !file.isFile || !file.name.lowercase().endsWith(".apk")) {
            result.error("missing", "The update file could not be found.", null)
            return
        }

        val root = File(activity.applicationInfo.dataDir).canonicalFile
        val target = try {
            file.canonicalFile
        } catch (e: Exception) {
            null
        }
        if (target == null || !target.path.startsWith(root.path + File.separator)) {
            result.error("missing", "The update file could not be found.", null)
            return
        }

        val uri = SharedFileProvider.uriFor(activity, target)
        if (uri == null) {
            result.error("missing", "The update file could not be found.", null)
            return
        }

        // Android 8+: the app asking Android to install must be allowed
        // to install unknown apps. Send the user to the system toggle;
        // Dart explains and leaves "Install update" available.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !activity.packageManager.canRequestPackageInstalls()
        ) {
            try {
                val settings = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:" + activity.packageName)
                )
                activity.startActivity(settings)
                result.success("needs_permission")
            } catch (e: ActivityNotFoundException) {
                result.error(
                    "permission",
                    "Android's install-permission screen could not be opened.",
                    null
                )
            } catch (e: SecurityException) {
                result.error(
                    "permission",
                    "Android's install-permission screen could not be opened.",
                    null
                )
            }
            return
        }

        val install = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, APK_MIME)
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_ACTIVITY_NEW_TASK
            )
        }
        try {
            activity.startActivity(install)
            result.success("started")
        } catch (e: ActivityNotFoundException) {
            result.error("install_unavailable", "This phone has no app installer.", null)
        } catch (e: SecurityException) {
            result.error("install_unavailable", "Android refused to open the installer.", null)
        }
    }

    /**
     * True: this flavor is the only one carrying REQUEST_INSTALL_PACKAGES
     * and the installer path above.
     *
     * Dart asks this before it offers a download, so a build command with
     * a wrong --dart-define cannot advertise an install this flavor can
     * actually perform.
     */
    fun supportsSelfUpdate(result: MethodChannel.Result) {
        result.success(true)
    }
}
