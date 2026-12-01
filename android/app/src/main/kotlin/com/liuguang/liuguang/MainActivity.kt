package com.liuguang.liuguang

import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import java.security.MessageDigest
import android.graphics.Rect
import android.os.Bundle
import com.itgsa.animation.sharedview.ViewAnimationManager
import com.itgsa.animation.sharedview.ViewAnimationExtras
import com.itgsa.animation.sharedview.ViewAnimationListener
import android.content.ContentValues
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.provider.MediaStore
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val executor = Executors.newSingleThreadExecutor()
    private var memoryReceiver: android.content.BroadcastReceiver? = null
    private fun registerMemoryReceiver(engine: FlutterEngine) {
        if (memoryReceiver != null) return
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "liuguang/memory")
        memoryReceiver = object : android.content.BroadcastReceiver() {
            override fun onReceive(context: android.content.Context, intent: Intent) {
                val common = intent.getBundleExtra("common") ?: return
                val callback = common.getBinder("callback") ?: return
                val type = common.getInt("notifyType")
                val id = common.getInt("notifyId")
                val pending = goAsync()
                val completed = java.util.concurrent.atomic.AtomicBoolean(false)
                val handler = android.os.Handler(android.os.Looper.getMainLooper())
                fun reply(status: Int) {
                    if (!completed.compareAndSet(false, true)) return
                    kotlin.concurrent.thread(name = "liuguang-memory-ack", isDaemon = true) {
                        val data = android.os.Parcel.obtain()
                        try {
                            data.writeInt(type); data.writeInt(id); data.writeInt(status)
                            data.writeBundle(android.os.Bundle())
                            callback.transact(android.os.IBinder.FIRST_CALL_TRANSACTION, data, null, android.os.IBinder.FLAG_ONEWAY)
                        } catch (_: Exception) { } finally { data.recycle(); pending.finish() }
                    }
                }
                // A stalled engine must still finish the broadcast within the alliance deadline.
                handler.postDelayed({ reply(1) }, 2400)
                channel.invokeMethod("checkpoint", intent.action == "itgsa.intent.action.KILL", object: MethodChannel.Result {
                    override fun success(value: Any?) { reply(if (value == true) 0 else 1) }
                    override fun error(code: String, message: String?, details: Any?) { reply(1) }
                    override fun notImplemented() { reply(1) }
                })
            }
        }
        val filter = android.content.IntentFilter("itgsa.intent.action.TRIM").apply { addAction("itgsa.intent.action.KILL") }
        if (Build.VERSION.SDK_INT >= 33) registerReceiver(memoryReceiver, filter, android.content.Context.RECEIVER_EXPORTED)
        else registerReceiver(memoryReceiver, filter)
    }
    override fun onDestroy() {
        memoryReceiver?.let { unregisterReceiver(it) }; memoryReceiver = null
        executor.shutdown()
        super.onDestroy()
    }
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        registerMemoryReceiver(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "liuguang/native").setMethodCallHandler { call, result ->
            when (call.method) {
                "sharedViewCapability" -> result.success(runCatching { ViewAnimationManager.isViewAnimationSupported() }.getOrDefault(0))
                "openSharedArtwork" -> {
                    val supported = runCatching { ViewAnimationManager.isViewAnimationSupported() > 0 }.getOrDefault(false)
                    val raw = call.argument<String>("path")
                    val values = call.argument<List<Double>>("bounds")
                    if (!supported || raw == null || values?.size != 4 || values.any { !it.isFinite() }) {
                        result.success(false)
                    } else {
                        executor.execute {
                            val target = runCatching { File(raw).canonicalFile }.getOrNull()
                            val root = File(filesDir, "studio").canonicalPath + File.separator
                            val thumbnail = if (target != null && target.path.startsWith(root) && target.isFile) runCatching { previewBitmap(target, 640) }.getOrNull() else null
                            runOnUiThread {
                                val started = thumbnail != null && target != null && !isFinishing && !isDestroyed && runCatching {
                                    val windowOrigin = IntArray(2)
                                    val meta = ViewAnimationManager.getViewAnimationExtras()?.get(ViewAnimationExtras.EXTRA_BOUNDS)
                                    if (meta?.split('|')?.getOrNull(1) == "WINDOW") window.decorView.getLocationInWindow(windowOrigin)
                                    else window.decorView.getLocationOnScreen(windowOrigin)
                                    val bounds = Rect(values[0].toInt() + windowOrigin[0], values[1].toInt() + windowOrigin[1],
                                        values[2].toInt() + windowOrigin[0], values[3].toInt() + windowOrigin[1])
                                    if (bounds.isEmpty) return@runCatching false
                                    val options = ViewAnimationManager.makeViewAnimationOptions(thumbnail, bounds,
                                        24f * resources.displayMetrics.density, Bundle(), object : ViewAnimationListener {
                                            override fun onAnimationStart(animMode: Int) { android.util.Log.i("LiuguangSharedView", "start $animMode") }
                                            override fun onAnimationEnd(animMode: Int) { android.util.Log.i("LiuguangSharedView", "end $animMode") }
                                            override fun onAnimationCancel(animMode: Int) { android.util.Log.i("LiuguangSharedView", "cancel $animMode") }
                                        }) ?: return@runCatching false
                                    startActivity(Intent(this, SharedArtworkActivity::class.java).putExtra("path", target.path), options.toBundle())
                                    true
                                }.getOrDefault(false)
                                result.success(started)
                            }
                        }
                    }
                }
                "beginProcessing" -> {
                    try {
                        val prefs = getPreferences(MODE_PRIVATE)
                        if (Build.VERSION.SDK_INT >= 33 && !prefs.getBoolean("processing_notifications_prompted", false)
                            && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                            prefs.edit().putBoolean("processing_notifications_prompted", true).apply()
                            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 916)
                        }
                        val service = Intent(this, ProcessingService::class.java).putExtra("cloud", call.argument<Boolean>("cloud") ?: true).putExtra("local", call.argument<Boolean>("local") ?: false)
                        if (ProcessingService.running) startService(service) else startForegroundService(service)
                        result.success(null)
                    }
                    catch(e: Exception) { result.error("foreground", "后台任务启动失败", null) }
                }
                "imageTaskUpdate", "imageTaskFinish" -> {
                    val id = call.argument<Int>("id") ?: 0
                    val title = call.argument<String>("title") ?: "图片处理"
                    val detail = call.argument<String>("detail") ?: "正在处理"
                    ProcessingService.update(this, id, title, detail,
                        call.argument<Int>("progress"), call.method == "imageTaskFinish")
                    result.success(null)
                }
                "endProcessing" -> { stopService(Intent(this, ProcessingService::class.java)); result.success(null) }

                "currentLauncherIcon" -> result.success(LauncherIcons.current(this))
                "launcherIconPreview" -> {
                    try { result.success(LauncherIcons.preview(this,call.argument<String>("id") ?: "default")) }
                    catch(e:Exception) { result.error("icon_preview",e.message,null) }
                }
                "setLauncherIcon" -> {
                    try { LauncherIcons.apply(this,call.argument<String>("id") ?: "default");result.success(null) }
                    catch(e:Exception) { result.error("icon_change",e.message,null) }
                }
                "configureUpdates" -> {
                    UpdateScheduler.configure(this, call.argument<Boolean>("enabled") ?: true, call.argument<Boolean>("notify") ?: true, call.argument<String>("source") ?: "gitee", call.argument<String>("version") ?: "1.0.0")
                    if (call.argument<Boolean>("requestPermission") == true && Build.VERSION.SDK_INT >= 33 && checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 915)
                    result.success(null)
                }
                "installUpdate" -> {
                    try {
                        val file = File(call.argument<String>("path") ?: error("未指定安装包")).canonicalFile
                        val updates = File(filesDir, "studio/packages").canonicalFile
                        check(file.parentFile == updates && file.isFile && file.extension.equals("apk", ignoreCase = true)) { "安装包必须位于应用更新目录" }
                        val archive = packageManager.getPackageArchiveInfo(file.path, PackageManager.GET_SIGNING_CERTIFICATES) ?: error("安装包无效")
                        check(archive.packageName == packageName) { "安装包包名不匹配" }
                        val expected = "7298c7e695fd825f5b9b981da4c0d77458a849aa35d21058e35a8fc8044f70a6"
                        val signers = archive.signingInfo?.apkContentsSigners ?: error("无签名信息")
                        check(signers.isNotEmpty() && signers.all { signature -> MessageDigest.getInstance("SHA-256").digest(signature.toByteArray()).joinToString("") { "%02x".format(it.toInt() and 255) } == expected }) { "签名不匹配" }
                        val current = packageManager.getPackageInfo(packageName, 0)
                        check(archive.longVersionCode >= current.longVersionCode) { "不允许降级" }
                        if (!packageManager.canRequestPackageInstalls()) {
                            startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, android.net.Uri.parse("package:$packageName")))
                            result.error("permission", "请允许安装未知应用，然后重试", null)
                        } else {
                            val uri = FileProvider.getUriForFile(this, "$packageName.update_provider", file)
                            startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, "application/vnd.android.package-archive").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
                            result.success(null)
                        }
                    } catch (e: Exception) { result.error("install", e.message, null) }
                }
                "saveToGallery" -> {
                    val path = call.argument<String>("path")
                    if (path == null) { result.error("invalid", "未指定图片", null); return@setMethodCallHandler }
                    executor.execute {
                        var uri: android.net.Uri? = null
                        try {
                            val file = File(path)
                            val mime = when (file.extension.lowercase()) { "jpg", "jpeg" -> "image/jpeg"; "webp" -> "image/webp"; "gif" -> "image/gif"; else -> "image/png" }
                            val values = ContentValues().apply {
                                put(MediaStore.Images.Media.DISPLAY_NAME, "Liuguang_${System.currentTimeMillis()}.${file.extension}")
                                put(MediaStore.Images.Media.MIME_TYPE, mime)
                                put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/琉光")
                                put(MediaStore.Images.Media.IS_PENDING, 1)
                            }
                            uri = contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
                                ?: error("无法创建相册文件")
                            contentResolver.openOutputStream(uri)?.use { output -> file.inputStream().use { it.copyTo(output) } }
                                ?: error("无法写入相册")
                            values.clear(); values.put(MediaStore.Images.Media.IS_PENDING, 0)
                            contentResolver.update(uri, values, null, null)
                            runOnUiThread { result.success(uri.toString()) }
                        } catch (e: Exception) {
                            uri?.let { contentResolver.delete(it, null, null) }
                            runOnUiThread { result.error("save", e.message, null) }
                        }
                    }
                }
                "encodeWebp" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val quality = call.argument<Int>("quality") ?: 90
                    executor.execute {
                        try {
                            val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes!!.size) ?: error("无法读取图片")
                            val stream = ByteArrayOutputStream()
                            @Suppress("DEPRECATION")
                            val format = if (android.os.Build.VERSION.SDK_INT >= 30) Bitmap.CompressFormat.WEBP_LOSSY else Bitmap.CompressFormat.WEBP
                            check(bitmap.compress(format, quality.coerceIn(1, 100), stream))
                            bitmap.recycle()
                            runOnUiThread { result.success(stream.toByteArray()) }
                        } catch (e: Exception) { runOnUiThread { result.error("encode", e.message, null) } }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
