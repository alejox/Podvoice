import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.audio

// Extension de camara (CoreMediaIO). Expone el dispositivo "Podcam" con dos streams:
//  - source: lo que ven Zoom/Meet/FaceTime/OBS
//  - sink:   por donde la app Podcam le envia los frames del celular
// Sin frames del celular muestra una imagen de "sin senal".

let kWidth: Int32 = 1920
let kHeight: Int32 = 1080
let kFPS: Int32 = 30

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
    private var format: CMFormatDescription!
    private var pool: CVPixelBufferPool!
    private var placeholder: CVPixelBuffer?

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
        var fmt: CMFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
                                       width: kWidth, height: kHeight, extensions: nil, formatDescriptionOut: &fmt)
        format = fmt
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: kWidth, kCVPixelBufferHeightKey: kHeight,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        let duration = CMTime(value: 1, timescale: kFPS)
        let streamFormat = CMIOExtensionStreamFormat(formatDescription: format, maxFrameDuration: duration,
                                                     minFrameDuration: duration, validFrameDurations: nil)
        source = StreamSource(localizedName: "Podcam Video", streamID: UUID(uuidString: "6E0F1C5A-6B2D-4C0B-9C1E-50D0CA4D0002")!,
                              format: streamFormat, device: self)
        sink = SinkSource(localizedName: "Podcam Sink", streamID: UUID(uuidString: "6E0F1C5A-6B2D-4C0B-9C1E-50D0CA4D0003")!,
                          format: streamFormat, device: self)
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
        guard let pb = (fresh ? latest : nil) ?? placeholder else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: kFPS), presentationTimeStamp: now,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, dataReady: true,
                                                 makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(now.seconds * Double(NSEC_PER_SEC)))
    }

    private func consume(from client: CMIOExtensionClient) {
        sink.stream.consumeSampleBuffer(from: client) { [weak self] sample, sequence, _, _, _ in
            guard let self, let sample else { return }
            if let pb = CMSampleBufferGetImageBuffer(sample),
               CVPixelBufferGetWidth(pb) == Int(kWidth), CVPixelBufferGetHeight(pb) == Int(kHeight),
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
        var pb: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess, let pb else { return nil }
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
    private let format: CMIOExtensionStreamFormat
    private unowned let device: DeviceSource

    init(localizedName: String, streamID: UUID, format: CMIOExtensionStreamFormat, device: DeviceSource) {
        self.format = format
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .source,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }
    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: kFPS) }
        return p
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }
    func startStream() throws { device.startSource() }
    func stopStream() throws { device.stopSource() }
}

final class SinkSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let format: CMIOExtensionStreamFormat
    private unowned let device: DeviceSource
    private var client: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, format: CMIOExtensionStreamFormat, device: DeviceSource) {
        self.format = format
        self.device = device
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .sink,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }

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
