import AVFoundation
import PodcamKit
import SwiftUI
import UIKit

/// Orientaciones permitidas en cada momento (ver OrientationLock).
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientations: UIInterfaceOrientationMask = [.portrait, .landscapeRight]

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientations
    }
}

/// Mientras se transmite, la app se queda en la orientacion en la que estaba al pulsar Iniciar:
/// girar la interfaz en plena transmision daba tirones. Al detener vuelve a seguir al celular.
enum OrientationLock {
    static func set(locked: Bool) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        if locked, let scene {
            AppDelegate.orientations = scene.interfaceOrientation.isPortrait ? .portrait : .landscapeRight
        } else {
            AppDelegate.orientations = [.portrait, .landscapeRight]
        }
        for window in scene?.windows ?? [] {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }
}

@main
struct PodcamApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct PreviewView: UIViewRepresentable {
    let session: AVCaptureSession
    /// Cambia cuando se reconfigura la sesion: SwiftUI vuelve a llamar a updateUIView.
    var revision = 0

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.clipsToBounds = true
        v.previewLayer.videoGravity = .resizeAspectFill
        return v
    }

    func updateUIView(_ v: LayerView, context: Context) {
        guard let conn = v.previewLayer.connection else { return }
        // Siempre el encuadre horizontal que se envia al computador, este como este el celular.
        if #available(iOS 17.0, *) {
            if conn.isVideoRotationAngleSupported(0) { conn.videoRotationAngle = 0 }
        } else if conn.isVideoOrientationSupported {
            conn.videoOrientation = .landscapeRight
        }
    }
}

/// Identidad visual de Podcam (tema oscuro siempre).
enum Theme {
    static let bg = Color(red: 0x0D / 255.0, green: 0x0E / 255.0, blue: 0x10 / 255.0)
    static let panel = Color(red: 0x16 / 255.0, green: 0x17 / 255.0, blue: 0x1A / 255.0)
    static let raised = Color(red: 0x1F / 255.0, green: 0x21 / 255.0, blue: 0x25 / 255.0)
    static let border = Color(red: 0x2A / 255.0, green: 0x2C / 255.0, blue: 0x31 / 255.0)
    static let text = Color(red: 0xEC / 255.0, green: 0xEC / 255.0, blue: 0xEE / 255.0)
    static let secondary = Color(red: 0xA0 / 255.0, green: 0xA3 / 255.0, blue: 0xAB / 255.0)
    static let soft = Color(red: 0xC9 / 255.0, green: 0xCB / 255.0, blue: 0xD1 / 255.0)
    static let accent = Color(red: 0xFF / 255.0, green: 0x5A / 255.0, blue: 0x4F / 255.0)
    static let accentSoft = Color(red: 0xFF / 255.0, green: 0x8A / 255.0, blue: 0x82 / 255.0)
    static let green = Color(red: 0x3D / 255.0, green: 0xD6 / 255.0, blue: 0x8C / 255.0)
    static let yellow = Color(red: 0xFE / 255.0, green: 0xBC / 255.0, blue: 0x2E / 255.0)
    /// Fondo de los controles que van encima del video.
    static let overlay = Color(red: 0x0D / 255.0, green: 0x0E / 255.0, blue: 0x10 / 255.0).opacity(0.82)
}

struct ContentView: View {
    @StateObject private var streamer = CameraStreamer()
    @State private var dimmed = false
    @State private var savedBrightness: CGFloat = 0.5
    @State private var addresses = NetworkInfo.addresses()
    @State private var pickingResolution = false
    @State private var pinchStart: Double?

