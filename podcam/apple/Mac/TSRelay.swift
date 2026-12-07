import Darwin
import Foundation

/// Reenvia el MPEG-TS del celular (tal cual, en su resolucion original) a 127.0.0.1:4748 para OBS
/// (plugin Podcam o "Fuente multimedia"), llegue el celular por USB o por WiFi.
/// Lo que escriba el cliente (lineas JSON de comandos del dock de OBS) se entrega en `onCommand`.
/// Sockets BSD directos: un `bind` explicito a 127.0.0.1 es lo mas predecible para clientes locales.
final class TSRelay: ObservableObject {
    static let port: UInt16 = 4748
    static let url = "tcp://127.0.0.1:\(port)"

    @Published private(set) var clients = 0
    @Published private(set) var error: String?

    /// Linea de comando recibida de un cliente (sin el salto de linea). Se llama desde un hilo propio.
    var onCommand: ((Data) -> Void)?

    private final class Client {
        let fd: Int32
        let writer: DispatchQueue
        var waitingKey = true   // empieza en un keyframe (que trae PAT/PMT); solo en `state`
        var pending = 0         // bytes en cola; solo en `state`
        private let lock = NSLock()
        private var closedFlag = false
        var closed: Bool {
            get { lock.lock(); defer { lock.unlock() }; return closedFlag }
            set { lock.lock(); closedFlag = newValue; lock.unlock() }
        }
        init(fd: Int32) {
            self.fd = fd
            writer = DispatchQueue(label: "podcam.relay.client")
        }
    }

    private static let packet = 188
    private static let maxPending = 16 * 1024 * 1024
    private static let maxLine = 1024
    private let state = DispatchQueue(label: "podcam.relay")
    private var listenFD: Int32 = -1
    private var all = [ObjectIdentifier: Client]()
    private var phase = 0  // posicion dentro del paquete TS actual

    func start() {
        state.async { [self] in
            guard listenFD < 0 else { return }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return publish(error: "Salida para OBS no disponible") }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = Self.port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))  // solo este Mac
            let bound = withUnsafePointer(to: &addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, listen(fd, 8) == 0 else {
                let reason = String(cString: strerror(errno))
                close(fd)
                return publish(error: "Salida para OBS no disponible: \(reason)")
            }
            listenFD = fd
            Thread.detachNewThread { [weak self] in self?.acceptLoop(fd) }
        }
    }

    /// Llamar al conectar con un celular: el flujo nuevo empieza alineado a paquetes TS.
    func resetStream() {
        state.async { [self] in
            phase = 0
            all.values.forEach { $0.waitingKey = true }
        }
    }

    func feed(_ data: Data) {
        state.async { [self] in
            let start = phase
            phase = (phase + data.count) % Self.packet
            for c in all.values {
                var chunk = data
                if c.pending > Self.maxPending { c.waitingKey = true }  // OBS va lento: salta al siguiente keyframe
                if c.waitingKey {
                    guard let i = Self.patOffset(in: data, phase: start) else { continue }
                    chunk = data.subdata(in: data.index(data.startIndex, offsetBy: i)..<data.endIndex)
                    c.waitingKey = false
                }
                let n = chunk.count
                c.pending += n
                c.writer.async { [weak self] in
                    guard let self else { return }
                    if !self.write(chunk, to: c) { self.remove(c) }
                    self.state.async { c.pending -= n }
                }
            }
        }
    }

    /// Posicion del primer paquete con PAT (PID 0, inicio de seccion) alineado a 188 bytes.
    static func patOffset(in data: Data, phase: Int) -> Int? {
        data.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Int? in
            var i = phase == 0 ? 0 : packet - phase
            while i + 3 <= b.count {
                if b[i] == 0x47, b[i + 1] & 0x40 != 0, b[i + 1] & 0x1F == 0, b[i + 2] == 0 { return i }
                i += packet
            }
            return nil
        }
    }

    // MARK: - Clientes

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                return
            }
            var one: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 5, tv_usec: 0)  // un cliente colgado no bloquea para siempre
            setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let client = Client(fd: c)
            state.async { [self] in
                all[ObjectIdentifier(client)] = client
                publish(clients: all.count)
            }
            Thread.detachNewThread { [weak self] in self?.readLoop(client) }
        }
    }

    /// Lee las lineas de comando del cliente. Es el unico dueno del descriptor: lo cierra al terminar.
    private func readLoop(_ c: Client) {
        var line = Data()
        let capacity = 1024
        var buffer = [UInt8](repeating: 0, count: capacity)
        while true {
            let n = recv(c.fd, &buffer, capacity, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            for byte in buffer[0..<n] {
                if byte == 0x0A {
                    if !line.isEmpty && line.count <= Self.maxLine { onCommand?(line) }
                    line.removeAll(keepingCapacity: true)
                } else if line.count <= Self.maxLine {
                    line.append(byte)  // una linea demasiado larga se descarta al llegar su fin
                }
            }
        }
        state.sync { removeNow(c) }
        c.writer.sync {}  // espera a que terminen los envios pendientes antes de cerrar
        close(c.fd)
    }

    private func write(_ data: Data, to c: Client) -> Bool {
        if c.closed { return false }
        return data.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> Bool in
            guard let base = b.baseAddress else { return true }
            var sent = 0
            while sent < b.count {
                let n = Darwin.send(c.fd, base + sent, b.count - sent, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    /// Saca al cliente de la lista y despierta a su hilo de lectura, que es quien cierra el descriptor.
    private func remove(_ c: Client) {
        state.async { [self] in removeNow(c) }
    }

    /// Solo dentro de `state`. El descriptor sigue abierto aqui (lo cierra `readLoop` despues).
    private func removeNow(_ c: Client) {
        guard all.removeValue(forKey: ObjectIdentifier(c)) != nil else { return }
        c.closed = true
        shutdown(c.fd, SHUT_RDWR)
        publish(clients: all.count)
    }

    private func publish(clients n: Int) { DispatchQueue.main.async { self.clients = n } }
    private func publish(error e: String) { DispatchQueue.main.async { self.error = e } }
}
