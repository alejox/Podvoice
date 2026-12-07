package com.podvoice.podcam

/**
 * Comandos del control remoto: el computador los escribe como lineas JSON en el mismo socket,
 * p. ej. {"cmd":"zoom","value":2}. Los controles de la propia app usan estos mismos comandos.
 */
sealed class Command {
    data class Camera(val back: Boolean) : Command()
    data class Zoom(val factor: Double) : Command()
    data class Torch(val on: Boolean) : Command()
    data class Mic(val on: Boolean) : Command()
    data class Pause(val on: Boolean) : Command()
    data class Focus(val auto: Boolean) : Command()
    data class Lock(val on: Boolean) : Command()
    /** Pasa a enfoque manual y mueve el lente: 0 = cerca, 1 = lejos (infinito). Siempre entre 0 y 1. */
    data class FocusPos(val pos: Double) : Command()
    /** Resolucion y fps exactos; solo se aplica si la camara actual ofrece esa combinacion. */
    data class Resolution(val width: Int, val height: Int, val fps: Int) : Command()
    /** [quality] es VideoModes.Q_SAVER, Q_NORMAL o Q_MAX. */
    data class Quality(val quality: Int) : Command()

    companion object {
        private val RESOLUTION = Regex("([1-9][0-9]{1,4})x([1-9][0-9]{1,4})@([1-9][0-9]{0,2})")

        /** Devuelve null si la linea no es valida o el comando no se conoce (se ignora sin mas). */
        fun parse(line: String): Command? {
            val m = MiniJson.parseFlat(line.trim()) ?: return null
            val v = m["value"]
            return when (m["cmd"]) {
                "camera" -> when (v) { "back" -> Camera(true); "front" -> Camera(false); else -> null }
                "zoom" -> (v as? Double)?.takeIf { it.isFinite() && it > 0 }?.let { Zoom(it) }
                "torch" -> (v as? Boolean)?.let { Torch(it) }
                "mic" -> (v as? Boolean)?.let { Mic(it) }
                "pause" -> (v as? Boolean)?.let { Pause(it) }
                "focus" -> when (v) { "auto" -> Focus(true); "manual" -> Focus(false); else -> null }
                "lock" -> (v as? Boolean)?.let { Lock(it) }
                "focusPos" -> (v as? Double)?.let { FocusMath.clamp(it) }?.let { FocusPos(it) }
                "resolution" -> (v as? String)?.let { RESOLUTION.matchEntire(it) }?.let { r ->
                    Resolution(r.groupValues[1].toInt(), r.groupValues[2].toInt(), r.groupValues[3].toInt())
                }
                "quality" -> (v as? String)?.let { VideoModes.qualityFromName(it) }?.let { Quality(it) }
                else -> null
            }
        }
    }
}

/** Lector JSON minimo (org.json no existe en las pruebas de la JVM): solo objetos planos. */
object MiniJson {
    /** Objeto plano -> mapa con String, Double, Boolean o null. Devuelve null si no es valido. */
    fun parseFlat(s: String): Map<String, Any?>? = try { Parser(s).obj() } catch (_: Exception) { null }

    private class Parser(val s: String) {
        var i = 0

        fun ws() { while (i < s.length && s[i].isWhitespace()) i++ }

        fun expect(c: Char) { if (s[i] != c) throw IllegalArgumentException("se esperaba $c"); i++ }

        fun obj(): Map<String, Any?> {
            val map = HashMap<String, Any?>()
            ws(); expect('{'); ws()
            if (s[i] == '}') i++ else while (true) {
                ws(); val k = str(); ws(); expect(':')
                map[k] = value(); ws()
                if (s[i] == ',') { i++; continue }
                expect('}'); break
            }
            ws()
            if (i != s.length) throw IllegalArgumentException("sobra texto")
            return map
        }

        fun str(): String {
            expect('"')
            val sb = StringBuilder()
            while (true) {
                val c = s[i++]
                if (c == '"') break
                if (c != '\\') { sb.append(c); continue }
                when (val e = s[i++]) {
                    '"', '\\', '/' -> sb.append(e)
                    'n' -> sb.append('\n'); 't' -> sb.append('\t'); 'r' -> sb.append('\r')
                    'b' -> sb.append('\b'); 'f' -> sb.append('\u000C')
                    'u' -> { sb.append(s.substring(i, i + 4).toInt(16).toChar()); i += 4 }
                    else -> throw IllegalArgumentException("escape")
                }
            }
            return sb.toString()
        }

        fun value(): Any? {
            ws()
            return when {
                s[i] == '"' -> str()
                s.startsWith("true", i) -> { i += 4; true }
                s.startsWith("false", i) -> { i += 5; false }
                s.startsWith("null", i) -> { i += 4; null }
                else -> {
                    val start = i
                    while (i < s.length && s[i] in "+-0123456789.eE") i++
                    s.substring(start, i).toDouble()
                }
            }
        }
    }
}
