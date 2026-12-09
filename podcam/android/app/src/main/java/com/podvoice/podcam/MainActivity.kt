package com.podvoice.podcam

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.pm.PackageManager
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.SurfaceTexture
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.view.Gravity
import android.view.Surface
import android.view.TextureView
import android.view.View
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.abs

/**
 * Pantalla unica, horizontal y oscura, con tres estados:
 * Listo (vista previa + ajustes), Esperando al computador y En vivo (vista previa a pantalla completa).
 */
class MainActivity : Activity(), StreamService.Listener {
    private companion object {
        val BG = Color.rgb(0x0D, 0x0E, 0x10)
        val PANEL = Color.rgb(0x16, 0x17, 0x1A)
        val ELEV = Color.rgb(0x1F, 0x21, 0x25)
        val BORDER = Color.rgb(0x2A, 0x2C, 0x31)
        val TEXT = Color.rgb(0xEC, 0xEC, 0xEE)
        val SOFT = Color.rgb(0xC9, 0xCB, 0xD1)
        val MUTED = Color.rgb(0xA0, 0xA3, 0xAB)
        val ACCENT = Color.rgb(0xFF, 0x5A, 0x4F)
        val ACCENT_SOFT = Color.rgb(0xFF, 0x8A, 0x82)
        val GREEN = Color.rgb(0x3D, 0xD6, 0x8C)
        val AMBER = Color.rgb(0xFE, 0xBC, 0x2E)
        val OVERLAY = Color.argb(0xD1, 0x0D, 0x0E, 0x10)
        const val PREVIEW_W = 1280
        const val PREVIEW_H = 720
        const val MATCH = FrameLayout.LayoutParams.MATCH_PARENT
        const val WRAP = FrameLayout.LayoutParams.WRAP_CONTENT
    }

    private val handler = Handler(Looper.getMainLooper())
    private val usbPoll = object : Runnable {
        override fun run() { refreshInfo(); handler.postDelayed(this, 2000) }
    }
    private var service: StreamService? = null
    private var previewSurface: Surface? = null

    // Estado que pinta la interfaz
    private var streaming = false
    private var clients = 0
    private var error: String? = null
    private var dev = DeviceState()
    private var settings = StreamSettings()
    private var picker = false
    private var pendingStart = false
    private var zoomShown: List<Double> = emptyList()

    // Vistas
    private lateinit var preview: TextureView
    private lateinit var dim: View
    private lateinit var side: FrameLayout
    private lateinit var readyPanel: View
    private lateinit var pickerPanel: View
    private lateinit var waitPanel: View
    private lateinit var statusPill: LinearLayout
    private lateinit var statusDot: View
    private lateinit var statusText: TextView
    private lateinit var statusDetail: TextView
    private lateinit var infoPill: TextView
    private lateinit var errorText: TextView
    private lateinit var camBtn: View
    private lateinit var zoomBox: FrameLayout
    private var zoomSeg: Seg? = null
    private lateinit var torchBtn: TextView
    private lateinit var micBtn: TextView
    private lateinit var blackBtn: TextView
    private lateinit var stopLiveBtn: TextView
    private lateinit var resLabel: TextView
    private lateinit var resDetail: TextView
    private lateinit var resBtn: View
    private lateinit var qualitySeg: Seg
    private lateinit var micToggle: ToggleView
    private lateinit var pickerHint: TextView
    private lateinit var pickerList: LinearLayout
    private lateinit var fpsBox: FrameLayout
    private lateinit var usbCard: LinearLayout
    private lateinit var usbIcon: IconView
    private lateinit var usbTitle: TextView
    private lateinit var usbSub: TextView
    private lateinit var usbHint: TextView
    private lateinit var tetherBtn: TextView
    private lateinit var wifiSub: TextView
    private lateinit var blackOverlay: FrameLayout
    private lateinit var blackHint: TextView

