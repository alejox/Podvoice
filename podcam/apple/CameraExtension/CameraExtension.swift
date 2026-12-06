import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.audio
import VideoToolbox

// Extension de camara (CoreMediaIO). Expone el dispositivo "Podcam" con dos streams:
//  - source: lo que ven Zoom/Meet/FaceTime/OBS
//  - sink:   por donde la app Podcam le envia los frames del celular
// Sin frames del celular muestra una imagen de "sin senal".

let kWidth: Int32 = 1920
let kHeight: Int32 = 1080
let kFPS: Int32 = 30
/// Formatos que ofrece la camara. El primero es el preferido; un programa puede elegir otro (hasta 4K).
/// La app envia el video a la resolucion del celular y aqui se escala al formato elegido.
let kSizes: [(w: Int32, h: Int32)] = [(1920, 1080), (3840, 2160), (2560, 1440), (1280, 720)]

/// Un formato de salida con su reserva de buffers.
final class OutputFormat {
    let width: Int32, height: Int32
    let description: CMFormatDescription
    let stream: CMIOExtensionStreamFormat
    private(set) var pool: CVPixelBufferPool?

    init(width: Int32, height: Int32) {
        self.width = width; self.height = height
        var fmt: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
                                       width: width, height: height, extensions: nil, formatDescriptionOut: &fmt)
        description = fmt!
        let duration = CMTime(value: 1, timescale: kFPS)
        stream = CMIOExtensionStreamFormat(formatDescription: description, maxFrameDuration: duration,
                                           minFrameDuration: duration, validFrameDurations: nil)
    }

    func makeBuffer() -> CVPixelBuffer? {
        if pool == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        }
        var pb: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess else { return nil }
        return pb
    }
}

