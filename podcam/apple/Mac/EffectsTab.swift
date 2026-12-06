import AppKit
import SwiftUI

/// Pestana Efectos: fondo, encuadre y retoque. Todo se procesa en este computador.
struct EffectsTab: View {
    var body: some View {
        BackgroundSection()
        FramingSection()
        RetouchSection()
    }
}

private struct BackgroundSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection(separated: false) {
            SectionTitle("FONDO")
            HStack(spacing: 6) {
                modeButton("Ninguno", .off)
                modeButton("Desenfocar", .blur)
                modeButton("Color", .color)
                Button("Imagen…") { pickImage() }
                    .buttonStyle(tile(selected: imageSelected))
                    .help("Pulsa otra vez para elegir otra imagen")
            }
            if model.settings.background == .blur {
                LabeledSlider(label: "Intensidad del desenfoque", valueText: "\(model.settings.blur) %",
                              value: $model.settings.blur, range: 0...100)
            }
            if model.settings.background == .color {
                BackgroundColorRow()
            }
            Text("Se procesa en este computador, así que funciona igual con iPhone y Android.")
                .font(.system(size: 12))
                .foregroundColor(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var imageSelected: Bool { model.settings.background == .image && model.hasBackgroundImage }

    /// La primera pulsacion vuelve a la imagen ya guardada; con ella activa (o sin ninguna) abre el selector.
    private func pickImage() {
        if model.hasBackgroundImage && !imageSelected {
            model.settings.background = .image
        } else {
            model.chooseBackgroundImage()
        }
    }

    private func tile(selected: Bool) -> PodButtonStyle {
        PodButtonStyle(selected: selected, height: 56, horizontalPadding: 2, fontSize: 12, expand: true)
    }

    private func modeButton(_ title: String, _ mode: ImageSettings.Background) -> some View {
        Button(title) { model.settings.background = mode }
            .buttonStyle(tile(selected: model.settings.background == mode))
    }
}

/// Color de fondo: unos cuantos preparados y el selector del sistema.
private struct BackgroundColorRow: View {
    @EnvironmentObject var model: AppModel

    private static let swatches: [UInt32] = [0x1A6B52, 0x1F4E8C, 0x6B2D8C, 0x8C2D2D, 0x202226, 0xECECEE]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Self.swatches, id: \.self) { hex in
                Button {
                    set(hex)
                } label: {
                    Circle()
                        .fill(Color(hex: hex))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().stroke(Theme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 4)
            ColorPicker("Color de fondo", selection: colorBinding, supportsOpacity: false)
                .labelsHidden()
        }
    }

    private func set(_ hex: UInt32) {
        var s = model.settings
        s.bgRed = Double((hex >> 16) & 0xFF) / 255
        s.bgGreen = Double((hex >> 8) & 0xFF) / 255
        s.bgBlue = Double(hex & 0xFF) / 255
        model.settings = s
    }

    private var colorBinding: Binding<Color> {
        Binding<Color>(
            get: {
                Color(.sRGB, red: model.settings.bgRed, green: model.settings.bgGreen, blue: model.settings.bgBlue, opacity: 1)
            },
            set: { color in
                guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
                var s = model.settings
                s.bgRed = Double(rgb.redComponent)
                s.bgGreen = Double(rgb.greenComponent)
                s.bgBlue = Double(rgb.blueComponent)
                model.settings = s
            }
        )
    }
}

private struct FramingSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection {
            SectionTitle("ENCUADRE")
            SwitchRow(title: "Seguirme automáticamente", subtitle: "Recorta y te mantiene centrado",
                      isOn: $model.settings.follow)
            LabeledSlider(label: "Zoom digital", valueText: Fmt.decimal(Double(model.settings.zoom) / 100, 1) + "×",
                          value: $model.settings.zoom, range: 100...300)
            HStack {
                Text("Orientación")
                Spacer()
                Button("Espejo") { model.settings.mirror.toggle() }
                    .buttonStyle(small(selected: model.settings.mirror))
                Button(rotationTitle) { model.settings.rotation = (model.settings.rotation + 1) % 4 }
                    .buttonStyle(small(selected: model.settings.rotation != 0))
                    .help("Gira 90° cada vez; a la cuarta vuelve a la posición original")
            }
        }
    }

    private var rotationTitle: String {
        model.settings.rotation == 0 ? "Girar 90°" : "Girado \(model.settings.rotation * 90)°"
    }

    private func small(selected: Bool) -> PodButtonStyle {
        PodButtonStyle(selected: selected, height: 30, horizontalPadding: 10, fontSize: 12)
    }
}

private struct RetouchSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection {
            SectionTitle("RETOQUE")
            LabeledSlider(label: "Suavizar piel", valueText: "\(model.settings.skin)",
                          value: $model.settings.skin, range: 0...100)
            LabeledSlider(label: "Viñeta", valueText: "\(model.settings.vignette)",
                          value: $model.settings.vignette, range: 0...100)
            if let ms = model.video.effectsMs {
                Text(verbatim: "Efectos: \(Fmt.decimal(ms, 0)) ms por cuadro")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondary)
                    .monospacedDigit()
            }
        }
    }
}
