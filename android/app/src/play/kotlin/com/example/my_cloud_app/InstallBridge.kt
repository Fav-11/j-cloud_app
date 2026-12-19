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

    /**
     * False: this flavor has no REQUEST_INSTALL_PACKAGES permission and no
     * installer path, so the Dart gate must not offer a download at all.
     *
     * Reporting the truth from the flavor is what keeps the stub above a
     * last line of defence instead of the only one: without it a Play
     * build downloads the APK before it is told it cannot install it.
     */
    fun supportsSelfUpdate(result: MethodChannel.Result) {
        result.success(false)
    }
}
