import AppKit
import SwiftUI

/// Pestana Salida: camara virtual, OBS, audio y version.
struct OutputTab: View {
    var body: some View {
        VirtualCameraSection()
        RelaySection()
        AudioSection()
        VersionSection()
    }
}

private struct VirtualCameraSection: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var camera: VirtualCamera

    var body: some View {
        PanelSection(separated: false) {
            SectionTitle("CÁMARA VIRTUAL")
            VStack(alignment: .leading, spacing: 2) {
                Text("Mostrar \"Podcam\" como cámara")
                Text("Zoom, Meet, FaceTime, Discord…").font(.system(size: 12)).foregroundColor(Theme.secondary)
            }
            HStack(alignment: .top, spacing: 8) {
                StatusDot(color: camera.connected ? Theme.green : Theme.secondary).padding(.top, 4)
                Text(camera.status)
                    .font(.system(size: 12))
                    .foregroundColor(camera.connected ? Theme.text : Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Instalar") { camera.install() }
                    .buttonStyle(PodButtonStyle(height: 30, horizontalPadding: 12, fontSize: 12))
                Button("Desinstalar") { camera.uninstall() }
                    .buttonStyle(PodButtonStyle(height: 30, horizontalPadding: 12, fontSize: 12, quiet: true))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Resolución")
                    Spacer()
                    Text(resolution).foregroundColor(Theme.secondary).monospacedDigit()
                }
                Text("La del celular. Cada programa puede pedir 720p, 1080p, 2K o 4K.")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var resolution: String {
        guard model.video.width > 0 else { return "sin video" }
        return "\(model.video.shortResolution) · \(model.video.width) × \(model.video.height)"
    }
}

private struct RelaySection: View {
    @EnvironmentObject var relay: TSRelay
    @ObservedObject private var plugin = OBSPlugin.shared
    @State private var copied = false

    var body: some View {
        PanelSection {
            SectionTitle("OBS")
            VStack(alignment: .leading, spacing: 2) {
                Text("Plugin de OBS")
                Text(plugin.status)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button(plugin.installed ? "Reinstalar plugin" : "Instalar plugin de OBS") { plugin.install() }
                    .buttonStyle(PodButtonStyle(height: 30, horizontalPadding: 12, fontSize: 12))
                    .disabled(!plugin.available)
                if plugin.installed {
                    Button("Quitar") { plugin.uninstall() }
                        .buttonStyle(PodButtonStyle(height: 30, horizontalPadding: 12, fontSize: 12, quiet: true))
                }
            }
            Text("OBS recibe el video original del celular, sin los ajustes de imagen. Sin plugin: Fuente multimedia, sin Archivo local, formato mpegts, con esta dirección.")
                .font(.system(size: 12))
                .foregroundColor(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(TSRelay.url)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Theme.elevated))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
                Button(copied ? "Copiado" : "Copiar") { copy() }
                    .buttonStyle(PodButtonStyle(height: 30, horizontalPadding: 12, fontSize: 12))
            }
            HStack(spacing: 8) {
                StatusDot(color: color)
                Text(relay.error ?? (relay.clients > 0 ? "OBS conectado" : "OBS sin conectar"))
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var color: Color {
        if relay.error != nil { return Theme.accent }
        return relay.clients > 0 ? Theme.green : Theme.secondary
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(TSRelay.url, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

private struct AudioSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection {
            SectionTitle("AUDIO")
            SwitchRow(title: "Escuchar el micrófono del celular",
                      subtitle: "Suena por los altavoces de este Mac",
                      isOn: $model.monitorAudio)
        }
    }
}

private struct VersionSection: View {
    @EnvironmentObject var updater: Updater

    var body: some View {
        PanelSection {
            SectionTitle("VERSIÓN")
            HStack {
                Text(verbatim: "Podcam \(updater.currentVersion)")
                Spacer()
                Text(summary).foregroundColor(Theme.secondary)
            }
            if let text = updater.state.text {
                Text(text)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if case .ready = updater.state {
                    Button("Actualizar ahora") { updater.installNow() }
                        .buttonStyle(AccentButtonStyle(height: 30))
                } else {
                    Button("Buscar actualizaciones") { updater.check() }
                        .buttonStyle(PodButtonStyle(height: 30, horizontalPadding: 12, fontSize: 12))
                        .disabled(isWorking)
                }
            }
        }
    }

    private var isWorking: Bool {
        switch updater.state {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    private var summary: String {
        switch updater.state {
        case .upToDate: return "al día"
        case .checking: return "buscando…"
        case .ready, .downloading, .manualOnly: return "hay una versión nueva"
        case .installing: return "instalando…"
        case .idle, .failed: return ""
        }
    }
}

/// Barra inferior: resolucion, fps, Mbps, coste de los efectos y version.
struct StatusBar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: Updater

    var body: some View {
        HStack(spacing: 18) {
            if model.connectedTo == nil {
                Text("Sin video")
            } else if model.video.width > 0 {
                Text(verbatim: "\(model.video.width) × \(model.video.height)")
                Text(verbatim: "\(model.video.fps) fps")
                Text(verbatim: "\(Fmt.decimal(model.video.mbps, 1)) Mbps")
                if let ms = model.video.effectsMs {
                    Text(verbatim: "Efectos: \(Fmt.decimal(ms, 0)) ms por cuadro")
                }
            }
            if showsStatus {
                Text(model.status).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if case .ready = updater.state {
                Button("Actualizar ahora") { updater.installNow() }
                    .buttonStyle(.plain)
                    .foregroundColor(Theme.accentSoft)
            }
            Text(versionText).lineLimit(1)
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundColor(Theme.secondary)
        .padding(.horizontal, 16)
        .frame(height: 30)
        .background(Theme.panel)
        .overlay(Hairline(), alignment: .top)
    }

    /// El mensaje de conexion se muestra mientras no haya video normal (conectando, reintentando, errores).
    private var showsStatus: Bool {
        guard model.connectedTo != nil else { return model.status.hasPrefix("No se pudo") }
        return !model.video.hasVideo
    }

    private var versionText: String {
        let base = "Podcam \(updater.currentVersion)"
        if let text = updater.state.text { return "\(base) · \(text)" }
        if updater.state == .upToDate { return "\(base) · al día" }
        return base
    }
}