    /// En vivo = transmitiendo y con algun computador conectado.
    private var live: Bool { streamer.isStreaming && streamer.clients > 0 }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= geo.size.height
            // El mismo arbol de vistas en horizontal y en vertical (solo cambia la disposicion): asi la vista
            // previa no se destruye y se vuelve a crear al girar el celular, que era lo que daba tirones.
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            ZStack {
                Theme.bg.ignoresSafeArea()
                layout {
                    // OJO: nada de .aspectRatio(nil, ...) sobre la vista previa: con nil SwiftUI usa la proporcion
                    // "ideal" del contenido (la fila de botones) y el video quedaba en una linea entre franjas negras.
                    // Horizontal: todo el espacio. Vertical: el encuadre 16:9 tal como se envia.
                    previewPane(wide: wide)
                        .frame(maxWidth: .infinity, maxHeight: wide ? .infinity : geo.size.width * 9.0 / 16.0)
                        .clipped()
                    if !wide { portraitStrip }
                    if !(wide && live) {
                        Group {
                            if live { portraitLivePanel } else { sidePanel }
                        }
                        .frame(width: wide ? 312 : nil)
                        .frame(maxWidth: wide ? nil : .infinity, maxHeight: .infinity)
                        .background(Theme.panel.ignoresSafeArea())
                    }
                }
                if dimmed { blackScreen }
            }
        }
        .foregroundColor(Theme.text)
        .preferredColorScheme(.dark)
        .onAppear { streamer.prepare() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            addresses = NetworkInfo.addresses()
            streamer.prepare()
        }
        // En vivo se esconde la barra de inicio del iPhone para no tapar los controles.
        .persistentSystemOverlays(live ? Visibility.hidden : Visibility.automatic)
        // Si se sale de la app con la pantalla negra, el brillo del iPhone no puede quedarse en cero.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            if dimmed { leaveBlackScreen() }
        }
        .onChange(of: streamer.isStreaming) { on in
            OrientationLock.set(locked: on)
            pickingResolution = false
            addresses = NetworkInfo.addresses()
            if !on, dimmed { leaveBlackScreen() }
        }
    }

    // MARK: - Vista previa y controles sobre el video

    /// La imagen de la camara, con zoom de pellizco.
    private var videoView: some View {
        PreviewView(session: streamer.session, revision: streamer.revision)
            .gesture(MagnificationGesture()
                .onChanged { scale in
                    let base = pinchStart ?? streamer.zoom
                    if pinchStart == nil { pinchStart = base }
                    streamer.apply(.zoom(base * Double(scale)))
                }
                .onEnded { _ in pinchStart = nil })
    }

    // MARK: - Vertical

    /// En vertical, debajo del video: camara, lente y el aviso de que el video va en horizontal.
    private var portraitStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                flipButton(48)
                zoomPill(40)
                Spacer(minLength: 0)
            }
            Text("Así se ve en el computador: el video se envía en horizontal. Gira el celular para encuadrar.")
                .font(.system(size: 12)).foregroundColor(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let note = streamer.notice {
                Text(note).font(.system(size: 12)).foregroundColor(Theme.soft)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// En vivo y en vertical: los mismos controles de la barra horizontal, apilados.
    private var portraitLivePanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(infoText).font(.system(size: 13, weight: .semibold)).foregroundColor(Theme.soft)
                        .fixedSize(horizontal: false, vertical: true)
                    if let error = streamer.errorMessage {
                        Text(error).font(.system(size: 13)).foregroundColor(Theme.accentSoft)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        if streamer.hasTorch {
                            pill("Linterna", on: streamer.torch) { streamer.apply(.torch(!streamer.torch)) }
                        }
                        pill(streamer.mic ? "Micrófono: activo" : "Micrófono: silenciado") { streamer.apply(.mic(!streamer.mic)) }
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 8) {
                        if streamer.paused {
                            pill("Reanudar video") { streamer.apply(.pause(false)) }
                        }
                        pill("Pantalla negra") { enterBlackScreen() }
                        Spacer(minLength: 0)
                    }
                    Text("Podcam " + Self.versionText).font(.system(size: 11)).foregroundColor(Theme.secondary)
                }
            }
            bigButton("Detener", primary: true) { streamer.stop() }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    // MARK: - Horizontal

    private func previewPane(wide: Bool) -> some View {
        ZStack {
            videoView.ignoresSafeArea(.container, edges: wide ? .all : [])
            if !wide {
                // En vertical solo cabe el estado; los controles van debajo del video.
                VStack { HStack { statusBadge; Spacer(minLength: 0) }; Spacer(minLength: 0) }.padding(10)
            } else {
            VStack(spacing: 8) {
                // En una fila si cabe (horizontal); en vertical, una insignia debajo de la otra.
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 8) {
                        statusBadge
                        Spacer(minLength: 8)
                        if live { infoBadge }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        statusBadge
                        if live { infoBadge }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let note = streamer.notice { badge { Text(note).font(.system(size: 13)) } }
                if streamer.isStreaming, let error = streamer.errorMessage {
                    badge { Text(error).font(.system(size: 13)).foregroundColor(Theme.accentSoft) }
                }
                Spacer(minLength: 0)
                if live {
                    liveControls
                } else {
                    HStack(spacing: 8) {
                        flipButton(48)
                        zoomPill(40)
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func badge<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.overlay))
    }

    @ViewBuilder private var statusBadge: some View {
        if live {
            badge {
                HStack(spacing: 8) {
                    Circle().fill(streamer.paused ? Theme.yellow : Theme.accent).frame(width: 8, height: 8)
                    Text(streamer.paused ? "VIDEO EN PAUSA" : "EN VIVO")
                        .font(.system(size: 13, weight: .bold)).tracking(0.6)
                    Text(linkText).font(.system(size: 13)).foregroundColor(Theme.soft)
                }
                .lineLimit(1)
            }
        } else if streamer.isStreaming {
            badge {
                HStack(spacing: 8) {
                    Circle().fill(Theme.yellow).frame(width: 8, height: 8)
                    Text("Esperando al computador").font(.system(size: 13, weight: .semibold))
                }
                .lineLimit(1)
            }
        }
    }

    private var linkText: String {
        let link = streamer.viaUSB ? "USB" : "WiFi"
        return streamer.clients > 1 ? "\(link) · \(streamer.clients) conectados" : link
    }

    private var infoBadge: some View {
        badge {
            Text(infoText).font(.system(size: 13, weight: .semibold)).lineLimit(1)
        }
    }

    private var infoText: String {
        var parts = [String]()
        if let o = streamer.option { parts.append(o.label) }
        parts.append("\(streamer.fps) fps")
        parts.append("\(streamer.mbps) Mbps")
        if streamer.battery >= 0 { parts.append("\(streamer.battery) % batería") }
        return parts.joined(separator: " · ")
    }

    private func flipButton(_ size: CGFloat) -> some View {
        Button {
            streamer.apply(.camera(streamer.camera == "back" ? "front" : "back"))
        } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 17, weight: .medium))
                .frame(width: size, height: size)
                .background(Circle().fill(Theme.overlay))
                .overlay(Circle().stroke(Theme.border, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(streamer.cameras.count < 2)
        .accessibilityLabel("Cambiar entre cámara trasera y frontal")
    }

    private func zoomLabel(_ z: Double) -> String {
        let r = (z * 10).rounded() / 10
        if r == r.rounded() { return "\(Int(r))×" }
        return String(format: "%.1f×", r).replacingOccurrences(of: ".", with: ",")
    }

    private func zoomPill(_ height: CGFloat) -> some View {
        HStack(spacing: 0) {
            ForEach(streamer.zooms, id: \.self) { z in
                let on = abs(streamer.zoom - z) < 0.05
                Button {
                    streamer.apply(.zoom(z))
                } label: {
                    Text(zoomLabel(z))
                        .font(.system(size: 14, weight: on ? .bold : .regular))
                        .foregroundColor(on ? Theme.bg : Theme.soft)
                        .frame(width: 46, height: height)
                        .background(Capsule().fill(on ? Theme.text : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Capsule().fill(Theme.overlay))
        .overlay(Capsule().stroke(Theme.border, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Lente")
    }

    private func pill(_ title: String, on: Bool = false, primary: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: primary || on ? .bold : .regular))
                .lineLimit(1)
                .fixedSize()
                .foregroundColor(primary || on ? Theme.bg : Theme.text)
                .padding(.horizontal, primary ? 22 : 16)
                .frame(height: 48)
                .background(Capsule().fill(primary ? Theme.accent : on ? Theme.text : Theme.overlay))
                .overlay(Capsule().stroke(primary || on ? Color.clear : Theme.border, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Barra inferior en vivo: en una fila si cabe; si no (vertical o pantallas angostas), en dos.
    private var liveControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                liveLeft
                Spacer(minLength: 8)
                liveRight
            }
            VStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 8) { liveLeft } }
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    liveRight
                }
            }
        }
    }

    @ViewBuilder private var liveLeft: some View {
        flipButton(48)
        zoomPill(40)
        if streamer.hasTorch {
            pill("Linterna", on: streamer.torch) { streamer.apply(.torch(!streamer.torch)) }
        }
        pill(streamer.mic ? "Micrófono: activo" : "Micrófono: silenciado") { streamer.apply(.mic(!streamer.mic)) }
    }

    @ViewBuilder private var liveRight: some View {
        if streamer.paused {
            pill("Reanudar video") { streamer.apply(.pause(false)) }
        }
        pill("Pantalla negra") { enterBlackScreen() }
        pill("Detener", primary: true) { streamer.stop() }
    }

    // MARK: - Pantalla negra (ahorra bateria sin bloquear el iPhone)

    private var blackScreen: some View {
        Color.black.ignoresSafeArea()
            .overlay(VStack(spacing: 6) {
                Text("Transmitiendo con la pantalla negra")
                Text("Toca para volver").font(.caption)
            }.foregroundColor(Color(white: 0.25)))
            .onTapGesture { leaveBlackScreen() }
    }

    private func enterBlackScreen() {
        savedBrightness = UIScreen.main.brightness
        dimmed = true
        UIScreen.main.brightness = 0
    }

    private func leaveBlackScreen() {
        dimmed = false
        UIScreen.main.brightness = savedBrightness
    }

    // MARK: - Panel lateral

    @ViewBuilder private var sidePanel: some View {
        if streamer.isStreaming {
            waitingPanel
        } else if pickingResolution {
            resolutionPanel
        } else {
            readyPanel
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold)).tracking(0.7)
            .foregroundColor(Theme.secondary)
    }

    /// Selector de segmentos con el estilo del diseno (el seleccionado, claro sobre oscuro).
    private func segments<T: Hashable>(_ items: [T], selected: T, width: CGFloat? = nil,
                                       title: @escaping (T) -> String, pick: @escaping (T) -> Void) -> some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                let on = item == selected
                Button {
                    pick(item)
                } label: {
                    Text(title(item))
                        .font(.system(size: 14, weight: on ? .bold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundColor(on ? Theme.bg : Theme.soft)
                        .frame(maxWidth: width == nil ? .infinity : nil)
                        .frame(width: width, height: 44)
                        .background(RoundedRectangle(cornerRadius: 8).fill(on ? Theme.text : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.raised))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border, lineWidth: 1))
    }

    private func bigButton(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: primary ? 17 : 16, weight: primary ? .bold : .semibold))
                .foregroundColor(primary ? Theme.bg : Theme.text)
                .frame(maxWidth: .infinity)
                .frame(height: primary ? 52 : 48)
                .background(RoundedRectangle(cornerRadius: 14).fill(primary ? Theme.accent : Theme.raised))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(primary ? Color.clear : Theme.border, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // Estado "Listo".
    private var readyPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Podcam").font(.system(size: 20, weight: .bold))
                Text(Self.versionText).font(.system(size: 12)).foregroundColor(Theme.secondary)
                Spacer()
                HStack(spacing: 6) {
                    Circle().fill(Theme.green).frame(width: 7, height: 7)
                    Text("Listo").font(.system(size: 13)).foregroundColor(Theme.secondary)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let error = streamer.errorMessage {
                        Text(error).font(.system(size: 13)).foregroundColor(Theme.accentSoft)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        caption("RESOLUCIÓN")
                        Button {
                            pickingResolution = true
                        } label: {
                            HStack(spacing: 8) {
                                Text(streamer.option?.label ?? "—").font(.system(size: 14, weight: .bold))
                                Text(resolutionDetail).font(.system(size: 14)).foregroundColor(Theme.soft)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 12, weight: .semibold)).foregroundColor(Theme.secondary)
                            }
                            .padding(.horizontal, 14)
                            .frame(height: 50)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.raised))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border, lineWidth: 1))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(streamer.options.isEmpty)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        caption("CALIDAD")
                        segments(StreamQuality.allCases, selected: streamer.quality,
                                 title: { $0.label }, pick: { streamer.setQuality($0) })
                        if streamer.mbps > 0 {
                            Text("\(streamer.mbps) Mbps" + (streamer.mbps >= 25 ? " · mejor por cable USB" : ""))
                                .font(.system(size: 12)).foregroundColor(Theme.secondary)
                        }
                    }
                    Toggle("Micrófono", isOn: Binding(get: { streamer.mic }, set: { streamer.apply(.mic($0)) }))
                        .font(.system(size: 14))
                        .tint(Theme.accent)
                        .frame(minHeight: 44)
                }
            }
            bigButton("Iniciar", primary: true) { streamer.start() }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
    }

    /// "v0.1.28": la version con la que se compilo la app.
    static let versionText: String = {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return v.isEmpty ? "" : "v" + v
    }()

    private var resolutionDetail: String {
        guard let o = streamer.option else { return "Sin cámara" }
        return "\(o.sizeText) · \(streamer.fps) fps"
    }

    // Selector de resolucion: solo lo que admite la camara seleccionada.
    private var resolutionPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Resolución").font(.system(size: 17, weight: .bold))
                Spacer()
                Button {
                    pickingResolution = false
                } label: {
                    Text("Listo").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.accentSoft)
                        .frame(height: 44).padding(.horizontal, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Text("Las que admite la cámara \(streamer.camera == "back" ? "trasera" : "frontal") de este celular")
                .font(.system(size: 12)).foregroundColor(Theme.secondary)
                .padding(.top, -8)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(streamer.options) { o in
                        let on = o.height == streamer.option?.height
                        Button {
                            streamer.setResolution(o)
                        } label: {
                            HStack(spacing: 8) {
                                Text(o.label).font(.system(size: 14, weight: on ? .bold : .semibold))
                                    .frame(width: 50, alignment: .leading)
                                Text(o.sizeText).font(.system(size: 14))
                                    .foregroundColor(on ? Theme.soft : Theme.secondary)
                                Spacer(minLength: 0)
                                if o.height == streamer.options.first?.height {
                                    Text("MÁXIMA").font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.green)
                                }
                            }
                            .padding(.horizontal, 12)
                            .frame(height: 46)
                            .background(on ? Theme.border : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if o.height != streamer.options.last?.height {
                            Rectangle().fill(Theme.border).frame(height: 1)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
                .padding(1)
            }
            HStack(spacing: 12) {
                Text("Cuadros por segundo").font(.system(size: 14))
                Spacer(minLength: 0)
                segments(streamer.option?.fpsChoices ?? [30], selected: streamer.fps, width: 52,
                         title: { "\($0)" }, pick: { streamer.setFps($0) })
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    // Estado "Esperando al computador".
    private var waitingPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Abre Podcam en tu computador").font(.system(size: 18, weight: .bold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Este celular aparecerá solo en la lista. Elige cómo conectarlo:")
                        .font(.system(size: 13)).foregroundColor(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    linkCard(icon: "cable.connector",
                             title: streamer.charging ? "Cable USB conectado" : "Conecta el cable USB",
                             detail: "La forma más estable, ideal para 4K",
                             highlighted: streamer.charging)
                    linkCard(icon: "wifi", title: "WiFi · misma red", detail: wifiDetail, highlighted: false)
                    // Resolucion y calidad vigentes: tambien se pueden cambiar desde el computador.
                    if streamer.option != nil {
                        Text(videoSummary).font(.system(size: 12)).foregroundColor(Theme.soft)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let error = streamer.errorMessage {
                        Text(error).font(.system(size: 12)).foregroundColor(Theme.accentSoft)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("No bloquees el iPhone ni cambies de app: iOS apaga la cámara. Al volver a Podcam, el computador se reconecta solo.")
                        .font(.system(size: 11)).foregroundColor(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Podcam " + Self.versionText).font(.system(size: 11)).foregroundColor(Theme.secondary)
                }
            }
            bigButton("Detener", primary: false) { streamer.stop() }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
    }

    private var videoSummary: String {
        "\(streamer.option?.label ?? "") · \(resolutionDetail) · \(streamer.quality.label) · \(streamer.mbps) Mbps"
    }

    private var wifiDetail: String {
        if addresses.isEmpty { return "Conecta el celular a la misma red WiFi" }
        return "Si no aparece, escribe " + addresses.joined(separator: " o ")
    }

    private func linkCard(icon: String, title: String, detail: String, highlighted: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundColor(highlighted ? Theme.green : Theme.text)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundColor(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(highlighted ? Theme.green : Theme.border, lineWidth: 1))
    }
}
