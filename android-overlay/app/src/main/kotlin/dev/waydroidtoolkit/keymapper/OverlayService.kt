package dev.waydroidtoolkit.keymapper

import android.app.AlertDialog
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.ContextThemeWrapper
import android.content.Intent
import android.graphics.PixelFormat
import android.os.IBinder
import android.view.Gravity
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import org.json.JSONObject

/**
 * Two overlay windows:
 *  - the canvas: in RUN mode it is FLAG_NOT_FOCUSABLE | FLAG_NOT_TOUCHABLE, so every touch (and the host-injected
 *    touches) pass straight through to the game; in EDIT mode it is touchable so controls can be dragged.
 *  - a small toolbar (always touchable, never focusable) to switch mode, add controls and save.
 * Key input never depends on this service: the host daemon reads the physical keyboard itself.
 */
class OverlayService : Service() {
    private lateinit var wm: WindowManager
    private lateinit var view: OverlayView
    private lateinit var toolbar: LinearLayout
    private lateinit var statusText: TextView
    private var client: HostClient? = null
    private var pkg = ""
    private var edit = false
    private var visible = true
    private var dirty = false
    private var connected = false

    override fun onBind(i: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel("keymapper", "Keymapper overlay", NotificationManager.IMPORTANCE_MIN))
        startForeground(1, Notification.Builder(this, "keymapper").setContentTitle("Waydroid Keymapper overlay").setSmallIcon(android.R.drawable.ic_menu_edit).build())
        wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        view = OverlayView(this)
        view.onChanged = { dirty = true; refreshToolbar() }
        view.onEdit = { showEditDialog(it) }
        wm.addView(view, canvasParams())
        buildToolbar()
        connect()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.getBooleanExtra("reconnect", false) == true) connect()
        return START_STICKY
    }

    override fun onDestroy() {
        client?.stop()
        try { wm.removeView(view); wm.removeView(toolbar) } catch (_: Exception) {}
        super.onDestroy()
    }

    private fun canvasParams(): WindowManager.LayoutParams {
        val base = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED
        // The pass-through guarantee: while running, the window can neither take focus nor be touched.
        val flags = if (edit) base else base or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
        return WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, flags, PixelFormat.TRANSLUCENT,
        )
    }

    private fun buildToolbar() {
        toolbar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; setBackgroundColor(0xAA000000.toInt()); setPadding(8, 8, 8, 8) }
        statusText = TextView(this).apply { setTextColor(0xFFFFFFFF.toInt()); textSize = 12f; setPadding(8, 0, 12, 0) }
        fun btn(label: String, onClick: () -> Unit) = Button(this).apply { text = label; textSize = 12f; isAllCaps = false; setOnClickListener { onClick() } }
        toolbar.addView(statusText)
        toolbar.addView(btn("Edit/Run") { setEdit(!edit) })
        toolbar.addView(btn("+ Add") { if (edit) showAddDialog() else toast("Switch to Edit first") })
        toolbar.addView(btn("Save") { save() })
        toolbar.addView(btn("Hide") { setVisible(false); client?.request("overlay", JSONObject().put("visible", false)) })
        val lp = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT, WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE, PixelFormat.TRANSLUCENT,
        ).apply { gravity = Gravity.TOP or Gravity.END; x = 8; y = 40 }
        wm.addView(toolbar, lp)
        refreshToolbar()
    }

    private fun refreshToolbar() {
        statusText.text = buildString {
            append(if (connected) "host ✓" else "host ✗")
            if (pkg.isNotEmpty()) append("  ").append(pkg.substringAfterLast('.'))
            if (dirty) append("  *unsaved")
            append(if (edit) "  [EDIT]" else "  [RUN]")
        }
    }

    private fun setEdit(on: Boolean) {
        edit = on
        view.editMode = on
        wm.updateViewLayout(view, canvasParams())
        client?.request("overlay", JSONObject().put("mode", if (on) "edit" else "run"))
        refreshToolbar()
    }

    private fun setVisible(v: Boolean) {
        visible = v
        view.visibility = if (v) android.view.View.VISIBLE else android.view.View.GONE
        refreshToolbar()
    }

    private fun connect() {
        client?.stop()
        val c = HostClient(Prefs.host(this), Prefs.token(this), { onEvent(it) }, { connected = it; refreshToolbar() })
        client = c
        c.start()
    }

    private fun onEvent(msg: JSONObject) {
        when (msg.optString("event")) {
            "status" -> { // the status snapshot is also what the initial {"cmd":"status"} answers with
                msg.optJSONObject("status")?.let { applyStatus(it) }
            }
            "profile" -> loadProfile(msg.optString("package"))
            "enabled" -> { view.keymapOn = msg.optBoolean("enabled") }
            "aim" -> view.aimOn = msg.optBoolean("on")
            "overlay" -> setVisible(msg.optBoolean("visible"))
            "overlay_mode" -> { val e = msg.optString("mode") == "edit"; if (e != edit) setEdit(e) }
            "panic" -> { view.keymapOn = false; view.aimOn = false; toast("Keymap stopped (panic)") }
            "error" -> toast(msg.optString("message"))
            else -> msg.optJSONObject("data")?.let { if (it.has("enabled")) applyStatus(it) }
        }
    }

    private fun applyStatus(s: JSONObject) {
        view.keymapOn = s.optBoolean("enabled"); view.aimOn = s.optBoolean("aim_on")
        val p = s.optString("package")
        if (p != pkg && p.isNotEmpty() && !dirty) loadProfile(p)
        if (s.has("overlay_visible")) setVisible(s.optBoolean("overlay_visible") || edit)
    }

    private fun loadProfile(p: String) {
        if (p.isEmpty()) return
        pkg = p
        client?.request("get_profile", JSONObject().put("package", p)) { r ->
            if (r.optBoolean("ok")) { view.profile = r.optJSONObject("data"); dirty = false } else { view.profile = null }
            refreshToolbar()
        }
    }

    private fun save() {
        val p = view.profile ?: return toast("No profile loaded for the focused app")
        client?.request("put_profile", JSONObject().put("package", pkg).put("profile", p)) { r ->
            if (r.optBoolean("ok")) { dirty = false; toast("Saved") } else toast("Save failed: " + r.optString("error"))
            refreshToolbar()
        }
    }

    private fun dialogBuilder() = AlertDialog.Builder(ContextThemeWrapper(this, android.R.style.Theme_DeviceDefault_Dialog_Alert))

    private fun show(b: AlertDialog.Builder) {
        val d = b.create()
        d.window?.setType(WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY)
        d.show()
    }

    private fun showAddDialog() {
        show(dialogBuilder().setTitle("Add control").setItems(Model.addable.toTypedArray()) { _, i -> view.addControl(Model.addable[i]) })
    }

    private fun showEditDialog(c: JSONObject) {
        val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(32, 16, 32, 0) }
        val label = EditText(this).apply { setText(c.optString("label")); hint = "label" }
        val key = EditText(this).apply { setText(Model.keyText(c).let { if (it.isEmpty()) "" else "KEY_$it" }); hint = "key, e.g. KEY_E (host key name)" }
        box.addView(label); box.addView(key)
        show(dialogBuilder().setTitle(Model.type(c)).setView(box)
            .setPositiveButton("OK") { _, _ ->
                c.put("label", label.text.toString())
                val k = key.text.toString().trim()
                if (k.isNotEmpty()) Model.setKey(c, k)
                dirty = true; view.invalidate(); refreshToolbar()
            }
            .setNegativeButton("Cancel", null))
    }

    private fun toast(m: String) = Toast.makeText(this, m, Toast.LENGTH_SHORT).show()
}
