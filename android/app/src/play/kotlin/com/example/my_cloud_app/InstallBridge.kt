package com.example.my_cloud_app

import android.app.Activity
import io.flutter.plugin.common.MethodChannel

/**
 * Phase 1 play flavor: no self-update by Google Play policy and no
 * REQUEST_INSTALL_PACKAGES permission. Play-managed updates arrive in
 * Phase 3 (Play In-App Updates).
 */
object InstallBridge {
    fun installApk(activity: Activity, path: String?, result: MethodChannel.Result) {
        result.error(
            "unsupported",
            "Updates for the Play build are managed by Google Play.",
            null
        )
    }
}
