import AVFoundation
import Photos
import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum SessionOrientationMode: String, CaseIterable, Identifiable {
    case auto
    case portrait
    case landscape

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .portrait: return "Portrait"
        case .landscape: return "Landscape"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return "Rotates automatically with your phone."
        case .portrait: return "Stays locked upright."
        case .landscape: return "Stays locked sideways."
        }
    }

    var icon: String {
        switch self {
        case .auto: return "rotate.right"
        case .portrait: return "iphone"
        case .landscape: return "iphone.landscape"
        }
    }
}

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
    @State private var hasRenderedFirstFrame = false
    @State private var isCurrentlyLandscape = false
    @AppStorage("com.macpeek.display.orientationMode") private var orientationModeRaw = SessionOrientationMode.auto.rawValue
    @AppStorage("com.macpeek.display.streamQuality") private var streamQualityRaw = Int(StreamQualityMode.auto.rawValue)
    @AppStorage("com.macpeek.display.cursorSize") private var cursorSizeRaw = CursorSizeOption.normal.rawValue
    @AppStorage("com.macpeek.display.cursorColor") private var cursorColorRaw = CursorColorOption.classic.rawValue
    @AppStorage("com.macpeek.display.cursorHighContrast") private var cursorHighContrastOutline = true
    @AppStorage("com.macpeek.display.cursorSpeed") private var cursorSpeed = 1.0
    @AppStorage("com.macpeek.controls.naturalScroll") private var naturalScroll = true
    @AppStorage("com.macpeek.display.touchMode") private var touchMode = false
    @State private var autoHidToolbarForTouchLandscape = false
    @State private var trackpadOnRight = true
    @State private var pausedInBackground = false
    @State private var isMacLocked = false
    @State private var hasSavedUnlockPassword = false
    @State private var isUnlockingMac = false
    @State private var macAudioEnabled = false
    @State private var resumeAudioOnActive = false
    @State private var showSettingsSheet = false
    @State private var showAppsSheet = false
    @State private var showQuickControlsOverlay = false
    @State private var activeQuickSheet: QuickToolSheet?
    @State private var showShutterFlash = false
    @AppStorage("com.macpeek.audio.muteMacSpeakers") private var muteMacSpeakers = true
    @AppStorage("com.macpeek.transfer.destinationPath") private var sendDestinationPath = "Downloads"
    @State private var transferProgress: (label: String, name: String, progress: Double)?
    @State private var isSendingFile = false
    @State private var activeTransferTask: Task<Void, Never>?
    @State private var sharedFileItem: SharedFileItem?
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

    private var orientationMode: SessionOrientationMode {
        SessionOrientationMode(rawValue: orientationModeRaw) ?? .auto
    }

    private var streamQuality: StreamQualityMode {
        UInt8(exactly: streamQualityRaw).flatMap(StreamQualityMode.init(rawValue:)) ?? .auto
    }

    private var cursorSize: CursorSizeOption {
        CursorSizeOption(rawValue: cursorSizeRaw) ?? .normal
    }

    private var cursorColor: CursorColorOption {
        CursorColorOption(rawValue: cursorColorRaw) ?? .classic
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
                    let showTrackpad = isConnected && !touchMode
                    let totalW = geo.size.width
                    let totalH = geo.size.height
                    let dividerSize: CGFloat = 1
                    let padW = min(max(totalW * 0.27, 175), 240)
                    let padH = min(max(totalH * 0.34, 210), 290)
                    let deskW = showTrackpad && isWide ? max(0, totalW - padW - dividerSize) : totalW
                    let deskH = showTrackpad && !isWide ? max(0, totalH - padH - dividerSize) : totalH
                    let deskX: CGFloat = (showTrackpad && isWide && !trackpadOnRight) ? (padW + dividerSize) : 0
                    let padX: CGFloat = isWide ? (trackpadOnRight ? (deskW + dividerSize) : 0) : 0
                    let padY: CGFloat = isWide ? 0 : (deskH + dividerSize)
                    let divX: CGFloat = isWide ? (trackpadOnRight ? deskW : padW) : 0
                    let divY: CGFloat = isWide ? 0 : deskH

                    ZStack(alignment: .topLeading) {
                        desktopPane
                            .frame(width: deskW, height: deskH)
                            .offset(x: deskX, y: 0)

                        if showTrackpad {
                            Rectangle()
                                .fill(Color.white.opacity(0.12))
                                .frame(
                                    width: isWide ? dividerSize : totalW,
                                    height: isWide ? totalH : dividerSize
                                )
                                .offset(x: divX, y: divY)

                            trackpadPanel
                                .frame(
                                    width: isWide ? padW : totalW,
                                    height: isWide ? totalH : padH
                                )
                                .offset(x: padX, y: padY)
                        }
                    }
                    .frame(width: totalW, height: totalH, alignment: .topLeading)
                    .onAppear {
                        isCurrentlyLandscape = isWide
                        syncToolbarForTouchLandscape(isWide: isWide, isTouch: touchMode)
                    }
                    .onChange(of: isWide) { _, newWide in
                        isCurrentlyLandscape = newWide
                        syncToolbarForTouchLandscape(isWide: newWide, isTouch: touchMode)
                        resetZoomToken += 1
                    }
                    .onChange(of: touchMode) { _, newTouch in
                        syncToolbarForTouchLandscape(isWide: isCurrentlyLandscape, isTouch: newTouch)
                        resetZoomToken += 1
                    }
                }
                .ignoresSafeArea(edges: (isConnected && touchMode && isCurrentlyLandscape) ? .vertical : [])

                if (keyboardActive || showKeyBar) && isConnected {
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
                            autoHidToolbarForTouchLandscape = false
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

            if let transferProgress {
                VStack {
                    HStack(spacing: 10) {
                        ProgressView(value: transferProgress.progress)
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            .tint(.white)
                        Text("\(transferProgress.label) \(transferProgress.name) • \(Int((transferProgress.progress * 100).rounded()))%")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Button {
                            cancelActiveTransfer()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                        .accessibilityLabel("Cancel transfer")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.86), in: Capsule())
                    .padding(.top, showToolbar ? 56 : 12)
                    Spacer()
                }
                .transition(.opacity)
            } else if let statusBanner {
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

            if showQuickControlsOverlay && isConnected {
                MacQuickControlsOverlay(
                    streamClient: streamClient,
                    touchModeActive: touchMode,
                    macAudioActive: macAudioEnabled,
                    keyBarActive: showKeyBar,
                    onDismiss: {
                        withAnimation(.snappy(duration: 0.2)) {
                            showQuickControlsOverlay = false
                        }
                    },
                    onCustomize: {
                        activeQuickSheet = .customizeControls
                    },
                    onAction: { tile in
                        handleQuickControlAction(tile)
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(20)
            }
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
            hasRenderedFirstFrame = false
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
                hasRenderedFirstFrame = false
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
                cursorController.setDesktopSize(CGSize(width: w, height: h))
                if !didMarkConnected {
                    didMarkConnected = true
                    if let id = target.savedMacID {
                        savedStore.markConnected(id: id)
                    }
                    if resumeAudioOnActive {
                        resumeAudioOnActive = false
                        setMacAudioEnabled(true, showFeedback: false)
                    }
                    if streamQuality != .auto {
                        streamClient.sendStreamQuality(streamQuality)
                    }
                    if cursorSize.usesOverlay {
                        streamClient.sendHostCursorHidden(true)
                    }
                    applyOrientationMode(forceResetZoom: false)
                    syncToolbarForTouchLandscape(isWide: isCurrentlyLandscape, isTouch: touchMode)
                }
            } else if case .failed(let message, let needsPIN) = newState, needsPIN {
                resumeAudioOnActive = false
                onPINFailure(message)
            }
        }
        .sheet(isPresented: $showSettingsSheet) {
            SessionSettingsSheet(
                hostName: target.displayName,
                savedMacID: target.savedMacID,
                hasSavedUnlockPassword: $hasSavedUnlockPassword,
                isConnected: isConnected,
                streamClient: streamClient,
                orientationMode: orientationMode,
                streamQuality: streamQuality,
                cursorSize: $cursorSizeRaw,
                cursorColor: $cursorColorRaw,
                cursorHighContrastOutline: $cursorHighContrastOutline,
                cursorSpeed: $cursorSpeed,
                isCurrentlyLandscape: isCurrentlyLandscape,
                touchMode: $touchMode,
                trackpadOnRight: $trackpadOnRight,
                showKeyBar: $showKeyBar,
                naturalScroll: $naturalScroll,
                destinationPath: $sendDestinationPath,
                isSendingFile: isSendingFile,
                macAudioEnabled: macAudioEnabled,
                muteMacSpeakers: muteMacSpeakers,
                hasTVOption: onSwitchToTV != nil,
                onSetOrientationMode: { mode in
                    setOrientationMode(mode)
                },
                onSetStreamQuality: { mode in
                    streamQualityRaw = Int(mode.rawValue)
                    streamClient.sendStreamQuality(mode)
                },
                onCursorSizeChanged: { option in
                    streamClient.sendHostCursorHidden(option.usesOverlay)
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
                onSendPhotoItem: { item in
                    sendPhotoItemToMac(item)
                },
                onSendFileResult: { result in
                    sendImportedFileToMac(result)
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
        .sheet(isPresented: $showAppsSheet) {
            NavigationStack {
                MacAppSwitcherView(
                    streamClient: streamClient,
                    isConnected: isConnected,
                    isPresentedAsSheet: true,
                    onDidOpenApp: {
                        showAppsSheet = false
                    }
                )
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.dark)
        }
        .sheet(item: $activeQuickSheet) { sheet in
            NavigationStack {
                quickSheetContent(for: sheet)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                activeQuickSheet = nil
                            } label: {
                                Image(systemName: "xmark")
                            }
                            .accessibilityLabel("Close")
                        }
                    }
            }
            .presentationDetents(sheet == .terminal ? [.large] : [.medium, .large])
            .presentationDragIndicator(.visible)
            .preferredColorScheme(.dark)
        }
        .sheet(item: $sharedFileItem) { item in
            QuickLookPreviewSheet(
                url: item.url,
                title: item.name,
                onSavedMessage: { message in
                    sharedFileItem = nil
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    showToast(message)
                },
                onErrorMessage: { message in
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    showToast(message)
                },
                onDismiss: {
                    sharedFileItem = nil
                }
            )
            .ignoresSafeArea()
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
                    let dir: CGFloat = naturalScroll ? 1 : -1
                    streamClient.sendPixelScroll(x: Int(pt.x), y: Int(pt.y), dx: dx * dir, dy: dy * dir)
                },
                isTouchMode: touchMode,
                cursorController: cursorController,
                cursorSize: cursorSize,
                cursorColor: cursorColor,
                cursorHighContrastOutline: cursorHighContrastOutline,
                showCursorOverlay: isConnected && hasRenderedFirstFrame,
                onCursorMoveDelta: { dx, dy in
                    let speed = CGFloat(min(max(cursorSpeed, 0.5), 2.0))
                    let next = cursorController.moveBy(dx: dx * speed, dy: dy * speed)
                    streamClient.sendPointerMove(x: Int(next.x), y: Int(next.y))
                },
                onCursorClick: { button, count in
                    let pt = cursorController.point
                    streamClient.sendClick(x: Int(pt.x), y: Int(pt.y), button: button, count: count)
                },
                onCursorButtonChange: { button, down in
                    let pt = cursorController.point
                    streamClient.sendPointerButton(x: Int(pt.x), y: Int(pt.y), button: button, down: down)
                },
                cursorPointProvider: {
                    cursorController.point
                },
                onThreeFingerSwipeDown: {
                    guard isConnected, !keyboardActive, !isSendingFile else { return }
                    triggerShutterFlashAndScreenshot()
                }
            )

            if isConnected && touchMode {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        TouchModeFloatingPill(
                            isKeyboardActive: keyboardActive,
                            isLandscape: isCurrentlyLandscape,
                            onScroll: { dy in
                                let pt = cursorController.point
                                let dir: CGFloat = naturalScroll ? 1 : -1
                                streamClient.sendPixelScroll(x: Int(pt.x), y: Int(pt.y), dx: 0, dy: dy * dir)
                            },
                            onToggleKeyboard: {
                                keyboardActive.toggle()
                            },
                            onShowTrackpad: {
                                withAnimation(.snappy(duration: 0.22)) {
                                    touchMode = false
                                    resetZoomToken += 1
                                }
                            }
                        )
                        .padding(.trailing, 12)
                        .padding(.bottom, 18)
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if showShutterFlash {
                Color.white
                    .opacity(0.85)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if isConnected && !hasRenderedFirstFrame {
                VStack(spacing: 10) {
                    ProgressView()
                        .tint(.white)
                    Text("Loading display…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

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
                let speed = CGFloat(min(max(cursorSpeed, 0.5), 2.0))
                let next = cursorController.moveBy(dx: dx * speed, dy: dy * speed)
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
                let dir: CGFloat = naturalScroll ? 1 : -1
                streamClient.sendPixelScroll(x: Int(pt.x), y: Int(pt.y), dx: dx * dir, dy: dy * dir)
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
                withAnimation(.snappy(duration: 0.2)) {
                    showQuickControlsOverlay.toggle()
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.subheadline)
                    .frame(width: 34, height: 34)
                    .background(showQuickControlsOverlay ? AnyShapeStyle(.tint.opacity(0.28)) : AnyShapeStyle(.clear), in: Circle())
            }
            .disabled(!isConnected)
            .opacity(isConnected ? 1 : 0.45)
            .accessibilityLabel("Quick controls")

            Button {
                showAppsSheet = true
            } label: {
                Image(systemName: "square.grid.2x2")
                    .font(.subheadline)
                    .frame(width: 34, height: 34)
            }
            .disabled(!isConnected)
            .opacity(isConnected ? 1 : 0.45)
            .accessibilityLabel("Mac apps")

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

    private var activeRouteLabel: String? {
        if target.endpoint != nil {
            return "Local"
        }
        if let host = target.host, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return SavedMac.isTailscaleHost(host) ? "Tailscale" : "Direct"
        }
        return nil
    }

    private var sessionSubtitle: String {
        switch streamClient.state {
        case .idle, .connecting: return "Connecting…"
        case .authenticating: return "Authenticating…"
        case .initializing: return "Starting stream…"
        case .connected(_, let w, let h):
            if let route = activeRouteLabel {
                return "\(w)×\(h) • \(route)"
            }
            return "\(w)×\(h)"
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
        hasRenderedFirstFrame = false
        isMacLocked = false
        isUnlockingMac = false
        displayController.reset()
        displayController.onFirstFrameRendered = {
            withAnimation(.easeOut(duration: 0.15)) {
                hasRenderedFirstFrame = true
            }
        }
        displayController.onDisplayResetNeeded = {
            hasRenderedFirstFrame = false
            streamClient.requestKeyframe()
        }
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
        streamClient.onRemoteCursorPosition = { [cursorController] xNorm, yNorm in
            cursorController.applyRemoteNormalizedPosition(xNorm: xNorm, yNorm: yNorm)
        }
        if let endpoint = target.endpoint {
            streamClient.connect(endpoint: endpoint, authMode: target.authMode)
        } else if let host = target.host {
            streamClient.connect(host: host, port: target.port, authMode: target.authMode)
        }
    }

    private enum QuickToolSheet: String, Identifiable {
        case upload
        case download
        case terminal
        case clipboard
        case system
        case storage
        case orientation
        case quality
        case cursor
        case customizeControls

        var id: String { rawValue }
    }

    private func handleQuickControlAction(_ tile: MacQuickControlTile) {
        switch tile {
        case .touchMode:
            withAnimation(.snappy(duration: 0.22)) {
                touchMode.toggle()
                resetZoomToken += 1
            }
        case .macAudio:
            setMacAudioEnabled(!macAudioEnabled, showFeedback: true)
        case .keyBar:
            withAnimation(.snappy(duration: 0.2)) {
                showKeyBar.toggle()
            }
        case .fitScreen:
            resetZoomToken += 1
        case .hideTopBar:
            withAnimation(.easeInOut(duration: 0.2)) {
                showToolbar = false
            }
        case .sleepDisplay:
            resumeAudioOnActive = false
            streamClient.sendMacSystemAction(.sleepDisplay) {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(250))
                    disconnectReleasingAudioIfNeeded(silent: true)
                    dismiss()
                }
            }
        case .screenshot:
            triggerShutterFlashAndScreenshot()
        case .apps:
            showAppsSheet = true
        case .upload:
            activeQuickSheet = .upload
        case .download:
            activeQuickSheet = .download
        case .terminal:
            activeQuickSheet = .terminal
        case .clipboard:
            activeQuickSheet = .clipboard
        case .system:
            activeQuickSheet = .system
        case .storage:
            activeQuickSheet = .storage
        case .orientation:
            activeQuickSheet = .orientation
        case .quality:
            activeQuickSheet = .quality
        case .cursor:
            activeQuickSheet = .cursor
        default:
            break
        }
    }

    @ViewBuilder
    private func quickSheetContent(for sheet: QuickToolSheet) -> some View {
        switch sheet {
        case .upload:
            UploadToMacView(
                streamClient: streamClient,
                destinationPath: $sendDestinationPath,
                isConnected: isConnected,
                isSendingFile: isSendingFile,
                onSendPhotoItem: { item in
                    activeQuickSheet = nil
                    sendPhotoItemToMac(item)
                },
                onSendFileResult: { result in
                    activeQuickSheet = nil
                    sendImportedFileToMac(result)
                }
            )
        case .download:
            MacFileBrowserView(
                streamClient: streamClient,
                initialPath: sendDestinationPath
            )
        case .terminal:
            MacTerminalView(streamClient: streamClient, isConnected: isConnected)
        case .clipboard:
            MacClipboardView(streamClient: streamClient, isConnected: isConnected)
        case .system:
            MacSystemMonitorView(streamClient: streamClient, isConnected: isConnected)
        case .storage:
            MacStorageView(streamClient: streamClient, isConnected: isConnected)
        case .orientation:
            OrientationPickerView(
                initialMode: orientationMode,
                initialTrackpadOnRight: trackpadOnRight,
                isCurrentlyLandscape: isCurrentlyLandscape,
                onSave: { chosenMode, chosenTrackpadOnRight in
                    trackpadOnRight = chosenTrackpadOnRight
                    activeQuickSheet = nil
                    setOrientationMode(chosenMode)
                }
            )
        case .quality:
            StreamQualityPickerView(
                selectedMode: streamQuality,
                onSelect: { chosen in
                    streamQualityRaw = Int(chosen.rawValue)
                    streamClient.sendStreamQuality(chosen)
                    activeQuickSheet = nil
                }
            )
        case .cursor:
            CursorSettingsView(
                sizeRaw: $cursorSizeRaw,
                colorRaw: $cursorColorRaw,
                highContrastOutline: $cursorHighContrastOutline,
                cursorSpeed: $cursorSpeed,
                onSizeChanged: { option in
                    streamClient.sendHostCursorHidden(option.usesOverlay)
                }
            )
        case .customizeControls:
            MacControlsView()
        }
    }

    private func syncToolbarForTouchLandscape(isWide: Bool, isTouch: Bool) {
        if isConnected && isWide && isTouch {
            if showToolbar {
                autoHidToolbarForTouchLandscape = true
                withAnimation(.easeInOut(duration: 0.2)) {
                    showToolbar = false
                }
            }
        } else if autoHidToolbarForTouchLandscape {
            autoHidToolbarForTouchLandscape = false
            withAnimation(.easeInOut(duration: 0.2)) {
                showToolbar = true
            }
        }
    }

    private func setOrientationMode(_ mode: SessionOrientationMode) {
        orientationModeRaw = mode.rawValue
        applyOrientationMode(forceResetZoom: true)
    }

    private func applyOrientationMode(forceResetZoom: Bool) {
        switch orientationMode {
        case .auto:
            OrientationLock.apply(.allButUpsideDown)
        case .portrait:
            OrientationLock.apply(.portrait, preferred: .portrait)
        case .landscape:
            let currentInterfaceOrientation = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first?.interfaceOrientation
            let preferred: UIInterfaceOrientationMask = (currentInterfaceOrientation == .landscapeLeft)
                ? .landscapeLeft
                : .landscapeRight
            OrientationLock.apply(.landscape, preferred: preferred)
        }
        if forceResetZoom {
            resetZoomToken += 1
        }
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

    private func sendPhotoItemToMac(_ item: PhotosPickerItem) {
        guard isConnected, !isSendingFile else {
            showToast(isSendingFile ? "Another transfer is already in progress." : "Connect to your Mac first.")
            return
        }
        isSendingFile = true
        let destPath = sendDestinationPath
        activeTransferTask = Task { @MainActor in
            var tempURL: URL?
            defer {
                if let tempURL {
                    try? FileManager.default.removeItem(at: tempURL)
                }
                transferProgress = nil
                isSendingFile = false
                activeTransferTask = nil
            }
            do {
                guard let picked = try await item.loadTransferable(type: PickedMediaFile.self) else {
                    showToast("Could not read selected media.")
                    return
                }
                try Task.checkCancellation()
                tempURL = picked.url
                let ext = picked.url.pathExtension.isEmpty
                    ? (item.supportedContentTypes.first?.preferredFilenameExtension ?? "bin")
                    : picked.url.pathExtension
                let resolvedOriginal = await resolveOriginalPhotoFilename(for: item)
                let fallbackBase = item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) || $0.conforms(to: .video) })
                    ? "Video"
                    : "Photo"
                let baseName: String
                if let resolvedOriginal, !resolvedOriginal.isEmpty {
                    let origBase = (resolvedOriginal as NSString).deletingPathExtension
                    baseName = origBase.isEmpty ? resolvedOriginal : "\(origBase).\(ext)"
                } else if Self.looksLikeUUIDFilename(picked.suggestedName) {
                    let df = DateFormatter()
                    df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
                    baseName = "\(fallbackBase)_\(df.string(from: Date())).\(ext)"
                } else {
                    baseName = picked.suggestedName.contains(".") ? picked.suggestedName : "\(picked.suggestedName).\(ext)"
                }
                let displayName = StreamCodec.sanitizeFileName(baseName)
                transferProgress = ("Sending", displayName, 0)
                let savedPath = try await streamClient.sendFile(
                    url: picked.url,
                    directoryRelativePath: destPath,
                    fileName: displayName,
                    onProgress: { progress in
                        transferProgress = ("Sending", displayName, progress)
                    }
                )
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showToast("Saved \(savedPath)")
            } catch is CancellationError {
                showToast("Transfer cancelled")
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showToast(error.localizedDescription)
            }
        }
    }

    private func resolveOriginalPhotoFilename(for item: PhotosPickerItem) async -> String? {
        guard let identifier = item.itemIdentifier, !identifier.isEmpty else {
            return nil
        }
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            return nil
        }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
        guard let asset = assets.firstObject else {
            return nil
        }
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first(where: {
            $0.type == .video || $0.type == .photo || $0.type == .fullSizeVideo || $0.type == .fullSizePhoto
        })?.originalFilename ?? resources.first?.originalFilename
    }

    private static func looksLikeUUIDFilename(_ name: String) -> Bool {
        let base = (name as NSString).deletingPathExtension
        return UUID(uuidString: base) != nil
    }

    private func sendImportedFileToMac(_ result: Result<URL, Error>) {
        guard isConnected, !isSendingFile else {
            showToast(isSendingFile ? "Another transfer is already in progress." : "Connect to your Mac first.")
            return
        }
        switch result {
        case .failure(let error):
            showToast(error.localizedDescription)
        case .success(let sourceURL):
            isSendingFile = true
            let destPath = sendDestinationPath
            activeTransferTask = Task { @MainActor in
                var tempCopy: URL?
                defer {
                    if let tempCopy {
                        try? FileManager.default.removeItem(at: tempCopy)
                    }
                    transferProgress = nil
                    isSendingFile = false
                    activeTransferTask = nil
                }
                do {
                    let didAccess = sourceURL.startAccessingSecurityScopedResource()
                    defer {
                        if didAccess {
                            sourceURL.stopAccessingSecurityScopedResource()
                        }
                    }
                    let displayName = StreamCodec.sanitizeFileName(sourceURL.lastPathComponent)
                    let stagedURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("macpeek-send-\(UUID().uuidString)-\(displayName)")
                    try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
                    tempCopy = stagedURL
                    transferProgress = ("Sending", displayName, 0)
                    let savedPath = try await streamClient.sendFile(
                        url: stagedURL,
                        directoryRelativePath: destPath,
                        fileName: displayName,
                        onProgress: { progress in
                            transferProgress = ("Sending", displayName, progress)
                        }
                    )
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    showToast("Saved \(savedPath)")
                } catch is CancellationError {
                    showToast("Transfer cancelled")
                } catch {
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                    showToast(error.localizedDescription)
                }
            }
        }
    }
    private func downloadFileFromMac(relativePath: String) {
        guard isConnected, !isSendingFile else {
            showToast(isSendingFile ? "Another transfer is already in progress." : "Connect to your Mac first.")
            return
        }
        isSendingFile = true
        let initialName = relativePath.split(separator: "/").last.map(String.init) ?? "file"
        transferProgress = ("Downloading", initialName, 0)
        activeTransferTask = Task { @MainActor in
            defer {
                transferProgress = nil
                isSendingFile = false
                activeTransferTask = nil
            }
            do {
                let pulled = try await streamClient.pullFile(relativeFilePath: relativePath) { name, progress in
                    transferProgress = ("Downloading", name, progress)
                }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                sharedFileItem = SharedFileItem(url: pulled.url, name: pulled.fileName)
            } catch is CancellationError {
                showToast("Download cancelled")
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showToast(error.localizedDescription)
            }
        }
    }

    private func triggerShutterFlashAndScreenshot() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(.easeOut(duration: 0.08)) {
            showShutterFlash = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(90))
            withAnimation(.easeOut(duration: 0.18)) {
                showShutterFlash = false
            }
        }
        takeMacScreenshot()
    }

    private func takeMacScreenshot() {
        guard isConnected, !isSendingFile else {
            showToast(isSendingFile ? "Another transfer is already in progress." : "Connect to your Mac first.")
            return
        }
        isSendingFile = true
        transferProgress = ("Capturing", "screenshot…", 0)
        activeTransferTask = Task { @MainActor in
            defer {
                transferProgress = nil
                isSendingFile = false
                activeTransferTask = nil
            }
            do {
                let shot = try await streamClient.captureScreenshot { name, progress in
                    transferProgress = ("Downloading", name, progress)
                }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                sharedFileItem = SharedFileItem(url: shot.url, name: shot.fileName)
            } catch is CancellationError {
                showToast("Screenshot cancelled")
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showToast(error.localizedDescription)
            }
        }
    }

    private func cancelActiveTransfer() {
        activeTransferTask?.cancel()
        activeTransferTask = nil
        streamClient.cancelActiveTransfers()
        transferProgress = nil
        isSendingFile = false
        showToast("Transfer cancelled")
    }
}

