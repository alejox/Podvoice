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
        ).toJson()
        assertEquals(
            "{\"v\":1,\"name\":\"Pixel \\\"8\\\"\",\"platform\":\"android\",\"battery\":82," +
                "\"camera\":\"back\",\"cameras\":[\"back\",\"front\"]," +
                "\"zoom\":1,\"minZoom\":0.5,\"maxZoom\":8,\"zooms\":[0.5,1,2]," +
                "\"torch\":false,\"hasTorch\":true,\"mic\":true,\"paused\":false," +
                "\"focus\":\"auto\",\"lock\":false," +
                "\"width\":3840,\"height\":2160,\"fps\":30,\"mbps\":30}", json)
        // Es JSON valido y plano salvo las listas: se comprueba con el lector propio quitandolas.
        val flat = json.replace(Regex("\\[[^\\]]*\\]"), "0")
        val map = MiniJson.parseFlat(flat)!!
        assertEquals(20, map.size)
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
    fun badCommandsAreIgnored() {
        val bad = listOf(
            "", "hola", "{", "{}", "[1,2]", "{\"cmd\":\"zoom\"}", "{\"cmd\":\"zoom\",\"value\":\"2\"}",
            "{\"cmd\":\"zoom\",\"value\":-1}", "{\"cmd\":\"zoom\",\"value\":1e999}", "{\"cmd\":\"torch\",\"value\":1}",
            "{\"cmd\":\"camera\",\"value\":\"side\"}", "{\"cmd\":\"reboot\",\"value\":true}",
            "{\"cmd\":\"mic\",\"value\":true} sobra", "{\"cmd\":\"mic\",\"value\":{\"a\":1}}", "{\"cmd\":\"lock\",\"value\":tru",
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
