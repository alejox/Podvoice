import Foundation
import XCTest
@testable import PodcamKit

final class StateMuxTests: XCTestCase {
    private func sample(name: String = "iPhone de prueba") -> PhoneState {
        PhoneState(v: 1, name: name, platform: "ios", battery: 82,
                   camera: "back", cameras: ["back", "front"],
                   zoom: 1, minZoom: 0.5, maxZoom: 8, zooms: [0.5, 1, 2],
                   torch: false, hasTorch: true, mic: true, paused: false,
                   focus: "auto", lock: false, width: 3840, height: 2160, fps: 30, mbps: 30)
    }

    /// Reensambla los mensajes de estado de un flujo TS, como debe hacerlo el receptor.
    private func states(in stream: Data) -> [PhoneState] {
        let b = [UInt8](stream)
        var out = [PhoneState](), buf = [UInt8](), lastCC = -1
        var i = 0
        while i + 188 <= b.count {
            defer { i += 188 }
            XCTAssertEqual(b[i], 0x47)
            let pid = (Int(b[i + 1] & 0x1F) << 8) | Int(b[i + 2])
            guard pid == StatePacket.pid else { continue }
            XCTAssertEqual(b[i + 3] & 0x30, 0x10, "solo payload, sin campo de adaptacion")
            let cc = Int(b[i + 3] & 0x0F)
            if lastCC >= 0 { XCTAssertEqual(cc, (lastCC + 1) & 0x0F) }
            lastCC = cc
            if b[i + 1] & 0x40 != 0 { buf.removeAll() }
            buf += b[(i + 4)..<(i + 188)]
            guard buf.count >= 6, Array(buf[0..<4]) == StatePacket.magic else { continue }
            let len = Int(buf[4]) << 8 | Int(buf[5])
            guard buf.count >= 6 + len else { continue }
            if let s = try? JSONDecoder().decode(PhoneState.self, from: Data(buf[6..<(6 + len)])) { out.append(s) }
            XCTAssertTrue(buf[(6 + len)...].allSatisfy { $0 == 0xFF }, "el relleno debe ser 0xFF")
            buf.removeAll()
        }
        return out
    }

