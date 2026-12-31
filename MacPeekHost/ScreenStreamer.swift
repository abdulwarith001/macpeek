import CoreAudio
import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Captures the main macOS display with `ScreenCaptureKit` at 60 fps and pipes
/// native NV12 frames straight into `H264Encoder` (zero RGB conversion), plus optional
/// on-demand system audio capture (`48 kHz` stereo `Int16` PCM).
final class ScreenStreamer: NSObject, @unchecked Sendable {
    private let sampleQueue = DispatchQueue(label: "com.macpeek.host.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.macpeek.host.audio", qos: .userInteractive)
    private let audioLock = NSLock()
    private var audioEnabled = false

    private let encoderLock = NSLock()
    private var stream: SCStream?
    private var displaySize: CGSize = .zero
    private var activeProfile: StreamQualityProfile = .high
    private var showsCursor = true
    private var encoder: H264Encoder?
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS: CMTime = .invalid
    private var lastDuration: CMTime = .invalid
    private(set) var outputWidth: Int = 0
    private(set) var outputHeight: Int = 0
    private(set) var outputFPS: Int = 60

    private let onConfig: @Sendable (Data, Data) -> Void
    private let onFrame: @Sendable (Bool, UInt64, Data) -> Void
    private let onAudioFrame: @Sendable (UInt32, UInt8, Data) -> Void
    private let onError: @Sendable (String) -> Void

    init(
        onConfig: @escaping @Sendable (Data, Data) -> Void,
        onFrame: @escaping @Sendable (Bool, UInt64, Data) -> Void,
        onAudioFrame: @escaping @Sendable (UInt32, UInt8, Data) -> Void = { _, _, _ in },
        onError: @escaping @Sendable (String) -> Void
    ) {
        self.onConfig = onConfig
        self.onFrame = onFrame
        self.onAudioFrame = onAudioFrame
        self.onError = onError
    }

    func setAudioEnabled(_ enabled: Bool) {
        audioLock.lock()
        audioEnabled = enabled
        audioLock.unlock()
    }

    private var isAudioEnabled: Bool {
        audioLock.lock()
        defer { audioLock.unlock() }
        return audioEnabled
    }

    private var currentEncoder: H264Encoder? {
        encoderLock.lock()
        defer { encoderLock.unlock() }
        return encoder
    }

    private func replaceEncoder(_ newEncoder: H264Encoder?) -> H264Encoder? {
        encoderLock.lock()
        let old = encoder
        encoder = newEncoder
        encoderLock.unlock()
        return old
    }

    private static func makeStreamConfiguration(width: Int, height: Int, fps: Int, showsCursor: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        config.queueDepth = 3
        config.showsCursor = showsCursor
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        return config
    }

    private static func scaledDimensions(for size: CGSize, maxWidth: Int) -> (width: Int, height: Int) {
        let srcW = max(1.0, Double(size.width))
        let srcH = max(1.0, Double(size.height))
        let scale = min(1.0, Double(maxWidth) / srcW)
        let targetW = max(2, Int((srcW * scale).rounded()) & ~1)
        let targetH = max(2, Int((srcH * scale).rounded()) & ~1)
        return (targetW, targetH)
    }

