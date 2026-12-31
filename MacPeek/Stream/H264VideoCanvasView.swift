import AVFoundation
import CoreMedia
import SwiftUI
import UIKit

/// Tracks remote cursor coordinates outside SwiftUI `@State` so moving the mouse
/// at 60–120 Hz never triggers SwiftUI view body re-renders.
@MainActor
final class RemoteCursorController {
    private(set) var point: CGPoint = .zero
    private(set) var desktopSize: CGSize = .zero
    private var lastLocalMoveTime: CFAbsoluteTime = 0
    var onPointChanged: ((CGPoint) -> Void)?

    func setDesktopSize(_ size: CGSize) {
        let wasZero = desktopSize == .zero
        desktopSize = size
        if wasZero && size.width > 0 && size.height > 0 {
            point = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        } else {
            point = clamp(point)
        }
        onPointChanged?(point)
    }

    func moveTo(_ nextPoint: CGPoint) {
        point = clamp(nextPoint)
        onPointChanged?(point)
    }

    /// Applies a host-reported cursor position only after local touch movement settles,
    /// preventing stale 20 Hz echoes from snapping the overlay backward mid-drag.
    func applyRemoteNormalizedPosition(xNorm: Float, yNorm: Float) {
        guard desktopSize.width > 0, desktopSize.height > 0 else { return }
        if CFAbsoluteTimeGetCurrent() - lastLocalMoveTime < 0.25 {
            return
        }
        let x = CGFloat(max(0, min(1, xNorm))) * desktopSize.width
        let y = CGFloat(max(0, min(1, yNorm))) * desktopSize.height
        point = clamp(CGPoint(x: x, y: y))
        onPointChanged?(point)
    }

    func moveBy(dx: CGFloat, dy: CGFloat) -> CGPoint {
        lastLocalMoveTime = CFAbsoluteTimeGetCurrent()
        point = clamp(CGPoint(x: point.x + dx, y: point.y + dy))
        onPointChanged?(point)
        return point
    }

    private func clamp(_ value: CGPoint) -> CGPoint {
        guard desktopSize.width > 0, desktopSize.height > 0 else { return .zero }
        return CGPoint(
            x: min(max(0, value.x), desktopSize.width - 1),
            y: min(max(0, value.y), desktopSize.height - 1)
        )
    }
}

/// Hardware-accelerated GPU video display controller backed by `AVSampleBufferDisplayLayer`.
@MainActor
final class H264DisplayController {
    private weak var displayView: H264SurfaceView?
    private var formatDescription: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    private var pendingInitialKeyframe: (ptsMicroseconds: UInt64, avccData: Data)?
    private var didEmitFirstFrame = false
    private var readyObserver: NSObjectProtocol?
    var onFirstFrameRendered: (() -> Void)?
    var onDisplayResetNeeded: (() -> Void)?

    deinit {
        if let readyObserver {
            NotificationCenter.default.removeObserver(readyObserver)
        }
    }

