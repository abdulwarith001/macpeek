import SwiftUI
import UIKit

struct TVRemoteView: View {
    let target: TVSessionTarget
    let savedStore: SavedTVStore
    var onSwitchToMac: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var client = EShareClient()
    @State private var helper = MacPeekHelperClient()
    @State private var helperPinInput = ""
    @State private var isWakingHelper = false
    @State private var wakeTask: Task<Void, Never>?
    @State private var helperApps: [TVAppInfo] = []
    @State private var isLoadingHelperApps = false
    @State private var appSearchText = ""

    @State private var mode: RemoteMode = .dpad
    @State private var mouseDriver: MouseDriver = .redCursor
    @State private var cursorSpeed: Double = 2.0
    @State private var showingSpeedSlider = false

    @State private var sliderVolume: Double = 0
    @State private var isDraggingVolume = false
    @State private var showingKeyboard = false
    @State private var showingPowerConfirm = false
    @State private var didPauseForBackground = false
    @State private var statusBanner: String?

    @State private var lastDragLocation: CGPoint?
    @State private var cursorX: CGFloat = EShareConstants.touchWidth / 2
    @State private var cursorY: CGFloat = EShareConstants.touchHeight / 2
    @State private var dragStartCursor: CGPoint?
    @State private var didDragCursor = false
    @State private var mouseKeepAliveTask: Task<Void, Never>?

    @Namespace private var tabNamespace

