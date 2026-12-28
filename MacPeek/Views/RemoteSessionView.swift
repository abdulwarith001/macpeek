import SwiftUI
import UIKit

struct RemoteSessionView: View {
    let target: ActiveSessionTarget
    let onPINFailure: (String) -> Void
    let onSwitchToTV: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(SavedMacStore.self) private var savedStore

    @State private var streamClient = StreamClient()
    @State private var displayController = H264DisplayController()
    @State private var cursorController = RemoteCursorController()
    @State private var keyboardActive = false
    @State private var showKeyBar = false
    @State private var showToolbar = true
    @State private var resetZoomToken = 0
    @State private var activeModifiers = ActiveModifiers()
    @State private var statusBanner: String?
    @State private var didMarkConnected = false
    @State private var preferLandscape = false
    @State private var trackpadOnRight = true
    @State private var pausedInBackground = false
    @State private var isMacLocked = false
    @State private var hasSavedUnlockPassword = false
    @State private var isUnlockingMac = false

    init(
        target: ActiveSessionTarget,
        onPINFailure: @escaping (String) -> Void,
        onSwitchToTV: (() -> Void)? = nil
    ) {
        self.target = target
        self.onPINFailure = onPINFailure
        self.onSwitchToTV = onSwitchToTV
    }

    private var isConnected: Bool {
        if case .connected = streamClient.state {
            return true
        }
        return false
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                if showToolbar {
                    topBar
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                GeometryReader { geo in
                    let isWide = geo.size.width > geo.size.height
                    if isConnected {
                        if isWide {
                            HStack(spacing: 0) {
                                if !trackpadOnRight {
                                    trackpadPanel
                                        .frame(width: min(max(geo.size.width * 0.27, 175), 240))
                                    Divider().overlay(Color.white.opacity(0.12))
                                }

                                desktopPane

                                if trackpadOnRight {
                                    Divider().overlay(Color.white.opacity(0.12))
                                    trackpadPanel
                                        .frame(width: min(max(geo.size.width * 0.27, 175), 240))
                                }
                            }
                        } else {
                            VStack(spacing: 0) {
                                desktopPane
                                Divider().overlay(Color.white.opacity(0.12))
                                trackpadPanel
                                    .frame(height: min(max(geo.size.height * 0.34, 210), 290))
                            }
                        }
                    } else {
                        desktopPane
                    }
                }

                if showKeyBar && isConnected {
                    MacKeyBarView(
                        activeModifiers: $activeModifiers,
                        onTapKey: { keysym in
                            let mods = activeModifiers.consume()
                            streamClient.tapKey(keysym: keysym, modifiers: mods)
                        },
                        onShortcut: { keysym, mods in
                            streamClient.tapKey(keysym: keysym, modifiers: mods)
                            activeModifiers.clear()
                        },
                        onPasteClipboard: {
                            pasteFromiOSClipboard()
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }

            KeyboardInputBridge(
                isFirstResponder: $keyboardActive,
                onInsertText: { text in
                    let mods = activeModifiers.consume()
                    streamClient.sendText(text, modifiers: mods)
                },
                onDeleteBackward: {
                    let mods = activeModifiers.consume()
                    streamClient.tapKey(keysym: MacKeysym.backspace, modifiers: mods)
                }
            )
            .frame(width: 1, height: 1)
            .opacity(0.01)

            if !showToolbar {
                VStack {
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showToolbar = true
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(8)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                        .padding(.trailing, 12)
                        .padding(.top, 6)
                    }
                    Spacer()
                }
                .environment(\.colorScheme, .dark)
            }

            if let statusBanner {
                VStack {
                    Text(statusBanner)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.84), in: Capsule())
                        .padding(.top, showToolbar ? 56 : 12)
                    Spacer()
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }

            overlayView
        }
        .statusBarHidden(!showToolbar)
        .onAppear {
            OrientationLock.apply(.portrait, preferred: .portrait)
            hasSavedUnlockPassword = target.savedMacID.map(KeychainStore.hasMacPassword(for:)) ?? false
            startConnection()
        }
        .onDisappear {
            keyboardActive = false
            pausedInBackground = false
            streamClient.disconnect(silent: true)
            displayController.reset()
            OrientationLock.apply(.portrait, preferred: .portrait)
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                // Cleanly pause so MacPeekHost drops to 0% CPU while the app is suspended by iOS.
                pausedInBackground = true
                keyboardActive = false
                streamClient.disconnect(silent: true)
                displayController.reset()
            case .active:
                guard pausedInBackground else { return }
                pausedInBackground = false
                startConnection()
            default:
                break
            }
        }
        .onChange(of: streamClient.state) { _, newState in
            if case .connected(_, let w, let h) = newState {
                if !didMarkConnected {
                    didMarkConnected = true
                    cursorController.setDesktopSize(CGSize(width: w, height: h))
                    if let id = target.savedMacID {
                        savedStore.markConnected(id: id)
                    }
                }
            } else if case .failed(let message, let needsPIN) = newState, needsPIN {
                onPINFailure(message)
            }
        }
    }

    private var desktopPane: some View {
        ZStack {
            H264VideoCanvasView(
                desktopSize: streamClient.desktopSize,
                resetZoomToken: resetZoomToken,
                displayController: displayController,
                onDisplayScroll: { dx, dy in
                    let pt = cursorController.point
                    streamClient.sendPixelScroll(x: Int(pt.x), y: Int(pt.y), dx: dx, dy: dy)
                }
            )

            if keyboardActive {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        keyboardActive = false
                    }
                    .accessibilityLabel("Dismiss keyboard")
            }

            if isConnected && isMacLocked && hasSavedUnlockPassword && !keyboardActive {
                VStack {
                    Spacer()
                    Button {
                        unlockMacWithFaceID()
                    } label: {
                        HStack(spacing: 8) {
                            if isUnlockingMac {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            } else {
                                Image(systemName: "faceid")
                                    .font(.subheadline.weight(.semibold))
                            }
                            Text(isUnlockingMac ? "Unlocking…" : "Unlock with Face ID")
                                .font(.subheadline.weight(.semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1))
                    }
                    .disabled(isUnlockingMac)
                    .environment(\.colorScheme, .dark)
                    .padding(.bottom, 14)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var trackpadPanel: some View {
        TrackpadView(
            desktopSize: streamClient.desktopSize,
            isKeyboardActive: keyboardActive,
            onMoveDelta: { dx, dy in
                let next = cursorController.moveBy(dx: dx, dy: dy)
                streamClient.sendPointerMove(x: Int(next.x), y: Int(next.y))
            },
            onClick: { button in
                let pt = cursorController.point
                streamClient.sendClick(x: Int(pt.x), y: Int(pt.y), button: button, count: 1)
            },
            onButtonChange: { button, down in
                let pt = cursorController.point
                streamClient.sendPointerButton(x: Int(pt.x), y: Int(pt.y), button: button, down: down)
            },
            onPixelScroll: { dx, dy in
                let pt = cursorController.point
                streamClient.sendPixelScroll(x: Int(pt.x), y: Int(pt.y), dx: dx, dy: dy)
            },
            onToggleKeyboard: {
                keyboardActive.toggle()
            }
        )
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                streamClient.disconnect()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 34, height: 34)
            }
            .accessibilityLabel("Disconnect")

            VStack(alignment: .leading, spacing: 1) {
                Text(target.displayName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(sessionSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showKeyBar.toggle()
                }
            } label: {
                Image(systemName: "command")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .background(showKeyBar ? AnyShapeStyle(.tint.opacity(0.28)) : AnyShapeStyle(.clear), in: Circle())
            }
            .accessibilityLabel("Toggle modifier key bar")

            Button {
                preferLandscape.toggle()
                if preferLandscape {
                    OrientationLock.apply(.landscape, preferred: .landscapeRight)
                } else {
                    OrientationLock.apply(.portrait, preferred: .portrait)
                }
                resetZoomToken += 1
            } label: {
                Image(systemName: preferLandscape ? "iphone" : "iphone.landscape")
                    .font(.subheadline)
                    .frame(width: 34, height: 34)
                    .background(preferLandscape ? AnyShapeStyle(.tint.opacity(0.28)) : AnyShapeStyle(.clear), in: Circle())
            }
            .accessibilityLabel(preferLandscape ? "Switch to Portrait" : "Switch to Landscape")

            if let onSwitchToTV {
                Button {
                    streamClient.disconnect()
                    onSwitchToTV()
                } label: {
                    Image(systemName: "tv")
                        .font(.subheadline)
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel("Switch to TV Remote")
            }

            Menu {
                Button {
                    resetZoomToken += 1
                } label: {
                    Label("Fit Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                }

                if preferLandscape {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            trackpadOnRight.toggle()
                        }
                    } label: {
                        Label(
                            trackpadOnRight ? "Move Trackpad to Left" : "Move Trackpad to Right",
                            systemImage: "rectangle.lefthalf.inset.filled.arrow.left"
                        )
                    }
                }

                Button {
                    preferLandscape.toggle()
                    if preferLandscape {
                        OrientationLock.apply(.landscape, preferred: .landscapeRight)
                    } else {
                        OrientationLock.apply(.portrait, preferred: .portrait)
                    }
                    resetZoomToken += 1
                } label: {
                    Label(
                        preferLandscape ? "Switch to Portrait" : "Switch to Landscape",
                        systemImage: "rotate.right"
                    )
                }

                Button {
                    showKeyBar.toggle()
                } label: {
                    Label(showKeyBar ? "Hide Key Bar" : "Show Key Bar", systemImage: "rectangle.bottomhalf.inset.filled")
                }

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showToolbar = false
                    }
                } label: {
                    Label("Hide Top Bar", systemImage: "chevron.up")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.subheadline)
                    .frame(width: 34, height: 34)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial.opacity(0.95))
        .environment(\.colorScheme, .dark)
    }

    private var sessionSubtitle: String {
        switch streamClient.state {
        case .idle, .connecting: return "Connecting…"
        case .authenticating: return "Authenticating…"
        case .initializing: return "Starting stream…"
        case .connected(_, let w, let h): return "\(w)×\(h)"
        case .disconnected: return "Disconnected"
        case .failed: return "Connection error"
        }
    }

    @ViewBuilder
    private var overlayView: some View {
        switch streamClient.state {
        case .connecting, .authenticating, .initializing:
            VStack(spacing: 14) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.2)
                Text(sessionSubtitle)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            .environment(\.colorScheme, .dark)

        case .failed(let message, let needsPIN) where !needsPIN && !pausedInBackground:
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text("Unable to Connect")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)

                HStack(spacing: 12) {
                    Button("Close") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)

                    Button("Retry") {
                        startConnection()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
            .environment(\.colorScheme, .dark)
            .padding()

        default:
            EmptyView()
        }
    }

    private func startConnection() {
        didMarkConnected = false
        isMacLocked = false
        isUnlockingMac = false
        displayController.reset()
        streamClient.onPairedCredential = { [savedMacID = target.savedMacID, shouldSave = target.saveDeviceAfterPairing] credential in
            if shouldSave, let savedMacID {
                try? KeychainStore.saveCredential(credential, for: savedMacID)
            }
        }
        streamClient.onWakeAddresses = { [savedMacID = target.savedMacID, savedStore] addresses in
            guard let savedMacID else { return }
            savedStore.updateWakeAddresses(id: savedMacID, addresses: addresses)
        }
        streamClient.onLockStateChange = { locked in
            withAnimation(.easeInOut(duration: 0.2)) {
                isMacLocked = locked
            }
            if !locked {
                isUnlockingMac = false
            }
        }
        streamClient.onUnlockResult = { ok, message in
            isUnlockingMac = false
            if ok {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showToast(message.isEmpty ? "Mac unlocked" : message)
            } else {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showToast(message.isEmpty ? "Could not unlock Mac" : message)
            }
        }
        streamClient.onVideoConfig = { [displayController] sps, pps in
            displayController.setParameterSets(sps: sps, pps: pps)
        }
        streamClient.onVideoFrame = { [displayController, streamClient] isKeyframe, ptsUS, avcc in
            displayController.enqueueFrame(
                isKeyframe: isKeyframe,
                ptsMicroseconds: ptsUS,
                avccData: avcc,
                onNeedsKeyframe: {
                    streamClient.requestKeyframe()
                }
            )
        }
        if let endpoint = target.endpoint {
            streamClient.connect(endpoint: endpoint, authMode: target.authMode)
        } else if let host = target.host {
            streamClient.connect(host: host, port: target.port, authMode: target.authMode)
        }
    }

    private func pasteFromiOSClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showToast("iPhone clipboard is empty")
            return
        }
        do {
            try streamClient.sendClipboardText(text, pasteAfter: true)
            showToast("Sent clipboard & ⌘V")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func unlockMacWithFaceID() {
        guard let macID = target.savedMacID, !isUnlockingMac else { return }
        isUnlockingMac = true

        Task { @MainActor in
            do {
                var secret = try await KeychainStore.readMacPasswordData(
                    for: macID,
                    reason: "Unlock \(target.displayName)"
                )
                defer {
                    if !secret.isEmpty {
                        secret.resetBytes(in: 0..<secret.count)
                    }
                }
                guard isMacLocked else {
                    isUnlockingMac = false
                    showToast("Mac is already unlocked")
                    return
                }
                try streamClient.sendUnlockPassword(secret)
            } catch KeychainError.authenticationCancelled {
                isUnlockingMac = false
            } catch {
                isUnlockingMac = false
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showToast(error.localizedDescription)
            }
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            statusBanner = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            if statusBanner == message {
                withAnimation(.easeInOut(duration: 0.2)) {
                    statusBanner = nil
                }
            }
        }
    }
}
