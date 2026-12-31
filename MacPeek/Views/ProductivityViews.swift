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
                        NavigationLink {
                            MacStorageView(streamClient: streamClient, isConnected: isConnected)
                        } label: {
                            statRow(
                                title: "Storage",
                                value: "\(formatGB(stats.diskFreeBytes)) free",
                                fraction: diskFrac,
                                tint: diskFrac > 0.9 ? .red : .teal
                            )
                        }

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

// MARK: - 24-Hour Clipboard Vault (Text, Links & Images)

struct MacClipboardView: View {
    let streamClient: StreamClient
    let isConnected: Bool

    private enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case text = "Text"
        case links = "Links"
        case images = "Images"
        var id: String { rawValue }
    }

    @State private var items: [StreamCodec.ClipboardHistoryItem] = []
    @State private var selectedFilter: Filter = .all
    @State private var searchText = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var copiedItemID: String?
    @State private var expandedItemIDs: Set<String> = []
    @State private var confirmClearAll = false
    @State private var detailItem: StreamCodec.ClipboardHistoryItem?
    @State private var imageCache: [String: UIImage] = [:]
    @State private var loadingImageIDs: Set<String> = []

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredItems: [StreamCodec.ClipboardHistoryItem] {
        items.filter { item in
            let matchesKind: Bool
            switch selectedFilter {
            case .all: matchesKind = true
            case .text: matchesKind = (item.kind == .text)
            case .links: matchesKind = (item.kind == .link)
            case .images: matchesKind = (item.kind == .image)
            }
            guard matchesKind else { return false }
            guard !trimmedQuery.isEmpty else { return true }
            if item.kind == .image {
                return "image".contains(trimmedQuery)
            }
            return (item.text ?? "").lowercased().contains(trimmedQuery)
        }
    }

    private func count(for filter: Filter) -> Int {
        switch filter {
        case .all: return items.count
        case .text: return items.filter { $0.kind == .text }.count
        case .links: return items.filter { $0.kind == .link }.count
        case .images: return items.filter { $0.kind == .image }.count
        }
    }

    var body: some View {
        ZStack {
            Color(white: 0.06).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    filterStrip

                    if let errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.9))
                            Spacer()
                        }
                        .padding(12)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.horizontal, 16)
                    }

                    if isLoading && items.isEmpty {
                        VStack(spacing: 10) {
                            ProgressView()
                                .tint(.white)
                            Text("Loading clipboard…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 56)
                    } else if filteredItems.isEmpty {
                        ContentUnavailableView(
                            trimmedQuery.isEmpty
                                ? (selectedFilter == .all ? "Nothing Copied Yet" : "No \(selectedFilter.rawValue) Yet")
                                : "No Matches",
                            systemImage: selectedFilter == .images ? "photo" : (selectedFilter == .links ? "link" : "doc.on.clipboard"),
                            description: Text(
                                trimmedQuery.isEmpty
                                    ? "Copy text, links, or images on your Mac and they'll stay here for 24 hours."
                                    : "Try a different search or filter."
                            )
                        )
                        .padding(.top, 40)
                    } else {
                        LazyVStack(spacing: 8) {
                            ForEach(filteredItems) { item in
                                clipboardCard(for: item)
                            }
                        }
                        .padding(.horizontal, 16)
                    }

                    Text("Auto-clears after 24 hours • Stored locally on your Mac")
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.top, 12)
                        .padding(.bottom, 24)
                }
                .padding(.top, 8)
            }
            .refreshable {
                await refresh()
            }
        }
        .navigationTitle("Clipboard")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search clipboard…")
        .autocorrectionDisabled()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    if !items.isEmpty {
                        Button(role: .destructive) {
                            confirmClearAll = true
                        } label: {
                            Label("Clear All History", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("Clipboard options")
            }
        }
        .alert("Clear all clipboard history?", isPresented: $confirmClearAll) {
            Button("Cancel", role: .cancel) {}
            Button("Clear All", role: .destructive) {
                streamClient.clearMacClipboardHistory()
                withAnimation(.snappy(duration: 0.2)) {
                    items.removeAll()
                    imageCache.removeAll()
                }
            }
        } message: {
            Text("This removes all saved items from the last 24 hours on your Mac.")
        }
        .sheet(item: $detailItem) { item in
            ClipboardItemDetailSheet(
                item: item,
                image: imageCache[item.id],
                onLoadImage: {
                    await loadImageIfNeeded(id: item.id)
                    return imageCache[item.id]
                },
                onCopy: { copyItem(item) },
                onDelete: {
                    deleteItem(item)
                    detailItem = nil
                }
            )
        }
        .task {
            await refresh()
        }
    }

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Filter.allCases) { filter in
                    let isSelected = (selectedFilter == filter)
                    let itemCount = count(for: filter)
                    Button {
                        withAnimation(.snappy(duration: 0.18)) {
                            selectedFilter = filter
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(filter.rawValue)
                                .font(.caption.weight(.semibold))
                            if itemCount > 0 {
                                Text("\(itemCount)")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(isSelected ? Color.black.opacity(0.65) : .secondary)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .foregroundStyle(isSelected ? .black : .white.opacity(0.88))
                        .background(
                            isSelected ? Color.white : Color.white.opacity(0.09),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func isLongText(_ item: StreamCodec.ClipboardHistoryItem) -> Bool {
        guard item.kind == .text, let text = item.text else { return false }
        return text.count > 95 || text.components(separatedBy: "\n").count > 2
    }

    private func clipboardCard(for item: StreamCodec.ClipboardHistoryItem) -> some View {
        let isCopied = (copiedItemID == item.id)
        let isExpanded = expandedItemIDs.contains(item.id)
        let accent = accentColor(for: item.kind)
        let canExpand = isLongText(item)

        return VStack(alignment: .leading, spacing: 7) {
            // Tappable copy region
            Button {
                copyItem(item)
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    // Compact meta row
                    HStack(spacing: 7) {
                        Label(badgeTitle(for: item.kind), systemImage: badgeIcon(for: item.kind))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.14), in: Capsule())

                        Text(shortRelativeTime(from: item.timestampUnix))
                            .font(.caption2)
                            .foregroundStyle(.secondary)

                        Spacer()

                        if isCopied {
                            Label("Copied", systemImage: "checkmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                                .transition(.opacity.combined(with: .scale(scale: 0.9)))
                        } else {
                            Image(systemName: "doc.on.doc")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.4))
                        }
                    }

                    // Compact content body
                    if item.kind == .image {
                        HStack(spacing: 10) {
                            Group {
                                if let img = imageCache[item.id] {
                                    Image(uiImage: img)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    ZStack {
                                        Color.white.opacity(0.06)
                                        ProgressView()
                                            .controlSize(.small)
                                            .tint(.white.opacity(0.7))
                                    }
                                    .task(id: item.id) {
                                        await loadImageIfNeeded(id: item.id)
                                    }
                                }
                            }
                            .frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Copied Image")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                if let w = item.imageWidth, let h = item.imageHeight {
                                    Text("\(w) × \(h)")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                    } else if item.kind == .link, let raw = item.text {
                        VStack(alignment: .leading, spacing: 2) {
                            if let host = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines))?.host {
                                Text(host)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            Text(raw)
                                .font(.caption2)
                                .foregroundStyle(.cyan.opacity(0.9))
                                .lineLimit(1)
                                .multilineTextAlignment(.leading)
                        }
                    } else {
                        Text(item.text ?? "")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(isExpanded ? nil : 2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if canExpand {
                HStack {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            if isExpanded {
                                expandedItemIDs.remove(item.id)
                            } else {
                                expandedItemIDs.insert(item.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(isExpanded ? "Show less" : "Show more")
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button("View all") {
                        detailItem = item
                    }
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
                .padding(.top, 1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isCopied ? Color.green.opacity(0.45) : Color.white.opacity(0.08), lineWidth: 1)
        )
        .contextMenu {
            Button {
                copyItem(item)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
            Button {
                detailItem = item
            } label: {
                Label("View Full", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Divider()
            Button(role: .destructive) {
                deleteItem(item)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func accentColor(for kind: StreamCodec.ClipboardItemKind) -> Color {
        switch kind {
        case .text: return .blue
        case .link: return .cyan
        case .image: return .purple
        }
    }

    private func badgeTitle(for kind: StreamCodec.ClipboardItemKind) -> String {
        switch kind {
        case .text: return "Text"
        case .link: return "Link"
        case .image: return "Image"
        }
    }

    private func badgeIcon(for kind: StreamCodec.ClipboardItemKind) -> String {
        switch kind {
        case .text: return "doc.text"
        case .link: return "link"
        case .image: return "photo"
        }
    }

    private func shortRelativeTime(from timestampUnix: UInt64) -> String {
        let elapsed = max(0, Int(Date().timeIntervalSince1970 - TimeInterval(timestampUnix)))
        if elapsed < 60 { return "Just now" }
        let mins = elapsed / 60
        if mins < 60 { return "\(mins)m ago" }
        let hours = mins / 60
        return "\(hours)h ago"
    }

    private func copyItem(_ item: StreamCodec.ClipboardHistoryItem) {
        if item.kind == .image {
            if let img = imageCache[item.id] {
                UIPasteboard.general.image = img
                markCopied(item.id)
            } else {
                Task {
                    await loadImageIfNeeded(id: item.id)
                    if let img = imageCache[item.id] {
                        UIPasteboard.general.image = img
                        markCopied(item.id)
                    }
                }
            }
        } else if let text = item.text {
            UIPasteboard.general.string = text
            markCopied(item.id)
        }
    }

    private func markCopied(_ id: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        withAnimation(.snappy(duration: 0.18)) {
            copiedItemID = id
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.2)) {
                    if copiedItemID == id {
                        copiedItemID = nil
                    }
                }
            }
        }
    }

    private func deleteItem(_ item: StreamCodec.ClipboardHistoryItem) {
        streamClient.deleteMacClipboardItem(id: item.id)
        withAnimation(.snappy(duration: 0.2)) {
            items.removeAll { $0.id == item.id }
        }
        imageCache.removeValue(forKey: item.id)
    }

    private func loadImageIfNeeded(id: String) async {
        guard imageCache[id] == nil, !loadingImageIDs.contains(id) else { return }
        loadingImageIDs.insert(id)
        defer { loadingImageIDs.remove(id) }
        if let data = await streamClient.fetchClipboardImage(id: id),
           let image = UIImage(data: data) {
            imageCache[id] = image
        }
    }

    private func refresh() async {
        guard isConnected else { return }
        isLoading = true
        errorMessage = nil
        do {
            let payload = try await streamClient.fetchClipboardHistory()
            items = payload.items
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

private struct ClipboardItemDetailSheet: View {
    let item: StreamCodec.ClipboardHistoryItem
    let image: UIImage?
    let onLoadImage: () async -> UIImage?
    let onCopy: () -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var loadedImage: UIImage?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if item.kind == .image {
                        if let img = loadedImage ?? image {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        } else {
                            ProgressView()
                                .frame(maxWidth: .infinity, minHeight: 200)
                                .task {
                                    loadedImage = await onLoadImage()
                                }
                        }
                    } else {
                        Text(item.text ?? "")
                            .font(.body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
            .background(Color(white: 0.06))
            .navigationTitle(item.kind == .image ? "Image" : (item.kind == .link ? "Link" : "Clipboard Text"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        onDelete()
                    } label: {
                        Image(systemName: "trash")
                    }
                    Button {
                        onCopy()
                        dismiss()
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Customizable Quick Mac Controls (Overlay Grid + Settings Customizer)

enum MacQuickControlTile: String, CaseIterable, Identifiable, Sendable {
    // Media & Power
    case volume
    case mute
    case previous
    case playPause
    case next
    case sleepDisplay
    case lockScreen
    case keepAwake
    // Files & Tools
    case upload
    case download
    case screenshot
    case apps
    case terminal
    case clipboard
    case system
    case storage
    // Display & Toggles
    case touchMode
    case macAudio
    case keyBar
    case fitScreen
    case hideTopBar
    case orientation
    case quality
    case cursor

    var id: String { rawValue }

    var label: String {
        switch self {
        case .volume: return "Volume Slider"
        case .mute: return "Mute"
        case .previous: return "Previous"
        case .playPause: return "Play / Pause"
        case .next: return "Next"
        case .sleepDisplay: return "Sleep Mac"
        case .lockScreen: return "Lock Mac"
        case .keepAwake: return "Keep Awake"
        case .upload: return "Upload"
        case .download: return "Download"
        case .screenshot: return "Screenshot"
        case .apps: return "Apps"
        case .terminal: return "Terminal"
        case .clipboard: return "Clipboard"
        case .system: return "System"
        case .storage: return "Storage"
        case .touchMode: return "Touch Mode"
        case .macAudio: return "Mac Audio"
        case .keyBar: return "Key Bar"
        case .fitScreen: return "Fit Screen"
        case .hideTopBar: return "Hide Bar"
        case .orientation: return "Orientation"
        case .quality: return "Quality"
        case .cursor: return "Cursor"
        }
    }

    var systemImage: String {
        switch self {
        case .volume: return "speaker.wave.2.fill"
        case .mute: return "speaker.slash.fill"
        case .previous: return "backward.fill"
        case .playPause: return "playpause.fill"
        case .next: return "forward.fill"
        case .sleepDisplay: return "moon.zzz.fill"
        case .lockScreen: return "lock.fill"
        case .keepAwake: return "cup.and.saucer.fill"
        case .upload: return "arrow.up.doc.fill"
        case .download: return "arrow.down.doc.fill"
        case .screenshot: return "camera.viewfinder"
        case .apps: return "square.grid.2x2.fill"
        case .terminal: return "terminal.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .system: return "gauge.with.dots.needle.33percent"
        case .storage: return "internaldrive.fill"
        case .touchMode: return "hand.point.up.left.fill"
        case .macAudio: return "headphones"
        case .keyBar: return "command"
        case .fitScreen: return "arrow.up.left.and.arrow.down.right"
        case .hideTopBar: return "chevron.up.circle.fill"
        case .orientation: return "rotate.right.fill"
        case .quality: return "speedometer"
        case .cursor: return "cursorarrow"
        }
    }

    var tint: Color {
        switch self {
        case .volume, .mute: return .blue
        case .previous, .playPause, .next: return .indigo
        case .sleepDisplay: return .purple
        case .lockScreen: return .red
        case .keepAwake: return .orange
        case .upload: return .blue
        case .download: return .green
        case .screenshot: return .pink
        case .apps: return .teal
        case .terminal: return .green
        case .clipboard: return .cyan
        case .system: return .orange
        case .storage: return .teal
        case .touchMode: return .purple
        case .macAudio: return .indigo
        case .keyBar: return .gray
        case .fitScreen: return .cyan
        case .hideTopBar: return .gray
        case .orientation: return .cyan
        case .quality: return .orange
        case .cursor: return .yellow
        }
    }

    static let defaultsStorageKey = "com.macpeek.controls.layout.v1"

    static let defaultEnabled: [MacQuickControlTile] = [
        .volume, .mute, .previous, .playPause, .next, .sleepDisplay, .lockScreen, .keepAwake, .screenshot
    ]

    static func decode(from raw: String) -> [MacQuickControlTile] {
        guard !raw.isEmpty else { return defaultEnabled }
        let parsed = raw
            .split(separator: ",")
            .compactMap { MacQuickControlTile(rawValue: String($0)) }
        var seen: Set<MacQuickControlTile> = []
        let deduped = parsed.filter { seen.insert($0).inserted }
        return deduped.isEmpty ? defaultEnabled : deduped
    }

    static func encode(_ tiles: [MacQuickControlTile]) -> String {
        tiles.map(\.rawValue).joined(separator: ",")
    }
}

struct MacControlsView: View {
    @AppStorage(MacQuickControlTile.defaultsStorageKey) private var layoutRaw = MacQuickControlTile.encode(MacQuickControlTile.defaultEnabled)
    @State private var enabledTiles: [MacQuickControlTile] = []

    private var availableTiles: [MacQuickControlTile] {
        MacQuickControlTile.allCases.filter { !enabledTiles.contains($0) }
    }

    var body: some View {
        List {
            Section {
                ForEach(enabledTiles) { tile in
                    HStack(spacing: 12) {
                        Image(systemName: tile.systemImage)
                            .foregroundStyle(tile.tint)
                            .frame(width: 24)
                        Text(tile.label)
                        Spacer()
                        Button {
                            remove(tile)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                                .foregroundStyle(.red.opacity(0.85))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(tile.label)")
                    }
                }
                .onMove { from, to in
                    enabledTiles.move(fromOffsets: from, toOffset: to)
                    save()
                }
            } header: {
                Text("Shown in Overlay")
            } footer: {
                Text("Tap the controls icon in the top bar while viewing your Mac to float this grid right over the display.")
            }

            if !availableTiles.isEmpty {
                Section("Add More Controls & Shortcuts") {
                    ForEach(availableTiles) { tile in
                        Button {
                            enabledTiles.append(tile)
                            save()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: tile.systemImage)
                                    .foregroundStyle(tile.tint)
                                    .frame(width: 24)
                                Text(tile.label)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "plus.circle.fill")
                                    .foregroundStyle(.green)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section {
                Button("Reset to Default Layout") {
                    enabledTiles = MacQuickControlTile.defaultEnabled
                    save()
                }
            }
        }
        .navigationTitle("Quick Controls")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                EditButton()
            }
        }
        .onAppear {
            enabledTiles = MacQuickControlTile.decode(from: layoutRaw)
        }
    }

    private func remove(_ tile: MacQuickControlTile) {
        guard enabledTiles.count > 1 else { return }
        enabledTiles.removeAll { $0 == tile }
        save()
    }

    private func save() {
        layoutRaw = MacQuickControlTile.encode(enabledTiles)
    }
}

struct MacQuickControlsOverlay: View {
    let streamClient: StreamClient
    let touchModeActive: Bool
    let macAudioActive: Bool
    let keyBarActive: Bool
    let onDismiss: () -> Void
    let onCustomize: () -> Void
    let onAction: (MacQuickControlTile) -> Void

    @AppStorage(MacQuickControlTile.defaultsStorageKey) private var layoutRaw = MacQuickControlTile.encode(MacQuickControlTile.defaultEnabled)
    @State private var volume: Double = 0.5
    @State private var isMuted = false
    @State private var supportsVolume = true
    @State private var confirmLock = false
    @State private var confirmSleep = false
    @State private var lastVolumeSendAt: CFAbsoluteTime = 0

    private var tiles: [MacQuickControlTile] {
        MacQuickControlTile.decode(from: layoutRaw)
    }

    private var buttonTiles: [MacQuickControlTile] {
        tiles.filter { $0 != .volume }
    }

    private let gridColumns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }

            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Text("Quick Controls")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        onDismiss()
                        onCustomize()
                    } label: {
                        Text("Edit")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Customize quick controls")

                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .accessibilityLabel("Close controls")
                }

                if tiles.contains(.volume) && supportsVolume {
                    HStack(spacing: 10) {
                        Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.subheadline)
                            .foregroundStyle(isMuted ? .red : .white)
                            .frame(width: 22)
                        Slider(
                            value: $volume,
                            in: 0...1,
                            onEditingChanged: { editing in
                                if !editing {
                                    streamClient.setMacVolume(volume: Float(volume), isMuted: isMuted)
                                }
                            }
                        )
                        .tint(.white)
                        .onChange(of: volume) { _, newValue in
                            let now = CFAbsoluteTimeGetCurrent()
                            if now - lastVolumeSendAt >= 0.08 {
                                lastVolumeSendAt = now
                                streamClient.setMacVolume(volume: Float(newValue), isMuted: isMuted)
                            }
                        }
                        Text("\(Int((volume * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: 42, alignment: .trailing)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if !buttonTiles.isEmpty {
                    ScrollView(showsIndicators: false) {
                        LazyVGrid(columns: gridColumns, spacing: 10) {
                            ForEach(buttonTiles) { tile in
                                Button {
                                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    handle(tile)
                                } label: {
                                    VStack(spacing: 7) {
                                        Image(systemName: icon(for: tile))
                                            .font(.title3.weight(.semibold))
                                            .foregroundStyle(isActive(tile) ? .white : tile.tint)
                                        Text(label(for: tile))
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 68)
                                    .background(
                                        isActive(tile) ? tile.tint.opacity(0.45) : Color.white.opacity(0.1),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(Color.white.opacity(isActive(tile) ? 0.35 : 0.12), lineWidth: 0.75)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 310)
                }
            }
            .padding(16)
            .frame(maxWidth: 336)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 22, y: 10)
            .padding(.horizontal, 20)
            .environment(\.colorScheme, .dark)
        }
        .alert("Lock your Mac screen?", isPresented: $confirmLock) {
            Button("Cancel", role: .cancel) {}
            Button("Lock Screen", role: .destructive) {
                streamClient.sendMacSystemAction(.lockScreen)
                onDismiss()
            }
        } message: {
            Text("If you have Face ID Unlock saved, you can unlock it right from MacPeek anytime.")
        }
        .alert("Put your Mac to sleep?", isPresented: $confirmSleep) {
            Button("Cancel", role: .cancel) {}
            Button("Sleep Mac", role: .destructive) {
                onDismiss()
                onAction(.sleepDisplay)
            }
        } message: {
            Text("This puts your entire Mac to sleep. You can wake it from home Wi-Fi with Wake-on-LAN or directly at your Mac — Tailscale can't wake it from outside.")
        }
        .task {
            if let state = try? await streamClient.fetchMacControlsState() {
                volume = Double(state.volume)
                isMuted = state.isMuted
                supportsVolume = state.supportsVolume
            }
        }
    }

    private func isActive(_ tile: MacQuickControlTile) -> Bool {
        switch tile {
        case .mute: return isMuted
        case .keepAwake: return streamClient.keepAwakeActive
        case .touchMode: return touchModeActive
        case .macAudio: return macAudioActive
        case .keyBar: return keyBarActive
        default: return false
        }
    }

    private func icon(for tile: MacQuickControlTile) -> String {
        if tile == .mute {
            return isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill"
        }
        return tile.systemImage
    }

    private func label(for tile: MacQuickControlTile) -> String {
        if tile == .mute { return isMuted ? "Muted" : "Mute" }
        if tile == .keepAwake { return streamClient.keepAwakeActive ? "Awake On" : "Keep Awake" }
        return tile.label
    }

    private func handle(_ tile: MacQuickControlTile) {
        switch tile {
        case .volume:
            break
        case .mute:
            isMuted.toggle()
            streamClient.setMacVolume(volume: Float(volume), isMuted: isMuted)
        case .previous:
            streamClient.sendMacMediaKey(.previous)
        case .playPause:
            streamClient.sendMacMediaKey(.playPause)
        case .next:
            streamClient.sendMacMediaKey(.next)
        case .sleepDisplay:
            confirmSleep = true
        case .lockScreen:
            confirmLock = true
        case .keepAwake:
            let next: UInt16 = streamClient.keepAwakeActive ? 0 : UInt16.max
            streamClient.setKeepAwake(durationMinutes: next)
        case .touchMode, .macAudio, .keyBar:
            onAction(tile)
        case .upload, .download, .screenshot, .apps, .terminal, .clipboard,
             .system, .storage, .fitScreen, .hideTopBar, .orientation, .quality, .cursor:
            onDismiss()
            onAction(tile)
        }
    }
}

// MARK: - Storage Breakdown & Safe Move to Trash

struct MacStorageView: View {
    let streamClient: StreamClient
    let isConnected: Bool

    @State private var breakdown: StreamCodec.StorageBreakdownPayload?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var pendingTrash: StreamCodec.StorageEntry?
    @State private var statusMessage: String?

    var body: some View {
        List {
            if let breakdown {
                let used = breakdown.totalDiskBytes >= breakdown.freeDiskBytes
                    ? breakdown.totalDiskBytes - breakdown.freeDiskBytes
                    : 0
                let frac = breakdown.totalDiskBytes > 0
                    ? Double(used) / Double(breakdown.totalDiskBytes)
                    : 0
                Section("Disk Space") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Available")
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: breakdown.freeDiskBytes), countStyle: .file))
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(frac > 0.9 ? .red : .teal)
                        }
                        ProgressView(value: min(max(frac, 0), 1))
                            .tint(frac > 0.9 ? .red : .teal)
                        Text("Used \(ByteCountFormatter.string(fromByteCount: Int64(clamping: used), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: Int64(clamping: breakdown.totalDiskBytes), countStyle: .file))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }

            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }

            Section {
                if isLoading && breakdown == nil {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Scanning biggest folders…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if let entries = breakdown?.entries, !entries.isEmpty {
                    ForEach(entries) { entry in
                        HStack(spacing: 12) {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill")
                                .foregroundStyle(entry.canTrash ? Color.accentColor : .secondary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.name)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                if let note = entry.note {
                                    Text(note)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text((entry.isPartial == true ? "~" : "") + ByteCountFormatter.string(fromByteCount: Int64(clamping: entry.sizeBytes), countStyle: .file))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if entry.canTrash {
                                Button("Trash", role: .destructive) {
                                    pendingTrash = entry
                                }
                            }
                        }
                    }
                } else if !isLoading {
                    Text("No large folders or files found.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Largest Items")
            } footer: {
                Text("Swipe left on a folder or item to move it safely to your Mac's Trash (recoverable — nothing is permanently deleted).")
            }
        }
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            await scan()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await scan() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading)
                .accessibilityLabel("Rescan storage")
            }
        }
        .alert(
            "Move \"\(pendingTrash?.name ?? "")\" to Trash?",
            isPresented: Binding(
                get: { pendingTrash != nil },
                set: { if !$0 { pendingTrash = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Move to Trash", role: .destructive) {
                guard let entry = pendingTrash else { return }
                pendingTrash = nil
                Task { await trash(entry) }
            }
        } message: {
            Text("It stays recoverable in your Mac's Trash until you empty Trash.")
        }
        .task {
            await scan()
        }
    }

    private func scan() async {
        guard isConnected else { return }
        isLoading = true
        errorMessage = nil
        do {
            breakdown = try await streamClient.fetchStorageBreakdown()
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func trash(_ entry: StreamCodec.StorageEntry) async {
        do {
            let result = try await streamClient.moveItemToTrash(path: entry.path)
            if result.ok {
                statusMessage = result.message
                await scan()
            } else {
                errorMessage = result.message
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