    private enum RemoteMode: String, CaseIterable, Identifiable {
        case dpad = "D-pad"
        case mouse = "Mouse"
        case apps = "Apps"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .dpad: return "dpad.fill"
            case .mouse: return "cursorarrow"
            case .apps: return "square.grid.2x2.fill"
            }
        }
    }

    private enum MouseDriver: String, CaseIterable, Identifiable {
        case redCursor = "Red Cursor"
        case eShareArrow = "EShare Arrow"
        var id: String { rawValue }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(white: 0.08), Color(white: 0.04)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 14) {
                topBar

                if let errorBannerText {
                    connectionBanner(errorBannerText)
                } else if let statusBanner {
                    Text(statusBanner)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.14), in: Capsule())
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

                modeTabBar

                Group {
                    switch mode {
                    case .dpad:
                        dpadSection
                    case .mouse:
                        mousePadSection
                    case .apps:
                        appsSection
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.snappy(duration: 0.2), value: mode)

                bottomDock
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 14)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            startConnection()
        }
        .onDisappear {
            wakeTask?.cancel()
            wakeTask = nil
            stopMouseKeepAlive()
            if mode == .mouse && mouseDriver == .eShareArrow {
                client.sendSwitchMode(0)
            }
            helper.hide()
            helper.disconnect()
            client.disconnect()
        }
        .onChange(of: client.volume) { _, newValue in
            guard let newValue, !isDraggingVolume else { return }
            sliderVolume = Double(newValue.current)
        }
        .onChange(of: mode) { oldMode, newMode in
            if oldMode == .mouse && newMode != .mouse {
                stopMouseKeepAlive()
                showingSpeedSlider = false
                if mouseDriver == .eShareArrow {
                    client.sendSwitchMode(0)
                } else {
                    helper.hide()
                }
            }
            if newMode == .mouse {
                if mouseDriver == .eShareArrow && client.state.isConnected {
                    startMouseKeepAlive()
                } else if mouseDriver == .redCursor {
                    if helper.state.isAuthenticated {
                        helper.show()
                    } else if let host = client.resolvedHost {
                        helper.connect(host: host)
                    }
                }
            } else if newMode == .apps {
                loadAllTVApps(force: false)
            }
        }
        .onChange(of: helper.state) { _, newState in
            if newState.isAuthenticated && helperApps.isEmpty {
                loadHelperApps(force: true)
            }
        }
        .onChange(of: mouseDriver) { oldDriver, newDriver in
            guard mode == .mouse else { return }
            if oldDriver == .eShareArrow && newDriver != .eShareArrow {
                stopMouseKeepAlive()
                client.sendSwitchMode(0)
            }
            if newDriver == .eShareArrow && client.state.isConnected {
                helper.hide()
                showingSpeedSlider = false
                startMouseKeepAlive()
            } else if newDriver == .redCursor {
                if helper.state.isAuthenticated {
                    helper.show()
                } else if let host = client.resolvedHost {
                    helper.connect(host: host)
                }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                stopMouseKeepAlive()
                if client.state.isConnected || client.state == .connecting {
                    didPauseForBackground = true
                    helper.disconnect()
                    client.disconnect()
                }
            case .active:
                if didPauseForBackground {
                    didPauseForBackground = false
                    startConnection()
                } else if case .unavailable = helper.state, let host = client.resolvedHost {
                    helper.connect(host: host)
                }
            default:
                break
            }
        }
        .sheet(isPresented: $showingKeyboard) {
            TVKeyboardSheet(client: client, helper: helper)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            "Send Power button to TV?",
            isPresented: $showingPowerConfirm,
            titleVisibility: .visible
        ) {
            Button("Toggle Power", role: .destructive) {
                tap(.power, style: .heavy)
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Top Bar

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                client.disconnect()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 38, height: 38)
                    .background(Color.white.opacity(0.09), in: Circle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Close TV Remote")

            VStack(alignment: .leading, spacing: 2) {
                Text(client.serverInfo?.name ?? target.displayName)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                    Text(statusText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
            }

            Spacer()

            if let onSwitchToMac {
                Button {
                    haptic(.light)
                    wakeTask?.cancel()
                    stopMouseKeepAlive()
                    helper.hide()
                    helper.disconnect()
                    client.disconnect()
                    onSwitchToMac()
                } label: {
                    Image(systemName: "laptopcomputer")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 38, height: 38)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel("Switch to Mac")
            }

            Button {
                showingPowerConfirm = true
            } label: {
                Image(systemName: "power")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.red.opacity(0.95))
                    .frame(width: 38, height: 38)
                    .background(Color.red.opacity(0.14), in: Circle())
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel("Power")

            Menu {
                if mouseDriver == .redCursor && helper.state.isAuthenticated {
                    Section("Cursor") {
                        Button {
                            helper.center()
                        } label: {
                            Label("Center Cursor", systemImage: "scope")
                        }
                    }
                } else if mouseDriver == .eShareArrow {
                    Section("Cursor") {
                        Button {
                            mouseDriver = .redCursor
                            if let host = client.resolvedHost {
                                helper.connect(host: host)
                            }
                        } label: {
                            Label("Switch to Red Cursor", systemImage: "cursorarrow")
                        }
                    }
                }

                Section("Navigation") {
                    Button {
                        tap(.pageUp)
                    } label: {
                        Label("Page Up", systemImage: "chevron.up.square")
                    }
                    Button {
                        tap(.pageDown)
                    } label: {
                        Label("Page Down", systemImage: "chevron.down.square")
                    }
                }

                Section("Connection") {
                    Button {
                        startConnection()
                    } label: {
                        Label("Reconnect", systemImage: "arrow.clockwise")
                    }
                    Button {
                        client.refreshVolume()
                    } label: {
                        Label("Refresh Volume", systemImage: "speaker.wave.2")
                    }
                    Button {
                        mode = .apps
                        loadAllTVApps(force: true)
                    } label: {
                        Label("Reload TV Apps", systemImage: "square.grid.2x2")
                    }
                    if let host = client.resolvedHost {
                        Text("TV IP: \(host)")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(width: 38, height: 38)
                    .background(Color.white.opacity(0.09), in: Circle())
            }
            .accessibilityLabel("More options")
        }
    }

    private var statusColor: Color {
        switch client.state {
        case .connected: return .green
        case .connecting: return .orange
        case .failed, .disconnected: return .red
        case .idle: return .gray
        }
    }

    private var statusText: String {
        switch client.state {
        case .connected:
            return client.resolvedHost ?? "Connected"
        case .connecting: return "Connecting…"
        case .disconnected: return "Disconnected"
        case .failed: return "Offline"
        case .idle: return "Idle"
        }
    }

    private var errorBannerText: String? {
        switch client.state {
        case .failed(let msg): return msg
        case .disconnected(let msg): return msg ?? "Connection lost."
        default: return nil
        }
    }

    private func connectionBanner(_ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(2)
            Spacer()
            Button("Retry") {
                startConnection()
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.16), in: Capsule())
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - Single Mode Tab Bar

    private var modeTabBar: some View {
        HStack(spacing: 4) {
            ForEach(RemoteMode.allCases) { item in
                let isSelected = mode == item
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        mode = item
                    }
                    haptic(.light)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon)
                            .font(.caption.weight(.semibold))
                        Text(item.rawValue)
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.5))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color.white.opacity(0.16))
                                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                                .matchedGeometryEffect(id: "modePill", in: tabNamespace)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Color.white.opacity(0.06), in: Capsule())
    }

    // MARK: - D-Pad Mode (Balanced Full-Space Ergonomics)

    private var dpadSection: some View {
        VStack(spacing: 16) {
            GeometryReader { geo in
                let dpadSize = min(max(220, min(geo.size.width - 10, geo.size.height - 16)), 336)
                let okSize = dpadSize * 0.37
                let arrowOffset = dpadSize * 0.34
                let arrowHitSize = dpadSize * 0.28

                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color(white: 0.19), Color(white: 0.11)],
                                center: .center,
                                startRadius: 24,
                                endRadius: dpadSize * 0.54
                            )
                        )
                        .frame(width: dpadSize, height: dpadSize)
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(0.09), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.35), radius: 24, y: 10)

                    // Directional touch zones
                    dpadArrowButton(systemName: "chevron.up", label: "Up", size: arrowHitSize, offsetY: -arrowOffset) {
                        tap(.dpadUp)
                    }
                    dpadArrowButton(systemName: "chevron.down", label: "Down", size: arrowHitSize, offsetY: arrowOffset) {
                        tap(.dpadDown)
                    }
                    dpadArrowButton(systemName: "chevron.left", label: "Left", size: arrowHitSize, offsetX: -arrowOffset) {
                        tap(.dpadLeft)
                    }
                    dpadArrowButton(systemName: "chevron.right", label: "Right", size: arrowHitSize, offsetX: arrowOffset) {
                        tap(.dpadRight)
                    }

                    // OK center disc
                    Button {
                        tap(.dpadCenter, style: .medium)
                    } label: {
                        Text("OK")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: okSize, height: okSize)
                            .background(
                                Circle()
                                    .fill(
                                        LinearGradient(
                                            colors: [Color(white: 0.26), Color(white: 0.19)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                                    .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
                            )
                            .overlay(
                                Circle()
                                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
                            )
                    }
                    .buttonStyle(PressScaleStyle())
                    .accessibilityLabel("OK")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // Compact thumb-reachable media & menu strip
            HStack(spacing: 10) {
                stripButton(icon: "line.3.horizontal", label: "Menu") {
                    tap(.menu)
                }
                stripButton(icon: "backward.fill", label: "Rewind") {
                    tap(.rewind)
                }
                stripButton(icon: "playpause.fill", label: "Play or Pause", emphasized: true) {
                    tap(.playPause, style: .medium)
                }
                stripButton(icon: "forward.fill", label: "Fast Forward") {
                    tap(.fastForward)
                }
            }
            .padding(6)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .padding(.bottom, 2)
    }

    private func dpadArrowButton(
        systemName: String,
        label: String,
        size: CGFloat,
        offsetX: CGFloat = 0,
        offsetY: CGFloat = 0,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.title2.weight(.bold))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .offset(x: offsetX, y: offsetY)
        .accessibilityLabel(label)
    }

    private func stripButton(
        icon: String,
        label: String,
        emphasized: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(emphasized ? .body.weight(.bold) : .subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(
                    emphasized ? Color.white.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }

    // MARK: - Mouse Mode (Full-Space Trackpad)

    private var mousePadSection: some View {
        VStack(spacing: 10) {
            if mouseDriver == .redCursor, case .needsPIN(let pinError) = helper.state {
                helperPinPrompt(error: pinError)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if mouseDriver == .redCursor, case .unavailable(let msg) = helper.state {
                helperUnavailableCard(message: msg)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geo in
                    let padWidth = max(1, geo.size.width)
                    let padHeight = max(1, geo.size.height)
                    let dotX = (cursorX / EShareConstants.touchWidth) * padWidth
                    let dotY = (cursorY / EShareConstants.touchHeight) * padHeight

                    ZStack {
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(white: 0.13), Color(white: 0.10)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 26, style: .continuous)
                                    .stroke(
                                        mouseDriver == .redCursor && helper.state.isAuthenticated
                                            ? Color.red.opacity(0.30)
                                            : Color.white.opacity(0.09),
                                        lineWidth: 1
                                    )
                            )

                        VStack(spacing: 8) {
                            Image(systemName: mouseDriver == .redCursor ? "cursorarrow.motionlines" : "cursorarrow.rays")
                                .font(.system(size: 30, weight: .light))
                                .foregroundStyle(mouseDriver == .redCursor ? Color.red.opacity(0.45) : .white.opacity(0.25))
                            Text(mouseStatusTitle)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.45))
                                .multilineTextAlignment(.center)
                            Text(mouseStatusSubtitle)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.26))
                                .multilineTextAlignment(.center)
                        }
                        .padding(.horizontal, 24)

                        if mouseDriver == .eShareArrow {
                            Circle()
                                .fill(Color.white.opacity(0.85))
                                .frame(width: 10, height: 10)
                                .shadow(color: .white.opacity(0.45), radius: 6)
                                .position(x: dotX, y: dotY)
                                .allowsHitTesting(false)
                        } else if helper.state.isAuthenticated {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 10, height: 10)
                                .overlay(Circle().stroke(Color.black, lineWidth: 1.5))
                                .position(x: helper.normalizedX * padWidth, y: helper.normalizedY * padHeight)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                switch mouseDriver {
                                case .redCursor:
                                    handleRedCursorDrag(value)
                                case .eShareArrow:
                                    handleEShareArrowDrag(value, padWidth: padWidth, padHeight: padHeight)
                                }
                            }
                            .onEnded { _ in
                                let wasTap = !didDragCursor
                                lastDragLocation = nil
                                dragStartCursor = nil
                                didDragCursor = false
                                if wasTap {
                                    haptic(.medium)
                                    if mouseDriver == .redCursor {
                                        performRedCursorClick()
                                    } else {
                                        client.sendMouseClick(x: cursorX, y: cursorY)
                                    }
                                } else if mouseDriver == .eShareArrow {
                                    client.sendMousePosition(x: cursorX, y: cursorY, force: true)
                                }
                            }
                    )
                }

                if showingSpeedSlider && mouseDriver == .redCursor {
                    HStack(spacing: 10) {
                        Text("Speed")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.65))
                        Slider(value: $cursorSpeed, in: 0.8...4.0, step: 0.2)
                            .tint(.red)
                        Text(String(format: "%.1f×", cursorSpeed))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(width: 34, alignment: .trailing)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }

                // Single clean thumb action row
                HStack(spacing: 10) {
                    Button {
                        haptic(.medium)
                        if mouseDriver == .redCursor {
                            performRedCursorClick()
                        } else {
                            client.sendMouseClick(x: cursorX, y: cursorY)
                        }
                    } label: {
                        Label("Click", systemImage: "cursorarrow.click")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(PressScaleStyle())

                    if mouseDriver == .redCursor {
                        Button {
                            withAnimation(.snappy(duration: 0.18)) {
                                showingSpeedSlider.toggle()
                            }
                            haptic(.light)
                        } label: {
                            Text(String(format: "%.1f×", cursorSpeed))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(showingSpeedSlider ? .white : .white.opacity(0.8))
                                .frame(width: 50, height: 46)
                                .background(
                                    showingSpeedSlider ? Color.red.opacity(0.32) : Color.white.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                )
                        }
                        .buttonStyle(PressScaleStyle())
                        .accessibilityLabel("Cursor speed")

                        Button {
                            haptic(.light)
                            performRedCursorScroll(dy: 180)
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(width: 46, height: 46)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(PressScaleStyle())
                        .accessibilityLabel("Scroll Up")

                        Button {
                            haptic(.light)
                            performRedCursorScroll(dy: -180)
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(width: 46, height: 46)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(PressScaleStyle())
                        .accessibilityLabel("Scroll Down")
                    } else {
                        Button {
                            haptic(.light)
                            cursorX = EShareConstants.touchWidth / 2
                            cursorY = EShareConstants.touchHeight / 2
                            client.sendMousePosition(x: cursorX, y: cursorY, force: true)
                        } label: {
                            Image(systemName: "scope")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 46, height: 46)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(PressScaleStyle())
                        .accessibilityLabel("Center Cursor")

                        Button {
                            haptic(.light)
                            mouseDriver = .redCursor
                            if let host = client.resolvedHost {
                                helper.connect(host: host)
                            }
                        } label: {
                            Text("Red")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.red)
                                .frame(width: 52, height: 46)
                                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(PressScaleStyle())
                        .accessibilityLabel("Switch back to Red Cursor")
                    }
                }
            }
        }
    }

    private var mouseStatusTitle: String {
        guard mouseDriver == .redCursor else {
            return "EShare Arrow Mode"
        }
        switch helper.state {
        case .authenticated: return "Drag to glide · Tap to click"
        case .connecting: return "Connecting to MacPeekTV…"
        case .needsPIN: return "Enter the PIN shown on your TV"
        case .unavailable(let msg): return msg
        case .idle: return "Waiting for TV connection…"
        }
    }

    private var mouseStatusSubtitle: String {
        guard mouseDriver == .redCursor else {
            return "Backup arrow active — tap Red to switch back"
        }
        switch helper.state {
        case .authenticated: return "Red cursor auto-hides after 6s idle"
        case .unavailable: return "Make sure MacPeekTV Accessibility is ON"
        default: return "Home Wi-Fi · port 8125"
        }
    }

    private func helperUnavailableCard(message: String) -> some View {
        let isRefused = message.localizedCaseInsensitiveContains("refused")
            || message.localizedCaseInsensitiveContains("error 61")
        return VStack(spacing: 14) {
            if isWakingHelper {
                ProgressView()
                    .tint(.red)
                    .scaleEffect(1.2)
                Text("Waking MacPeekTV…")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text("Re-enabling the red cursor on your TV automatically.")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
            } else {
                Image(systemName: "cursorarrow.motionlines")
                    .font(.system(size: 36))
                    .foregroundStyle(.red.opacity(0.85))
                Text(isRefused ? "Red Cursor is asleep" : "Red Cursor disconnected")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(isRefused
                     ? "Your TV paused MacPeekTV to free memory. Tap below to wake and reconnect automatically."
                     : message)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.65))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)

                HStack(spacing: 10) {
                    if client.state.isConnected {
                        Button {
                            wakeAndReconnectHelper()
                        } label: {
                            Label("Wake & Reconnect", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                    Button("Retry") {
                        if let host = client.resolvedHost {
                            helper.connect(host: host)
                        }
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }

                if client.state.isConnected {
                    Button("Use Backup EShare Arrow Instead") {
                        haptic(.light)
                        mouseDriver = .eShareArrow
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 4)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private func wakeAndReconnectHelper() {
        guard let host = client.resolvedHost else { return }
        wakeTask?.cancel()
        isWakingHelper = true
        client.launchApp(packageName: "xyz.enigmare.macpeektv")
        wakeTask = Task { @MainActor in
            for delayMs in [1300, 1500, 1800] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled else { break }
                helper.connect(host: host)
                try? await Task.sleep(for: .milliseconds(600))
                if helper.state.isAuthenticated {
                    break
                }
                if case .needsPIN = helper.state {
                    break
                }
            }
            isWakingHelper = false
        }
    }

    private func helperPinPrompt(error: String?) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "cursorarrow.click.badge.clock")
                .font(.system(size: 36))
                .foregroundStyle(.red)
            Text("Pair Red Cursor")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Enter the 4-digit PIN shown inside MacPeekTV on your TV screen.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)

            TextField("4-digit PIN", text: $helperPinInput)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.title2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
                .padding(.vertical, 10)
                .frame(width: 150)
                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onChange(of: helperPinInput) { _, newValue in
                    let digits = newValue.filter(\.isNumber)
                    if digits != newValue || digits.count > 4 {
                        helperPinInput = String(digits.prefix(4))
                    }
                }

            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Button("Connect Red Cursor") {
                helper.authenticate(pin: helperPinInput)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(helperPinInput.count != 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    private func handleRedCursorDrag(_ value: DragGesture.Value) {
        if hypot(value.translation.width, value.translation.height) > 5 {
            didDragCursor = true
        }
        guard let prev = lastDragLocation else {
            lastDragLocation = value.location
            return
        }
        let dx = (value.location.x - prev.x) * CGFloat(cursorSpeed) * 1.4
        let dy = (value.location.y - prev.y) * CGFloat(cursorSpeed) * 1.4
        lastDragLocation = value.location
        if abs(dx) > 0.2 || abs(dy) > 0.2 {
            helper.move(dx: dx, dy: dy)
        }
    }

    private func performRedCursorClick() {
        guard helper.state.isAuthenticated else { return }
        if client.state.isConnected {
            let x = helper.normalizedX * EShareConstants.touchWidth
            let y = helper.normalizedY * EShareConstants.touchHeight
            client.sendMouseClick(x: x, y: y)
        } else {
            helper.click()
        }
    }

    private func performRedCursorScroll(dy: CGFloat) {
        if client.state.isConnected {
            let x = helper.state.isAuthenticated
                ? helper.normalizedX * EShareConstants.touchWidth
                : EShareConstants.touchWidth / 2
            let y = helper.state.isAuthenticated
                ? helper.normalizedY * EShareConstants.touchHeight
                : EShareConstants.touchHeight / 2
            client.sendSwipe(x: x, y: y, dx: 0, dy: dy)
        } else {
            helper.scroll(dx: 0, dy: dy)
        }
    }

    private func handleEShareArrowDrag(_ value: DragGesture.Value, padWidth: CGFloat, padHeight: CGFloat) {
        if dragStartCursor == nil {
            dragStartCursor = CGPoint(x: cursorX, y: cursorY)
            didDragCursor = false
        }
        let dx = value.translation.width
        let dy = value.translation.height
        if hypot(dx, dy) > 6 {
            didDragCursor = true
        }
        guard let start = dragStartCursor else { return }
        let scaleX = (EShareConstants.touchWidth / padWidth) * 1.15
        let scaleY = (EShareConstants.touchHeight / padHeight) * 1.15
        let nextX = min(max(0, start.x + dx * scaleX), EShareConstants.touchWidth)
        let nextY = min(max(0, start.y + dy * scaleY), EShareConstants.touchHeight)
        cursorX = nextX
        cursorY = nextY
        client.sendMousePosition(x: nextX, y: nextY)
    }

    // MARK: - Apps Mode

    private var mergedApps: [TVAppInfo] {
        var byPackage: [String: TVAppInfo] = [:]
        for app in client.apps {
            byPackage[app.packageName] = app
        }
        for app in helperApps {
            if let existing = byPackage[app.packageName] {
                if existing.iconData.isEmpty && !app.iconData.isEmpty {
                    byPackage[app.packageName] = app
                }
            } else {
                byPackage[app.packageName] = app
            }
        }
        return byPackage.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private var filteredApps: [TVAppInfo] {
        let query = appSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return mergedApps }
        return mergedApps.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.packageName.localizedCaseInsensitiveContains(query)
        }
    }

    private var appsSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.white.opacity(0.45))
                TextField("Search apps…", text: $appSearchText)
                    .foregroundStyle(.white)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !appSearchText.isEmpty {
                    Button {
                        appSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .accessibilityLabel("Clear search")
                }
                Button {
                    loadAllTVApps(force: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .accessibilityLabel("Reload apps")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.08), in: Capsule())

            if !helper.state.isAuthenticated && !mergedApps.isEmpty {
                HStack(spacing: 8) {
                    Text("Some TV apps (like Prime Video) need MacPeekTV connected.")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer()
                    if client.state.isConnected {
                        Button("Wake") {
                            wakeAndReconnectHelper()
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 6)
            }

            if (client.isLoadingApps || isLoadingHelperApps) && mergedApps.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                    Text("Loading TV apps…")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                }
                Spacer()
            } else if let error = client.appsError, mergedApps.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                    Button("Try Again") {
                        loadAllTVApps(force: true)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
                Spacer()
            } else if filteredApps.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: mergedApps.isEmpty ? "square.grid.2x2" : "magnifyingglass")
                        .font(.title)
                        .foregroundStyle(.white.opacity(0.4))
                    Text(mergedApps.isEmpty
                         ? (client.state.isConnected || helper.state.isAuthenticated ? "No apps returned by TV." : "Connect to the TV to load its apps.")
                         : "No apps match \"\(appSearchText)\"")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.6))
                    if mergedApps.isEmpty {
                        Button("Reload Apps") {
                            loadAllTVApps(force: true)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 14)], spacing: 18) {
                        ForEach(filteredApps) { app in
                            Button {
                                haptic(.medium)
                                if helper.state.isAuthenticated {
                                    helper.launchApp(packageName: app.packageName)
                                } else {
                                    client.launchApp(packageName: app.packageName)
                                }
                                flashStatus("Opening \(app.name)…")
                            } label: {
                                VStack(spacing: 8) {
                                    appIcon(for: app)
                                    Text(app.name)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.9))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                }
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(PressScaleStyle())
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private func loadAllTVApps(force: Bool) {
        if client.state.isConnected {
            client.requestApps(force: force)
        }
        loadHelperApps(force: force)
    }

    private func loadHelperApps(force: Bool) {
        if !helper.state.isAuthenticated {
            if let host = client.resolvedHost {
                helper.connect(host: host)
            }
            return
        }
        guard (force || helperApps.isEmpty) && !isLoadingHelperApps else { return }
        isLoadingHelperApps = true
        Task {
            let fetched = await helper.fetchApps()
            if !fetched.isEmpty {
                helperApps = fetched
            }
            isLoadingHelperApps = false
        }
    }

    @ViewBuilder
    private func appIcon(for app: TVAppInfo) -> some View {
        if let uiImage = UIImage(data: app.iconData) {
            Image(uiImage: uiImage)
                .resizable()
                .scaledToFill()
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
        } else {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(Color.white.opacity(0.11))
                .frame(width: 60, height: 60)
                .overlay(
                    Image(systemName: "app.fill")
                        .foregroundStyle(.white.opacity(0.55))
                )
        }
    }

    // MARK: - Persistent Thumb Dock

    private var bottomDock: some View {
        VStack(spacing: 10) {
            // Compact volume capsule
            HStack(spacing: 10) {
                Button {
                    tap(.volumeMute)
                } label: {
                    Image(systemName: "speaker.slash.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(PressScaleStyle())
                .accessibilityLabel("Mute")

                Button {
                    haptic(.light)
                    client.stepVolume(by: -1)
                    if let current = client.volume?.current {
                        sliderVolume = Double(current)
                    }
                } label: {
                    Image(systemName: "minus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 26, height: 28)
                }
                .accessibilityLabel("Volume Down")

                Slider(
                    value: $sliderVolume,
                    in: 0...Double(client.volume?.max ?? 30),
                    step: 1
                ) { editing in
                    isDraggingVolume = editing
                    if !editing {
                        client.setVolume(Int(sliderVolume.rounded()), force: true)
                    }
                }
                .tint(.white)
                .onChange(of: sliderVolume) { _, newValue in
                    guard isDraggingVolume else { return }
                    client.setVolume(Int(newValue.rounded()))
                }

                Button {
                    haptic(.light)
                    client.stepVolume(by: 1)
                    if let current = client.volume?.current {
                        sliderVolume = Double(current)
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 26, height: 28)
                }
                .accessibilityLabel("Volume Up")

                Text("\(Int(sliderVolume.rounded()))")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 22, alignment: .trailing)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.07), in: Capsule())

            // Big comfortable 3-button nav row
            HStack(spacing: 10) {
                dockNavButton(icon: "arrow.uturn.backward", label: "Back") {
                    tap(.back)
                }
                dockNavButton(icon: "house.fill", label: "Home", emphasized: true) {
                    tap(.home, style: .medium)
                }
                dockNavButton(icon: "keyboard", label: "Type") {
                    showingKeyboard = true
                }
            }
        }
    }

    private func dockNavButton(
        icon: String,
        label: String,
        emphasized: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(.white)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(emphasized ? 0.85 : 0.6))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(
                emphasized ? Color.white.opacity(0.14) : Color.white.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(Color.white.opacity(emphasized ? 0.12 : 0.04), lineWidth: 0.5)
            )
        }
        .buttonStyle(PressScaleStyle())
    }

    // MARK: - Helpers

    private func startConnection() {
        client.connect(target: target) { resolvedHost in
            if let id = target.savedTVID {
                savedStore.markConnected(id: id, resolvedHost: resolvedHost)
            } else if let resolvedHost {
                savedStore.upsert(SavedTV(
                    name: target.displayName,
                    host: resolvedHost,
                    controlPort: target.controlPort,
                    bonjourServiceName: target.bonjourServiceName,
                    lastConnected: Date()
                ))
            }
            if let resolvedHost {
                helper.connect(host: resolvedHost)
            }
            if mode == .apps {
                loadAllTVApps(force: false)
            } else if mode == .mouse && mouseDriver == .eShareArrow {
                startMouseKeepAlive()
            }
        }
    }

    private func startMouseKeepAlive() {
        stopMouseKeepAlive()
        client.sendMousePosition(x: cursorX, y: cursorY, force: true)
        mouseKeepAliveTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, mode == .mouse, mouseDriver == .eShareArrow, client.state.isConnected else { break }
                client.sendMousePosition(x: cursorX, y: cursorY, force: true)
            }
        }
    }

    private func stopMouseKeepAlive() {
        mouseKeepAliveTask?.cancel()
        mouseKeepAliveTask = nil
    }

    private func tap(_ key: EShareKeyCode, style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        haptic(style)
        client.sendKey(key)
    }

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    private func flashStatus(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            statusBanner = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            if statusBanner == message {
                withAnimation(.easeInOut(duration: 0.2)) {
                    statusBanner = nil
                }
            }
        }
    }
}