private struct SharedFileItem: Identifiable {
    let id = UUID()
    let url: URL
    let name: String
}

private struct QuickLookPreviewSheet: UIViewControllerRepresentable {
    let url: URL
    let title: String
    let onSavedMessage: (String) -> Void
    let onErrorMessage: (String) -> Void
    let onDismiss: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            url: url,
            title: title,
            onSavedMessage: onSavedMessage,
            onErrorMessage: onErrorMessage,
            onDismiss: onDismiss
        )
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        context.coordinator.previewController = controller
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .close,
            primaryAction: UIAction { _ in
                context.coordinator.onDismiss()
            }
        )
        let saveButton = UIBarButtonItem(
            image: UIImage(systemName: "checkmark"),
            primaryAction: UIAction { [weak coord = context.coordinator] _ in
                coord?.saveFile()
            }
        )
        saveButton.accessibilityLabel = "Save"
        controller.navigationItem.rightBarButtonItem = saveButton
        let nav = UINavigationController(rootViewController: controller)
        nav.overrideUserInterfaceStyle = .dark
        return nav
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource, UIDocumentPickerDelegate {
        let url: URL
        let title: String
        let onSavedMessage: (String) -> Void
        let onErrorMessage: (String) -> Void
        let onDismiss: () -> Void
        weak var previewController: QLPreviewController?
        private var cleanupOnDeinit = true

        init(
            url: URL,
            title: String,
            onSavedMessage: @escaping (String) -> Void,
            onErrorMessage: @escaping (String) -> Void,
            onDismiss: @escaping () -> Void
        ) {
            self.url = url
            self.title = title
            self.onSavedMessage = onSavedMessage
            self.onErrorMessage = onErrorMessage
            self.onDismiss = onDismiss
        }

        deinit {
            if cleanupOnDeinit {
                try? FileManager.default.removeItem(at: url)
            }
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            PreviewItem(url: url, title: title)
        }

        func saveFile() {
            let ext = url.pathExtension.lowercased()
            let utType = UTType(filenameExtension: ext)
            let isImage = utType?.conforms(to: .image) == true
            let isVideo = utType?.conforms(to: .movie) == true || utType?.conforms(to: .video) == true

            if isImage || isVideo {
                saveToPhotos(isVideo: isVideo)
            } else {
                guard let presenter = previewController else { return }
                let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
                picker.delegate = self
                presenter.present(picker, animated: true)
            }
        }

        private func saveToPhotos(isVideo: Bool) {
            let fileURL = url
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { [weak self] status in
                guard status == .authorized || status == .limited else {
                    DispatchQueue.main.async {
                        self?.onErrorMessage("Allow Photos access in Settings to save images or videos.")
                    }
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    if isVideo {
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
                    } else {
                        PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
                    }
                }) { success, error in
                    DispatchQueue.main.async {
                        if success {
                            self?.onSavedMessage("Saved to Photos")
                        } else {
                            self?.onErrorMessage(error?.localizedDescription ?? "Could not save to Photos.")
                        }
                    }
                }
            }
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            cleanupOnDeinit = true
            onSavedMessage("Saved to Files")
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            // Keep preview open so the user can still inspect, share, or close.
        }
    }

    private final class PreviewItem: NSObject, QLPreviewItem {
        let previewItemURL: URL?
        let previewItemTitle: String?

        init(url: URL, title: String) {
            self.previewItemURL = url
            self.previewItemTitle = title
        }
    }
}

