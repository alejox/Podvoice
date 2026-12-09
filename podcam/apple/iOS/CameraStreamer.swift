import AVFoundation
import Foundation
import PodcamKit
import UIKit

/// Resolucion 16:9 que admite la camara seleccionada (sale de AVCaptureDevice.formats).
struct VideoOption: Identifiable, Equatable {
    let width: Int
    let height: Int
    /// 30 siempre; 60 solo si algun formato de esta resolucion lo admite.
    let fpsChoices: [Int]
    var id: Int { height }
    var label: String {
        switch height {
        case 4320: return "8K"
        case 2160: return "4K"
        case 1440: return "2K"
        default: return "\(height)p"
        }
    }
    var sizeText: String { "\(width) × \(height)" }
}

/// Calidad = bitrate relativo a la resolucion elegida.
enum StreamQuality: Int, CaseIterable, Identifiable {
    case ahorro = 0, normal = 1, maxima = 2
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .ahorro: return "Ahorro"
        case .normal: return "Normal"
        case .maxima: return "Máxima"
        }
    }
    /// Nombre en el protocolo (estado y comando "quality").
    var wire: String {
        switch self {
        case .ahorro: return "low"
        case .normal: return "normal"
        case .maxima: return "high"
        }
    }
    init?(wire: String) {
        switch wire {
        case "low": self = .ahorro
        case "normal": self = .normal
        case "high": self = .maxima
        default: return nil
        }
    }
    private var bitsPerPixel: Double {
        switch self {
        case .ahorro: return 0.07
        case .normal: return 0.13
        case .maxima: return 0.20
        }
    }
    /// Mbps para esa resolucion (p. ej. 4K: 17 / 32 / 50; 1080p: 4 / 8 / 12). A 60 fps, un 50 % mas.
    func mbps(width: Int, height: Int, fps: Int) -> Int {
        let rate = Double(width * height) * 30 * bitsPerPixel * (fps > 30 ? 1.5 : 1) / 1_000_000
        return Swift.min(Swift.max(Int(rate.rounded()), 2), 60)
    }
}