final class ProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: DeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = DeviceSource(localizedName: "Podcam")
        do { try provider.addDevice(deviceSource.device) } catch { fatalError("addDevice: \(error)") }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { p.manufacturer = "Podvoice" }
        return p
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: StreamSource!
    private var sink: SinkSource!
    let formats = kSizes.map { OutputFormat(width: $0.w, height: $0.h) }
    private var activeIndex = 0
    private var transfer: VTPixelTransferSession?
    private var placeholder: CVPixelBuffer?
    private var scaledPlaceholder: (index: Int, buffer: CVPixelBuffer)?

    private let queue = DispatchQueue(label: "podcam.camera", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var sourceActive = false
    private var sinkClient: CMIOExtensionClient?
    private var latest: CVPixelBuffer?
    private var latestTime = Date.distantPast

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName,
                                     deviceID: UUID(uuidString: "6E0F1C5A-6B2D-4C0B-9C1E-50D0CA4D0001")!,
                                     legacyDeviceID: nil, source: self)
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
        let streamFormats = formats.map(\.stream)
        source = StreamSource(localizedName: "Podcam Video", streamID: UUID(uuidString: "6E0F1C5A-6B2D-4C0B-9C1E-50D0CA4D0002")!,
                              formats: streamFormats, device: self)
        sink = SinkSource(localizedName: "Podcam Sink", streamID: UUID(uuidString: "6E0F1C5A-6B2D-4C0B-9C1E-50D0CA4D0003")!,
                          formats: streamFormats, device: self)
        do {
            try device.addStream(source.stream)
            try device.addStream(sink.stream)
        } catch { fatalError("addStream: \(error)") }
        placeholder = makePlaceholder()
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { p.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { p.model = "Podcam" }
        return p
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: - Estado

    /// Formato que eligio el programa que usa la camara.
    var activeFormatIndex: Int { queue.sync { activeIndex } }
    func setActiveFormat(_ index: Int) {
        guard formats.indices.contains(index) else { return }
        queue.async { self.activeIndex = index }
    }

    func startSource() { queue.async { self.sourceActive = true; self.updateTimer() } }
    func stopSource() { queue.async { self.sourceActive = false; self.updateTimer() } }
    func startSink(client: CMIOExtensionClient) { queue.async { self.sinkClient = client; self.updateTimer() } }
    func stopSink() { queue.async { self.sinkClient = nil; self.latest = nil; self.updateTimer() } }

    private func updateTimer() {
        let needed = sourceActive || sinkClient != nil
        if needed, timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .nanoseconds(Int(1_000_000_000 / kFPS)), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        } else if !needed, let t = timer {
            t.cancel()
            timer = nil
        }
    }

    private func tick() {
        if let client = sinkClient { consume(from: client) }
        guard sourceActive else { return }
        let fresh = Date().timeIntervalSince(latestTime) < 1.0
        let out = formats[activeIndex]
        let pb: CVPixelBuffer
        if fresh, let latest {
            guard let fitted = fit(latest, to: out) else { return }
            pb = fitted
        } else {
            // Imagen de "sin senal", escalada una sola vez por formato.
            if scaledPlaceholder?.index != activeIndex, let placeholder, let fitted = fit(placeholder, to: out) {
                scaledPlaceholder = (activeIndex, fitted)
            }
            guard let fitted = scaledPlaceholder?.buffer else { return }
            pb = fitted
        }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: kFPS), presentationTimeStamp: now,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, dataReady: true,
                                                 makeDataReadyCallback: nil, refcon: nil, formatDescription: out.description,
                                                 sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC)))
    }

    /// Devuelve el frame tal cual si ya tiene el tamano del formato; si no, lo escala.
    private func fit(_ pb: CVPixelBuffer, to out: OutputFormat) -> CVPixelBuffer? {
        if CVPixelBufferGetWidth(pb) == Int(out.width), CVPixelBufferGetHeight(pb) == Int(out.height) { return pb }
        guard let transfer, let dst = out.makeBuffer(),
              VTPixelTransferSessionTransferImage(transfer, from: pb, to: dst) == noErr else { return nil }
        return dst
    }

    private func consume(from client: CMIOExtensionClient) {
        sink.stream.consumeSampleBuffer(from: client) { [weak self] sample, sequence, _, _, _ in
            guard let self, let sample else { return }
            if let pb = CMSampleBufferGetImageBuffer(sample),
               CVPixelBufferGetWidth(pb) >= 16, CVPixelBufferGetWidth(pb) <= 3840,
               CVPixelBufferGetHeight(pb) >= 16, CVPixelBufferGetHeight(pb) <= 2160,
               CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA {
                self.queue.async { self.latest = pb; self.latestTime = Date() }
            }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            let output = CMIOExtensionScheduledOutput(sequenceNumber: sequence,
                                                      hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC)))
            self.sink.stream.notifyScheduledOutputChanged(output)
        }
    }

    /// Fondo gris oscuro con una barra roja: indica "Podcam activo, sin video del celular".
    private func makePlaceholder() -> CVPixelBuffer? {
        guard let pb = formats[0].makeBuffer() else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return pb }
        let stride = CVPixelBufferGetBytesPerRow(pb)
        let w = Int(kWidth), h = Int(kHeight)
        for y in 0..<h {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
            let inBar = y > h / 2 - 6 && y < h / 2 + 6
            for x in 0..<w {
                // BGRA en memoria = 0xAARRGGBB en little-endian
                row[x] = inBar && x > w / 3 && x < 2 * w / 3 ? 0xFFE5_484D : 0xFF1C_1C1E
            }
        }
        return pb
    }
}

final class StreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let formats: [CMIOExtensionStreamFormat]
    private unowned let device: DeviceSource

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], device: DeviceSource) {
        self.formats = formats
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .source,
                                     clockType: .hostTime, source: self)
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = device.activeFormatIndex }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: kFPS) }
        return p
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let index = streamProperties.activeFormatIndex { device.setActiveFormat(index) }
    }
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws { device.startSource() }
    func stopStream() throws { device.stopSource() }
}

final class SinkSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let formats: [CMIOExtensionStreamFormat]
    private unowned let device: DeviceSource
    private var client: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], device: DeviceSource) {
        self.formats = formats
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .sink,
                                     clockType: .hostTime, source: self)
    }


    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize,
         .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: kFPS) }
        if properties.contains(.streamSinkBufferQueueSize) { p.sinkBufferQueueSize = 1 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { p.sinkBuffersRequiredForStartup = 1 }
        return p
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        self.client = client
        return true
    }

    func startStream() throws {
        guard let client else { throw NSError(domain: "Podcam", code: 1) }
        device.startSink(client: client)
    }

    func stopStream() throws { device.stopSink() }
}
