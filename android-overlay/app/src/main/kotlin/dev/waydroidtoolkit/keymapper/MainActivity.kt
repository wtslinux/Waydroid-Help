package dev.waydroidtoolkit.keymapper

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.Settings
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast

/** Pairing + permission screen. The overlay is driven entirely by the host daemon once it is paired. */
class MainActivity : Activity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(48, 48, 48, 48) }
        val info = TextView(this).apply { text = "Waydroid Keymapper overlay\n\nKeys are read on the host, so this app never needs keyboard focus. Pair it with the host daemon (token: keymapper-daemon pair-info, or scripts/setup-keymapper-rust.sh --pair)." }
        val host = EditText(this).apply { setText(Prefs.host(this@MainActivity)); hint = "host:port" }
        val token = EditText(this).apply { setText(Prefs.token(this@MainActivity)); hint = "token" }
        val save = Button(this).apply { text = "Save pairing and start overlay"; setOnClickListener {
            Prefs.save(this@MainActivity, host.text.toString().trim(), token.text.toString().trim())
            start()
        } }
        val perm = Button(this).apply { text = "Grant 'display over other apps'"; setOnClickListener {
            startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))
        } }
        listOf(info, host, token, save, perm).forEach { col.addView(it) }
        setContentView(col)
    }

    private fun start() {
        if (!Settings.canDrawOverlays(this)) { Toast.makeText(this, "Grant the overlay permission first", Toast.LENGTH_LONG).show(); return }
        startForegroundService(Intent(this, OverlayService::class.java).putExtra("reconnect", true))
        Toast.makeText(this, "Overlay started", Toast.LENGTH_SHORT).show()
    }
}
