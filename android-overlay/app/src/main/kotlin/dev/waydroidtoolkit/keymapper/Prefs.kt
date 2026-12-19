package dev.waydroidtoolkit.keymapper

import android.content.Context

/** Host address and shared token (written by the PAIR broadcast or the pairing fields in MainActivity). */
object Prefs {
    private const val FILE = "pairing"
    fun host(c: Context): String = c.getSharedPreferences(FILE, Context.MODE_PRIVATE).getString("host", "192.168.240.1:7788") ?: "192.168.240.1:7788"
    fun token(c: Context): String = c.getSharedPreferences(FILE, Context.MODE_PRIVATE).getString("token", "") ?: ""
    fun save(c: Context, host: String, token: String) {
        c.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit().putString("host", host).putString("token", token).apply()
    }
}
