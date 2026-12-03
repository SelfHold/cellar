package dev.selfhold.cellar

import android.content.Context
import dev.selfhold.cellar.mobilebind.Mobilebind
import java.io.File

/**
 * The Go core (gomobile AAR, mobilebind) runs in this process. Start is
 * idempotent: a second call returns the running core's endpoint.
 */
object Core {
    data class Endpoint(val socket: String, val token: String)

    @Volatile private var endpoint: Endpoint? = null

    @Synchronized
    fun start(context: Context): Endpoint {
        endpoint?.let { return it }
        val app = context.applicationContext
        val dir = File(app.filesDir, "cellar").apply { mkdirs() }
        // A unix socket path must stay under ~100 bytes: keep it short.
        val socket = File(app.filesDir, "cellar.sock").absolutePath
        // Without Shard installed the core runs on its own (no sync).
        if (Shard.installed(app)) {
            Shard.init(app)
            Mobilebind.setShard(Shard)
        }
        val token = Mobilebind.start(dir.absolutePath, app.cacheDir.absolutePath, socket)
        return Endpoint(socket, token).also { endpoint = it }
    }
}
