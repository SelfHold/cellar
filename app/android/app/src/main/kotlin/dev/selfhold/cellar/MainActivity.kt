package dev.selfhold.cellar

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val worker = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // lib/data/rpc/endpoint.dart (AndroidLauncher).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.selfhold.cellar/core").setMethodCallHandler { call, result ->
            when (call.method) {
                // Starts the core (if needed) and returns where the UI connects.
                "start" -> worker.execute {
                    try {
                        val e = Core.start(this)
                        runOnUiThread { result.success(mapOf("socket" to e.socket, "token" to e.token)) }
                    } catch (t: Throwable) {
                        runOnUiThread { result.error("core", t.message, null) }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