    func attach(_ view: H264SurfaceView) {
        let isReplacementSurface = displayView !== view && didEmitFirstFrame
        self.displayView = view
        if isReplacementSurface {
            didEmitFirstFrame = false
            waitingForKeyframe = true
            onDisplayResetNeeded?()
        }
        if let readyObserver {
            NotificationCenter.default.removeObserver(readyObserver)
            self.readyObserver = nil
        }
        if #available(iOS 17.4, *) {
            let layer = view.displayLayer
            if layer.isReadyForDisplay {
                emitFirstFrameIfNeeded()
            } else {
                readyObserver = NotificationCenter.default.addObserver(
                    forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
                    object: layer,
                    queue: .main
                ) { [weak self, weak layer] _ in
                    guard let layer, layer.isReadyForDisplay else { return }
                    Task { @MainActor [weak self] in
                        self?.emitFirstFrameIfNeeded()
                    }
                }
            }
        }
        if let pending = pendingInitialKeyframe, formatDescription != nil {
            pendingInitialKeyframe = nil
            enqueueFrame(
                isKeyframe: true,
                ptsMicroseconds: pending.ptsMicroseconds,
                avccData: pending.avccData,
                onNeedsKeyframe: {}
            )
        }
    }

    private func emitFirstFrameIfNeeded() {
        guard !didEmitFirstFrame else { return }
        didEmitFirstFrame = true
        onFirstFrameRendered?()
    }

    func reset() {
        formatDescription = nil
        waitingForKeyframe = true
        pendingInitialKeyframe = nil
        didEmitFirstFrame = false
        displayView?.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func setParameterSets(sps: Data, pps: Data) {
        let spsBytes = [UInt8](sps)
        let ppsBytes = [UInt8](pps)
        var newFormat: CMVideoFormatDescription?

        let status = spsBytes.withUnsafeBufferPointer { spsBuf in
            ppsBytes.withUnsafeBufferPointer { ppsBuf in
                let ptrs: [UnsafePointer<UInt8>] = [spsBuf.baseAddress!, ppsBuf.baseAddress!]
                let sizes: [Int] = [spsBuf.count, ppsBuf.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: ptrs,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat
                )
            }
        }

        if status == noErr, let newFormat {
            self.formatDescription = newFormat
        }
    }

    func enqueueFrame(isKeyframe: Bool, ptsMicroseconds: UInt64, avccData: Data, onNeedsKeyframe: () -> Void) {
        guard let displayView else {
            if isKeyframe && !avccData.isEmpty {
                pendingInitialKeyframe = (ptsMicroseconds, avccData)
            } else if pendingInitialKeyframe == nil {
                onNeedsKeyframe()
            }
            return
        }
        guard let formatDescription else {
            onNeedsKeyframe()
            return
        }

        if waitingForKeyframe {
            guard isKeyframe else {
                onNeedsKeyframe()
                return
            }
            waitingForKeyframe = false
        }

        let renderer = displayView.displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            waitingForKeyframe = true
            onNeedsKeyframe()
            return
        }

        let byteCount = avccData.count
        guard byteCount > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = avccData.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let pts = CMTime(value: CMTimeValue(ptsMicroseconds), timescale: 1_000_000)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sampleSize = byteCount
        var sampleBuffer: CMSampleBuffer?

        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )

        guard sampleStatus == noErr, let sampleBuffer else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        renderer.enqueue(sampleBuffer)
        if #unavailable(iOS 17.4) {
            emitFirstFrameIfNeeded()
        } else if displayView.displayLayer.isReadyForDisplay {
            emitFirstFrameIfNeeded()
        }
    }
}

struct H264VideoCanvasView: UIViewRepresentable {
    let desktopSize: CGSize
    let resetZoomToken: Int
    let displayController: H264DisplayController
    let onDisplayScroll: (CGFloat, CGFloat) -> Void
    var isTouchMode: Bool = false
    var cursorController: RemoteCursorController? = nil
    var cursorSize: CursorSizeOption = .normal
    var cursorColor: CursorColorOption = .classic
    var cursorHighContrastOutline: Bool = true
    var showCursorOverlay: Bool = false
    var onCursorMoveDelta: ((CGFloat, CGFloat) -> Void)? = nil
    var onCursorClick: ((StreamMouseButton, Int) -> Void)? = nil
    var onCursorButtonChange: ((StreamMouseButton, Bool) -> Void)? = nil
    var cursorPointProvider: (() -> CGPoint)? = nil
    var onThreeFingerSwipeDown: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> H264CanvasContainerView {
        let container = H264CanvasContainerView()
        let scrollView = container.scrollView
        scrollView.backgroundColor = .black
        scrollView.delegate = context.coordinator
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.decelerationRate = .fast
        scrollView.minimumZoomScale = 0.1
        scrollView.maximumZoomScale = 5.0
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.isMultipleTouchEnabled = true
        scrollView.onBoundsChanged = { [weak coordinator = context.coordinator] newSize in
            coordinator?.handleBoundsChanged(newSize)
        }

        let surface = H264SurfaceView()
        surface.isUserInteractionEnabled = true
        scrollView.addSubview(surface)

        displayController.attach(surface)
        context.coordinator.containerView = container
        context.coordinator.scrollView = scrollView
        context.coordinator.surfaceView = surface
        context.coordinator.installGestures(on: scrollView)
        context.coordinator.attachCursorController(cursorController)
        context.coordinator.update(desktopSize: desktopSize, forceFit: true)
        context.coordinator.refreshCursorOverlay()
        return container
    }

