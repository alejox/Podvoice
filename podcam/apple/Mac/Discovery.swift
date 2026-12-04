import Foundation
import Network
import PodcamKit

/// Busca celulares con Podcam: Bonjour en la red, iPhones por USB (usbmuxd) y Android por USB (adb).
final class Discovery: ObservableObject {
    @Published private(set) var network = [PhoneSource]()
    @Published private(set) var usb = [PhoneSource]()
    @Published private(set) var adbAvailable = ADB.path() != nil

    private var browser: NWBrowser?
    private var timer: Timer?
    private let usbQueue = DispatchQueue(label: "podcam.usbscan")

    func start() {
        let b = NWBrowser(for: .bonjour(type: PodcamProtocol.bonjourType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let found: [PhoneSource] = results.compactMap {
                if case .service(let name, _, _, _) = $0.endpoint { return .bonjour(name: name, endpoint: $0.endpoint) }
                return nil
            }.sorted { $0.title < $1.title }
            DispatchQueue.main.async { self?.network = found }
        }
        b.start(queue: .main)
        browser = b
        scanUSB()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.scanUSB() }
    }

    func stop() { browser?.cancel(); timer?.invalidate() }

    private func scanUSB() {
        usbQueue.async { [weak self] in
            var found = [PhoneSource]()
            if let iphones = try? USBMux.listDevices() {
                found += iphones.map { .iPhoneUSB($0) }
            }
            let hasADB = ADB.path() != nil
            if hasADB { found += ADB.devices().map { .androidUSB(serial: $0.0, model: $0.1) } }
            DispatchQueue.main.async {
                if self?.usb != found { self?.usb = found }
                self?.adbAvailable = hasADB
            }
        }
    }
}