private struct PickedMediaFile: Transferable {
    let url: URL
    let suggestedName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { received in
            let originalName = received.file.lastPathComponent
            let fallbackName = "media-\(Int(Date().timeIntervalSince1970))"
            let name = originalName.isEmpty ? fallbackName : originalName
            let ext = received.file.pathExtension
            let copyURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("macpeek-media-\(UUID().uuidString)\(ext.isEmpty ? "" : ".\(ext)")")
            try FileManager.default.copyItem(at: received.file, to: copyURL)
            return PickedMediaFile(url: copyURL, suggestedName: name)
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
    let savedMacID: UUID?
    @Binding var hasSavedUnlockPassword: Bool
    let isConnected: Bool
    let streamClient: StreamClient
    let orientationMode: SessionOrientationMode
    let streamQuality: StreamQualityMode
    @Binding var cursorSize: Int
    @Binding var cursorColor: Int
    @Binding var cursorHighContrastOutline: Bool
    @Binding var cursorSpeed: Double
    let isCurrentlyLandscape: Bool
    @Binding var touchMode: Bool
    @Binding var trackpadOnRight: Bool
    @Binding var showKeyBar: Bool
    @Binding var naturalScroll: Bool
    @Binding var destinationPath: String
    let isSendingFile: Bool
    let macAudioEnabled: Bool
    let muteMacSpeakers: Bool
    let hasTVOption: Bool
    let onSetOrientationMode: (SessionOrientationMode) -> Void
    let onSetStreamQuality: (StreamQualityMode) -> Void
    let onCursorSizeChanged: (CursorSizeOption) -> Void
    let onFitScreen: () -> Void
    let onHideTopBar: () -> Void
    let onSetMacAudio: (Bool) -> Void
    let onSetMuteMacSpeakers: (Bool) -> Void
    let onSendPhotoItem: (PhotosPickerItem) -> Void
    let onSendFileResult: (Result<URL, Error>) -> Void
    let onSwitchToTV: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        UploadToMacView(
                            streamClient: streamClient,
                            destinationPath: $destinationPath,
                            isConnected: isConnected,
                            isSendingFile: isSendingFile,
                            onSendPhotoItem: { item in
                                dismiss()
                                onSendPhotoItem(item)
                            },
                            onSendFileResult: { result in
                                dismiss()
                                onSendFileResult(result)
                            }
                        )
                    } label: {
                        Label("Upload", systemImage: "arrow.up.doc")
                    }
                    .disabled(!isConnected || isSendingFile)

