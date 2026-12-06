import Darwin
import Foundation
import Network
import PodcamKit

/// Un celular al que podemos conectarnos.
enum PhoneSource: Hashable, Identifiable {
    case bonjour(name: String, endpoint: NWEndpoint)
    case wifi(host: String)
    case iPhoneUSB(USBMux.Device)
    case androidUSB(serial: String, model: String)

    var id: String {
        switch self {
        case .bonjour(let name, _): return "bonjour:\(name)"
        case .wifi(let host): return "wifi:\(host)"
        case .iPhoneUSB(let d): return "iphone:\(d.serial)"
        case .androidUSB(let serial, _): return "android:\(serial)"
        }
    }

    var title: String {
        switch self {
        case .bonjour(let name, _): return name
        case .wifi(let host): return host
        case .iPhoneUSB: return "iPhone (USB)"
        case .androidUSB(_, let model): return "\(model) (USB)"
        }
    }

    var subtitle: String {
        switch self {
        case .bonjour: return "WiFi · encontrado en la red"
        case .wifi: return "WiFi · IP manual"
        case .iPhoneUSB(let d): return "USB · \(d.serial.prefix(8))…"
        case .androidUSB(let serial, _): return "USB · adb \(serial)"
        }
    }

    var isUSB: Bool {
        switch self {
        case .iPhoneUSB, .androidUSB: return true
        default: return false
        }
    }
}

/// Flujo de bytes desde el celular, venga de un socket TCP, de usbmuxd o de adb forward.
/// `send` escribe en sentido contrario (comandos del control remoto) por la misma conexion.
protocol ByteStream: AnyObject {
    func start(onData: @escaping (Data) -> Void, onClose: @escaping (String?) -> Void)
    func send(_ data: Data)
    func cancel()
}

/// TCP con Network.framework (WiFi, Bonjour y adb forward a 127.0.0.1).
final class NWByteStream: ByteStream {
    private let conn: NWConnection
    private let queue = DispatchQueue(label: "podcam.nwstream")
    private var closed = false

    init(endpoint: NWEndpoint) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        conn = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
    }

    func start(onData: @escaping (Data) -> Void, onClose: @escaping (String?) -> Void) {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let e): self?.finish(onClose, e.localizedDescription)
            case .waiting(let e): self?.finish(onClose, "No se pudo conectar: \(e.localizedDescription)")
            case .cancelled: self?.finish(onClose, nil)
            default: break
            }
        }
        conn.start(queue: queue)
        receive(onData, onClose)
    }

    private func receive(_ onData: @escaping (Data) -> Void, _ onClose: @escaping (String?) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty { onData(data) }
            if let err { self.finish(onClose, err.localizedDescription); return }
            if done { self.finish(onClose, "El celular cerro la conexion"); return }
            self.receive(onData, onClose)
        }
    }

    private func finish(_ onClose: (String?) -> Void, _ reason: String?) {
        guard !closed else { return }
        closed = true
        conn.cancel()
        onClose(reason)
    }

    /// Network.framework encola el envio si la conexion aun no esta lista.
    func send(_ data: Data) {
        queue.async {
            guard !self.closed else { return }
            self.conn.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    func cancel() { queue.async { if !self.closed { self.closed = true; self.conn.cancel() } } }
}

/// Socket POSIX ya conectado (usbmuxd).
final class FDByteStream: ByteStream {
    private let fd: Int32
    private var cancelled = false
    private let lock = NSLock()
    private let writeQueue = DispatchQueue(label: "podcam.fdstream.write")

    init(fd: Int32) {
        self.fd = fd
        // Si el iPhone cierra, write() debe devolver error en vez de matar la app con SIGPIPE.
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Los comandos son lineas cortas: se escriben enteras con el candado tomado para no
    /// competir con el cierre del descriptor.
    func send(_ data: Data) {
        writeQueue.async {
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.cancelled else { return }
            let bytes = [UInt8](data)
            var off = 0
            while off < bytes.count {
                let n = bytes[off...].withUnsafeBytes { Darwin.write(self.fd, $0.baseAddress!, $0.count) }
                if n <= 0 { return }
                off += n
            }
        }
    }

    func start(onData: @escaping (Data) -> Void, onClose: @escaping (String?) -> Void) {
        Thread {
            var buf = [UInt8](repeating: 0, count: 256 * 1024)
            while true {
                let n = buf.withUnsafeMutableBytes { Darwin.read(self.fd, $0.baseAddress!, $0.count) }
                if n <= 0 {
                    self.lock.lock(); let wasCancelled = self.cancelled; self.cancelled = true; self.lock.unlock()
                    if !wasCancelled { close(self.fd) }
                    onClose(wasCancelled ? nil : "El iPhone cerro la conexion")
                    return
                }
                onData(Data(buf[0..<n]))
            }
        }.start()
    }

    func cancel() {
        lock.lock(); let was = cancelled; cancelled = true; lock.unlock()
        if !was { shutdown(fd, SHUT_RDWR); close(fd) }
    }
}

/// adb (Android Platform-Tools): lista de equipos y `adb forward`.
enum ADB {
    static func path() -> String? {
        let fm = FileManager.default
        var candidates = [String]()
        if let env = ProcessInfo.processInfo.environment["ANDROID_HOME"] { candidates.append(env + "/platform-tools/adb") }
        candidates += [NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
                       "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                       Bundle.main.bundlePath + "/Contents/Resources/adb"]
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    @discardableResult
    static func run(_ args: [String]) -> (ok: Bool, output: String) {
        guard let adb = path() else { return (false, "adb no encontrado") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (false, error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self))
    }

    /// (serial, modelo) de los Android conectados con depuracion USB autorizada.
    static func devices() -> [(String, String)] {
        let r = run(["devices", "-l"])
        guard r.ok else { return [] }
        return r.output.split(separator: "\n").dropFirst().compactMap { line in
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, parts[1] == "device" else { return nil }
            let model = parts.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)).replacingOccurrences(of: "_", with: " ") }
            return (String(parts[0]), model ?? "Android")
        }
    }
}

enum ConnectError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let m) = self { return m }; return nil }
}

/// Abre el flujo hacia un celular.
func openStream(to source: PhoneSource) throws -> ByteStream {
    let port = NWEndpoint.Port(rawValue: PodcamProtocol.port)!
    switch source {
    case .bonjour(_, let endpoint):
        return NWByteStream(endpoint: endpoint)
    case .wifi(let host):
        return NWByteStream(endpoint: .hostPort(host: NWEndpoint.Host(host), port: port))
    case .iPhoneUSB(let device):
        return FDByteStream(fd: try USBMux.connect(deviceID: device.id, port: PodcamProtocol.port))
    case .androidUSB(let serial, _):
        let p = String(PodcamProtocol.port)
        let r = ADB.run(["-s", serial, "forward", "tcp:\(p)", "tcp:\(p)"])
        guard r.ok else { throw ConnectError.message("adb forward fallo: \(r.output)") }
        return NWByteStream(endpoint: .hostPort(host: "127.0.0.1", port: port))
    }
}
