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

    private val pythonHelper = """
import base64, builtins, io, json, os

os.environ["MPLBACKEND"] = "Agg"

try:
    import js as _oc_js
except Exception:
    _oc_js = None

def _oc_emit_payload(payload):
    text = json.dumps(payload)
    if _oc_js is None:
        return
    try:
        _oc_js._ocEmitOutput(text)
    except Exception:
        try:
            _oc_js.window._ocEmitOutput(text)
        except Exception:
            pass

def _oc_normalize(mime, value):
    if isinstance(value, (bytes, bytearray, memoryview)):
        return base64.b64encode(bytes(value)).decode('ascii')
    if isinstance(value, (dict, list, tuple)):
        try:
            return json.dumps(value)
        except Exception:
            return str(value)
    return str(value)

def _oc_fig_png(fig):
    buf = io.BytesIO()
    try:
        fig.savefig(buf, format='png', bbox_inches='tight')
    except Exception:
        return ''
    return base64.b64encode(buf.getvalue()).decode('ascii')

def _oc_mime_bundle(obj):
    data = {}
    metadata = {}
    bundle_fn = getattr(obj, '_repr_mimebundle_', None)
    if callable(bundle_fn):
        try:
            raw = bundle_fn()
            if isinstance(raw, tuple) and len(raw) >= 1:
                if isinstance(raw[0], dict):
                    for k, v in raw[0].items():
                        data[str(k)] = _oc_normalize(k, v)
                if len(raw) > 1 and isinstance(raw[1], dict):
                    metadata = raw[1]
            elif isinstance(raw, dict):
                for k, v in raw.items():
                    data[str(k)] = _oc_normalize(k, v)
        except Exception:
            pass
    if not data:
        cls_name = type(obj).__name__
        raw_data = getattr(obj, 'data', None)
        if isinstance(raw_data, (str, bytes, bytearray)):
            mime = {
                'SVG': 'image/svg+xml',
                'HTML': 'text/html',
                'Markdown': 'text/markdown',
                'Latex': 'text/latex',
                'Math': 'text/latex',
                'Pretty': 'text/plain',
                'TextDisplayObject': 'text/plain',
            }.get(cls_name)
            if cls_name == 'Image':
                if isinstance(raw_data, (bytes, bytearray)):
                    header = bytes(raw_data[:16]).lstrip()
                    if header.startswith(b'\x89PNG'):
                        mime = 'image/png'
                    elif header.startswith(b'\xff\xd8'):
                        mime = 'image/jpeg'
                    else:
                        mime = 'image/png'
                else:
                    stripped = raw_data.lstrip()
                    mime = 'image/svg+xml' if stripped.startswith('<svg') or stripped.startswith('<?xml') else 'image/png'
            if mime:
                data[mime] = _oc_normalize(mime, raw_data)
    if not data:
        for mime, attr in (
            ('text/html', '_repr_html_'),
            ('image/svg+xml', '_repr_svg_'),
            ('image/png', '_repr_png_'),
            ('image/jpeg', '_repr_jpeg_'),
            ('text/markdown', '_repr_markdown_'),
            ('text/latex', '_repr_latex_'),
            ('application/json', '_repr_json_'),
        ):
            fn = getattr(obj, attr, None)
            if callable(fn):
                try:
                    value = fn()
                    if value is not None:
                        data[mime] = _oc_normalize(mime, value)
                except Exception:
                    pass
    if 'image/png' not in data and 'image/svg+xml' not in data:
        try:
            from matplotlib.figure import Figure
            if isinstance(obj, Figure):
                png = _oc_fig_png(obj)
                if png:
                    data['image/png'] = png
        except Exception:
            pass
    if 'text/plain' not in data:
        try:
            data['text/plain'] = repr(obj)
        except Exception:
            try:
                data['text/plain'] = str(obj)
            except Exception:
                data['text/plain'] = '<object>'
    return data, metadata

def _oc_close_figure(fig):
    try:
        import matplotlib.pyplot as plt
        plt.close(fig)
    except Exception:
        pass
    try:
        from matplotlib._pylab_helpers import Gcf
        for manager in list(Gcf.get_all_fig_managers()):
            if manager.canvas.figure is fig:
                manager.destroy()
    except Exception:
        pass

def _oc_emit_display(obj, output_type='display_data'):
    data, metadata = _oc_mime_bundle(obj)
    _oc_emit_payload({
        'output_type': output_type,
        'data': data,
        'metadata': metadata,
    })

def display(*objs, **kwargs):
    for obj in objs:
        if kwargs.get('raw'):
            try:
                print(str(obj))
            except Exception:
                pass
            continue
        _oc_emit_display(obj, 'display_data')
        try:
            from matplotlib.figure import Figure
            if isinstance(obj, Figure):
                _oc_close_figure(obj)
        except Exception:
            pass

def _oc_patch():
    builtins.display = display
    try:
        import IPython.core.display_functions as display_functions
        display_functions.display = display
    except Exception:
        pass
    try:
        import IPython.display as ipython_display
        ipython_display.display = display
    except Exception:
        pass

def _oc_flush_figures():
    try:
        from matplotlib._pylab_helpers import Gcf
        managers = list(Gcf.get_all_fig_managers())
    except Exception:
        return
    for manager in managers:
        try:
            fig = manager.canvas.figure
            png = _oc_fig_png(fig)
            if png:
                _oc_emit_payload({
                    'output_type': 'display_data',
                    'data': {'image/png': png, 'text/plain': repr(fig)},
                    'metadata': {},
                })
        except Exception:
            pass
        try:
            manager.destroy()
        except Exception:
            pass

def _oc_finish(obj=None, has_obj=False):
    _oc_patch()
    if has_obj and obj is not None:
        _oc_emit_display(obj, 'execute_result')
        try:
            from matplotlib.figure import Figure
            if isinstance(obj, Figure):
                _oc_close_figure(obj)
        except Exception:
            pass
    _oc_flush_figures()
"""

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
const PY_HELPER = ${JSONObject.quote(pythonHelper)};
async function ensureMicropip() {
  if (micropipLoaded) return;
  await pyodide.loadPackage("micropip");
  micropipLoaded = true;
}
function emit(ev) { window._pyodideEvents.push(ev); }
function drainEvents() { const e = window._pyodideEvents; window._pyodideEvents = []; return e; }
function b64EncodeUnicode(str) { return btoa(unescape(encodeURIComponent(str))); }
globalThis._ocEmitOutput = function(payloadJson) {
  try {
    const payload = JSON.parse(payloadJson);
    emit({ type: 'rich', id: currentId, output: payload });
  } catch (e) {}
};
async function boot() {
  try {
    pyodide = await loadPyodide({ indexURL: "$indexUrl" });
    pyodide.setStdout({ batched: (line) => emit({ type: 'stream', id: currentId, name: 'stdout', text: line.endsWith('\n') ? line : line + '\n' }) });
    pyodide.setStderr({ batched: (line) => emit({ type: 'stream', id: currentId, name: 'stderr', text: line.endsWith('\n') ? line : line + '\n' }) });
    pyodide.runPython(PY_HELPER);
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
        pyodide.runPython("_oc_patch()");
        const result = await pyodide.runPythonAsync(cmd.code);
        if (result !== undefined && result !== null) {
          const t = typeof result;
          if (t === 'string' || t === 'number' || t === 'boolean' || t === 'bigint') {
            emit({ type: 'result', id: id, text: String(result) });
            pyodide.runPython("_oc_finish(None, False)");
          } else if (result && typeof result.destroy === 'function') {
            pyodide.globals.set('_oc_last_obj', result);
            try {
              pyodide.runPython("_oc_finish(_oc_last_obj, True)");
            } finally {
              try { pyodide.globals.delete('_oc_last_obj'); } catch (_) {}
              try { result.destroy(); } catch (_) {}
            }
          } else {
            let text = '';
            try { text = result.toString(); } catch (_) {}
            if (text && text !== 'undefined' && text !== '[object Object]') emit({ type: 'result', id: id, text: text });
            pyodide.runPython("_oc_finish(None, False)");
          }
        } else {
          pyodide.runPython("_oc_finish(None, False)");
        }
        emit({ type: 'done', id: id, ok: true });
      } catch (e) {
        try { pyodide.runPython("_oc_finish(None, False)"); } catch (_) {}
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
