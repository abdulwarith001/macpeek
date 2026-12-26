import CoreGraphics
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Captures the main macOS display with `ScreenCaptureKit` at 60 fps and pipes
/// native NV12 frames straight into `H264Encoder` (zero RGB conversion).
final class ScreenStreamer: NSObject, @unchecked Sendable {
    private let sampleQueue = DispatchQueue(label: "com.macpeek.host.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var encoder: H264Encoder?
    private(set) var outputWidth: Int = 0
    private(set) var outputHeight: Int = 0

    private let onConfig: @Sendable (Data, Data) -> Void
    private let onFrame: @Sendable (Bool, UInt64, Data) -> Void
    private let onError: @Sendable (String) -> Void

    init(
        onConfig: @escaping @Sendable (Data, Data) -> Void,
        onFrame: @escaping @Sendable (Bool, UInt64, Data) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        self.onConfig = onConfig
        self.onFrame = onFrame
        self.onError = onError
    }

    func start(maxWidth: Int = 1920) async throws -> (width: Int, height: Int) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw NSError(
                domain: "MacPeekHost.ScreenStreamer",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "No active display found to capture."]
            )
        }

        // Preserve aspect ratio while capping width for crisp, low-latency Wi-Fi streaming.
        let srcW = Double(display.width)
        let srcH = Double(display.height)
        let scale = min(1.0, Double(maxWidth) / max(1.0, srcW))
        let targetW = max(2, Int((srcW * scale).rounded()) & ~1)
        let targetH = max(2, Int((srcH * scale).rounded()) & ~1)
        self.outputWidth = targetW
        self.outputHeight = targetH

        let encoder = try H264Encoder(
            width: targetW,
            height: targetH,
            bitrate: 12_000_000,
            fps: 60,
            onConfig: onConfig,
            onFrame: onFrame
        )
        self.encoder = encoder

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = targetW
        config.height = targetH
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 3
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.capturesAudio = false

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await scStream.startCapture()
        self.stream = scStream

        return (targetW, targetH)
    }

    func requestKeyframe() {
        encoder?.requestKeyframe()
    }

    func stop() async {
        let activeStream = stream
        stream = nil
        if let activeStream {
            try? await activeStream.stopCapture()
        }
        encoder?.invalidate()
        encoder = nil
    }
}

extension ScreenStreamer: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferDataIsReady(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        encoder?.encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts, duration: duration)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError("Screen capture stopped: \(error.localizedDescription)")
    }
}
