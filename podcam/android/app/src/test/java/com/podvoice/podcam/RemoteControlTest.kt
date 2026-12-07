package com.podvoice.podcam

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.Socket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Control remoto: paquetes de estado (PID 0x0120), JSON de estado, comandos y reglas de resolucion. */
class RemoteControlTest {
    private fun pid(p: ByteArray, o: Int) = ((p[o + 1].toInt() and 0x1F) shl 8) or (p[o + 2].toInt() and 0xFF)
    private fun pusi(p: ByteArray, o: Int) = p[o + 1].toInt() and 0x40 != 0
    private fun cc(p: ByteArray, o: Int) = p[o + 3].toInt() and 0x0F

    /** Recompone el JSON como lo haria el computador. */
    private fun reassemble(ts: ByteArray): ByteArray {
        val payload = java.io.ByteArrayOutputStream()
        for (o in ts.indices step 188) if (pid(ts, o) == TsMuxer.STATE_PID) payload.write(ts, o + 4, 184)
        val all = payload.toByteArray()
        assertEquals("PCS1", String(all, 0, 4, Charsets.US_ASCII))
        val len = ((all[4].toInt() and 0xFF) shl 8) or (all[5].toInt() and 0xFF)
        return all.copyOfRange(6, 6 + len)
    }

    @Test
    fun stateFitsInOnePacket() {
        val json = "{\"v\":1,\"name\":\"Pixel 8\",\"battery\":82}".toByteArray(Charsets.UTF_8)
        assertTrue(json.size <= 178)
        val ts = TsMuxer().statePackets(json)
        assertEquals(188, ts.size)
        assertEquals(0x47, ts[0].toInt())
        assertTrue("PUSI en el primer paquete", pusi(ts, 0))
        assertEquals(0x120, pid(ts, 0))
        assertEquals("solo payload", 0x10, ts[3].toInt() and 0xF0)
        assertEquals(0, cc(ts, 0))
        assertArrayEquals(byteArrayOf(0x50, 0x43, 0x53, 0x31), ts.copyOfRange(4, 8))
        assertEquals(json.size, ((ts[8].toInt() and 0xFF) shl 8) or (ts[9].toInt() and 0xFF))
        assertArrayEquals(json, ts.copyOfRange(10, 10 + json.size))
        for (i in 10 + json.size until 188) assertEquals("relleno 0xFF", 0xFF.toByte(), ts[i])
        assertArrayEquals(json, reassemble(ts))
    }

    @Test
    fun stateSpansSeveralPackets() {
        val json = DeviceState(name = "x".repeat(64), cameras = List(40) { "camara-$it" }).toJson().toByteArray(Charsets.UTF_8)
        assertTrue(json.size > 184 * 2)
        val mux = TsMuxer()
        val ts = mux.statePackets(json)
        val count = (json.size + 6 + 183) / 184
        assertEquals(count * 188, ts.size)
        for (k in 0 until count) {
            val o = k * 188
            assertEquals(0x47, ts[o].toInt())
            assertEquals(0x120, pid(ts, o))
            assertEquals(k == 0, pusi(ts, o))
            assertEquals(0x10, ts[o + 3].toInt() and 0xF0)
            assertEquals(k and 0xF, cc(ts, o))
        }
        assertArrayEquals(json, reassemble(ts))
        val used = 6 + json.size - (count - 1) * 184
        for (i in (count - 1) * 188 + 4 + used until ts.size) assertEquals(0xFF.toByte(), ts[i])
        // El contador de continuidad sigue en el mensaje siguiente.
        assertEquals(count and 0xF, cc(mux.statePackets(json), 0))
    }

    @Test
    fun stateExactlyFillsPackets() {
        val json = ByteArray(184 * 2 - 6) { 'a'.code.toByte() }
        val ts = TsMuxer().statePackets(json)
        assertEquals(2 * 188, ts.size)
        assertArrayEquals(json, reassemble(ts))
    }

