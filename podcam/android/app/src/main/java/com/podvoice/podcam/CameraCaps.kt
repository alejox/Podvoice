package com.podvoice.podcam

import android.content.Context
import android.graphics.Rect
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.util.Log
import android.util.Range
import android.util.Size

/** Lo que este telefono admite de verdad: resoluciones de cada camara, limites del codificador y controles. */
object CameraCaps {
    /** Controles de una camara concreta. */
    class Controls(
        val minZoom: Float = 1f,
        val maxZoom: Float = 1f,
        val zoomRatio: Boolean = false, // CONTROL_ZOOM_RATIO (Android 11+); si no, recorte del sensor
        val activeArray: Rect? = null,
        val hasTorch: Boolean = false,
        val afContinuous: Boolean = false,
        val afAuto: Boolean = false,
        val focusPos: Boolean = false,       // enfoque manual por posicion (AF_MODE_OFF + LENS_FOCUS_DISTANCE)
        val minFocusDistance: Float = 0f,    // dioptrias de lo mas cerca que enfoca; 0 = foco fijo
        val aeLock: Boolean = false,
        val awbLock: Boolean = false,
        val fpsRanges: List<Range<Int>> = emptyList(),
        val realtimeClock: Boolean = false,
    )

    private val FALLBACK = listOf(VideoMode(1280, 720))
    private val modeCache = HashMap<Boolean, List<VideoMode>>()

