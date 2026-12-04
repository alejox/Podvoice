import CoreMedia
import Foundation
import VideoToolbox

/// H.264 por hardware (VideoToolbox), en tiempo real y sin B-frames.
public final class VideoEncoder {
    public init() {}
    /// (AU en Annex B, PTS en microsegundos, keyframe, SPS+PPS en Annex B si es keyframe)
    public var onEncoded: ((Data, Int64, Bool, Data?) -> Void)?
    private var session: VTCompressionSession?
    private var forceKey = false
    private let lock = NSLock()

    public func configure(width: Int32, height: Int32, fps: Int, bitrate: Int) {
        invalidate()
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: width, height: height,
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { return }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: [bitrate * 3 / 2 / 8, 1] as CFArray)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(s)
        lock.lock(); session = s; lock.unlock()
    }

    public func requestKeyFrame() { lock.lock(); forceKey = true; lock.unlock() }

    public func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        lock.lock()
        let s = session
        let key = forceKey
        forceKey = false
        lock.unlock()
        guard let s else { return }
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(s, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sbuf in
            guard status == noErr, let sbuf else { return }
            self?.handle(sbuf)
        }
    }

    public func invalidate() {
        lock.lock(); let s = session; session = nil; lock.unlock()
        if let s {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
    }

    private func handle(_ sb: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sb), let block = CMSampleBufferGetDataBuffer(sb) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let key = !notSync

        var params: Data?
        if key, let fmt = CMSampleBufferGetFormatDescription(sb) {
            var d = Data()
            for i in 0..<2 {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i,
                                                                      parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                                                                      parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                   let ptr {
                    d.append(contentsOf: [0, 0, 0, 1])
                    d.append(ptr, count: size)
                }
            }
            params = d
        }

        let length = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: length)
        let copied = avcc.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        onEncoded?(H264.avccToAnnexB(avcc), Int64(CMTimeGetSeconds(pts) * 1_000_000), key, params)
    }
}
