import AVFoundation
import AppKit
import CoreImage
import CoreMedia
import PodcamKit
import SwiftUI
import UniformTypeIdentifiers

/// Lo que se mide del video una vez por segundo.
struct VideoStats: Equatable {
    var width = 0
    var height = 0
    var fps = 0
    var mbps = 0.0
    /// Milisegundos medios de procesado por cuadro; nil si no hay efectos activos.
    var effectsMs: Double?

    var hasVideo: Bool { fps > 0 && width > 0 }

    /// "4K", "2K", "1080p"...
    var shortResolution: String {
        let lines = min(width, height)
        if lines >= 2160 { return "4K" }
        if lines >= 1440 { return "2K" }
        return "\(lines)p"
    }
}

/// Coordina conexion -> demux -> decodificacion -> ajustes de imagen -> vista previa + camara virtual + audio.
final class AppModel: ObservableObject {
    enum Tab: Hashable {
        case image, effects, output
    }

    let discovery = Discovery()
    let camera = VirtualCamera()
    let relay = TSRelay()
    let updater = Updater()
    let display = AVSampleBufferDisplayLayer()

    @Published private(set) var connectedTo: PhoneSource?
    @Published private(set) var status = "Elige un celular para conectar"
    @Published private(set) var video = VideoStats()
    /// Ultimo estado enviado por el celular; nil si la app del celular es antigua y no lo envia.
    @Published private(set) var phone: PhoneState?
    @Published var tab = Tab.image
    @Published var settings = ImageSettings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            pipeline.update(settings: settings)
        }
    }
    @Published private(set) var hasBackgroundImage = false
    /// "Manten pulsado para ver el original".
    @Published var showOriginal = false {
        didSet { if showOriginal != oldValue { pipeline.setBypass(showOriginal) } }
    }
    @Published var monitorAudio = false { didSet { audio.monitor = monitorAudio } }
    @Published var manualHost = UserDefaults.standard.string(forKey: "host") ?? ""

    private var stream: ByteStream?
    private let demuxer = TSDemuxer()
    private let decoder = VideoDecoder()
    private let audio = AudioPlayer()
    private let pipeline = FramePipeline()
    private let previewLock = NSLock()
    private var previewBusy = false
    private var previewHidden = false
    private let work = DispatchQueue(label: "podcam.work", qos: .userInteractive)
    private var bytes = 0
    private var statsTimer: Timer?
    private var generation = 0
    /// Generacion de la conexion cuyos datos se estan demultiplexando (solo en la cola `work`).
    private var feedGeneration = 0
    /// Celular elegido por el usuario: si se corta (p. ej. al bloquear el iPhone) se reintenta solo.
    private var wanted: PhoneSource?

    /// true si los ajustes actuales modifican la imagen.
    var effectsActive: Bool { !settings.isNeutral(hasBackgroundImage: hasBackgroundImage) }

    init() {
        display.videoGravity = .resizeAspect
        display.backgroundColor = NSColor.black.cgColor
        demuxer.onVideo = { [weak self] au, pts, _ in self?.decoder.decode(au, ptsUs: pts) }
        demuxer.onAudio = { [weak self] adts, _ in self?.audio.handle(adts: adts) }
        demuxer.onState = { [weak self] state in
            guard let self else { return }
            let gen = self.feedGeneration
            DispatchQueue.main.async {
                guard gen == self.generation, self.connectedTo != nil else { return }
                if self.phone != state { self.phone = state }
            }
        }
        decoder.onFrame = { [weak self] pb, _ in self?.pipeline.submit(pb) }
        pipeline.onOutput = { [weak self] pb in self?.present(pb) }
        pipeline.update(settings: settings)
        loadSavedBackground()
        discovery.start()
        // Comandos que llegan del dock de OBS: van al celular por la misma conexion.
        relay.onCommand = { [weak self] line in
            DispatchQueue.main.async { self?.forward(line) }
        }
        relay.start()
        updater.isBusy = { [weak self] in self?.connectedTo != nil }
        updater.start()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateStats() }
    }

    // MARK: - Conexion

    func connect(_ source: PhoneSource) {
        generation += 1
        stream?.cancel()
        finish(nil)
        generation += 1
        let gen = generation
        wanted = source
        relay.resetStream()
        if case .wifi(let host) = source { UserDefaults.standard.set(host, forKey: "host") }
        status = "Conectando a \(source.title)…"
        connectedTo = source
        work.async { [weak self] in
            guard let self else { return }
            do {
                let s = try openStream(to: source)
                DispatchQueue.main.async {
                    guard gen == self.generation else { s.cancel(); return }
                    self.stream = s
                    self.status = "Conectado a \(source.title) · esperando video…"
                }
                s.start(onData: { [weak self] data in
                    self?.work.async {
                        guard let self, gen == self.generation else { return }
                        self.bytes += data.count
                        self.feedGeneration = gen
                        self.relay.feed(data)
                        self.demuxer.feed(data)
                    }
                }, onClose: { [weak self] reason in
                    DispatchQueue.main.async {
                        guard let self, gen == self.generation else { return }
                        self.lost(source, reason.map { "Desconectado: \($0)" } ?? "Desconectado")
                    }
                })
            } catch {
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    self.lost(source, "No se pudo conectar: \(error.localizedDescription)")
                }
            }
        }
    }

    func connectManual() {
        let host = manualHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else { return }
        connect(.wifi(host: host))
    }

    func disconnect() {
        wanted = nil
        generation += 1
        stream?.cancel()
        finish("Elige un celular para conectar")
        updater.installIfIdle()
    }

    /// Se corto la conexion sin que el usuario la cerrara: reintenta cada 2 s hasta que vuelva.
    private func lost(_ source: PhoneSource, _ message: String) {
        stream?.cancel()
        finish(nil)
        connectedTo = source
        status = "\(message) · reintentando… (abre Podcam en el celular)"
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, gen == self.generation, self.wanted == source else { return }
            self.connect(source)
        }
    }

    private func finish(_ message: String?) {
        stream = nil
        connectedTo = nil
        phone = nil
        video = VideoStats()
        if showOriginal { showOriginal = false }
        if let message { status = message }
        work.async { [weak self] in
            self?.demuxer.reset()
            self?.decoder.invalidate()
        }
        pipeline.reset()
        audio.stop()
        display.flushAndRemoveImage()
    }

    // MARK: - Control remoto

    /// Envia un comando al celular por la misma conexion. Sin estado (app antigua) no se envia nada.
    func send(_ command: PhoneCommand) {
        guard phone != nil, let stream else { return }
        stream.send(command.line())
    }

    private func forward(_ line: Data) {
        guard phone != nil, let stream else { return }
        var data = line
        data.append(0x0A)
        stream.send(data)
    }

    // MARK: - Imagen de fondo

    private static var backgroundURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Podcam", isDirectory: true).appendingPathComponent("fondo")
    }

    private func loadSavedBackground() {
        let url = Self.backgroundURL
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard FileManager.default.fileExists(atPath: url.path),
                  let image = ImageProcessor.loadBackground(url) else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pipeline.setBackgroundPicture(image)
                self.hasBackgroundImage = true
            }
        }
    }

    /// Abre el selector de archivos y usa la imagen elegida como fondo (se guarda una copia).
    func chooseBackgroundImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Elige una imagen para usarla de fondo"
        panel.prompt = "Usar de fondo"
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        guard let image = ImageProcessor.loadBackground(picked) else {
            status = "No se pudo abrir esa imagen"
            return
        }
        let dest = Self.backgroundURL
        let fm = FileManager.default
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        try? fm.copyItem(at: picked, to: dest)
        pipeline.setBackgroundPicture(image)
        hasBackgroundImage = true
        settings.background = .image
    }

    // MARK: - Frames

    /// Frame final (con los ajustes ya aplicados): camara virtual y vista previa.
    private func present(_ pb: CVPixelBuffer) {
        camera.send(pb)
        var fmt: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fmt)
        guard let fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: fmt,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(att) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(att, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        // La vista previa nunca acumula frames: uno en vuelo como mucho (un frame 4K ocupa 33 MB).
        previewLock.lock()
        if previewBusy {
            previewLock.unlock()
            return
        }
        previewBusy = true
        previewLock.unlock()
        DispatchQueue.main.async { [weak self, display] in
            defer {
                self?.previewLock.lock()
                self?.previewBusy = false
                self?.previewLock.unlock()
            }
            // Con la ventana tapada o minimizada la capa deja de consumir: no se le da nada.
            let visible = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
            guard visible else {
                if self?.previewHidden == false {
                    self?.previewHidden = true
                    display.flush()
                }
                return
            }
            self?.previewHidden = false
            if display.status == .failed { display.flush() }
            guard display.isReadyForMoreMediaData else {
                display.flush()
                return
            }
            display.enqueue(sample)
        }
    }

    private func updateStats() {
        let b = bytes
        bytes = 0
        let taken = pipeline.takeStats()
        guard connectedTo != nil else {
            if video != VideoStats() { video = VideoStats() }
            return
        }
        let size = decoder.sourceSize
        var next = VideoStats()
        next.fps = taken.frames
        next.mbps = Double(b) * 8 / 1_000_000
        if taken.frames > 0 || video.width > 0 {
            next.width = Int(size.width)
            next.height = Int(size.height)
        }
        next.effectsMs = taken.frames > 0 ? taken.effectsMs : nil
        if next != video { video = next }
        if taken.frames > 0, status.hasSuffix("esperando video…"), let c = connectedTo { status = "Conectado a \(c.title)" }
    }
}
