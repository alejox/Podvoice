import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import SystemExtensions

/// Lado de la app: instala la extension de camara (CoreMediaIO) y le envia los frames
/// por su "sink stream". Zoom, Meet, FaceTime, OBS, etc. ven la camara "Podcam".
final class VirtualCamera: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    static let extensionID = "com.podvoice.podcam.mac.camera"
    static let deviceName = "Podcam"

    @Published private(set) var status = "No instalada"
    @Published private(set) var connected = false

    private var deviceID: CMIOObjectID = 0
    private var sinkStreamID: CMIOStreamID = 0
    private var queue: CMSimpleQueue?
    private var lastAttempt = Date.distantPast
    private let lock = NSLock()

    override init() {
        super.init()
        DispatchQueue.global().async { _ = self.connectIfNeeded() }
    }

    // MARK: - Instalacion

    func install() {
        guard Bundle.main.bundlePath.hasPrefix("/Applications") else {
            status = "Mueve Podcam.app a la carpeta Aplicaciones para instalar la camara"
            return
        }
        let req = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
        status = "Instalando…"
    }

    func uninstall() {
        disconnect()
        let req = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        status = "Aprueba la camara en Ajustes del Sistema › General › Elementos de inicio y extensiones"
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        status = result == .completed ? "Instalada" : "Se activara al reiniciar el Mac"
        lastAttempt = .distantPast
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        status = "Error al instalar: \(error.localizedDescription)"
    }

    // MARK: - Envio de frames

    /// `pixelBuffer` debe ser BGRA de hasta 3840x2160 (lo garantiza VideoDecoder); la extension lo escala.
    func send(_ pixelBuffer: CVPixelBuffer) {
        guard connectIfNeeded(), let queue else { return }
        var fmt: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                           formatDescriptionOut: &fmt) == noErr, let fmt else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                       formatDescription: fmt, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else { return }
        if CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) {
            let status = CMSimpleQueueEnqueue(queue, element: Unmanaged.passRetained(sample).toOpaque())
            if status != noErr { Unmanaged.passUnretained(sample).release() }
        }
    }

    func disconnect() {
        lock.lock(); defer { lock.unlock() }
        if queue != nil { CMIODeviceStopStream(deviceID, sinkStreamID) }
        queue = nil
        DispatchQueue.main.async { self.connected = false }
    }

    /// Busca el dispositivo "Podcam" y abre su sink stream (reintenta cada 3 s).
    @discardableResult
    private func connectIfNeeded() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if queue != nil { return true }
        guard Date().timeIntervalSince(lastAttempt) > 3 else { return false }
        lastAttempt = Date()
        guard let dev = Self.findDevice(named: Self.deviceName) else {
            DispatchQueue.main.async {
                if self.status == "Instalada" || self.status.hasPrefix("Conectada") { self.status = "Instalada (esperando al sistema)" }
                else if self.status == "No instalada" || self.status.hasPrefix("Lista") { self.status = "No instalada" }
            }
            return false
        }
        let streams = Self.streams(of: dev)
        guard let sink = streams.first(where: { Self.direction(of: $0) == 0 }) ?? streams.last else { return false }
        var unmanagedQueue: Unmanaged<CMSimpleQueue>?
        let proc: CMIODeviceStreamQueueAlteredProc = { _, _, _ in }
        guard CMIOStreamCopyBufferQueue(sink, proc, nil, &unmanagedQueue) == noErr, let q = unmanagedQueue else { return false }
        queue = q.takeRetainedValue()
        deviceID = dev
        sinkStreamID = sink
        CMIODeviceStartStream(dev, sink)
        DispatchQueue.main.async { self.connected = true; self.status = "Lista: elige \"Podcam\" como camara en tus apps" }
        return true
    }

    // MARK: - CoreMediaIO

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func objectList(_ object: CMIOObjectID, _ selector: Int) -> [CMIOObjectID] {
        var addr = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &ids) == noErr else { return [] }
        return ids
    }

    private static func findDevice(named name: String) -> CMIOObjectID? {
        for dev in objectList(CMIOObjectID(kCMIOObjectSystemObject), Int(kCMIOHardwarePropertyDevices)) {
            var addr = address(Int(kCMIOObjectPropertyName))
            var cfName: Unmanaged<CFString>?
            var used: UInt32 = 0
            let status = withUnsafeMutablePointer(to: &cfName) {
                CMIOObjectGetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, $0)
            }
            if status == noErr, let n = cfName?.takeRetainedValue() as String?, n == name { return dev }
        }
        return nil
    }

    private static func streams(of device: CMIOObjectID) -> [CMIOStreamID] {
        objectList(device, Int(kCMIODevicePropertyStreams))
    }

    private static func direction(of stream: CMIOStreamID) -> UInt32 {
        var addr = address(Int(kCMIOStreamPropertyDirection))
        var dir: UInt32 = 99
        var used: UInt32 = 0
        _ = CMIOObjectGetPropertyData(stream, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &dir)
        return dir
    }
}
