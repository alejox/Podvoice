package com.podvoice.podcam

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.view.Surface
import java.net.Inet4Address
import java.net.NetworkInterface

/** Servicio en primer plano: sigue transmitiendo con la pantalla apagada o con otra app abierta. */
class StreamService : Service() {
    companion object {
        const val PORT = 4747
        private const val CHANNEL = "podcam"
        private const val NOTIF_ID = 1
        const val ACTION_STOP = "com.podvoice.podcam.STOP"

        fun localIps(): List<String> = try {
            NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback }
                .flatMap { it.inetAddresses.toList() }
                .filterIsInstance<Inet4Address>()
                .map { it.hostAddress ?: "" }.filter { it.isNotEmpty() }
        } catch (_: Exception) { emptyList() }
    }

    inner class LocalBinder : Binder() { val service get() = this@StreamService }

    interface Listener {
        fun onStatus(streaming: Boolean, clients: Int, error: String?)
        /** Estado del celular (el mismo que recibe el computador): zoom, linterna, microfono, camara... */
        fun onDeviceState(state: DeviceState)
    }

    private val main = Handler(Looper.getMainLooper())
    private val prefs by lazy { getSharedPreferences("podcam", Context.MODE_PRIVATE) }
    private var server: StreamServer? = null
    private lateinit var streamer: Streamer
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var previewSurface: Surface? = null
    private var nsdListener: NsdManager.RegistrationListener? = null
    var listener: Listener? = null
        set(v) { field = v; notifyStatus(null); v?.onDeviceState(streamer.state) }
    val isStreaming get() = server != null
    val clients get() = server?.clientCount ?: 0
    /** Ajustes elegidos (resolucion, fps, calidad, camara, microfono); se guardan al cambiar. */
    var settings = StreamSettings()
        private set
    val state get() = streamer.state

    override fun onCreate() {
        super.onCreate()
        settings = StreamSettings(
            facingBack = prefs.getBoolean("facingBack", true),
            height = prefs.getInt("height", 0),
            fps = prefs.getInt("fps", 30),
            quality = prefs.getInt("quality", VideoModes.Q_NORMAL),
            micEnabled = prefs.getBoolean("mic", true),
        )
        streamer = Streamer(this).apply {
            onError = { msg -> main.post { notifyStatus(msg) } }
            onState = { st -> main.post { onDeviceState(st) } }
            onSettings = { s -> main.post { onRemoteSettings(s) } }
            configure(settings)
        }
    }

    fun updateSettings(s: StreamSettings) {
        if (s == settings) return
        settings = s
        save()
        streamer.configure(s)
    }

    private fun save() {
        prefs.edit()
            .putBoolean("facingBack", settings.facingBack)
            .putInt("height", settings.height)
            .putInt("fps", settings.fps)
            .putInt("quality", settings.quality)
            .putBoolean("mic", settings.micEnabled)
            .apply()
    }

    /** Controles en caliente: la app y el computador entran por aqui. */
    fun command(c: Command) = streamer.command(c)

    /** Reintenta abrir la vista previa (p. ej. tras conceder el permiso de camara). */
    fun refresh() = streamer.refresh()

    /** Resolucion, fps o calidad cambiados por comando (desde el computador): se guardan como preferencia. */
    private fun onRemoteSettings(s: StreamSettings) {
        val merged = settings.copy(height = s.height, fps = s.fps, quality = s.quality)
        if (merged == settings) return
        settings = merged
        save()
        listener?.onDeviceState(streamer.state) // la app relee los ajustes y repinta el selector y la calidad
    }

    private fun onDeviceState(st: DeviceState) {
        // La camara y el microfono tambien se cambian desde el computador: se recuerdan igual.
        val back = st.camera == "back"
        if (back != settings.facingBack || st.mic != settings.micEnabled) {
            settings = settings.copy(facingBack = back, micEnabled = st.mic)
            save()
        }
        listener?.onDeviceState(st)
    }

    override fun onBind(intent: Intent?): IBinder = LocalBinder()

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) { stopStreaming(); stopSelf() }
        return START_NOT_STICKY
    }

    fun startStreaming() {
        if (server != null) return
        goForeground()
        val srv = StreamServer(PORT,
            onClientsChanged = { n ->
                main.post {
                    // Sin computador no queda quien quite la pausa: se quita sola.
                    if (n == 0 && server != null) streamer.command(Command.Pause(false))
                    updateNotification(n); notifyStatus(null)
                }
            },
            onClientJoined = { streamer.requestKeyFrame() },
            onCommand = { line -> Command.parse(line)?.let { streamer.command(it) } })
        try { srv.start() } catch (e: Exception) {
            notifyStatus("No se pudo abrir el puerto $PORT: ${e.message}"); stopForegroundCompat(); return
        }
        server = srv
        streamer.sink = srv::send
        streamer.setBroadcasting(true)
        acquireLocks()
        advertise()
        notifyStatus(null)
    }

    fun setPreviewSurface(surface: Surface?) {
        previewSurface = surface
        streamer.setPreviewSurface(surface)
    }

    fun stopStreaming() {
        if (server == null) return
        unadvertise()
        streamer.setBroadcasting(false)
        streamer.sink = null
        server?.stop(); server = null
        releaseLocks()
        stopForegroundCompat()
        stopSelf() // sigue vivo mientras la app este enlazada (vista previa)
        notifyStatus(null)
    }

    /** Anuncia el servicio por Bonjour/mDNS (_podcam._tcp) para que Windows y Mac lo encuentren solos. */
    private fun advertise() {
        if (nsdListener != null) return
        val info = NsdServiceInfo().apply {
            serviceName = "Podcam ${Build.MODEL}"
            serviceType = "_podcam._tcp"
            port = PORT
        }
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) {}
            override fun onRegistrationFailed(info: NsdServiceInfo, code: Int) {}
            override fun onServiceUnregistered(info: NsdServiceInfo) {}
            override fun onUnregistrationFailed(info: NsdServiceInfo, code: Int) {}
        }
        try {
            getSystemService(NsdManager::class.java).registerService(info, NsdManager.PROTOCOL_DNS_SD, l)
            nsdListener = l
        } catch (_: Exception) {}
    }

    private fun unadvertise() {
        val l = nsdListener ?: return
        nsdListener = null
        try { getSystemService(NsdManager::class.java).unregisterService(l) } catch (_: Exception) {}
    }

    override fun onDestroy() { stopStreaming(); streamer.release(); super.onDestroy() }

    private fun notifyStatus(err: String?) { listener?.onStatus(isStreaming, clients, err) }

    private fun buildNotification(clients: Int): Notification {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "Transmision", NotificationManager.IMPORTANCE_LOW))
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val stop = PendingIntent.getService(this, 1, Intent(this, StreamService::class.java).setAction(ACTION_STOP), PendingIntent.FLAG_IMMUTABLE)
        val ip = localIps().firstOrNull() ?: "USB"
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.presence_video_online)
            .setContentTitle("Podcam transmitiendo")
            .setContentText("$ip:$PORT · ${if (clients == 1) "1 cliente" else "$clients clientes"}")
            .setContentIntent(open)
            .addAction(Notification.Action.Builder(null, "Detener", stop).build())
            .setOngoing(true)
            .build()
    }

    private fun goForeground() {
        val n = buildNotification(0)
        if (Build.VERSION.SDK_INT >= 30) {
            startForeground(NOTIF_ID, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
        } else startForeground(NOTIF_ID, n)
    }

    private fun updateNotification(clients: Int) {
        if (server == null) return
        getSystemService(NotificationManager::class.java).notify(NOTIF_ID, buildNotification(clients))
    }

    private fun stopForegroundCompat() { stopForeground(STOP_FOREGROUND_REMOVE) }

    @Suppress("DEPRECATION")
    private fun acquireLocks() {
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "podcam:stream").apply { acquire() }
        val mode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
        wifiLock = applicationContext.getSystemService(WifiManager::class.java).createWifiLock(mode, "podcam:wifi").apply { acquire() }
    }

    private fun releaseLocks() {
        wakeLock?.let { if (it.isHeld) it.release() }; wakeLock = null
        wifiLock?.let { if (it.isHeld) it.release() }; wifiLock = null
    }
}
