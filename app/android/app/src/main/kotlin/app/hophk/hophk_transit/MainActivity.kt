package app.hophk.hophk_transit

import android.Manifest
import android.app.AlarmManager
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "app.hophk.hophk_transit/reminders"
    private val reqPostNotifications = 2901
    private val prefsName = "hophk_reminders_prefs"
    private val prefsKeyIds = "scheduled_ids"
    private val prefsKeyAskedNotif = "asked_post_notifications"

    private var pendingPermResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        ReminderReceiver.ensureChannel(this)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "requestPermission" -> handleRequestPermission(result)
                    "getNotificationPermissionStatus" -> result.success(notificationPermissionStatus())
                    "canScheduleExactAlarms" -> result.success(canExactAlarms())
                    "openAppSettings" -> {
                        openAppDetailsSettings()
                        result.success(true)
                    }
                    "openExactAlarmSettings" -> {
                        openExactAlarmSettingsScreen()
                        result.success(true)
                    }
                    "showNotification" -> {
                        val title = call.argument<String>("title") ?: "HopHK Transit"
                        val body = call.argument<String>("body") ?: ""
                        ReminderReceiver.showReminderNotification(
                            this,
                            System.currentTimeMillis().toInt(),
                            title,
                            body,
                        )
                        result.success(true)
                    }
                    "scheduleNotification" -> {
                        val id = call.argument<String>("id") ?: "default"
                        val title = call.argument<String>("title") ?: "HopHK Transit"
                        val body = call.argument<String>("body") ?: ""
                        val triggerAtMs = call.argument<Number>("triggerAtMs")?.toLong()
                            ?: (System.currentTimeMillis() + 60_000L)
                        val mode = scheduleReminderAlarm(id, title, body, triggerAtMs)
                        result.success(mode)
                    }
                    "cancelAll" -> {
                        cancelAllReminders()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun notificationPermissionStatus(): String {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            return "granted"
        }
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return "granted"
        }
        val prefs = getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        val askedBefore = prefs.getBoolean(prefsKeyAskedNotif, false)
        val canAskAgain = shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)
        return if (askedBefore && !canAskAgain) {
            "permanentlyDenied"
        } else {
            "denied"
        }
    }

    private fun handleRequestPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        getSharedPreferences(prefsName, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(prefsKeyAskedNotif, true)
            .apply()
        pendingPermResult?.success(false)
        pendingPermResult = result
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), reqPostNotifications)
    }

    private fun openAppDetailsSettings() {
        val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
            data = Uri.fromParts("package", packageName, null)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        try {
            startActivity(intent)
        } catch (_: Exception) {
        }
    }

    private fun openExactAlarmSettingsScreen() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val intent = Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM).apply {
                data = Uri.fromParts("package", packageName, null)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            try {
                startActivity(intent)
                return
            } catch (_: Exception) {
            }
        }
        openAppDetailsSettings()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == reqPostNotifications) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingPermResult?.success(granted)
            pendingPermResult = null
        }
    }

    private fun canExactAlarms(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        return am.canScheduleExactAlarms()
    }

    private fun scheduleReminderAlarm(
        id: String,
        title: String,
        body: String,
        triggerAtMs: Long,
    ): String {
        val reqCode = id.hashCode()
        val intent = Intent(this, ReminderReceiver::class.java).apply {
            putExtra(ReminderReceiver.EXTRA_TITLE, title)
            putExtra(ReminderReceiver.EXTRA_BODY, body)
            putExtra(ReminderReceiver.EXTRA_NOTIF_ID, reqCode)
        }
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        val pi = PendingIntent.getBroadcast(this, reqCode, intent, flags)
        val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager

        val prefs = getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        val ids = (prefs.getStringSet(prefsKeyIds, emptySet()) ?: emptySet()).toMutableSet()
        ids.add(reqCode.toString())
        prefs.edit().putStringSet(prefsKeyIds, ids).apply()

        return if (canExactAlarms()) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                am.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            } else {
                am.setExact(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            }
            "exact"
        } else {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            } else {
                am.set(AlarmManager.RTC_WAKEUP, triggerAtMs, pi)
            }
            "inexactFallback"
        }
    }

    private fun cancelAllReminders() {
        val am = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val prefs = getSharedPreferences(prefsName, Context.MODE_PRIVATE)
        val ids = prefs.getStringSet(prefsKeyIds, emptySet()) ?: emptySet()
        val flags = PendingIntent.FLAG_NO_CREATE or
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
        for (raw in ids) {
            val reqCode = raw.toIntOrNull() ?: continue
            val intent = Intent(this, ReminderReceiver::class.java)
            val pi = PendingIntent.getBroadcast(this, reqCode, intent, flags)
            if (pi != null) {
                am.cancel(pi)
                pi.cancel()
            }
        }
        prefs.edit().remove(prefsKeyIds).apply()
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.cancelAll()
    }
}