    func start(profile: StreamQualityProfile = .high) async throws -> (width: Int, height: Int) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(
                domain: "MacPeekHost.ScreenStreamer",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active display found to capture."]
            )
        }

        let size = CGSize(width: display.width, height: display.height)
        self.displaySize = size
        self.activeProfile = profile
        let dims = Self.scaledDimensions(for: size, maxWidth: profile.maxWidth)
        self.outputWidth = dims.width
        self.outputHeight = dims.height
        self.outputFPS = profile.fps

        let newEncoder = try H264Encoder(
            width: dims.width,
            height: dims.height,
            bitrate: profile.bitrate,
            fps: profile.fps,
            maxKeyframeIntervalSeconds: profile.maxKeyframeIntervalSeconds,
            onConfig: onConfig,
            onFrame: onFrame
        )
        _ = replaceEncoder(newEncoder)

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = Self.makeStreamConfiguration(width: dims.width, height: dims.height, fps: profile.fps, showsCursor: showsCursor)

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await scStream.startCapture()
        self.stream = scStream

        return dims
    }

    /// Live-updates capture resolution, frame rate, and H.264 bitrate without stopping the stream.
    func applyQuality(_ profile: StreamQualityProfile) async throws -> (width: Int, height: Int) {
        guard let activeStream = stream, displaySize.width > 0, displaySize.height > 0 else {
            return (outputWidth, outputHeight)
        }
        if profile == activeProfile {
            return (outputWidth, outputHeight)
        }

        let dims = Self.scaledDimensions(for: displaySize, maxWidth: profile.maxWidth)
        let newEncoder = try H264Encoder(
            width: dims.width,
            height: dims.height,
            bitrate: profile.bitrate,
            fps: profile.fps,
            maxKeyframeIntervalSeconds: profile.maxKeyframeIntervalSeconds,
            onConfig: onConfig,
            onFrame: onFrame
        )

        let config = Self.makeStreamConfiguration(width: dims.width, height: dims.height, fps: profile.fps, showsCursor: showsCursor)
        try await activeStream.updateConfiguration(config)

        self.activeProfile = profile
        self.outputWidth = dims.width
        self.outputHeight = dims.height
        self.outputFPS = profile.fps

        let oldEncoder = replaceEncoder(newEncoder)
        oldEncoder?.invalidate()
        sampleQueue.async { [weak self] in
            // Drop old-sized buffer so the next encoded frame matches the new resolution cleanly.
            self?.lastPixelBuffer = nil
            self?.lastPTS = .invalid
            self?.lastDuration = .invalid
        }
        return dims
    }

    func setShowsCursor(_ shows: Bool) async {
        guard showsCursor != shows else { return }
        showsCursor = shows
        guard let activeStream = stream, outputWidth > 0, outputHeight > 0 else { return }
        let config = Self.makeStreamConfiguration(width: outputWidth, height: outputHeight, fps: outputFPS, showsCursor: shows)
        try? await activeStream.updateConfiguration(config)
    }

    func requestKeyframe() {
        currentEncoder?.requestKeyframe()
        // If the Mac screen is static, ScreenCaptureKit may not emit a new frame right away.
        // Re-encode the most recent frame so the iPhone shows the desktop instantly.
        sampleQueue.async { [weak self] in
            guard let self, let buffer = self.lastPixelBuffer, let encoder = self.currentEncoder else { return }
            let fpsScale = CMTimeScale(max(1, self.outputFPS))
            let nextPTS: CMTime
            if self.lastPTS.isValid {
                nextPTS = CMTimeAdd(self.lastPTS, CMTime(value: 1, timescale: fpsScale))
            } else {
                nextPTS = CMClockGetTime(CMClockGetHostTimeClock())
            }
            self.lastPTS = nextPTS
            encoder.requestKeyframe()
            encoder.encode(pixelBuffer: buffer, presentationTimeStamp: nextPTS, duration: self.lastDuration)
        }
    }

    func stop() async {
        setAudioEnabled(false)
        let activeStream = stream
        stream = nil
        if let activeStream {
            try? await activeStream.stopCapture()
        }
        sampleQueue.async { [weak self] in
            self?.lastPixelBuffer = nil
            self?.lastPTS = .invalid
            self?.lastDuration = .invalid
        }
        let oldEncoder = replaceEncoder(nil)
        oldEncoder?.invalidate()
    }

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard isAudioEnabled,
              CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }

        let asbd = asbdPtr.pointee
        let channels = Int(asbd.mChannelsPerFrame)
        guard channels == 1 || channels == 2,
              asbd.mFormatID == kAudioFormatLinearPCM else {
            return
        }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard isFloat, asbd.mBitsPerChannel == 32 else {
            return
        }

        let sampleRate = UInt32(max(8000, min(192000, asbd.mSampleRate.rounded())))
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &ablSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr || sizeStatus == kCMSampleBufferError_ArrayTooSmall, ablSize > 0 else {
            return
        }

        let rawABL = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: ablSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let totalSamples = numFrames * channels
        var pcm = Data(count: totalSamples * MemoryLayout<Int16>.size)

        pcm.withUnsafeMutableBytes { outRaw in
            let outSamples = outRaw.bindMemory(to: Int16.self)
            if isNonInterleaved && buffers.count >= channels {
                let left = buffers[0].mData?.assumingMemoryBound(to: Float.self)
                let right = channels == 2 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
                guard let left else { return }
                if channels == 2, let right {
                    for i in 0..<numFrames {
                        outSamples[i * 2] = Self.floatToInt16(left[i])
                        outSamples[i * 2 + 1] = Self.floatToInt16(right[i])
                    }
                } else {
                    for i in 0..<numFrames {
                        outSamples[i] = Self.floatToInt16(left[i])
                    }
                }
            } else if let firstData = buffers.first?.mData?.assumingMemoryBound(to: Float.self) {
                for i in 0..<totalSamples {
                    outSamples[i] = Self.floatToInt16(firstData[i])
                }
            }
        }

        onAudioFrame(sampleRate, UInt8(channels), pcm)
    }

    private static func floatToInt16(_ value: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, value))
        return Int16((clamped * Float(Int16.max)).rounded())
    }
}

extension ScreenStreamer: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard CMSampleBufferDataIsReady(sampleBuffer),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            lastPixelBuffer = pixelBuffer
            lastPTS = pts
            lastDuration = duration
            currentEncoder?.encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts, duration: duration)

        case .audio:
            handleAudioSampleBuffer(sampleBuffer)

        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError("Screen capture stopped: \(error.localizedDescription)")
    }
}
