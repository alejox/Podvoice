import AVFoundation
import Foundation

/// PCM del microfono -> AAC-LC (frames de 1024 muestras) con AVAudioConverter.
public final class AudioEncoder {
    public init() {}
    /// (frame AAC crudo, PTS en microsegundos)
    public var onEncoded: ((Data, Int64) -> Void)?
    /// (frecuencia, canales) cuando cambia el formato de entrada
    public var onFormat: ((Int, Int) -> Void)?
    public var muted = false

    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private var outFormat: AVAudioFormat?
    private var pending = [AVAudioPCMBuffer]()
    private var firstPtsUs: Int64 = 0
    private var packetsOut: Int64 = 0
    private var framesIn: Int64 = 0
    private static let encoderDelay: Int64 = 2112  // muestras de "priming" del codificador AAC de Apple

    /// Muestras de captura (iOS: AVCaptureAudioDataOutput).
    public func encode(_ sb: CMSampleBuffer) {
        guard let fd = CMSampleBufferGetFormatDescription(sb) else { return }
        let fmt = AVAudioFormat(cmAudioFormatDescription: fd)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return }
        pcm.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames),
                                                           into: pcm.mutableAudioBufferList) == noErr else { return }
        encode(pcm, ptsUs: Int64(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb)) * 1_000_000))
    }

    /// PCM con su PTS (en microsegundos) del primer frame.
    public func encode(_ pcm: AVAudioPCMBuffer, ptsUs: Int64) {
        let fmt = pcm.format
        // Si la captura se detuvo un rato (pausa, segundo plano) el PTS salta: se reinicia la cuenta
        // para que el audio no quede atrasado respecto al video.
        let expected = firstPtsUs + framesIn * 1_000_000 / Int64(max(fmt.sampleRate, 1))
        if converter == nil || inFormat != fmt || abs(ptsUs - expected) > 500_000 {
            setup(fmt)
            firstPtsUs = ptsUs
            packetsOut = 0
            framesIn = 0
        }
        framesIn += Int64(pcm.frameLength)
        if muted {
            for buf in UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList) {
                if let p = buf.mData { memset(p, 0, Int(buf.mDataByteSize)) }
            }
        }
        pending.append(pcm)
        drain()
    }

    private func setup(_ fmt: AVAudioFormat) {
        inFormat = fmt
        pending.removeAll()
        let channels = min(Int(fmt.channelCount), 2)
        var desc = AudioStreamBasicDescription(mSampleRate: fmt.sampleRate, mFormatID: kAudioFormatMPEG4AAC,
                                               mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 1024,
                                               mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
                                               mBitsPerChannel: 0, mReserved: 0)
        guard let out = AVAudioFormat(streamDescription: &desc),
              let conv = AVAudioConverter(from: fmt, to: out) else { converter = nil; return }
        conv.bitRate = 128_000
        converter = conv
        outFormat = out
        onFormat?(Int(fmt.sampleRate), channels)
    }

    private func drain() {
        guard let conv = converter, let outFormat else { return }
        while true {
            let out = AVAudioCompressedBuffer(format: outFormat, packetCapacity: 1,
                                              maximumPacketSize: max(conv.maximumOutputPacketSize, 1536))
            var err: NSError?
            let status = conv.convert(to: out, error: &err) { [weak self] _, outStatus in
                guard let self, !self.pending.isEmpty else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                outStatus.pointee = .haveData
                return self.pending.removeFirst()
            }
            guard status == .haveData, out.packetCount > 0, out.byteLength > 0 else { break }
            let data = Data(bytes: out.data, count: Int(out.byteLength))
            let sr = Int64(outFormat.sampleRate)
            let pts = firstPtsUs + (packetsOut * 1024 - Self.encoderDelay) * 1_000_000 / sr
            packetsOut += 1
            onEncoded?(data, pts)
        }
    }
}
