import Foundation
import Network
import PodcamKit

/// Sirve el flujo MPEG-TS por TCP (puerto 4747) y lo anuncia por Bonjour.
/// Por WiFi el PC se conecta a la IP del iPhone; por USB llega a traves de usbmuxd.
final class StreamServer {
    var onClientsChanged: ((Int) -> Void)?
    var onClientJoined: (() -> Void)?
    var onError: ((String) -> Void)?

    private final class Client {
        let conn: NWConnection
        var waitingKey = true
        var pendingBytes = 0
        init(_ c: NWConnection) { conn = c }
    }

    private static let maxPending = 16 * 1024 * 1024  // 4K a 50 Mbps
    private let queue = DispatchQueue(label: "podcam.server")
    private var listener: NWListener?
    private var clients = [ObjectIdentifier: Client]()

    func start(serviceName: String) {
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                let params = NWParameters(tls: nil, tcp: tcp)
                params.allowLocalEndpointReuse = true
                let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: PodcamProtocol.port)!)
                l.service = NWListener.Service(name: serviceName, type: PodcamProtocol.bonjourType)
                l.newConnectionHandler = { [weak self] c in self?.accept(c) }
                l.stateUpdateHandler = { [weak self] state in
                    if case .failed(let e) = state {
                        // Suele pasar al volver de segundo plano: se reabre en restart().
                        self?.listener?.cancel(); self?.listener = nil
                        self?.onError?("Servidor: \(e.localizedDescription)")
                    }
                }
                l.start(queue: queue)
                listener = l
            } catch {
                onError?("No se pudo abrir el puerto \(PodcamProtocol.port): \(error.localizedDescription)")
            }
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel(); listener = nil
            clients.values.forEach { $0.conn.cancel() }
            clients.removeAll()
            onClientsChanged?(0)
        }
    }

    func send(_ data: Data, keyFrame: Bool) {
        queue.async { [self] in
            for c in clients.values {
                if c.waitingKey { guard keyFrame else { continue }; c.waitingKey = false }
                if c.pendingBytes > Self.maxPending {  // cliente lento: salta hasta el siguiente keyframe
                    c.waitingKey = !keyFrame
                    if c.waitingKey { continue }
                }
                c.pendingBytes += data.count
                let n = data.count
                c.conn.send(content: data, completion: .contentProcessed { [weak self] err in
                    c.pendingBytes -= n
                    if err != nil { self?.remove(c) }
                })
            }
        }
    }

    private func accept(_ conn: NWConnection) {
        let c = Client(conn)
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.remove(c)
            default: break
            }
        }
        conn.start(queue: queue)
        clients[ObjectIdentifier(c)] = c
        onClientsChanged?(clients.count)
        onClientJoined?()
    }

    private func remove(_ c: Client) {
        guard clients.removeValue(forKey: ObjectIdentifier(c)) != nil else { return }
        c.conn.cancel()
        onClientsChanged?(clients.count)
    }
}
