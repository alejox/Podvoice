import AVFoundation
import Foundation
import PodcamKit
import UIKit

enum StreamResolution: Int, CaseIterable, Identifiable {
    case p2160 = 2160, p1080 = 1080, p720 = 720, p540 = 540
    var id: Int { rawValue }
    var label: String { self == .p2160 ? "4K" : "\(rawValue)p" }
    var size: (Int, Int) {
        switch self {
        case .p2160: return (3840, 2160)
        case .p1080: return (1920, 1080)
        case .p720: return (1280, 720)
        case .p540: return (960, 540)
        }
    }
    /// Bitrate recomendado (Mbps) para esta resolucion.
    var suggestedMbps: Int { self == .p2160 ? 30 : self == .p1080 ? 12 : 8 }
    var preset: AVCaptureSession.Preset {
        switch self {
        case .p2160: return .hd4K3840x2160
        case .p1080: return .hd1920x1080
        case .p720: return .hd1280x720
        case .p540: return .iFrame960x540
        }
    }
}

/// Camara + microfono -> H.264/AAC -> MPEG-TS -> clientes TCP (mismo protocolo que la app Android).
final class CameraStreamer: NSObject, ObservableObject,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {

    @Published private(set) var isStreaming = false
    @Published private(set) var clients = 0
    @Published private(set) var status = "Detenido"
    @Published private(set) var errorMessage: String?

