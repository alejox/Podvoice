import Foundation

/// Una resolucion que ofrece la camara actual del celular, con los fps que admite.
public struct PhoneResolution: Codable, Equatable {
    public var w: Int
    public var h: Int
    public var fps: [Int]

    public init(w: Int, h: Int, fps: [Int]) {
        self.w = w; self.h = h; self.fps = fps
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        w = try c.decodeIfPresent(Int.self, forKey: .w) ?? 0
        h = try c.decodeIfPresent(Int.self, forKey: .h) ?? 0
        fps = try c.decodeIfPresent([Int].self, forKey: .fps) ?? []
    }
}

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
    /// Opciones del selector de la camara actual, de mayor a menor (vacio si la app es antigua).
    public var resolutions: [PhoneResolution]
    /// "low" (Ahorro), "normal" o "high" (Maxima); "" si la app es antigua y no lo informa.
    public var quality: String
    /// La camara actual permite fijar la posicion del lente (false si la app es antigua).
    public var hasFocusPos: Bool
    /// Posicion del lente: 0 = lo mas cerca, 1 = lo mas lejos; redondeada a 2 decimales.
    public var focusPos: Double

    /// Maximo de entradas de `resolutions` que se publican.
    public static let maxResolutions = 12

    public init(v: Int = 1, name: String = "", platform: String = "ios", battery: Int = -1,
                camera: String = "back", cameras: [String] = ["back", "front"],
                zoom: Double = 1, minZoom: Double = 1, maxZoom: Double = 1, zooms: [Double] = [1],
                torch: Bool = false, hasTorch: Bool = false, mic: Bool = true, paused: Bool = false,
                focus: String = "auto", lock: Bool = false,
                width: Int = 0, height: Int = 0, fps: Int = 30, mbps: Int = 0,
                resolutions: [PhoneResolution] = [], quality: String = "normal",
                hasFocusPos: Bool = false, focusPos: Double = 0) {
        self.v = v; self.name = name; self.platform = platform; self.battery = battery
        self.camera = camera; self.cameras = cameras
        self.zoom = zoom; self.minZoom = minZoom; self.maxZoom = maxZoom; self.zooms = zooms
        self.torch = torch; self.hasTorch = hasTorch; self.mic = mic; self.paused = paused
        self.focus = focus; self.lock = lock
        self.width = width; self.height = height; self.fps = fps; self.mbps = mbps
        self.resolutions = resolutions; self.quality = quality
        self.hasFocusPos = hasFocusPos; self.focusPos = focusPos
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
        // Claves de la ampliacion 2: si faltan o vienen mal formadas no invalidan el resto del estado.
        resolutions = (try? c.decodeIfPresent([PhoneResolution].self, forKey: .resolutions)) ?? []
        quality = (try? c.decodeIfPresent(String.self, forKey: .quality)) ?? ""
        // Claves de la ampliacion 3: igual de tolerantes.
        hasFocusPos = (try? c.decodeIfPresent(Bool.self, forKey: .hasFocusPos)) ?? false
        let pos = (try? c.decodeIfPresent(Double.self, forKey: .focusPos)) ?? 0
        focusPos = pos.isFinite ? min(max(pos, 0), 1) : 0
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
    /// Resolucion y fps en caliente; viaja como texto "ANCHOxALTO@FPS", p. ej. "1920x1080@30".
    case resolution(width: Int, height: Int, fps: Int)
    /// "low", "normal" o "high".
    case quality(String)
    /// Posicion del enfoque manual: 0 = lo mas cerca, 1 = lo mas lejos. Pasa el enfoque a manual.
    case focusPos(Double)

    /// Valores validos de `quality`.
    public static let qualities = ["low", "normal", "high"]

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
        case .resolution(let w, let h, let f): name = "resolution"; value = "\(w)x\(h)@\(f)"
        case .quality(let s): name = "quality"; value = s
        case .focusPos(let p): name = "focusPos"; value = p.isFinite ? min(max(p, 0), 1) : 0.0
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
        case "resolution": return (value as? String).flatMap { parseResolution($0) }
        case "quality":
            guard let s = value as? String, qualities.contains(s) else { return nil }
            return .quality(s)
        case "focusPos":
            // Numero finito; fuera de 0..1 se recorta.
            guard !isBool(value), let n = value as? NSNumber else { return nil }
            let p = n.doubleValue
            return p.isFinite ? .focusPos(min(max(p, 0), 1)) : nil
        default: return nil
        }
    }

    /// "1920x1080@30" -> .resolution; nil si no tiene exactamente esa forma (solo digitos, valores positivos).
    private static func parseResolution(_ text: String) -> PhoneCommand? {
        let byFps = text.split(separator: "@", omittingEmptySubsequences: false)
        guard byFps.count == 2 else { return nil }
        let size = byFps[0].split(separator: "x", omittingEmptySubsequences: false)
        guard size.count == 2,
              let w = number(size[0]), let h = number(size[1]), let f = number(byFps[1]) else { return nil }
        return .resolution(width: w, height: h, fps: f)
    }

    /// Entero positivo de 1 a 5 digitos ASCII, sin signo ni espacios.
    private static func number(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.utf8.count <= 5,
              text.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let n = Int(text), n > 0 else { return nil }
        return n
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
