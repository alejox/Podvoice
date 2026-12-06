import AVFoundation
import PodcamKit
import SwiftUI
import UIKit

@main
struct PodcamApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct PreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        return v
    }

    func updateUIView(_ v: LayerView, context: Context) {
        guard let conn = v.previewLayer.connection else { return }
        if #available(iOS 17.0, *) {
            if conn.isVideoRotationAngleSupported(0) { conn.videoRotationAngle = 0 }
        } else if conn.isVideoOrientationSupported {
            conn.videoOrientation = .landscapeRight
        }
    }
}

struct ContentView: View {
    @StateObject private var streamer = CameraStreamer()
    @State private var dimmed = false
    @State private var savedBrightness: CGFloat = 0.5
    @State private var addresses = NetworkInfo.addresses()

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                PreviewView(session: streamer.session)
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                controls
                    .frame(width: 300)
            }
            .background(Color.black.ignoresSafeArea())

            if dimmed {
                Color.black.ignoresSafeArea()
                    .overlay(VStack(spacing: 6) {
                        Text("Transmitiendo con la pantalla negra")
                        Text("Toca para volver").font(.caption)
                    }.foregroundStyle(Color(white: 0.25)))
                    .onTapGesture { dimmed = false; UIScreen.main.brightness = savedBrightness }
            }
        }
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            addresses = NetworkInfo.addresses()
        }
    }

    private var controls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Podcam").font(.title2.bold())
                Text(streamer.errorMessage ?? streamer.status)
                    .font(.subheadline)
                    .foregroundStyle(streamer.errorMessage != nil ? .red : streamer.clients > 0 ? .green : .secondary)

                Picker("Camara", selection: $streamer.useBackCamera) {
                    Text("Trasera").tag(true)
                    Text("Frontal").tag(false)
                }.pickerStyle(.segmented)

                Picker("Resolucion", selection: $streamer.resolution) {
                    ForEach(streamer.supportedResolutions) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented)

                Text("Calidad (Mbps)").font(.caption).foregroundStyle(.secondary)
                Picker("Calidad", selection: $streamer.bitrateMbps) {
                    ForEach([4, 8, 16, 30, 50], id: \.self) { Text("\($0)").tag($0) }
                }.pickerStyle(.segmented)
                if streamer.resolution == .p2160 {
                    Text("4K: usa cable USB o 30 Mbps o mas por WiFi rapido.")
                        .font(.caption2).foregroundStyle(.secondary)
                }

                Toggle("Microfono", isOn: $streamer.micEnabled)

                Button {
                    streamer.isStreaming ? streamer.stop() : streamer.start()
                } label: {
                    Text(streamer.isStreaming ? "Detener" : "Iniciar")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.9, green: 0.28, blue: 0.3))

                if streamer.isStreaming {
                    Button("Pantalla negra (en vez de bloquear)") {
                        savedBrightness = UIScreen.main.brightness
                        dimmed = true
                        UIScreen.main.brightness = 0
                    }
                    .frame(maxWidth: .infinity)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Conectar desde Podcam en el PC:").font(.caption.bold())
                    Text("• USB: conecta el cable").font(.caption)
                    ForEach(addresses, id: \.self) { ip in
                        Text("• WiFi: \(ip):\(String(PodcamProtocol.port))").font(.caption.monospaced())
                    }
                    Text("iOS apaga la camara si bloqueas el iPhone o cambias de app. Usa \"Pantalla negra\" para ahorrar bateria; si lo bloqueas, al volver a Podcam el PC se reconecta solo.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .foregroundStyle(.secondary)
            }
            .padding()
        }
    }
}
