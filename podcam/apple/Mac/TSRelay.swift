import Foundation
import Network

/// Reenvia el MPEG-TS del celular (tal cual, en su resolucion original) a 127.0.0.1:4748,
/// para que OBS lo abra con una "Fuente multimedia" sin importar si el celular llega por USB o WiFi.
final class TSRelay: ObservableObject {
    static let port: UInt16 = 4748
    static let url = "tcp://127.0.0.1:\(port)"

    @Published private(set) var clients = 0
    @Published private(set) var error: String?

    private final class Client {
        let conn: NWConnection
        var waitingKey = true   // empieza en un keyframe (que trae PAT/PMT)
        var pending = 0
        init(_ c: NWConnection) { conn = c }
    }

    private static let packet = 188
    private static let maxPending = 16 * 1024 * 1024
    private let queue = DispatchQueue(label: "podcam.relay")
    private var listener: NWListener?
    private var all = [ObjectIdentifier: Client]()
    private var phase = 0  // posicion dentro del paquete TS actual

    func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                let params = NWParameters(tls: nil, tcp: tcp)
                params.allowLocalEndpointReuse = true
                params.requiredInterfaceType = .loopback  // solo este Mac
                let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
                l.newConnectionHandler = { [weak self] c in self?.accept(c) }
                l.stateUpdateHandler = { [weak self] state in
                    if case .failed(let e) = state {
                        self?.publish(error: "Salida para OBS no disponible: \(e.localizedDescription)")
                    }
                }
                l.start(queue: queue)
                listener = l
            } catch {
                publish(error: "Salida para OBS no disponible: \(error.localizedDescription)")
            }
        }
    }

    /// Llamar al conectar con un celular: el flujo nuevo empieza alineado a paquetes TS.
    func resetStream() {
        queue.async { [self] in
            phase = 0
            all.values.forEach { $0.waitingKey = true }
        }
    }

    func feed(_ data: Data) {
        queue.async { [self] in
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
                c.conn.send(content: chunk, completion: .contentProcessed { [weak self] _ in
                    self?.queue.async { c.pending -= n }
                })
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

    private func accept(_ conn: NWConnection) {
        let c = Client(conn)
        let id = ObjectIdentifier(c)
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.queue.async {
                    guard let self, self.all.removeValue(forKey: id) != nil else { return }
                    self.publish(clients: self.all.count)
                }
            default: break
            }
        }
        // Lee y descarta lo que mande el cliente, para detectar cuando cierra.
        func drain() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, done, err in
                if done || err != nil { conn.cancel() } else { drain() }
            }
        }
        all[id] = c
        conn.start(queue: queue)
        drain()
        publish(clients: all.count)
    }

    private func publish(clients n: Int) { DispatchQueue.main.async { self.clients = n } }
    private func publish(error e: String) { DispatchQueue.main.async { self.error = e } }
}
