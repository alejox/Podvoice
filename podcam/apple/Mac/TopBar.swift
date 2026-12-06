import SwiftUI

/// Barra superior: selector de celular a la izquierda y pildoras de estado a la derecha.
struct TopBar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var discovery: Discovery
    @State private var showPicker = false

    var body: some View {
        HStack(spacing: 14) {
            // Hueco para los botones de la ventana (cerrar, minimizar, zoom).
            Color.clear.frame(width: 62, height: 1)
            Button {
                showPicker.toggle()
            } label: {
                PhoneSelectorLabel()
            }
            .buttonStyle(.plain)
            .help("Elegir celular")
            .popover(isPresented: $showPicker, arrowEdge: .bottom) {
                PhonePicker(close: { showPicker = false })
                    .environmentObject(model)
                    .environmentObject(discovery)
            }
            Spacer(minLength: 8)
            CameraPill()
            RelayPill()
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
        .background(Theme.panel)
        .overlay(Hairline(), alignment: .bottom)
    }
}

/// Punto de estado, nombre del celular y transporte.
private struct PhoneSelectorLabel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(color: dotColor)
            Text(name).fontWeight(.semibold).lineLimit(1)
            if let transport {
                Text(transport).foregroundColor(Theme.secondary)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(Theme.secondary)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.elevated))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .contentShape(Rectangle())
    }

    private var name: String {
        guard let source = model.connectedTo else { return "Sin celular" }
        if let phone = model.phone, !phone.name.isEmpty { return phone.name }
        return source.title
    }

    private var transport: String? {
        guard let source = model.connectedTo else { return nil }
        return source.isUSB ? "USB" : "WiFi"
    }

    private var dotColor: Color {
        if model.connectedTo == nil { return Theme.secondary }
        return model.video.hasVideo || model.phone?.paused == true ? Theme.green : Theme.amber
    }
}

/// Lista de celulares encontrados, IP manual y desconectar.
struct PhonePicker: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var discovery: Discovery
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("CELULARES ENCONTRADOS")
            if sources.isEmpty {
                Text("Buscando… abre Podcam en el celular.")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondary)
            }
            ForEach(sources) { source in
                row(source)
            }
            Hairline()
            Text("Escribir la IP que muestra el celular").font(.system(size: 12)).foregroundColor(Theme.secondary)
            HStack(spacing: 8) {
                TextField("192.168.1.42", text: $model.manualHost)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { connectManual() }
                Button("Conectar") { connectManual() }
                    .buttonStyle(PodButtonStyle(height: 26, horizontalPadding: 10, fontSize: 12))
            }
            if model.connectedTo != nil {
                Hairline()
                Button("Desconectar") {
                    model.disconnect()
                    close()
                }
                .buttonStyle(PodButtonStyle(height: 30, fontSize: 12, expand: true))
            }
        }
        .padding(14)
        .frame(width: 320)
        .foregroundColor(Theme.text)
        .font(.system(size: 13))
        .background(Theme.panel)
        .preferredColorScheme(.dark)
    }

    private var sources: [PhoneSource] { discovery.usb + discovery.network }

    private func connectManual() {
        model.connectManual()
        close()
    }

    private func row(_ source: PhoneSource) -> some View {
        Button {
            model.connect(source)
            close()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: source.isUSB ? "cable.connector" : "wifi")
                    .frame(width: 18)
                    .foregroundColor(Theme.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(source.title).lineLimit(1)
                    Text(source.subtitle).font(.system(size: 11)).foregroundColor(Theme.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if model.connectedTo == source {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(Theme.green)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 42)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.elevated))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Pildora de estado con borde: punto + texto gris + texto destacado.
struct StatusPill: View {
    let color: Color
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(color: color)
            HStack(spacing: 4) {
                Text(label).foregroundColor(Theme.secondary)
                Text(value).fontWeight(.semibold)
            }
            .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: 1))
        .contentShape(Rectangle())
    }
}

/// "Camara virtual lista / sin instalar". Al pulsar lleva a la pestana Salida.
private struct CameraPill: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var camera: VirtualCamera

    var body: some View {
        Button {
            model.tab = .output
        } label: {
            StatusPill(color: camera.connected ? Theme.green : Theme.secondary,
                       label: "Cámara virtual",
                       value: value)
        }
        .buttonStyle(.plain)
        .help(camera.status)
    }

    private var value: String {
        guard camera.connected else { return "sin instalar" }
        return model.video.hasVideo ? "enviando video" : "lista"
    }
}

/// "OBS conectado / sin conectar" segun los clientes del relay.
private struct RelayPill: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var relay: TSRelay

    var body: some View {
        Button {
            model.tab = .output
        } label: {
            StatusPill(color: color, label: "OBS", value: value)
        }
        .buttonStyle(.plain)
        .help(relay.error ?? "Salida para OBS en \(TSRelay.url)")
    }

    private var color: Color {
        if relay.error != nil { return Theme.accent }
        return relay.clients > 0 ? Theme.green : Theme.secondary
    }

    private var value: String {
        if relay.error != nil { return "no disponible" }
        return relay.clients > 0 ? "conectado" : "sin conectar"
    }
}
