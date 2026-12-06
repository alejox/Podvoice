import PodcamKit
import SwiftUI

/// Panel derecho de 340 px con las pestanas Imagen / Efectos / Salida.
struct SidePanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            TabHeader()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch model.tab {
                    case .image: ImageTab()
                    case .effects: EffectsTab()
                    case .output: OutputTab()
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 340)
        .frame(maxHeight: .infinity)
        .background(Theme.panel)
        .overlay(Rectangle().fill(Theme.border).frame(width: 1), alignment: .leading)
    }
}

private struct TabHeader: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 4) {
            tab("Imagen", .image)
            tab("Efectos", .effects)
            tab("Salida", .output)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .overlay(Hairline(), alignment: .bottom)
    }

    private func tab(_ title: String, _ value: AppModel.Tab) -> some View {
        let on = model.tab == value
        return Button {
            model.tab = value
        } label: {
            Text(title)
                .fontWeight(on ? .semibold : .regular)
                .foregroundColor(on ? Theme.text : Theme.secondary)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .overlay(Rectangle().fill(on ? Theme.accent : Color.clear).frame(height: 2), alignment: .bottom)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Seccion del panel con separador superior (todas menos la primera).
struct PanelSection<Content: View>: View {
    var separated = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(.top, separated ? 16 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(Hairline().opacity(separated ? 1 : 0), alignment: .top)
    }
}

// MARK: - Imagen

/// Pestana Imagen: ajustes rapidos, luz y color, y camara del celular.
struct ImageTab: View {
    var body: some View {
        PresetsSection()
        LightColorSection()
        PhoneCameraSection()
    }
}

private struct PresetsSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection(separated: false) {
            SectionTitle("AJUSTES RÁPIDOS")
            HStack(spacing: 6) {
                ForEach(ImageSettings.presets) { preset in
                    Button(preset.name) { model.settings.apply(preset) }
                        .buttonStyle(PodButtonStyle(selected: model.settings.matches(preset), height: 34,
                                                    horizontalPadding: 4, fontSize: 12, expand: true))
                }
            }
        }
    }
}

private struct LightColorSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection(separated: false) {
            HStack {
                SectionTitle("LUZ Y COLOR")
                Spacer()
                Button("Restablecer") { model.settings.resetColor() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.accentSoft)
                    .disabled(!model.settings.hasColorChanges)
            }
            LabeledSlider(label: "Exposición", valueText: Fmt.signed(model.settings.exp),
                          value: $model.settings.exp, range: -100...100)
            LabeledSlider(label: "Contraste", valueText: Fmt.signed(model.settings.con),
                          value: $model.settings.con, range: -100...100)
            LabeledSlider(label: "Saturación", valueText: Fmt.signed(model.settings.sat),
                          value: $model.settings.sat, range: -100...100)
            LabeledSlider(label: "Temperatura", valueText: Fmt.signed(model.settings.temp),
                          value: $model.settings.temp, range: -100...100)
            LabeledSlider(label: "Tinte", valueText: Fmt.signed(model.settings.tint),
                          value: $model.settings.tint, range: -100...100)
        }
    }
}

/// Enfoque y bloqueo de exposicion: son comandos para el celular.
private struct PhoneCameraSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        PanelSection {
            SectionTitle("CÁMARA DEL CELULAR")
            HStack {
                Text("Enfoque")
                Spacer()
                Segmented(items: [SegmentItem(value: "auto", label: "Auto"), SegmentItem(value: "manual", label: "Manual")],
                          selection: model.phone?.focus, height: 26, onPick: { model.send(.focus($0)) })
            }
            SwitchRow(title: "Bloquear exposición y blancos", isOn: lockBinding)
            if model.phone == nil {
                Text("Este celular no envía su estado. Actualiza Podcam en el celular para controlarlo desde aquí.")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(model.phone == nil)
    }

    private var lockBinding: Binding<Bool> {
        Binding<Bool>(
            get: { model.phone?.lock ?? false },
            set: { model.send(.lock($0)) }
        )
    }
}
