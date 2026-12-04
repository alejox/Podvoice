import XCTest
@testable import PodcamKit

final class PodcamKitTests: XCTestCase {
    private func fakeAU(key: Bool, size: Int = 3000) -> Data {
        var d = Data([0, 0, 0, 1, key ? 0x65 : 0x41])
        d.append(Data((0..<size).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) | 0x01 }))  // sin start codes falsos
        return d
    }

    func testRoundTripMuxDemux() {
        let mux = TSMuxer(sampleRate: 48000, channels: 1)
        let sps = Data([0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F]), pps = Data([0, 0, 0, 1, 0x68, 0xCE, 0x3C, 0x80])
        mux.setVideoConfig(sps + pps)
        var stream = Data()
        let base: Int64 = 9_000_000
        for k in 0..<60 {
            stream.append(mux.muxVideo(fakeAU(key: k % 30 == 0, size: 500 + k * 97), ptsUs: base + Int64(k) * 33_333, keyFrame: k % 30 == 0))
            stream.append(mux.muxAudio(Data(repeating: 0x21, count: 200 + k), ptsUs: base + Int64(k) * 21_333))
        }
        XCTAssertEqual(stream.count % 188, 0)

        let demux = TSDemuxer()
        var videos = [(Data, Int64, Bool)](), audios = [(Data, Int64)]()
        demux.onVideo = { videos.append(($0, $1, $2)) }
        demux.onAudio = { audios.append(($0, $1)) }
        // Entrega en trozos irregulares, como un socket.
        var off = 0, step = 1
        while off < stream.count {
            let n = min(step, stream.count - off)
            demux.feed(stream.subdata(in: off..<(off + n)))
            off += n; step = (step * 7 + 13) % 4000 + 1
        }
        demux.flush()

        XCTAssertEqual(videos.count, 60)
        XCTAssertEqual(audios.count, 60)
        XCTAssertTrue(videos[0].2)
        XCTAssertNotNil(H264.parameterSets(videos[0].0), "el keyframe debe llevar SPS/PPS")
        XCTAssertLessThan(abs(videos[1].1 - videos[0].1 - 33_333), 20)
        XCTAssertEqual(H264.annexBToAVCC(videos[5].0).count, 4 + 1 + 500 + 5 * 97)
        let frames = ADTS.frames(audios[3].0)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0].payload.count, 203)
        XCTAssertEqual(frames[0].sampleRate, 48000)
        XCTAssertEqual(frames[0].channels, 1)
    }

    /// Flujo real producido por el muxer de la app Android (Kotlin): debe demultiplexarse igual.
    func testDemuxAndroidStream() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "android-sample", withExtension: "ts", subdirectory: "Resources"))
        let demux = TSDemuxer()
        var video = 0, keys = 0, audio = 0, lastPts: Int64 = -1, monotonic = true
        demux.onVideo = { au, pts, key in
            video += 1; if key { keys += 1 }
            if pts <= lastPts { monotonic = false }; lastPts = pts
            XCTAssertFalse(H264.annexBToAVCC(au).isEmpty)
        }
        demux.onAudio = { adts, _ in audio += ADTS.frames(adts).count }
        demux.feed(try Data(contentsOf: url))
        demux.flush()
        XCTAssertEqual(video, 30)
        XCTAssertGreaterThanOrEqual(keys, 1)
        XCTAssertGreaterThan(audio, 40)
        XCTAssertTrue(monotonic)
    }

    /// Re-empaqueta el flujo Android con el muxer Swift; CI lo valida con ffprobe ($PODCAM_TS_OUT).
    func testRemuxWithSwiftMuxer() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "android-sample", withExtension: "ts", subdirectory: "Resources"))
        let demux = TSDemuxer()
        let mux = TSMuxer(sampleRate: 48000, channels: 1)
        var out = Data()
        demux.onVideo = { au, pts, key in
            if key, let ps = H264.parameterSets(au) {
                mux.setVideoConfig(Data([0, 0, 0, 1]) + ps.sps + Data([0, 0, 0, 1]) + ps.pps)
            }
            // Como VideoToolbox: el AU llega sin SPS/PPS ni AUD; el muxer debe reponerlos.
            out.append(mux.muxVideo(H264.avccToAnnexB(H264.annexBToAVCC(au)), ptsUs: pts, keyFrame: key))
        }
        demux.onAudio = { adts, pts in
            for (k, f) in ADTS.frames(adts).enumerated() {
                out.append(mux.muxAudio(f.payload, ptsUs: pts + Int64(k) * 1024 * 1_000_000 / 48000))
            }
        }
        demux.feed(try Data(contentsOf: url))
        demux.flush()
        XCTAssertGreaterThan(out.count, 10_000)
        if let path = ProcessInfo.processInfo.environment["PODCAM_TS_OUT"] {
            try out.write(to: URL(fileURLWithPath: path))
        }
    }

    func testAVCCRoundTrip() {
        let annexB = Data([0, 0, 0, 1, 0x65, 1, 2, 3, 0, 0, 1, 0x41, 9, 9])
        let avcc = H264.annexBToAVCC(annexB)
        XCTAssertEqual(H264.avccToAnnexB(avcc), Data([0, 0, 0, 1, 0x65, 1, 2, 3, 0, 0, 0, 1, 0x41, 9, 9]))
    }

    func testADTSConfig() {
        XCTAssertEqual(ADTS.audioSpecificConfig(sampleRate: 48000, channels: 1), Data([0x11, 0x88]))
        XCTAssertEqual(ADTS.audioSpecificConfig(sampleRate: 44100, channels: 2), Data([0x12, 0x10]))
    }
}
