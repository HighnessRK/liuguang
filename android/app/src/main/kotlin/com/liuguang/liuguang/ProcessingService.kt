package com.liuguang.liuguang

import android.app.Service
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.IBinder
import android.os.Bundle
import android.os.Build
import android.content.pm.ServiceInfo

class ProcessingService : Service() {
    companion object {
        @Volatile var running = false
        private const val TASK_CHANNEL = "image_progress_v1"

        fun update(context: Context, id: Int, title: String, detail: String, progress: Int?, finished: Boolean) {
            val manager = context.getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(NotificationChannel(TASK_CHANNEL, "实时图片任务", NotificationManager.IMPORTANCE_DEFAULT).apply {
                setSound(null, null)
                enableVibration(false)
            })
            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
            val pending = launch?.let {
                PendingIntent.getActivity(context, 1, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            }
            val builder = Notification.Builder(context, TASK_CHANNEL)
                .setSmallIcon(android.R.drawable.ic_menu_gallery)
                .setContentTitle(title)
                .setContentText(detail)
                .setContentIntent(pending)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setOnlyAlertOnce(true)
                .setAutoCancel(finished)
                .setOngoing(!finished)
            if (finished) {
                builder.setTimeoutAfter(90_000)
            } else if (Build.VERSION.SDK_INT >= 36) {
                val style = Notification.ProgressStyle()
                if (progress == null) style.setProgressIndeterminate(true) else style.setProgress(progress.coerceIn(0, 100))
                builder.setStyle(style).setShortCriticalText(progress?.let { "$it%" } ?: "生成中")
                    .addExtras(Bundle().apply { putBoolean("android.requestPromotedOngoing", true) })
            } else {
                builder.setProgress(100, progress?.coerceIn(0, 100) ?: 0, progress == null)
            }
            runCatching { manager.notify("generation", id, builder.build()) }
        }
    }
    override fun onCreate() { super.onCreate(); running = true }
    override fun onDestroy() { running = false; super.onDestroy() }
    override fun onBind(intent: Intent?): IBinder? = null
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(NotificationChannel("processing", "图片处理", NotificationManager.IMPORTANCE_LOW))
        val launch = packageManager.getLaunchIntentForPackage(packageName)
        val pending = launch?.let { PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT) }
        val notification = Notification.Builder(this, "processing")
            .setSmallIcon(android.R.drawable.ic_menu_gallery)
            .setContentTitle("琉光正在处理图片")
            .setContentText("点击返回查看任务；任务完成后自动结束")
            .setContentIntent(pending).setOngoing(true).build()
        val local = intent?.getBooleanExtra("local", false) == true
        val cloud = intent?.getBooleanExtra("cloud", true) != false
        val type = (if (cloud || Build.VERSION.SDK_INT < 35) ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC else 0) or (if (local && Build.VERSION.SDK_INT >= 35) ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING else 0)
        startForeground(105, notification, type)
        return START_REDELIVER_INTENT
    }
    override fun onTimeout(startId: Int, fgsType: Int) { stopForeground(STOP_FOREGROUND_REMOVE); stopSelf() }
}

