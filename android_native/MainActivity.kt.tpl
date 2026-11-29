package __PKG__

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

/**
 * Receives files/text from the Android Share menu and controls the
 * foreground service. Talks to Dart over the "sharelan/native" channel.
 */
class MainActivity : FlutterActivity() {
    private var channel: MethodChannel? = null
    private var dartReady = false
    private var pending: HashMap<String, Any?>? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val ch = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "sharelan/native")
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "ready" -> {
                    dartReady = true
                    result.success(null)
                    flushPending()
                }
                "startService" -> {
                    val text = call.argument<String>("text") ?: "ShareLAN is running"
                    result.success(startShareService(text))
                }
                "stopService" -> {
                    stopShareService()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        handleShareIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleShareIntent(intent)
    }

    private fun startShareService(text: String): Boolean {
        return try {
            val i = Intent(this, ShareService::class.java)
            i.putExtra("text", text)
            if (Build.VERSION.SDK_INT >= 26) {
                startForegroundService(i)
            } else {
                startService(i)
            }
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun stopShareService() {
        try {
            stopService(Intent(this, ShareService::class.java))
        } catch (e: Exception) {
        }
    }

    private fun handleShareIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return

        val uris = ArrayList<Uri>()
        if (action == Intent.ACTION_SEND) {
            val u = getStreamUri(intent)
            if (u != null) uris.add(u)
        } else {
            uris.addAll(getStreamUris(intent))
        }
        val text = intent.getStringExtra(Intent.EXTRA_TEXT)
        if (uris.isEmpty() && text == null) return
        intent.action = Intent.ACTION_MAIN // mark as handled

        // Copy shared files into our cache off the UI thread (they can be large).
        Thread {
            val paths = ArrayList<String>()
            for (u in uris) {
                val p = copyToCache(u)
                if (p != null) paths.add(p)
            }
            runOnUiThread {
                val m = HashMap<String, Any?>()
                m["paths"] = paths
                m["text"] = if (uris.isEmpty()) text else null
                pending = m
                flushPending()
            }
        }.start()
    }

    private fun flushPending() {
        val m = pending ?: return
        if (!dartReady) return
        pending = null
        channel?.invokeMethod("onShare", m)
    }

    @Suppress("DEPRECATION")
    private fun getStreamUri(intent: Intent): Uri? {
        return if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
        }
    }

    @Suppress("DEPRECATION")
    private fun getStreamUris(intent: Intent): List<Uri> {
        val list: ArrayList<Uri>? = if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
        } else {
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
        }
        return list ?: emptyList()
    }

    private fun copyToCache(uri: Uri): String? {
        return try {
            var name = "shared_" + System.currentTimeMillis()
            contentResolver.query(uri, null, null, null, null)?.use { c ->
                val idx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0 && c.moveToFirst()) {
                    val n = c.getString(idx)
                    if (n != null && n.isNotEmpty()) name = n
                }
            }
            name = name.replace('/', '_').replace('\\', '_')
            val dir = File(cacheDir, "shared/" + System.nanoTime())
            dir.mkdirs()
            val out = File(dir, name)
            val input = contentResolver.openInputStream(uri) ?: return null
            input.use { ins ->
                FileOutputStream(out).use { os -> ins.copyTo(os) }
            }
            out.absolutePath
        } catch (e: Exception) {
            null
        }
    }
}
