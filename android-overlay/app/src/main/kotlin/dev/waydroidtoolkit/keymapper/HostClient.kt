package dev.waydroidtoolkit.keymapper

import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * Line-delimited JSON client for the host daemon (see keymapper-daemon/src/ipc.rs).
 * Requests: {"id":N,"cmd":"...",...}   Responses: {"id":N,"ok":bool,"data"|"error"}   Events: {"event":"..."}
 * Everything is delivered on the main thread. Reconnects forever with a short back-off.
 */
class HostClient(
    private val host: String,
    private val token: String,
    private val onEvent: (JSONObject) -> Unit,
    private val onConnection: (Boolean) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private val ids = AtomicInteger(1)
    private val pending = ConcurrentHashMap<Int, (JSONObject) -> Unit>()
    @Volatile private var socket: Socket? = null
    @Volatile private var running = true

    fun start() { Thread({ loop() }, "host-client").apply { isDaemon = true }.start() }

    fun stop() { running = false; try { socket?.close() } catch (_: Exception) {} }

    fun request(cmd: String, extra: JSONObject = JSONObject(), cb: ((JSONObject) -> Unit)? = null) {
        val id = ids.getAndIncrement()
        val req = JSONObject(extra.toString()).put("id", id).put("cmd", cmd)
        if (cb != null) pending[id] = cb
        Thread { send(req.toString()) }.start()
    }

    @Synchronized private fun send(line: String) {
        try { socket?.getOutputStream()?.apply { write((line + "\n").toByteArray()); flush() } } catch (_: Exception) {}
    }

    private fun loop() {
        var backoff = 1000L
        while (running) {
            try {
                val (h, p) = host.split(":").let { it[0] to it.getOrElse(1) { "7788" }.toInt() }
                val s = Socket()
                s.connect(InetSocketAddress(h, p), 3000)
                s.tcpNoDelay = true
                socket = s
                val reader = BufferedReader(InputStreamReader(s.getInputStream()))
                send(JSONObject().put("id", 0).put("cmd", "auth").put("token", token).toString())
                val first = JSONObject(reader.readLine() ?: throw java.io.IOException("closed"))
                if (!first.optBoolean("ok")) { main.post { onConnection(false) }; throw java.io.IOException("auth refused (re-pair with the host)") }
                send(JSONObject().put("id", 0).put("cmd", "subscribe").toString())
                send(JSONObject().put("id", 0).put("cmd", "status").toString())
                main.post { onConnection(true) }
                backoff = 1000L
                while (running) {
                    val line = reader.readLine() ?: break
                    val msg = try { JSONObject(line) } catch (_: Exception) { continue }
                    val id = msg.optInt("id", -1)
                    val cb = if (id > 0) pending.remove(id) else null
                    main.post { if (cb != null) cb(msg) else onEvent(msg) }
                }
            } catch (_: Exception) {
            } finally {
                try { socket?.close() } catch (_: Exception) {}
                socket = null
                main.post { onConnection(false) }
            }
            if (running) try { Thread.sleep(backoff) } catch (_: InterruptedException) {}
            backoff = (backoff * 2).coerceAtMost(8000L)
        }
    }
}
