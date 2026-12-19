package dev.waydroidtoolkit.keymapper

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.view.MotionEvent
import android.view.View
import org.json.JSONObject
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Draws the profile's controls over the game and, in edit mode only, lets you drag, resize and select them.
 * Positions are stored in the profile's reference resolution and scaled to this view.
 */
class OverlayView(context: Context) : View(context) {
    var profile: JSONObject? = null
        set(v) { field = v; selected = null; invalidate() }
    var editMode = false
        set(v) { field = v; selected = null; invalidate() }
    var aimOn = false
        set(v) { field = v; invalidate() }
    var keymapOn = false
        set(v) { field = v; invalidate() }

    var onChanged: (() -> Unit)? = null
    var onEdit: ((JSONObject) -> Unit)? = null

    private var selected: JSONObject? = null
    private var dragging: JSONObject? = null
    private var resizing = false
    private var lastX = 0f
    private var lastY = 0f
    private var downX = 0f
    private var downY = 0f
    private var moved = false

    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = 3f }
    private val text = Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER }

    private fun meta() = profile?.optJSONObject("meta")
    private fun settings() = profile?.optJSONObject("settings")
    private fun refW() = (meta()?.optDouble("ref_width", 1920.0) ?: 1920.0).toFloat()
    private fun refH() = (meta()?.optDouble("ref_height", 1080.0) ?: 1080.0).toFloat()
    private fun fit() = meta()?.optString("scale_mode") == "fit"

    private fun scale(): FloatArray {
        val sx = width / refW(); val sy = height / refH()
        return if (fit()) { val s = min(sx, sy); floatArrayOf(s, s, (width - refW() * s) / 2f, (height - refH() * s) / 2f) } else floatArrayOf(sx, sy, 0f, 0f)
    }
    private fun toView(p: Pt): Pt { val s = scale(); return Pt(p.x * s[0] + s[2], p.y * s[1] + s[3]) }
    private fun avgScale(): Float { val s = scale(); return (s[0] + s[1]) / 2f }

    private fun controls(): List<JSONObject> {
        val a = profile?.optJSONArray("controls") ?: return emptyList()
        return (0 until a.length()).mapNotNull { a.optJSONObject(it) }
    }

    override fun onDraw(canvas: Canvas) {
        val set = settings()
        val globalAlpha = (set?.optDouble("overlay_opacity", 0.7) ?: 0.7).toFloat()
        val color = try { Color.parseColor(set?.optString("label_color") ?: "#FFFFFF") } catch (_: Exception) { Color.WHITE }
        val fontPx = (set?.optDouble("label_font_size", 14.0) ?: 14.0).toFloat() * resources.displayMetrics.scaledDensity
        if (editMode) drawGrid(canvas, set)
        for (c in controls()) {
            val anchor = Model.anchor(c) ?: continue
            val v = toView(anchor)
            val r = Model.radius(c) * avgScale()
            val alpha = ((c.optDouble("opacity", globalAlpha.toDouble())) * 255).roundToInt().coerceIn(20, 255)
            val disabled = !c.optBoolean("enabled", true)
            val isSel = c === selected
            fill.color = when {
                disabled -> Color.argb(alpha / 3, 120, 120, 120)
                keymapOn -> Color.argb(alpha / 2, 40, 160, 90)
                else -> Color.argb(alpha / 2, 40, 90, 170)
            }
            stroke.color = if (isSel) Color.YELLOW else Color.argb(alpha, Color.red(color), Color.green(color), Color.blue(color))
            canvas.drawCircle(v.x, v.y, r, fill)
            canvas.drawCircle(v.x, v.y, r, stroke)
            text.color = Color.argb(alpha, Color.red(color), Color.green(color), Color.blue(color))
            text.textSize = fontPx
            canvas.drawText(Model.keyText(c).take(8), v.x, v.y + fontPx / 3f, text)
            if (editMode) { text.textSize = fontPx * 0.8f; canvas.drawText(Model.label(c).take(14), v.x, v.y + r + fontPx, text) }
            if (isSel && editMode) {
                fill.color = Color.YELLOW
                canvas.drawCircle(v.x + r * 0.707f, v.y + r * 0.707f, handleRadius(), fill)
            }
            if (c.optString("type") == "aim" && aimOn) { stroke.color = Color.RED; canvas.drawCircle(v.x, v.y, r + 8f, stroke) }
        }
        if (editMode) {
            fill.color = Color.argb(160, 0, 0, 0)
            canvas.drawRect(RectF(0f, 0f, width.toFloat(), fontPx * 1.8f), fill)
            text.color = Color.WHITE; text.textSize = fontPx
            canvas.drawText("EDIT: drag to move, yellow dot resizes, tap to edit label/key, long-press to delete", width / 2f, fontPx * 1.2f, text)
        }
    }

    private fun drawGrid(canvas: Canvas, set: JSONObject?) {
        if (set?.optBoolean("snap_to_grid", true) != true) return
        val g = (set.optDouble("grid_px", 10.0)).toFloat() * 4f * avgScale()
        if (g < 8f) return
        stroke.color = Color.argb(30, 255, 255, 255); stroke.strokeWidth = 1f
        var x = 0f; while (x < width) { canvas.drawLine(x, 0f, x, height.toFloat(), stroke); x += g }
        var y = 0f; while (y < height) { canvas.drawLine(0f, y, width.toFloat(), y, stroke); y += g }
        stroke.strokeWidth = 3f
    }

    private fun handleRadius() = 16f * resources.displayMetrics.density

    private fun hit(x: Float, y: Float): JSONObject? {
        var best: JSONObject? = null; var bestD = Float.MAX_VALUE
        for (c in controls()) {
            val a = Model.anchor(c) ?: continue
            val v = toView(a)
            val d = hypot(v.x - x, v.y - y)
            if (d <= max(Model.radius(c) * avgScale(), 30f) && d < bestD) { best = c; bestD = d }
        }
        return best
    }

    private fun snap(v: Float): Float {
        val set = settings()
        if (set?.optBoolean("snap_to_grid", true) != true) return v
        val g = set.optDouble("grid_px", 10.0).toFloat().coerceAtLeast(1f)
        return (v / g).roundToInt() * g
    }

    override fun onTouchEvent(e: MotionEvent): Boolean {
        if (!editMode) return false
        val locked = settings()?.optBoolean("lock_layout", false) == true
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                lastX = e.x; lastY = e.y; downX = e.x; downY = e.y; moved = false
                val sel = selected
                if (sel != null) {
                    val a = Model.anchor(sel); if (a != null) {
                        val v = toView(a); val r = Model.radius(sel) * avgScale()
                        if (hypot(v.x + r * 0.707f - e.x, v.y + r * 0.707f - e.y) <= handleRadius() * 1.6f) { resizing = true; dragging = sel; return true }
                    }
                }
                dragging = hit(e.x, e.y); selected = dragging; resizing = false
                invalidate(); return true
            }
            MotionEvent.ACTION_MOVE -> {
                val c = dragging ?: return true
                if (locked) return true
                if (hypot(e.x - downX, e.y - downY) > 12f) moved = true
                if (resizing) {
                    val v = toView(Model.anchor(c) ?: return true)
                    Model.setRadius(c, hypot(e.x - v.x, e.y - v.y) / 0.707f / avgScale())
                } else {
                    val s = scale()
                    Model.move(c, (e.x - lastX) / s[0], (e.y - lastY) / s[1])
                }
                lastX = e.x; lastY = e.y; invalidate(); return true
            }
            MotionEvent.ACTION_UP -> {
                val c = dragging
                if (c != null && moved && !locked) {
                    if (settings()?.optBoolean("snap_to_grid", true) == true && !resizing) {
                        val a = Model.anchor(c)
                        if (a != null) Model.move(c, snap(a.x) - a.x, snap(a.y) - a.y)
                    }
                    onChanged?.invoke()
                } else if (c != null && !moved) {
                    val held = e.eventTime - e.downTime
                    if (held > 700) deleteControl(c) else onEdit?.invoke(c)
                }
                dragging = null; resizing = false; invalidate(); return true
            }
        }
        return true
    }

    fun deleteControl(c: JSONObject) {
        val arr = profile?.optJSONArray("controls") ?: return
        for (i in 0 until arr.length()) if (arr.optJSONObject(i) === c) { arr.remove(i); break }
        selected = null; onChanged?.invoke(); invalidate()
    }

    fun addControl(type: String) {
        val p = profile ?: return
        val arr = p.optJSONArray("controls") ?: org.json.JSONArray().also { p.put("controls", it) }
        var n = 1; val ids = controls().map { it.optString("id") }.toSet()
        while ("${type}_$n" in ids) n++
        arr.put(Model.create(type, "${type}_$n", Pt(refW() / 2f, refH() / 2f)))
        onChanged?.invoke(); invalidate()
    }
}
