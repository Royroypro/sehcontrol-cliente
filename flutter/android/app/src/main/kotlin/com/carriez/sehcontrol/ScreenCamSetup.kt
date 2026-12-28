package com.carriez.sehcontrol

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.AppOpsManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Process
import android.util.Log
import com.hjq.permissions.OnPermissionCallback
import com.hjq.permissions.XXPermissions

/**
 * Asks, while someone has the app open, for what an order from the panel needs
 * later, when nobody does: everything the first time the app is opened, one step
 * after another, and afterwards only the capture, which Android forgets when the
 * phone restarts.
 */
object ScreenCamSetup {
    private const val TAG = "ScreenCamSetup"

    // Xiaomi's own switches, which Android's permissions know nothing about.
    private const val MIUI_OP_AUTOSTART = 10008
    private const val MIUI_OP_BACKGROUND_POPUP = 10021

    private val steps = ArrayDeque<(Activity) -> Unit>()
    // A settings screen of the phone is open, and does not report its result.
    private var inSettings = false

    /** @param licensed the panel may give this phone an order to transmit */
    fun prepare(activity: Activity, licensed: Boolean) {
        if (activity.isFinishing || steps.isNotEmpty() || inSettings) return
        val prefs = activity.getSharedPreferences(KEY_SHARED_PREFERENCES, Context.MODE_PRIVATE)
        if (prefs.getBoolean(KEY_SCREENCAM_SET_UP, false)) {
            if (licensed && MainActivity.isInFront) requestCapture(activity)
            return
        }
        prefs.edit().putBoolean(KEY_SCREENCAM_SET_UP, true).apply()
        steps.addLast(::requestPermissions)
        if (Build.MANUFACTURER.equals("Xiaomi", true)) {
            steps.addLast(::requestAutostart)
            steps.addLast(::requestBackgroundPopup)
        }
        steps.addLast(::requestCapture)
        next(activity)
    }

    /** Just switched on: asked for even if it was declined before. */
    fun onEnabled(activity: Activity) {
        PermissionRequestTransparentActivity.declined = false
        if (steps.isEmpty() && !inSettings) requestCapture(activity)
    }

    fun onResume(activity: Activity) {
        if (!inSettings) return
        inSettings = false
        next(activity)
    }

    private fun next(activity: Activity) {
        if (activity.isFinishing) {
            steps.clear()
            return
        }
        steps.removeFirstOrNull()?.invoke(activity)
    }

    private fun requestPermissions(activity: Activity) {
        val wanted = mutableListOf(
            Manifest.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Manifest.permission.SYSTEM_ALERT_WINDOW
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            wanted.add(0, Manifest.permission.POST_NOTIFICATIONS)
        }
        val missing = wanted.filterNot { XXPermissions.isGranted(activity, it) }
        if (missing.isEmpty()) {
            next(activity)
            return
        }
        explain(activity, translate("screencam_prepare_tip"), translate("OK")) {
            ask(activity, missing) { next(activity) }
        }
    }

    /** @param settled called once, whatever the answer was */
    fun ask(activity: Activity, permissions: List<String>, settled: () -> Unit) {
        XXPermissions.with(activity).permission(permissions).request(object : OnPermissionCallback {
            // Some given and some refused calls both.
            private var isSettled = false

            override fun onGranted(granted: MutableList<String>, all: Boolean) = settle()

            override fun onDenied(denied: MutableList<String>, never: Boolean) = settle()

            private fun settle() {
                if (isSettled) return
                isSettled = true
                settled()
            }
        })
    }

    private fun requestAutostart(activity: Activity) = openXiaomiSettings(
        activity, MIUI_OP_AUTOSTART, R.string.screencam_autostart,
        Intent().setClassName(
            "com.miui.securitycenter",
            "com.miui.permcenter.autostart.AutoStartManagementActivity"
        )
    )

    private fun requestBackgroundPopup(activity: Activity) = openXiaomiSettings(
        activity, MIUI_OP_BACKGROUND_POPUP, R.string.screencam_background_popup,
        Intent("miui.intent.action.APP_PERM_EDITOR")
            .setPackage("com.miui.securitycenter")
            .putExtra("extra_pkgname", activity.packageName)
    )

    private fun openXiaomiSettings(activity: Activity, op: Int, text: Int, settings: Intent) {
        if (isXiaomiAllowed(activity, op)) {
            next(activity)
            return
        }
        explain(activity, activity.getString(text), activity.getString(R.string.screencam_open_settings)) {
            try {
                activity.startActivity(settings)
                inSettings = true
            } catch (e: Exception) {
                Log.w(TAG, "no such settings on this phone: $e")
                next(activity)
            }
        }
    }

    private fun isXiaomiAllowed(context: Context, op: Int): Boolean = try {
        val manager = context.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        AppOpsManager::class.java
            .getMethod("checkOpNoThrow", Int::class.java, Int::class.java, String::class.java)
            .invoke(manager, op, Process.myUid(), context.packageName) == AppOpsManager.MODE_ALLOWED
    } catch (e: Exception) {
        Log.w(TAG, "could not read Xiaomi's setting $op: $e")
        false
    }

    /** Declining one step goes on with the next. */
    private fun explain(activity: Activity, text: String, accept: String, action: () -> Unit) {
        AlertDialog.Builder(activity)
            .setTitle("ScreenCam")
            .setMessage(text)
            .setCancelable(false)
            .setPositiveButton(accept) { _, _ -> action() }
            .setNegativeButton(translate("Cancel")) { _, _ -> next(activity) }
            .show()
    }

    /** So that the order finds the permission given, and shows no dialog. */
    private fun requestCapture(activity: Activity) {
        if (ScreenCapture.projection != null || ScreenCamService.isStopped(activity)) return
        // Not again right after being declined.
        if (PermissionRequestTransparentActivity.showing ||
            PermissionRequestTransparentActivity.declined
        ) return
        activity.startActivity(
            Intent(activity, PermissionRequestTransparentActivity::class.java).apply {
                action = ACT_REQUEST_MEDIA_PROJECTION
                putExtra(EXT_FOR_SCREENCAM, true)
            }
        )
    }
}