                    NavigationLink {
                        MacFileBrowserView(
                            streamClient: streamClient,
                            initialPath: destinationPath
                        )
                    } label: {
                        Label("Download", systemImage: "arrow.down.doc")
                    }
                    .disabled(!isConnected || isSendingFile)
                } header: {
                    Text("Files")
                } footer: {
                    Text("Swipe down with 3 fingers on the display to take a screenshot.")
                }

                Section {
                    NavigationLink {
                        MacTerminalView(streamClient: streamClient, isConnected: isConnected)
                    } label: {
                        Label("Terminal", systemImage: "terminal")
                    }
                    .disabled(!isConnected)

                    NavigationLink {
                        MacAppSwitcherView(
                            streamClient: streamClient,
                            isConnected: isConnected,
                            onDidOpenApp: {
                                dismiss()
                            }
                        )
                    } label: {
                        Label("Apps", systemImage: "square.grid.2x2")
                    }
                    .disabled(!isConnected)

                    NavigationLink {
                        MacSystemMonitorView(streamClient: streamClient, isConnected: isConnected)
                    } label: {
                        Label("System", systemImage: "gauge.with.dots.needle.33percent")
                    }
                    .disabled(!isConnected)

                    NavigationLink {
                        MacClipboardView(streamClient: streamClient, isConnected: isConnected)
                    } label: {
                        Label("Clipboard", systemImage: "doc.on.clipboard")
                    }
                    .disabled(!isConnected)

                    NavigationLink {
                        MacControlsView()
                    } label: {
                        Label("Mac Controls", systemImage: "slider.horizontal.3")
                    }

                    NavigationLink {
                        KeepMacAwakeView(streamClient: streamClient, isConnected: isConnected)
                    } label: {
                        HStack {
                            Label("Keep Mac Awake", systemImage: "cup.and.saucer")
                            Spacer()
                            Text(streamClient.keepAwakeActive ? "On" : "Off")
                                .foregroundStyle(streamClient.keepAwakeActive ? .green : .secondary)
                        }
                    }
                    .disabled(!isConnected)
                } header: {
                    Text("Tools")
                }

                Section("Display") {
                    Toggle(isOn: $touchMode) {
                        Label("Full-Screen Touch Mode", systemImage: "hand.point.up.left")
                    }

                    NavigationLink {
                        StreamQualityPickerView(
                            selectedMode: streamQuality,
                            onSelect: { chosen in
                                onSetStreamQuality(chosen)
                            }
                        )
                    } label: {
                        HStack {
                            Label("Stream Quality", systemImage: "speedometer")
                            Spacer()
                            Text(streamQuality.label)
                                .foregroundStyle(.secondary)
                        }
                    }

                    NavigationLink {
                        CursorSettingsView(
                            sizeRaw: $cursorSize,
                            colorRaw: $cursorColor,
                            highContrastOutline: $cursorHighContrastOutline,
                            cursorSpeed: $cursorSpeed,
                            onSizeChanged: onCursorSizeChanged
                        )
                    } label: {
                        HStack {
                            Label("Cursor", systemImage: "cursorarrow")
                            Spacer()
                            Text((CursorSizeOption(rawValue: cursorSize) ?? .normal).label)
                                .foregroundStyle(.secondary)
                        }
                    }

                    NavigationLink {
                        OrientationPickerView(
                            initialMode: orientationMode,
                            initialTrackpadOnRight: trackpadOnRight,
                            isCurrentlyLandscape: isCurrentlyLandscape,
                            onSave: { chosenMode, chosenTrackpadOnRight in
                                trackpadOnRight = chosenTrackpadOnRight
                                dismiss()
                                onSetOrientationMode(chosenMode)
                            }
                        )
                    } label: {
                        HStack {
                            Label("Orientation", systemImage: "rotate.right")
                            Spacer()
                            Text(orientationMode.label)
                                .foregroundStyle(.secondary)
                        }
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

                    Toggle(isOn: $naturalScroll) {
                        Label("Natural Scrolling", systemImage: "arrow.up.arrow.down")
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

                if let savedMacID {
                    Section("Security") {
                        NavigationLink {
                            FaceIDUnlockSettingsView(
                                macID: savedMacID,
                                hasSavedPassword: $hasSavedUnlockPassword
                            )
                        } label: {
                            HStack {
                                Label("Face ID Unlock", systemImage: "faceid")
                                Spacer()
                                Text(hasSavedUnlockPassword ? "Saved" : "Off")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("Help") {
                    NavigationLink {
                        HelpGuideView(showsDismissButton: false)
                    } label: {
                        Label("Help & Guide", systemImage: "questionmark.circle")
                    }
                }
            }
            .navigationTitle(hostName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }
}

private struct FaceIDUnlockSettingsView: View {
    let macID: UUID
    @Binding var hasSavedPassword: Bool

    @State private var macPasswordInput = ""
    @State private var isAuthenticating = false
    @FocusState private var isPasswordFieldFocused: Bool
    @State private var toast: (message: String, isError: Bool)?
    @State private var toastTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottom) {
            Form {
                Section {
                    if hasSavedPassword {
                        Label("Saved with Face ID", systemImage: "faceid")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    }

                    SecureField(
                        hasSavedPassword ? "New Mac login password" : "Mac login password",
                        text: $macPasswordInput
                    )
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($isPasswordFieldFocused)
                } footer: {
                    Text("Stored only on this iPhone, locked to your current Face ID. Never synced to iCloud.")
                }

                if hasSavedPassword {
                    Section {
                        Button("Remove Saved Password", role: .destructive) {
                            removePassword()
                        }
                        .disabled(isAuthenticating)
                    }
                }
            }

            if let toast {
                Text(toast.message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        toast.isError ? Color.red.opacity(0.9) : Color.black.opacity(0.86),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle("Face ID Unlock")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") {
                    savePassword()
                }
                .fontWeight(.semibold)
                .disabled(macPasswordInput.isEmpty || isAuthenticating)
            }
        }
        .onDisappear {
            toastTask?.cancel()
        }
    }

    private func showToast(_ message: String, isError: Bool = false) {
        toastTask?.cancel()
        withAnimation(.snappy(duration: 0.22)) {
            toast = (message, isError)
        }
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                toast = nil
            }
        }
    }

    private func savePassword() {
        guard !isAuthenticating else { return }
        let pendingPassword = macPasswordInput
        guard !pendingPassword.isEmpty else { return }

        isAuthenticating = true
        isPasswordFieldFocused = false
        let reason = hasSavedPassword
            ? "Confirm with Face ID to update your saved Mac password."
            : "Confirm with Face ID to save your Mac password."

        Task { @MainActor in
            defer { isAuthenticating = false }
            do {
                try await KeychainStore.authenticateBiometrics(reason: reason)
                try KeychainStore.saveMacPassword(pendingPassword, for: macID)
                macPasswordInput = ""
                hasSavedPassword = true
                showToast("Password saved")
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch KeychainError.authenticationCancelled {
                // User dismissed Face ID prompt; keep current state quietly.
            } catch {
                showToast(error.localizedDescription, isError: true)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func removePassword() {
        guard !isAuthenticating else { return }
        isAuthenticating = true

        Task { @MainActor in
            defer { isAuthenticating = false }
            do {
                try await KeychainStore.authenticateBiometrics(
                    reason: "Confirm with Face ID to remove your saved Mac password."
                )
                try KeychainStore.deleteMacPassword(for: macID)
                macPasswordInput = ""
                hasSavedPassword = false
                showToast("Password removed")
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch KeychainError.authenticationCancelled {
                // User dismissed Face ID prompt; keep current state quietly.
            } catch {
                showToast(error.localizedDescription, isError: true)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }
}

private struct TouchModeFloatingPill: View {
    let isKeyboardActive: Bool
    let isLandscape: Bool
    let onScroll: (CGFloat) -> Void
    let onToggleKeyboard: () -> Void
    let onShowTrackpad: () -> Void

    @State private var lastDragY: CGFloat?
    @State private var wheelOffset: CGFloat = 0
    @State private var isScrolling = false
    @State private var accumulatedTick: CGFloat = 0

    private var wheelHeight: CGFloat { isLandscape ? 156 : 82 }
    private let ridgeSpacing: CGFloat = 11

    var body: some View {
        VStack(spacing: 8) {
            // Animated 3D-shaded rolling Scroll Wheel seat
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.05),
                                Color.white.opacity(isScrolling ? 0.18 : 0.12),
                                Color.white.opacity(0.05)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(isScrolling ? Color.accentColor.opacity(0.55) : Color.white.opacity(0.1), lineWidth: 0.75)
                    )

                // Rolling knurled ridges wrapping seamlessly inside the wheel window
                Canvas { context, size in
                    let centerY = size.height / 2
                    let maxDist = centerY
                    let wrapped = wheelOffset.truncatingRemainder(dividingBy: ridgeSpacing)
                    let baseOffset = wrapped < 0 ? wrapped + ridgeSpacing : wrapped

                    var y = -ridgeSpacing + baseOffset
                    while y <= size.height + ridgeSpacing {
                        let dist = abs(y - centerY)
                        let normalized = min(1.0, dist / maxDist)
                        // Cosine-like cylinder falloff: center ridge is brightest and widest.
                        let prominence = max(0.0, 1.0 - normalized * normalized)
                        let width = 8.0 + prominence * 13.0
                        let height = 1.6 + prominence * 0.9
                        let alpha = (isScrolling ? 0.22 : 0.14) + prominence * (isScrolling ? 0.72 : 0.52)

                        let rect = CGRect(
                            x: (size.width - width) / 2,
                            y: y - height / 2,
                            width: width,
                            height: height
                        )
                        let path = Path(roundedRect: rect, cornerRadius: height / 2)
                        context.fill(path, with: .color(.white.opacity(alpha)))
                        y += ridgeSpacing
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .allowsHitTesting(false)
            }
            .frame(width: 36, height: wheelHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let y = value.location.y
                        guard let prev = lastDragY else {
                            lastDragY = y
                            withAnimation(.easeOut(duration: 0.12)) {
                                isScrolling = true
                            }
                            return
                        }
                        let delta = y - prev
                        lastDragY = y
                        if abs(delta) > 0.15 {
                            wheelOffset += delta * 0.85
                            onScroll(delta * 4.5)
                            accumulatedTick += abs(delta)
                            if accumulatedTick >= 20 {
                                accumulatedTick = 0
                                UISelectionFeedbackGenerator().selectionChanged()
                            }
                        }
                    }
                    .onEnded { _ in
                        lastDragY = nil
                        accumulatedTick = 0
                        withAnimation(.easeOut(duration: 0.2)) {
                            isScrolling = false
                        }
                    }
            )
            .accessibilityLabel("Scroll wheel")

            Divider()
                .frame(width: 24)
                .overlay(Color.white.opacity(0.2))

            // Keyboard seat
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onToggleKeyboard()
            } label: {
                Image(systemName: isKeyboardActive ? "keyboard.chevron.compact.down" : "keyboard")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isKeyboardActive ? Color.accentColor : .white)
                    .frame(width: 36, height: 36)
                    .background(
                        isKeyboardActive ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.08),
                        in: Circle()
                    )
            }
            .accessibilityLabel(isKeyboardActive ? "Hide keyboard" : "Show keyboard")

            // Trackpad mode seat
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onShowTrackpad()
            } label: {
                Image(systemName: "rectangle.bottomhalf.inset.filled")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .accessibilityLabel("Show trackpad")
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
        .environment(\.colorScheme, .dark)
    }
}

private struct CursorSettingsView: View {
    @Binding var sizeRaw: Int
    @Binding var colorRaw: Int
    @Binding var highContrastOutline: Bool
    @Binding var cursorSpeed: Double
    let onSizeChanged: (CursorSizeOption) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draftSizeRaw: Int
    @State private var draftColorRaw: Int
    @State private var draftHighContrast: Bool
    @State private var draftSpeed: Double

    init(
        sizeRaw: Binding<Int>,
        colorRaw: Binding<Int>,
        highContrastOutline: Binding<Bool>,
        cursorSpeed: Binding<Double>,
        onSizeChanged: @escaping (CursorSizeOption) -> Void
    ) {
        _sizeRaw = sizeRaw
        _colorRaw = colorRaw
        _highContrastOutline = highContrastOutline
        _cursorSpeed = cursorSpeed
        self.onSizeChanged = onSizeChanged
        _draftSizeRaw = State(initialValue: sizeRaw.wrappedValue)
        _draftColorRaw = State(initialValue: colorRaw.wrappedValue)
        _draftHighContrast = State(initialValue: highContrastOutline.wrappedValue)
        _draftSpeed = State(initialValue: cursorSpeed.wrappedValue)
    }

    private var selectedSize: CursorSizeOption {
        CursorSizeOption(rawValue: draftSizeRaw) ?? .normal
    }

    private var selectedColor: CursorColorOption {
        CursorColorOption(rawValue: draftColorRaw) ?? .classic
    }

    private var hasChanges: Bool {
        draftSizeRaw != sizeRaw
            || draftColorRaw != colorRaw
            || draftHighContrast != highContrastOutline
            || abs(draftSpeed - cursorSpeed) > 0.001
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 0) {
                    ZStack {
                        Color(white: 0.12)
                        CursorPreviewArrow(
                            size: selectedSize,
                            color: selectedColor,
                            highContrastOutline: draftHighContrast
                        )
                    }
                    ZStack {
                        Color(white: 0.94)
                        CursorPreviewArrow(
                            size: selectedSize,
                            color: selectedColor,
                            highContrastOutline: draftHighContrast
                        )
                    }
                }
                .frame(height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            } header: {
                Text("Preview")
            }

            Section {
                ForEach(CursorSizeOption.allCases) { option in
                    Button {
                        draftSizeRaw = option.rawValue
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.label)
                                    .foregroundStyle(.primary)
                                Text(option.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selectedSize == option {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("Size")
            } footer: {
                Text("Large and Extra Large draw a crisp pointer on your iPhone without changing your real Mac cursor settings.")
            }

            Section {
                VStack(spacing: 8) {
                    HStack {
                        Text("Pointer Speed")
                        Spacer()
                        Text(String(format: "%.1f×", draftSpeed))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Image(systemName: "tortoise")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Slider(value: $draftSpeed, in: 0.5...2.0, step: 0.1)
                            .accessibilityLabel("Cursor speed")
                        Image(systemName: "hare")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)

                if abs(draftSpeed - 1.0) > 0.05 {
                    Button("Reset to 1.0×") {
                        draftSpeed = 1.0
                    }
                }
            } header: {
                Text("Speed")
            } footer: {
                Text("Applies to both Trackpad Mode and Full-Screen Touch Mode without changing your Mac's tracking speed.")
            }

            Section {
                ForEach(CursorColorOption.allCases) { option in
                    let palette = H264CanvasContainerView.colors(for: option)
                    Button {
                        draftColorRaw = option.rawValue
                    } label: {
                        HStack(spacing: 12) {
                            Circle()
                                .fill(Color(palette.fill))
                                .frame(width: 22, height: 22)
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color(palette.stroke), lineWidth: 2.2)
                                )
                            Text(option.label)
                                .foregroundStyle(.primary)
                            Spacer()
                            if selectedColor == option {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Toggle("Extra High-Contrast Outline", isOn: $draftHighContrast)
            } header: {
                Text("Color & Contrast")
            } footer: {
                Text(selectedSize == .normal
                     ? "Color and contrast apply when Size is set to Large or Extra Large."
                     : "Keeps the pointer easy to spot against both dark and bright apps.")
            }
        }
        .navigationTitle("Cursor")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let sizeDidChange = (sizeRaw != draftSizeRaw)
                    sizeRaw = draftSizeRaw
                    colorRaw = draftColorRaw
                    highContrastOutline = draftHighContrast
                    cursorSpeed = draftSpeed
                    if sizeDidChange {
                        onSizeChanged(selectedSize)
                    }
                    dismiss()
                }
                .disabled(!hasChanges)
            }
        }
    }
}

private struct CursorPreviewArrow: View {
    let size: CursorSizeOption
    let color: CursorColorOption
    let highContrastOutline: Bool

    var body: some View {
        let palette = H264CanvasContainerView.colors(for: color)
        let s = CGFloat(size.scale)
        let arrowShape = MacCursorArrowShape()
        arrowShape
            .fill(Color(palette.fill))
            .overlay(
                arrowShape.stroke(
                    Color(palette.stroke),
                    style: StrokeStyle(
                        lineWidth: highContrastOutline ? max(2.2, 1.8 * s) : max(1.2, 0.9 * s),
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
            )
            .frame(width: 14.0 * s, height: 22.4 * s)
            .shadow(color: .black.opacity(0.45), radius: 2.5, y: 1.5)
    }
}

private struct MacCursorArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 14.0
        let sy = rect.height / 22.4
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addLine(to: CGPoint(x: 0, y: 19.5 * sy))
        p.addLine(to: CGPoint(x: 4.8 * sx, y: 15.0 * sy))
        p.addLine(to: CGPoint(x: 8.1 * sx, y: 22.4 * sy))
        p.addLine(to: CGPoint(x: 11.2 * sx, y: 21.0 * sy))
        p.addLine(to: CGPoint(x: 7.9 * sx, y: 13.7 * sy))
        p.addLine(to: CGPoint(x: 14.0 * sx, y: 13.7 * sy))
        p.closeSubpath()
        return p
    }
}

private struct StreamQualityPickerView: View {
    let selectedMode: StreamQualityMode
    let onSelect: (StreamQualityMode) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var choice: StreamQualityMode

    init(selectedMode: StreamQualityMode, onSelect: @escaping (StreamQualityMode) -> Void) {
        self.selectedMode = selectedMode
        self.onSelect = onSelect
        _choice = State(initialValue: selectedMode)
    }

    var body: some View {
        Form {
            Section {
                ForEach(StreamQualityMode.allCases) { mode in
                    Button {
                        choice = mode
                        onSelect(mode)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mode.label)
                                    .foregroundStyle(.primary)
                                Text(mode.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if choice == mode {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("Auto uses full 60 fps on home Wi-Fi and switches to a lighter 30 fps stream over Tailscale so it stays responsive.")
            }
        }
        .navigationTitle("Stream Quality")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct OrientationPickerView: View {
    let initialMode: SessionOrientationMode
    let initialTrackpadOnRight: Bool
    let isCurrentlyLandscape: Bool
    let onSave: (SessionOrientationMode, Bool) -> Void

    @State private var draftMode: SessionOrientationMode
    @State private var draftTrackpadOnRight: Bool

    init(
        initialMode: SessionOrientationMode,
        initialTrackpadOnRight: Bool,
        isCurrentlyLandscape: Bool,
        onSave: @escaping (SessionOrientationMode, Bool) -> Void
    ) {
        self.initialMode = initialMode
        self.initialTrackpadOnRight = initialTrackpadOnRight
        self.isCurrentlyLandscape = isCurrentlyLandscape
        self.onSave = onSave
        _draftMode = State(initialValue: initialMode)
        _draftTrackpadOnRight = State(initialValue: initialTrackpadOnRight)
    }

    var body: some View {
        Form {
            Section {
                ForEach(SessionOrientationMode.allCases) { mode in
                    Button {
                        draftMode = mode
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: mode.icon)
                                .foregroundStyle(draftMode == mode ? Color.accentColor : .secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mode.label)
                                    .foregroundStyle(.primary)
                                Text(mode.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if draftMode == mode {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            } footer: {
                Text("Auto respects your iPhone\u{2019}s Control Center Orientation Lock.")
            }

            if draftMode == .landscape || (draftMode == .auto && isCurrentlyLandscape) {
                Section("Trackpad Side") {
                    Picker("Trackpad Side", selection: $draftTrackpadOnRight) {
                        Text("Left").tag(false)
                        Text("Right").tag(true)
                    }
                    .pickerStyle(.segmented)
                }
            }
        }
        .navigationTitle("Orientation")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") {
                    onSave(draftMode, draftTrackpadOnRight)
                }
                .fontWeight(.semibold)
            }
        }
    }
}

private struct UploadToMacView: View {
    let streamClient: StreamClient
    @Binding var destinationPath: String
    let isConnected: Bool
    let isSendingFile: Bool
    let onSendPhotoItem: (PhotosPickerItem) -> Void
    let onSendFileResult: (Result<URL, Error>) -> Void

    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showFileImporter = false

    private var destinationDisplayName: String {
        if destinationPath.isEmpty { return "Home (~)" }
        let parts = destinationPath.split(separator: "/")
        return parts.last.map(String.init) ?? destinationPath
    }

    var body: some View {
        Form {
            Section("Destination") {
                NavigationLink {
                    MacFolderPickerView(
                        streamClient: streamClient,
                        selectedPath: $destinationPath
                    )
                } label: {
                    HStack {
                        Label("Folder", systemImage: "folder")
                        Spacer()
                        Text(destinationDisplayName)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .disabled(!isConnected)
            }

            Section("Choose") {
                PhotosPicker(
                    selection: $selectedPhotoItem,
                    matching: .any(of: [.images, .videos]),
                    photoLibrary: .shared()
                ) {
                    Label("Photo or Video", systemImage: "photo.on.rectangle.angled")
                }
                .disabled(!isConnected || isSendingFile)

                Button {
                    showFileImporter = true
                } label: {
                    Label("File", systemImage: "doc")
                }
                .disabled(!isConnected || isSendingFile)
            }
        }
        .navigationTitle("Upload")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            selectedPhotoItem = nil
            onSendPhotoItem(newItem)
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item]
        ) { result in
            onSendFileResult(result)
        }
    }
}

private struct MacFolderPickerView: View {
    let streamClient: StreamClient
    @Binding var selectedPath: String

    @Environment(\.dismiss) private var dismiss
    @State private var currentPath = ""
    @State private var folders: [String] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""

    private let shortcuts: [(label: String, path: String, icon: String)] = [
        ("Home", "", "house"),
        ("Downloads", "Downloads", "arrow.down.circle"),
        ("Desktop", "Desktop", "menubar.dock.rectangle"),
        ("Documents", "Documents", "doc.text"),
        ("Pictures", "Pictures", "photo")
    ]

    private var displayCurrentPath: String {
        currentPath.isEmpty ? "~" : "~/\(currentPath)"
    }

    var body: some View {
        List {
            Section("Quick Shortcuts") {
                ForEach(shortcuts, id: \.path) { item in
                    Button {
                        Task { await load(path: item.path) }
                    } label: {
                        HStack {
                            Label(item.label, systemImage: item.icon)
                                .foregroundStyle(.primary)
                            Spacer()
                            if currentPath == item.path {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                                    .font(.footnote.weight(.semibold))
                            }
                        }
                    }
                }
            }

            Section {
                if !currentPath.isEmpty {
                    Button {
                        let parent = parentPath(of: currentPath)
                        Task { await load(path: parent) }
                    } label: {
                        Label("Up One Folder", systemImage: "arrow.up.left")
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    newFolderName = ""
                    showNewFolderAlert = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }

                if isLoading {
                    HStack {
                        ProgressView()
                            .controlSize(.small)
                        Text("Loading folders…")
                            .foregroundStyle(.secondary)
                    }
                } else if let errorMessage {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.orange)
                        Button("Retry") {
                            Task { await load(path: currentPath) }
                        }
                        .font(.subheadline.weight(.medium))
                    }
                } else if folders.isEmpty {
                    Text("No subfolders")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(folders, id: \.self) { folder in
                        let nextPath = currentPath.isEmpty ? folder : "\(currentPath)/\(folder)"
                        Button {
                            Task { await load(path: nextPath) }
                        } label: {
                            HStack {
                                Label(folder, systemImage: "folder.fill")
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            } header: {
                Text(displayCurrentPath)
                    .textCase(nil)
            }
        }
        .navigationTitle("Folder")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    selectedPath = currentPath
                    dismiss()
                }
            }
        }
        .alert("New Folder", isPresented: $showNewFolderAlert) {
            TextField("Folder name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let name = newFolderName
                Task { await createFolder(named: name) }
            }
        } message: {
            Text("Creates a folder inside \(displayCurrentPath).")
        }
        .task {
            await load(path: selectedPath)
        }
    }

    private func parentPath(of path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.dropLast().joined(separator: "/")
    }

    @MainActor
    private func load(path: String) async {
        isLoading = true
        errorMessage = nil
        do {
            let listing = try await streamClient.listDirectory(relativePath: path)
            currentPath = listing.currentPath
            folders = listing.folders
            errorMessage = listing.error
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    @MainActor
    private func createFolder(named name: String) async {
        isLoading = true
        errorMessage = nil
        do {
            let listing = try await streamClient.createDirectory(parentPath: currentPath, name: name)
            currentPath = listing.currentPath
            folders = listing.folders
            errorMessage = listing.error
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

private struct MacFileBrowserView: View {
    let streamClient: StreamClient
    let initialPath: String

    @State private var currentPath = ""
    @State private var folders: [String] = []
    @State private var files: [StreamCodec.DirFileEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var thumbnails: [String: UIImage] = [:]
    @State private var requestedThumbnails: Set<String> = []

    @State private var pendingDownloadFile: StreamCodec.DirFileEntry?
    @State private var pendingDownloadPath: String?
    @State private var pendingTrashTarget: (name: String, relativePath: String)?
    @State private var pendingRenameTarget: (name: String, relativePath: String)?
    @State private var renameInput = ""
    @State private var searchText = ""
    @State private var searchResults: [StreamCodec.SearchResultFile] = []
    @State private var searchFolders: [StreamCodec.SearchResultFolder] = []
    @State private var isSearching = false
    @State private var searchError: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var activeTask: Task<Void, Never>?
    @State private var transferBanner: (label: String, name: String, progress: Double)?
    @State private var statusToast: String?

    @State private var peekState: PeekPreviewState?
    @State private var exportingFileItem: SharedFileItem?

    private enum PeekPreviewState: Identifiable {
        case loading(path: String, name: String, size: UInt64, progress: Double)
        case ready(path: String, url: URL, name: String, size: UInt64)

        var id: String {
            switch self {
            case .loading(let path, _, _, _): return path
            case .ready(let path, _, _, _): return path
            }
        }
    }

    private static let previewableExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "bmp", "tiff",
        "mp4", "mov", "m4v", "pdf"
    ]

    private let shortcuts: [(label: String, path: String, icon: String)] = [
        ("Home", "", "house"),
        ("Downloads", "Downloads", "arrow.down.circle"),
        ("Desktop", "Desktop", "menubar.dock.rectangle"),
        ("Documents", "Documents", "doc.text"),
        ("Pictures", "Pictures", "photo")
    ]

    private var displayCurrentPath: String {
        currentPath.isEmpty ? "~" : "~/\(currentPath)"
    }

    private func relativePath(for file: StreamCodec.DirFileEntry) -> String {
        currentPath.isEmpty ? file.name : "\(currentPath)/\(file.name)"
    }

    var body: some View {
        ZStack {
            List {
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchResultsSection
                } else {
                    browseSections
                }
            }

            if let transferBanner {
                VStack {
                    HStack(spacing: 10) {
                        ProgressView(value: transferBanner.progress)
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            .tint(.white)
                        Text("\(transferBanner.label) \(transferBanner.name) • \(Int((transferBanner.progress * 100).rounded()))%")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Button {
                            cancelActiveTransfer()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.8))
                        }
                        .accessibilityLabel("Cancel download")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.88), in: Capsule())
                    .padding(.top, 12)
                    Spacer()
                }
                .transition(.opacity)
            } else if let statusToast {
                VStack {
                    Text(statusToast)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.88), in: Capsule())
                        .padding(.top, 12)
                    Spacer()
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }

            if let peekState {
                Color.black.opacity(0.68)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        closePeekPreview()
                    }
                    .transition(.opacity)

                peekCard(for: peekState)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 48)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: peekState?.id)
        .navigationTitle("Download")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search files on Mac")
        .onChange(of: searchText) { _, newValue in
            scheduleSearch(query: newValue)
        }
        .alert(
            "Download File?",
            isPresented: Binding(
                get: { pendingDownloadFile != nil },
                set: {
                    if !$0 {
                        pendingDownloadFile = nil
                        pendingDownloadPath = nil
                    }
                }
            ),
            presenting: pendingDownloadFile
        ) { file in
            Button("Cancel", role: .cancel) {}
            Button("Download") {
                startDirectDownload(file, relativePathOverride: pendingDownloadPath)
            }
        } message: { file in
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(clamping: file.size), countStyle: .file)
            Text("Download \"\(file.name)\" (\(sizeText)) to your iPhone?")
        }
        .alert(
            "Rename Item",
            isPresented: renameAlertPresented
        ) {
            TextField("New name", text: $renameInput)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("Cancel", role: .cancel) {
                pendingRenameTarget = nil
            }
            Button("Rename") {
                submitRename()
            }
        } message: {
            Text("Enter a new name for \"\(pendingRenameTarget?.name ?? "")\".")
        }
        .alert(
            "Move to Trash?",
            isPresented: trashAlertPresented
        ) {
            Button("Cancel", role: .cancel) {
                pendingTrashTarget = nil
            }
            Button("Move to Trash", role: .destructive) {
                submitTrash()
            }
        } message: {
            Text("\"\(pendingTrashTarget?.name ?? "")\" stays recoverable in your Mac's Trash.")
        }
        .sheet(item: $exportingFileItem) { item in
            DocumentExportSheet(
                url: item.url,
                onFinished: { saved in
                    exportingFileItem = nil
                    try? FileManager.default.removeItem(at: item.url)
                    if saved {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        showLocalToast("Saved to Files")
                    }
                }
            )
            .ignoresSafeArea()
        }
        .task {
            await load(path: initialPath)
        }
        .onDisappear {
            searchTask?.cancel()
            cancelActiveTransfer()
            closePeekPreview()
        }
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        if isSearching {
            Section("Search Results") {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Searching Mac…").foregroundStyle(.secondary)
                }
            }
        } else if let searchError {
            Section("Search Results") {
                Text(searchError)
                    .font(.subheadline)
                    .foregroundStyle(.orange)
            }
        } else if searchFolders.isEmpty && searchResults.isEmpty {
            Section("Search Results") {
                Text("No matching files or folders found.")
                    .foregroundStyle(.secondary)
            }
        } else {
            if !searchFolders.isEmpty {
                Section("Folders") {
                    ForEach(searchFolders) { folder in
                        let parentLabel = (folder.relativePath as NSString).deletingLastPathComponent
                        HStack(spacing: 12) {
                            Button {
                                openSearchFolder(folder.relativePath)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill")
                                        .foregroundStyle(.tint)
                                        .frame(width: 34, height: 34)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(folder.name)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(parentLabel.isEmpty ? "~" : "~/\(parentLabel)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            fileActionsMenu(name: folder.name, relativePath: folder.relativePath)
                        }
                    }
                }
            }

            if !searchResults.isEmpty {
                Section {
                    ForEach(searchResults) { item in
                        searchResultRow(for: item)
                    }
                } header: {
                    Text("Files")
                } footer: {
                    Text("Tap to download. Long-press to preview. Tap folder icon to open its location.")
                }
            }
        }
    }

    @ViewBuilder
    private func searchResultRow(for item: StreamCodec.SearchResultFile) -> some View {
        let fileEntry = StreamCodec.DirFileEntry(name: item.name, size: item.size)
        let folderPath = (item.relativePath as NSString).deletingLastPathComponent
        HStack(spacing: 10) {
            if let image = thumbnails[item.relativePath] {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                Image(systemName: "doc.fill")
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(folderPath.isEmpty ? "~" : "~/\(folderPath)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: item.size), countStyle: .file))
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                openSearchFolder(folderPath)
            } label: {
                Image(systemName: "folder")
                    .font(.subheadline)
                    .foregroundStyle(.tint)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show in folder")

            fileActionsMenu(name: item.name, relativePath: item.relativePath)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard activeTask == nil, peekState == nil else { return }
            pendingDownloadPath = item.relativePath
            pendingDownloadFile = fileEntry
        }
        .onLongPressGesture(minimumDuration: 0.35) {
            guard activeTask == nil, peekState == nil else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            startPeekPreview(fileEntry, relativePathOverride: item.relativePath)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Show Folder") {
                openSearchFolder(folderPath)
            }
            .tint(.blue)
        }
        .task(id: item.relativePath) {
            await loadThumbnailIfNeeded(fileName: item.name, relativePath: item.relativePath)
        }
    }

    private func openSearchFolder(_ folderPath: String) {
        searchTask?.cancel()
        searchText = ""
        searchResults = []
        searchFolders = []
        searchError = nil
        isSearching = false
        Task { await load(path: folderPath) }
    }

    private var renameAlertPresented: Binding<Bool> {
        Binding(
            get: { pendingRenameTarget != nil },
            set: { if !$0 { pendingRenameTarget = nil } }
        )
    }

    private var trashAlertPresented: Binding<Bool> {
        Binding(
            get: { pendingTrashTarget != nil },
            set: { if !$0 { pendingTrashTarget = nil } }
        )
    }

    private func submitRename() {
        guard let target = pendingRenameTarget else { return }
        let nextName = renameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingRenameTarget = nil
        guard !nextName.isEmpty else { return }
        Task { await runFileAction(.rename, relativePath: target.relativePath, newName: nextName) }
    }

    private func submitTrash() {
        guard let target = pendingTrashTarget else { return }
        pendingTrashTarget = nil
        Task { await runFileAction(.trash, relativePath: target.relativePath) }
    }

    private func fileActionsMenu(name: String, relativePath: String) -> some View {
        Menu {
            Button {
                renameInput = name
                pendingRenameTarget = (name: name, relativePath: relativePath)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button {
                Task { await runFileAction(.duplicate, relativePath: relativePath) }
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            Divider()
            Button(role: .destructive) {
                pendingTrashTarget = (name: name, relativePath: relativePath)
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Options for \(name)")
    }

    private func runFileAction(
        _ action: StreamCodec.FileManageAction,
        relativePath: String,
        newName: String? = nil
    ) async {
        do {
            let result = try await streamClient.manageMacFile(
                action: action,
                relativePath: relativePath,
                newName: newName
            )
            if result.ok {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showLocalToast(result.message)
                let trimmedSearch = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedSearch.isEmpty {
                    scheduleSearch(query: trimmedSearch)
                } else {
                    await load(path: currentPath)
                }
            } else {
                errorMessage = result.message
                showLocalToast(result.message)
            }
        } catch {
            errorMessage = error.localizedDescription
            showLocalToast(error.localizedDescription)
        }
    }

    @ViewBuilder
    private var browseSections: some View {
        Section("Quick Shortcuts") {
            ForEach(shortcuts, id: \.path) { item in
                Button {
                    Task { await load(path: item.path) }
                } label: {
                    HStack {
                        Label(item.label, systemImage: item.icon)
                            .foregroundStyle(.primary)
                        Spacer()
                        if currentPath == item.path {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.tint)
                                .font(.footnote.weight(.semibold))
                        }
                    }
                }
            }
        }

        Section {
            if !currentPath.isEmpty {
                Button {
                    let parent = currentPath.split(separator: "/").dropLast().joined(separator: "/")
                    Task { await load(path: parent) }
                } label: {
                    Label("Up One Folder", systemImage: "arrow.up.left")
                        .foregroundStyle(.secondary)
                }
            }

            if isLoading {
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading…")
                        .foregroundStyle(.secondary)
                }
            } else if let errorMessage {
                VStack(alignment: .leading, spacing: 6) {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                    Button("Retry") {
                        Task { await load(path: currentPath) }
                    }
                    .font(.subheadline.weight(.medium))
                }
            } else if folders.isEmpty && files.isEmpty {
                Text("Empty folder")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(folders, id: \.self) { folder in
                    let nextPath = currentPath.isEmpty ? folder : "\(currentPath)/\(folder)"
                    HStack {
                        Button {
                            Task { await load(path: nextPath) }
                        } label: {
                            HStack {
                                Label(folder, systemImage: "folder.fill")
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        fileActionsMenu(name: folder, relativePath: nextPath)
                    }
                }

                ForEach(files, id: \.self) { file in
                    let filePath = relativePath(for: file)
                    HStack(spacing: 12) {
                        if let image = thumbnails[filePath] {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 34, height: 34)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        } else {
                            Image(systemName: "doc.fill")
                                .foregroundStyle(.secondary)
                                .frame(width: 34, height: 34)
                        }
                        Text(file.name)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer()
                        Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: file.size), countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        fileActionsMenu(name: file.name, relativePath: filePath)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard activeTask == nil, peekState == nil else { return }
                        pendingDownloadPath = filePath
                        pendingDownloadFile = file
                    }
                    .onLongPressGesture(minimumDuration: 0.35) {
                        guard activeTask == nil, peekState == nil else { return }
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        startPeekPreview(file)
                    }
                    .task(id: filePath) {
                        await loadThumbnailIfNeeded(fileName: file.name, relativePath: filePath)
                    }
                }
            }
        } header: {
            Text(displayCurrentPath)
                .textCase(nil)
        } footer: {
            Text("Tap to download. Long-press to preview.")
        }
    }

    @ViewBuilder
    private func peekCard(for state: PeekPreviewState) -> some View {
        let meta: (path: String, name: String, size: UInt64) = {
            switch state {
            case .loading(let path, let name, let size, _):
                return (path, name, size)
            case .ready(let path, _, let name, let size):
                return (path, name, size)
            }
        }()

        VStack(spacing: 0) {
            ZStack {
                Color(uiColor: .tertiarySystemGroupedBackground)

                if let thumb = thumbnails[meta.path] {
                    Color.clear
                        .overlay {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .blur(radius: stateIsReady(state) ? 0 : 12)
                                .opacity(stateIsReady(state) ? 0 : 0.72)
                                .animation(.easeOut(duration: 0.22), value: stateIsReady(state))
                        }
                        .clipped()
                }

                switch state {
                case .loading(_, _, _, let progress):
                    VStack(spacing: 10) {
                        ProgressView(value: progress)
                            .progressViewStyle(.circular)
                            .controlSize(.regular)
                            .tint(.white)
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .transition(.opacity)

                case .ready(_, let url, let name, _):
                    InlineQuickLookView(url: url, title: name)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 360)
            .clipped()
            .animation(.easeOut(duration: 0.22), value: stateIsReady(state))

            Divider().overlay(Color.white.opacity(0.12))

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(meta.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: meta.size), countStyle: .file))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                switch state {
                case .loading:
                    Button("Cancel") {
                        closePeekPreview()
                    }
                    .font(.subheadline.weight(.medium))
                    .controlSize(.small)

                case .ready(_, let url, _, _):
                    Button {
                        let fileURL = url
                        // Transfer ownership of temp file out of peekState before clearing it.
                        peekState = nil
                        savePulledFile(url: fileURL)
                    } label: {
                        Text("Download")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 24, y: 12)
    }

    private func stateIsReady(_ state: PeekPreviewState) -> Bool {
        if case .ready = state { return true }
        return false
    }

    @MainActor
    private func load(path: String) async {
        isLoading = true
        errorMessage = nil
        do {
            let listing = try await streamClient.listDirectory(relativePath: path, includeFiles: true)
            currentPath = listing.currentPath
            folders = listing.folders
            files = listing.files ?? []
            errorMessage = listing.error
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    @MainActor
    private func loadThumbnailIfNeeded(fileName: String, relativePath: String) async {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard Self.previewableExtensions.contains(ext),
              !requestedThumbnails.contains(relativePath) else {
            return
        }
        requestedThumbnails.insert(relativePath)
        guard let data = await streamClient.fetchThumbnail(relativeFilePath: relativePath),
              let image = UIImage(data: data) else {
            return
        }
        thumbnails[relativePath] = image
    }

    private func scheduleSearch(query: String) {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchResults = []
            searchFolders = []
            searchError = nil
            isSearching = false
            return
        }
        guard trimmed.count >= 2 else {
            searchResults = []
            searchFolders = []
            searchError = "Enter at least 2 characters."
            isSearching = false
            return
        }
        isSearching = true
        searchError = nil
        searchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            do {
                let res = try await streamClient.searchFiles(query: trimmed)
                guard !Task.isCancelled else { return }
                searchResults = res.files
                searchFolders = res.folders ?? []
                searchError = res.error
            } catch {
                guard !Task.isCancelled else { return }
                searchError = error.localizedDescription
            }
            isSearching = false
        }
    }

    private func startPeekPreview(_ file: StreamCodec.DirFileEntry, relativePathOverride: String? = nil) {
        let path = relativePathOverride ?? relativePath(for: file)
        peekState = .loading(path: path, name: file.name, size: file.size, progress: 0)
        activeTask = Task { @MainActor in
            defer { activeTask = nil }
            do {
                let pulled = try await streamClient.pullFile(relativeFilePath: path) { name, progress in
                    if case .loading = peekState {
                        peekState = .loading(path: path, name: name, size: file.size, progress: progress)
                    }
                }
                guard peekState != nil else {
                    try? FileManager.default.removeItem(at: pulled.url)
                    return
                }
                withAnimation(.easeOut(duration: 0.22)) {
                    peekState = .ready(path: path, url: pulled.url, name: pulled.fileName, size: file.size)
                }
            } catch is CancellationError {
                peekState = nil
            } catch {
                peekState = nil
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showLocalToast(error.localizedDescription)
            }
        }
    }

    private func closePeekPreview() {
        if case .loading = peekState {
            activeTask?.cancel()
            activeTask = nil
            streamClient.cancelActiveTransfers()
        }
        if case .ready(_, let url, _, _) = peekState {
            try? FileManager.default.removeItem(at: url)
        }
        peekState = nil
    }

    private func startDirectDownload(_ file: StreamCodec.DirFileEntry, relativePathOverride: String? = nil) {
        let path = relativePathOverride ?? relativePath(for: file)
        transferBanner = ("Downloading", file.name, 0)
        activeTask = Task { @MainActor in
            defer {
                transferBanner = nil
                activeTask = nil
            }
            do {
                let pulled = try await streamClient.pullFile(relativeFilePath: path) { name, progress in
                    transferBanner = ("Downloading", name, progress)
                }
                savePulledFile(url: pulled.url)
            } catch is CancellationError {
                showLocalToast("Download cancelled")
            } catch {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                showLocalToast(error.localizedDescription)
            }
        }
    }

    private func cancelActiveTransfer() {
        guard activeTask != nil else { return }
        activeTask?.cancel()
        activeTask = nil
        streamClient.cancelActiveTransfers()
        transferBanner = nil
        showLocalToast("Download cancelled")
    }

    private func savePulledFile(url: URL) {
        let ext = url.pathExtension.lowercased()
        let utType = UTType(filenameExtension: ext)
        let isImage = utType?.conforms(to: .image) == true
        let isVideo = utType?.conforms(to: .movie) == true || utType?.conforms(to: .video) == true

        if isImage || isVideo {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    try? FileManager.default.removeItem(at: url)
                    DispatchQueue.main.async {
                        UINotificationFeedbackGenerator().notificationOccurred(.error)
                        showLocalToast("Allow Photos access in Settings to save.")
                    }
                    return
                }
                PHPhotoLibrary.shared().performChanges({
                    if isVideo {
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                    } else {
                        PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
                    }
                }) { success, error in
                    try? FileManager.default.removeItem(at: url)
                    DispatchQueue.main.async {
                        if success {
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            showLocalToast("Saved to Photos")
                        } else {
                            UINotificationFeedbackGenerator().notificationOccurred(.error)
                            showLocalToast(error?.localizedDescription ?? "Could not save to Photos.")
                        }
                    }
                }
            }
        } else {
            exportingFileItem = SharedFileItem(url: url, name: url.lastPathComponent)
        }
    }

    private func showLocalToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.15)) {
            statusToast = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            if statusToast == message {
                withAnimation(.easeInOut(duration: 0.2)) {
                    statusToast = nil
                }
            }
        }
    }
}

private struct InlineQuickLookView: UIViewControllerRepresentable {
    let url: URL
    let title: String

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url, title: title)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        let title: String

        init(url: URL, title: String) {
            self.url = url
            self.title = title
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            Item(url: url, title: title)
        }
    }

    private final class Item: NSObject, QLPreviewItem {
        let previewItemURL: URL?
        let previewItemTitle: String?

        init(url: URL, title: String) {
            self.previewItemURL = url
            self.previewItemTitle = title
        }
    }
}

private struct DocumentExportSheet: UIViewControllerRepresentable {
    let url: URL
    let onFinished: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinished: onFinished)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinished: (Bool) -> Void

        init(onFinished: @escaping (Bool) -> Void) {
            self.onFinished = onFinished
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinished(true)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinished(false)
        }
    }
}
