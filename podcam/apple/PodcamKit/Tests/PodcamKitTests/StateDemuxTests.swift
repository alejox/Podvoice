import Foundation
import XCTest
@testable import PodcamKit

/// Estado del celular dentro del MPEG-TS (PID 0x0120): reensamblado en el demuxer.
final class StateDemuxTests: XCTestCase {
    private static let sampleJSON = """
    {"v":1,"name":"Pixel 8","platform":"android","battery":82,\
    "camera":"back","cameras":["back","front"],\
    "zoom":1.0,"minZoom":0.5,"maxZoom":8.0,"zooms":[0.5,1,2],\
    "torch":false,"hasTorch":true,"mic":true,"paused":false,\
    "focus":"auto","lock":false,\
    "width":3840,"height":2160,"fps":30,"mbps":30}
    """

    /// Paquetes TS escritos a mano segun la especificacion (no dependen del muxer).
    private func packets(json: Data, firstCC: UInt8 = 0) -> Data {
        var msg = Data(StatePacket.magic)
        msg.append(UInt8((json.count >> 8) & 0xFF))
        msg.append(UInt8(json.count & 0xFF))
        msg.append(json)
        let bytes = [UInt8](msg)
        var out = Data()
        var off = 0
        var cc = firstCC
        while off < bytes.count {
            var p = [UInt8](repeating: 0xFF, count: 188)
            p[0] = 0x47
            p[1] = (off == 0 ? 0x40 : 0x00) | UInt8((StatePacket.pid >> 8) & 0x1F)
            p[2] = UInt8(StatePacket.pid & 0xFF)
            p[3] = 0x10 | (cc & 0x0F)
            let n = min(184, bytes.count - off)
            for k in 0..<n { p[4 + k] = bytes[off + k] }
            out.append(contentsOf: p)
            off += n
            cc = (cc + 1) & 0x0F
        }
        return out
    }

    private func feed(_ demux: TSDemuxer, _ stream: Data, firstStep: Int = 1) {
        var off = 0, step = firstStep
        while off < stream.count {
            let n = min(step, stream.count - off)
            demux.feed(stream.subdata(in: off..<(off + n)))
            off += n
            step = (step * 7 + 13) % 500 + 1
        }
    }

    func testSpecExampleState() throws {
        let json = Data(Self.sampleJSON.utf8)
        let stream = packets(json: json)
        XCTAssertEqual(stream.count % 188, 0)

        let demux = TSDemuxer()
        var states = [PhoneState]()
        demux.onState = { states.append($0) }
        feed(demux, stream)

        XCTAssertEqual(states.count, 1)
        let s = try XCTUnwrap(states.first)
        XCTAssertEqual(s.name, "Pixel 8")
        XCTAssertEqual(s.platform, "android")
        XCTAssertEqual(s.battery, 82)
        XCTAssertEqual(s.cameras, ["back", "front"])
        XCTAssertEqual(s.zooms, [0.5, 1, 2])
        XCTAssertEqual(s.minZoom, 0.5)
        XCTAssertTrue(s.hasTorch)
        XCTAssertFalse(s.torch)
        XCTAssertEqual(s.width, 3840)
        XCTAssertEqual(s.height, 2160)
    }

    func testMultiPacketState() throws {
        // Un nombre largo obliga a repartir el JSON en varios paquetes.
        let longName = String(repeating: "Celular de prueba ", count: 40)
        let text = Self.sampleJSON.replacingOccurrences(of: "Pixel 8", with: longName)
        let json = Data(text.utf8)
        XCTAssertGreaterThan(json.count, 184 * 3)
        let stream = packets(json: json)
        XCTAssertGreaterThanOrEqual(stream.count, 188 * 4)

        let demux = TSDemuxer()
        var states = [PhoneState]()
        demux.onState = { states.append($0) }
        feed(demux, stream, firstStep: 3)
        feed(demux, stream, firstStep: 190)

        XCTAssertEqual(states.count, 2)
        XCTAssertEqual(states.first?.name, longName)
        XCTAssertEqual(states.first, states.last)
    }

    func testStateInterleavedWithMedia() {
        let mux = TSMuxer(sampleRate: 48000, channels: 1)
        mux.setVideoConfig(Data([0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F]) + Data([0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80]))
        let json = Data(Self.sampleJSON.utf8)
        var stream = Data()
        for k in 0..<20 {
            var au = Data([0, 0, 0, 1, k % 10 == 0 ? 0x65 : 0x41])
            au.append(Data((0..<(700 + k * 31)).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) | 0x01 }))
            stream.append(mux.muxVideo(au, ptsUs: 1_000_000 + Int64(k) * 33_333, keyFrame: k % 10 == 0))
            if k % 5 == 0 { stream.append(packets(json: json, firstCC: UInt8(k & 0x0F))) }
            stream.append(mux.muxAudio(Data(repeating: 0x21, count: 150), ptsUs: 1_000_000 + Int64(k) * 21_333))
        }

        let demux = TSDemuxer()
        var states = 0, videos = 0, audios = 0
        demux.onState = { _ in states += 1 }
        demux.onVideo = { _, _, _ in videos += 1 }
        demux.onAudio = { _, _ in audios += 1 }
        feed(demux, stream)
        demux.flush()

        XCTAssertEqual(states, 4)
        XCTAssertEqual(videos, 20)
        XCTAssertEqual(audios, 20)
    }

    func testInvalidStateIsIgnored() {
        let demux = TSDemuxer()
        var states = 0
        demux.onState = { _ in states += 1 }

        // Magia incorrecta.
        var bad = packets(json: Data(Self.sampleJSON.utf8))
        bad[4] = 0x58
        demux.feed(bad)
        // JSON que no es un objeto de estado.
        demux.feed(packets(json: Data("[1,2,3]".utf8)))
        // Continuacion sin inicio: se descarta.
        var orphan = packets(json: Data(Self.sampleJSON.utf8))
        orphan[1] &= 0xBF
        demux.feed(orphan)
        XCTAssertEqual(states, 0)

        // Despues de la basura, un mensaje valido sigue entrando.
        demux.feed(packets(json: Data(Self.sampleJSON.utf8)))
        XCTAssertEqual(states, 1)
    }

    func testMuxerRoundTrip() throws {
        let state = try JSONDecoder().decode(PhoneState.self, from: Data(Self.sampleJSON.utf8))
        let mux = TSMuxer(sampleRate: 48000, channels: 1)
        let stream = mux.statePackets(state)
        XCTAssertFalse(stream.isEmpty)
        XCTAssertEqual(stream.count % 188, 0)

        let demux = TSDemuxer()
        var got: PhoneState?
        demux.onState = { got = $0 }
        feed(demux, stream)
        XCTAssertEqual(got, state)
    }

    func testCommandLines() {
        let commands: [PhoneCommand] = [.camera("front"), .zoom(2), .zoom(0.5), .torch(true), .mic(false),
                                        .pause(true), .focus("manual"), .lock(true)]
        for c in commands {
            let line = c.line()
            XCTAssertEqual(line.last, 0x0A)
            XCTAssertLessThanOrEqual(line.count, 1024)
            XCTAssertEqual(PhoneCommand.parse(line.dropLast()), c)
        }
    }
}
