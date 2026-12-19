package dev.waydroidtoolkit.keymapper

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** adb shell am broadcast -a dev.waydroidtoolkit.keymapper.PAIR --es host 192.168.240.1:7788 --es token <token> */
class PairReceiver : BroadcastReceiver() {
    override fun onReceive(c: Context, i: Intent) {
        val host = i.getStringExtra("host") ?: return
        val token = i.getStringExtra("token") ?: return
        if (!Regex("^[0-9A-Za-z.\\-]{1,100}:[0-9]{2,5}$").matches(host) || !Regex("^[0-9a-f]{32,128}$").matches(token)) return
        Prefs.save(c, host, token)
        if (android.provider.Settings.canDrawOverlays(c)) {
            c.startForegroundService(Intent(c, OverlayService::class.java).putExtra("reconnect", true))
        }
    }
}