    @Test
    fun stateTooLargeOrEmptyIsNotSent() {
        assertEquals(0, TsMuxer().statePackets(ByteArray(TsMuxer.MAX_STATE_JSON + 1)).size)
        assertEquals(0, TsMuxer().statePackets(ByteArray(0)).size)
        assertEquals(23 * 188, TsMuxer().statePackets(ByteArray(TsMuxer.MAX_STATE_JSON)).size)
        assertEquals(0, TsMuxer().muxState().size)
    }

    @Test
    fun stateGoesRightAfterPatPmtOnKeyframes() {
        val mux = TsMuxer()
        val json = DeviceState().toJson().toByteArray(Charsets.UTF_8)
        mux.state = json
        val idr = byteArrayOf(0, 0, 0, 1, 0x65, 1, 2, 3)
        val key = mux.muxVideo(idr, 0, true)
        assertEquals(0, key.size % 188)
        assertEquals(0, pid(key, 0))
        assertEquals(TsMuxer.PMT_PID, pid(key, 188))
        // El estado real ocupa mas de un paquete: van seguidos y luego empieza el video.
        val n = (json.size + 6 + 183) / 184
        assertTrue(n >= 2)
        for (k in 0 until n) assertEquals(TsMuxer.STATE_PID, pid(key, 376 + k * 188))
        assertEquals(TsMuxer.VIDEO_PID, pid(key, 376 + n * 188))
        assertArrayEquals(json, reassemble(key))
        val delta = mux.muxVideo(byteArrayOf(0, 0, 0, 1, 0x41, 1), 33_333, false)
        assertTrue((delta.indices step 188).none { pid(delta, it) == TsMuxer.STATE_PID })
        // Al cambiar el estado se envia solo, sin esperar al keyframe.
        val alone = mux.muxState()
        assertEquals(n * 188, alone.size)
        assertTrue(pusi(alone, 0))
        assertEquals(n, cc(alone, 0))
        val keep = mux.muxKeepAlive()
        assertEquals(listOf(0, TsMuxer.PMT_PID) + List(n) { TsMuxer.STATE_PID }, (keep.indices step 188).map { pid(keep, it) })
    }

    @Test
    fun pausedAudioCarriesPcrWithoutPayload() {
        val mux = TsMuxer()
        mux.muxVideo(byteArrayOf(0, 0, 0, 1, 0x65, 1), 0, true)
        val ts = mux.muxAudio(ByteArray(100), 21_333, withPcr = true)
        assertEquals(2 * 188, ts.size)
        assertEquals(TsMuxer.VIDEO_PID, pid(ts, 0))
        assertFalse(pusi(ts, 0))
        assertEquals("solo adaptacion", 0x20, ts[3].toInt() and 0xF0)
        assertEquals(183, ts[4].toInt() and 0xFF)
        assertEquals("flag PCR", 0x10, ts[5].toInt())
        assertEquals(TsMuxer.AUDIO_PID, pid(ts, 188))
        assertEquals(188, mux.muxAudio(ByteArray(100), 42_666).size)
    }