    @Published var useBackCamera = UserDefaults.standard.object(forKey: "back") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useBackCamera, forKey: "back"); reconfigureIfRunning() }
    }
    @Published var resolution = StreamResolution(rawValue: UserDefaults.standard.integer(forKey: "res")) ?? .p1080 {
        didSet {
            UserDefaults.standard.set(resolution.rawValue, forKey: "res")
            // Al subir a 4K, sube tambien la calidad (8 Mbps en 4K se ve borroso).
            if resolution == .p2160, bitrateMbps < 20 { bitrateMbps = resolution.suggestedMbps }
            reconfigureIfRunning()
        }
    }
    /// Resoluciones que soportan las camaras de este iPhone (4K en la mayoria desde el iPhone 6s).
    let supportedResolutions: [StreamResolution] = {
        let cams = [AVCaptureDevice.Position.back, .front].compactMap {
            AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: $0)
        }
        return StreamResolution.allCases.filter { r in cams.contains { $0.supportsSessionPreset(r.preset) } }
    }()
    @Published var bitrateMbps = (UserDefaults.standard.object(forKey: "mbps") as? Int) ?? 8 {
        didSet { UserDefaults.standard.set(bitrateMbps, forKey: "mbps"); reconfigureIfRunning() }
    }
    @Published var micEnabled = UserDefaults.standard.object(forKey: "mic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(micEnabled, forKey: "mic"); audioQueue.async { self.audioEncoder.muted = !self.micEnabled } }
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
    private var outputsAdded = false
    private let fps = 30

    override init() {
        super.init()
        videoEncoder.onEncoded = { [weak self] au, pts, key, params in
            guard let self else { return }
            if let params { self.mux.setVideoConfig(params) }
            self.server.send(self.mux.muxVideo(au, ptsUs: pts, keyFrame: key), keyFrame: key)
        }
        audioEncoder.onFormat = { [weak self] rate, ch in self?.mux.setAudioConfig(sampleRate: rate, channels: ch) }
        audioEncoder.onEncoded = { [weak self] aac, pts in
            guard let self else { return }
            self.server.send(self.mux.muxAudio(aac, ptsUs: pts), keyFrame: false)
        }
        audioEncoder.muted = !micEnabled
        server.onClientJoined = { [weak self] in self?.videoEncoder.requestKeyFrame() }
        server.onClientsChanged = { [weak self] n in DispatchQueue.main.async { self?.clients = n; self?.updateStatus() } }
        server.onError = { [weak self] msg in DispatchQueue.main.async { self?.errorMessage = msg } }
        NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
                                               name: AVCaptureSession.wasInterruptedNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(interruptionEnded),
                                               name: AVCaptureSession.interruptionEndedNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(willEnterForeground),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    /// Al volver de segundo plano o desbloquear: reabre el servidor y la camara para que el PC se reconecte solo.
    @objc private func willEnterForeground() {
        guard isStreaming else { return }
        server.stop()
        server.start(serviceName: UIDevice.current.name)
        UIApplication.shared.isIdleTimerDisabled = true
        sessionQueue.async {
            if !self.session.isRunning { self.session.startRunning() }
            self.videoEncoder.requestKeyFrame()
        }
        errorMessage = nil
        updateStatus()
    }

    // MARK: - Control

    func start() {
        errorMessage = nil
        Task {
            let cam = await AVCaptureDevice.requestAccess(for: .video)
            let mic = await AVCaptureDevice.requestAccess(for: .audio)
            await MainActor.run {
                guard cam else { self.errorMessage = "Permite el acceso a la camara en Ajustes › Podcam."; return }
                if !mic { self.errorMessage = "Sin microfono: se transmitira solo video." }
                self.isStreaming = true
                UIApplication.shared.isIdleTimerDisabled = true
                self.server.start(serviceName: UIDevice.current.name)
                self.sessionQueue.async { self.configure(); self.session.startRunning() }
                self.updateStatus()
            }
        }
    }

    func stop() {
        isStreaming = false
        UIApplication.shared.isIdleTimerDisabled = false
        sessionQueue.async {
            self.session.stopRunning()
            self.videoEncoder.invalidate()
        }
        server.stop()
        updateStatus()
    }

    private func reconfigureIfRunning() {
        guard isStreaming else { return }
        sessionQueue.async { self.configure() }
    }

    private func updateStatus() {
        status = !isStreaming ? "Detenido"
            : clients == 0 ? "Transmitiendo · esperando al PC"
            : "Transmitiendo · \(clients) conectado\(clients > 1 ? "s" : "")"
    }

    @objc private func interrupted() {
        DispatchQueue.main.async { self.status = "Pausado: iOS apaga la camara al bloquear o salir de la app. Vuelve a Podcam y sigue sola." }
    }

    @objc private func interruptionEnded() { DispatchQueue.main.async { self.updateStatus() } }

    // MARK: - Captura (en sessionQueue)

    private func configure() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.inputs.forEach { session.removeInput($0) }

        let position: AVCaptureDevice.Position = useBackCamera ? .back : .front
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let camInput = try? AVCaptureDeviceInput(device: camera), session.canAddInput(camInput) else {
            DispatchQueue.main.async { self.errorMessage = "No se pudo abrir la camara." }
            return
        }
        session.addInput(camInput)
        if let mic = AVCaptureDevice.default(for: .audio), let micInput = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micInput) {
            session.addInput(micInput)
        }
        var res = resolution
        if !session.canSetSessionPreset(res.preset) {
            // Esta camara (p. ej. la frontal) no llega a esa resolucion: usa la mayor disponible.
            res = StreamResolution.allCases.first { $0.rawValue < resolution.rawValue && session.canSetSessionPreset($0.preset) } ?? .p720
        }
        session.sessionPreset = res.preset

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
        if (try? camera.lockForConfiguration()) != nil {
            let d = CMTime(value: 1, timescale: CMTimeScale(fps))
            let ranges = camera.activeFormat.videoSupportedFrameRateRanges
            if ranges.contains(where: { $0.minFrameDuration <= d && d <= $0.maxFrameDuration }) {
                camera.activeVideoMinFrameDuration = d
                camera.activeVideoMaxFrameDuration = d
            }
            if camera.isFocusModeSupported(.continuousAutoFocus) { camera.focusMode = .continuousAutoFocus }
            camera.unlockForConfiguration()
        }
        let (w, h) = res.size
        if res != resolution {
            DispatchQueue.main.async { self.errorMessage = "Esta camara llega hasta \(res.label): se usa \(res.label)." }
        }
        videoEncoder.configure(width: Int32(w), height: Int32(h), fps: fps, bitrate: bitrateMbps * 1_000_000)
        videoEncoder.requestKeyFrame()
    }

    // MARK: - Muestras

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            videoEncoder.encode(pb, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        } else if output === audioOutput {
            audioEncoder.encode(sampleBuffer)
        }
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
