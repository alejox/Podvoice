import Foundation

/// Estado del celular que viaja dentro del MPEG-TS (PID 0x0120) hacia el computador.
public struct PhoneState: Codable, Equatable {
    public var v: Int
    public var name: String
    public var platform: String
    public var battery: Int
    public var camera: String
    public var cameras: [String]
    public var zoom: Double
    public var minZoom: Double
    public var maxZoom: Double
    public var zooms: [Double]
    public var torch: Bool
    public var hasTorch: Bool
    public var mic: Bool
    public var paused: Bool
    public var focus: String
    public var lock: Bool
    public var width: Int
    public var height: Int
    public var fps: Int
    public var mbps: Int

    public init(v: Int = 1, name: String = "", platform: String = "ios", battery: Int = -1,
                camera: String = "back", cameras: [String] = ["back", "front"],
                zoom: Double = 1, minZoom: Double = 1, maxZoom: Double = 1, zooms: [Double] = [1],
                torch: Bool = false, hasTorch: Bool = false, mic: Bool = true, paused: Bool = false,
                focus: String = "auto", lock: Bool = false,
                width: Int = 0, height: Int = 0, fps: Int = 30, mbps: Int = 0) {
        self.v = v; self.name = name; self.platform = platform; self.battery = battery
        self.camera = camera; self.cameras = cameras
        self.zoom = zoom; self.minZoom = minZoom; self.maxZoom = maxZoom; self.zooms = zooms
        self.torch = torch; self.hasTorch = hasTorch; self.mic = mic; self.paused = paused
        self.focus = focus; self.lock = lock
        self.width = width; self.height = height; self.fps = fps; self.mbps = mbps
    }

    /// Tolerante: si falta una clave (app mas antigua o mas nueva) se usa el valor por defecto.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        platform = try c.decodeIfPresent(String.self, forKey: .platform) ?? ""
        battery = try c.decodeIfPresent(Int.self, forKey: .battery) ?? -1
        camera = try c.decodeIfPresent(String.self, forKey: .camera) ?? "back"
        cameras = try c.decodeIfPresent([String].self, forKey: .cameras) ?? []
        zoom = try c.decodeIfPresent(Double.self, forKey: .zoom) ?? 1
        minZoom = try c.decodeIfPresent(Double.self, forKey: .minZoom) ?? 1
        maxZoom = try c.decodeIfPresent(Double.self, forKey: .maxZoom) ?? 1
        zooms = try c.decodeIfPresent([Double].self, forKey: .zooms) ?? []
        torch = try c.decodeIfPresent(Bool.self, forKey: .torch) ?? false
        hasTorch = try c.decodeIfPresent(Bool.self, forKey: .hasTorch) ?? false
        mic = try c.decodeIfPresent(Bool.self, forKey: .mic) ?? true
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        focus = try c.decodeIfPresent(String.self, forKey: .focus) ?? "auto"
        lock = try c.decodeIfPresent(Bool.self, forKey: .lock) ?? false
        width = try c.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try c.decodeIfPresent(Int.self, forKey: .height) ?? 0
        fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 0
        mbps = try c.decodeIfPresent(Int.self, forKey: .mbps) ?? 0
    }
}

/// Comando del computador al celular: una linea JSON por la misma conexion TCP.
public enum PhoneCommand: Equatable {
    case camera(String)
    case zoom(Double)
    case torch(Bool)
    case mic(Bool)
    case pause(Bool)
    case focus(String)
    case lock(Bool)

    /// Tamano maximo de una linea (incluido el salto).
    public static let maxLineBytes = 1024

    /// JSON + "\n", p. ej. {"cmd":"zoom","value":2}
    public func line() -> Data {
        let name: String
        let value: Any
        switch self {
        case .camera(let s): name = "camera"; value = s
        case .zoom(let z): name = "zoom"; value = z.isFinite ? z : 1.0
        case .torch(let b): name = "torch"; value = b
        case .mic(let b): name = "mic"; value = b
        case .pause(let b): name = "pause"; value = b
        case .focus(let s): name = "focus"; value = s
        case .lock(let b): name = "lock"; value = b
        }
        let obj: [String: Any] = ["cmd": name, "value": value]
        var out = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
        out.append(0x0A)
        return out
    }

    /// Devuelve nil si la linea no es JSON valido o el comando no se conoce.
    public static func parse(_ line: Data) -> PhoneCommand? {
        guard !line.isEmpty, line.count <= maxLineBytes,
              let obj = (try? JSONSerialization.jsonObject(with: line, options: [])) as? [String: Any],
              let cmd = obj["cmd"] as? String, let value = obj["value"] else { return nil }
        switch cmd {
        case "camera": return (value as? String).map { PhoneCommand.camera($0) }
        case "focus": return (value as? String).map { PhoneCommand.focus($0) }
        case "zoom":
            guard !isBool(value), let n = value as? NSNumber else { return nil }
            let z = n.doubleValue
            return z.isFinite ? .zoom(z) : nil
        case "torch": return bool(value).map { PhoneCommand.torch($0) }
        case "mic": return bool(value).map { PhoneCommand.mic($0) }
        case "pause": return bool(value).map { PhoneCommand.pause($0) }
        case "lock": return bool(value).map { PhoneCommand.lock($0) }
        default: return nil
        }
    }

    private static func isBool(_ value: Any) -> Bool {
        guard let n = value as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    private static func bool(_ value: Any) -> Bool? {
        isBool(value) ? (value as? NSNumber)?.boolValue : nil
    }
}

/// Formato del mensaje de estado: "PCS1" + longitud (2 bytes big-endian) + JSON UTF-8,
/// repartido en paquetes TS del PID 0x0120 (que no figura en el PMT).
public enum StatePacket {
    public static let pid = 0x120
    public static let magic: [UInt8] = [0x50, 0x43, 0x53, 0x31]
    public static let maxJSONBytes = 4096

    /// Mensaje completo (magic + longitud + JSON), o nil si no se puede codificar o excede el maximo.
    public static func message(_ state: PhoneState) -> [UInt8]? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let json = try? enc.encode(state), !json.isEmpty, json.count <= maxJSONBytes else { return nil }
        var out = magic
        out.append(UInt8(json.count >> 8))
        out.append(UInt8(json.count & 0xFF))
        out.append(contentsOf: json)
        return out
    }
}
