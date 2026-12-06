import Foundation

/// Protocolo de Podcam: MPEG-TS (H.264 + AAC ADTS) por TCP en el puerto 4747.
public enum PodcamProtocol {
    public static let port: UInt16 = 4747
    public static let bonjourType = "_podcam._tcp"
}

/// Muxer MPEG-TS minimo, identico en formato al de la app Android (TsMuxer.kt).
public final class TSMuxer {
    public static let pmtPID = 0x1000
    public static let videoPID = 0x100
    public static let audioPID = 0x101
    static let ptsOffset90k: Int64 = 90_000

    private var cc = [Int: UInt8]()
    private var baseUs: Int64?
    private var videoConfig: Data?  // SPS + PPS en Annex B
    private let lock = NSLock()
    public var sampleRate: Int
    public var channels: Int

    public init(sampleRate: Int = 48000, channels: Int = 1) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    public func setVideoConfig(_ annexB: Data) { lock.lock(); videoConfig = annexB; lock.unlock() }

    public func setAudioConfig(sampleRate: Int, channels: Int) {
        lock.lock(); self.sampleRate = sampleRate; self.channels = channels; lock.unlock()
    }

    /// `au` en Annex B (con start codes). Si se pasa `state`, en los keyframes va justo despues de PAT/PMT.
    public func muxVideo(_ au: Data, ptsUs: Int64, keyFrame: Bool, state: PhoneState? = nil) -> Data {
        lock.lock(); defer { lock.unlock() }
        var out = Data(capacity: au.count + au.count / 160 * 8 + 1024)
        let pts = to90k(ptsUs)
        if keyFrame {
            out.append(psiLocked())
            if let state { out.append(statePacketsLocked(state)) }
        }
        var payload = Data(capacity: au.count + 64)
        let types = H264.nalTypes(au)
        if types.first != 9 { payload.append(contentsOf: [0, 0, 0, 1, 0x09, 0xF0]) }
        if keyFrame, let cfg = videoConfig, !types.contains(7) { payload.append(cfg) }
        payload.append(au)
        writePES(&out, pid: Self.videoPID, streamID: 0xE0, payload: payload, pts: pts, pcr: max(pts - 9000, 0))
        return out
    }

    /// `aac` es un frame AAC crudo (sin ADTS).
    public func muxAudio(_ aac: Data, ptsUs: Int64) -> Data {
        lock.lock(); defer { lock.unlock() }
        var out = Data(capacity: aac.count + 256)
        var payload = ADTS.header(frameLength: aac.count, sampleRate: sampleRate, channels: channels)
        payload.append(aac)
        writePES(&out, pid: Self.audioPID, streamID: 0xC0, payload: payload, pts: to90k(ptsUs), pcr: nil)
        return out
    }

    public func psi() -> Data { lock.lock(); defer { lock.unlock() }; return psiLocked() }

    /// Estado del celular en paquetes TS completos del PID 0x0120 (vacio si no se puede codificar).
    public func statePackets(_ state: PhoneState) -> Data {
        lock.lock(); defer { lock.unlock() }
        return statePacketsLocked(state)
    }

    private func statePacketsLocked(_ state: PhoneState) -> Data {
        guard let msg = StatePacket.message(state) else { return Data() }
        let pid = StatePacket.pid
        var out = Data(capacity: (msg.count / 184 + 1) * 188)
        var off = 0
        while off < msg.count {
            var p = [UInt8](repeating: 0xFF, count: 188)
            p[0] = 0x47
            p[1] = (off == 0 ? 0x40 : 0) | UInt8((pid >> 8) & 0x1F)
            p[2] = UInt8(pid & 0xFF)
            p[3] = 0x10 | nextCC(pid)  // solo payload
            let n = min(184, msg.count - off)
            for k in 0..<n { p[4 + k] = msg[off + k] }
            out.append(contentsOf: p)
            off += n
        }
        return out
    }

    private func psiLocked() -> Data {
        var out = Data(capacity: 376)
        let pmtHi = UInt8(0xE0 | (Self.pmtPID >> 8)), pmtLo = UInt8(Self.pmtPID & 0xFF)
        out.append(psiPacket(pid: 0, section: section(tableID: 0x00, idExt: 1, body: [0, 1, pmtHi, pmtLo])))
        let vHi = UInt8(0xE0 | (Self.videoPID >> 8)), vLo = UInt8(Self.videoPID & 0xFF)
        let aHi = UInt8(0xE0 | (Self.audioPID >> 8)), aLo = UInt8(Self.audioPID & 0xFF)
        let pmt: [UInt8] = [vHi, vLo, 0xF0, 0,
                            0x1B, vHi, vLo, 0xF0, 0,
                            0x0F, aHi, aLo, 0xF0, 0]
        out.append(psiPacket(pid: Self.pmtPID, section: section(tableID: 0x02, idExt: 1, body: pmt)))
        return out
    }