    @Test
    fun stateJsonHasEveryKey() {
        val json = DeviceState(
            name = "Pixel \"8\"", battery = 82, camera = "back", cameras = listOf("back", "front"),
            zoom = 1.0, minZoom = 0.5, maxZoom = 8.0, zooms = listOf(0.5, 1.0, 2.0),
            hasTorch = true, width = 3840, height = 2160, fps = 30, mbps = 30,
            resolutions = listOf(VideoMode(3840, 2160, fps60 = true), VideoMode(1920, 1080, fps60 = true), VideoMode(1280, 720)),
            quality = "high",
        ).toJson()
        assertEquals(
            "{\"v\":1,\"name\":\"Pixel \\\"8\\\"\",\"platform\":\"android\",\"battery\":82," +
                "\"camera\":\"back\",\"cameras\":[\"back\",\"front\"]," +
                "\"zoom\":1,\"minZoom\":0.5,\"maxZoom\":8,\"zooms\":[0.5,1,2]," +
                "\"torch\":false,\"hasTorch\":true,\"mic\":true,\"paused\":false," +
                "\"focus\":\"auto\",\"lock\":false," +
                "\"width\":3840,\"height\":2160,\"fps\":30,\"mbps\":30," +
                "\"resolutions\":[{\"w\":3840,\"h\":2160,\"fps\":[30,60]},{\"w\":1920,\"h\":1080,\"fps\":[30,60]}," +
                "{\"w\":1280,\"h\":720,\"fps\":[30]}],\"quality\":\"high\",\"hasFocusPos\":false,\"focusPos\":1}", json)
        // Es JSON valido y plano salvo las listas: se comprueba con el lector propio quitandolas
        // (dos pasadas: primero las listas de fps y luego la de resoluciones).
        val lists = Regex("\\[[^\\[\\]]*\\]")
        val flat = json.replace(lists, "0").replace(lists, "0")
        val map = MiniJson.parseFlat(flat)!!
        assertEquals(24, map.size)
        assertEquals("high", map["quality"])
        assertEquals(0.0, map["resolutions"])
        // Por defecto las claves nuevas tambien estan.
        assertTrue(DeviceState().toJson().endsWith(",\"resolutions\":[{\"w\":1280,\"h\":720,\"fps\":[30]}],\"quality\":\"normal\",\"hasFocusPos\":false,\"focusPos\":1}"))
        assertEquals("Pixel \"8\"", map["name"])
        assertEquals("1.25", DeviceState.num(1.25))
        assertEquals("0.05", DeviceState.num(0.05))
        assertEquals("0.6", DeviceState.num(0.6000000238418579)) // float -> double
    }

    @Test
    fun commandsAreParsed() {
        assertEquals(Command.Zoom(2.0), Command.parse("{\"cmd\":\"zoom\",\"value\":2}"))
        assertEquals(Command.Zoom(0.5), Command.parse(" { \"value\" : 0.5 , \"cmd\" : \"zoom\" } \r"))
        assertEquals(Command.Camera(true), Command.parse("{\"cmd\":\"camera\",\"value\":\"back\"}"))
        assertEquals(Command.Camera(false), Command.parse("{\"cmd\":\"camera\",\"value\":\"front\"}"))
        assertEquals(Command.Torch(true), Command.parse("{\"cmd\":\"torch\",\"value\":true}"))
        assertEquals(Command.Mic(false), Command.parse("{\"cmd\":\"mic\",\"value\":false}"))
        assertEquals(Command.Pause(true), Command.parse("{\"cmd\":\"pause\",\"value\":true}"))
        assertEquals(Command.Focus(true), Command.parse("{\"cmd\":\"focus\",\"value\":\"auto\"}"))
        assertEquals(Command.Focus(false), Command.parse("{\"cmd\":\"focus\",\"value\":\"manual\"}"))
        assertEquals(Command.Lock(true), Command.parse("{\"cmd\":\"lock\",\"value\":true,\"extra\":null}"))
    }

    @Test
    fun resolutionAndQualityCommandsAreParsed() {
        assertEquals(Command.Resolution(1920, 1080, 30), Command.parse("{\"cmd\":\"resolution\",\"value\":\"1920x1080@30\"}"))
        assertEquals(Command.Resolution(3840, 2160, 60), Command.parse("{\"value\":\"3840x2160@60\",\"cmd\":\"resolution\"}\r"))
        assertEquals(Command.Quality(VideoModes.Q_SAVER), Command.parse("{\"cmd\":\"quality\",\"value\":\"low\"}"))
        assertEquals(Command.Quality(VideoModes.Q_NORMAL), Command.parse("{\"cmd\":\"quality\",\"value\":\"normal\"}"))
        assertEquals(Command.Quality(VideoModes.Q_MAX), Command.parse("{\"cmd\":\"quality\",\"value\":\"high\"}"))
        val bad = listOf(
            "1920x1080", "1920x1080@", "1920X1080@30", "1920x1080@30fps", " 1920x1080@30", "1920 x 1080 @ 30",
            "0x1080@30", "1920x0@30", "1920x1080@0", "-1920x1080@30", "1920x1080@-30", "1920x1080@30.0",
            "999999x1080@30", "1920x1080@1000", "99999999999999999999x1080@30", "x@", "", "1080p",
        )
        for (v in bad) assertNull(v, Command.parse("{\"cmd\":\"resolution\",\"value\":\"$v\"}"))
        assertNull(Command.parse("{\"cmd\":\"resolution\",\"value\":1080}"))
        assertNull(Command.parse("{\"cmd\":\"resolution\",\"value\":true}"))
        assertNull(Command.parse("{\"cmd\":\"resolution\"}"))
        for (v in listOf("\"max\"", "\"LOW\"", "\"\"", "1", "true", "null")) assertNull(v, Command.parse("{\"cmd\":\"quality\",\"value\":$v}"))
    }

