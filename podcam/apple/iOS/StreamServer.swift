import Foundation
import Network
import PodcamKit

/// Sirve el flujo MPEG-TS por TCP (puerto 4747) y lo anuncia por Bonjour.
/// Por WiFi el PC se conecta a la IP del iPhone; por USB llega a traves de usbmuxd.
/// Por la misma conexion, en sentido contrario, llegan comandos JSON (una linea cada uno).
final class StreamServer {
    /// (clientes conectados, alguno llega por USB)
    var onClientsChanged: ((Int, Bool) -> Void)?
    var onClientJoined: (() -> Void)?
    /// Comando recibido de un cliente (se llama en la cola del servidor).
    var onCommand: ((PhoneCommand) -> Void)?
    var onError: ((String) -> Void)?

    private final class Client {
        let conn: NWConnection
        var waitingKey = true
        var pendingBytes = 0
        var line = [UInt8]()   // linea de comando a medio recibir
        var skipping = false   // linea demasiado larga: se descarta hasta el siguiente salto
        let usb: Bool
        init(_ c: NWConnection, usb: Bool) { conn = c; self.usb = usb }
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
            onClientsChanged?(0, false)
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
        let c = Client(conn, usb: Self.isLoopback(conn.endpoint))
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.remove(c)
            default: break
            }
        }
        conn.start(queue: queue)
        clients[ObjectIdentifier(c)] = c
        notifyClients()
        onClientJoined?()
        receive(c)
    }

    /// usbmuxd entrega las conexiones del cable desde la propia maquina (loopback).
    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a): return a.isLoopback
        case .ipv6(let a): return a.isLoopback || "\(a)".contains("127.0.0.1")
        default: return false
        }
    }

    private func notifyClients() {
        onClientsChanged?(clients.count, clients.values.contains { $0.usb })
    }

    // MARK: - Comandos (computador -> celular)

    private func receive(_ c: Client) {
        c.conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.consume(data, from: c) }
            if error != nil { self.remove(c); return }
            // Si el otro lado cerro su mitad de escritura se deja de leer, pero se le sigue enviando.
            if isComplete { return }
            guard self.clients[ObjectIdentifier(c)] != nil else { return }
            self.receive(c)
        }
    }

    /// Separa por lineas; las invalidas, desconocidas o de mas de 1024 bytes se ignoran sin cerrar.
    private func consume(_ data: Data, from c: Client) {
        for byte in data {
            if byte == 0x0A {
                if !c.skipping, !c.line.isEmpty, let cmd = PhoneCommand.parse(Data(c.line)) { onCommand?(cmd) }
                c.line.removeAll(keepingCapacity: true)
                c.skipping = false
            } else if !c.skipping {
                c.line.append(byte)
                if c.line.count >= PhoneCommand.maxLineBytes {
                    c.line.removeAll(keepingCapacity: true)
                    c.skipping = true
                }
            }
        }
    }

    private func remove(_ c: Client) {
        guard clients.removeValue(forKey: ObjectIdentifier(c)) != nil else { return }
        c.conn.cancel()
        notifyClients()
    }
}
