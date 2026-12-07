package com.podvoice.podcam

/**
 * Posicion del enfoque manual: 0.0 = lo mas cerca posible, 1.0 = lo mas lejos (infinito).
 * Camera2 trabaja en dioptrias (1/metros): 0 = infinito, minFocusDistance = lo mas cerca.
 * Sin dependencias de Android, para poder probarlo en la JVM.
 */
object FocusMath {
    /** Tiempo minimo entre dos reenvios del estado mientras el lente se mueve solo (4 por segundo). */
    const val REPORT_INTERVAL_MS = 250L

    /** Posicion valida 0..1, o null si no es un numero finito. Fuera de rango se recorta. */
    fun clamp(pos: Double): Double? = if (pos.isNaN() || pos.isInfinite()) null else pos.coerceIn(0.0, 1.0)

    /** Posicion 0..1 -> dioptrias para LENS_FOCUS_DISTANCE. */
    fun diopters(pos: Double, minFocusDistance: Float): Float {
        if (minFocusDistance.isNaN() || minFocusDistance <= 0f) return 0f
        val p = clamp(pos) ?: 1.0
        return ((1.0 - p) * minFocusDistance).toFloat().coerceIn(0f, minFocusDistance)
    }

    /** Dioptrias leidas del resultado de captura -> posicion 0..1; null si el dato no sirve. */
    fun position(diopters: Float, minFocusDistance: Float): Double? {
        if (diopters.isNaN() || diopters.isInfinite() || minFocusDistance.isNaN() || minFocusDistance <= 0f) return null
        return (1.0 - diopters.toDouble() / minFocusDistance).coerceIn(0.0, 1.0)
    }

    /** Dos decimales, como viaja en el estado. */
    fun round2(pos: Double): Double = Math.round(pos * 100) / 100.0

    /**
     * Si hay que reenviar el estado por un movimiento del lente: como mucho 4 veces por segundo
     * y solo si la posicion (a 2 decimales) cambio en 0.01 o mas respecto a la enviada.
     */
    fun shouldReport(sent: Double, now: Double, elapsedMs: Long): Boolean =
        elapsedMs >= REPORT_INTERVAL_MS && Math.round(sent * 100) != Math.round(now * 100)
}
