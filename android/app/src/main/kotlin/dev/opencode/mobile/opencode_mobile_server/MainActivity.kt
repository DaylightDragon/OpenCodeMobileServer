package dev.opencode.mobile.opencode_mobile_server

import android.content.Intent
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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
}
