import SwiftUI
import UIKit

/// Dedicated MacBook-style glass trackpad panel with velocity-scaled cursor movement
/// and smooth pixel-by-pixel two-finger scrolling.
struct TrackpadView: View {
    let desktopSize: CGSize
    let isKeyboardActive: Bool
    let onMoveDelta: (CGFloat, CGFloat) -> Void
    let onClick: (StreamMouseButton) -> Void
    let onButtonChange: (StreamMouseButton, Bool) -> Void
    let onPixelScroll: (CGFloat, CGFloat) -> Void
    let onToggleKeyboard: () -> Void

    @State private var isDragging = false

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.white.opacity(isDragging ? 0.14 : 0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(
                                    isDragging ? Color.accentColor.opacity(0.9) : Color.white.opacity(0.18),
                                    lineWidth: isDragging ? 2 : 1
                                )
                        )

                    VStack(spacing: 4) {
                        Image(systemName: isDragging ? "hand.draw.fill" : "hand.point.up.left")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.white.opacity(isDragging ? 0.85 : 0.25))
                        Text(isDragging ? "Dragging" : "Trackpad")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(isDragging ? 0.9 : 0.28))
                        Text("2-finger scroll & right-click")
                            .font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.18))
                            .multilineTextAlignment(.center)
                    }
                    .allowsHitTesting(false)

                    TrackpadSurfaceRepresentable(
                        desktopSize: desktopSize,
                        padSize: geo.size,
                        onMoveDelta: onMoveDelta,
                        onClick: onClick,
                        onButtonChange: onButtonChange,
                        onPixelScroll: onPixelScroll,
                        onDragStateChanged: { dragging in
                            isDragging = dragging
                        }
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }

            HStack(spacing: 8) {
                TrackpadButton(
                    title: "Left",
                    onTap: {
                        onClick(.left)
                    },
                    onHoldChange: { holding in
                        isDragging = holding
                        onButtonChange(.left, holding)
                    }
                )
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onToggleKeyboard()
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(isKeyboardActive ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.1))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                            )
                        Image(systemName: isKeyboardActive ? "keyboard.chevron.compact.down" : "keyboard")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(isKeyboardActive ? 1.0 : 0.85))
                    }
                }
                .buttonStyle(.plain)
                .frame(width: 48)
                .accessibilityLabel(isKeyboardActive ? "Hide keyboard" : "Show keyboard")
                TrackpadButton(
                    title: "Right",
                    onTap: {
                        onClick(.right)
                    },
                    onHoldChange: nil
                )
            }
            .frame(height: 38)
        }
        .padding(8)
        .background(.black.opacity(0.92))
    }
}

private struct TrackpadButton: View {
    let title: String
    let onTap: () -> Void
    let onHoldChange: ((Bool) -> Void)?

    @State private var isPressed = false
    @State private var isHolding = false
    @State private var holdTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isPressed || isHolding ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.1))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
            Text(isHolding ? "Drag" : title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(isPressed || isHolding ? 1.0 : 0.85))
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !isPressed else { return }
                    isPressed = true
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if let onHoldChange {
                        holdTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            guard !Task.isCancelled, isPressed else { return }
                            isHolding = true
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onHoldChange(true)
                        }
                    }
                }
                .onEnded { _ in
                    holdTask?.cancel()
                    holdTask = nil
                    isPressed = false
                    if isHolding {
                        isHolding = false
                        onHoldChange?(false)
                    } else {
                        onTap()
                    }
                }
        )
    }
}

private struct TrackpadSurfaceRepresentable: UIViewRepresentable {
    let desktopSize: CGSize
    let padSize: CGSize
    let onMoveDelta: (CGFloat, CGFloat) -> Void
    let onClick: (StreamMouseButton) -> Void
    let onButtonChange: (StreamMouseButton, Bool) -> Void
    let onPixelScroll: (CGFloat, CGFloat) -> Void
    let onDragStateChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true
        context.coordinator.installGestures(on: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: TrackpadSurfaceRepresentable
        private var isLongPressDragging = false

        init(parent: TrackpadSurfaceRepresentable) {
            self.parent = parent
        }

        func installGestures(on view: UIView) {
            let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
            singleTap.numberOfTouchesRequired = 1
            singleTap.numberOfTapsRequired = 1
            view.addGestureRecognizer(singleTap)

            let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
            twoFingerTap.numberOfTouchesRequired = 2
            twoFingerTap.numberOfTapsRequired = 1
            view.addGestureRecognizer(twoFingerTap)

            let movePan = UIPanGestureRecognizer(target: self, action: #selector(handleMovePan(_:)))
            movePan.minimumNumberOfTouches = 1
            movePan.maximumNumberOfTouches = 1
            movePan.delegate = self
            view.addGestureRecognizer(movePan)

            let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleScrollPan(_:)))
            scrollPan.minimumNumberOfTouches = 2
            scrollPan.maximumNumberOfTouches = 2
            scrollPan.delegate = self
            view.addGestureRecognizer(scrollPan)

            let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            longPress.minimumPressDuration = 0.35
            longPress.numberOfTouchesRequired = 1
            longPress.allowableMovement = 12
            longPress.delegate = self
            view.addGestureRecognizer(longPress)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            if gestureRecognizer is UILongPressGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer {
                return true
            }
            if gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UILongPressGestureRecognizer {
                return true
            }
            return false
        }

        @objc private func handleSingleTap() {
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.45)
            parent.onClick(.left)
        }

        @objc private func handleTwoFingerTap() {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.65)
            parent.onClick(.right)
        }

        @objc private func handleMovePan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view, gesture.state == .changed else { return }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)

            let desktopWidth = max(parent.desktopSize.width, 1280)
            // Balanced reference width and gain so portrait and landscape feel controlled yet responsive.
            let effectivePadWidth = min(max(parent.padSize.width, 140), 260)
            let baseScale = (desktopWidth / effectivePadWidth) * 0.72

            let speed = hypot(delta.x, delta.y)
            let accel = min(1.55, max(0.4, 0.4 + speed * 0.065))
            let totalGain = baseScale * accel

            parent.onMoveDelta(delta.x * totalGain, delta.y * totalGain)
        }

        @objc private func handleScrollPan(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view, gesture.state == .changed else { return }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            let speed = hypot(delta.x, delta.y)
            let scrollGain = min(7.0, 2.6 + speed * 0.22)
            parent.onPixelScroll(delta.x * scrollGain, delta.y * scrollGain)
        }

        @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                isLongPressDragging = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                parent.onButtonChange(.left, true)
                parent.onDragStateChanged(true)
            case .ended, .cancelled, .failed:
                if isLongPressDragging {
                    isLongPressDragging = false
                    parent.onButtonChange(.left, false)
                    parent.onDragStateChanged(false)
                }
            default:
                break
            }
        }
    }
}
