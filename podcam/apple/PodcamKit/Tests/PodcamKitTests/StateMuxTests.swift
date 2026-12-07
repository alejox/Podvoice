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
        // Con las claves de la ampliacion 3 el JSON de muestra mide 358 bytes: sigue cabiendo en dos
        // paquetes (178 + 184 = 362), que es lo que suponen las lecturas de mas abajo.
        XCTAssertLessThanOrEqual(len, 178 + 184, "este estado debe caber en dos paquetes")
        XCTAssertEqual(data.count, (6 + len + 183) / 184 * 188)
        XCTAssertEqual(b[188 + 1] & 0x40, 0, "los paquetes de continuacion van sin PUSI")
        XCTAssertEqual(b[188 + 3], 0x11)
        XCTAssertEqual(states(in: data), [sample()])
        // Todas las claves presentes.
        let json = Data(Array(b[10..<188]) + Array(b[192..<(192 + len - 178)]))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["v", "name", "platform", "battery", "camera", "cameras", "zoom", "minZoom", "maxZoom",
                                       "zooms", "torch", "hasTorch", "mic", "paused", "focus", "lock",
                                       "width", "height", "fps", "mbps", "resolutions", "quality",
                                       "hasFocusPos", "focusPos"])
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

    // MARK: - Ampliacion 2: resolucion y calidad

    private func twelveResolutions() -> [PhoneResolution] {
        let sizes = [(7680, 4320), (4032, 2268), (3840, 2160), (3264, 1836), (2560, 1440), (1920, 1080),
                     (1600, 900), (1280, 720), (1024, 576), (960, 540), (854, 480), (640, 360)]
        return sizes.map { PhoneResolution(w: $0.0, h: $0.1, fps: [24, 25, 30, 50, 60, 120, 240]) }
    }

    func testStateDefaultsForNewKeys() {
        let s = sample()
        XCTAssertEqual(s.resolutions, [])
        XCTAssertEqual(s.quality, "normal")
        XCTAssertEqual(PhoneState().quality, "normal")
    }

    func testStateRoundTripWithResolutionsAndQuality() throws {
        var s = sample()
        s.resolutions = [PhoneResolution(w: 3840, h: 2160, fps: [30, 60]),
                         PhoneResolution(w: 1920, h: 1080, fps: [30, 60]),
                         PhoneResolution(w: 1280, h: 720, fps: [30])]
        s.quality = "high"
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let json = try enc.encode(s)
        let text = String(decoding: json, as: UTF8.self)
        XCTAssertTrue(text.contains(#""quality":"high""#), text)
        XCTAssertTrue(text.contains(#""resolutions":[{"fps":[30,60],"h":2160,"w":3840},{"fps":[30,60],"h":1080,"w":1920},{"fps":[30],"h":720,"w":1280}]"#), text)
        XCTAssertEqual(try JSONDecoder().decode(PhoneState.self, from: json), s)

        // Y por el muxer, repartido en paquetes del PID de estado.
        let found = states(in: TSMuxer().statePackets(s))
        XCTAssertEqual(found, [s])
        XCTAssertEqual(found.first?.resolutions.count, 3)
        XCTAssertEqual(found.first?.resolutions.first, PhoneResolution(w: 3840, h: 2160, fps: [30, 60]))
        XCTAssertEqual(found.first?.quality, "high")

        var other = s
        other.quality = "low"
        XCTAssertNotEqual(other, s)
        other = s
        other.resolutions[2].fps = [30, 60]
        XCTAssertNotEqual(other, s)
    }

    func testSpecExampleWithNewKeys() throws {
        let text = #"{"v":1,"name":"Pixel 8","platform":"android","battery":82,"camera":"back","cameras":["back","front"],"# +
            #""zoom":1.0,"minZoom":0.5,"maxZoom":8.0,"zooms":[0.5,1,2],"torch":false,"hasTorch":true,"mic":true,"# +
            #""paused":false,"focus":"auto","lock":false,"width":3840,"height":2160,"fps":30,"mbps":30,"# +
            #""resolutions":[{"w":3840,"h":2160,"fps":[30,60]},{"w":1920,"h":1080,"fps":[30,60]},{"w":1280,"h":720,"fps":[30]}],"# +
            #""quality":"normal"}"#
        let s = try JSONDecoder().decode(PhoneState.self, from: Data(text.utf8))
        XCTAssertEqual(s.resolutions, [PhoneResolution(w: 3840, h: 2160, fps: [30, 60]),
                                       PhoneResolution(w: 1920, h: 1080, fps: [30, 60]),
                                       PhoneResolution(w: 1280, h: 720, fps: [30])])
        XCTAssertEqual(s.quality, "normal")
        XCTAssertEqual(s.width, 3840)
        XCTAssertEqual(s.mbps, 30)
    }

    func testOldStateWithoutNewKeysStillDecodes() throws {
        // JSON completo de una app anterior a la ampliacion 2.
        let text = #"{"v":1,"name":"Pixel 8","platform":"android","battery":82,"camera":"back","cameras":["back","front"],"# +
            #""zoom":1.0,"minZoom":0.5,"maxZoom":8.0,"zooms":[0.5,1,2],"torch":false,"hasTorch":true,"mic":true,"# +
            #""paused":false,"focus":"auto","lock":false,"width":3840,"height":2160,"fps":30,"mbps":30}"#
        let s = try JSONDecoder().decode(PhoneState.self, from: Data(text.utf8))
        XCTAssertEqual(s.name, "Pixel 8")
        XCTAssertEqual(s.height, 2160)
        XCTAssertEqual(s.fps, 30)
        XCTAssertEqual(s.resolutions, [])
        XCTAssertEqual(s.quality, "", "sin la clave no se inventa una calidad")
    }

    func testMalformedNewKeysDoNotInvalidateState() throws {
        func decode(_ extra: String) throws -> PhoneState {
            try JSONDecoder().decode(PhoneState.self, from: Data((#"{"v":1,"name":"X","zoom":2,"# + extra + "}").utf8))
        }
        var s = try decode(#""resolutions":"muchas","quality":3"#)
        XCTAssertEqual(s.name, "X")
        XCTAssertEqual(s.zoom, 2)
        XCTAssertEqual(s.resolutions, [])
        XCTAssertEqual(s.quality, "")
        s = try decode(#""resolutions":[{"w":1280,"h":720}],"quality":"low""#)
        XCTAssertEqual(s.resolutions, [PhoneResolution(w: 1280, h: 720, fps: [])])
        XCTAssertEqual(s.quality, "low")
        s = try decode(#""resolutions":[{"w":"ancho","h":720,"fps":[30]}],"quality":"high""#)
        XCTAssertEqual(s.resolutions, [])
        XCTAssertEqual(s.quality, "high")
    }

    func testTwelveResolutionsFitInStateMessage() throws {
        // Peor caso razonable: 12 resoluciones con muchos fps y un nombre de celular largo.
        var s = sample(name: String(repeating: "ñ", count: 120))
        s.cameras = ["back", "front"]
        s.zooms = [0.5, 1, 2, 3, 5]
        s.resolutions = twelveResolutions()
        s.quality = "normal"
        XCTAssertEqual(s.resolutions.count, PhoneState.maxResolutions)
        let msg = try XCTUnwrap(StatePacket.message(s))
        let len = Int(msg[4]) << 8 | Int(msg[5])
        XCTAssertEqual(len, msg.count - 6)
        XCTAssertLessThanOrEqual(len, StatePacket.maxJSONBytes)
        XCTAssertLessThanOrEqual(len, 4096)
        XCTAssertLessThan(len, 2048, "debe quedar margen de sobra")

        let data = TSMuxer().statePackets(s)
        XCTAssertGreaterThan(data.count, 188 * 3)
        XCTAssertEqual(data.count % 188, 0)
        XCTAssertEqual(states(in: data), [s])
    }

    func testNewCommandsRoundTrip() {
        let all: [PhoneCommand] = [.resolution(width: 3840, height: 2160, fps: 30), .resolution(width: 1920, height: 1080, fps: 60),
                                   .resolution(width: 1280, height: 720, fps: 30),
                                   .quality("low"), .quality("normal"), .quality("high")]
        for c in all {
            let line = c.line()
            XCTAssertEqual(line.last, 0x0A)
            XCTAssertLessThanOrEqual(line.count, PhoneCommand.maxLineBytes)
            XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1)
            XCTAssertEqual(PhoneCommand.parse(line), c)
            XCTAssertEqual(PhoneCommand.parse(line.dropLast()), c)
        }
        XCTAssertEqual(String(decoding: PhoneCommand.resolution(width: 1920, height: 1080, fps: 30).line(), as: UTF8.self),
                       "{\"cmd\":\"resolution\",\"value\":\"1920x1080@30\"}\n")
        XCTAssertEqual(String(decoding: PhoneCommand.quality("high").line(), as: UTF8.self),
                       "{\"cmd\":\"quality\",\"value\":\"high\"}\n")
        XCTAssertNotEqual(PhoneCommand.resolution(width: 1920, height: 1080, fps: 30),
                          PhoneCommand.resolution(width: 1920, height: 1080, fps: 60))
    }

    func testNewCommandParsing() {
        func p(_ s: String) -> PhoneCommand? { PhoneCommand.parse(Data(s.utf8)) }
        func res(_ v: String) -> PhoneCommand? { p(#"{"cmd":"resolution","value":""# + v + #""}"#) }
        XCTAssertEqual(res("1920x1080@30"), .resolution(width: 1920, height: 1080, fps: 30))
        XCTAssertEqual(res("3840x2160@60"), .resolution(width: 3840, height: 2160, fps: 60))
        XCTAssertEqual(p(#" { "value" : "1280x720@30" , "cmd" : "resolution" } "# + "\r\n"),
                       .resolution(width: 1280, height: 720, fps: 30))
        XCTAssertEqual(p(#"{"cmd":"quality","value":"low"}"#), .quality("low"))
        XCTAssertEqual(p(#"{"cmd":"quality","value":"normal","extra":true}"#), .quality("normal"))

        // Resoluciones mal formadas: se ignoran.
        for bad in ["", "1920x1080", "1920x1080@", "x1080@30", "1920x@30", "@30", "1920@30", "1920x1080x3@30",
                    "1920x1080@30@60", "1920X1080@30", "1920×1080@30", "1920 x 1080 @ 30", " 1920x1080@30", "1920x1080@30 ",
                    "-1920x1080@30", "+1920x1080@30", "1920x1080@-30", "0x1080@30", "1920x0@30", "1920x1080@0",
                    "1920.0x1080@30", "1920x1080@29.97", "1e3x1080@30", "anchoxalto@fps", "1080p", "4K",
                    "123456x1080@30", "1920x1080@999999", "99999999999999999999x1@1"] {
            XCTAssertNil(res(bad), bad)
        }
        XCTAssertNil(p(#"{"cmd":"resolution","value":1080}"#))
        XCTAssertNil(p(#"{"cmd":"resolution","value":true}"#))
        XCTAssertNil(p(#"{"cmd":"resolution","value":{"w":1920,"h":1080,"fps":30}}"#))
        XCTAssertNil(p(#"{"cmd":"resolution","value":null}"#))
        XCTAssertNil(p(#"{"cmd":"resolution"}"#))

        // Calidades desconocidas o de otro tipo: se ignoran.
        XCTAssertNil(p(#"{"cmd":"quality","value":"ultra"}"#))
        XCTAssertNil(p(#"{"cmd":"quality","value":"High"}"#))
        XCTAssertNil(p(#"{"cmd":"quality","value":""}"#))
        XCTAssertNil(p(#"{"cmd":"quality","value":1}"#))
        XCTAssertNil(p(#"{"cmd":"quality","value":true}"#))
        XCTAssertNil(p(#"{"cmd":"quality"}"#))

        // Los comandos anteriores no cambian.
        XCTAssertEqual(p(#"{"cmd":"zoom","value":2}"#), .zoom(2))
        XCTAssertEqual(p(#"{"cmd":"lock","value":true}"#), .lock(true))
    }

    // MARK: - Ampliacion 3: posicion del enfoque manual

    func testFocusPosDefaults() {
        XCTAssertFalse(sample().hasFocusPos)
        XCTAssertEqual(sample().focusPos, 0)
        XCTAssertFalse(PhoneState().hasFocusPos)
        XCTAssertEqual(PhoneState().focusPos, 0)
    }

    func testStateRoundTripWithFocusPos() throws {
        var s = sample()
        s.focus = "manual"
        s.hasFocusPos = true
        s.focusPos = 0.25
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let json = try enc.encode(s)
        let text = String(decoding: json, as: UTF8.self)
        XCTAssertTrue(text.contains(#""hasFocusPos":true"#), text)
        XCTAssertTrue(text.contains(#""focusPos":0.25"#), text)
        XCTAssertEqual(try JSONDecoder().decode(PhoneState.self, from: json), s)

        // Y por el muxer, con valores que no son exactos en binario.
        for pos in [0, 0.01, 0.42, 0.99, 1] {
            s.focusPos = pos
            let found = states(in: TSMuxer().statePackets(s))
            XCTAssertEqual(found, [s])
            XCTAssertEqual(found.first?.hasFocusPos, true)
            XCTAssertEqual(found.first?.focusPos ?? -1, pos, accuracy: 1e-9)
        }

        var other = s
        other.focusPos = 0.5
        XCTAssertNotEqual(other, s)
        other = s
        other.hasFocusPos = false
        XCTAssertNotEqual(other, s)
    }

    func testSpecExampleWithFocusPos() throws {
        let text = #"{"v":1,"name":"Pixel 8","platform":"android","battery":82,"camera":"back","cameras":["back","front"],"# +
            #""zoom":1.0,"minZoom":0.5,"maxZoom":8.0,"zooms":[0.5,1,2],"torch":false,"hasTorch":true,"mic":true,"# +
            #""paused":false,"focus":"manual","lock":false,"width":3840,"height":2160,"fps":30,"mbps":30,"# +
            #""resolutions":[{"w":1920,"h":1080,"fps":[30,60]}],"quality":"normal","hasFocusPos":true, "focusPos":0.42}"#
        let s = try JSONDecoder().decode(PhoneState.self, from: Data(text.utf8))
        XCTAssertTrue(s.hasFocusPos)
        XCTAssertEqual(s.focusPos, 0.42, accuracy: 1e-9)
        XCTAssertEqual(s.focus, "manual")
        XCTAssertEqual(s.quality, "normal")
        XCTAssertEqual(s.resolutions.count, 1)
    }

    func testOldStateWithoutFocusPosStillDecodes() throws {
        // JSON completo de una app de la ampliacion 2, sin las claves del enfoque.
        let text = #"{"v":1,"name":"Pixel 8","platform":"android","battery":82,"camera":"back","cameras":["back","front"],"# +
            #""zoom":1.0,"minZoom":0.5,"maxZoom":8.0,"zooms":[0.5,1,2],"torch":false,"hasTorch":true,"mic":true,"# +
            #""paused":false,"focus":"auto","lock":false,"width":3840,"height":2160,"fps":30,"mbps":30,"# +
            #""resolutions":[{"w":1280,"h":720,"fps":[30]}],"quality":"low"}"#
        let s = try JSONDecoder().decode(PhoneState.self, from: Data(text.utf8))
        XCTAssertEqual(s.name, "Pixel 8")
        XCTAssertEqual(s.quality, "low")
        XCTAssertEqual(s.resolutions, [PhoneResolution(w: 1280, h: 720, fps: [30])])
        XCTAssertFalse(s.hasFocusPos, "sin la clave no hay deslizador")
        XCTAssertEqual(s.focusPos, 0)
    }

    func testMalformedFocusKeysDoNotInvalidateState() throws {
        func decode(_ extra: String) throws -> PhoneState {
            try JSONDecoder().decode(PhoneState.self, from: Data((#"{"v":1,"name":"X","zoom":2,"# + extra + "}").utf8))
        }
        var s = try decode(#""hasFocusPos":"si","focusPos":"lejos""#)
        XCTAssertEqual(s.name, "X")
        XCTAssertEqual(s.zoom, 2)
        XCTAssertFalse(s.hasFocusPos)
        XCTAssertEqual(s.focusPos, 0)
        s = try decode(#""hasFocusPos":true,"focusPos":null"#)
        XCTAssertTrue(s.hasFocusPos)
        XCTAssertEqual(s.focusPos, 0)
        // Fuera de rango se recorta al leer.
        s = try decode(#""hasFocusPos":true,"focusPos":7"#)
        XCTAssertEqual(s.focusPos, 1)
        s = try decode(#""hasFocusPos":true,"focusPos":-0.5"#)
        XCTAssertEqual(s.focusPos, 0)
        // Solo una de las dos claves.
        s = try decode(#""focusPos":0.5"#)
        XCTAssertFalse(s.hasFocusPos)
        XCTAssertEqual(s.focusPos, 0.5)
    }

    func testFocusPosCommandRoundTrip() {
        for v in [0, 0.01, 0.25, 0.42, 0.5, 0.99, 1] {
            let c = PhoneCommand.focusPos(v)
            let line = c.line()
            XCTAssertEqual(line.last, 0x0A)
            XCTAssertLessThanOrEqual(line.count, PhoneCommand.maxLineBytes)
            XCTAssertEqual(line.filter { $0 == 0x0A }.count, 1)
            guard case .focusPos(let back)? = PhoneCommand.parse(line) else {
                XCTFail("no se pudo leer focusPos \(v)")
                continue
            }
            XCTAssertEqual(back, v, accuracy: 1e-9)
            XCTAssertNotNil(PhoneCommand.parse(line.dropLast()))
        }
        XCTAssertEqual(PhoneCommand.parse(PhoneCommand.focusPos(0.5).line()), .focusPos(0.5))
        XCTAssertEqual(String(decoding: PhoneCommand.focusPos(0.5).line(), as: UTF8.self),
                       "{\"cmd\":\"focusPos\",\"value\":0.5}\n")
        XCTAssertNotEqual(PhoneCommand.focusPos(0.25), PhoneCommand.focusPos(0.5))
        XCTAssertNotEqual(PhoneCommand.focusPos(1), PhoneCommand.zoom(1))
        // Al escribir tambien se recorta, y un valor no finito nunca sale como JSON invalido.
        XCTAssertEqual(PhoneCommand.parse(PhoneCommand.focusPos(3).line()), .focusPos(1))
        XCTAssertEqual(PhoneCommand.parse(PhoneCommand.focusPos(-2).line()), .focusPos(0))
        XCTAssertEqual(PhoneCommand.parse(PhoneCommand.focusPos(.nan).line()), .focusPos(0))
        XCTAssertEqual(PhoneCommand.parse(PhoneCommand.focusPos(.infinity).line()), .focusPos(0))
    }

    func testFocusPosCommandParsing() {
        func p(_ s: String) -> PhoneCommand? { PhoneCommand.parse(Data(s.utf8)) }
        XCTAssertEqual(p(#"{"cmd":"focusPos","value":0.5}"#), .focusPos(0.5))
        XCTAssertEqual(p(#"{"cmd":"focusPos","value":0}"#), .focusPos(0))
        XCTAssertEqual(p(#"{"cmd":"focusPos","value":1}"#), .focusPos(1))
        XCTAssertEqual(p(#"{"cmd":"focusPos","value":1.0}"#), .focusPos(1))
        XCTAssertEqual(p(#" { "value" : 0.25 , "cmd" : "focusPos" , "extra" : true } "# + "\r\n"), .focusPos(0.25))
        // Fuera de rango: se recorta a 0..1.
        XCTAssertEqual(p(#"{"cmd":"focusPos","value":1.5}"#), .focusPos(1))
        XCTAssertEqual(p(#"{"cmd":"focusPos","value":250}"#), .focusPos(1))
        XCTAssertEqual(p(#"{"cmd":"focusPos","value":-0.25}"#), .focusPos(0))
        XCTAssertEqual(p(#"{"cmd":"focusPos","value":-3}"#), .focusPos(0))

        // No numericos o no finitos: se ignoran.
        XCTAssertNil(p(#"{"cmd":"focusPos","value":"0.5"}"#))
        XCTAssertNil(p(#"{"cmd":"focusPos","value":true}"#))
        XCTAssertNil(p(#"{"cmd":"focusPos","value":false}"#))
        XCTAssertNil(p(#"{"cmd":"focusPos","value":null}"#))
        XCTAssertNil(p(#"{"cmd":"focusPos","value":[0.5]}"#))
        XCTAssertNil(p(#"{"cmd":"focusPos","value":{"pos":0.5}}"#))
        XCTAssertNil(p(#"{"cmd":"focusPos","value":NaN}"#))
        XCTAssertNil(p(#"{"cmd":"focusPos","value":Infinity}"#))
        XCTAssertNil(p(#"{"cmd":"focusPos"}"#))
        XCTAssertNil(p(#"{"cmd":"focuspos","value":0.5}"#))

        // Los comandos anteriores no cambian.
        XCTAssertEqual(p(#"{"cmd":"focus","value":"auto"}"#), .focus("auto"))
        XCTAssertEqual(p(#"{"cmd":"focus","value":"manual"}"#), .focus("manual"))
        XCTAssertEqual(p(#"{"cmd":"zoom","value":2}"#), .zoom(2))
    }
}
