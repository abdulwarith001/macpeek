import AVFoundation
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
    @State private var macAudioEnabled = false
    @State private var resumeAudioOnActive = false
    @State private var showSettingsSheet = false
    @AppStorage("com.macpeek.audio.muteMacSpeakers") private var muteMacSpeakers = true
    @State private var audioPlayer = MacAudioPlayer()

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
            resumeAudioOnActive = false
            disconnectReleasingAudioIfNeeded(silent: true)
            displayController.reset()
            OrientationLock.apply(.portrait, preferred: .portrait)
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                // Cleanly pause so MacPeekHost drops to 0% CPU while the app is suspended by iOS.
                // Flush the unmute packet inside a brief background task so the Mac resumes playing
                // immediately, and remember whether the iPhone was playing so it hands back on return.
                resumeAudioOnActive = macAudioEnabled
                pausedInBackground = true
                keyboardActive = false
                disconnectReleasingAudioIfNeeded(silent: true, useBackgroundTask: true)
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
                    if resumeAudioOnActive {
                        resumeAudioOnActive = false
                        setMacAudioEnabled(true, showFeedback: false)
                    }
                }
            } else if case .failed(let message, let needsPIN) = newState, needsPIN {
                resumeAudioOnActive = false
                onPINFailure(message)
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            SessionSettingsSheet(
                hostName: target.displayName,
                isConnected: isConnected,
                preferLandscape: preferLandscape,
                trackpadOnRight: $trackpadOnRight,
                showKeyBar: $showKeyBar,
                macAudioEnabled: macAudioEnabled,
                muteMacSpeakers: muteMacSpeakers,
                hasTVOption: onSwitchToTV != nil,
                onSetLandscape: { landscape in
                    setLandscape(landscape)
                },
                onFitScreen: {
                    resetZoomToken += 1
                },
                onHideTopBar: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showToolbar = false
                    }
                },
                onSetMacAudio: { enabled in
                    setMacAudioEnabled(enabled, showFeedback: true)
                },
                onSetMuteMacSpeakers: { mute in
                    muteMacSpeakers = mute
                    if macAudioEnabled {
                        streamClient.sendSetAudioEnabled(enabled: true, muteMacSpeakers: mute)
                        showToast(mute ? "Mac speakers muted" : "Mac speakers unmuted")
                    }
                },
                onSwitchToTV: onSwitchToTV.map { switchAction in
                    {
                        resumeAudioOnActive = false
                        disconnectReleasingAudioIfNeeded(silent: false)
                        switchAction()
                    }
                }
            )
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
                resumeAudioOnActive = false
                disconnectReleasingAudioIfNeeded(silent: false)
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
                toggleMacAudio()
            } label: {
                Image(systemName: macAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                    .font(.subheadline)
                    .frame(width: 34, height: 34)
                    .background(macAudioEnabled ? AnyShapeStyle(.tint.opacity(0.28)) : AnyShapeStyle(.clear), in: Circle())
            }
            .disabled(!isConnected)
            .opacity(isConnected ? 1 : 0.45)
            .accessibilityLabel(macAudioEnabled ? "Mute Mac audio" : "Stream Mac audio")

            Button {
                showSettingsSheet = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.subheadline)
                    .frame(width: 34, height: 34)
            }
            .accessibilityLabel("Session settings")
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
        streamClient.onAudioFrame = { [audioPlayer] sampleRate, channels, pcmData in
            audioPlayer.enqueue(sampleRate: sampleRate, channels: channels, pcmData: pcmData)
        }
        if let endpoint = target.endpoint {
            streamClient.connect(endpoint: endpoint, authMode: target.authMode)
        } else if let host = target.host {
            streamClient.connect(host: host, port: target.port, authMode: target.authMode)
        }
    }

    private func setLandscape(_ landscape: Bool) {
        preferLandscape = landscape
        if landscape {
            OrientationLock.apply(.landscape, preferred: .landscapeRight)
        } else {
            OrientationLock.apply(.portrait, preferred: .portrait)
        }
        resetZoomToken += 1
    }

    private func toggleMacAudio() {
        guard isConnected else { return }
        setMacAudioEnabled(!macAudioEnabled, showFeedback: true)
    }

    private func setMacAudioEnabled(_ enabled: Bool, showFeedback: Bool) {
        if enabled {
            guard isConnected else { return }
            macAudioEnabled = true
            audioPlayer.start()
            streamClient.sendSetAudioEnabled(enabled: true, muteMacSpeakers: muteMacSpeakers)
            if showFeedback {
                showToast(muteMacSpeakers ? "Mac audio on (Mac muted)" : "Mac audio on")
            }
        } else {
            stopMacAudio(notifyHost: true)
            if showFeedback {
                showToast("Mac audio off")
            }
        }
    }

    private func stopMacAudio(notifyHost: Bool) {
        let wasEnabled = macAudioEnabled
        macAudioEnabled = false
        audioPlayer.stop()
        if notifyHost && wasEnabled {
            streamClient.sendSetAudioEnabled(enabled: false, muteMacSpeakers: false)
        }
    }

    private func disconnectReleasingAudioIfNeeded(silent: Bool, useBackgroundTask: Bool = false) {
        let wasEnabled = macAudioEnabled
        macAudioEnabled = false
        audioPlayer.stop()

        guard wasEnabled else {
            streamClient.disconnect(silent: silent)
            return
        }

        if useBackgroundTask {
            var taskID: UIBackgroundTaskIdentifier = .invalid
            let endTask = {
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }
            taskID = UIApplication.shared.beginBackgroundTask(withName: "MacPeekReleaseAudio") {
                endTask()
            }
            streamClient.disconnectAfterDisablingAudio(silent: silent) {
                endTask()
            }
        } else {
            streamClient.disconnectAfterDisablingAudio(silent: silent)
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

/// Low-latency PCM audio player for Mac → iPhone audio streaming.
/// Uses `AVAudioEngine` + `AVAudioPlayerNode` with zero third-party dependencies.
private final class MacAudioPlayer {
    private let queue = DispatchQueue(label: "com.macpeek.audio.player", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var configuredSampleRate: UInt32 = 0
    private var configuredChannels: UInt8 = 0
    private var pendingBuffers = 0
    private let maxPendingBuffers = 8 // ~160 ms cap so audio never drifts behind video

    func start() {
        queue.async { [weak self] in
            self?.activateSession()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.playerNode?.stop()
            self.engine?.stop()
            self.playerNode = nil
            self.engine = nil
            self.configuredSampleRate = 0
            self.configuredChannels = 0
            self.pendingBuffers = 0
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    func enqueue(sampleRate: UInt32, channels: UInt8, pcmData: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.engine == nil || self.configuredSampleRate != sampleRate || self.configuredChannels != channels {
                self.configureEngine(sampleRate: sampleRate, channels: channels)
            }
            guard let player = self.playerNode,
                  let engine = self.engine,
                  engine.isRunning,
                  self.pendingBuffers < self.maxPendingBuffers else {
                return
            }

            let chCount = Int(channels)
            let bytesPerFrame = chCount * MemoryLayout<Int16>.size
            guard bytesPerFrame > 0, pcmData.count % bytesPerFrame == 0 else { return }
            let frameCount = AVAudioFrameCount(pcmData.count / bytesPerFrame)
            guard frameCount > 0,
                  let floatFormat = AVAudioFormat(
                      commonFormat: .pcmFormatFloat32,
                      sampleRate: Double(sampleRate),
                      channels: AVAudioChannelCount(chCount),
                      interleaved: false
                  ),
                  let buffer = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: frameCount),
                  let channelData = buffer.floatChannelData else {
                return
            }

            buffer.frameLength = frameCount
            let invScale: Float = 1.0 / Float(Int16.max)
            pcmData.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                let count = Int(frameCount)
                if chCount == 2 {
                    let left = channelData[0]
                    let right = channelData[1]
                    for i in 0..<count {
                        left[i] = Float(samples[i * 2]) * invScale
                        right[i] = Float(samples[i * 2 + 1]) * invScale
                    }
                } else {
                    let mono = channelData[0]
                    for i in 0..<count {
                        mono[i] = Float(samples[i]) * invScale
                    }
                }
            }

            self.pendingBuffers += 1
            player.scheduleBuffer(buffer) { [weak self] in
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    self.pendingBuffers = max(0, self.pendingBuffers - 1)
                }
            }
            if !player.isPlaying {
                player.play()
            }
        }
    }

    private func activateSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setPreferredIOBufferDuration(0.015)
        try? session.setActive(true)
    }

    private func configureEngine(sampleRate: UInt32, channels: UInt8) {
        playerNode?.stop()
        engine?.stop()
        pendingBuffers = 0

        activateSession()

        let newEngine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        newEngine.attach(node)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            return
        }

        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
        newEngine.prepare()
        do {
            try newEngine.start()
            node.play()
            engine = newEngine
            playerNode = node
            configuredSampleRate = sampleRate
            configuredChannels = channels
        } catch {
            engine = nil
            playerNode = nil
        }
    }
}

