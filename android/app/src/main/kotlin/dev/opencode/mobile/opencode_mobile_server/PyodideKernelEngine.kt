package dev.opencode.mobile.opencode_mobile_server

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject

/**
 * Hidden WebView that runs Pyodide (CPython compiled to WebAssembly).
 *
 * Security boundary: the WebView has no JavaScript interface, no access to
 * file/content URLs and blocks navigation; Python code only sees Pyodide's
 * virtual filesystem. Events are pulled by polling `drainEvents()` from Kotlin
 * and forwarded to Dart over the method channel, so page JS cannot call back
 * into the app except by returning event JSON.
 */
class PyodideKernelEngine(
    private val activity: Activity,
    private val channel: MethodChannel,
) {
    private val main = Handler(Looper.getMainLooper())
    private var webView: WebView? = null
    private var polling = false
    private var pageReady = false
    private var pythonVersion = ""
    private var disposed = false

    private val indexUrl = "https://cdn.jsdelivr.net/pyodide/v0.27.8/full/"
    private val pyodideScriptUrl = "https://cdn.jsdelivr.net/pyodide/v0.27.8/full/pyodide.js"

    private val html: String by lazy {
        """
<!doctype html>
<html><head><meta charset="utf-8"></head><body>
<script src="$pyodideScriptUrl"></script>
<script>
window._pyodideEvents = [];
let pyodide = null;
let chain = Promise.resolve();
let currentId = null;
let micropipLoaded = false;
async function ensureMicropip() {
  if (micropipLoaded) return;
  await pyodide.loadPackage("micropip");
  micropipLoaded = true;
}
function emit(ev) { window._pyodideEvents.push(ev); }
function drainEvents() { const e = window._pyodideEvents; window._pyodideEvents = []; return e; }
function b64EncodeUnicode(str) { return btoa(unescape(encodeURIComponent(str))); }
async function boot() {
  try {
    pyodide = await loadPyodide({ indexURL: "$indexUrl" });
    pyodide.setStdout({ batched: (line) => emit({ type: 'stream', id: currentId, name: 'stdout', text: line.endsWith('\n') ? line : line + '\n' }) });
    pyodide.setStderr({ batched: (line) => emit({ type: 'stream', id: currentId, name: 'stderr', text: line.endsWith('\n') ? line : line + '\n' }) });
    try {
      await ensureMicropip();
    } catch (e) {
      // Keep the kernel usable even if micropip could not be preloaded;
      // notebook_install retries ensureMicropip and reports the error.
    }
    const version = pyodide.runPython("import sys; sys.version.split()[0]");
    emit({ type: 'ready', python: String(version) });
  } catch (e) {
    emit({ type: 'fatal', error: String(e && (e.stack || e.message) || e) });
  }
}
function enqueue(cmd) {
  if (cmd.op === 'execute') {
    chain = chain.then(async () => {
      const id = cmd.id;
      currentId = id;
      try {
        const result = await pyodide.runPythonAsync(cmd.code);
        if (result !== undefined && result !== null) {
          let text = '';
          try { text = typeof result === 'string' ? result : result.toString(); } catch (_) {}
          if (text && text !== 'undefined') emit({ type: 'result', id: id, text: text });
        }
        emit({ type: 'done', id: id, ok: true });
      } catch (e) {
        emit({ type: 'error', id: id, text: String(e && (e.message || e) || e) });
        emit({ type: 'done', id: id, ok: false });
      } finally {
        currentId = null;
      }
    });
  } else if (cmd.op === 'install') {
    chain = chain.then(async () => {
      const id = cmd.id;
      currentId = id;
      try {
        await ensureMicropip();
        const payload = b64EncodeUnicode(JSON.stringify(cmd.packages || []));
        await pyodide.runPythonAsync(
          "import micropip, json, base64\n" +
          "pkgs = json.loads(base64.b64decode('" + payload + "').decode())\n" +
          "await micropip.install(pkgs)\n"
        );
        emit({ type: 'install_done', id: id, ok: true });
      } catch (e) {
        emit({ type: 'error', id: id, text: String(e && (e.message || e) || e) });
        emit({ type: 'install_done', id: id, ok: false });
      } finally {
        currentId = null;
      }
    });
  }
}
boot();
</script></body></html>
        """
    }

    private val pollRunnable = object : Runnable {
        override fun run() {
            if (disposed || !polling) return
            val view = webView
            if (view != null) {
                view.evaluateJavascript("drainEvents()") { raw ->
                    if (raw != null && raw != "null" && raw.isNotEmpty()) {
                        try {
                            val arr = JSONArray(raw)
                            for (i in 0 until arr.length()) {
                                val ev = arr.optJSONObject(i) ?: continue
                                val type = ev.optString("type")
                                if (type == "ready") {
                                    pageReady = true
                                    pythonVersion = ev.optString("python")
                                }
                                forwardEvent(ev)
                            }
                        } catch (_: Exception) {
                        }
                    }
                    if (polling && !disposed) main.postDelayed(this, 50)
                }
            }
        }
    }

    fun start(result: MethodChannel.Result) {
        if (disposed) {
            result.error("disposed", "Kernel engine was disposed", null)
            return
        }
        if (webView == null) {
            createWebView()
        }
        // Reply immediately; Dart waits for the ready/fatal event with its own timeout.
        result.success(null)
        if (pageReady) {
            emitLocal(JSONObject().put("type", "ready").put("python", pythonVersion))
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun createWebView() {
        val view = WebView(activity)
        view.settings.javaScriptEnabled = true
        view.settings.domStorageEnabled = true
        view.settings.allowFileAccess = false
        view.settings.allowContentAccess = false
        if (android.os.Build.VERSION.SDK_INT >= 16) {
            view.settings.allowFileAccessFromFileURLs = false
            view.settings.allowUniversalAccessFromFileURLs = false
        }
        view.settings.javaScriptCanOpenWindowsAutomatically = false
        view.settings.mediaPlaybackRequiresUserGesture = true
        view.settings.mixedContentMode = android.webkit.WebSettings.MIXED_CONTENT_NEVER_ALLOW
        view.setBackgroundColor(Color.TRANSPARENT)
        view.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                return true
            }

            override fun onReceivedError(
                view: WebView,
                request: WebResourceRequest,
                error: WebResourceError,
            ) {
                if (request.isForMainFrame) {
                    emitLocal(JSONObject().put("type", "fatal").put("error", error.description.toString()))
                }
            }
        }
        pageReady = false
        pythonVersion = ""
        webView = view
        try {
            val params = FrameLayout.LayoutParams(1, 1)
            view.alpha = 0f
            activity.addContentView(view, params)
        } catch (_: Exception) {
        }
        view.loadDataWithBaseURL(indexUrl, html, "text/html", "utf-8", null)
        if (!polling) {
            polling = true
            main.postDelayed(pollRunnable, 150)
        }
    }

    private fun emitLocal(ev: JSONObject) {
        forwardEvent(ev)
    }

    private fun forwardEvent(ev: JSONObject) {
        if (disposed) return
        try {
            channel.invokeMethod("event", mapOf("json" to ev.toString()), null)
        } catch (_: Exception) {
        }
    }

    fun execute(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id") ?: ""
        val code = call.argument<String>("code") ?: ""
        val cmd = JSONObject().put("op", "execute").put("id", id).put("code", code)
        pushCommand(cmd, result)
    }

    fun install(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id") ?: ""
        val packages = call.argument<List<*>>("packages")?.filterIsInstance<String>() ?: emptyList()
        val arr = JSONArray()
        for (p in packages) arr.put(p)
        val cmd = JSONObject().put("op", "install").put("id", id).put("packages", arr)
        pushCommand(cmd, result)
    }

    private fun pushCommand(cmd: JSONObject, result: MethodChannel.Result) {
        val view = webView
        if (disposed || view == null || !pageReady) {
            result.error("not_ready", "Pyodide kernel is not ready", null)
            return
        }
        val script = "enqueue(${cmd.toString()});"
        val run = Runnable {
            try {
                view.evaluateJavascript(script, null)
                result.success(null)
            } catch (e: Exception) {
                result.error("js_error", e.message, null)
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) run.run() else main.post(run)
    }

    fun reset(result: MethodChannel.Result) {
        val old = webView
        webView = null
        pageReady = false
        pythonVersion = ""
        polling = false
        main.removeCallbacks(pollRunnable)
        if (old != null) {
            try {
                (old.parent as? ViewGroup)?.removeView(old)
            } catch (_: Exception) {
            }
            try {
                old.stopLoading()
                old.loadUrl("about:blank")
                old.destroy()
            } catch (_: Exception) {
            }
        }
        result.success(null)
    }

    fun dispose() {
        disposed = true
        val old = webView
        webView = null
        polling = false
        main.removeCallbacks(pollRunnable)
        if (old != null) {
            try {
                (old.parent as? ViewGroup)?.removeView(old)
            } catch (_: Exception) {
            }
            try {
                old.destroy()
            } catch (_: Exception) {
            }
        }
    }
}