    func updateUIView(_ uiView: H264CanvasContainerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncGestureMode(for: uiView.scrollView)
        context.coordinator.attachCursorController(cursorController)
        let needsFit = context.coordinator.lastResetToken != resetZoomToken
        context.coordinator.lastResetToken = resetZoomToken
        context.coordinator.update(desktopSize: desktopSize, forceFit: needsFit)
        context.coordinator.refreshCursorOverlay()
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: H264VideoCanvasView
        weak var containerView: H264CanvasContainerView?
        weak var scrollView: UIScrollView?
        weak var surfaceView: H264SurfaceView?
        weak var attachedCursorController: RemoteCursorController?
        var lastResetToken = 0

        private var lastDesktopSize: CGSize = .zero
        private var lastBoundsSize: CGSize = .zero
        private var displayScrollPan: UIPanGestureRecognizer?
        private var touchCursorPan: UIPanGestureRecognizer?
        private var touchSingleTap: UITapGestureRecognizer?
        private var lastTouchTapAt: CFAbsoluteTime = 0
        private var touchDragLongPress: UILongPressGestureRecognizer?
        private var isTouchDragging = false
        private var touchTwoFingerTap: UITapGestureRecognizer?
        private var touchTwoFingerScroll: UIPanGestureRecognizer?
        private var classicDoubleTapZoom: UITapGestureRecognizer?

        init(parent: H264VideoCanvasView) {
            self.parent = parent
        }

        func installGestures(on scrollView: UIScrollView) {
            let doubleTapZoom = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTapZoom(_:)))
            doubleTapZoom.numberOfTapsRequired = 2
            scrollView.addGestureRecognizer(doubleTapZoom)
            self.classicDoubleTapZoom = doubleTapZoom

