import PodcamKit
import SwiftUI

/// Columna izquierda: vista previa grande y barra de control remoto del celular.
struct PreviewPane: View {
    var body: some View {
        VStack(spacing: 14) {
            PreviewView()
            RemoteBar()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Vista previa con etiquetas superpuestas.
private struct PreviewView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Color.black)
            VideoView(layer: model.display)
            if !model.video.hasVideo && model.phone?.paused != true {
                Text(model.status)
                    .foregroundColor(Theme.secondary)
                    .multilineTextAlignment(.center)
                    .padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(LiveBadge().padding(14), alignment: .topLeading)
        .overlay(ResolutionBadge().padding(14), alignment: .topTrailing)
        .overlay(OriginalButton().padding(14), alignment: .bottomLeading)
    }
}

/// Fondo comun de las etiquetas sobre el video.
private struct BadgeBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.background.opacity(0.82)))
    }
}

private struct LiveBadge: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.phone?.paused == true {
            badge("EN PAUSA", Theme.amber)
        } else if model.video.hasVideo {
            badge("EN VIVO", Theme.accent)
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 6) {
            StatusDot(color: color)
            Text(text).font(.system(size: 11, weight: .bold)).kerning(0.6)
        }
        .modifier(BadgeBackground())
    }
}

private struct ResolutionBadge: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.video.hasVideo {
            Text(verbatim: "\(model.video.shortResolution) · \(model.video.fps) fps")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .modifier(BadgeBackground())
        }
    }
}

/// "Manten pulsado para ver el original": mientras se pulsa, la salida pasa sin ajustes.
private struct OriginalButton: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if model.effectsActive && model.video.width > 0 {
            Text(model.showOriginal ? "Viendo el original" : "Mantén pulsado para ver el original")
                .font(.system(size: 11, weight: .semibold))
                .modifier(BadgeBackground())
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            if !model.showOriginal { model.showOriginal = true }
                        }
                        .onEnded { _ in
                            model.showOriginal = false
                        }
                )
                .help("También se ve el original en la cámara virtual mientras lo mantienes pulsado")
        }
    }
}

/// Control remoto: camara, zoom, linterna, microfono y pausa. Refleja el estado que envia el celular.
struct RemoteBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                RemoteMainControls()
                Spacer(minLength: 10)
                RemotePauseButton()
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    RemoteMainControls()
                    RemotePauseButton()
                }
            }
        }
        .disabled(model.phone == nil)
        .help(model.phone == nil ? "Este celular no envía su estado: actualiza Podcam en el celular para controlarlo desde aquí" : "")
    }
}

private struct RemoteMainControls: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            cameraButton
            Segmented(items: zoomItems, selection: selectedZoom, onPick: { model.send(.zoom($0)) })
            if model.phone?.hasTorch ?? true {
                Button("Linterna") { model.send(.torch(!(model.phone?.torch ?? false))) }
                    .buttonStyle(PodButtonStyle(selected: model.phone?.torch ?? false))
            }
            Button(micOn ? "Micrófono: activo" : "Micrófono: silenciado") { model.send(.mic(!micOn)) }
                .buttonStyle(PodButtonStyle(selected: !micOn))
        }
        .fixedSize()
    }

    private var micOn: Bool { model.phone?.mic ?? true }

    private var isFront: Bool { model.phone?.camera == "front" }

    private var canSwitchCamera: Bool {
        guard let phone = model.phone else { return false }
        return phone.cameras.contains(isFront ? "back" : "front")
    }

    private var cameraButton: some View {
        Button {
            model.send(.camera(isFront ? "back" : "front"))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.2.circlepath")
                Text(isFront ? "Frontal" : "Trasera")
            }
        }
        .buttonStyle(PodButtonStyle())
        .disabled(!canSwitchCamera)
        .help("Cambiar de cámara")
    }

    private var zoomItems: [SegmentItem<Double>] {
        let zooms = model.phone?.zooms ?? []
        let list = zooms.isEmpty ? [1.0] : zooms
        return list.map { SegmentItem(value: $0, label: Fmt.zoom($0)) }
    }

    /// El boton de zoom mas cercano al zoom actual del celular (si coincide).
    private var selectedZoom: Double? {
        guard let phone = model.phone else { return nil }
        let list = phone.zooms.isEmpty ? [1.0] : phone.zooms
        return list.first { abs($0 - phone.zoom) < 0.05 }
    }
}

private struct RemotePauseButton: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let paused = model.phone?.paused ?? false
        Button(paused ? "Reanudar video" : "Pausar video") { model.send(.pause(!paused)) }
            .buttonStyle(PodButtonStyle(selected: paused, quiet: true))
            .fixedSize()
    }
}
