import Foundation

/// Demuxer MPEG-TS incremental: recibe bytes tal como llegan del socket y entrega
/// access units H.264 (Annex B) y frames ADTS con su PTS en microsegundos.
public final class TSDemuxer {
    public var onVideo: ((_ annexB: Data, _ ptsUs: Int64, _ keyFrame: Bool) -> Void)?
    public var onAudio: ((_ adts: Data, _ ptsUs: Int64) -> Void)?
    /// Estado del celular (PID 0x0120, fuera del PMT). Solo lo envian las apps nuevas.
    public var onState: ((PhoneState) -> Void)?

    private var buffer = Data()
    private var pmtPID: Int?
    private var videoPID: Int?
    private var audioPID: Int?
    private var pes = [Int: (data: Data, pts: Int64?)]()
    /// Mensaje de estado en curso (JSON parcial) y su longitud total anunciada.
    private var stateData: Data?
    private var stateLength = 0
    private static let maxStateBytes = 4096

    public init() {}

    public func reset() {
        buffer.removeAll(); pmtPID = nil; videoPID = nil; audioPID = nil; pes.removeAll()
        stateData = nil; stateLength = 0
    }

    public func feed(_ bytes: Data) {
        buffer.append(bytes)
        var consumed = 0
        buffer.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + 188 <= b.count {
                if b[i] != 0x47 { i += 1; continue }  // re-sincroniza
                if i + 188 < b.count && b[i + 188] != 0x47 { i += 1; continue }
                parsePacket(UnsafeBufferPointer(rebasing: b[i..<(i + 188)]))
                i += 188
            }
            consumed = i
        }
        if consumed > 0 { buffer.removeSubrange(0..<consumed) }
        if buffer.count > 4 * 188 * 1000 { buffer.removeAll() }  // basura sin sincronismo
    }

    /// Entrega lo que quede pendiente (fin del flujo).
    public func flush() {
        for pid in Array(pes.keys) { emit(pid: pid) }
    }

    private func parsePacket(_ p: UnsafeBufferPointer<UInt8>) {
        let pusi = (p[1] & 0x40) != 0
        let pid = (Int(p[1] & 0x1F) << 8) | Int(p[2])
        let afc = (p[3] >> 4) & 3
        var i = 4
        if afc == 2 || afc == 3 { i += 1 + Int(p[4]) }
        guard afc & 1 == 1, i < 188 else { return }
        let payload = UnsafeBufferPointer(rebasing: p[i..<188])

        if pid == StatePacket.pid { parseState(payload, pusi: pusi); return }
        if pid == 0 { if pusi { parsePAT(payload) }; return }
        if pid == pmtPID { if pusi { parsePMT(payload) }; return }
        guard pid == videoPID || pid == audioPID else { return }

        if pusi {
            emit(pid: pid)
            guard payload.count >= 9, payload[0] == 0, payload[1] == 0, payload[2] == 1 else { return }
            let flags = payload[7]
            let hdrLen = Int(payload[8])
            var pts: Int64?
            if flags & 0x80 != 0, payload.count >= 14 { pts = TS.decodePTS(payload, 9) }
            let start = 9 + hdrLen
            guard start <= payload.count else { return }
            pes[pid] = (Data(payload[start...]), pts)
        } else if pes[pid] != nil {
            pes[pid]!.data.append(contentsOf: payload)
        }
    }

    /// Reensambla "PCS1" + longitud (2 bytes big-endian) + JSON, repartido en uno o varios paquetes.
    private func parseState(_ payload: UnsafeBufferPointer<UInt8>, pusi: Bool) {
        if pusi {
            stateData = nil; stateLength = 0
            let magic = StatePacket.magic
            let header = magic.count + 2
            guard payload.count >= header else { return }
            for k in 0..<magic.count where payload[k] != magic[k] { return }
            let len = (Int(payload[magic.count]) << 8) | Int(payload[magic.count + 1])
            guard len > 0, len <= Self.maxStateBytes else { return }
            stateLength = len
            let take = min(len, payload.count - header)
            stateData = Data(payload[header..<(header + take)])
        } else if stateData != nil {
            let take = min(stateLength - stateData!.count, payload.count)
            if take > 0 { stateData!.append(contentsOf: payload[0..<take]) }
        } else {
            return
        }
        guard let data = stateData, data.count >= stateLength else { return }
        stateData = nil; stateLength = 0
        if let state = try? JSONDecoder().decode(PhoneState.self, from: data) { onState?(state) }
    }

    private func emit(pid: Int) {
        guard let entry = pes.removeValue(forKey: pid), !entry.data.isEmpty else { return }
        let ptsUs = (entry.pts ?? 0) * 100 / 9
        if pid == videoPID {
            let key = H264.nalTypes(entry.data).contains(5)
            onVideo?(entry.data, ptsUs, key)
        } else {
            onAudio?(entry.data, ptsUs)
        }
    }

    private func section(_ payload: UnsafeBufferPointer<UInt8>) -> UnsafeBufferPointer<UInt8>? {
        guard payload.count > 1 else { return nil }
        let start = 1 + Int(payload[0])  // pointer_field
        guard start + 3 <= payload.count else { return nil }
        let len = (Int(payload[start + 1] & 0x0F) << 8) | Int(payload[start + 2])
        guard start + 3 + len <= payload.count else { return nil }
        return UnsafeBufferPointer(rebasing: payload[start..<(start + 3 + len)])
    }

    private func parsePAT(_ payload: UnsafeBufferPointer<UInt8>) {
        guard let s = section(payload), s[0] == 0x00 else { return }
        var i = 8
        while i + 4 <= s.count - 4 {
            let program = (Int(s[i]) << 8) | Int(s[i + 1])
            let pid = (Int(s[i + 2] & 0x1F) << 8) | Int(s[i + 3])
            if program != 0 { pmtPID = pid; return }
            i += 4
        }
    }

    private func parsePMT(_ payload: UnsafeBufferPointer<UInt8>) {
        guard let s = section(payload), s[0] == 0x02, s.count >= 16 else { return }
        let progInfoLen = (Int(s[10] & 0x0F) << 8) | Int(s[11])
        var i = 12 + progInfoLen
        while i + 5 <= s.count - 4 {
            let type = s[i]
            let pid = (Int(s[i + 1] & 0x1F) << 8) | Int(s[i + 2])
            let esLen = (Int(s[i + 3] & 0x0F) << 8) | Int(s[i + 4])
            if type == 0x1B { videoPID = pid }
            if type == 0x0F { audioPID = pid }
            i += 5 + esLen
        }
    }
}