    private val conn = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            service = (binder as StreamService.LocalBinder).service.also {
                settings = it.settings
                it.listener = this@MainActivity
                it.setPreviewSurface(previewSurface)
            }
            render()
        }
        override fun onServiceDisconnected(name: ComponentName?) { service = null }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        buildUi()
        render()
        refreshInfo()
        // La vista previa necesita la camara desde el principio: se pide todo una sola vez.
        if (savedInstanceState == null) missingPermissions().let { if (it.isNotEmpty()) requestPermissions(it.toTypedArray(), 1) }
    }

    override fun onStart() {
        super.onStart()
        bindService(Intent(this, StreamService::class.java), conn, Context.BIND_AUTO_CREATE)
    }

    override fun onResume() {
        super.onResume()
        handler.post(usbPoll)  // el estado del cable/anclaje cambia sin avisar: se revisa cada 2 s
    }

    override fun onPause() {
        handler.removeCallbacks(usbPoll)
        super.onPause()
    }

    override fun onStop() {
        setBlack(false)
        service?.listener = null
        service?.setPreviewSurface(null)
        unbindService(conn); service = null
        super.onStop()
    }

    @Deprecated("Deprecated in Java")
    override fun onBackPressed() {
        when {
            blackOverlay.visibility == View.VISIBLE -> setBlack(false)
            picker -> { picker = false; render() }
            else -> @Suppress("DEPRECATION") super.onBackPressed()
        }
    }

    // ---------------- Acciones ----------------

    private fun missingPermissions(): List<String> {
        val needed = mutableListOf(Manifest.permission.CAMERA, Manifest.permission.RECORD_AUDIO)
        if (Build.VERSION.SDK_INT >= 33) needed += Manifest.permission.POST_NOTIFICATIONS
        return needed.filter { checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED }
    }

    private fun granted(p: String) = checkSelfPermission(p) == PackageManager.PERMISSION_GRANTED

    private fun startStream() {
        error = null
        if (!granted(Manifest.permission.CAMERA) || !granted(Manifest.permission.RECORD_AUDIO)) {
            pendingStart = true
            requestPermissions(missingPermissions().toTypedArray(), 1)
            return
        }
        picker = false
        // El servicio debe arrancarse (no solo enlazarse) para seguir vivo en segundo plano.
        startForegroundService(Intent(this, StreamService::class.java))
        service?.startStreaming()
    }

    private fun stopStream() {
        error = null
        service?.stopStreaming()
    }

    override fun onRequestPermissionsResult(code: Int, perms: Array<out String>, results: IntArray) {
        val ok = granted(Manifest.permission.CAMERA) && granted(Manifest.permission.RECORD_AUDIO)
        service?.refresh() // con permiso de camara ya puede abrir la vista previa
        val wanted = pendingStart
        pendingStart = false
        if (wanted && ok) startStream()
        else if (!ok) { error = "Se necesitan permisos de cámara y micrófono."; render() }
    }

    private fun change(s: StreamSettings) {
        settings = s
        service?.updateSettings(s)
        render()
    }

    /** Todos los controles en caliente pasan por el mismo sitio que los comandos del computador. */
    private fun send(c: Command) { service?.command(c) }

    private fun setBlack(on: Boolean) {
        if (on == (blackOverlay.visibility == View.VISIBLE)) return
        blackOverlay.visibility = if (on) View.VISIBLE else View.GONE
        // Brillo al minimo: en pantallas OLED el negro casi no gasta bateria.
        window.attributes = window.attributes.apply {
            screenBrightness = if (on) 0.01f else WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE
        }
        handler.removeCallbacks(hideBlackHint)
        if (on) { blackHint.visibility = View.VISIBLE; handler.postDelayed(hideBlackHint, 3000) }
    }

    private val hideBlackHint = Runnable { blackHint.visibility = View.INVISIBLE }

    // ---------------- Estado -> interfaz ----------------

    override fun onStatus(streaming: Boolean, clients: Int, error: String?) {
        if (streaming && !this.streaming) picker = false
        this.streaming = streaming
        this.clients = clients
        if (error != null) this.error = error
        render()
        refreshInfo()
    }

    override fun onDeviceState(state: DeviceState) {
        dev = state
        service?.let { settings = it.settings }
        render()
    }

    private fun show(v: View, on: Boolean) { v.visibility = if (on) View.VISIBLE else View.GONE }

    private fun render() {
        val live = streaming && clients > 0
        val waiting = streaming && !live
        val ready = !streaming
        if (!live) setBlack(false)

        show(side, !live)
        show(readyPanel, ready && !picker)
        show(pickerPanel, ready && picker)
        show(waitPanel, waiting)
        show(dim, ready && picker)

        // Etiquetas sobre la vista previa
        show(statusPill, streaming)
        statusDot.background = oval(if (live) ACCENT else AMBER)
        statusText.text = if (live) "EN VIVO" else "Esperando al computador"
        statusText.letterSpacing = if (live) 0.05f else 0f
        val detail = when {
            !live -> ""
            dev.paused -> "Video en pausa"
            clients > 1 -> "$clients conectados"
            else -> ""
        }
        statusDetail.text = detail
        show(statusDetail, detail.isNotEmpty())
        show(infoPill, live)
        infoPill.text = buildString {
            append(VideoModes.label(dev.height)).append(" · ").append(dev.fps).append(" fps")
            if (dev.battery >= 0) append(" · ").append(dev.battery).append(" % batería")
        }
        errorText.text = error ?: ""
        show(errorText, error != null)

        // Barra de controles
        show(camBtn, dev.cameras.size > 1)
        if (dev.zooms != zoomShown) {
            zoomShown = dev.zooms
            zoomBox.removeAllViews()
            zoomSeg = Seg(zoomShown.map { VideoModes.zoomLabel(it) }, 20, 46, 40) { i -> send(Command.Zoom(zoomShown[i])) }
                .also { zoomBox.addView(it.view) }
        }
        zoomSeg?.select(zoomShown.indexOfFirst { abs(it - dev.zoom) < 0.05 })
        show(zoomBox, zoomShown.size > 1)
        show(torchBtn, live && dev.hasTorch)
        pillState(torchBtn, dev.torch)
        torchBtn.contentDescription = if (dev.torch) "Linterna encendida" else "Linterna apagada"
        show(micBtn, live)
        micBtn.text = if (dev.mic) "Micrófono: activo" else "Micrófono: silenciado"
        micBtn.setTextColor(if (dev.mic) TEXT else ACCENT_SOFT)
        show(blackBtn, live)
        show(stopLiveBtn, live)

        // Panel Listo
        val back = dev.camera == "back"
        val modes = CameraCaps.modes(this, back)
        val mode = VideoModes.pick(modes, settings.height)
        val fps = if (settings.fps >= 60 && mode.fps60) 60 else 30
        resLabel.text = mode.label
        resDetail.text = "${mode.width} × ${mode.height} · $fps fps"
        resBtn.contentDescription = "Resolución: ${mode.label}, ${mode.width} por ${mode.height}, $fps cuadros por segundo. Cambiar"
        qualitySeg.select(settings.quality.coerceIn(0, 2))
        micToggle.checked = dev.mic
        if (ready && picker) renderPicker(modes, mode, fps, back)
    }

    private fun renderPicker(modes: List<VideoMode>, current: VideoMode, fps: Int, back: Boolean) {
        pickerHint.text = "Las que admite la cámara ${if (back) "trasera" else "frontal"} de este celular"
        pickerList.removeAllViews()
        modes.forEachIndexed { i, m ->
            val on = m.height == current.height
            val row = LinearLayout(this).apply {
                orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL
                setPadding(dp(12), 0, dp(12), 0)
                setBackgroundColor(if (on) BORDER else Color.TRANSPARENT)
                contentDescription = "${m.label}, ${m.width} por ${m.height}" + (if (i == 0) ", máxima" else "") + (if (on) ", elegida" else "")
                setOnClickListener { change(settings.copy(height = m.height)) }
            }
            row.addView(label(m.label, 14f, TEXT, true), LinearLayout.LayoutParams(dp(56), WRAP))
            row.addView(label("${m.width} × ${m.height}", 14f, if (on) SOFT else MUTED), LinearLayout.LayoutParams(0, WRAP, 1f))
            if (i == 0) row.addView(label("MÁXIMA", 11f, GREEN, true))
            if (i > 0) pickerList.addView(View(this).apply { setBackgroundColor(BORDER) }, LinearLayout.LayoutParams(MATCH, dp(1)))
            pickerList.addView(row, LinearLayout.LayoutParams(MATCH, dp(46)))
        }
        // 60 fps solo si la camara y el codificador llegan a 60 en esa resolucion
        val rates = if (current.fps60) listOf(30, 60) else listOf(30)
        fpsBox.removeAllViews()
        val seg = Seg(rates.map { it.toString() }, 8, 52, 44) { i -> change(settings.copy(fps = rates[i])) }
        seg.view.background = round(ELEV, 10, BORDER)
        seg.view.setPadding(dp(3), dp(3), dp(3), dp(3))
        seg.select(rates.indexOf(fps))
        fpsBox.addView(seg.view)
    }

    private fun refreshInfo() {
        val usb = UsbState.read(this)
        val ips = StreamService.localIps().filter { !it.startsWith("10.0.2.") && it !in usb.tetherIps }
        var hint = ""
        when {
            usb.tethering -> {
                usbTitle.text = "Anclaje USB activo"
                usbSub.text = "El computador te encuentra por el cable. Si no aparece, escribe ${usb.tetherIps.first()}"
            }
            usb.cable && usb.adb -> {
                usbTitle.text = "Cable USB conectado"
                usbSub.text = "La forma más estable, ideal para 4K"
            }
            usb.needsTetherHint -> {
                usbTitle.text = "Cable USB conectado"
                usbSub.text = "Falta activar el anclaje USB"
                hint = "Para transmitir por el cable sin activar la depuración USB, activa el Anclaje USB " +
                    "(crea una red por el cable). Ojo: el computador podría usar tus datos móviles para internet."
            }
            else -> {
                usbTitle.text = "Cable USB"
                usbSub.text = "Conéctalo para la forma más estable, ideal para 4K"
            }
        }
        val usable = usb.tethering || (usb.cable && usb.adb)
        val tone = if (usable) GREEN else if (usb.needsTetherHint) AMBER else BORDER
        usbCard.background = round(Color.TRANSPARENT, 12, tone)
        usbIcon.color = if (usable) GREEN else if (usb.needsTetherHint) AMBER else TEXT
        usbHint.text = hint
        show(usbHint, hint.isNotEmpty())
        show(tetherBtn, usb.needsTetherHint)
        wifiSub.text = if (ips.isEmpty()) "Sin red WiFi en este momento" else "Si no aparece, escribe ${ips.joinToString(" o ")}"
    }

    // ---------------- Vista previa ----------------

    /**
     * La camara entrega la imagen girada segun el sensor; con la pantalla en horizontal hay que
     * girarla y escalarla para que llene la vista recortando lo que sobre (como hace Camera2Basic).
     */
    private fun configureTransform(viewW: Int, viewH: Int) {
        if (viewW == 0 || viewH == 0) return
        @Suppress("DEPRECATION")
        val rotation = windowManager.defaultDisplay.rotation
        val matrix = Matrix()
        val viewRect = RectF(0f, 0f, viewW.toFloat(), viewH.toFloat())
        val cx = viewRect.centerX()
        val cy = viewRect.centerY()
        if (rotation == Surface.ROTATION_90 || rotation == Surface.ROTATION_270) {
            val bufferRect = RectF(0f, 0f, PREVIEW_H.toFloat(), PREVIEW_W.toFloat())
            bufferRect.offset(cx - bufferRect.centerX(), cy - bufferRect.centerY())
            matrix.setRectToRect(viewRect, bufferRect, Matrix.ScaleToFit.FILL)
            val scale = maxOf(viewH.toFloat() / PREVIEW_H, viewW.toFloat() / PREVIEW_W)
            matrix.postScale(scale, scale, cx, cy)
            matrix.postRotate(90f * (rotation - 2), cx, cy)
        } else if (rotation == Surface.ROTATION_180) {
            matrix.postRotate(180f, cx, cy)
        }
        preview.setTransform(matrix)
    }

    // ---------------- UI (sin XML) ----------------

    private fun dp(v: Int) = (v * resources.displayMetrics.density + 0.5f).toInt()

    private fun round(color: Int, radius: Int, stroke: Int? = null) = GradientDrawable().apply {
        setColor(color); cornerRadius = dp(radius).toFloat()
        if (stroke != null) setStroke(dp(1), stroke)
    }

    private fun oval(color: Int) = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(color) }

    private fun label(s: String, sp: Float, color: Int, bold: Boolean = false) = TextView(this).apply {
        text = s; textSize = sp; setTextColor(color)
        if (bold) typeface = Typeface.DEFAULT_BOLD
    }

    private fun caption(s: String) = label(s, 11f, MUTED, true).apply { letterSpacing = 0.06f }

    /** Boton redondeado sobre la vista previa. */
    private fun pill(s: String, onClick: () -> Unit) = label(s, 14f, TEXT).apply {
        gravity = Gravity.CENTER
        setPadding(dp(16), 0, dp(16), 0)
        background = round(OVERLAY, 24, BORDER)
        setOnClickListener { onClick() }
    }

    private fun pillState(v: TextView, on: Boolean) {
        v.background = if (on) round(TEXT, 24) else round(OVERLAY, 24, BORDER)
        v.setTextColor(if (on) BG else TEXT)
        v.typeface = if (on) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
    }

    private fun vertical() = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }

    private fun horizontal() = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }

    private fun lp(w: Int, h: Int, weight: Float = 0f, top: Int = 0, left: Int = 0) =
        LinearLayout.LayoutParams(w, h, weight).apply { topMargin = dp(top); leftMargin = dp(left) }

    /** Selector de opciones excluyentes (calidad, fps, zoom). */
    private inner class Seg(labels: List<String>, private val radius: Int, itemW: Int, itemH: Int, onPick: (Int) -> Unit) {
        val view = LinearLayout(this@MainActivity).apply { orientation = LinearLayout.HORIZONTAL }
        private val items = labels.mapIndexed { i, l ->
            label(l, 14f, SOFT).apply {
                gravity = Gravity.CENTER
                setOnClickListener { onPick(i) }
                view.addView(this, LinearLayout.LayoutParams(if (itemW > 0) dp(itemW) else 0, dp(itemH), if (itemW > 0) 0f else 1f))
            }
        }

        fun select(index: Int) {
            items.forEachIndexed { i, t ->
                val on = i == index
                t.background = if (on) round(TEXT, radius) else null
                t.setTextColor(if (on) BG else SOFT)
                t.typeface = if (on) Typeface.DEFAULT_BOLD else Typeface.DEFAULT
                t.isSelected = on
            }
        }
    }

    private fun buildUi() {
        val root = FrameLayout(this).apply { setBackgroundColor(BG) }
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }

        // --- Vista previa y lo que va encima ---
        val previewBox = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }
        preview = TextureView(this).apply { contentDescription = "Vista previa de la cámara" }
        preview.surfaceTextureListener = object : TextureView.SurfaceTextureListener {
            override fun onSurfaceTextureAvailable(st: SurfaceTexture, w: Int, h: Int) {
                st.setDefaultBufferSize(PREVIEW_W, PREVIEW_H)
                configureTransform(w, h)
                previewSurface = Surface(st)
                service?.setPreviewSurface(previewSurface)
            }
            override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, w: Int, h: Int) { configureTransform(w, h) }
            override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                service?.setPreviewSurface(null); previewSurface?.release(); previewSurface = null; return true
            }
            override fun onSurfaceTextureUpdated(st: SurfaceTexture) {}
        }
        previewBox.addView(preview, FrameLayout.LayoutParams(MATCH, MATCH))
        dim = View(this).apply { setBackgroundColor(Color.argb(0x8C, 0, 0, 0)) }
        previewBox.addView(dim, FrameLayout.LayoutParams(MATCH, MATCH))

        statusPill = horizontal().apply { setPadding(dp(12), dp(8), dp(12), dp(8)); background = round(OVERLAY, 8) }
        statusDot = View(this)
        statusText = label("", 13f, TEXT, true)
        statusDetail = label("", 13f, SOFT)
        statusPill.addView(statusDot, lp(dp(8), dp(8)))
        statusPill.addView(statusText, lp(WRAP, WRAP, left = 8))
        statusPill.addView(statusDetail, lp(WRAP, WRAP, left = 8))
        previewBox.addView(statusPill, FrameLayout.LayoutParams(WRAP, WRAP, Gravity.TOP or Gravity.START).apply { setMargins(dp(16), dp(16), 0, 0) })

        infoPill = label("", 13f, TEXT, true).apply { setPadding(dp(12), dp(8), dp(12), dp(8)); background = round(OVERLAY, 8) }
        previewBox.addView(infoPill, FrameLayout.LayoutParams(WRAP, WRAP, Gravity.TOP or Gravity.END).apply { setMargins(0, dp(16), dp(16), 0) })

        errorText = label("", 13f, ACCENT_SOFT).apply {
            setPadding(dp(12), dp(8), dp(12), dp(8)); background = round(OVERLAY, 8)
            setOnClickListener { error = null; render() } // tocar para cerrar el aviso
        }
        previewBox.addView(errorText, FrameLayout.LayoutParams(WRAP, WRAP, Gravity.TOP or Gravity.START).apply { setMargins(dp(16), dp(60), dp(16), 0) })

        val bar = horizontal()
        camBtn = IconView(this, IconView.SWITCH).apply {
            color = TEXT
            setPadding(dp(14), dp(14), dp(14), dp(14))
            background = round(OVERLAY, 24, BORDER)
            contentDescription = "Cambiar entre cámara trasera y frontal"
            setOnClickListener { error = null; send(Command.Camera(dev.camera != "back")) }
        }
        bar.addView(camBtn, lp(dp(48), dp(48)))
        zoomBox = FrameLayout(this).apply {
            setPadding(dp(4), dp(4), dp(4), dp(4)); background = round(OVERLAY, 24, BORDER)
            contentDescription = "Zoom"
        }
        bar.addView(zoomBox, lp(WRAP, WRAP, left = 8))
        torchBtn = pill("Linterna") { send(Command.Torch(!dev.torch)) }
        bar.addView(torchBtn, lp(WRAP, dp(48), left = 8))
        micBtn = pill("Micrófono: activo") { send(Command.Mic(!dev.mic)) }
        bar.addView(micBtn, lp(WRAP, dp(48), left = 8))
        bar.addView(View(this), lp(dp(8), 1, 1f))
        blackBtn = pill("Pantalla negra") { setBlack(true) }
        bar.addView(blackBtn, lp(WRAP, dp(48)))
        stopLiveBtn = label("Detener", 14f, BG, true).apply {
            gravity = Gravity.CENTER; setPadding(dp(22), 0, dp(22), 0); background = round(ACCENT, 24)
            setOnClickListener { stopStream() }
        }
        bar.addView(stopLiveBtn, lp(WRAP, dp(48), left = 8))
        // En pantallas estrechas la barra se puede deslizar en vez de cortarse.
        val barScroll = HorizontalScrollView(this).apply {
            isFillViewport = true; isHorizontalScrollBarEnabled = false
            addView(bar, FrameLayout.LayoutParams(MATCH, WRAP))
        }
        previewBox.addView(barScroll, FrameLayout.LayoutParams(MATCH, WRAP, Gravity.BOTTOM).apply { setMargins(dp(16), 0, dp(16), dp(16)) })
        row.addView(previewBox, LinearLayout.LayoutParams(0, MATCH, 1f))

        // --- Panel lateral ---
        side = FrameLayout(this).apply { setBackgroundColor(PANEL) }
        readyPanel = buildReadyPanel()
        pickerPanel = buildPickerPanel()
        waitPanel = buildWaitPanel()
        listOf(readyPanel, pickerPanel, waitPanel).forEach { side.addView(it, FrameLayout.LayoutParams(MATCH, MATCH)) }
        side.addView(View(this).apply { setBackgroundColor(BORDER) }, FrameLayout.LayoutParams(dp(1), MATCH, Gravity.START))
        row.addView(side, LinearLayout.LayoutParams(dp(312), MATCH))
        root.addView(row, FrameLayout.LayoutParams(MATCH, MATCH))

        // --- Pantalla negra: tapa todo y vuelve al tocar ---
        blackOverlay = FrameLayout(this).apply {
            setBackgroundColor(Color.BLACK); visibility = View.GONE
            isClickable = true
            contentDescription = "Pantalla negra. Toca para volver"
            setOnClickListener { setBlack(false) }
        }
        blackHint = label("Sigues en vivo · toca para volver", 14f, Color.rgb(0x55, 0x58, 0x60))
        blackOverlay.addView(blackHint, FrameLayout.LayoutParams(WRAP, WRAP, Gravity.CENTER))
        root.addView(blackOverlay, FrameLayout.LayoutParams(MATCH, MATCH))
        setContentView(root)
    }

    private fun buildReadyPanel(): View {
        val panel = vertical().apply { setPadding(dp(20), dp(18), dp(20), dp(18)) }
        val head = horizontal()
        head.addView(label("Podcam", 20f, TEXT, true))
        // Version instalada, para saber de un vistazo si la app esta al dia.
        val version = runCatching { packageManager.getPackageInfo(packageName, 0).versionName }.getOrNull().orEmpty()
        head.addView(label(if (version.isEmpty()) "" else "  v$version", 12f, MUTED), lp(0, WRAP, 1f))
        head.addView(label("Listo", 13f, MUTED))
        panel.addView(head)

        val body = vertical()
        body.addView(caption("RESOLUCIÓN"), lp(MATCH, WRAP, top = 14))
        val res = horizontal().apply {
            setPadding(dp(14), 0, dp(14), 0); background = round(ELEV, 10, BORDER)
            setOnClickListener { picker = true; render() }
        }
        resLabel = label("", 14f, TEXT, true)
        resDetail = label("", 14f, SOFT).apply { maxLines = 1 }
        res.addView(resLabel)
        res.addView(resDetail, lp(0, WRAP, 1f, left = 8))
        res.addView(IconView(this, IconView.CHEVRON).apply { color = MUTED }, lp(dp(12), dp(12), left = 8))
        resBtn = res
        body.addView(res, lp(MATCH, dp(50), top = 6))

        body.addView(caption("CALIDAD"), lp(MATCH, WRAP, top = 14))
        qualitySeg = Seg(listOf("Ahorro", "Normal", "Máxima"), 8, 0, 44) { i -> change(settings.copy(quality = i)) }
        qualitySeg.view.background = round(ELEV, 10, BORDER)
        qualitySeg.view.setPadding(dp(3), dp(3), dp(3), dp(3))
        body.addView(qualitySeg.view, lp(MATCH, WRAP, top = 6))

        val mic = horizontal().apply {
            contentDescription = "Micrófono"
            setOnClickListener { send(Command.Mic(!dev.mic)) }
        }
        mic.addView(label("Micrófono", 14f, TEXT), lp(0, WRAP, 1f))
        micToggle = ToggleView(this, ACCENT, BORDER, BG)
        mic.addView(micToggle, lp(dp(52), dp(30)))
        body.addView(mic, lp(MATCH, dp(44), top = 14))

        panel.addView(ScrollView(this).apply { addView(body); isVerticalScrollBarEnabled = false }, lp(MATCH, 0, 1f))
        val start = label("Iniciar", 17f, BG, true).apply {
            gravity = Gravity.CENTER; background = round(ACCENT, 14)
            setOnClickListener { startStream() }
        }
        panel.addView(start, lp(MATCH, dp(52), top = 10))
        return panel
    }

    private fun buildPickerPanel(): View {
        val panel = vertical().apply { setPadding(dp(20), dp(10), dp(20), dp(14)) }
        val head = horizontal()
        head.addView(label("Resolución", 17f, TEXT, true), lp(0, WRAP, 1f))
        head.addView(label("Listo", 14f, ACCENT_SOFT, true).apply {
            gravity = Gravity.CENTER; setPadding(dp(8), 0, dp(4), 0)
            setOnClickListener { picker = false; render() }
        }, lp(WRAP, dp(44)))
        panel.addView(head)
        pickerHint = label("", 12f, MUTED)
        panel.addView(pickerHint)

        pickerList = vertical().apply { background = round(Color.TRANSPARENT, 12, BORDER); clipToOutline = true }
        panel.addView(ScrollView(this).apply { addView(pickerList); isVerticalScrollBarEnabled = false }, lp(MATCH, 0, 1f, top = 10))

        val rate = horizontal()
        rate.addView(label("Cuadros por segundo", 14f, TEXT), lp(0, WRAP, 1f))
        fpsBox = FrameLayout(this)
        rate.addView(fpsBox)
        panel.addView(rate, lp(MATCH, WRAP, top = 10))
        return panel
    }

    private fun card(icon: IconView, title: TextView, sub: TextView) = horizontal().apply {
        setPadding(dp(12), dp(10), dp(12), dp(10))
        addView(icon, lp(dp(20), dp(20)))
        val texts = vertical()
        texts.addView(title)
        texts.addView(sub, lp(MATCH, WRAP, top = 2))
        addView(texts, lp(0, WRAP, 1f, left = 12))
    }

    private fun buildWaitPanel(): View {
        val panel = vertical().apply { setPadding(dp(20), dp(18), dp(20), dp(18)) }
        val body = vertical()
        body.addView(label("Abre Podcam en tu computador", 18f, TEXT, true))
        body.addView(label("Este celular aparecerá solo en la lista. Elige cómo conectarlo:", 13f, MUTED), lp(MATCH, WRAP, top = 8))

        usbIcon = IconView(this, IconView.USB)
        usbTitle = label("Cable USB", 14f, TEXT, true)
        usbSub = label("", 12f, MUTED)
        usbCard = card(usbIcon, usbTitle, usbSub)
        body.addView(usbCard, lp(MATCH, WRAP, top = 12))
        usbHint = label("", 12f, AMBER)
        body.addView(usbHint, lp(MATCH, WRAP, top = 8))
        tetherBtn = label("Activar anclaje USB", 14f, TEXT, true).apply {
            gravity = Gravity.CENTER; background = round(ELEV, 10, BORDER)
            setOnClickListener { UsbState.openTetherSettings(this@MainActivity) }
        }
        body.addView(tetherBtn, lp(MATCH, dp(44), top = 8))

        wifiSub = label("", 12f, MUTED)
        val wifi = card(IconView(this, IconView.WIFI).apply { color = TEXT }, label("WiFi · misma red", 14f, TEXT, true), wifiSub)
        wifi.background = round(Color.TRANSPARENT, 12, BORDER)
        body.addView(wifi, lp(MATCH, WRAP, top = 12))

        panel.addView(ScrollView(this).apply { addView(body); isVerticalScrollBarEnabled = false }, lp(MATCH, 0, 1f))
        val stop = label("Detener", 16f, TEXT, true).apply {
            gravity = Gravity.CENTER; background = round(ELEV, 14, BORDER)
            setOnClickListener { stopStream() }
        }
        panel.addView(stop, lp(MATCH, dp(48), top = 10))
        return panel
    }
}

