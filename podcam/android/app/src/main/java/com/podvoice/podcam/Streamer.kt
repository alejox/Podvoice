package com.podvoice.podcam

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Rect
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.TotalCaptureResult
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaRecorder
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import android.util.Range
import android.view.Surface

/** Lo que elige el usuario; se guarda entre sesiones. height = 0: aun no eligio (1080p o la mayor que haya). */
data class StreamSettings(
    val facingBack: Boolean = true,
    val height: Int = 0,
    val fps: Int = 30,
    val quality: Int = VideoModes.Q_NORMAL,
    val micEnabled: Boolean = true,
)

/**
 * Camara (Camera2) -> H.264 por hardware y microfono -> AAC; todo hacia [TsMuxer] y [sink].
 * Sin transmitir solo alimenta la vista previa (sin codificador). Los controles (zoom, linterna,
 * microfono, camara, pausa, enfoque, bloqueo, resolucion, calidad) entran siempre por [command], vengan de la app o del computador.
 */
class Streamer(private val ctx: Context) {
    companion object {
        const val TAG = "Podcam"
        const val SAMPLE_RATE = 48000
    }

    /** Lo que esta en marcha: sirve para saber si un cambio obliga a reabrir la camara. */
    private data class Pipeline(val back: Boolean, val encode: Boolean, val width: Int, val height: Int, val fps: Int, val mbps: Int)

    /** Destino de los paquetes TS (el servidor TCP). */
    @Volatile var sink: ((StreamServer.Chunk) -> Unit)? = null
    var onError: (String) -> Unit = {}
    /** Se llama (en el hilo de la camara) cada vez que cambia el estado. */
    var onState: (DeviceState) -> Unit = {}
    /** Se llama (en el hilo de la camara) cuando un comando cambia la resolucion, los fps o la calidad elegidos. */
    var onSettings: (StreamSettings) -> Unit = {}
    @Volatile var state = DeviceState()
        private set

    private val camThread = HandlerThread("podcam-camera").apply { start() }
    private val camHandler = Handler(camThread.looper)
    private val sendLock = Any()
    @Volatile private var mux = TsMuxer(SAMPLE_RATE, 1)

    // --- Solo se tocan en el hilo de la camara (salvo los @Volatile) ---
    private var settings = StreamSettings()
    @Volatile private var broadcasting = false
    private var running: Pipeline? = null
    private var generation = 0
    private var cameraId: String? = null
    private var actualBack = true
    private var capsFor: Boolean? = null
    private var caps = CameraCaps.Controls()
    private var cameras = listOf("back")
    private var modes = listOf(VideoMode(1280, 720))
    private var mode = VideoMode(1280, 720)
    private var fps = 30
    private var mbps = 4
    private var camera: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var sessionTargets: List<Surface> = emptyList()
    @Volatile private var encoder: MediaCodec? = null
    private var encoderSurface: Surface? = null
    private var previewSurface: Surface? = null
    // Controles en caliente
    private var zoom = 1f
    private var torch = false
    private var focusAuto = true
    /** En manual: posicion pedida (0 cerca .. 1 lejos); null = fijado sin posicion (modo AUTO sin disparar). */
    private var manualPos: Double? = null
    /** Ultima posicion real del lente leida de la camara abierta; null si no la informa. */
    private var lensPos: Double? = null
    /** Posicion que viaja en el estado (2 decimales): la real si se conoce; si no, la ultima pedida. */
    private var shownPos = 1.0
    private var focusReportAt = 0L
    /** Numero de la ultima peticion repetitiva: los resultados de peticiones anteriores no cuentan. */
    private var requestSeq = 0
    private var lock = false
    @Volatile private var micEnabled = true
    @Volatile private var paused = false

    @Volatile private var audioRunning = false
    @Volatile private var useRealtimeClock = false
    private var audioThread: Thread? = null

    private val ticker = object : Runnable {
        override fun run() {
            publishState() // la bateria cambia sola
            // En pausa no hay keyframes: PAT/PMT + estado cada segundo para los clientes nuevos.
            if (broadcasting && paused) emit(true) { it.muxKeepAlive() }
            camHandler.postDelayed(this, 1000)
        }
    }

    private val mgr get() = ctx.getSystemService(CameraManager::class.java)

    /** Reloj comun para sincronizar audio con los timestamps de la camara. */
    private fun clockNanos() = if (useRealtimeClock) SystemClock.elapsedRealtimeNanos() else System.nanoTime()