    @Test
    fun resolutionMustBeOneOfTheOptions() {
        val modes = listOf(VideoMode(3840, 2160), VideoMode(1920, 1080, fps60 = true), VideoMode(1280, 720))
        assertEquals(listOf(30, 60), modes[1].rates)
        assertEquals(listOf(30), modes[0].rates)
        assertEquals(modes[1], VideoModes.find(modes, 1920, 1080, 60))
        assertEquals(modes[1], VideoModes.find(modes, 1920, 1080, 30))
        assertEquals(modes[0], VideoModes.find(modes, 3840, 2160, 30))
        assertNull("4K no llega a 60", VideoModes.find(modes, 3840, 2160, 60))
        assertNull("fps que no se ofrece", VideoModes.find(modes, 1920, 1080, 24))
        assertNull("ancho distinto", VideoModes.find(modes, 1440, 1080, 30))
        assertNull("no esta en la lista", VideoModes.find(modes, 2560, 1440, 30))
        assertNull(VideoModes.find(emptyList(), 1280, 720, 30))
        // Lo que anuncia el estado es justo lo que se acepta.
        for (m in modes) for (f in m.rates) assertEquals(m, VideoModes.find(modes, m.width, m.height, f))
    }

    @Test
    fun qualityNames() {
        assertEquals(listOf("low", "normal", "high"), listOf(VideoModes.Q_SAVER, VideoModes.Q_NORMAL, VideoModes.Q_MAX).map { VideoModes.qualityName(it) })
        assertEquals("normal", VideoModes.qualityName(7))
        for (q in 0..2) assertEquals(q, VideoModes.qualityFromName(VideoModes.qualityName(q)))
        assertNull(VideoModes.qualityFromName("maxima"))
    }

    @Test
    fun stateWithTwelveResolutionsFits() {
        // Peor caso razonable: nombre largo con caracteres de 3 bytes, 12 resoluciones grandes a 30 y 60.
        val many = List(20) { VideoMode(15360 - it * 16, 8640 - it * 9, fps60 = true) }
        val st = DeviceState(
            name = "\u20ac".repeat(200), battery = 100, cameras = listOf("back", "front"),
            zoom = 12.34, minZoom = 0.55, maxZoom = 123.45, zooms = listOf(0.55, 1.0, 2.0),
            focus = "manual", width = 15360, height = 8640, fps = 60, mbps = 1000,
            resolutions = many, quality = "normal", hasFocusPos = true, focusPos = 0.42,
        )
        val json = st.toJson()
        val bytes = json.toByteArray(Charsets.UTF_8)
        assertTrue("${bytes.size} bytes", bytes.size < TsMuxer.MAX_STATE_JSON)
        assertEquals("como mucho 12 entradas", 12, Regex("\\{\"w\":").findAll(json).count())
        assertTrue(json.contains("{\"w\":15360,\"h\":8640,\"fps\":[30,60]}"))
        assertFalse("la 13 no viaja", json.contains("\"w\":${15360 - 12 * 16},"))
        // Y viaja entero por el PID de estado.
        assertArrayEquals(bytes, reassemble(TsMuxer().statePackets(bytes)))
    }

