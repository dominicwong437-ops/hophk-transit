package app.hophk.hophk_transit

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

class ReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val title = intent.getStringExtra(EXTRA_TITLE) ?: "HopHK Transit"
        val body = intent.getStringExtra(EXTRA_BODY) ?: "Journey reminder"
        val notifId = intent.getIntExtra(EXTRA_NOTIF_ID, 1001)
        showReminderNotification(context, notifId, title, body)
    }

    companion object {
        const val CHANNEL_ID = "hophk_reminders"
        const val CHANNEL_NAME = "Journey Reminders"
        const val EXTRA_TITLE = "title"
        const val EXTRA_BODY = "body"
        const val EXTRA_NOTIF_ID = "notif_id"

        fun ensureChannel(context: Context) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                if (mgr.getNotificationChannel(CHANNEL_ID) == null) {
                    val channel = NotificationChannel(
                        CHANNEL_ID,
                        CHANNEL_NAME,
                        NotificationManager.IMPORTANCE_HIGH,
                    ).apply {
                        description = "Opt-in alighting, transfer, and leave-by reminders"
                        enableVibration(true)
                    }
                    mgr.createNotificationChannel(channel)
                }
            }
        }

        fun showReminderNotification(
            context: Context,
            notifId: Int,
            title: String,
            body: String,
        ) {
            ensureChannel(context)
            val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            val notification = builder
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle(title)
                .setContentText(body)
                .setAutoCancel(true)
                .build()
            mgr.notify(notifId, notification)
        }
    }
}
