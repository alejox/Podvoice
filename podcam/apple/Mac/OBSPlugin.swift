import AppKit
import Foundation

/// Instala en OBS el plugin que viene dentro de la app: fuente "Podcam" y dock de control de la camara.
final class OBSPlugin: ObservableObject {
    static let shared = OBSPlugin()

    @Published private(set) var status = ""
    @Published private(set) var installed = false
    /// La app trae el plugin (las compilaciones locales sin CI no lo incluyen).
    let available: Bool

    private static let bundleName = "podcam-obs.plugin"
    private let bundled: URL?
    private let target: URL

    private init() {
        let fm = FileManager.default
        let candidate = Bundle.main.resourceURL?.appendingPathComponent(Self.bundleName)
        if let candidate, fm.fileExists(atPath: candidate.path) { bundled = candidate } else { bundled = nil }
        available = bundled != nil
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        target = support.appendingPathComponent("obs-studio/plugins").appendingPathComponent(Self.bundleName)
        refresh()
        // Tras actualizar Podcam, el plugin ya instalado se actualiza solo.
        if installed, let mine = version(of: bundled), version(of: target) != mine { copy(announce: false) }
    }

    func install() { copy(announce: true) }

    func uninstall() {
        try? FileManager.default.removeItem(at: target)
        refresh()
        if !installed { status = "Plugin quitado. Reinicia OBS si estaba abierto." }
    }

    private func refresh() {
        installed = FileManager.default.fileExists(atPath: target.path)
        if !available {
            status = "Esta copia de Podcam no incluye el plugin."
        } else if installed {
            status = "Instalado. En OBS: Fuentes → + → Podcam. El dock está en el menú Docks → Podcam."
        } else {
            status = "Agrega a OBS la fuente «Podcam» y un dock para controlar la cámara."
        }
    }

    private func copy(announce: Bool) {
        guard let bundled else { return refresh() }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: bundled, to: target)
            removeQuarantine(target)
            refresh()
            if announce, obsIsRunning { status = "Instalado. Cierra y vuelve a abrir OBS para que aparezca la fuente «Podcam»." }
        } catch {
            refresh()
            status = "No se pudo instalar el plugin: \(error.localizedDescription)"
        }
    }

    private var obsIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.obsproject.obs-studio").isEmpty
    }

    private func version(of url: URL?) -> String? {
        guard let url, let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) else { return nil }
        return info["CFBundleShortVersionString"] as? String
    }

    /// Lo descargado de internet queda marcado en cuarentena y OBS no podria cargarlo.
    private func removeQuarantine(_ url: URL) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        task.arguments = ["-dr", "com.apple.quarantine", url.path]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
        } catch {}
    }
}