    @Test
    fun focusPosCommandIsParsed() {
        fun p(v: String) = Command.parse("{\"cmd\":\"focusPos\",\"value\":$v}")
        assertEquals(Command.FocusPos(0.42), p("0.42"))
        assertEquals(Command.FocusPos(0.0), p("0"))
        assertEquals(Command.FocusPos(1.0), p("1"))
        assertEquals(Command.FocusPos(0.5), Command.parse(" { \"value\" : 5e-1 , \"cmd\" : \"focusPos\" } \r"))
        // Fuera de rango se recorta.
        assertEquals(Command.FocusPos(1.0), p("1.5"))
        assertEquals(Command.FocusPos(1.0), p("1e300"))
        assertEquals(Command.FocusPos(0.0), p("-0.2"))
        assertEquals(Command.FocusPos(0.0), p("-1e300"))
        // Lo que no es un numero finito se ignora.
        for (v in listOf("NaN", "nan", "Infinity", "-Infinity", "1e999", "-1e999", "\"0.5\"", "true", "null", "\"\"", "[0.5]", "{}", "0,5", ""))
            assertNull(v, p(v))
        assertNull(Command.parse("{\"cmd\":\"focusPos\"}"))
        assertNull("el nombre distingue mayusculas", Command.parse("{\"cmd\":\"focuspos\",\"value\":0.5}"))
        // El comando de modo no cambia.
        assertEquals(Command.Focus(true), Command.parse("{\"cmd\":\"focus\",\"value\":\"auto\"}"))
        assertEquals(Command.Focus(false), Command.parse("{\"cmd\":\"focus\",\"value\":\"manual\"}"))
        assertNull(FocusMath.clamp(Double.NaN))
        assertNull(FocusMath.clamp(Double.POSITIVE_INFINITY))
        assertNull(FocusMath.clamp(Double.NEGATIVE_INFINITY))
    }

    @Test
    fun focusPosInState() {
        val json = DeviceState(focus = "manual", hasFocusPos = true, focusPos = 0.42).toJson()
        assertTrue(json, json.endsWith(",\"quality\":\"normal\",\"hasFocusPos\":true,\"focusPos\":0.42}"))
        assertTrue(json.contains("\"focus\":\"manual\""))
        fun pos(v: Double) = DeviceState(focusPos = v).toJson().substringAfter("\"focusPos\":").removeSuffix("}")
        assertEquals("0", pos(0.0))
        assertEquals("1", pos(1.0))
        assertEquals("0.5", pos(0.5))
        assertEquals("0.42", pos(0.4249))   // 2 decimales
        assertEquals("0.43", pos(0.425001))
        assertEquals("1", pos(7.0))         // nunca sale del rango
        assertEquals("0", pos(-3.0))
        assertEquals("0", pos(Double.NaN))  // ni rompe el JSON
        val lists = Regex("\\[[^\\[\\]]*\\]")
        val map = MiniJson.parseFlat(json.replace(lists, "0").replace(lists, "0"))!!
        assertEquals(true, map["hasFocusPos"])
        assertEquals(0.42, map["focusPos"])
    }