/** Interruptor (encendido = acento con la bolita a la derecha). */
private class ToggleView(ctx: Context, private val onColor: Int, private val offColor: Int, private val knobColor: Int) : View(ctx) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val rect = RectF()
    var checked = false
        set(v) { if (field != v) { field = v; invalidate() } }

    override fun onDraw(canvas: Canvas) {
        val w = width.toFloat(); val h = height.toFloat()
        rect.set(0f, 0f, w, h)
        paint.color = if (checked) onColor else offColor
        canvas.drawRoundRect(rect, h / 2, h / 2, paint)
        val r = h * 0.4f
        paint.color = if (checked) knobColor else Color.rgb(0xA0, 0xA3, 0xAB)
        canvas.drawCircle(if (checked) w - h / 2 else h / 2, h / 2, r, paint)
    }
}

/** Iconos de trazo dibujados a mano (sin recursos): cambiar camara, flecha, USB y WiFi. */
private class IconView(ctx: Context, private val kind: Int) : View(ctx) {
    companion object {
        const val SWITCH = 0
        const val CHEVRON = 1
        const val USB = 2
        const val WIFI = 3
    }

    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND
    }
    private val path = Path()
    private val box = RectF()
    var color = Color.WHITE
        set(v) { field = v; invalidate() }

    private fun arc(cx: Float, cy: Float, r: Float, start: Float, sweep: Float) {
        box.set(cx - r, cy - r, cx + r, cy + r)
        path.addArc(box, start, sweep)
    }

    override fun onDraw(canvas: Canvas) {
        val w = (width - paddingLeft - paddingRight).toFloat()
        val h = (height - paddingTop - paddingBottom).toFloat()
        if (w <= 0 || h <= 0) return
        // Cada icono se define en una caja de "unit" unidades y se escala a la vista.
        val unit = when (kind) { SWITCH -> 16f; CHEVRON -> 10f; USB -> 20f; else -> 18f }
        path.reset()
        when (kind) {
            SWITCH -> {
                arc(8f, 8f, 5.7f, 195f, 127f)
                arc(8f, 8f, 5.7f, 15f, 127f)
                path.moveTo(12.5f, 2f); path.lineTo(12.5f, 4.5f); path.lineTo(10f, 4.5f)
                path.moveTo(3.5f, 14f); path.lineTo(3.5f, 11.5f); path.lineTo(6f, 11.5f)
                paint.strokeWidth = 1.4f
            }
            CHEVRON -> {
                path.moveTo(2f, 3.5f); path.lineTo(5f, 6.5f); path.lineTo(8f, 3.5f)
                paint.strokeWidth = 1.6f
            }
            USB -> {
                path.moveTo(10f, 2f); path.lineTo(10f, 13f)
                path.moveTo(7f, 5f); path.lineTo(10f, 2f); path.lineTo(13f, 5f)
                path.moveTo(6f, 10f); path.lineTo(6f, 12f)
                arc(10f, 12f, 4f, 180f, -180f)
                path.moveTo(14f, 12f); path.lineTo(14f, 10f)
                path.moveTo(10f, 16f); path.lineTo(10f, 18f)
                paint.strokeWidth = 1.6f
            }
            else -> {
                arc(9f, 14.1f, 10f, 225f, 90f)
                arc(9f, 14.3f, 6.4f, 225f, 90f)
                arc(9f, 14.5f, 2.8f, 225f, 90f)
                paint.strokeWidth = 1.5f
            }
        }
        paint.color = color
        canvas.save()
        canvas.translate(paddingLeft.toFloat(), paddingTop.toFloat())
        canvas.scale(w / unit, h / unit)
        canvas.drawPath(path, paint)
        canvas.restore()
    }
}