    // ---------------- API (se puede llamar desde cualquier hilo) ----------------

    /** Aplica los ajustes elegidos; reabre la camara solo si hace falta. */
    fun configure(s: StreamSettings) {
        camHandler.post { settings = s; micEnabled = s.micEnabled; sync() }
    }

    /** Empieza o deja de codificar y enviar. Los clientes conectados no se cortan al cambiar ajustes. */
    fun setBroadcasting(on: Boolean) {
        camHandler.post {
            if (broadcasting == on) return@post
            if (on) {
                paused = false
                mux = TsMuxer(SAMPLE_RATE, 1).also { it.state = state.toJson().toByteArray(Charsets.UTF_8) }
            }
            broadcasting = on
            sync()
            if (on) startAudio() else stopAudio()
        }
    }

    fun setPreviewSurface(surface: Surface?) {
        camHandler.post {
            previewSurface = surface
            val before = running
            sync()
            if (running == before && camera != null) createSession()
        }
    }

    /** Vuelve a evaluar si hay que abrir la camara (p. ej. al conceder el permiso). */
    fun refresh() { camHandler.post { sync() } }

    /** Unico punto de entrada de los controles, locales o remotos. */
    fun command(c: Command) {
        camHandler.post {
            when (c) {
                is Command.Camera -> {
                    val wanted = if (c.back) "back" else "front"
                    if (wanted in cameras && settings.facingBack != c.back) {
                        settings = settings.copy(facingBack = c.back)
                        sync()
                    }
                }
                is Command.Zoom -> {
                    zoom = c.factor.toFloat().coerceIn(caps.minZoom, caps.maxZoom)
                    applyControls()
                }
                is Command.Torch -> { torch = c.on && caps.hasTorch; applyControls() }
                is Command.Mic -> { micEnabled = c.on; settings = settings.copy(micEnabled = c.on) }
                is Command.Pause -> {
                    paused = c.on
                    if (!c.on) requestKeyFrame()
                }
                is Command.Focus -> {
                    if (c.auto) manualPos = null
                    // Manual: se fija donde esta ahora (si ya habia una posicion pedida, se conserva).
                    else if ((focusAuto || manualPos == null) && caps.focusPos) manualPos = lensPos
                    focusAuto = c.auto
                    applyControls()
                }
                is Command.FocusPos -> {
                    resolve() // por si aun no se leyo lo que admite esta camara
                    val p = FocusMath.clamp(c.pos)
                    if (caps.focusPos && p != null) {
                        focusAuto = false
                        manualPos = p
                        shownPos = FocusMath.round2(p)
                        applyControls()
                    }
                }
                is Command.Lock -> { lock = c.on; applyControls() }
                is Command.Resolution -> {
                    resolve() // por si aun no se leyeron las opciones de esta camara
                    val m = VideoModes.find(modes, c.width, c.height, c.fps)
                    if (m != null) changeSettings(settings.copy(height = m.height, fps = c.fps))
                }
                is Command.Quality -> changeSettings(settings.copy(quality = c.quality))
            }
            publishState()
        }
    }

    /**
     * Cambio en caliente de resolucion, fps o calidad: se guarda como preferencia y sync() reabre camara y
     * codificador (igual que al cambiar de camara). Los clientes siguen conectados y el codificador nuevo
     * empieza con un keyframe, que sale con PAT/PMT + estado + SPS/PPS nuevos.
     */
    private fun changeSettings(s: StreamSettings) {
        if (s == settings) return
        settings = s
        onSettings(s) // antes que el estado: la interfaz lee los ajustes al recibirlo
        sync()
    }