/// Camara + microfono -> H.264/AAC -> MPEG-TS -> clientes TCP (mismo protocolo que la app Android).
/// Todo el estado publicado se toca en el hilo principal; la sesion de captura, en sessionQueue.
final class CameraStreamer: NSObject, ObservableObject,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    @Published private(set) var isStreaming = false
    @Published private(set) var clients = 0
    @Published private(set) var viaUSB = false
    @Published private(set) var errorMessage: String?
    /// Aviso mientras iOS tiene la camara interrumpida.
    @Published private(set) var notice: String?
    /// Cambia cada vez que se reconfigura la sesion (la vista previa vuelve a fijar su orientacion).
    @Published private(set) var revision = 0

    // Estado que tambien se envia al computador (PhoneState).
    @Published private(set) var camera = "back"
    @Published private(set) var cameras = [String]()
    @Published private(set) var zoom = 1.0
    @Published private(set) var minZoom = 1.0
    @Published private(set) var maxZoom = 1.0
    @Published private(set) var zooms: [Double] = [1]
    @Published private(set) var torch = false
    @Published private(set) var hasTorch = false
    @Published private(set) var mic = true
    @Published private(set) var paused = false
    @Published private(set) var focusManual = false
    @Published private(set) var exposureLocked = false
    /// La camara actual admite fijar la posicion del lente.
    @Published private(set) var hasFocusPos = false
    /// Posicion del lente (0 = cerca, 1 = lejos), a 2 decimales. Sin @Published a proposito: cambia
    /// varias veces por segundo mientras el autofoco se mueve y ninguna vista la muestra.
    private(set) var focusPos = 0.0
    @Published private(set) var battery = -1
    /// Enchufado (cargando o lleno): lo mas parecido a "cable conectado" que ofrece iOS.
    @Published private(set) var charging = false

    // Video: lo que admite la camara seleccionada y lo elegido.
    @Published private(set) var options = [VideoOption]()
    @Published private(set) var option: VideoOption?
    @Published private(set) var fps = 30
    @Published private(set) var quality = StreamQuality.normal

    var mbps: Int {
        guard let o = option else { return 0 }
        return quality.mbps(width: o.width, height: o.height, fps: fps)
    }

    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "podcam.session")
    private let videoQueue = DispatchQueue(label: "podcam.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "podcam.audio")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private let mux = TSMuxer()
    private let server = StreamServer()
    private let videoEncoder = VideoEncoder()
    private let audioEncoder = AudioEncoder()

    /// Una camara fisica o virtual con lo necesario para traducir el zoom mostrado al de AVFoundation.
    private struct Lens {
        let device: AVCaptureDevice
        /// Factor de AVFoundation que corresponde a 1x en pantalla (2 si el dispositivo virtual empieza en el ultra gran angular).
        let wideFactor: CGFloat
        /// Factor mostrado del teleobjetivo, si lo hay.
        let tele: Double?
        let options: [VideoOption]
    }

    private struct Config {
        let device: AVCaptureDevice
        let format: AVCaptureDevice.Format?
        let fps: Int
        let zoomFactor: CGFloat
        let torch: Bool
        let focusManual: Bool
        /// Posicion pedida para el enfoque manual (nil = fijarlo donde este).
        let lens: Float?
        let locked: Bool
        let bitrate: Int
        let encode: Bool
    }

    /// Lo que debe usar el codificador de video; cada cambio de `serial` obliga a recrearlo.
    private struct EncoderTarget {
        var on = false
        var fps = 30
        var bitrate = 8_000_000
        var serial = 0
    }

    // Hilo principal.
    private var lenses = [String: Lens]()
    /// Camara fisica (gran angular) para el enfoque manual por posicion. La trasera normal es un dispositivo
    /// virtual (varios lentes en uno, para tener 0,5x) y esos no dejan mover el lente a mano.
    private var manualLenses = [String: Lens]()
    /// Se esta usando la camara fisica de `manualLenses` (enfoque manual con deslizador).
    private var useManualLens = false
    private var activeLens: Lens? {
        if useManualLens, let l = manualLenses[camera] { return l }
        return lenses[camera]
    }
    private var format: AVCaptureDevice.Format?
    private var wantHeight = 1080
    private var wantFps = 30
    private var prepared = false
    private var cameraAllowed = false
    /// Ultima posicion pedida con `focusPos` mientras el enfoque siga en manual (nil = fijado donde estaba).
    private var wantLens: Double?
    /// Hasta este instante (reloj de systemUptime) el estado informa la posicion pedida y no la leida:
    /// el lente tarda unas decimas en llegar y el deslizador del computador no debe ir hacia atras.
    private var focusHoldUntil = 0.0
    /// Hay un cambio de focusPos guardado que aun no se envio por el limite de 4 por segundo.
    private var focusUnsent = false
    private var focusTimer: Timer?

    // Solo en sessionQueue.
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var outputsAdded = false

    // Compartido con los hilos de captura y codificacion.
    private let flagLock = NSLock()
    private var live = false
    private var videoPaused = false
    private var snapshot = PhoneState()
    /// Ultimo estado enviado de inmediato (sirve para limitar los reenvios por focusPos) y cuando.
    private var sent = PhoneState()
    private var focusSentAt = 0.0
    /// Posicion de lente pendiente de aplicar y si ya hay un trabajo encolado para aplicarla.
    private var pendingLens: Float?
    private var lensJobQueued = false
    private var target = EncoderTarget()
    // Solo en videoQueue: con que se creo el codificador actual.
    private var encSerial = -1
    private var encWidth = 0
    private var encHeight = 0
    /// Serializa "mux + envio" para que los contadores de continuidad salgan en orden.
    private let outLock = NSLock()

    override init() {
        super.init()
        let defaults = UserDefaults.standard
        camera = (defaults.object(forKey: "back") as? Bool ?? true) ? "back" : "front"
        mic = defaults.object(forKey: "mic") as? Bool ?? true
        if let h = defaults.object(forKey: "resH") as? Int, h > 0 { wantHeight = h }
        if let f = defaults.object(forKey: "fps") as? Int, f == 60 { wantFps = 60 }
        if let q = defaults.object(forKey: "quality") as? Int, let v = StreamQuality(rawValue: q) { quality = v }

        videoEncoder.onEncoded = { [weak self] au, pts, key, params in
            guard let self else { return }
            if let params { self.mux.setVideoConfig(params) }
            self.outLock.lock(); defer { self.outLock.unlock() }
            // El estado acompana a cada keyframe, justo despues de PAT/PMT.
            let state: PhoneState? = key ? self.currentSnapshot().state : nil
            self.server.send(self.mux.muxVideo(au, ptsUs: pts, keyFrame: key, state: state), keyFrame: key)
        }
        audioEncoder.onFormat = { [weak self] rate, ch in self?.mux.setAudioConfig(sampleRate: rate, channels: ch) }
        audioEncoder.onEncoded = { [weak self] aac, pts in
            guard let self else { return }
            self.outLock.lock(); defer { self.outLock.unlock() }
            self.server.send(self.mux.muxAudio(aac, ptsUs: pts), keyFrame: false)
        }
        audioEncoder.muted = !mic
        server.onClientJoined = { [weak self] in
            guard let self else { return }
            self.videoEncoder.requestKeyFrame()
            // Con el video en pausa no llegan keyframes: el cliente nuevo arranca con las tablas y el estado.
            let snap = self.currentSnapshot()
            if snap.paused {
                self.outLock.lock(); defer { self.outLock.unlock() }
                var data = self.mux.psi()
                data.append(self.mux.statePackets(snap.state))
                self.server.send(data, keyFrame: true)
            }
        }
        server.onClientsChanged = { [weak self] n, usb in
            DispatchQueue.main.async { self?.clients = n; self?.viaUSB = usb }
        }
        server.onCommand = { [weak self] cmd in DispatchQueue.main.async { self?.apply(cmd) } }
        server.onError = { [weak self] msg in DispatchQueue.main.async { self?.errorMessage = msg } }

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(interrupted),
                       name: AVCaptureSession.wasInterruptedNotification, object: session)
        nc.addObserver(self, selector: #selector(interruptionEnded),
                       name: AVCaptureSession.interruptionEndedNotification, object: session)
        nc.addObserver(self, selector: #selector(willEnterForeground),
                       name: UIApplication.willEnterForegroundNotification, object: nil)
        UIDevice.current.isBatteryMonitoringEnabled = true
        nc.addObserver(self, selector: #selector(batteryChanged),
                       name: UIDevice.batteryLevelDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(batteryChanged),
                       name: UIDevice.batteryStateDidChangeNotification, object: nil)
        readBattery()
        loadLenses()
        refreshLens()
        publishState()

        // Lee la posicion real del lente 10 veces por segundo; publishState limita los reenvios.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.focusTick() }
        RunLoop.main.add(timer, forMode: .common)
        focusTimer = timer
    }

    deinit { focusTimer?.invalidate() }

    // MARK: - Ciclo de vida

    /// Pide permisos y enciende la vista previa. Se puede llamar varias veces.
    func prepare() {
        if cameraAllowed { ensureRunning(); return }
        guard !prepared else { return }
        prepared = true
        Task {
            let cam = await AVCaptureDevice.requestAccess(for: .video)
            let micOK = await AVCaptureDevice.requestAccess(for: .audio)
            await MainActor.run {
                self.prepared = false
                guard cam else {
                    self.errorMessage = "Permite el acceso a la cámara en Ajustes › Podcam."
                    return
                }
                self.cameraAllowed = true
                self.errorMessage = micOK ? nil : "Sin micrófono: se transmitirá solo video."
                if self.lenses.isEmpty { self.loadLenses() }
                self.refreshLens()
                self.pushConfig()
                self.ensureRunning()
                self.publishState()
            }
        }
    }

    func start() {
        guard cameraAllowed else { prepare(); return }
        guard !isStreaming else { return }
        errorMessage = nil
        isStreaming = true
        setFlags(live: true, paused: paused)
        UIApplication.shared.isIdleTimerDisabled = true
        server.start(serviceName: UIDevice.current.name)
        pushConfig()
        ensureRunning()
    }

    func stop() {
        guard isStreaming else { return }
        isStreaming = false
        paused = false
        torch = false
        setFlags(live: false, paused: false)
        UIApplication.shared.isIdleTimerDisabled = false
        server.stop()
        clients = 0
        pushConfig()  // suelta el codificador y apaga la linterna; la vista previa sigue
        publishState()
    }

    private func ensureRunning() {
        sessionQueue.async { if !self.session.isRunning { self.session.startRunning() } }
    }

    /// Al volver de segundo plano o desbloquear: reabre el servidor y la camara para que el PC se reconecte solo.
    @objc private func willEnterForeground() {
        guard cameraAllowed else { return }
        if isStreaming {
            server.stop()
            server.start(serviceName: UIDevice.current.name)
            UIApplication.shared.isIdleTimerDisabled = true
            errorMessage = nil
        }
        sessionQueue.async {
            if !self.session.isRunning { self.session.startRunning() }
            self.videoEncoder.requestKeyFrame()
        }
    }

    @objc private func interrupted() {
        DispatchQueue.main.async {
            self.notice = "En pausa: iOS apaga la cámara al bloquear o salir de la app. Vuelve a Podcam y sigue sola."
        }
    }

    @objc private func interruptionEnded() { DispatchQueue.main.async { self.notice = nil } }

    @objc private func batteryChanged() {
        DispatchQueue.main.async { self.readBattery(); self.publishState() }
    }

    private func readBattery() {
        let level = UIDevice.current.batteryLevel
        battery = level < 0 ? -1 : Int((level * 100).rounded())
        let state = UIDevice.current.batteryState
        charging = state == .charging || state == .full
    }

    // MARK: - Controles (la misma ruta para la pantalla del celular y para el computador)

    func apply(_ cmd: PhoneCommand) {
        switch cmd {
        case .camera(let name):
            guard name != camera, lenses[name] != nil else { break }
            camera = name
            UserDefaults.standard.set(name == "back", forKey: "back")
            // Lente nuevo: vuelve a 1x y a los automaticos.
            zoom = 1; torch = false; focusManual = false; exposureLocked = false
            wantLens = nil; focusHoldUntil = 0
            useManualLens = false
            refreshLens()
            pushConfig()
        case .zoom(let value):
            guard value.isFinite else { break }
            zoom = Self.tidy(Swift.min(Swift.max(value, minZoom), maxZoom))
            let factor = deviceZoom
            onDevice { Self.setZoom($0, factor) }
        case .torch(let on):
            torch = on && hasTorch
            let value = torch
            onDevice { Self.setTorch($0, value) }
        case .mic(let on):
            mic = on
            UserDefaults.standard.set(on, forKey: "mic")
            audioQueue.async { self.audioEncoder.muted = !on }
        case .pause(let on):
            guard on != paused else { break }
            paused = on
            setFlags(live: isStreaming, paused: on)
            if !on { videoEncoder.requestKeyFrame() }
        case .focus(let mode):
            guard mode == "auto" || mode == "manual" else { break }
            focusManual = mode == "manual"
            // "auto" olvida la posicion pedida; "manual" fija el lente donde este (o lo deja donde ya se pidio).
            if !focusManual { wantLens = nil; focusHoldUntil = 0 }
            if !focusManual, useManualLens {
                // Vuelve a la camara normal (con 0,5x) y al autofoco continuo.
                useManualLens = false
                refreshLens()
                pushConfig()
                break
            }
            let manual = focusManual
            let lens = wantLens.map { Float($0) }
            onDevice { Self.setFocus($0, manual: manual, lens: lens) }
        case .focusPos(let value):
            guard hasFocusPos, value.isFinite else { break }
            let pos = Swift.min(Swift.max(value, 0), 1)
            focusManual = true
            wantLens = pos
            focusPos = Self.tidy(pos)
            focusHoldUntil = ProcessInfo.processInfo.systemUptime + 0.5
            if !useManualLens, manualLenses[camera] != nil,
               lenses[camera]?.device.isLockingFocusWithCustomLensPositionSupported != true {
                // Primer movimiento del deslizador: pasar a la camara fisica, que si deja mover el lente.
                // Es un cambio de camara (un corte breve); la posicion pedida viaja en la configuracion.
                useManualLens = true
                refreshLens()
                pushConfig()
            } else {
                moveLens(Float(pos))
            }
        case .lock(let on):
            exposureLocked = on
            onDevice { Self.setLock($0, on) }
        case .resolution(let width, let height, let rate):
            // Solo una combinacion que ofrezca la camara actual (las mismas de `resolutions`).
            guard let o = options.first(where: { $0.width == width && $0.height == height }),
                  o.fpsChoices.contains(rate) else { break }
            let changed = o != option || rate != fps
            wantHeight = o.height
            wantFps = rate
            UserDefaults.standard.set(wantHeight, forKey: "resH")
            UserDefaults.standard.set(wantFps, forKey: "fps")
            if changed {
                refreshLens()
                pushConfig()
            }
        case .quality(let name):
            guard let q = StreamQuality(wire: name) else { break }
            let changed = q != quality
            quality = q
            UserDefaults.standard.set(q.rawValue, forKey: "quality")
            if changed { pushConfig() }
        }
        publishState()
    }

    // Ajustes de video desde la pantalla del celular. Tambien valen mientras se transmite:
    // pushConfig cambia el formato y recrea el codificador sin cortar a los clientes.

    func setResolution(_ o: VideoOption) {
        wantHeight = o.height
        UserDefaults.standard.set(o.height, forKey: "resH")
        refreshLens()
        pushConfig()
        publishState()
    }

    func setFps(_ value: Int) {
        wantFps = value == 60 ? 60 : 30
        UserDefaults.standard.set(wantFps, forKey: "fps")
        refreshLens()
        pushConfig()
        publishState()
    }

    func setQuality(_ q: StreamQuality) {
        quality = q
        UserDefaults.standard.set(q.rawValue, forKey: "quality")
        pushConfig()
        publishState()
    }

    // MARK: - Camaras, formatos y zoom

    private var deviceZoom: CGFloat { CGFloat(zoom) * (activeLens?.wideFactor ?? 1) }

    private static func tidy(_ v: Double) -> Double { (v * 100).rounded() / 100 }

    private func loadLenses() {
        var found = [String: Lens]()
        if let l = Self.discover(.back) { found["back"] = l }
        if let l = Self.discover(.front) { found["front"] = l }
        lenses = found
        var manual = [String: Lens]()
        for (name, lens) in found where !lens.device.isLockingFocusWithCustomLensPositionSupported {
            let position: AVCaptureDevice.Position = name == "back" ? .back : .front
            if let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
               d.uniqueID != lens.device.uniqueID, d.isLockingFocusWithCustomLensPositionSupported {
                manual[name] = Lens(device: d, wideFactor: 1, tele: nil, options: Self.options(for: d))
            }
        }
        manualLenses = manual
        cameras = ["back", "front"].filter { found[$0] != nil }
        if lenses[camera] == nil, let first = cameras.first { camera = first }
    }

    /// Trasera: el dispositivo virtual que incluya el ultra gran angular, para que 0,5x sea solo un factor de zoom.
    private static func discover(_ position: AVCaptureDevice.Position) -> Lens? {
        let types: [AVCaptureDevice.DeviceType] = position == .back
            ? [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
            : [.builtInWideAngleCamera]
        let all = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: position).devices
        var chosen: AVCaptureDevice?
        for t in types {
            if let d = all.first(where: { $0.deviceType == t }) { chosen = d; break }
        }
        guard let device = chosen else { return nil }
        var wide: CGFloat = 1
        var tele: Double?
        let switches = device.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
        if device.deviceType == .builtInTripleCamera || device.deviceType == .builtInDualWideCamera {
            // El primer lente es el ultra gran angular: 1.0 de AVFoundation es 0,5x y el primer cambio es el 1x.
            if let first = switches.first, first > 1 { wide = first }
            if switches.count > 1 { tele = Double(switches[1] / wide) }
        } else if device.deviceType == .builtInDualCamera, let first = switches.first {
            tele = Double(first)
        }
        return Lens(device: device, wideFactor: wide, tele: tele, options: options(for: device))
    }

    private static func dimensions(_ f: AVCaptureDevice.Format) -> (Int, Int) {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return (Int(d.width), Int(d.height))
    }

    private static func maxFps(_ f: AVCaptureDevice.Format) -> Double {
        f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
    }

    /// 16:9, 8 bits (lo que entra al codificador H.264) y al menos 30 fps.
    private static func usable(_ f: AVCaptureDevice.Format) -> Bool {
        let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
        guard sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return false }
        let (w, h) = dimensions(f)
        guard h >= 360, abs(w * 9 - h * 16) * 100 <= w * 9 else { return false }
        return maxFps(f) >= 29.9
    }

    private static func options(for device: AVCaptureDevice) -> [VideoOption] {
        var widest = [Int: Int]()      // alto -> ancho
        for f in device.formats where usable(f) {
            let (w, h) = dimensions(f)
            widest[h] = Swift.max(widest[h] ?? 0, w)
        }
        var out = [VideoOption]()
        for (h, w) in widest {
            let top = device.formats.filter { usable($0) && dimensions($0) == (w, h) }.map { maxFps($0) }.max() ?? 30
            out.append(VideoOption(width: w, height: h, fpsChoices: top >= 59.9 ? [30, 60] : [30]))
        }
        // De mayor a menor; el tope es el del estado (`resolutions`) para que selector y computador vean lo mismo.
        return Array(out.sorted { $0.height > $1.height }.prefix(PhoneState.maxResolutions))
    }

    /// Formato para esa resolucion y fps: de 8 bits "video range" y con el tope de fps mas ajustado.
    private static func pickFormat(_ device: AVCaptureDevice, _ o: VideoOption, fps: Int) -> AVCaptureDevice.Format? {
        func score(_ f: AVCaptureDevice.Format) -> Double {
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            return (sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 0 : 1000) + maxFps(f)
        }
        var best: AVCaptureDevice.Format?
        for f in device.formats where usable(f) && dimensions(f) == (o.width, o.height) && maxFps(f) >= Double(fps) - 0.1 {
            if let b = best, score(b) <= score(f) { continue }
            best = f
        }
        return best
    }

    /// Recalcula lo que depende de la camara y del formato: opciones, formato activo y limites de zoom.
    private func refreshLens() {
        guard let lens = activeLens else { return }
        options = lens.options
        let want = wantHeight
        let chosen = lens.options.first(where: { $0.height == want })
            ?? lens.options.first(where: { $0.height < want })
            ?? lens.options.first
        option = chosen
        if let chosen {
            fps = chosen.fpsChoices.contains(wantFps) ? wantFps : 30
            format = Self.pickFormat(lens.device, chosen, fps: fps)
        } else {
            fps = 30
            format = nil
        }
        hasTorch = lens.device.hasTorch
        if !hasTorch { torch = false }
        // Tambien vale si hay una camara fisica a la que pasar al mover el deslizador.
        hasFocusPos = lens.device.isLockingFocusWithCustomLensPositionSupported || manualLenses[camera] != nil
        if !hasFocusPos { wantLens = nil; focusHoldUntil = 0 }
        if focusHoldUntil == 0 { focusPos = Self.lensPosition(lens.device) }

        let wide = lens.wideFactor
        let active = format ?? lens.device.activeFormat
        minZoom = Self.tidy(Double(lens.device.minAvailableVideoZoomFactor / wide))
        // El zoom digital se limita a 10x: mas alla no sirve para una webcam.
        maxZoom = Self.tidy(Swift.max(1, Swift.min(Double(active.videoMaxZoomFactor / wide), 10)))
        if minZoom > 1 { minZoom = 1 }
        var list = [Double]()
        if minZoom < 0.95 { list.append(minZoom) }
        list.append(1)
        if maxZoom >= 2 { list.append(2) }
        if let tele = lens.tele, tele > 2.4, tele <= maxZoom { list.append(Self.tidy(tele)) }
        zooms = list
        zoom = Self.tidy(Swift.min(Swift.max(zoom, minZoom), maxZoom))
    }

    // MARK: - Estado hacia el computador

    private func setFlags(live: Bool, paused: Bool) {
        flagLock.lock(); self.live = live; videoPaused = paused; flagLock.unlock()
    }

    private func currentSnapshot() -> (state: PhoneState, paused: Bool, live: Bool) {
        flagLock.lock(); defer { flagLock.unlock() }
        return (snapshot, videoPaused, live)
    }

    /// Posicion real del lente tal como la informa AVFoundation, recortada a 0..1 y a 2 decimales.
    private static func lensPosition(_ d: AVCaptureDevice) -> Double {
        let raw = Double(d.lensPosition)
        return raw.isFinite ? tidy(Swift.min(Swift.max(raw, 0), 1)) : 0
    }

    /// Sigue al lente (tambien en automatico) y da salida a un focusPos retenido por el limite de envios.
    private func focusTick() {
        guard cameraAllowed, let device = activeLens?.device else { return }
        if ProcessInfo.processInfo.systemUptime >= focusHoldUntil {
            let pos = Self.lensPosition(device)
            if pos != focusPos {
                focusPos = pos
                publishState()
                return
            }
        }
        if focusUnsent { publishState() }
    }

    /// Guarda el estado actual y, si cambio y se esta transmitiendo, lo envia de inmediato.
    /// Excepcion (ampliacion 3): si lo unico que cambio es `focusPos`, se reenvia como mucho 4 veces por
    /// segundo y solo si vario 0.01 o mas; el valor retenido sale en un focusTick posterior o con el keyframe.
    private func publishState() {
        let state = PhoneState(v: 1, name: UIDevice.current.name, platform: "ios", battery: battery,
                               camera: camera, cameras: cameras,
                               zoom: zoom, minZoom: minZoom, maxZoom: maxZoom, zooms: zooms,
                               torch: torch, hasTorch: hasTorch, mic: mic, paused: paused,
                               focus: focusManual ? "manual" : "auto", lock: exposureLocked,
                               width: option?.width ?? 0, height: option?.height ?? 0, fps: fps, mbps: mbps,
                               resolutions: options.map { PhoneResolution(w: $0.width, h: $0.height, fps: $0.fpsChoices) },
                               quality: quality.wire,
                               hasFocusPos: hasFocusPos, focusPos: focusPos)
        let now = ProcessInfo.processInfo.systemUptime
        flagLock.lock()
        snapshot = state
        var rest = state
        rest.focusPos = sent.focusPos
        let otherChanged = rest != sent
        // Los valores van a 2 decimales: 0.0099 evita que el redondeo binario descarte un paso de 0.01.
        let moved = abs(state.focusPos - sent.focusPos) >= 0.0099
        let changed = otherChanged || (moved && now - focusSentAt >= 0.25)
        if changed {
            if moved { focusSentAt = now }
            sent = state
        }
        flagLock.unlock()
        focusUnsent = moved && !changed
        guard changed, isStreaming else { return }
        outLock.lock(); defer { outLock.unlock() }
        server.send(mux.statePackets(state), keyFrame: false)
    }

    // MARK: - Captura (en sessionQueue)

    private func pushConfig() {
        guard cameraAllowed, let lens = activeLens else { return }
        let cfg = Config(device: lens.device, format: format, fps: fps, zoomFactor: deviceZoom,
                         torch: torch, focusManual: focusManual,
                         lens: focusManual ? wantLens.map { Float($0) } : nil, locked: exposureLocked,
                         bitrate: Swift.max(mbps, 2) * 1_000_000, encode: isStreaming)
        sessionQueue.async { self.configureSession(cfg) }
    }

    private func onDevice(_ body: @escaping (AVCaptureDevice) -> Void) {
        sessionQueue.async {
            guard let device = self.videoInput?.device, (try? device.lockForConfiguration()) != nil else { return }
            body(device)
            device.unlockForConfiguration()
        }
    }

    /// Mueve el lente sin tocar la sesion ni el codificador. Al arrastrar el deslizador llegan ~20 comandos
    /// por segundo: solo hay un trabajo encolado a la vez y aplica la ultima posicion pedida.
    private func moveLens(_ position: Float) {
        flagLock.lock()
        pendingLens = position
        let schedule = !lensJobQueued
        lensJobQueued = true
        flagLock.unlock()
        guard schedule else { return }
        sessionQueue.async {
            self.flagLock.lock()
            let value = self.pendingLens
            self.pendingLens = nil
            self.lensJobQueued = false
            self.flagLock.unlock()
            guard let value, let device = self.videoInput?.device,
                  (try? device.lockForConfiguration()) != nil else { return }
            Self.setFocus(device, manual: true, lens: value)
            device.unlockForConfiguration()
        }
    }

    // Los cuatro ajustes siguientes exigen el dispositivo bloqueado con lockForConfiguration.

    private static func setZoom(_ d: AVCaptureDevice, _ factor: CGFloat) {
        let top = Swift.min(d.maxAvailableVideoZoomFactor, d.activeFormat.videoMaxZoomFactor)
        let low = d.minAvailableVideoZoomFactor
        d.videoZoomFactor = Swift.max(low, Swift.min(factor, Swift.max(top, low)))
    }

    private static func setTorch(_ d: AVCaptureDevice, _ on: Bool) {
        guard d.hasTorch, d.isTorchAvailable else { return }
        let mode: AVCaptureDevice.TorchMode = on ? .on : .off
        if d.isTorchModeSupported(mode), d.torchMode != mode { d.torchMode = mode }
    }

    /// `lens` sigue el sentido del protocolo, que es el mismo de AVCaptureDevice.lensPosition:
    /// 0.0 = la distancia mas corta a la que enfoca el lente (cerca), 1.0 = la mas larga (lejos).
    /// No hay que invertirlo. Con `lens` nil el modo manual fija el enfoque donde este.
    private static func setFocus(_ d: AVCaptureDevice, manual: Bool, lens: Float? = nil) {
        if manual, let lens, lens.isFinite, d.isLockingFocusWithCustomLensPositionSupported {
            // Fuera de 0...1 lanza una excepcion de Objective-C: se recorta siempre.
            d.setFocusModeLocked(lensPosition: Swift.min(Swift.max(lens, 0), 1), completionHandler: nil)
            return
        }
        let mode: AVCaptureDevice.FocusMode = manual ? .locked : .continuousAutoFocus
        if d.isFocusModeSupported(mode) { d.focusMode = mode }
    }

    private static func setLock(_ d: AVCaptureDevice, _ locked: Bool) {
        let exposure: AVCaptureDevice.ExposureMode = locked ? .locked : .continuousAutoExposure
        if d.isExposureModeSupported(exposure) { d.exposureMode = exposure }
        let white: AVCaptureDevice.WhiteBalanceMode = locked ? .locked : .continuousAutoWhiteBalance
        if d.isWhiteBalanceModeSupported(white) { d.whiteBalanceMode = white }
    }

    private func configureSession(_ cfg: Config) {
        session.beginConfiguration()
        if videoInput == nil || videoInput?.device.uniqueID != cfg.device.uniqueID {
            if let old = videoInput { session.removeInput(old); videoInput = nil }
            guard let input = try? AVCaptureDeviceInput(device: cfg.device), session.canAddInput(input) else {
                session.commitConfiguration()
                DispatchQueue.main.async { self.errorMessage = "No se pudo abrir la cámara." }
                return
            }
            session.addInput(input)
            videoInput = input
        }
        if audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let micDevice = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: micDevice), session.canAddInput(input) {
            session.addInput(input)
            audioInput = input
        }
        if !outputsAdded {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
            audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
            outputsAdded = true
        }
        if let conn = videoOutput.connection(with: .video) {
            // Horizontal (orientacion nativa del sensor), sin espejo: la camara frontal se ve como la ven los demas.
            if #available(iOS 17.0, *) {
                if conn.isVideoRotationAngleSupported(0) { conn.videoRotationAngle = 0 }
            } else if conn.isVideoOrientationSupported {
                conn.videoOrientation = .landscapeRight
            }
            if conn.isVideoMirroringSupported { conn.automaticallyAdjustsVideoMirroring = false; conn.isVideoMirrored = false }
        }

        let device = cfg.device
        if (try? device.lockForConfiguration()) != nil {
            // Fijar activeFormat pasa la sesion a "inputPriority": manda el formato y no un preset.
            if let f = cfg.format, device.activeFormat != f { device.activeFormat = f }
            let d = CMTime(value: 1, timescale: CMTimeScale(cfg.fps))
            let ranges = device.activeFormat.videoSupportedFrameRateRanges
            if ranges.contains(where: { $0.minFrameDuration <= d && d <= $0.maxFrameDuration }) {
                device.activeVideoMinFrameDuration = d
                device.activeVideoMaxFrameDuration = d
            }
            Self.setZoom(device, cfg.zoomFactor)
            Self.setFocus(device, manual: cfg.focusManual, lens: cfg.lens)
            Self.setLock(device, cfg.locked)
            Self.setTorch(device, cfg.torch)
            device.unlockForConfiguration()
        }
        session.commitConfiguration()

        // El codificador se (re)crea en videoQueue con el tamano real del primer frame que llegue
        // (ver captureOutput): asi nunca recibe un frame de otra resolucion durante un cambio en caliente.
        flagLock.lock()
        target.on = cfg.encode
        target.fps = cfg.fps
        target.bitrate = cfg.bitrate
        target.serial += 1
        flagLock.unlock()
        if !cfg.encode {
            videoQueue.async {
                // Si entretanto se volvio a iniciar, el codificador ya es el nuevo y se deja.
                guard !self.currentFlags().target.on else { return }
                self.videoEncoder.invalidate()
                self.encSerial = -1
            }
        }
        DispatchQueue.main.async { self.revision += 1 }
    }

    // MARK: - Muestras

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let snap = currentFlags()
        guard snap.live else { return }
        if output === videoOutput {
            // En pausa no se envia video; el audio sigue.
            guard !snap.paused, snap.target.on, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
            if snap.target.serial != encSerial || w != encWidth || h != encHeight {
                // Resolucion, fps o calidad nuevos: codificador nuevo. Su primer frame es un keyframe con
                // SPS/PPS nuevos, y el muxer le antepone PAT/PMT + estado. Los clientes siguen conectados.
                encSerial = snap.target.serial
                encWidth = w
                encHeight = h
                videoEncoder.configure(width: Int32(w), height: Int32(h), fps: snap.target.fps, bitrate: snap.target.bitrate)
                videoEncoder.requestKeyFrame()
            }
            videoEncoder.encode(pb, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        } else if output === audioOutput {
            audioEncoder.encode(sampleBuffer)
        }
    }

    private func currentFlags() -> (live: Bool, paused: Bool, target: EncoderTarget) {
        flagLock.lock(); defer { flagLock.unlock() }
        return (live, videoPaused, target)
    }
}

enum NetworkInfo {
    /// Direcciones IPv4 de WiFi/Ethernet del iPhone.
    static func addresses() -> [String] {
        var result = [String]()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = ptr.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }
}
