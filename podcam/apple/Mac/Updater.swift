import AppKit
import CryptoKit
import Foundation

/// Actualizacion automatica desde las Releases del repo: cada build de CI publica latest.json con la
/// URL y la huella SHA-256 del DMG. Si hay una version mas nueva la descarga, la verifica y, cuando
/// no hay un celular conectado, reemplaza la app y la vuelve a abrir.
final class Updater: ObservableObject {
    static let manifestURL = URL(string: "https://github.com/alejox/Podvoice/releases/download/podcam-latest/latest.json")!

    enum State: Equatable {
        case idle, checking, upToDate, downloading(String), ready(String), installing(String), failed(String), manualOnly(String)
    }

    @Published private(set) var state = State.idle
    /// La app lo consulta para no reiniciarse en medio de una transmision.
    var isBusy: () -> Bool = { false }

    let currentBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"

    private struct Manifest: Decodable {
        struct Asset: Decodable { let url: URL; let sha256: String }
        let version: String
        let build: Int
        let mac: Asset
    }

    private var timer: Timer?
    private var staged: (version: String, app: URL)?
    private let fm = FileManager.default

    func start() {
        check()
        timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in
            self?.check()
            self?.installIfIdle()
        }
    }

    func check() {
        switch state {
        case .checking, .downloading, .installing, .ready: return
        default: break
        }
        state = .checking
        var req = URLRequest(url: Self.manifestURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            guard let self else { return }
            guard let data, let m = try? JSONDecoder().decode(Manifest.self, from: data) else {
                self.set(.failed("No se pudo buscar actualizaciones\(error.map { ": \($0.localizedDescription)" } ?? "")"))
                return
            }
            guard m.build > self.currentBuild else { self.set(.upToDate); return }
            if let reason = self.cannotReplaceReason() { self.set(.manualOnly("Version \(m.version) disponible. \(reason)")); return }
            self.download(m)
        }.resume()
    }

    /// Instala ya la version descargada (boton "Actualizar ahora").
    func installNow() {
        guard let staged else { return }
        install(staged.app, version: staged.version)
    }

    func installIfIdle() {
        guard let staged, !isBusy() else { return }
        install(staged.app, version: staged.version)
    }

    // MARK: - Descarga y verificacion

    private func download(_ m: Manifest) {
        set(.downloading(m.version))
        URLSession.shared.downloadTask(with: m.mac.url) { [weak self] tmp, _, error in
            guard let self else { return }
            do {
                guard let tmp else { throw UpdateError("descarga fallida: \(error?.localizedDescription ?? "?")") }
                let digest = SHA256.hash(data: try Data(contentsOf: tmp, options: .alwaysMapped))
                let hex = digest.map { String(format: "%02x", $0) }.joined()
                guard hex == m.mac.sha256.lowercased() else { throw UpdateError("la descarga no coincide con la huella publicada") }
                let app = try self.extract(dmg: tmp, build: m.build)
                DispatchQueue.main.async {
                    self.staged = (m.version, app)
                    self.state = .ready(m.version)
                    self.installIfIdle()
                }
            } catch {
                self.set(.failed("Actualizacion \(m.version): \(error.localizedDescription)"))
            }
        }.resume()
    }

    /// Monta el DMG, copia Podcam.app a una carpeta temporal y comprueba que este bien firmada.
    private func extract(dmg: URL, build: Int) throws -> URL {
        let work = fm.temporaryDirectory.appendingPathComponent("podcam-update-\(build)")
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let dmgCopy = work.appendingPathComponent("Podcam.dmg")
        try fm.copyItem(at: dmg, to: dmgCopy)
        let mount = work.appendingPathComponent("mnt")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        try run("/usr/bin/hdiutil", "attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmgCopy.path)
        defer { _ = try? run("/usr/bin/hdiutil", "detach", "-force", mount.path) }
        let app = work.appendingPathComponent("Podcam.app")
        try run("/usr/bin/ditto", mount.appendingPathComponent("Podcam.app").path, app.path)
        try run("/usr/bin/codesign", "--verify", "--deep", "--strict", app.path)
        try? fm.removeItem(at: dmgCopy)
        return app
    }

    // MARK: - Instalacion

    private func install(_ newApp: URL, version: String) {
        if case .installing = state { return }
        let target = Bundle.main.bundleURL
        state = .installing(version)
        // Un script espera a que Podcam se cierre, reemplaza la app y la vuelve a abrir.
        let script = """
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done
        old="$(dirname "$2")/.Podcam-old.app"
        rm -rf "$old"
        if mv "$2" "$old" && /usr/bin/ditto "$1" "$2"; then rm -rf "$old"; else rm -rf "$2"; mv "$old" "$2"; fi
        /usr/bin/xattr -dr com.apple.quarantine "$2" 2>/dev/null
        /usr/bin/open "$2"
        rm -rf "$(dirname "$1")"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script, "podcam-update", newApp.path, target.path]
        do {
            try p.run()
            NSApp.terminate(nil)
        } catch {
            state = .failed("No se pudo instalar: \(error.localizedDescription)")
        }
    }

    private func cannotReplaceReason() -> String? {
        let path = Bundle.main.bundleURL.path
        if path.contains("/AppTranslocation/") || path.hasPrefix("/Volumes/") {
            return "Mueve Podcam a la carpeta Aplicaciones para que se actualice sola."
        }
        if !fm.isWritableFile(atPath: Bundle.main.bundleURL.deletingLastPathComponent().path) {
            return "Descargala desde la pagina de Podcam (sin permiso para reemplazar la app)."
        }
        return nil
    }

    private func set(_ s: State) { DispatchQueue.main.async { self.state = s } }

    @discardableResult
    private func run(_ tool: String, _ args: String...) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard p.terminationStatus == 0 else { throw UpdateError("\((tool as NSString).lastPathComponent): \(text.prefix(200))") }
        return text
    }
}

struct UpdateError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

extension Updater.State {
    var text: String? {
        switch self {
        case .idle, .checking: return nil
        case .upToDate: return nil
        case .downloading(let v): return "Descargando la version \(v)…"
        case .ready(let v): return "Version \(v) lista: se instala al desconectar el celular."
        case .installing(let v): return "Instalando la version \(v)…"
        case .failed(let m): return m
        case .manualOnly(let m): return m
        }
    }
}
