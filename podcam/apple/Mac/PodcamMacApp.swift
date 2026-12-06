import AVFoundation
import AppKit
import CoreMedia
import PodcamKit
import SwiftUI

@main
struct PodcamMacApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Podcam") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.discovery)
                .environmentObject(model.camera)
                .environmentObject(model.relay)
                .environmentObject(model.updater)
                .frame(minWidth: 860, minHeight: 480)
        }
    }
}

/// Coordina conexion -> demux -> decodificacion -> vista previa + camara virtual + audio.
final class AppModel: ObservableObject {
    let discovery = Discovery()
    let camera = VirtualCamera()
    let relay = TSRelay()
    let updater = Updater()
    let display = AVSampleBufferDisplayLayer()

    @Published private(set) var connectedTo: PhoneSource?
    @Published private(set) var status = "Elige un celular para conectar"
    @Published private(set) var stats = ""
    @Published var monitorAudio = false { didSet { audio.monitor = monitorAudio } }
    @Published var manualHost = UserDefaults.standard.string(forKey: "host") ?? ""

    private var stream: ByteStream?
    private let demuxer = TSDemuxer()
    private let decoder = VideoDecoder()
    private let audio = AudioPlayer()
    private let work = DispatchQueue(label: "podcam.work", qos: .userInteractive)
    private var frames = 0, bytes = 0
    private var statsTimer: Timer?
    private var generation = 0
    /// Celular elegido por el usuario: si se corta (p. ej. al bloquear el iPhone) se reintenta solo.
    private var wanted: PhoneSource?

    init() {
        display.videoGravity = .resizeAspect
        display.backgroundColor = NSColor.black.cgColor
        demuxer.onVideo = { [weak self] au, pts, _ in self?.decoder.decode(au, ptsUs: pts) }
        demuxer.onAudio = { [weak self] adts, _ in self?.audio.handle(adts: adts) }
        decoder.onFrame = { [weak self] pb, _ in self?.handleFrame(pb) }
        discovery.start()
        relay.start()
        updater.isBusy = { [weak self] in self?.connectedTo != nil }
        updater.start()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateStats() }
    }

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
        if let message { status = message }
        work.async { [weak self] in
            self?.demuxer.reset()
            self?.decoder.invalidate()
        }
        audio.stop()
        display.flushAndRemoveImage()
    }

    private func handleFrame(_ pb: CVPixelBuffer) {
        frames += 1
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
        DispatchQueue.main.async { [display] in
            if display.status == .failed { display.flush() }
            display.enqueue(sample)
        }
    }

    private func updateStats() {
        let f = frames, b = bytes
        frames = 0; bytes = 0
        guard connectedTo != nil else { stats = ""; return }
        let size = decoder.sourceSize
        stats = f > 0 ? "\(Int(size.width))×\(Int(size.height)) · \(f) fps · \(String(format: "%.1f", Double(b) * 8 / 1_000_000)) Mbps" : "sin video"
        if f > 0, status.hasSuffix("esperando video…"), let c = connectedTo { status = "Conectado a \(c.title)" }
    }
}

struct VideoView: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer = CALayer()
        v.layer?.backgroundColor = NSColor.black.cgColor
        layer.frame = v.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(layer)
        return v
    }

    func updateNSView(_ v: NSView, context: Context) { layer.frame = v.bounds }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var discovery: Discovery
    @EnvironmentObject var camera: VirtualCamera
    @EnvironmentObject var relay: TSRelay
    @EnvironmentObject var updater: Updater

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 240, idealWidth: 260, maxWidth: 320)
            VStack(spacing: 0) {
                VideoView(layer: model.display)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack {
                    Text(model.status).lineLimit(1)
                    Spacer()
                    Text(model.stats).monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(8)
            }
        }
    }

    private var sidebar: some View {
        List {
            Section("USB") {
                if discovery.usb.isEmpty {
                    Text("Conecta un iPhone o un Android (con depuracion USB) y abre Podcam en el celular")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(discovery.usb) { row($0) }
                if !discovery.adbAvailable {
                    Text("Para Android por USB instala Android Platform-Tools (adb).")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Section("WiFi") {
                ForEach(discovery.network) { row($0) }
                HStack {
                    TextField("IP del celular", text: $model.manualHost).onSubmit { model.connectManual() }
                    Button("Conectar") { model.connectManual() }
                }
            }
            Section("Salida") {
                Toggle("Escuchar audio del celular", isOn: $model.monitorAudio)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Camara virtual").font(.headline)
                    Text(camera.status).font(.caption).foregroundStyle(camera.connected ? .green : .secondary)
                    HStack {
                        Button("Instalar") { camera.install() }
                        Button("Desinstalar") { camera.uninstall() }
                    }
                }
            }
            Section("OBS") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Fuente multimedia › desmarca Archivo local › Entrada:").font(.caption)
                    HStack {
                        Text(TSRelay.url).font(.caption.monospaced()).textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(TSRelay.url, forType: .string)
                        } label: { Image(systemName: "doc.on.doc") }
                        .buttonStyle(.borderless).help("Copiar")
                    }
                    Text("Formato de entrada: mpegts").font(.caption)
                    Text(relay.error ?? (relay.clients > 0 ? "OBS conectado" : "OBS sin conectar"))
                        .font(.caption2).foregroundStyle(relay.error != nil ? .red : relay.clients > 0 ? .green : .secondary)
                }
            }
            if model.connectedTo != nil {
                Button("Desconectar", role: .destructive) { model.disconnect() }
            }
            Section("Version \(updater.currentVersion)") {
                if let text = updater.state.text {
                    Text(text).font(.caption).foregroundStyle(.secondary)
                } else if updater.state == .upToDate {
                    Text("Al dia").font(.caption).foregroundStyle(.secondary)
                }
                if case .ready = updater.state {
                    Button("Actualizar ahora") { updater.installNow() }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private func row(_ s: PhoneSource) -> some View {
        Button { model.connect(s) } label: {
            HStack {
                Image(systemName: s.isUSB ? "cable.connector" : "wifi")
                VStack(alignment: .leading) {
                    Text(s.title)
                    Text(s.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.connectedTo == s { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