    @Test
    fun focusPositionAndDiopters() {
        val min = 10f // enfoca hasta 10 cm
        assertEquals(0f, FocusMath.diopters(1.0, min), 0f)      // lejos = infinito
        assertEquals(10f, FocusMath.diopters(0.0, min), 0f)     // cerca = distancia minima
        assertEquals(5.8f, FocusMath.diopters(0.42, min), 1e-5f)
        assertEquals(0f, FocusMath.diopters(2.0, min), 0f)
        assertEquals(10f, FocusMath.diopters(-1.0, min), 0f)
        assertEquals(0f, FocusMath.diopters(Double.NaN, min), 0f)
        assertEquals(0f, FocusMath.diopters(0.3, 0f), 0f)       // foco fijo
        assertEquals(0f, FocusMath.diopters(0.3, Float.NaN), 0f)
        assertEquals(1.0, FocusMath.position(0f, min)!!, 0.0)
        assertEquals(0.0, FocusMath.position(10f, min)!!, 0.0)
        assertEquals(0.42, FocusMath.position(5.8f, min)!!, 1e-6)
        assertEquals(0.0, FocusMath.position(12f, min)!!, 0.0)  // algunos lentes pasan del minimo
        assertEquals(1.0, FocusMath.position(-0.5f, min)!!, 0.0)
        assertNull(FocusMath.position(Float.NaN, min))
        assertNull(FocusMath.position(Float.POSITIVE_INFINITY, min))
        assertNull(FocusMath.position(1f, 0f))
        assertNull(FocusMath.position(1f, Float.NaN))
        // Ida y vuelta en todo el recorrido del deslizador.
        for (m in listOf(3.5f, 10f, 14.285714f)) for (i in 0..100) {
            val p = i / 100.0
            val d = FocusMath.diopters(p, m)
            assertTrue(d in 0f..m)
            assertEquals(p, FocusMath.position(d, m)!!, 1e-6)
            assertEquals(p, FocusMath.round2(FocusMath.position(d, m)!!), 0.0)
        }
    }

    @Test
    fun focusReportsAreLimited() {
        assertEquals(0.42, FocusMath.round2(0.4249), 0.0)
        assertEquals(0.43, FocusMath.round2(0.4251), 0.0)
        // Como mucho 4 por segundo.
        assertFalse(FocusMath.shouldReport(0.40, 0.80, 0))
        assertFalse(FocusMath.shouldReport(0.40, 0.80, 249))
        assertTrue(FocusMath.shouldReport(0.40, 0.80, 250))
        assertTrue(FocusMath.shouldReport(0.40, 0.80, 60_000))
        // Y solo si cambio en 0.01 o mas (a 2 decimales).
        assertFalse(FocusMath.shouldReport(0.40, 0.40, 1000))
        assertFalse(FocusMath.shouldReport(0.40, 0.404, 1000))
        assertTrue(FocusMath.shouldReport(0.40, 0.41, 1000))
        assertTrue(FocusMath.shouldReport(0.40, 0.39, 1000))
        // Un lente que se mueve durante 1 s a 30 resultados por segundo: 4 envios como mucho.
        var sent = 0.0; var at = 0L; var count = 0
        for (i in 1..30) {
            val now = 1000L + i * 33
            val pos = i / 30.0
            if (FocusMath.shouldReport(sent, pos, now - at)) { sent = FocusMath.round2(pos); at = now; count++ }
        }
        assertTrue("$count", count in 1..4)
    }

    @Test
    fun badCommandsAreIgnored() {
        val bad = listOf(
            "", "hola", "{", "{}", "[1,2]", "{\"cmd\":\"zoom\"}", "{\"cmd\":\"zoom\",\"value\":\"2\"}",
            "{\"cmd\":\"zoom\",\"value\":-1}", "{\"cmd\":\"zoom\",\"value\":1e999}", "{\"cmd\":\"torch\",\"value\":1}",
            "{\"cmd\":\"camera\",\"value\":\"side\"}", "{\"cmd\":\"reboot\",\"value\":true}",
            "{\"cmd\":\"mic\",\"value\":true} sobra", "{\"cmd\":\"mic\",\"value\":{\"a\":1}}", "{\"cmd\":\"lock\",\"value\":tru",
            "{\"cmd\":\"resolution\",\"value\":\"grande\"}", "{\"cmd\":\"quality\",\"value\":2}",
            "{\"cmd\":\"focusPos\",\"value\":\"cerca\"}", "{\"cmd\":\"focusPos\",\"value\":1e999}", "{\"cmd\":\"focus\",\"value\":0.5}",
        )
        for (line in bad) assertNull(line, Command.parse(line))
    }

