import Foundation

/// Ajustes de imagen que se procesan en el computador (vista previa y camara virtual).
/// Valores enteros como en la especificacion; 0 = sin cambio.
struct ImageSettings: Codable, Equatable {
    enum Background: String, Codable {
        case off = "none", blur, color, image
    }

    // Luz y color: -100...100.
    var exp = 0
    var con = 0
    var sat = 0
    var temp = 0
    var tint = 0

    // Fondo.
    var background = Background.off
    /// Intensidad del desenfoque, 0...100.
    var blur = 60
    /// Color de fondo (sRGB, 0...1).
    var bgRed = 0.10
    var bgGreen = 0.42
    var bgBlue = 0.32

    // Encuadre.
    var follow = false
    /// Zoom digital en centesimas: 100...300.
    var zoom = 100
    var mirror = false
    /// Cuartos de vuelta en sentido horario: 0...3.
    var rotation = 0

    // Retoque: 0...100.
    var skin = 0
    var vignette = 0

    init() {}

    /// Tolerante: una clave que falte (ajustes guardados por otra version) queda en su valor por defecto.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exp = try c.decodeIfPresent(Int.self, forKey: .exp) ?? 0
        con = try c.decodeIfPresent(Int.self, forKey: .con) ?? 0
        sat = try c.decodeIfPresent(Int.self, forKey: .sat) ?? 0
        temp = try c.decodeIfPresent(Int.self, forKey: .temp) ?? 0
        tint = try c.decodeIfPresent(Int.self, forKey: .tint) ?? 0
        let bg = try c.decodeIfPresent(String.self, forKey: .background) ?? "none"
        background = Background(rawValue: bg) ?? Background.off
        blur = try c.decodeIfPresent(Int.self, forKey: .blur) ?? 60
        bgRed = try c.decodeIfPresent(Double.self, forKey: .bgRed) ?? 0.10
        bgGreen = try c.decodeIfPresent(Double.self, forKey: .bgGreen) ?? 0.42
        bgBlue = try c.decodeIfPresent(Double.self, forKey: .bgBlue) ?? 0.32
        follow = try c.decodeIfPresent(Bool.self, forKey: .follow) ?? false
        zoom = try c.decodeIfPresent(Int.self, forKey: .zoom) ?? 100
        mirror = try c.decodeIfPresent(Bool.self, forKey: .mirror) ?? false
        rotation = try c.decodeIfPresent(Int.self, forKey: .rotation) ?? 0
        skin = try c.decodeIfPresent(Int.self, forKey: .skin) ?? 0
        vignette = try c.decodeIfPresent(Int.self, forKey: .vignette) ?? 0
        clamp()
    }

    /// Deja cada valor dentro de su rango.
    mutating func clamp() {
        exp = min(100, max(-100, exp)); con = min(100, max(-100, con)); sat = min(100, max(-100, sat))
        temp = min(100, max(-100, temp)); tint = min(100, max(-100, tint))
        blur = min(100, max(0, blur)); zoom = min(300, max(100, zoom))
        rotation = ((rotation % 4) + 4) % 4
        skin = min(100, max(0, skin)); vignette = min(100, max(0, vignette))
    }

    var hasColorChanges: Bool { exp != 0 || con != 0 || sat != 0 || temp != 0 || tint != 0 }

    /// true si no hay nada que procesar: el frame original pasa tal cual.
    /// `hasBackgroundImage` indica si hay una imagen de fondo cargada (sin ella el modo imagen no hace nada).
    func isNeutral(hasBackgroundImage: Bool) -> Bool {
        if hasColorChanges { return false }
        if follow || zoom != 100 || mirror || rotation != 0 || skin != 0 || vignette != 0 { return false }
        switch background {
        case .off: return true
        case .image: return !hasBackgroundImage
        case .blur, .color: return false
        }
    }

    // MARK: - Ajustes rapidos

    struct Preset: Identifiable {
        let name: String
        let exp: Int, con: Int, sat: Int, temp: Int, tint: Int
        var id: String { name }
    }

    static let presets = [
        Preset(name: "Natural", exp: 0, con: 0, sat: 0, temp: 0, tint: 0),
        Preset(name: "Cálido", exp: 8, con: 6, sat: 10, temp: 45, tint: 0),
        Preset(name: "Estudio", exp: 14, con: 22, sat: -8, temp: -10, tint: 0),
        Preset(name: "B/N", exp: 4, con: 18, sat: -100, temp: 0, tint: 0),
    ]

    func matches(_ p: Preset) -> Bool {
        exp == p.exp && con == p.con && sat == p.sat && temp == p.temp && tint == p.tint
    }

    mutating func apply(_ p: Preset) {
        exp = p.exp; con = p.con; sat = p.sat; temp = p.temp; tint = p.tint
    }

    mutating func resetColor() {
        exp = 0; con = 0; sat = 0; temp = 0; tint = 0
    }

    // MARK: - Persistencia

    private static let defaultsKey = "imageSettings"

    static func load() -> ImageSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let s = try? JSONDecoder().decode(ImageSettings.self, from: data) else { return ImageSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
    }
}
