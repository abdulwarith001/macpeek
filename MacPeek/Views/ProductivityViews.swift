import SwiftUI
import UIKit

// MARK: - 1. Native Mac Terminal (Face ID–Gated PTY Shell)

struct MacTerminalView: View {
    let streamClient: StreamClient
    let isConnected: Bool

    @Environment(\.scenePhase) private var scenePhase
    @State private var authState: AuthState = .locked
    @State private var outputText = ""
    @State private var commandText = ""
    @State private var commandHistory: [String] = []
    @State private var historyIndex: Int?
    @State private var shellClosedMessage: String?
    @State private var fontSize: CGFloat = 12.5
    @State private var isCopied = false
    @FocusState private var isInputFocused: Bool

    private enum AuthState {
        case locked
        case authenticating
        case unlocked
        case disabled(String)
        case failed(String)
    }

    var body: some View {
        Group {
            switch authState {
            case .locked, .authenticating:
                VStack(spacing: 16) {
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(.secondary)
                    Text("Terminal Requires Face ID")
                        .font(.headline)
                    Text("Unlocking opens a live shell on your Mac. It closes automatically when you leave this screen.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)

                    Button {
                        authenticateAndStart()
                    } label: {
                        Label(
                            isAuthenticating ? "Checking Face ID…" : "Unlock Terminal",
                            systemImage: "faceid"
                        )
                        .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isConnected || isAuthenticating)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

            case .disabled(let message):
                VStack(spacing: 14) {
                    Image(systemName: "slash.circle")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("Terminal Disabled")
                        .font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Text("Turn on \u{201C}Allow Remote Terminal\u{201D} in MacPeekHost on your Mac to use it.")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button("Try Again") {
                        authState = .unlocked
                        startShell()
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
                    .disabled(!isConnected)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

            case .failed(let message):
                VStack(spacing: 14) {
                    Image(systemName: "lock.slash")
                        .font(.system(size: 38))
                        .foregroundStyle(.orange)
                    Text("Terminal Locked")
                        .font(.headline)
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("Try Again") {
                        authenticateAndStart()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!isConnected)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

            case .unlocked:
                terminalBody
            }
        }
        .navigationTitle("Terminal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case .unlocked = authState {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = outputText
                        isCopied = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.5))
                            isCopied = false
                        }
                    } label: {
                        Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel("Copy output")
                    .disabled(outputText.isEmpty)

                    Menu {
                        Button("Restart Shell", systemImage: "arrow.clockwise") {
                            restartShell()
                        }
                        Button("Clear Output", systemImage: "trash") {
                            outputText = ""
                        }
                        Divider()
                        Button("Larger Text", systemImage: "textformat.size.larger") {
                            fontSize = min(18, fontSize + 1.5)
                        }
                        Button("Smaller Text", systemImage: "textformat.size.smaller") {
                            fontSize = max(9.5, fontSize - 1.5)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .onAppear {
            if case .locked = authState, isConnected {
                authenticateAndStart()
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .background else { return }
            if case .unlocked = authState {
                streamClient.closeTerminal()
            }
            streamClient.onTerminalOutput = nil
            streamClient.onTerminalClosed = nil
            outputText = ""
            commandText = ""
            commandHistory.removeAll()
            historyIndex = nil
            shellClosedMessage = nil
            authState = .locked
        }
        .onDisappear {
            if case .unlocked = authState {
                streamClient.closeTerminal()
            }
            streamClient.onTerminalOutput = nil
            streamClient.onTerminalClosed = nil
        }
    }

    private var isAuthenticating: Bool {
        if case .authenticating = authState { return true }
        return false
    }

    private var terminalBody: some View {
        VStack(spacing: 0) {
            // Vertical-only scroll so lines always start cleanly at the left edge and wrap to phone width.
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(outputText.isEmpty ? "Starting shell…" : outputText)
                            .font(.system(size: fontSize, design: .monospaced))
                            .foregroundStyle(Color(white: 0.92))
                            .textSelection(.enabled)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                        Color.clear
                            .frame(height: 1)
                            .id("terminal-bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(red: 0.04, green: 0.05, blue: 0.07))
                .onChange(of: outputText) { _, _ in
                    proxy.scrollTo("terminal-bottom", anchor: .bottom)
                }
            }

            if let shellClosedMessage {
                HStack {
                    Text(shellClosedMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Restart") {
                        restartShell()
                    }
                    .font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.14))
            }

            Divider().overlay(Color.white.opacity(0.12))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    quickKey("Ctrl+C") { sendControl(0x03) }
                    quickKey("Ctrl+D") { sendControl(0x04) }
                    quickKey("Tab") { sendControl(0x09) }
                    quickKey("Esc") { sendControl(0x1B) }
                    quickKey("↑") { stepHistory(older: true) }
                    quickKey("↓") { stepHistory(older: false) }
                    quickKey("Clear") {
                        outputText = ""
                        sendControl(0x0C)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
            }
            .background(Color(white: 0.1))

            HStack(spacing: 8) {
                TextField("Type command…", text: $commandText)
                    .font(.system(size: 14, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.send)
                    .focused($isInputFocused)
                    .onSubmit {
                        sendCommand()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Button {
                    sendCommand()
                } label: {
                    Image(systemName: "return")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38, height: 36)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .disabled(!isConnected)
                .accessibilityLabel("Run command")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(white: 0.08))
        }
    }

    private func quickKey(_ label: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            Text(label)
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func authenticateAndStart() {
        guard isConnected, !isAuthenticating else { return }
        authState = .authenticating
        Task { @MainActor in
            do {
                try await KeychainStore.authenticateBiometrics(
                    reason: "Confirm with Face ID to open a Mac Terminal session."
                )
                authState = .unlocked
                startShell()
            } catch KeychainError.authenticationCancelled {
                authState = .failed("Face ID was cancelled.")
            } catch {
                authState = .failed(error.localizedDescription)
            }
        }
    }

    private func startShell() {
        shellClosedMessage = nil
        streamClient.onTerminalOutput = { data in
            let raw = String(decoding: data, as: UTF8.self)
            guard !raw.isEmpty else { return }
            Self.appendTerminalOutput(raw, to: &outputText)
            if outputText.count > 80_000 {
                outputText.removeFirst(outputText.count - 60_000)
            }
        }
        streamClient.onTerminalClosed = { exitCode, message in
            if exitCode == -2 {
                outputText = ""
                commandText = ""
                shellClosedMessage = nil
                withAnimation(.easeInOut(duration: 0.18)) {
                    authState = .disabled(message)
                }
                return
            }
            shellClosedMessage = exitCode == 0 ? message : "\(message) (code \(exitCode))"
        }
        streamClient.openTerminal(cols: 48, rows: 28)
    }

    private func restartShell() {
        outputText = ""
        startShell()
    }

    private func sendCommand() {
        let cmd = commandText
        if !cmd.trimmingCharacters(in: .whitespaces).isEmpty {
            commandHistory.append(cmd)
            if commandHistory.count > 50 {
                commandHistory.removeFirst()
            }
        }
        historyIndex = nil
        commandText = ""
        streamClient.sendTerminalInput(Data((cmd + "\r").utf8))
    }

    private func sendControl(_ byte: UInt8) {
        streamClient.sendTerminalInput(Data([byte]))
    }

    private func stepHistory(older: Bool) {
        guard !commandHistory.isEmpty else { return }
        if older {
            let next = (historyIndex ?? commandHistory.count) - 1
            historyIndex = max(0, next)
            commandText = commandHistory[historyIndex!]
        } else if let current = historyIndex {
            let next = current + 1
            if next >= commandHistory.count {
                historyIndex = nil
                commandText = ""
            } else {
                historyIndex = next
                commandText = commandHistory[next]
            }
        }
    }

    /// Removes ANSI CSI/OSC color & cursor sequences and collapses carriage-return / backspace rewrites.
    static func stripANSI(_ raw: String) -> String {
        var out = ""
        appendTerminalOutput(raw, to: &out)
        return out
    }

    /// Applies a raw PTY chunk directly onto the live buffer so cross-packet `\x08` (backspace)
    /// and `\r` (carriage return) redraws overwrite cleanly (e.g. `"l"` + `"\x08ls"` → `"ls"`).
    static func appendTerminalOutput(_ raw: String, to output: inout String) {
        let bytes = Array(raw.utf8)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x1B {
                if i + 1 < bytes.count {
                    let next = bytes[i + 1]
                    if next == 0x5B {
                        // CSI: ESC [ params final
                        i += 2
                        let paramStart = i
                        while i < bytes.count && !(bytes[i] >= 0x40 && bytes[i] <= 0x7E) {
                            i += 1
                        }
                        if i < bytes.count {
                            let finalByte = bytes[i]
                            let paramStr = String(decoding: bytes[paramStart..<i], as: UTF8.self)
                            i += 1
                            // Handle cursor-back (CUB: ESC [ n D) by trimming up to n chars on current line.
                            if finalByte == 0x44 {
                                let count = Int(paramStr) ?? 1
                                for _ in 0..<max(1, count) {
                                    if let last = output.last, last != "\n" {
                                        output.removeLast()
                                    } else {
                                        break
                                    }
                                }
                            }
                        }
                        continue
                    } else if next == 0x5D {
                        // OSC: ESC ] ... terminated by BEL (0x07) or ST (ESC \)
                        i += 2
                        while i < bytes.count {
                            if bytes[i] == 0x07 {
                                i += 1
                                break
                            }
                            if bytes[i] == 0x1B && i + 1 < bytes.count && bytes[i + 1] == 0x5C {
                                i += 2
                                break
                            }
                            i += 1
                        }
                        continue
                    } else {
                        i += 2
                        continue
                    }
                }
                i += 1
                continue
            }
            if b == 0x08 {
                // Backspace (BS): erase previous char on current line.
                if let last = output.last, last != "\n" {
                    output.removeLast()
                }
                i += 1
                continue
            }
            if b == 0x0D {
                // Collapse CR+LF and CR+CR+LF (common zsh line ending) straight into a newline without wiping the line.
                var j = i + 1
                while j < bytes.count && bytes[j] == 0x0D {
                    j += 1
                }
                if j < bytes.count && bytes[j] == 0x0A {
                    output.append("\n")
                    i = j + 1
                    continue
                }
                // Trailing CR at end of chunk: ignore so it doesn't wipe a line before LF arrives in next packet.
                if j >= bytes.count {
                    i = j
                    continue
                }
                // Standalone CR followed by new text: rewind to start of current line so redraw overwrites cleanly.
                if let lastNewline = output.lastIndex(of: "\n") {
                    output.removeSubrange(output.index(after: lastNewline)..<output.endIndex)
                } else {
                    output.removeAll(keepingCapacity: true)
                }
                i = j
                continue
            }
            if b == 0x07 {
                i += 1
                continue
            }
            let start = i
            i += 1
            while i < bytes.count {
                let c = bytes[i]
                if c == 0x1B || c == 0x07 || c == 0x08 || c == 0x0D {
                    break
                }
                i += 1
            }
            output.append(String(decoding: bytes[start..<i], as: UTF8.self))
        }
    }
}

// MARK: - 2. All Mac Apps (Open & Installed Switcher + Launcher)

@MainActor
private enum MacAppIconCache {
    static var icons: [String: UIImage] = [:]
}

struct MacAppSwitcherView: View {
    let streamClient: StreamClient
    let isConnected: Bool
    var isPresentedAsSheet: Bool = false
    var onDidOpenApp: (() -> Void)? = nil

    @State private var apps: [StreamCodec.MacAppInfo] = []
    @State private var appIcons: [String: UIImage] = MacAppIconCache.icons
    @State private var requestedIcons: Set<String> = []
    @State private var openExpanded = true
    @State private var allExpanded = true
    @State private var searchText = ""
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var pendingForceQuit: StreamCodec.MacAppInfo?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    @Environment(\.dismiss) private var dismiss

    private var filteredApps: [StreamCodec.MacAppInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return apps }
        return apps.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.bundleID.localizedCaseInsensitiveContains(query)
        }
    }

    private var openApps: [StreamCodec.MacAppInfo] {
        filteredApps.filter(\.isRunning)
    }

    private var closedApps: [StreamCodec.MacAppInfo] {
        filteredApps.filter { !$0.isRunning }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            List {
                if isLoading && apps.isEmpty {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Loading Mac apps…").foregroundStyle(.secondary)
                    }
                } else if let errorMessage, apps.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(errorMessage).foregroundStyle(.orange)
                        Button("Retry") {
                            Task { await refresh() }
                        }
                    }
                } else if filteredApps.isEmpty {
                    Text(searchText.isEmpty ? "No apps found." : "No matching apps.")
                        .foregroundStyle(.secondary)
                } else {
                    if !openApps.isEmpty {
                        openAppsSection
                    }

                    if !closedApps.isEmpty {
                        closedAppsSection
                    }
                }
            }
            .refreshable {
                await refresh()
            }

            if let toastMessage {
                Text(toastMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.86), in: Capsule())
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle("Apps")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search apps")
        .toolbar {
            ToolbarItem(placement: isPresentedAsSheet ? .topBarLeading : .topBarTrailing) {
                Button {
                    Task { await refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(!isConnected)
                .accessibilityLabel("Refresh apps")
            }
            if isPresentedAsSheet {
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
        .alert(
            "Force Quit \(pendingForceQuit?.name ?? "App")?",
            isPresented: Binding(
                get: { pendingForceQuit != nil },
                set: { if !$0 { pendingForceQuit = nil } }
            ),
            presenting: pendingForceQuit
        ) { app in
            Button("Cancel", role: .cancel) {}
            Button("Force Quit", role: .destructive) {
                Task { await runAction(.forceQuit, on: app) }
            }
        } message: { _ in
            Text("Any unsaved changes in this app may be lost.")
        }
        .task {
            await refresh()
        }
        .onDisappear {
            toastTask?.cancel()
        }
    }

    private var isSearchingApps: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private var openAppsSection: some View {
        let expanded = isSearchingApps || openExpanded
        Section {
            if expanded {
                ForEach(openApps) { app in
                    appRow(app)
                }
            }
        } header: {
            sectionHeader("Open", count: openApps.count, expanded: expanded) {
                guard !isSearchingApps else { return }
                withAnimation(.snappy(duration: 0.2)) {
                    openExpanded.toggle()
                }
            }
        } footer: {
            if expanded {
                Text("Tap to switch right to it. Swipe left to quit or force quit.")
            }
        }
    }

    @ViewBuilder
    private var closedAppsSection: some View {
        let expanded = isSearchingApps || allExpanded
        Section {
            if expanded {
                ForEach(closedApps) { app in
                    appRow(app)
                }
            }
        } header: {
            sectionHeader("All Apps", count: closedApps.count, expanded: expanded) {
                guard !isSearchingApps else { return }
                withAnimation(.snappy(duration: 0.2)) {
                    allExpanded.toggle()
                }
            }
        } footer: {
            if expanded {
                Text("Tap any app to open it on your Mac.")
            }
        }
    }

    @ViewBuilder
    private func sectionHeader(_ title: String, count: Int, expanded: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Text("\(title) (\(count))")
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func appRow(_ app: StreamCodec.MacAppInfo) -> some View {
        HStack(spacing: 12) {
            Button {
                Task { await openOrActivate(app) }
            } label: {
                HStack(spacing: 12) {
                    ZStack(alignment: .bottomTrailing) {
                        if let icon = appIcons[app.bundleID] {
                            Image(uiImage: icon)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 34, height: 34)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                                .frame(width: 34, height: 34)
                                .overlay(
                                    Image(systemName: "app.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary.opacity(0.55))
                                )
                        }

                        if app.isRunning {
                            Circle()
                                .fill(app.isActive ? Color.green : Color.blue)
                                .frame(width: 10, height: 10)
                                .overlay(
                                    Circle().stroke(Color(uiColor: .secondarySystemGroupedBackground), lineWidth: 1.5)
                                )
                                .offset(x: 2, y: 2)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .foregroundStyle(.primary)
                            .fontWeight(app.isActive ? .semibold : .regular)
                            .lineLimit(1)
                        if app.isActive {
                            Text("Active")
                                .font(.caption)
                                .foregroundStyle(.green)
                        } else if app.isRunning {
                            Text("Open")
                                .font(.caption)
                                .foregroundStyle(.blue)
                        }
                    }

                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .task(id: app.bundleID) {
                await loadIconIfNeeded(bundleID: app.bundleID)
            }

            if app.isRunning {
                Menu {
                    Button {
                        Task { await openOrActivate(app) }
                    } label: {
                        Label("Bring to Front", systemImage: "macwindow.on.rectangle")
                    }
                    Button {
                        Task { await runAction(.quit, on: app) }
                    } label: {
                        Label("Quit", systemImage: "xmark.circle")
                    }
                    Button(role: .destructive) {
                        pendingForceQuit = app
                    } label: {
                        Label("Force Quit", systemImage: "exclamationmark.octagon")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Options for \(app.name)")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if app.isRunning {
                Button("Force Quit", role: .destructive) {
                    pendingForceQuit = app
                }
                Button("Quit") {
                    Task { await runAction(.quit, on: app) }
                }
                .tint(.orange)
            }
        }
    }

    @MainActor
    private func loadIconIfNeeded(bundleID: String) async {
        guard !bundleID.isEmpty,
              appIcons[bundleID] == nil,
              !requestedIcons.contains(bundleID) else {
            return
        }
        requestedIcons.insert(bundleID)
        guard let data = await streamClient.fetchAppIcon(bundleID: bundleID),
              let image = UIImage(data: data) else {
            return
        }
        MacAppIconCache.icons[bundleID] = image
        appIcons[bundleID] = image
    }

    private func refresh() async {
        guard isConnected else {
            errorMessage = "Not connected to Mac."
            isLoading = false
            return
        }
        isLoading = true
        errorMessage = nil
        do {
            apps = try await streamClient.listApps()
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func openOrActivate(_ app: StreamCodec.MacAppInfo) async {
        do {
            let result: (ok: Bool, message: String)
            if app.isRunning && app.pid > 0 {
                result = try await streamClient.performAppAction(.activate, pid: app.pid)
            } else {
                result = try await streamClient.launchApp(bundleID: app.bundleID)
            }
            if result.ok {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                if let onDidOpenApp {
                    onDidOpenApp()
                } else {
                    dismiss()
                }
            } else {
                showToast(result.message)
            }
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func runAction(_ action: StreamCodec.AppActionKind, on app: StreamCodec.MacAppInfo) async {
        do {
            let result = try await streamClient.performAppAction(action, pid: app.pid)
            showToast(result.message)
            try? await Task.sleep(for: .milliseconds(400))
            await refresh()
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.snappy(duration: 0.2)) {
            toastMessage = text
        }
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                toastMessage = nil
            }
        }
    }
}

// MARK: - 3. System Monitor (CPU, Memory, Disk, Battery & Grouped Apps)

struct MacSystemMonitorView: View {
    let streamClient: StreamClient
    let isConnected: Bool

    @State private var stats: StreamCodec.SystemStatsPayload?
    @State private var showBackground = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var pendingForceQuit: StreamCodec.MacProcessInfo?
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .bottom) {
            List {
                if isLoading && stats == nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Reading Mac stats…").foregroundStyle(.secondary)
                    }
                } else if let errorMessage, stats == nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(errorMessage).foregroundStyle(.orange)
                        Button("Retry") {
                            Task { await fetchStats() }
                        }
                    }
                } else if let stats {
                    let visibleProcesses = showBackground
                        ? stats.topProcesses
                        : stats.topProcesses.filter(\.isGUI)

                    Section("Overview") {
                        statRow(
                            title: "CPU",
                            value: String(format: "%.0f%%", stats.cpuPercent),
                            fraction: Double(stats.cpuPercent) / 100.0,
                            tint: stats.cpuPercent > 80 ? .red : .purple
                        )

                        let memFrac = stats.memoryTotalBytes > 0
                            ? Double(stats.memoryUsedBytes) / Double(stats.memoryTotalBytes)
                            : 0
                        statRow(
                            title: "Memory",
                            value: "\(formatGB(stats.memoryUsedBytes)) / \(formatGB(stats.memoryTotalBytes))",
                            fraction: memFrac,
                            tint: memFrac > 0.85 ? .orange : .blue
                        )

                        let diskUsed = stats.diskTotalBytes >= stats.diskFreeBytes
                            ? stats.diskTotalBytes - stats.diskFreeBytes
                            : 0
                        let diskFrac = stats.diskTotalBytes > 0
                            ? Double(diskUsed) / Double(stats.diskTotalBytes)
                            : 0
                        statRow(
                            title: "Storage",
                            value: "\(formatGB(stats.diskFreeBytes)) free",
                            fraction: diskFrac,
                            tint: diskFrac > 0.9 ? .red : .teal
                        )

                        if let battery = stats.batteryPercent {
                            HStack {
                                Label(
                                    stats.isCharging ? "Battery (Charging)" : (stats.isPluggedIn ? "Battery (Plugged In)" : "Battery"),
                                    systemImage: stats.isCharging ? "battery.100percent.bolt" : "battery.75percent"
                                )
                                Spacer()
                                Text("\(battery)%")
                                    .font(.subheadline.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(battery <= 15 && !stats.isCharging ? .red : .primary)
                            }
                        }
                    }

                    Section {
                        if visibleProcesses.isEmpty {
                            Text("No heavy apps right now.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(visibleProcesses) { proc in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(proc.name)
                                            .lineLimit(1)
                                        if proc.isGUI {
                                            if proc.helperCount > 0 {
                                                Text("App • \(proc.helperCount) helper\(proc.helperCount == 1 ? "" : "s")")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            } else {
                                                Text("App")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        } else {
                                            Text("Background • PID \(proc.pid)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: proc.memoryBytes), countStyle: .memory))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("Force Quit", role: .destructive) {
                                        pendingForceQuit = proc
                                    }
                                }
                            }
                        }

                        Toggle("Show Background Processes", isOn: $showBackground)
                            .font(.subheadline)
                    } header: {
                        Text("Memory Usage")
                    } footer: {
                        Text("Helper tabs are grouped under their app. Swipe left to force quit.")
                    }
                }
            }
            .refreshable {
                await fetchStats()
            }

            if let toastMessage {
                Text(toastMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.86), in: Capsule())
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle("System")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            while !Task.isCancelled {
                await fetchStats()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .alert(
            "Force Quit \(pendingForceQuit?.name ?? "App")?",
            isPresented: Binding(
                get: { pendingForceQuit != nil },
                set: { if !$0 { pendingForceQuit = nil } }
            ),
            presenting: pendingForceQuit
        ) { proc in
            Button("Cancel", role: .cancel) {}
            Button("Force Quit", role: .destructive) {
                Task { await forceQuit(proc) }
            }
        } message: { _ in
            Text("The app or process will stop immediately and any unsaved work may be lost.")
        }
        .onDisappear {
            toastTask?.cancel()
        }
    }

    private func statRow(title: String, value: String, fraction: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(value)
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: min(1.0, max(0.0, fraction)))
                .tint(tint)
        }
        .padding(.vertical, 2)
    }

    private func formatGB(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    private func fetchStats() async {
        guard isConnected else {
            errorMessage = "Not connected to Mac."
            isLoading = false
            return
        }
        do {
            stats = try await streamClient.fetchSystemStats()
            errorMessage = nil
        } catch {
            if stats == nil {
                errorMessage = error.localizedDescription
            }
        }
        isLoading = false
    }

    private func forceQuit(_ proc: StreamCodec.MacProcessInfo) async {
        do {
            let result = try await streamClient.performAppAction(.forceQuit, pid: proc.pid)
            toastTask?.cancel()
            withAnimation(.snappy(duration: 0.2)) {
                toastMessage = result.message
            }
            toastTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.0))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.22)) {
                    toastMessage = nil
                }
            }
            try? await Task.sleep(for: .milliseconds(350))
            await fetchStats()
        } catch {
            toastMessage = error.localizedDescription
        }
    }
}

// MARK: - 4. Keep Mac Awake ("Caffeinate")

struct KeepMacAwakeView: View {
    let streamClient: StreamClient
    let isConnected: Bool

    private struct Option: Identifiable {
        let minutes: UInt16
        let title: String
        let subtitle: String
        var id: UInt16 { minutes }
    }

    private let options: [Option] = [
        Option(minutes: 0, title: "Off", subtitle: "Let your Mac sleep normally."),
        Option(minutes: 30, title: "30 Minutes", subtitle: "Stay awake for half an hour."),
        Option(minutes: 60, title: "1 Hour", subtitle: "Stay awake for one hour."),
        Option(minutes: 120, title: "2 Hours", subtitle: "Stay awake for two hours."),
        Option(minutes: UInt16.max, title: "Until I Turn Off", subtitle: "Keep Mac awake indefinitely.")
    ]

    @State private var selectedMinutes: UInt16 = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                ForEach(options) { option in
                    Button {
                        selectedMinutes = option.minutes
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.title)
                                    .foregroundStyle(.primary)
                                Text(option.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if selectedMinutes == option.minutes {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            } footer: {
                if streamClient.keepAwakeActive {
                    if let expires = streamClient.keepAwakeExpiresAt {
                        Text("Currently keeping your Mac awake until \(expires.formatted(date: .omitted, time: .shortened)).")
                    } else {
                        Text("Currently keeping your Mac awake until turned off.")
                    }
                } else {
                    Text("Useful for long builds, uploads, or downloads when you step away.")
                }
            }
        }
        .navigationTitle("Keep Mac Awake")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Save") {
                    streamClient.setKeepAwake(durationMinutes: selectedMinutes)
                    dismiss()
                }
                .fontWeight(.semibold)
                .disabled(!isConnected)
            }
        }
        .onAppear {
            if streamClient.keepAwakeActive {
                if let expires = streamClient.keepAwakeExpiresAt {
                    let remaining = max(1, Int((expires.timeIntervalSinceNow / 60).rounded()))
                    if remaining <= 45 { selectedMinutes = 30 }
                    else if remaining <= 90 { selectedMinutes = 60 }
                    else { selectedMinutes = 120 }
                } else {
                    selectedMinutes = UInt16.max
                }
            } else {
                selectedMinutes = 0
            }
        }
    }
}
