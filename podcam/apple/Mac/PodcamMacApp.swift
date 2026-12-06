import AVFoundation
import AppKit
import SwiftUI

@main
struct PodcamMacApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Podcam") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.discovery)
                .environmentObject(model.camera)
                .environmentObject(model.relay)
                .environmentObject(model.updater)
                .frame(minWidth: 1000, minHeight: 640)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
    }
}

/// Estructura de la ventana: barra superior, contenido (inicio o vista previa + panel) y barra de estado.
struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            TopBar()
            if model.connectedTo == nil {
                StartView()
            } else {
                HStack(spacing: 0) {
                    PreviewPane()
                    SidePanel()
                }
            }
            StatusBar()
        }
        .font(.system(size: 13))
        .foregroundColor(Theme.text)
        .background(Theme.background)
        .ignoresSafeArea(.container, edges: .top)
    }
}

/// Capa de video (AVSampleBufferDisplayLayer) dentro de SwiftUI, con esquinas redondeadas.
struct VideoView: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer = CALayer()
        v.layer?.backgroundColor = NSColor.black.cgColor
        v.layer?.cornerRadius = 12
        v.layer?.masksToBounds = true
        layer.frame = v.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(layer)
        return v
    }

    func updateNSView(_ v: NSView, context: Context) { layer.frame = v.bounds }
}