    /** Limites del codificador H.264 que usa el sistema por defecto. */
    private val avc: MediaCodecInfo.VideoCapabilities? by lazy {
        try {
            MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
                .firstOrNull { it.isEncoder && it.supportedTypes.any { t -> t.equals(MediaFormat.MIMETYPE_VIDEO_AVC, true) } }
                ?.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)?.videoCapabilities
        } catch (e: Exception) { Log.w(Streamer.TAG, "codec caps", e); null }
    }

    /** Bitrate maximo del codificador, en Mbps. */
    val maxMbps: Int by lazy { avc?.bitrateRange?.upper?.let { maxOf(1, it / 1_000_000) } ?: 100 }

    private fun facingBack(mgr: CameraManager, id: String) =
        mgr.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING) == CameraMetadata.LENS_FACING_BACK

    private fun facingFront(mgr: CameraManager, id: String) =
        mgr.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING) == CameraMetadata.LENS_FACING_FRONT

    /** Id de la camara pedida (o la que haya) y si de verdad es la trasera. */
    fun cameraId(mgr: CameraManager, back: Boolean): Pair<String, Boolean>? = try {
        val ids = mgr.cameraIdList
        val id = ids.firstOrNull { if (back) facingBack(mgr, it) else facingFront(mgr, it) } ?: ids.firstOrNull()
        id?.let { Pair(it, !facingFront(mgr, it)) }
    } catch (e: Exception) { Log.w(Streamer.TAG, "cameraId", e); null }

    /** "back" y/o "front", segun las camaras que tenga el telefono. */
    fun facings(mgr: CameraManager): List<String> = try {
        val ids = mgr.cameraIdList
        val out = ArrayList<String>()
        if (ids.any { !facingFront(mgr, it) }) out.add("back")
        if (ids.any { facingFront(mgr, it) }) out.add("front")
        out
    } catch (e: Exception) { emptyList() }

    fun controls(mgr: CameraManager, id: String): Controls = try {
        val c = mgr.getCameraCharacteristics(id)
        var minZoom = 1f
        var maxZoom = c.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f
        var ratio = false
        if (Build.VERSION.SDK_INT >= 30) {
            c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)?.let { minZoom = it.lower; maxZoom = it.upper; ratio = true }
        }
        val af = c.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES) ?: IntArray(0)
        val minFocus = (c.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE) ?: 0f).let { if (it.isFinite() && it > 0f) it else 0f }
        val manualSensor = (c.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES) ?: IntArray(0))
            .contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR)
        val lensKey = try { c.availableCaptureRequestKeys.contains(CaptureRequest.LENS_FOCUS_DISTANCE) } catch (_: Exception) { false }
        // Diagnostico (adb logcat -s Podcam): lo que esta camara le declara a la app sobre el enfoque.
        Log.i(Streamer.TAG, "camara $id: nivel=${c.get(CameraCharacteristics.INFO_SUPPORTED_HARDWARE_LEVEL)} af=${af.joinToString(",")} " +
            "minFocus=${c.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE)} manualSensor=$manualSensor lensKey=$lensKey " +
            "capacidades=${(c.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES) ?: IntArray(0)).joinToString(",")} " +
            "ids=${try { mgr.cameraIdList.joinToString(",") } catch (_: Exception) { "?" }}")
        Controls(
            minZoom = minOf(minZoom, 1f),
            maxZoom = maxOf(maxZoom, 1f),
            zoomRatio = ratio,
            activeArray = c.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE),
            hasTorch = c.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true,
            afContinuous = CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_VIDEO in af,
            afAuto = CameraMetadata.CONTROL_AF_MODE_AUTO in af,
            focusPos = minFocus > 0f && CameraMetadata.CONTROL_AF_MODE_OFF in af && (manualSensor || lensKey),
            minFocusDistance = minFocus,
            aeLock = c.get(CameraCharacteristics.CONTROL_AE_LOCK_AVAILABLE) == true,
            awbLock = c.get(CameraCharacteristics.CONTROL_AWB_LOCK_AVAILABLE) == true,
            fpsRanges = c.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)?.toList().orEmpty(),
            realtimeClock = c.get(CameraCharacteristics.SENSOR_INFO_TIMESTAMP_SOURCE) ==
                CameraMetadata.SENSOR_INFO_TIMESTAMP_SOURCE_REALTIME,
        )
    } catch (e: Exception) { Log.w(Streamer.TAG, "controls", e); Controls() }

    /**
     * Resoluciones 16:9 que la camara entrega al codificador y que el codificador H.264 acepta,
     * de mayor a menor (la primera es la MAXIMA). fps60 solo si camara y codificador llegan a 60.
     */
    @Synchronized
    fun modes(ctx: Context, back: Boolean): List<VideoMode> {
        modeCache[back]?.let { return it }
        return try {
            val mgr = ctx.getSystemService(CameraManager::class.java)
            val id = cameraId(mgr, back)?.first ?: return FALLBACK
            val chars = mgr.getCameraCharacteristics(id)
            val map = chars.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: return FALLBACK
            val sizes = map.getOutputSizes(MediaCodec::class.java)?.toList().orEmpty()
                .ifEmpty { map.getOutputSizes(SurfaceTexture::class.java)?.toList().orEmpty() }
            val wide = sizes.filter { VideoModes.isWide(it.width, it.height) && it.height >= 360 }
                .ifEmpty { sizes.filter { it.width > it.height } }
            val vc = avc
            val usable = wide.filter { vc == null || encodes(vc, it, 30) }.ifEmpty { wide.filter { it.height <= 1080 } }
            val cam60 = chars.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)?.any { it.upper >= 60 } == true
            val out = usable.groupBy { it.height }.map { (_, same) -> same.maxByOrNull { it.width }!! }
                .sortedByDescending { it.height }
                .take(VideoModes.MAX_MODES)
                .map { s ->
                    val frameNs = try { map.getOutputMinFrameDuration(MediaCodec::class.java, s) } catch (_: Exception) { 0L }
                    VideoMode(s.width, s.height, fps60 = cam60 && frameNs in 1..16_700_000L && vc != null && encodes(vc, s, 60))
                }
            if (out.isEmpty()) FALLBACK else out.also { modeCache[back] = it }
        } catch (e: Exception) { Log.w(Streamer.TAG, "modes", e); FALLBACK }
    }

    private fun encodes(vc: MediaCodecInfo.VideoCapabilities, s: Size, fps: Int) = try {
        vc.areSizeAndRateSupported(s.width, s.height, fps.toDouble())
    } catch (_: Exception) { false }
}