    fun requestKeyFrame() {
        try { encoder?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) }
        catch (e: IllegalStateException) { }
    }

    fun release() {
        camHandler.post {
            broadcasting = false
            camHandler.removeCallbacks(ticker)
            stopAudio()
            stopVideoInternal()
            running = null
        }
        camThread.quitSafely()
        try { camThread.join(2500) } catch (_: InterruptedException) {}
    }

    // ---------------- Estado ----------------

    private fun emit(key: Boolean, build: (TsMuxer) -> ByteArray) {
        // Muxear y encolar juntos: asi los contadores de continuidad salen en orden.
        synchronized(sendLock) {
            val data = build(mux)
            if (data.isNotEmpty()) sink?.invoke(StreamServer.Chunk(data, key))
        }
    }

    private fun battery(): Int = try {
        val v = ctx.getSystemService(BatteryManager::class.java).getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        if (v in 0..100) v else -1
    } catch (_: Exception) { -1 }

    private fun publishState() {
        val st = DeviceState(
            name = Build.MODEL ?: "Android",
            battery = battery(),
            camera = if (actualBack) "back" else "front",
            cameras = cameras,
            zoom = zoom.toDouble(),
            minZoom = caps.minZoom.toDouble(),
            maxZoom = caps.maxZoom.toDouble(),
            zooms = VideoModes.zoomButtons(caps.minZoom.toDouble(), caps.maxZoom.toDouble()),
            torch = torch,
            hasTorch = caps.hasTorch,
            mic = micEnabled,
            paused = paused,
            focus = if (focusAuto) "auto" else "manual",
            lock = lock,
            width = mode.width, height = mode.height, fps = fps, mbps = mbps,
            resolutions = modes,
            quality = VideoModes.qualityName(settings.quality),
            hasFocusPos = caps.focusPos,
            focusPos = shownPos,
        )
        if (st == state) return
        state = st
        mux.state = st.toJson().toByteArray(Charsets.UTF_8)
        if (broadcasting) emit(false) { it.muxState() }
        onState(st)
    }

    /** Lee lo que admite la camara elegida y resuelve resolucion, fps y bitrate reales. */
    private fun resolve() {
        if (capsFor != settings.facingBack) {
            capsFor = settings.facingBack
            val found = CameraCaps.cameraId(mgr, settings.facingBack)
            cameraId = found?.first
            actualBack = found?.second ?: settings.facingBack
            caps = found?.let { CameraCaps.controls(mgr, it.first) } ?: CameraCaps.Controls()
            cameras = CameraCaps.facings(mgr).ifEmpty { listOf(if (actualBack) "back" else "front") }
            modes = CameraCaps.modes(ctx, settings.facingBack)
            zoom = 1f; torch = false // otra camara: vuelve a 1x y sin linterna
            // El modo de enfoque se conserva; la posicion solo si esta camara deja fijarla.
            lensPos = null
            if (!caps.focusPos) manualPos = null
            manualPos?.let { shownPos = FocusMath.round2(it) }
        }
        mode = VideoModes.pick(modes, settings.height)
        fps = if (settings.fps >= 60 && mode.fps60) 60 else 30
        mbps = VideoModes.mbps(mode.width, mode.height, fps, settings.quality, CameraCaps.maxMbps)
    }

    private fun hasCameraPermission() =
        ctx.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED

    /** Deja la camara como toca: cerrada, solo vista previa, o codificando con los ajustes actuales. */
    private fun sync() {
        resolve()
        val wanted = broadcasting || (previewSurface != null && hasCameraPermission())
        val target = when {
            !wanted -> null
            broadcasting -> Pipeline(settings.facingBack, true, mode.width, mode.height, fps, mbps)
            else -> Pipeline(settings.facingBack, false, 0, 0, 0, 0)
        }
        if (target != running) {
            stopVideoInternal()
            running = target
            if (target != null) startVideoInternal()
        } else applyControls() // p. ej. cambio de fps en la vista previa
        camHandler.removeCallbacks(ticker)
        if (running != null) camHandler.postDelayed(ticker, 1000)
        publishState()
    }

    // ---------------- Video ----------------

    private fun fail(msg: String) {
        stopVideoInternal()
        running = null
        onError(msg)
    }

    @SuppressLint("MissingPermission")
    private fun startVideoInternal() {
        val gen = ++generation
        try {
            val id = cameraId ?: return fail("No se encontró ninguna cámara")
            useRealtimeClock = caps.realtimeClock
            if (running?.encode == true) startEncoder()
            mgr.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(device: CameraDevice) {
                    if (gen != generation) { device.close(); return } // ya se pidio otra cosa
                    camera = device; createSession()
                }
                override fun onDisconnected(device: CameraDevice) {
                    device.close()
                    if (gen == generation) { camera = null; fail("La cámara se desconectó. Otra app puede estar usándola.") }
                }
                override fun onError(device: CameraDevice, error: Int) {
                    device.close()
                    if (gen == generation) { camera = null; fail("Error de cámara ($error). Otra app puede estar usándola.") }
                }
            }, camHandler)
        } catch (e: Exception) {
            Log.e(TAG, "startVideo", e); fail("No se pudo iniciar la cámara: ${e.message}")
        }
    }

    private fun createSession() {
        val cam = camera ?: return
        val gen = generation
        try { session?.close() } catch (_: Exception) {}
        session = null
        val targets = listOfNotNull(encoderSurface, previewSurface)
        if (targets.isEmpty()) return
        try {
            @Suppress("DEPRECATION")
            cam.createCaptureSession(targets, object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(s: CameraCaptureSession) {
                    if (camera != cam || gen != generation) { s.close(); return }
                    session = s
                    sessionTargets = targets
                    applyControls()
                }
                override fun onConfigureFailed(s: CameraCaptureSession) {
                    if (camera != cam || gen != generation) return
                    // Algunos equipos no aceptan preview + encoder a esta resolucion: sigue sin preview.
                    if (previewSurface != null && encoderSurface != null) { previewSurface = null; createSession() }
                    else fail("La cámara no aceptó la configuración")
                }
            }, camHandler)
        } catch (e: Exception) { Log.e(TAG, "session", e); fail("Error de sesión: ${e.message}") }
    }

    private fun fpsRange(): Range<Int>? {
        val all = caps.fpsRanges
        if (all.isEmpty()) return Range(fps, fps)
        return all.filter { it.upper == fps }.maxByOrNull { it.lower }
            ?: all.filter { it.upper >= 30 }.minByOrNull { it.upper }
    }

    /** Sigue la posicion real del lente (tambien en automatico) para reflejarla en el estado. */
    private val captureCallback = object : CameraCaptureSession.CaptureCallback() {
        override fun onCaptureCompleted(s: CameraCaptureSession, request: CaptureRequest, result: TotalCaptureResult) {
            if (s !== session || request.tag != requestSeq || !caps.focusPos) return
            val d = result.get(CaptureResult.LENS_FOCUS_DISTANCE) ?: return
            val pos = FocusMath.position(d, caps.minFocusDistance) ?: return
            lensPos = pos
            val now = SystemClock.elapsedRealtime()
            if (FocusMath.shouldReport(shownPos, pos, now - focusReportAt)) {
                focusReportAt = now
                shownPos = FocusMath.round2(pos)
                publishState()
            }
        }
    }

    /** Reenvia la peticion repetitiva con el zoom, linterna, enfoque y bloqueo actuales. */
    private fun applyControls() {
        val cam = camera ?: return
        val s = session ?: return
        try {
            val req = cam.createCaptureRequest(CameraDevice.TEMPLATE_RECORD)
            sessionTargets.forEach { req.addTarget(it) }
            val mp = manualPos
            if (focusAuto && caps.afContinuous) {
                req.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
            } else if (!focusAuto && mp != null && caps.focusPos) {
                // Enfoque manual por posicion: sin autofoco y el lente a la distancia pedida (dioptrias).
                req.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_OFF)
                req.set(CaptureRequest.LENS_FOCUS_DISTANCE, FocusMath.diopters(mp, caps.minFocusDistance))
            } else if (!focusAuto && caps.afAuto) {
                // Modo AUTO sin disparar el enfoque: la lente se queda donde esta.
                req.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_AUTO)
            }
            fpsRange()?.let { req.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, it) }
            val z = zoom.coerceIn(caps.minZoom, caps.maxZoom)
            if (caps.zoomRatio && Build.VERSION.SDK_INT >= 30) {
                req.set(CaptureRequest.CONTROL_ZOOM_RATIO, z)
            } else caps.activeArray?.let { a ->
                val w = (a.width() / maxOf(z, 1f)).toInt()
                val h = (a.height() / maxOf(z, 1f)).toInt()
                val x = (a.width() - w) / 2
                val y = (a.height() - h) / 2
                req.set(CaptureRequest.SCALER_CROP_REGION, Rect(x, y, x + w, y + h))
            }
            if (caps.hasTorch) {
                req.set(CaptureRequest.FLASH_MODE, if (torch) CaptureRequest.FLASH_MODE_TORCH else CaptureRequest.FLASH_MODE_OFF)
            }
            if (caps.aeLock) req.set(CaptureRequest.CONTROL_AE_LOCK, lock)
            if (caps.awbLock) req.set(CaptureRequest.CONTROL_AWB_LOCK, lock)
            req.setTag(++requestSeq)
            s.setRepeatingRequest(req.build(), captureCallback, camHandler)
        } catch (e: Exception) { Log.e(TAG, "repeat", e) }
    }

    private fun startEncoder() {
        val fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, mode.width, mode.height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, mbps * 1_000_000)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            setInteger(MediaFormat.KEY_PRIORITY, 0) // tiempo real
            setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
            setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000) // mantiene el flujo si la escena no cambia
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        try {
            codec.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            encoderSurface = codec.createInputSurface()
            codec.start()
        } catch (e: Exception) { codec.release(); encoderSurface = null; throw e }
        encoder = codec
        Thread({ drainVideo(codec) }, "podcam-venc").start()
    }

    private fun drainVideo(codec: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        var needKey = false
        try {
            while (encoder === codec) {
                val idx = codec.dequeueOutputBuffer(info, 100_000)
                if (idx < 0) continue
                val buf = codec.getOutputBuffer(idx)!!
                val data = ByteArray(info.size)
                buf.position(info.offset); buf.get(data)
                codec.releaseOutputBuffer(idx, false)
                if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) { mux.setVideoConfig(data); continue }
                if (info.size == 0) continue
                val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                // En pausa no sale video; al reanudar se espera al siguiente keyframe.
                if (paused) { needKey = true; continue }
                if (needKey && !key) continue
                needKey = false
                if (encoder !== codec) break // ya hay otro codificador (cambio de resolucion): no mezclar
                emit(key) { it.muxVideo(data, info.presentationTimeUs, key) }
            }
        } catch (e: IllegalStateException) { /* encoder detenido */ }
    }

    private fun stopVideoInternal() {
        generation++
        try { session?.close() } catch (_: Exception) {}
        session = null
        sessionTargets = emptyList()
        requestSeq++ // los resultados que queden en camino ya no cuentan
        lensPos = null
        try { camera?.close() } catch (_: Exception) {}
        camera = null
        val enc = encoder; encoder = null
        try { enc?.stop() } catch (_: Exception) {}
        try { enc?.release() } catch (_: Exception) {}
        encoderSurface?.release(); encoderSurface = null
    }

    // ---------------- Audio ----------------

    private fun stopAudio() {
        audioRunning = false
        try { audioThread?.join(1000) } catch (_: InterruptedException) {}
        audioThread = null
    }

    @SuppressLint("MissingPermission")
    private fun startAudio() {
        if (audioThread != null) return
        audioRunning = true
        audioThread = Thread({
            var rec: AudioRecord? = null
            var codec: MediaCodec? = null
            try {
                val minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
                rec = AudioRecord(MediaRecorder.AudioSource.MIC, SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT, maxOf(minBuf, 8192))
                val fmt = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, SAMPLE_RATE, 1).apply {
                    setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                    setInteger(MediaFormat.KEY_BIT_RATE, 128_000)
                    setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 4096)
                }
                codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
                codec.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                codec.start()
                rec.startRecording()
                val pcm = ByteArray(2048) // 1024 muestras = 1 frame AAC
                val info = MediaCodec.BufferInfo()
                while (audioRunning) {
                    var n = 0
                    while (n < pcm.size && audioRunning) {
                        val r = rec.read(pcm, n, pcm.size - n)
                        if (r < 0) throw IllegalStateException("AudioRecord $r")
                        n += r
                    }
                    val ptsUs = (clockNanos() / 1000) - 1024L * 1_000_000 / SAMPLE_RATE
                    if (!micEnabled) pcm.fill(0) // silenciado = se envia silencio
                    val inIdx = codec.dequeueInputBuffer(10_000)
                    if (inIdx >= 0) {
                        codec.getInputBuffer(inIdx)!!.apply { clear(); put(pcm, 0, n) }
                        codec.queueInputBuffer(inIdx, 0, n, ptsUs, 0)
                    }
                    while (true) {
                        val o = codec.dequeueOutputBuffer(info, 0)
                        if (o < 0) break
                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0 && info.size > 0) {
                            val buf = codec.getOutputBuffer(o)!!
                            val data = ByteArray(info.size)
                            buf.position(info.offset); buf.get(data)
                            val pts = info.presentationTimeUs
                            if (broadcasting) emit(false) { it.muxAudio(data, pts, withPcr = paused) }
                        }
                        codec.releaseOutputBuffer(o, false)
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "audio", e); onError("Micrófono no disponible: ${e.message}")
            } finally {
                try { rec?.stop() } catch (_: Exception) {}
                rec?.release()
                try { codec?.stop() } catch (_: Exception) {}
                codec?.release()
            }
        }, "podcam-audio").apply { start() }
    }
}