private struct SessionSettingsSheet: View {
    let hostName: String
    let isConnected: Bool
    let preferLandscape: Bool
    @Binding var trackpadOnRight: Bool
    @Binding var showKeyBar: Bool
    let macAudioEnabled: Bool
    let muteMacSpeakers: Bool
    let hasTVOption: Bool
    let onSetLandscape: (Bool) -> Void
    let onFitScreen: () -> Void
    let onHideTopBar: () -> Void
    let onSetMacAudio: (Bool) -> Void
    let onSetMuteMacSpeakers: (Bool) -> Void
    let onSwitchToTV: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Display") {
                    Toggle(
                        isOn: Binding(
                            get: { preferLandscape },
                            set: { onSetLandscape($0) }
                        )
                    ) {
                        Label("Landscape Mode", systemImage: "iphone.landscape")
                    }

                    if preferLandscape {
                        Picker(selection: $trackpadOnRight) {
                            Text("Left").tag(false)
                            Text("Right").tag(true)
                        } label: {
                            Label("Trackpad Side", systemImage: "rectangle.lefthalf.inset.filled")
                        }
                        .pickerStyle(.segmented)
                    }

                    Button {
                        onFitScreen()
                        dismiss()
                    } label: {
                        Label("Fit Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                    }

                    Button {
                        dismiss()
                        onHideTopBar()
                    } label: {
                        Label("Hide Top Bar", systemImage: "chevron.up")
                    }
                }

                Section("Audio") {
                    Toggle(
                        isOn: Binding(
                            get: { macAudioEnabled },
                            set: { onSetMacAudio($0) }
                        )
                    ) {
                        Label("Stream Mac Audio", systemImage: macAudioEnabled ? "speaker.wave.2.fill" : "speaker.slash")
                    }
                    .disabled(!isConnected)

                    Toggle(
                        isOn: Binding(
                            get: { muteMacSpeakers },
                            set: { onSetMuteMacSpeakers($0) }
                        )
                    ) {
                        Label("Mute Mac Speakers", systemImage: "speaker.slash.fill")
                    }
                }

                Section("Controls") {
                    Toggle(isOn: $showKeyBar) {
                        Label("Modifier Key Bar", systemImage: "command")
                    }

                    if hasTVOption, let onSwitchToTV {
                        Button {
                            dismiss()
                            onSwitchToTV()
                        } label: {
                            Label("Switch to TV Remote", systemImage: "tv")
                        }
                    }
                }
            }
            .navigationTitle(hostName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }
}
