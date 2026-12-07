package com.podvoice.podcam

import kotlin.math.abs

/**
 * Estado del celular que se envia al computador (JSON dentro de paquetes TS, PID 0x0120).
 * Sin dependencias de Android, para poder probarlo en la JVM.
 */
data class DeviceState(
    val name: String = "Android",
    val battery: Int = -1,
    val camera: String = "back",
    val cameras: List<String> = listOf("back"),
    val zoom: Double = 1.0,
    val minZoom: Double = 1.0,
    val maxZoom: Double = 1.0,
    val zooms: List<Double> = listOf(1.0),
    val torch: Boolean = false,
    val hasTorch: Boolean = false,
    val mic: Boolean = true,
    val paused: Boolean = false,
    val focus: String = "auto",
    val lock: Boolean = false,
    val width: Int = 1280,
    val height: Int = 720,
    val fps: Int = 30,
    val mbps: Int = 4,
    /** Opciones de la camara actual, de mayor a menor (las mismas del selector de la app). */
    val resolutions: List<VideoMode> = listOf(VideoMode(1280, 720)),
    /** "low", "normal" o "high". */
    val quality: String = "normal",
    /** La camara actual permite fijar la posicion del lente. */
    val hasFocusPos: Boolean = false,
    /** 0 = lo mas cerca, 1 = lo mas lejos (infinito). */
    val focusPos: Double = 1.0,
) {
    /** Todas las claves presentes y siempre en el mismo orden. */
    fun toJson(): String = buildString {
        append("{\"v\":1")
        append(",\"name\":").append(str(name.take(64)))
        append(",\"platform\":\"android\"")
        append(",\"battery\":").append(battery)
        append(",\"camera\":").append(str(camera))
        append(",\"cameras\":[").append(cameras.joinToString(",") { str(it) }).append("]")
        append(",\"zoom\":").append(num(zoom))
        append(",\"minZoom\":").append(num(minZoom))
        append(",\"maxZoom\":").append(num(maxZoom))
        append(",\"zooms\":[").append(zooms.joinToString(",") { num(it) }).append("]")
        append(",\"torch\":").append(torch)
        append(",\"hasTorch\":").append(hasTorch)
        append(",\"mic\":").append(mic)
        append(",\"paused\":").append(paused)
        append(",\"focus\":").append(str(focus))
        append(",\"lock\":").append(lock)
        append(",\"width\":").append(width)
        append(",\"height\":").append(height)
        append(",\"fps\":").append(fps)
        append(",\"mbps\":").append(mbps)
        append(",\"resolutions\":[")
        resolutions.take(VideoModes.MAX_MODES).forEachIndexed { i, m ->
            if (i > 0) append(',')
            append("{\"w\":").append(m.width).append(",\"h\":").append(m.height)
            append(",\"fps\":[").append(m.rates.joinToString(",")).append("]}")
        }
        append("]")
        append(",\"quality\":").append(str(quality))
        append(",\"hasFocusPos\":").append(hasFocusPos)
        append(",\"focusPos\":").append(num(focusPos.coerceIn(0.0, 1.0)))
        append("}")
    }

    companion object {
        /** Numero JSON con 2 decimales como mucho, sin depender del idioma del telefono. */
        fun num(v: Double): String {
            if (v.isNaN() || v.isInfinite()) return "0"
            val r = Math.round(v * 100)
            val whole = abs(r) / 100
            val frac = (abs(r) % 100).toInt()
            val sign = if (r < 0) "-" else ""
            return when {
                frac == 0 -> "$sign$whole"
                frac % 10 == 0 -> "$sign$whole.${frac / 10}"
                else -> "$sign$whole.${frac.toString().padStart(2, '0')}"
            }
        }

        fun str(s: String): String = buildString {
            append('"')
            for (c in s) when {
                c == '"' -> append("\\\"")
                c == '\\' -> append("\\\\")
                c.code < 0x20 -> append("\\u").append(c.code.toString(16).padStart(4, '0'))
                else -> append(c)
            }
            append('"')
        }
    }
}