            // Classic mode: 1-finger drag right on the display scrolls smoothly when at fit scale.
            let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleDisplayScroll(_:)))
            scrollPan.minimumNumberOfTouches = 1
            scrollPan.maximumNumberOfTouches = 1
            scrollPan.delegate = self
            scrollView.addGestureRecognizer(scrollPan)
            scrollView.panGestureRecognizer.require(toFail: scrollPan)
            self.displayScrollPan = scrollPan

            // Touch (Full-Screen) mode: steer the real Mac cursor anywhere on the display.
            let cursorPan = UIPanGestureRecognizer(target: self, action: #selector(handleTouchCursorPan(_:)))
            cursorPan.minimumNumberOfTouches = 1
            cursorPan.maximumNumberOfTouches = 1
            cursorPan.delegate = self
            scrollView.addGestureRecognizer(cursorPan)
            self.touchCursorPan = cursorPan

            let twoFingerScroll = UIPanGestureRecognizer(target: self, action: #selector(handleTouchTwoFingerScroll(_:)))
            twoFingerScroll.minimumNumberOfTouches = 2
            twoFingerScroll.maximumNumberOfTouches = 2
            twoFingerScroll.delegate = self
            scrollView.addGestureRecognizer(twoFingerScroll)
            self.touchTwoFingerScroll = twoFingerScroll

            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleTouchSingleTap(_:)))
            singleTap.numberOfTapsRequired = 1
            singleTap.numberOfTouchesRequired = 1
            singleTap.delegate = self

            let dragLongPress = UILongPressGestureRecognizer(target: self, action: #selector(handleTouchDragLongPress(_:)))
            dragLongPress.minimumPressDuration = 0.35
            dragLongPress.numberOfTouchesRequired = 1
            dragLongPress.allowableMovement = 12
            dragLongPress.delegate = self

            let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTouchTwoFingerTap(_:)))
            twoFingerTap.numberOfTapsRequired = 1
            twoFingerTap.numberOfTouchesRequired = 2
            twoFingerTap.delegate = self

            scrollView.addGestureRecognizer(singleTap)
            scrollView.addGestureRecognizer(dragLongPress)
            scrollView.addGestureRecognizer(twoFingerTap)
            self.touchSingleTap = singleTap
            self.touchDragLongPress = dragLongPress
            self.touchTwoFingerTap = twoFingerTap

            // Strictly 3-finger swipe down on the live Mac display only (never trackpad or controls).
            let threeFingerSwipe = StrictThreeFingerSwipeDownGesture(target: self, action: #selector(handleThreeFingerSwipeDown(_:)))
            threeFingerSwipe.delegate = self
            scrollView.addGestureRecognizer(threeFingerSwipe)

            syncGestureMode(for: scrollView)
        }

        func syncGestureMode(for scrollView: UIScrollView) {
            let touch = parent.isTouchMode
            classicDoubleTapZoom?.isEnabled = !touch
            displayScrollPan?.isEnabled = !touch
            scrollView.panGestureRecognizer.isEnabled = !touch

            touchCursorPan?.isEnabled = touch
            touchSingleTap?.isEnabled = touch
            touchDragLongPress?.isEnabled = touch
            touchTwoFingerTap?.isEnabled = touch
            if !touch && isTouchDragging {
                isTouchDragging = false
                parent.onCursorButtonChange?(.left, false)
            }
            touchTwoFingerScroll?.isEnabled = touch
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer is StrictThreeFingerSwipeDownGesture || otherGestureRecognizer is StrictThreeFingerSwipeDownGesture {
                return true
            }
            // Allow 2-finger pinch zoom simultaneously with 2-finger scroll in Touch Mode.
            if parent.isTouchMode,
               (gestureRecognizer === touchTwoFingerScroll && otherGestureRecognizer is UIPinchGestureRecognizer)
                || (otherGestureRecognizer === touchTwoFingerScroll && gestureRecognizer is UIPinchGestureRecognizer) {
                return true
            }
            // Allow 1-finger press-and-hold drag simultaneously with cursor panning in Touch Mode.
            if parent.isTouchMode,
               (gestureRecognizer === touchDragLongPress && otherGestureRecognizer === touchCursorPan)
                || (otherGestureRecognizer === touchCursorPan && gestureRecognizer === touchDragLongPress) {
                return true
            }
            return false
        }

        @objc private func handleTouchCursorPan(_ gesture: UIPanGestureRecognizer) {
            guard parent.isTouchMode, let view = gesture.view, gesture.state == .changed else { return }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)

            let referenceWidth: CGFloat = 290
            let baseScale = max(1.0, parent.desktopSize.width / referenceWidth)
            let speed = hypot(delta.x, delta.y)
            let accel = min(2.4, 0.8 + speed * 0.05)
            let dx = delta.x * baseScale * accel * 0.62
            let dy = delta.y * baseScale * accel * 0.62
            parent.onCursorMoveDelta?(dx, dy)
            keepCursorVisibleIfZoomed()
        }

        @objc private func handleTouchSingleTap(_ gesture: UITapGestureRecognizer) {
            guard parent.isTouchMode, gesture.state == .ended else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let clickCount = (now - lastTouchTapAt <= 0.35) ? 2 : 1
            lastTouchTapAt = (clickCount == 2) ? 0 : now
            UIImpactFeedbackGenerator(style: clickCount == 2 ? .medium : .light).impactOccurred()
            parent.onCursorClick?(.left, clickCount)
        }

        @objc private func handleTouchDragLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard parent.isTouchMode else { return }
            switch gesture.state {
            case .began:
                isTouchDragging = true
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                parent.onCursorButtonChange?(.left, true)
            case .ended, .cancelled, .failed:
                if isTouchDragging {
                    isTouchDragging = false
                    UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
                    parent.onCursorButtonChange?(.left, false)
                }
            default:
                break
            }
        }

        @objc private func handleTouchTwoFingerTap(_ gesture: UITapGestureRecognizer) {
            guard parent.isTouchMode, gesture.state == .ended else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            parent.onCursorClick?(.right, 1)
        }

        @objc private func handleTouchTwoFingerScroll(_ gesture: UIPanGestureRecognizer) {
            guard parent.isTouchMode, let view = gesture.view, gesture.state == .changed else { return }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            let speed = hypot(delta.x, delta.y)
            let scrollGain = min(7.0, 2.6 + speed * 0.22)
            parent.onDisplayScroll(delta.x * scrollGain, delta.y * scrollGain)
        }

        /// When zoomed in during Touch Mode, gently pan the scroll view so the cursor stays visible.
        private func keepCursorVisibleIfZoomed() {
            guard let scrollView,
                  let cursorPt = parent.cursorPointProvider?(),
                  parent.desktopSize.width > 0, parent.desktopSize.height > 0,
                  scrollView.zoomScale > scrollView.minimumZoomScale * 1.1 else {
                return
            }
            let scale = scrollView.zoomScale
            let targetX = cursorPt.x * scale
            let targetY = cursorPt.y * scale
            let margin: CGFloat = 56
            let visible = CGRect(origin: scrollView.contentOffset, size: scrollView.bounds.size)
            var nextOffset = scrollView.contentOffset

            if targetX < visible.minX + margin {
                nextOffset.x = targetX - margin
            } else if targetX > visible.maxX - margin {
                nextOffset.x = targetX - visible.width + margin
            }
            if targetY < visible.minY + margin {
                nextOffset.y = targetY - margin
            } else if targetY > visible.maxY - margin {
                nextOffset.y = targetY - visible.height + margin
            }

            let minX = -scrollView.contentInset.left
            let maxX = max(minX, scrollView.contentSize.width - visible.width + scrollView.contentInset.right)
            let minY = -scrollView.contentInset.top
            let maxY = max(minY, scrollView.contentSize.height - visible.height + scrollView.contentInset.bottom)
            nextOffset.x = min(max(minX, nextOffset.x), maxX)
            nextOffset.y = min(max(minY, nextOffset.y), maxY)

            if abs(nextOffset.x - scrollView.contentOffset.x) > 0.5
                || abs(nextOffset.y - scrollView.contentOffset.y) > 0.5 {
                scrollView.setContentOffset(nextOffset, animated: false)
            }
        }

        @objc private func handleThreeFingerSwipeDown(_ gesture: StrictThreeFingerSwipeDownGesture) {
            guard gesture.state == .recognized else { return }
            parent.onThreeFingerSwipeDown?()
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === displayScrollPan, let scrollView {
                return scrollView.zoomScale <= scrollView.minimumZoomScale * 1.05
            }
            return true
        }

        @objc private func handleDisplayScroll(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view, gesture.state == .changed else { return }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            let speed = hypot(delta.x, delta.y)
            let scrollGain = min(7.0, 2.6 + speed * 0.22)
            parent.onDisplayScroll(delta.x * scrollGain, delta.y * scrollGain)
        }

        func update(desktopSize: CGSize, forceFit: Bool) {
            guard let scrollView, let surfaceView else { return }
            let currentBounds = scrollView.bounds.size
            let boundsChanged = currentBounds != lastBoundsSize && currentBounds.width > 0 && currentBounds.height > 0
            let sizeChanged = desktopSize != lastDesktopSize && desktopSize.width > 0 && desktopSize.height > 0

            if sizeChanged {
                lastDesktopSize = desktopSize
                lastBoundsSize = currentBounds
                // Reset zoom and transform before updating bounds/frame so UIScrollView
                // never divides the new frame by the previous zoomScale.
                if scrollView.zoomScale != 1.0 || scrollView.minimumZoomScale > 1.0 {
                    scrollView.minimumZoomScale = 1.0
                    scrollView.maximumZoomScale = max(scrollView.maximumZoomScale, 1.0)
                    scrollView.setZoomScale(1.0, animated: false)
                }
                surfaceView.transform = .identity
                surfaceView.bounds = CGRect(origin: .zero, size: desktopSize)
                surfaceView.frame = CGRect(origin: .zero, size: desktopSize)
                scrollView.contentSize = desktopSize
                fitToBounds(scrollView: scrollView, desktopSize: desktopSize)
            } else if (forceFit || boundsChanged) && desktopSize.width > 0 && desktopSize.height > 0 {
                lastBoundsSize = currentBounds
                fitToBounds(scrollView: scrollView, desktopSize: desktopSize)
            }

            centerContent(in: scrollView)
        }

        func handleBoundsChanged(_ newSize: CGSize) {
            guard let scrollView,
                  newSize.width > 0, newSize.height > 0,
                  parent.desktopSize.width > 0, parent.desktopSize.height > 0 else {
                return
            }

            let wasAtFit = scrollView.zoomScale <= scrollView.minimumZoomScale * 1.08
            let grew = newSize.height > lastBoundsSize.height + 1 || newSize.width > lastBoundsSize.width + 1
            lastBoundsSize = newSize

            if wasAtFit || grew {
                fitToBounds(scrollView: scrollView, desktopSize: parent.desktopSize)
            } else {
                // Keep zoomed content properly bounded and centered while keyboard opens/closes.
                let minScale = min(newSize.width / parent.desktopSize.width, newSize.height / parent.desktopSize.height)
                scrollView.minimumZoomScale = minScale
                if scrollView.zoomScale < minScale {
                    scrollView.zoomScale = minScale
                }
                centerContent(in: scrollView)
            }
        }

        private func fitToBounds(scrollView: UIScrollView, desktopSize: CGSize) {
            let bounds = scrollView.bounds.size
            guard bounds.width > 0, bounds.height > 0, desktopSize.width > 0, desktopSize.height > 0 else { return }
            let minScale = min(bounds.width / desktopSize.width, bounds.height / desktopSize.height)
            scrollView.minimumZoomScale = minScale
            scrollView.maximumZoomScale = max(minScale * 6.0, 2.5)
            scrollView.zoomScale = minScale
            centerContent(in: scrollView)
            scrollView.contentOffset = CGPoint(x: -scrollView.contentInset.left, y: -scrollView.contentInset.top)
        }

        private func centerContent(in scrollView: UIScrollView) {
            guard let surfaceView else { return }
            let offsetX = max(0, (scrollView.bounds.width - surfaceView.frame.width) * 0.5)
            let offsetY = max(0, (scrollView.bounds.height - surfaceView.frame.height) * 0.5)
            scrollView.contentInset = UIEdgeInsets(top: offsetY, left: offsetX, bottom: offsetY, right: offsetX)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            surfaceView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerContent(in: scrollView)
            refreshCursorPositionOnly()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            refreshCursorPositionOnly()
        }

        func attachCursorController(_ controller: RemoteCursorController?) {
            guard attachedCursorController !== controller else { return }
            attachedCursorController?.onPointChanged = nil
            attachedCursorController = controller
            controller?.onPointChanged = { [weak self] _ in
                self?.refreshCursorPositionOnly()
            }
        }

        func refreshCursorOverlay() {
            guard let containerView else { return }
            let shouldShow = parent.showCursorOverlay && parent.cursorSize.usesOverlay && parent.desktopSize.width > 0
            containerView.configureCursor(
                visible: shouldShow,
                size: parent.cursorSize,
                color: parent.cursorColor,
                highContrastOutline: parent.cursorHighContrastOutline
            )
            refreshCursorPositionOnly()
        }

        private func refreshCursorPositionOnly() {
            guard let containerView,
                  let scrollView,
                  let surfaceView,
                  parent.showCursorOverlay,
                  parent.cursorSize.usesOverlay,
                  parent.desktopSize.width > 0 else {
                containerView?.setCursorHidden(true)
                return
            }
            let pt = parent.cursorPointProvider?() ?? attachedCursorController?.point ?? .zero
            let screenPt = containerView.convert(pt, from: surfaceView)
            let visible = scrollView.frame.insetBy(dx: -40, dy: -40).contains(screenPt)
            containerView.setCursorHidden(!visible)
            if visible {
                containerView.setCursorPosition(screenPt)
            }
        }

        @objc private func handleDoubleTapZoom(_ gesture: UITapGestureRecognizer) {
            guard let scrollView, let surfaceView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale * 1.15 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                let targetScale = min(scrollView.maximumZoomScale, scrollView.minimumZoomScale * 2.4)
                let point = gesture.location(in: surfaceView)
                let w = scrollView.bounds.width / targetScale
                let h = scrollView.bounds.height / targetScale
                scrollView.zoom(to: CGRect(x: point.x - w * 0.5, y: point.y - h * 0.5, width: w, height: h), animated: true)
            }
        }
    }
}

