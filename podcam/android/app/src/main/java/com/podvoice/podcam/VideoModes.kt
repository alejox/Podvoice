package com.podvoice.podcam

import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.roundToInt

/** Una resolucion que admiten a la vez la camara y el codificador H.264 de este telefono. */
data class VideoMode(val width: Int, val height: Int, val fps60: Boolean = false) {
    val label get() = VideoModes.label(height)
    /** Cuadros por segundo que se pueden elegir en esta resolucion. */
    val rates get() = if (fps60) listOf(30, 60) else listOf(30)
}

/** Reglas de resolucion, calidad y zoom. Sin dependencias de Android, para probarlas en la JVM. */
object VideoModes {
    const val Q_SAVER = 0
    const val Q_NORMAL = 1
    const val Q_MAX = 2
    const val DEFAULT_HEIGHT = 1080
    /** Tope de opciones del selector (y de "resolutions" en el estado). */
    const val MAX_MODES = 12

    /** Calidad como viaja en el protocolo: "low" (Ahorro), "normal", "high" (Maxima). */
    fun qualityName(quality: Int) = when (quality) { Q_SAVER -> "low"; Q_MAX -> "high"; else -> "normal" }

    fun qualityFromName(name: String): Int? = when (name) { "low" -> Q_SAVER; "normal" -> Q_NORMAL; "high" -> Q_MAX; else -> null }

    /** La opcion exacta ancho x alto @ fps si esta entre las de [modes]; si no, null. */
    fun find(modes: List<VideoMode>, width: Int, height: Int, fps: Int): VideoMode? =
        modes.firstOrNull { it.width == width && it.height == height && fps in it.rates }

    fun label(height: Int) = when (height) {
        4320 -> "8K"
        2160 -> "4K"
        1440 -> "2K"
        else -> "${height}p"
    }

    fun isWide(width: Int, height: Int) = height > 0 && abs(width.toDouble() / height - 16.0 / 9) < 0.03

    /** La resolucion pedida o, si esta camara no la tiene, la mas cercana por debajo. [modes] no vacia. */
    fun pick(modes: List<VideoMode>, height: Int): VideoMode {
        val h = if (height <= 0) DEFAULT_HEIGHT else height
        return modes.filter { it.height <= h }.maxByOrNull { it.height } ?: modes.minByOrNull { it.height }!!
    }

    /**
     * Bitrate relativo a la resolucion: Normal son ~0,12 bits por pixel a 30 fps
     * (4K = 30 Mbps, 1080p = 7 Mbps, 720p = 3 Mbps). Ahorro es la mitad y Maxima un 60 % mas.
     */
    fun mbps(width: Int, height: Int, fps: Int, quality: Int, maxMbps: Int = Int.MAX_VALUE): Int {
        val q = when (quality) { Q_SAVER -> 0.5; Q_MAX -> 1.6; else -> 1.0 }
        val rate = if (fps >= 60) 1.5 else 1.0 // el doble de cuadros no necesita el doble de bits
        val v = width.toDouble() * height * 30 * 0.12 * q * rate / 1_000_000
        return v.roundToInt().coerceIn(1, maxOf(1, maxMbps))
    }

    /** Botones de zoom: el gran angular solo si la camara baja de 1x, y 2x si llega. */
    fun zoomButtons(minZoom: Double, maxZoom: Double): List<Double> {
        val out = ArrayList<Double>()
        if (minZoom < 0.95) out.add(maxOf(0.5, ceil(minZoom * 10 - 1e-6) / 10))
        out.add(1.0)
        if (maxZoom >= 2.0) out.add(2.0)
        return out
    }

    /** 0.5 -> "0,5x", 1 -> "1x" (con el signo de multiplicar). */
    fun zoomLabel(z: Double) = DeviceState.num(z).replace('.', ',') + "×"
}