    func testStatePacketLayout() throws {
        let mux = TSMuxer()
        let data = mux.statePackets(sample())
        XCTAssertGreaterThan(data.count, 0)
        XCTAssertEqual(data.count % 188, 0)
        let b = [UInt8](data)
        XCTAssertEqual(b[0], 0x47)
        XCTAssertEqual(b[1], 0x41)  // PUSI + PID alto
        XCTAssertEqual(b[2], 0x20)
        XCTAssertEqual(b[3], 0x10)  // solo payload, contador 0
        XCTAssertEqual(Array(b[4..<8]), [0x50, 0x43, 0x53, 0x31])
        let len = Int(b[8]) << 8 | Int(b[9])
        XCTAssertGreaterThan(len, 184 - 6, "este estado debe ocupar mas de un paquete")
        XCTAssertEqual(data.count, (6 + len + 183) / 184 * 188)
        XCTAssertEqual(b[188 + 1] & 0x40, 0, "los paquetes de continuacion van sin PUSI")
        XCTAssertEqual(b[188 + 3], 0x11)
        XCTAssertEqual(states(in: data), [sample()])
        // Todas las claves presentes.
        let json = Data(Array(b[10..<188]) + Array(b[192..<(192 + len - 178)]))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["v", "name", "platform", "battery", "camera", "cameras", "zoom", "minZoom", "maxZoom",
                                       "zooms", "torch", "hasTorch", "mic", "paused", "focus", "lock",
                                       "width", "height", "fps", "mbps"])
    }

    func testContinuityAcrossMessagesAndLongNames() {
        let mux = TSMuxer()
        var stream = Data()
        var expected = [PhoneState]()
        for k in 0..<40 {
            var s = sample(name: String(repeating: "ñ", count: k * 9))
            s.zoom = Double(k) / 4
            expected.append(s)
            stream.append(mux.statePackets(s))
        }
        XCTAssertEqual(states(in: stream), expected)
    }

    func testOversizedStateIsDropped() {
        let mux = TSMuxer()
        XCTAssertEqual(mux.statePackets(sample(name: String(repeating: "x", count: 5000))).count, 0)
    }

    func testStateTravelsWithKeyframes() {
        let mux = TSMuxer(sampleRate: 48000, channels: 1)
        mux.setVideoConfig(Data([0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80]))
        var stream = Data()
        for k in 0..<60 {
            let key = k % 30 == 0
            var au = Data([0, 0, 0, 1, key ? 0x65 : 0x41])
            au.append(Data(repeating: 0x55, count: 700 + k))
            let chunk = mux.muxVideo(au, ptsUs: Int64(k) * 33_333, keyFrame: key, state: sample())
            if key {
                // PAT, PMT y a continuacion el estado.
                let b = [UInt8](chunk)
                XCTAssertEqual((Int(b[1] & 0x1F) << 8) | Int(b[2]), 0)
                XCTAssertEqual((Int(b[189] & 0x1F) << 8) | Int(b[190]), TSMuxer.pmtPID)
                XCTAssertEqual((Int(b[377] & 0x1F) << 8) | Int(b[378]), StatePacket.pid)
            }
            stream.append(chunk)
            stream.append(mux.muxAudio(Data(repeating: 0x21, count: 200), ptsUs: Int64(k) * 21_333))
            if k == 10 { stream.append(mux.statePackets(sample(name: "cambio"))) }
        }
        XCTAssertEqual(stream.count % 188, 0)
        let found = states(in: stream)
        XCTAssertEqual(found.count, 3)
        XCTAssertEqual(found[1].name, "cambio")

        // El PID de estado no figura en el PMT y no estorba al video ni al audio.
        let demux = TSDemuxer()
        var videos = 0, audios = 0
        demux.onVideo = { _, _, _ in videos += 1 }
        demux.onAudio = { _, _ in audios += 1 }
        demux.feed(stream)
        demux.flush()
        XCTAssertEqual(videos, 60)
        XCTAssertEqual(audios, 60)
    }

    func testStateDecodingToleratesMissingKeys() throws {
        let s = try JSONDecoder().decode(PhoneState.self, from: Data(#"{"v":1,"name":"Pixel 8","platform":"android","zoom":2}"#.utf8))
        XCTAssertEqual(s.name, "Pixel 8")
        XCTAssertEqual(s.zoom, 2)
        XCTAssertEqual(s.battery, -1)
        XCTAssertTrue(s.mic)
    }

    func testCommandRoundTrip() {
        let all: [PhoneCommand] = [.camera("front"), .camera("back"), .zoom(0.5), .zoom(2), .torch(true), .torch(false),
                                   .mic(false), .pause(true), .focus("manual"), .focus("auto"), .lock(true)]
        for c in all {
            let line = c.line()
            XCTAssertEqual(line.last, 0x0A)
            XCTAssertLessThanOrEqual(line.count, 1024)
            XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1)
            XCTAssertEqual(PhoneCommand.parse(line), c)
            XCTAssertEqual(PhoneCommand.parse(line.dropLast()), c)
        }
        XCTAssertEqual(String(decoding: PhoneCommand.zoom(2).line(), as: UTF8.self), "{\"cmd\":\"zoom\",\"value\":2}\n")
        XCTAssertEqual(String(decoding: PhoneCommand.torch(true).line(), as: UTF8.self), "{\"cmd\":\"torch\",\"value\":true}\n")
    }

    func testCommandParsing() {
        func p(_ s: String) -> PhoneCommand? { PhoneCommand.parse(Data(s.utf8)) }
        XCTAssertEqual(p(#"{"cmd":"zoom","value":2}"#), .zoom(2))
        XCTAssertEqual(p(#" { "value" : 0.5 , "cmd" : "zoom" } "# + "\r\n"), .zoom(0.5))
        XCTAssertEqual(p(#"{"cmd":"camera","value":"front"}"#), .camera("front"))
        XCTAssertEqual(p(#"{"cmd":"pause","value":true,"extra":1}"#), .pause(true))
        XCTAssertNil(p(""))
        XCTAssertNil(p("hola"))
        XCTAssertNil(p("[1,2]"))
        XCTAssertNil(p(#"{"cmd":"zoom"}"#))
        XCTAssertNil(p(#"{"cmd":"zoom","value":"2"}"#))
        XCTAssertNil(p(#"{"cmd":"zoom","value":true}"#))
        XCTAssertNil(p(#"{"cmd":"torch","value":1}"#))
        XCTAssertNil(p(#"{"cmd":"desconocido","value":1}"#))
        XCTAssertNil(p(#"{"cmd":"camera","value":""# + String(repeating: "a", count: 2000) + #""}"#))
    }
}
