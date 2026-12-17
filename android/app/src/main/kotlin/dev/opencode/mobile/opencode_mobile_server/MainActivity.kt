package dev.opencode.mobile.opencode_mobile_server

import android.content.Intent
import android.os.Build
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pyodideEngine: PyodideKernelEngine? = null
    private var incomingHandler: IncomingFileHandler? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        incomingHandler?.handleIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        incomingHandler?.handleIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val incomingChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "opencode_mobile_server/incoming",
        )
        val incoming = IncomingFileHandler(this, incomingChannel)
        incoming.clearOldFiles()
        incomingHandler = incoming
        incomingChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "takePending" -> incoming.takePending(result)
                "cleanup" -> incoming.cleanup(call, result)
                else -> result.notImplemented()
            }
        }
        val pyodideChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "opencode_mobile_server/pyodide",
        )
        pyodideEngine = PyodideKernelEngine(this, pyodideChannel)
        pyodideChannel.setMethodCallHandler { call, result ->
            val engine = pyodideEngine
            if (engine == null) {
                result.error("disposed", "Kernel engine is not available", null)
                return@setMethodCallHandler
            }
            when (call.method) {
                "start" -> engine.start(result)
                "execute" -> engine.execute(call, result)
                "install" -> engine.install(call, result)
                "reset" -> engine.reset(result)
                "dispose" -> {
                    engine.dispose()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "opencode_mobile_server/keepalive")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> {
                        val port = call.argument<Int>("port") ?: 4096
                        val intent = Intent(this, ServerKeepAliveService::class.java).putExtra("port", port)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(intent)
                        } else {
                            startService(intent)
                        }
                        result.success(null)
                    }
                    "stop" -> {
                        stopService(Intent(this, ServerKeepAliveService::class.java))
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "opencode_mobile_server/secure")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "encrypt" -> {
                            val plain = call.argument<String>("plain") ?: ""
                            result.success(SecretVault.encrypt(plain))
                        }
                        "decrypt" -> {
                            val data = call.argument<String>("data") ?: ""
                            result.success(SecretVault.decrypt(data))
                        }
                        else -> result.notImplemented()
                    }
                } catch (error: Exception) {
                    // Never include the secret or ciphertext in the error message.
                    result.error("secure_error", error.javaClass.simpleName, null)
                }
            }
    }

    override fun onDestroy() {
        pyodideEngine?.dispose()
        pyodideEngine = null
        incomingHandler?.dispose()
        incomingHandler = null
        super.onDestroy()
    }
}