    private func to90k(_ ptsUs: Int64) -> Int64 {
        if baseUs == nil { baseUs = ptsUs }
        return ((ptsUs - baseUs!) * 9 / 100 + Self.ptsOffset90k) & 0x1_FFFF_FFFF
    }

    private func nextCC(_ pid: Int) -> UInt8 {
        let v = cc[pid] ?? 0
        cc[pid] = (v + 1) & 0x0F
        return v
    }

    private func writePES(_ out: inout Data, pid: Int, streamID: UInt8, payload: Data, pts: Int64, pcr: Int64?) {
        let pesLen = 3 + 5 + payload.count
        let unbounded = pesLen > 0xFFFF || streamID == 0xE0
        var data = Data([0, 0, 1, streamID,
                         unbounded ? 0 : UInt8(pesLen >> 8), unbounded ? 0 : UInt8(pesLen & 0xFF),
                         0x80, 0x80, 5])
        data.append(contentsOf: TS.encodePTS(pts, prefix: 0x2))
        data.append(payload)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var off = 0
            var first = true
            while off < bytes.count {
                off += packet(&out, pid: pid, pusi: first, pcr: first ? pcr : nil, bytes: bytes, offset: off)
                first = false
            }
        }
    }

    private func packet(_ out: inout Data, pid: Int, pusi: Bool, pcr: Int64?, bytes: UnsafeBufferPointer<UInt8>, offset: Int) -> Int {
        let len = bytes.count - offset
        let payloadLen = min(len, 184 - (pcr != nil ? 8 : 0))
        let afTotal = 184 - payloadLen
        var p = [UInt8](repeating: 0xFF, count: 188)
        p[0] = 0x47
        p[1] = (pusi ? 0x40 : 0) | UInt8((pid >> 8) & 0x1F)
        p[2] = UInt8(pid & 0xFF)
        p[3] = (afTotal > 0 ? 0x30 : 0x10) | nextCC(pid)
        var i = 4
        if afTotal > 0 {
            p[i] = UInt8(afTotal - 1); i += 1
            if afTotal > 1 {
                p[i] = pcr != nil ? 0x10 : 0x00; i += 1
                if let pcr {
                    p[i] = UInt8((pcr >> 25) & 0xFF); p[i + 1] = UInt8((pcr >> 17) & 0xFF)
                    p[i + 2] = UInt8((pcr >> 9) & 0xFF); p[i + 3] = UInt8((pcr >> 1) & 0xFF)
                    p[i + 4] = UInt8(((pcr & 1) << 7) | 0x7E); p[i + 5] = 0
                }
                i = 4 + afTotal  // el resto del campo de adaptacion queda en 0xFF (relleno)
            }
        }
        for k in 0..<payloadLen { p[i + k] = bytes[offset + k] }
        out.append(contentsOf: p)
        return payloadLen
    }

    private func section(tableID: UInt8, idExt: Int, body: [UInt8]) -> [UInt8] {
        let len = 5 + body.count + 4
        var s: [UInt8] = [tableID, UInt8(0xB0 | (len >> 8)), UInt8(len & 0xFF),
                          UInt8(idExt >> 8), UInt8(idExt & 0xFF), 0xC1, 0, 0]
        s += body
        let crc = TS.crc32(s)
        s += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
        return s
    }

    private func psiPacket(pid: Int, section: [UInt8]) -> Data {
        var p = [UInt8](repeating: 0xFF, count: 188)
        p[0] = 0x47; p[1] = UInt8(0x40 | (pid >> 8)); p[2] = UInt8(pid & 0xFF)
        p[3] = 0x10 | nextCC(pid); p[4] = 0
        for (k, b) in section.enumerated() { p[5 + k] = b }
        return Data(p)
    }
}

enum TS {
    static func encodePTS(_ pts: Int64, prefix: UInt8) -> [UInt8] {
        [UInt8((Int64(prefix) << 4) | ((pts >> 29) & 0x0E) | 1),
         UInt8((pts >> 22) & 0xFF),
         UInt8(((pts >> 14) & 0xFE) | 1),
         UInt8((pts >> 7) & 0xFF),
         UInt8(((pts << 1) & 0xFE) | 1)]
    }

    static func decodePTS(_ b: UnsafeBufferPointer<UInt8>, _ i: Int) -> Int64 {
        (Int64(b[i] & 0x0E) << 29) | (Int64(b[i + 1]) << 22) | (Int64(b[i + 2] & 0xFE) << 14) |
            (Int64(b[i + 3]) << 7) | (Int64(b[i + 4]) >> 1)
    }

    static func crc32(_ d: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in d {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 { crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
        }
        return crc
    }
}