    @Test
    fun serverReadsCommandLinesFromClients() {
        val lines = LinkedBlockingQueue<String>()
        val server = StreamServer(0, onCommand = { lines.add(it); if (it == "boom") throw IllegalStateException("x") })
        server.start()
        try {
            Socket("127.0.0.1", server.localPort).use { s ->
                val out = s.getOutputStream()
                out.write("{\"cmd\":\"zoom\",\"value\":2}\nboom\n".toByteArray())
                out.write(ByteArray(3000) { 'x'.code.toByte() }) // linea demasiado larga: se descarta entera
                out.write("\n\n{\"cmd\":\"to".toByteArray()); out.flush()
                out.write("rch\",\"value\":true}\n".toByteArray()); out.flush()
                assertEquals("{\"cmd\":\"zoom\",\"value\":2}", lines.poll(5, TimeUnit.SECONDS))
                assertEquals("boom", lines.poll(5, TimeUnit.SECONDS))
                assertEquals("{\"cmd\":\"torch\",\"value\":true}", lines.poll(5, TimeUnit.SECONDS))
                // El cliente sigue conectado y recibiendo tras lineas invalidas.
                server.send(StreamServer.Chunk(ByteArray(188) { 0x47 }, true))
                s.soTimeout = 5000
                assertEquals(0x47, s.getInputStream().read())
                assertEquals(1, server.clientCount)
            }
        } finally { server.stop() }
    }

    @Test
    fun resolutionLabelsAndPick() {
        assertEquals(listOf("4K", "2K", "1080p", "720p", "480p", "8K"), listOf(2160, 1440, 1080, 720, 480, 4320).map { VideoModes.label(it) })
        assertTrue(VideoModes.isWide(1920, 1080) && VideoModes.isWide(854, 480) && VideoModes.isWide(864, 480))
        assertFalse(VideoModes.isWide(1440, 1080))
        val modes = listOf(VideoMode(3840, 2160), VideoMode(1920, 1080, fps60 = true), VideoMode(1280, 720))
        assertEquals(1080, VideoModes.pick(modes, 0).height)      // sin elegir: 1080p
        assertEquals(2160, VideoModes.pick(modes, 2160).height)
        assertEquals(1080, VideoModes.pick(modes, 1440).height)   // la otra camara no tiene 2K
        assertEquals(720, VideoModes.pick(modes, 480).height)
    }

    @Test
    fun qualityIsRelativeToResolution() {
        assertEquals(30, VideoModes.mbps(3840, 2160, 30, VideoModes.Q_NORMAL))
        assertEquals(15, VideoModes.mbps(3840, 2160, 30, VideoModes.Q_SAVER))
        assertEquals(48, VideoModes.mbps(3840, 2160, 30, VideoModes.Q_MAX))
        assertEquals(7, VideoModes.mbps(1920, 1080, 30, VideoModes.Q_NORMAL))
        assertEquals(12, VideoModes.mbps(1920, 1080, 30, VideoModes.Q_MAX))
        assertEquals(11, VideoModes.mbps(1920, 1080, 60, VideoModes.Q_NORMAL))
        assertEquals(3, VideoModes.mbps(1280, 720, 30, VideoModes.Q_NORMAL))
        assertEquals(1, VideoModes.mbps(640, 360, 30, VideoModes.Q_SAVER))
        assertEquals(20, VideoModes.mbps(3840, 2160, 30, VideoModes.Q_MAX, maxMbps = 20))
    }

    @Test
    fun zoomButtons() {
        assertEquals(listOf(0.5, 1.0, 2.0), VideoModes.zoomButtons(0.5, 8.0))
        assertEquals(listOf(0.6, 1.0, 2.0), VideoModes.zoomButtons(0.6000000238418579, 10.0))
        assertEquals(listOf(1.0, 2.0), VideoModes.zoomButtons(1.0, 4.0))
        assertEquals(listOf(1.0), VideoModes.zoomButtons(1.0, 1.0))
        assertEquals("0,5×", VideoModes.zoomLabel(0.5))
        assertEquals("1×", VideoModes.zoomLabel(1.0))
    }
}
