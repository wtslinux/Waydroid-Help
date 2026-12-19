package dev.waydroidtoolkit.keymapper

import org.json.JSONArray
import org.json.JSONObject

/**
 * Thin helpers over the profile JSON. The overlay edits only anchor/size/label/key and keeps every other field
 * the host wrote, so settings it does not know about are never lost.
 */
data class Pt(val x: Float, val y: Float)

object Model {
    private val anchorField = mapOf(
        "tap" to "at", "double_tap" to "at", "long_press" to "at", "mouse_button" to "at", "scroll" to "at",
        "joystick" to "center", "aim" to "center", "skill_wheel" to "center", "pinch" to "center",
    )

    fun type(c: JSONObject): String = c.optString("type")

    fun anchor(c: JSONObject): Pt? {
        val t = type(c)
        anchorField[t]?.let { f -> c.optJSONObject(f)?.let { return Pt(it.optDouble("x").toFloat(), it.optDouble("y").toFloat()) } }
        if (t == "swipe") c.optJSONArray("points")?.optJSONObject(0)?.let { return Pt(it.optDouble("x").toFloat(), it.optDouble("y").toFloat()) }
        if (t == "multi_touch") c.optJSONArray("touches")?.optJSONObject(0)?.optJSONObject("at")?.let { return Pt(it.optDouble("x").toFloat(), it.optDouble("y").toFloat()) }
        return null
    }

    /** Moves the whole control by (dx, dy) in reference px (paths and multi-touch groups move as one). */
    fun move(c: JSONObject, dx: Float, dy: Float) {
        fun shift(o: JSONObject?) { if (o != null) { o.put("x", o.optDouble("x") + dx); o.put("y", o.optDouble("y") + dy) } }
        val t = type(c)
        anchorField[t]?.let { shift(c.optJSONObject(it)) }
        if (t == "swipe") { val a = c.optJSONArray("points"); if (a != null) for (i in 0 until a.length()) shift(a.optJSONObject(i)) }
        if (t == "multi_touch") { val a = c.optJSONArray("touches"); if (a != null) for (i in 0 until a.length()) shift(a.optJSONObject(i)?.optJSONObject("at")) }
        c.optJSONObject("cancel_zone")?.let { shift(it) }
    }

    fun radius(c: JSONObject): Float = when (type(c)) {
        "joystick", "skill_wheel" -> c.optDouble("radius", 140.0).toFloat()
        else -> c.optDouble("hud_size", 44.0).toFloat() / 2f
    }

    fun setRadius(c: JSONObject, r: Float) {
        val v = r.coerceIn(16f, 600f)
        when (type(c)) {
            "joystick", "skill_wheel" -> c.put("radius", v.toDouble())
            else -> c.put("hud_size", (v * 2).toDouble())
        }
    }

    fun label(c: JSONObject): String = c.optString("label").ifEmpty { c.optString("id") }

    /** Key text shown inside the marker (the trigger key without the KEY_ prefix). */
    fun keyText(c: JSONObject): String {
        val k = when (type(c)) {
            "joystick" -> "${c.optString("up")}${c.optString("left")}${c.optString("down")}${c.optString("right")}".replace("KEY_", "")
            "aim" -> c.optString("toggle_key")
            "mouse_button" -> c.optString("button").uppercase()
            "pinch" -> c.optString("zoom_in_key")
            "combo" -> c.optString("chord")
            else -> c.optString("key")
        }
        return k.replace("KEY_", "")
    }

    fun setKey(c: JSONObject, key: String) {
        when (type(c)) {
            "joystick", "mouse_button", "combo", "multi_touch" -> {}
            "aim" -> c.put("toggle_key", key)
            "pinch" -> c.put("zoom_in_key", key)
            else -> c.put("key", key)
        }
    }

    private fun pt(x: Double, y: Double) = JSONObject().put("x", x).put("y", y)

    /** New control with sensible defaults at the given reference position. */
    fun create(type: String, id: String, at: Pt): JSONObject {
        val c = JSONObject().put("type", type).put("id", id).put("label", id).put("enabled", true)
        val p = pt(at.x.toDouble(), at.y.toDouble())
        when (type) {
            "tap", "double_tap", "long_press" -> c.put("key", "KEY_E").put("at", p)
            "mouse_button" -> c.put("button", "left").put("at", p)
            "joystick" -> c.put("center", p).put("radius", 160.0).put("up", "KEY_W").put("down", "KEY_S").put("left", "KEY_A").put("right", "KEY_D")
            "aim" -> c.put("center", p).put("toggle_key", "KEY_F1")
            "swipe" -> c.put("key", "KEY_Q").put("points", JSONArray().put(p).put(pt(at.x - 200.0, at.y.toDouble())))
            "multi_touch" -> c.put("key", "KEY_Z").put("touches", JSONArray().put(JSONObject().put("at", p)).put(JSONObject().put("at", pt(at.x + 120.0, at.y.toDouble()))))
            "pinch" -> c.put("center", p).put("zoom_in_key", "KEY_EQUAL").put("zoom_out_key", "KEY_MINUS")
            "skill_wheel" -> c.put("key", "KEY_Q").put("center", p).put("radius", 120.0)
            "scroll" -> c.put("at", p).put("wheel", true)
            else -> c.put("at", p)
        }
        return c
    }

    val addable = listOf("tap", "double_tap", "long_press", "mouse_button", "joystick", "aim", "swipe", "multi_touch", "pinch", "skill_wheel", "scroll")
}
