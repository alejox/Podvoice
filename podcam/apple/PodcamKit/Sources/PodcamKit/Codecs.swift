import Foundation

public enum H264 {
    /// Tipos de NAL presentes en un buffer Annex B.
    public static func nalTypes(_ d: Data) -> [Int] { nalUnits(d).map { Int($0.first ?? 0) & 0x1F } }

    /// Divide Annex B en NALs (sin start codes).
    public static func nalUnits(_ d: Data) -> [Data] {
        var units = [Data]()
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            let n = b.count
            var starts = [(Int, Int)]()  // (inicio del start code, inicio del NAL)
            var i = 0
            while i + 2 < n {
                if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                    let sc = (i > 0 && b[i - 1] == 0) ? i - 1 : i
                    starts.append((sc, i + 3)); i += 3
                } else { i += 1 }
            }
            for (k, s) in starts.enumerated() {
                let end = k + 1 < starts.count ? starts[k + 1].0 : n
                if end > s.1 { units.append(Data(b[s.1..<end])) }
            }
        }
        return units
    }

    /// Annex B -> AVCC (cada NAL precedido por su longitud de 4 bytes), sin SPS/PPS/AUD.
    public static func annexBToAVCC(_ d: Data, dropParameterSets: Bool = true) -> Data {
        var out = Data(capacity: d.count + 16)
        for nal in nalUnits(d) {
            let t = Int(nal.first ?? 0) & 0x1F
            if t == 9 || (dropParameterSets && (t == 7 || t == 8)) { continue }
            var len = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
            out.append(nal)
        }
        return out
    }

    /// AVCC (longitudes de 4 bytes) -> Annex B.
    public static func avccToAnnexB(_ d: Data) -> Data {
        var out = Data(capacity: d.count + 16)
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + 4 <= b.count {
                let len = Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3])
                i += 4
                guard len > 0, i + len <= b.count else { break }
                out.append(contentsOf: [0, 0, 0, 1])
                out.append(contentsOf: b[i..<(i + len)])
                i += len
            }
        }
        return out
    }

    /// Extrae (SPS, PPS) de un AU Annex B si estan presentes.
    public static func parameterSets(_ d: Data) -> (sps: Data, pps: Data)? {
        var sps: Data?, pps: Data?
        for nal in nalUnits(d) {
            switch Int(nal.first ?? 0) & 0x1F {
            case 7: sps = nal
            case 8: pps = nal
            default: break
            }
        }
        if let sps, let pps { return (sps, pps) }
        return nil
    }
}

public enum ADTS {
    public static let sampleRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    public static func header(frameLength: Int, sampleRate: Int, channels: Int) -> Data {
        let freq = sampleRates.firstIndex(of: sampleRate) ?? 3
        let len = frameLength + 7
        return Data([0xFF, 0xF1,
                     UInt8((1 << 6) | (freq << 2) | (channels >> 2)),
                     UInt8(((channels & 3) << 6) | (len >> 11)),
                     UInt8((len >> 3) & 0xFF),
                     UInt8(((len & 7) << 5) | 0x1F),
                     0xFC])
    }

    public struct Frame {
        public let payload: Data  // AAC crudo, sin cabecera
        public let sampleRate: Int
        public let channels: Int
    }

    /// Separa un buffer con uno o varios frames ADTS.
    public static func frames(_ d: Data) -> [Frame] {
        var out = [Frame]()
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + 7 <= b.count {
                guard b[i] == 0xFF, (b[i + 1] & 0xF0) == 0xF0 else { i += 1; continue }
                let len = (Int(b[i + 3] & 3) << 11) | (Int(b[i + 4]) << 3) | (Int(b[i + 5]) >> 5)
                let hdr = (b[i + 1] & 1) == 0 ? 9 : 7
                guard len >= hdr, i + len <= b.count else { break }
                let freq = Int((b[i + 2] >> 2) & 0x0F)
                let ch = Int((b[i + 2] & 1) << 2) | Int(b[i + 3] >> 6)
                out.append(Frame(payload: Data(b[(i + hdr)..<(i + len)]),
                                 sampleRate: freq < sampleRates.count ? sampleRates[freq] : 48000,
                                 channels: max(ch, 1)))
                i += len
            }
        }
        return out
    }

    /// AudioSpecificConfig (2 bytes) para AAC-LC: necesario para crear el decodificador.
    public static func audioSpecificConfig(sampleRate: Int, channels: Int) -> Data {
        let freq = sampleRates.firstIndex(of: sampleRate) ?? 3
        return Data([UInt8((2 << 3) | (freq >> 1)), UInt8(((freq & 1) << 7) | (channels << 3))])
    }
}