/// Strictly matches **exactly 3 fingers** swiping down on the display view.
/// Immediately fails if a 4th finger touches down, and never fires for 1 or 2 fingers.
private final class StrictThreeFingerSwipeDownGesture: UIGestureRecognizer {
    private var trackedTouches: Set<UITouch> = []
    private var startPoints: [ObjectIdentifier: CGPoint] = [:]
    private var sawExtraTouch = false
    private let minimumDistance: CGFloat = 70

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func reset() {
        super.reset()
        trackedTouches.removeAll()
        startPoints.removeAll()
        sawExtraTouch = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        for touch in touches {
            trackedTouches.insert(touch)
            startPoints[ObjectIdentifier(touch)] = touch.location(in: view)
        }
        let activeCount = event.allTouches?.filter {
            $0.phase != .ended && $0.phase != .cancelled
        }.count ?? trackedTouches.count

        if activeCount > 3 || trackedTouches.count > 3 {
            sawExtraTouch = true
            state = .failed
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard !sawExtraTouch, state == .possible else { return }

        let activeCount = event.allTouches?.filter {
            $0.phase != .ended && $0.phase != .cancelled
        }.count ?? trackedTouches.count

        if activeCount > 3 {
            sawExtraTouch = true
            state = .failed
            return
        }
        guard activeCount == 3, trackedTouches.count == 3 else { return }

        var totalDX: CGFloat = 0
        var totalDY: CGFloat = 0
        var count: CGFloat = 0
        for touch in trackedTouches {
            guard let start = startPoints[ObjectIdentifier(touch)] else { continue }
            let now = touch.location(in: view)
            totalDX += now.x - start.x
            totalDY += now.y - start.y
            count += 1
        }
        guard count == 3 else { return }

        let avgDX = totalDX / 3
        let avgDY = totalDY / 3
        if avgDY >= minimumDistance && avgDY > abs(avgDX) * 1.4 {
            state = .recognized
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        for touch in touches {
            trackedTouches.remove(touch)
            startPoints.removeValue(forKey: ObjectIdentifier(touch))
        }
        if state == .possible && trackedTouches.isEmpty {
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        state = .failed
    }
}

final class AutoFitScrollView: UIScrollView {
    var onBoundsChanged: ((CGSize) -> Void)?
    private var previousBoundsSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        let current = bounds.size
        if abs(current.width - previousBoundsSize.width) > 0.5 || abs(current.height - previousBoundsSize.height) > 0.5 {
            previousBoundsSize = current
            onBoundsChanged?(current)
        }
    }
}

final class H264CanvasContainerView: UIView {
    let scrollView = AutoFitScrollView()
    private let cursorLayer = CAShapeLayer()
    private var lastCursorStyleKey: String = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(scrollView)

        cursorLayer.isHidden = true
        cursorLayer.anchorPoint = .zero
        cursorLayer.contentsScale = UIScreen.main.scale
        cursorLayer.shouldRasterize = false
        cursorLayer.lineJoin = .round
        cursorLayer.lineCap = .round
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOffset = CGSize(width: 0, height: 1.5)
        cursorLayer.shadowRadius = 2.5
        cursorLayer.shadowOpacity = 0.55
        layer.addSublayer(cursorLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
    }

    func configureCursor(
        visible: Bool,
        size: CursorSizeOption,
        color: CursorColorOption,
        highContrastOutline: Bool
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard visible else {
            cursorLayer.isHidden = true
            return
        }
        let styleKey = "\(size.rawValue)-\(color.rawValue)-\(highContrastOutline)"
        if styleKey != lastCursorStyleKey {
            lastCursorStyleKey = styleKey
            let s = CGFloat(size.scale)
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 0, y: 0))
            path.addLine(to: CGPoint(x: 0, y: 19.5 * s))
            path.addLine(to: CGPoint(x: 4.8 * s, y: 15.0 * s))
            path.addLine(to: CGPoint(x: 8.1 * s, y: 22.4 * s))
            path.addLine(to: CGPoint(x: 11.2 * s, y: 21.0 * s))
            path.addLine(to: CGPoint(x: 7.9 * s, y: 13.7 * s))
            path.addLine(to: CGPoint(x: 14.0 * s, y: 13.7 * s))
            path.close()
            cursorLayer.path = path.cgPath

            let palette = Self.colors(for: color)
            cursorLayer.fillColor = palette.fill.cgColor
            cursorLayer.strokeColor = palette.stroke.cgColor
            cursorLayer.lineWidth = highContrastOutline ? max(2.2, 1.8 * s) : max(1.2, 0.9 * s)
        }
        cursorLayer.isHidden = false
    }

    func setCursorHidden(_ hidden: Bool) {
        guard cursorLayer.isHidden != hidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.isHidden = hidden
        CATransaction.commit()
    }

    func setCursorPosition(_ point: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.position = point
        CATransaction.commit()
    }

    static func colors(for option: CursorColorOption) -> (fill: UIColor, stroke: UIColor) {
        switch option {
        case .classic: return (.black, .white)
        case .white: return (.white, .black)
        case .yellow: return (UIColor(red: 1.0, green: 0.90, blue: 0.0, alpha: 1.0), .black)
        case .cyan: return (UIColor(red: 0.0, green: 0.90, blue: 1.0, alpha: 1.0), .black)
        case .violet: return (UIColor(red: 0.49, green: 0.36, blue: 1.0, alpha: 1.0), .white)
        }
    }
}

final class H264SurfaceView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
