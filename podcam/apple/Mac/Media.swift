import AVFoundation
import CoreMedia
import Foundation
import PodcamKit
import VideoToolbox

/// H.264 -> CVPixelBuffer BGRA 1920x1080 (formato que espera la camara virtual) con VideoToolbox.
final class VideoDecoder {
    static let outputWidth = 1920
    static let outputHeight = 1080

    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var sps = Data(), pps = Data()
    private(set) var sourceSize = CGSize.zero

    func decode(_ annexB: Data, ptsUs: Int64) {
        if let ps = H264.parameterSets(annexB), ps.sps != sps || ps.pps != pps { makeSession(ps.sps, ps.pps) }
        guard let session, let format else { return }  // espera al primer keyframe
        let avcc = H264.annexBToAVCC(annexB)
        guard !avcc.isEmpty else { return }

        var block: CMBlockBuffer?
        let len = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: len,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: len, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return }
        _ = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                 offsetIntoDestination: 0, dataLength: len) }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = len
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return }
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression],
                                                       infoFlagsOut: nil) { [weak self] status, _, image, pts, _ in
            guard status == noErr, let image else { return }
            self?.onFrame?(image, pts)
        }
        if status == kVTInvalidSessionErr { invalidate() }
    }

    func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil; format = nil; sps = Data(); pps = Data()
    }

    private func makeSession(_ newSPS: Data, _ newPPS: Data) {
        invalidate()
        var fmt: CMVideoFormatDescription?
        let s = [UInt8](newSPS), p = [UInt8](newPPS)
        let status = s.withUnsafeBufferPointer { sp in
            p.withUnsafeBufferPointer { pp -> OSStatus in
                let ptrs: [UnsafePointer<UInt8>] = [sp.baseAddress!, pp.baseAddress!]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 2,
                                                                           parameterSetPointers: ptrs, parameterSetSizes: [s.count, p.count],
                                                                           nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            }
        }
        guard status == noErr, let fmt else { return }
        let dims = CMVideoFormatDescriptionGetDimensions(fmt)
        sourceSize = CGSize(width: Int(dims.width), height: Int(dims.height))
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Self.outputWidth,
            kCVPixelBufferHeightKey: Self.outputHeight,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var sess: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt, decoderSpecification: nil,
                                           imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                           decompressionSessionOut: &sess) == noErr, let sess else { return }
        VTSessionSetProperty(sess, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = sess; format = fmt; sps = newSPS; pps = newPPS
    }
}

/// AAC (ADTS) -> PCM y reproduccion opcional por los altavoces (monitor).
final class AudioPlayer {
    var monitor = false {
        didSet { if !monitor { node.stop() } }
    }
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private var pcmFormat: AVAudioFormat?
    private var config = (rate: 0, channels: 0)
    private var queued = 0
    private let lock = NSLock()

    init() { engine.attach(node) }

    func handle(adts: Data) {
        guard monitor else { return }
        for frame in ADTS.frames(adts) { decode(frame) }
    }

    func stop() { node.stop(); engine.stop(); config = (0, 0) }

    private func setup(rate: Int, channels: Int) {
        engine.stop()
        var asbd = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatMPEG4AAC,
                                               mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
                                               mFramesPerPacket: 1024, mBytesPerFrame: 0,
                                               mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        guard let inF = AVAudioFormat(streamDescription: &asbd),
              let outF = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: AVAudioChannelCount(channels)),
              let conv = AVAudioConverter(from: inF, to: outF) else { return }
        conv.magicCookie = ADTS.audioSpecificConfig(sampleRate: rate, channels: channels)
        inFormat = inF; pcmFormat = outF; converter = conv; config = (rate, channels)
        engine.disconnectNodeOutput(node)
        engine.connect(node, to: engine.mainMixerNode, format: outF)
        try? engine.start()
    }

    private func decode(_ f: ADTS.Frame) {
        if config.rate != f.sampleRate || config.channels != f.channels { setup(rate: f.sampleRate, channels: f.channels) }
        guard let conv = converter, let inFormat, let pcmFormat else { return }
        let comp = AVAudioCompressedBuffer(format: inFormat, packetCapacity: 1, maximumPacketSize: f.payload.count)
        f.payload.withUnsafeBytes { comp.data.copyMemory(from: $0.baseAddress!, byteCount: f.payload.count) }
        comp.byteLength = UInt32(f.payload.count)
        comp.packetCount = 1
        comp.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                   mDataByteSize: UInt32(f.payload.count))
        guard let out = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 2048) else { return }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, st in
            if fed { st.pointee = .noDataNow; return nil }
            fed = true; st.pointee = .haveData; return comp
        }
        guard out.frameLength > 0 else { return }
        lock.lock()
        // Evita acumular retraso: si hay mas de ~150 ms en cola, descarta.
        let tooMuch = queued > Int(pcmFormat.sampleRate * 0.15)
        if !tooMuch { queued += Int(out.frameLength) }
        lock.unlock()
        if tooMuch { return }
        let n = Int(out.frameLength)
        node.scheduleBuffer(out) { [weak self] in
            self?.lock.lock(); self?.queued -= n; self?.lock.unlock()
        }
        if !node.isPlaying { node.play() }
    }
}
