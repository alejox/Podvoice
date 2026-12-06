import SwiftUI

/// Pantalla de inicio (sin celular conectado): celulares encontrados y ayudas.
struct StartView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                StartHeader()
                FoundPhonesCard()
                HStack(alignment: .top, spacing: 14) {
                    CableHelpCard()
                    WifiHelpCard()
                }
                DownloadHint()
            }
            .frame(maxWidth: 620)
            .padding(.horizontal, 24)
            .padding(.vertical, 36)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct StartHeader: View {
    var body: some View {
        VStack(spacing: 8) {
            Text("Conecta tu celular")
                .font(.system(size: 26, weight: .bold))
            Text("Abre Podcam en el celular y pulsa Iniciar. Aparecerá aquí solo, por cable o por WiFi.")
                .font(.system(size: 14))
                .foregroundColor(Theme.secondary)
                .multilineTextAlignment(.center)
        }
    }
}

/// Tarjeta con borde usada en la pantalla de inicio.
private struct StartCard<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.border, lineWidth: 1))
    }
}

private struct FoundPhonesCard: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var discovery: Discovery

    var body: some View {
        StartCard {
            HStack {
                SectionTitle("CELULARES ENCONTRADOS")
                Spacer()
                Text("buscando…").font(.system(size: 12)).foregroundColor(Theme.secondary)
            }
            if sources.isEmpty {
                Text("Todavía no aparece ninguno. Deja Podcam abierto en el celular.")
                    .foregroundColor(Theme.secondary)
                    .padding(.vertical, 8)
            }
            ForEach(sources) { source in
                FoundPhoneRow(source: source)
            }
        }
    }

    private var sources: [PhoneSource] { discovery.usb + discovery.network }
}

private struct FoundPhoneRow: View {
    @EnvironmentObject var model: AppModel
    let source: PhoneSource

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: source.isUSB ? "cable.connector" : "wifi")
                .font(.system(size: 15))
                .foregroundColor(Theme.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.title).fontWeight(.semibold).lineLimit(1)
                Text(source.subtitle).font(.system(size: 12)).foregroundColor(Theme.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button("Conectar") { model.connect(source) }
                .buttonStyle(AccentButtonStyle())
        }
        .padding(.horizontal, 12)
        .frame(height: 56)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.elevated))
    }
}

private struct CableHelpCard: View {
    @EnvironmentObject var discovery: Discovery

    var body: some View {
        StartCard {
            Text("¿No aparece por cable?").fontWeight(.semibold)
            Text("iPhone: toca Confiar en el aviso. Android: activa el Anclaje USB desde la app.")
                .font(.system(size: 12))
                .foregroundColor(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !discovery.adbAvailable {
                Text("Android con depuración USB: instala Android Platform-Tools (adb).")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct WifiHelpCard: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        StartCard {
            Text("¿No aparece por WiFi?").fontWeight(.semibold)
            Text("Los dos deben estar en la misma red. También puedes escribir la IP que muestra el celular.")
                .font(.system(size: 12))
                .foregroundColor(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                TextField("IP del celular", text: $model.manualHost)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.connectManual() }
                Button("Conectar") { model.connectManual() }
                    .buttonStyle(PodButtonStyle(height: 26, horizontalPadding: 10, fontSize: 12))
            }
        }
    }
}

private struct DownloadHint: View {
    private static let page = URL(string: "https://github.com/alejox/Podvoice/releases/tag/podcam-latest")

    var body: some View {
        HStack(spacing: 4) {
            Text("¿Aún no tienes la app?").foregroundColor(Theme.secondary)
            if let page = Self.page {
                Link("Descarga Podcam para Android o iPhone", destination: page)
                    .foregroundColor(Theme.accentSoft)
            }
        }
        .font(.system(size: 12))
    }
}
