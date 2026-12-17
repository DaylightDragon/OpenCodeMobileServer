package dev.opencode.mobile.opencode_mobile_server

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors

/**
 * Handles "Open with" / Share intents: copies the incoming content URI into a
 * private cache file (max 50 MB) and exposes the queue to Flutter, which asks
 * the user for a workspace folder or an existing file to replace.
 */
class IncomingFileHandler(
    private val activity: Activity,
    private val channel: MethodChannel,
) {
    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private val lock = Any()
    private val pending = JSONArray()
    private val maxBytes = 50L * 1024L * 1024L

    private val incomingDir: File
        get() = File(activity.cacheDir, "incoming").apply { mkdirs() }

    fun clearOldFiles() {
        val dir = File(activity.cacheDir, "incoming")
        if (!dir.exists()) return
        dir.listFiles()?.forEach { file ->
            if (System.currentTimeMillis() - file.lastModified() > 24L * 60L * 60L * 1000L) {
                file.delete()
            }
        }
    }

    fun handleIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        val uris = ArrayList<Uri>()
        when (action) {
            Intent.ACTION_VIEW -> {
                intent.data?.let { uris.add(it) }
            }
            Intent.ACTION_SEND -> {
                val uri = parcelableUriExtra(intent, Intent.EXTRA_STREAM)
                if (uri != null) uris.add(uri)
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                val list = parcelableUriListExtra(intent, Intent.EXTRA_STREAM)
                if (list != null) uris.addAll(list)
            }
            else -> return
        }
        if (uris.isEmpty()) return
        val mimeType = intent.type
        for (uri in uris) {
            executor.execute { copyIncoming(uri, mimeType) }
        }
    }

    @Suppress("DEPRECATION")
    private fun parcelableUriExtra(intent: Intent, key: String): Uri? {
        return if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(key, Uri::class.java)
        } else {
            intent.getParcelableExtra(key) as? Uri
        }
    }

    @Suppress("DEPRECATION")
    private fun parcelableUriListExtra(intent: Intent, key: String): List<Uri>? {
        return if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableArrayListExtra(key, Uri::class.java)
        } else {
            intent.getParcelableArrayListExtra<Uri>(key)
        }
    }

    private fun copyIncoming(uri: Uri, intentMime: String?) {
        val resolver = activity.contentResolver
        val displayName = displayNameFor(uri)
        val safeName = sanitizeName(displayName)
        val mime = resolver.getType(uri) ?: intentMime ?: "application/octet-stream"
        val temp = File(incomingDir, "incoming_${System.currentTimeMillis()}_${System.nanoTime()}.bin")
        var size = 0L
        try {
            val input = resolver.openInputStream(uri)
                ?: throw IllegalStateException("Cannot open stream")
            input.use { stream ->
                temp.outputStream().use { out ->
                    val buffer = ByteArray(64 * 1024)
                    while (true) {
                        val read = stream.read(buffer)
                        if (read < 0) break
                        size += read
                        if (size > maxBytes) {
                            throw TooLargeException()
                        }
                        out.write(buffer, 0, read)
                    }
                }
            }
            enqueue(
                JSONObject()
                    .put("path", temp.absolutePath)
                    .put("name", safeName)
                    .put("mime", mime)
                    .put("size", size)
            )
        } catch (_: TooLargeException) {
            temp.delete()
            enqueue(
                JSONObject()
                    .put("error", "too_large")
                    .put("name", safeName)
            )
        } catch (_: Exception) {
            temp.delete()
            enqueue(
                JSONObject()
                    .put("error", "open_failed")
                    .put("name", safeName)
            )
        }
    }

    private fun displayNameFor(uri: Uri): String? {
        try {
            activity.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        if (index >= 0) {
                            val value = cursor.getString(index)
                            if (!value.isNullOrBlank()) return value
                        }
                    }
                }
        } catch (_: Exception) {
        }
        return uri.lastPathSegment?.substringAfterLast('/')
    }

    private fun sanitizeName(raw: String?): String {
        var name = (raw ?: "file").trim()
        name = name.replace(Regex("[\\\\/:*?\"<>|\\u0000-\\u001f]"), "_")
        name = name.replace(Regex("\\s+"), " ").trim('.', ' ')
        if (name.isEmpty()) name = "file"
        if (name.startsWith(".")) name = "_$name"
        if (name.length > 120) name = name.substring(0, 120)
        return name
    }

    private fun enqueue(entry: JSONObject) {
        synchronized(lock) {
            pending.put(entry)
        }
        main.post {
            try {
                channel.invokeMethod("incoming", null, object : MethodChannel.Result {
                    override fun success(result: Any?) {}
                    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {}
                    override fun notImplemented() {}
                })
            } catch (_: Exception) {
            }
        }
    }

    fun takePending(result: MethodChannel.Result) {
        val json = synchronized(lock) {
            val copy = pending.toString()
            while (pending.length() > 0) pending.remove(0)
            copy
        }
        result.success(json)
    }

    fun cleanup(call: io.flutter.plugin.common.MethodCall, result: MethodChannel.Result) {
        val paths = call.argument<List<*>>("paths")?.filterIsInstance<String>() ?: emptyList()
        val root = incomingDir.canonicalFile
        for (path in paths) {
            try {
                val file = File(path).canonicalFile
                if (file.parentFile?.canonicalPath == root.path) {
                    file.delete()
                }
            } catch (_: Exception) {
            }
        }
        result.success(null)
    }

    fun dispose() {
        executor.shutdownNow()
    }

    private class TooLargeException : Exception()
}
