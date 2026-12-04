#if canImport(Darwin)
import Darwin
import Foundation

/// Cliente de usbmuxd: abre una conexion TCP a un puerto del iPhone por el cable USB
/// (lo mismo que hacen Xcode e iTunes). En macOS usbmuxd escucha en /var/run/usbmuxd.
public enum USBMux {
    public struct Device: Hashable, Identifiable {
        public let id: Int          // DeviceID de usbmuxd
        public let serial: String   // UDID
        public let connectionType: String
    }

    public enum MuxError: Error, LocalizedError {
        case socket(String), protocolError(String), refused(Int)
        public var errorDescription: String? {
            switch self {
            case .socket(let s): return "usbmuxd: \(s)"
            case .protocolError(let s): return "usbmuxd: \(s)"
            case .refused(let code):
                return code == 3 ? "El iPhone rechazo la conexion: abre Podcam en el iPhone y pulsa Iniciar."
                                 : "usbmuxd rechazo la conexion (codigo \(code))."
            }
        }
    }

    static let socketPath = "/var/run/usbmuxd"

    /// iPhones conectados por cable.
    public static func listDevices() throws -> [Device] {
        let fd = try openMux()
        defer { close(fd) }
        try send(fd, ["MessageType": "ListDevices", "ClientVersionString": "podcam", "ProgName": "Podcam"], tag: 1)
        let reply = try receive(fd)
        let list = reply["DeviceList"] as? [[String: Any]] ?? []
        return list.compactMap { d in
            guard let props = d["Properties"] as? [String: Any], let id = props["DeviceID"] as? Int else { return nil }
            return Device(id: id, serial: props["SerialNumber"] as? String ?? "",
                          connectionType: props["ConnectionType"] as? String ?? "")
        }.filter { $0.connectionType == "USB" }
    }

    /// Devuelve un socket ya conectado al puerto `port` del iPhone (el llamador debe cerrarlo).
    public static func connect(deviceID: Int, port: UInt16) throws -> Int32 {
        let fd = try openMux()
        do {
            try send(fd, ["MessageType": "Connect", "ClientVersionString": "podcam", "ProgName": "Podcam",
                          "DeviceID": deviceID, "PortNumber": Int(port.bigEndian)], tag: 2)
            let reply = try receive(fd)
            let result = reply["Number"] as? Int ?? -1
            guard result == 0 else { throw MuxError.refused(result) }
            return fd
        } catch {
            close(fd); throw error
        }
    }

    private static func openMux() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MuxError.socket("socket() fallo") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for (i, c) in path.prefix(dst.count - 1).enumerated() { dst[i] = UInt8(bitPattern: c) }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else { close(fd); throw MuxError.socket("no se pudo abrir \(socketPath)") }
        return fd
    }

    private static func send(_ fd: Int32, _ msg: [String: Any], tag: UInt32) throws {
        let body = try PropertyListSerialization.data(fromPropertyList: msg, format: .xml, options: 0)
        var header = [UInt32(16 + body.count), 1, 8, tag].map { $0.littleEndian }  // version 1, tipo 8 = plist
        var packet = Data(bytes: &header, count: 16)
        packet.append(body)
        try writeAll(fd, packet)
    }

    private static func receive(_ fd: Int32) throws -> [String: Any] {
        let header = try readExactly(fd, 16)
        let len = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.load(as: UInt32.self))) }
        guard len >= 16, len < 1 << 20 else { throw MuxError.protocolError("cabecera invalida") }
        let body = try readExactly(fd, len - 16)
        guard let dict = try PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any] else {
            throw MuxError.protocolError("respuesta invalida")
        }
        return dict
    }

    static func writeAll(_ fd: Int32, _ d: Data) throws {
        try d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                guard n > 0 else { throw MuxError.socket("write fallo") }
                off += n
            }
        }
    }

    static func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var out = Data(count: count)
        var off = 0
        try out.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            while off < count {
                let n = Darwin.read(fd, raw.baseAddress! + off, count - off)
                guard n > 0 else { throw MuxError.socket("conexion cerrada") }
                off += n
            }
        }
        return out
    }
}
#endif