private struct TVKeyboardSheet: View {
    let client: EShareClient
    let helper: MacPeekHelperClient

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isFocused: Bool
    @State private var text = ""
    @State private var feedback: String?
    @State private var isSending = false

    private var canSend: Bool {
        helper.state.isAuthenticated || client.state.isConnected
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                if helper.state.isAuthenticated {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("Works directly in Netflix, Chrome & Play Store — and auto-switches to TV key events for YouTube & Prime Video.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else if let info = client.serverInfo, !info.supportTextInput {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.orange)
                        Text("Using EShare key events (connect Red Cursor in the Mouse tab for full direct typing).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                HStack(spacing: 10) {
                    TextField("Type or dictate text for your TV…", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.send)
                        .focused($isFocused)
                        .onSubmit {
                            sendTypedText(andEnter: true)
                        }

                    Button("Send") {
                        sendTypedText(andEnter: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(text.isEmpty || !canSend || isSending)
                }

                HStack(spacing: 10) {
                    quickKey("Backspace", icon: "delete.left") {
                        if helper.state.isAuthenticated {
                            Task {
                                let res = await helper.backspace()
                                if !res.ok {
                                    if client.state.isConnected {
                                        client.sendKey(.del)
                                    } else if let err = res.error {
                                        feedback = err
                                    }
                                }
                            }
                        } else {
                            client.sendKey(.del)
                        }
                    }
                    quickKey("Space", icon: "space") {
                        if helper.state.isAuthenticated {
                            Task {
                                let res = await helper.sendText(" ")
                                if !res.ok && client.state.isConnected {
                                    client.sendKey(.space)
                                }
                            }
                        } else {
                            client.sendKey(.space)
                        }
                    }
                    quickKey("Enter", icon: "return") {
                        client.sendKey(.enter)
                    }
                    quickKey("Search", icon: "magnifyingglass") {
                        client.sendKey(.search)
                    }
                }

                if let feedback {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .padding()
            .navigationTitle("TV Keyboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                isFocused = true
            }
        }
    }

    private func quickKey(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.body)
                Text(label)
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
    }

    private func sendTypedText(andEnter: Bool) {
        let outgoing = text
        guard !outgoing.isEmpty else { return }
        if helper.state.isAuthenticated {
            isSending = true
            Task {
                let result = await helper.sendText(outgoing)
                isSending = false
                if result.ok {
                    if andEnter {
                        client.sendKey(.enter)
                    }
                    feedback = "Typed on TV\(andEnter ? " + Enter" : "")."
                    text = ""
                    return
                }
                // Custom in-app keyboards (e.g. YouTube TV, Prime Video) have no native EditText.
                // Fall back cleanly to hardware KEYEVENT codes when EShare is connected.
                if client.state.isConnected {
                    let keyResult = client.sendText(outgoing)
                    if andEnter {
                        client.sendKey(.enter)
                    }
                    if keyResult.skipped.isEmpty {
                        feedback = "Sent via TV key events (\(keyResult.sent) key\(keyResult.sent == 1 ? "" : "s"))\(andEnter ? " + Enter" : "")."
                    } else {
                        let skippedStr = String(keyResult.skipped)
                        feedback = "Sent via TV key events (\(keyResult.sent)) · skipped: \(skippedStr)"
                    }
                    text = ""
                } else {
                    feedback = result.error ?? "TV blocked direct text entry."
                }
            }
            return
        }
        let result = client.sendText(outgoing)
        if andEnter {
            client.sendKey(.enter)
        }
        if result.skipped.isEmpty {
            feedback = "Sent \(result.sent) key\(result.sent == 1 ? "" : "s")\(andEnter ? " + Enter" : "")."
        } else {
            let skippedStr = String(result.skipped)
            feedback = "Sent \(result.sent) key\(result.sent == 1 ? "" : "s") · skipped unsupported: \(skippedStr)"
        }
        text = ""
    }
}

private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .opacity(configuration.isPressed ? 0.78 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}
