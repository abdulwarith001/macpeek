import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Hardware-accelerated low-latency H.264 encoder outputting AVCC length-prefixed
/// NAL units ready to feed straight into `AVSampleBufferDisplayLayer`.
final class H264Encoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private let width: Int32
    private let height: Int32
    private let onConfig: @Sendable (_ sps: Data, _ pps: Data) -> Void
    private let onFrame: @Sendable (_ isKeyframe: Bool, _ ptsMicroseconds: UInt64, _ avccData: Data) -> Void

    private var lastSPS = Data()
    private var lastPPS = Data()
    private var forceNextKeyframe = true
    private let lock = NSLock()

    init(
        width: Int,
        height: Int,
        bitrate: Int = 12_000_000,
        fps: Int = 60,
        maxKeyframeIntervalSeconds: Double = 2.0,
        onConfig: @escaping @Sendable (Data, Data) -> Void,
        onFrame: @escaping @Sendable (Bool, UInt64, Data) -> Void
    ) throws {
        // H.264 4:2:0 requires even dimensions.
        self.width = Int32(max(2, width & ~1))
        self.height = Int32(max(2, height & ~1))
        self.onConfig = onConfig
        self.onFrame = onFrame

        var createdSession: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: self.width,
            height: self.height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.compressionOutputCallback,
            refcon: refcon,
            compressionSessionOut: &createdSession
        )

        guard status == noErr, let session = createdSession else {
            throw NSError(
                domain: "MacPeekHost.H264Encoder",
                code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "Failed to create VideoToolbox H.264 session (status \(status))."]
            )
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        let keyIntervalFrames = max(15, Int((Double(fps) * maxKeyframeIntervalSeconds).rounded()))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: keyIntervalFrames as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: maxKeyframeIntervalSeconds as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)

        let bytesPerSecond = max(1, (bitrate * 3) / (2 * 8))
        let limits: [NSNumber] = [NSNumber(value: bytesPerSecond), NSNumber(value: 1)]
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)

        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
    }

    func requestKeyframe() {
        lock.lock()
        forceNextKeyframe = true
        lock.unlock()
    }

    func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, duration: CMTime) {
        lock.lock()
        guard let session else {
            lock.unlock()
            return
        }
        let shouldForce = forceNextKeyframe
        forceNextKeyframe = false
        lock.unlock()

        var frameProperties: CFDictionary?
        if shouldForce {
            frameProperties = [
                kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue
            ] as CFDictionary
        }

        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            frameProperties: frameProperties,
            sourceFrameRefcon: nil,
            infoFlagsOut: nil
        )
    }

    func invalidate() {
        lock.lock()
        let active = session
        session = nil
        lock.unlock()

        if let active {
            VTCompressionSessionCompleteFrames(active, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(active)
        }
    }

    deinit {
        invalidate()
    }

    private static let compressionOutputCallback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
        guard status == noErr, let refcon, let sampleBuffer else { return }
        let encoder = Unmanaged<H264Encoder>.fromOpaque(refcon).takeUnretainedValue()
        encoder.handleEncodedSample(sampleBuffer)
    }

    private func handleEncodedSample(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }

        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            emitParameterSetsIfNeeded(formatDesc)
        }

        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let dataPointer, totalLength > 0 else { return }

        let avccData = Data(bytes: dataPointer, count: totalLength)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsUS = pts.isValid && pts.seconds > 0 ? UInt64(pts.seconds * 1_000_000.0) : 0
        onFrame(isKeyframe, ptsUS, avccData)
    }

    private func emitParameterSetsIfNeeded(_ formatDesc: CMFormatDescription) {
        var spsPtr: UnsafePointer<UInt8>?
        var spsSize = 0
        var ppsPtr: UnsafePointer<UInt8>?
        var ppsSize = 0
        var count = 0

        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 0,
            parameterSetPointerOut: &spsPtr,
            parameterSetSizeOut: &spsSize,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: nil
        ) == noErr,
        count >= 2,
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            formatDesc,
            parameterSetIndex: 1,
            parameterSetPointerOut: &ppsPtr,
            parameterSetSizeOut: &ppsSize,
            parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: nil
        ) == noErr,
        let spsPtr,
        let ppsPtr else {
            return
        }

        let sps = Data(bytes: spsPtr, count: spsSize)
        let pps = Data(bytes: ppsPtr, count: ppsSize)

        lock.lock()
        let changed = (sps != lastSPS || pps != lastPPS)
        if changed {
            lastSPS = sps
            lastPPS = pps
        }
        lock.unlock()

        onConfig(sps, pps)
    }
}
