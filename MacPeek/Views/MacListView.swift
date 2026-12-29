import Network
import SwiftUI
import UIKit

struct ActiveSessionTarget: Identifiable {
    let id = UUID()
    let displayName: String
    let endpoint: NWEndpoint?
    let host: String?
    let port: UInt16
    let savedMacID: UUID?
    let authMode: StreamAuthMode
    let saveDeviceAfterPairing: Bool
    let bonjourServiceName: String?
}

struct MacListView: View {
    @Environment(SavedMacStore.self) private var savedStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var bonjour = BonjourBrowser()
    @State private var savedTVStore = SavedTVStore()
    @State private var tvDiscovery = TVDiscovery()

    @State private var pendingPrompt: PendingConnectionPrompt?
    @State private var activeSession: ActiveSessionTarget?
    @State private var activeTVTarget: TVSessionTarget?
    @State private var showingAddManual = false
    @State private var showingSetupGuide = false
    @State private var showingTVRemote = false
    @State private var editingMac: SavedMac?
    @State private var alertMessage: String?
    @State private var wakingMacID: UUID?
    @State private var wakeTask: Task<Void, Never>?
    @State private var isNetworkAvailable = true
    @State private var pathMonitor: NWPathMonitor?
    @State private var tvReachability: [UUID: Bool] = [:]
    @State private var tvProbeTask: Task<Void, Never>?

    private var unpairedDiscovered: [DiscoveredMac] {
        bonjour.discovered.filter { item in
            matchedSavedMac(for: item) == nil
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !savedStore.macs.isEmpty {
                    Section {
                        ForEach(savedStore.macs) { mac in
                            Button {
                                connectToSavedMac(mac)
                            } label: {
                                savedMacRow(mac)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    savedStore.delete(mac)
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                                Button {
                                    editingMac = mac
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                .tint(.blue)
                                if !mac.normalizedWakeAddresses.isEmpty {
                                    Button {
                                        wakeMac(mac)
                                    } label: {
                                        Label("Wake", systemImage: "power")
                                    }
                                    .tint(.orange)
                                }
                            }
                        }
                    } header: {
                        Text("Paired Macs")
                    } footer: {
                        if hasOfflinePairedMac {
                            if let firstOffline = savedStore.macs.first(where: { $0.bonjourServiceName != nil && bonjour.matches(serviceName: $0.bonjourServiceName, savedName: $0.name) == nil }),
                               !firstOffline.normalizedWakeAddresses.isEmpty {
                                Text(bonjour.isRefreshing || bonjour.state == .searching
                                     ? "Searching local Wi-Fi… Tap Wake to try waking a sleeping Mac."
                                     : "Offline — tap Wake to send a Wake-on-LAN signal (best over Ethernet or light sleep), or make sure MacPeek Host is open.")
                            } else {
                                Text(bonjour.isRefreshing || bonjour.state == .searching
                                     ? "Searching local Wi-Fi… Make sure MacPeek Host is open on your Mac."
                                     : "Offline — connect once while your Mac is awake to learn its address for Wake-on-LAN. Make sure MacPeek Host is open on the same Wi-Fi.")
                            }
                        }
                    }
                }

                if !savedTVStore.tvs.isEmpty {
                    Section("TVs") {
                        ForEach(savedTVStore.tvs) { tv in
                            Button {
                                openSavedTV(tv)
                            } label: {
                                savedTVRow(tv)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    savedTVStore.delete(tv)
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                            }
                        }
                    }
                }

                if shouldShowNearbySection {
                    Section {
                        discoveredContent
                    } header: {
                        HStack {
                            Text("Nearby Macs")
                            Spacer()
                            if bonjour.state == .searching {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    } footer: {
                        if !unpairedDiscovered.isEmpty {
                            Text("Tap your Mac above, then click Pair New Device in MacPeek Host on your Mac to show its QR code.")
                        }
                    }
                }

                if savedStore.macs.isEmpty && unpairedDiscovered.isEmpty {
                    Section("Quick Setup") {
                        onboardingSteps
                    }
                }

                Section {
                    Button {
                        showingSetupGuide = true
                    } label: {
                        Label("Setup Guide & Remote Access", systemImage: "questionmark.circle")
                            .font(.subheadline)
                    }
                }
            }
            .navigationTitle("MacPeek")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        bonjour.start(userInitiated: true)
                        tvDiscovery.start(userInitiated: true)
                        probeSavedTVs()
                    } label: {
                        if bonjour.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(bonjour.isRefreshing)
                    .accessibilityLabel("Rescan Wi-Fi")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        pendingPrompt = PendingConnectionPrompt(
                            displayName: "Scan MacPeek QR Code",
                            subtitle: "Point at the QR code in MacPeek Host on your Mac.",
                            endpoint: nil,
                            host: nil,
                            port: StreamConstants.defaultPort,
                            bonjourServiceName: nil,
                            existingMac: nil,
                            errorMessage: nil
                        )
                    } label: {
                        Image(systemName: "qrcode.viewfinder")
                    }
                    .accessibilityLabel("Scan QR code to pair Mac")
                    Button {
                        showingTVRemote = true
                    } label: {
                        Image(systemName: "tv")
                    }
                    .accessibilityLabel("TV Remote")
                    Button {
                        showingAddManual = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add Mac manually")
                }
            }
            .onAppear {
                savedTVStore.reload()
                startNetworkMonitor()
                bonjour.start()
                tvDiscovery.start()
                probeSavedTVs()
            }
            .onDisappear {
                stopNetworkMonitor()
                tvProbeTask?.cancel()
                tvProbeTask = nil
                bonjour.stop()
                tvDiscovery.stop()
                wakeTask?.cancel()
                wakeTask = nil
                wakingMacID = nil
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active && activeSession == nil && activeTVTarget == nil {
                    savedTVStore.reload()
                    startNetworkMonitor()
                    bonjour.start()
                    tvDiscovery.start()
                    probeSavedTVs()
                }
            }
            .onChange(of: tvDiscovery.discovered) { _, _ in
                probeSavedTVs()
            }
            .refreshable {
                bonjour.start(userInitiated: true)
                tvDiscovery.start(userInitiated: true)
                probeSavedTVs()
                try? await Task.sleep(for: .milliseconds(700))
            }
            .sheet(isPresented: $showingSetupGuide) {
                SetupGuideSheet()
            }
            .sheet(isPresented: $showingTVRemote, onDismiss: {
                savedTVStore.reload()
            }) {
                TVPickerSheet()
            }
            .sheet(item: $pendingPrompt) { prompt in
                ConnectPromptSheet(
                    title: prompt.displayName,
                    subtitle: prompt.subtitle,
                    endpoint: prompt.endpoint,
                    host: prompt.host,
                    port: prompt.port,
                    errorMessage: prompt.errorMessage,
                    resolveEndpoint: { payload in
                        bonjour.matches(serviceName: payload.serviceName, savedName: payload.name)?.endpoint
                    }
                ) { payload, matchedEndpoint, resolvedHost, credential, rememberDevice in
                    handlePaired(
                        prompt: prompt,
                        payload: payload,
                        matchedEndpoint: matchedEndpoint,
                        resolvedHost: resolvedHost,
                        credential: credential,
                        rememberDevice: rememberDevice
                    )
                }
            }
            .sheet(isPresented: $showingAddManual) {
                ManualMacEditorSheet(mode: .add) { mac in
                    savedStore.upsert(mac)
                    showingAddManual = false
                    pendingPrompt = PendingConnectionPrompt(
                        displayName: mac.name,
                        subtitle: "\(mac.host):\(mac.port)",
                        endpoint: nil,
                        host: mac.host,
                        port: mac.port,
                        bonjourServiceName: nil,
                        existingMac: mac,
                        errorMessage: nil
                    )
                }
            }
            .sheet(item: $editingMac) { mac in
                ManualMacEditorSheet(mode: .edit(mac)) { updated in
                    savedStore.upsert(updated)
                    editingMac = nil
                }
            }
            .fullScreenCover(item: $activeSession) { target in
                RemoteSessionView(
                    target: target,
                    onPINFailure: { pinFailureMessage in
                        let freshEndpoint = target.bonjourServiceName.flatMap { name in
                            bonjour.discovered.first(where: { $0.name == name })?.endpoint
                        } ?? target.endpoint
                        let subtitle = freshEndpoint != nil
                            ? "Online on local Wi-Fi"
                            : (target.host ?? target.displayName)
                        let saved = target.savedMacID.flatMap { id in savedStore.macs.first(where: { $0.id == id }) }
                        if let savedID = target.savedMacID {
                            try? KeychainStore.deleteCredential(for: savedID)
                        }
                        activeSession = nil
                        pendingPrompt = PendingConnectionPrompt(
                            displayName: target.displayName,
                            subtitle: subtitle,
                            endpoint: freshEndpoint,
                            host: freshEndpoint == nil ? target.host : nil,
                            port: target.port,
                            bonjourServiceName: target.bonjourServiceName,
                            existingMac: saved,
                            errorMessage: pinFailureMessage
                        )
                    },
                    onSwitchToTV: savedTVStore.tvs.first != nil ? {
                        switchFromMacToTV()
                    } : nil
                )
            }
            .fullScreenCover(item: $activeTVTarget) { tvTarget in
                TVRemoteView(
                    target: tvTarget,
                    savedStore: savedTVStore,
                    onSwitchToMac: savedStore.macs.first != nil ? {
                        switchFromTVToMac()
                    } : nil
                )
            }
            .alert("MacPeek", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private var onboardingSteps: some View {
        VStack(alignment: .leading, spacing: 14) {
            onboardingRow(
                number: "1",
                title: "Install MacPeek Host on your Mac",
                detail: "Get the lightweight menu-bar app from macpeek.enigmare.xyz."
            )
            onboardingRow(
                number: "2",
                title: "Allow Mac Permissions Once",
                detail: "Grant Screen Recording & Accessibility in System Settings when prompted."
            )
            onboardingRow(
                number: "3",
                title: "Scan the QR Code Once",
                detail: "After pairing once, your iPhone reconnects automatically with a 256-bit key."
            )

            Link(destination: StreamConstants.websiteURL) {
                Label("macpeek.enigmare.xyz", systemImage: "arrow.up.right.square")
                    .font(.subheadline.weight(.medium))
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 6)
    }

    private func onboardingRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var shouldShowNearbySection: Bool {
        if case .failed = bonjour.state { return true }
        if !unpairedDiscovered.isEmpty { return true }
        return savedStore.macs.isEmpty
    }

    @ViewBuilder
    private var discoveredContent: some View {
        switch bonjour.state {
        case .failed(let message):
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Discovery unavailable")
                        .font(.subheadline.weight(.medium))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundStyle(.orange)
            }
            .padding(.vertical, 4)

        default:
            if unpairedDiscovered.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "macbook.and.iphone")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(bonjour.state == .searching ? "Looking for your Mac…" : "No Macs found on Wi-Fi")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Make sure MacPeek Host is open on your Mac.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 4)
            } else {
                ForEach(unpairedDiscovered) { item in
                    Button {
                        connectToDiscovered(item)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "desktopcomputer")
                                .font(.title3)
                                .foregroundStyle(.tint)
                                .frame(width: 28)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .font(.body.weight(.medium))
                                Text("Ready to pair on local Wi-Fi")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func savedTVRow(_ tv: SavedTV) -> some View {
        let isOnline = isNetworkAvailable && (tvReachability[tv.id] == true)
        return HStack(spacing: 12) {
            Image(systemName: isOnline ? "tv.fill" : "tv")
                .font(.title3)
                .foregroundStyle(isOnline ? .green : .secondary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(tv.name)
                    .font(.body.weight(.medium))
                HStack(spacing: 6) {
                    Text(isOnline ? "Online" : "Offline")
                        .foregroundStyle(isOnline ? .green : .secondary)
                    if let last = tv.lastConnected {
                        Text("•")
                            .foregroundStyle(.secondary)
                        Text(last, style: .relative)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }

            Spacer()

            Text("Remote")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isOnline ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }

    private func startNetworkMonitor() {
        stopNetworkMonitor()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [self] path in
            let satisfied = (path.status == .satisfied)
                && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) || path.usesInterfaceType(.other))
            Task { @MainActor in
                let changed = (self.isNetworkAvailable != satisfied)
                self.isNetworkAvailable = satisfied
                if !satisfied {
                    self.tvReachability = [:]
                } else if changed {
                    self.probeSavedTVs()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.macpeek.network.monitor", qos: .utility))
        pathMonitor = monitor
    }

    private func stopNetworkMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func probeSavedTVs() {
        tvProbeTask?.cancel()
        let tvs = savedTVStore.tvs
        guard isNetworkAvailable, !tvs.isEmpty else {
            tvReachability = [:]
            return
        }

        let candidates: [(id: UUID, endpoint: NWEndpoint)] = tvs.compactMap { tv in
            if let match = tvDiscovery.matches(serviceName: tv.bonjourServiceName, savedName: tv.name) {
                return (tv.id, match.endpoint)
            }
            if !tv.host.isEmpty, let port = NWEndpoint.Port(rawValue: tv.controlPort) {
                return (tv.id, .hostPort(host: NWEndpoint.Host(tv.host), port: port))
            }
            return nil
        }

        tvProbeTask = Task { @MainActor in
            for candidate in candidates {
                if Task.isCancelled { return }
                let reachable = await Self.probeTCPEndpoint(candidate.endpoint, timeoutSeconds: 1.2)
                if Task.isCancelled { return }
                tvReachability[candidate.id] = reachable
            }
        }
    }

    nonisolated private static func probeTCPEndpoint(_ endpoint: NWEndpoint, timeoutSeconds: TimeInterval) async -> Bool {
        await withCheckedContinuation { continuation in
            final class ProbeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                private let continuation: CheckedContinuation<Bool, Never>
                private let conn: NWConnection
                private var timeoutWork: DispatchWorkItem?
                init(continuation: CheckedContinuation<Bool, Never>, conn: NWConnection) {
                    self.continuation = continuation
                    self.conn = conn
                }
                func setTimeout(_ work: DispatchWorkItem) {
                    lock.lock()
                    if done { lock.unlock(); work.cancel(); return }
                    timeoutWork = work
                    lock.unlock()
                }
                func finish(_ reachable: Bool) {
                    lock.lock()
                    guard !done else { lock.unlock(); return }
                    done = true
                    let work = timeoutWork
                    timeoutWork = nil
                    lock.unlock()
                    work?.cancel()
                    conn.cancel()
                    continuation.resume(returning: reachable)
                }
            }

            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let conn = NWConnection(to: endpoint, using: params)
            let gate = ProbeGate(continuation: continuation, conn: conn)
            let queue = DispatchQueue(label: "com.macpeek.tv.probe", qos: .utility)

            let timeout = DispatchWorkItem {
                gate.finish(false)
            }
            gate.setTimeout(timeout)
            queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.finish(true)
                case .failed, .cancelled:
                    gate.finish(false)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    private func openSavedTV(_ tv: SavedTV) {
        let onlineMatch = tvDiscovery.matches(serviceName: tv.bonjourServiceName, savedName: tv.name)
        activeTVTarget = TVSessionTarget(
            displayName: tv.name,
            savedTVID: tv.id,
            endpoint: onlineMatch?.endpoint,
            host: tv.host.isEmpty ? nil : tv.host,
            controlPort: tv.controlPort,
            bonjourServiceName: tv.bonjourServiceName ?? onlineMatch?.name
        )
    }

    private func switchFromMacToTV() {
        guard let tv = savedTVStore.tvs.first else { return }
        activeSession = nil
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            openSavedTV(tv)
        }
    }

    private func switchFromTVToMac() {
        guard let mac = savedStore.macs.first else { return }
        activeTVTarget = nil
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            connectToSavedMac(mac)
        }
    }

    private var hasOfflinePairedMac: Bool {
        savedStore.macs.contains { mac in
            mac.bonjourServiceName != nil && bonjour.matches(serviceName: mac.bonjourServiceName, savedName: mac.name) == nil
        }
    }

    private func savedMacRow(_ mac: SavedMac) -> some View {
        let hasKey = (try? KeychainStore.readCredential(for: mac.id)) != nil
        let isBonjourMac = (mac.bonjourServiceName != nil)
        let isOnline = isNetworkAvailable && isBonjourMac && (bonjour.matches(serviceName: mac.bonjourServiceName, savedName: mac.name) != nil)
        let isWaking = wakingMacID == mac.id
        let canWake = isNetworkAvailable && isBonjourMac && !isOnline && !mac.normalizedWakeAddresses.isEmpty

        return HStack(spacing: 12) {
            Image(systemName: isOnline ? "macbook.and.iphone" : (isWaking ? "power.circle" : "desktopcomputer"))
                .font(.title3)
                .foregroundStyle(isOnline ? .green : (isWaking ? .orange : .secondary))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(mac.name)
                        .font(.body.weight(.medium))
                    if hasKey {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                            .accessibilityLabel("Paired with 256-bit Keychain key")
                    }
                }

                HStack(spacing: 6) {
                    if isWaking {
                        Text("Sending wake signal…")
                            .foregroundStyle(.orange)
                    } else {
                        Text(mac.bonjourServiceName != nil ? (isOnline ? "Online" : "Offline") : mac.host)
                            .foregroundStyle(mac.bonjourServiceName != nil ? (isOnline ? .green : .secondary) : .secondary)
                    }
                    if let last = mac.lastConnected, !isWaking {
                        Text("•")
                            .foregroundStyle(.secondary)
                        Text(last, style: .relative)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }

            Spacer()

            if isWaking {
                ProgressView()
                    .controlSize(.small)
            } else if canWake {
                Button {
                    wakeMac(mac)
                } label: {
                    Label("Wake", systemImage: "power")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(.orange)
            } else {
                Text(hasKey ? "Connect" : "Pair")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle((isOnline || !isBonjourMac) && isNetworkAvailable ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }

    private func wakeMac(_ mac: SavedMac) {
        let addresses = mac.normalizedWakeAddresses
        guard !addresses.isEmpty else {
            alertMessage = "No network address is saved for \(mac.name) yet. Connect once while your Mac is awake so MacPeek can learn it."
            return
        }

        wakeTask?.cancel()
        wakingMacID = mac.id
        bonjour.start(userInitiated: true)

        wakeTask = Task { @MainActor in
            defer {
                if wakingMacID == mac.id {
                    wakingMacID = nil
                }
            }

            do {
                _ = try WakeOnLANService.sendMagicPackets(to: addresses)
            } catch {
                alertMessage = error.localizedDescription
                return
            }

            // Re-broadcast once after 2s and poll Bonjour for up to 15s for the Mac to wake.
            for step in 0..<30 {
                if Task.isCancelled { return }
                if step == 4 {
                    _ = try? WakeOnLANService.sendMagicPackets(to: addresses)
                    bonjour.start(userInitiated: true)
                }
                if bonjour.matches(serviceName: mac.bonjourServiceName, savedName: mac.name) != nil {
                    wakingMacID = nil
                    connectToSavedMac(mac)
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }

            alertMessage = "\(mac.name) didn't respond to the wake signal. Over Wi-Fi, macOS may ignore Wake-on-LAN during deep or closed-lid sleep (Ethernet or keeping the lid open on charger is most reliable). Make sure MacPeek Host is open and running."
        }
    }

    private func matchedSavedMac(for item: DiscoveredMac) -> SavedMac? {
        let target = item.normalizedName
        return savedStore.macs.first(where: {
            $0.bonjourServiceName?.precomposedStringWithCanonicalMapping == target
                || $0.name.precomposedStringWithCanonicalMapping == target
        })
    }

    private func connectToSavedMac(_ mac: SavedMac) {
        let liveEndpoint = bonjour.matches(serviceName: mac.bonjourServiceName, savedName: mac.name)?.endpoint
        if mac.bonjourServiceName != nil && liveEndpoint == nil {
            bonjour.start(userInitiated: true)
            if mac.normalizedWakeAddresses.isEmpty {
                alertMessage = "\(mac.name) isn't visible on Wi-Fi right now. Connect once while your Mac is awake to enable Wake-on-LAN, and make sure MacPeek Host is open."
            } else {
                alertMessage = "\(mac.name) isn't visible on Wi-Fi right now. Tap Wake to try waking it over Wi-Fi, or make sure MacPeek Host is open on your Mac."
            }
            return
        }

        let credential: PairedCredential?
        do {
            credential = try KeychainStore.readCredential(for: mac.id)
        } catch {
            alertMessage = error.localizedDescription
            return
        }

        let manualHost = mac.bonjourServiceName == nil ? mac.host : nil
        if let credential {
            activeSession = ActiveSessionTarget(
                displayName: mac.name,
                endpoint: liveEndpoint,
                host: liveEndpoint == nil ? manualHost : nil,
                port: mac.port,
                savedMacID: mac.id,
                authMode: .device(credential),
                saveDeviceAfterPairing: false,
                bonjourServiceName: mac.bonjourServiceName
            )
        } else {
            pendingPrompt = PendingConnectionPrompt(
                displayName: mac.name,
                subtitle: liveEndpoint != nil ? "Online on local Wi-Fi" : "\(mac.host):\(mac.port)",
                endpoint: liveEndpoint,
                host: liveEndpoint == nil ? manualHost : nil,
                port: mac.port,
                bonjourServiceName: mac.bonjourServiceName,
                existingMac: mac,
                errorMessage: nil
            )
        }
    }

    private func connectToDiscovered(_ item: DiscoveredMac) {
        if let saved = matchedSavedMac(for: item),
           let credential = try? KeychainStore.readCredential(for: saved.id) {
            activeSession = ActiveSessionTarget(
                displayName: saved.name,
                endpoint: item.endpoint,
                host: nil,
                port: saved.port,
                savedMacID: saved.id,
                authMode: .device(credential),
                saveDeviceAfterPairing: false,
                bonjourServiceName: item.name
            )
            return
        }

        pendingPrompt = PendingConnectionPrompt(
            displayName: item.name,
            subtitle: "Ready to pair on local Wi-Fi",
            endpoint: item.endpoint,
            host: nil,
            port: StreamConstants.defaultPort,
            bonjourServiceName: item.name,
            existingMac: matchedSavedMac(for: item),
            errorMessage: nil
        )
    }

    private func handlePaired(
        prompt: PendingConnectionPrompt,
        payload: PairingQRPayload,
        matchedEndpoint: NWEndpoint?,
        resolvedHost: String?,
        credential: PairedCredential,
        rememberDevice: Bool
    ) {
        let incomingServiceName = prompt.bonjourServiceName ?? payload.serviceName
        let incomingHost = resolvedHost ?? prompt.host ?? payload.hosts.first ?? ""
        let existingMatch = prompt.existingMac ?? matchingSavedMacForPairing(
            name: payload.name,
            serviceName: incomingServiceName,
            host: incomingHost,
            port: payload.port
        )

        let displayName = existingMatch?.name ?? payload.name
        let serviceName = existingMatch?.bonjourServiceName ?? incomingServiceName
        let effectiveHost = !incomingHost.isEmpty ? incomingHost : (existingMatch?.host ?? "")
        let effectivePort = payload.port
        var savedID = existingMatch?.id

        if rememberDevice {
            let mac: SavedMac
            if var existing = existingMatch {
                existing.name = displayName
                if !effectiveHost.isEmpty {
                    existing.host = effectiveHost
                }
                existing.port = effectivePort
                if let serviceName, !serviceName.isEmpty {
                    existing.bonjourServiceName = serviceName
                }
                mac = existing
            } else {
                mac = SavedMac(
                    name: displayName,
                    host: effectiveHost,
                    port: effectivePort,
                    bonjourServiceName: serviceName
                )
            }
            savedStore.upsert(mac)
            savedID = mac.id
            do {
                try KeychainStore.saveCredential(credential, for: mac.id)
            } catch {
                alertMessage = error.localizedDescription
            }
        }

        pendingPrompt = nil
        activeSession = ActiveSessionTarget(
            displayName: displayName,
            endpoint: matchedEndpoint,
            host: matchedEndpoint == nil ? (effectiveHost.isEmpty ? nil : effectiveHost) : nil,
            port: effectivePort,
            savedMacID: savedID,
            authMode: .device(credential),
            saveDeviceAfterPairing: false,
            bonjourServiceName: serviceName
        )
    }

    private func matchingSavedMacForPairing(
        name: String,
        serviceName: String?,
        host: String,
        port: UInt16
    ) -> SavedMac? {
        if let serviceName, !serviceName.isEmpty,
           let byService = savedStore.macs.first(where: {
               guard let savedService = $0.bonjourServiceName, !savedService.isEmpty else { return false }
               return savedService.caseInsensitiveCompare(serviceName) == .orderedSame
           }) {
            return byService
        }

        if !host.isEmpty,
           let byHostPort = savedStore.macs.first(where: {
               !$0.host.isEmpty && $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port
           }) {
            return byHostPort
        }

        return savedStore.macs.first(where: { saved in
            guard saved.name.caseInsensitiveCompare(name) == .orderedSame else { return false }
            guard let savedService = saved.bonjourServiceName, !savedService.isEmpty,
                  let serviceName, !serviceName.isEmpty else {
                return true
            }
            return savedService.caseInsensitiveCompare(serviceName) == .orderedSame
        })
    }
}

private struct SetupGuideSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("1. Install MacPeek Host") {
                    Text("Download MacPeek Host on your Mac and move it to Applications.")
                        .font(.subheadline)
                    Link(destination: StreamConstants.websiteURL) {
                        Label("Visit macpeek.enigmare.xyz", systemImage: "arrow.up.right.square")
                    }
                }

                Section("2. Grant Mac Permissions") {
                    Label("Screen Recording — streams your Mac screen at 60 fps", systemImage: "rectangle.dashed.badge.record")
                        .font(.subheadline)
                    Label("Accessibility — enables mouse, trackpad, scroll & keys", systemImage: "hand.point.up.left")
                        .font(.subheadline)
                }

                Section("3. Pair Once") {
                    Text("Click MacPeek Host in your Mac's menu bar → Pair New Device, tap Scan QR in MacPeek, and point your camera at the code. After pairing, both devices reconnect automatically using a 256-bit Keychain key.")
                        .font(.subheadline)
                }

                Section("Use Away from Home (Optional)") {
                    Text("Install Tailscale on your Mac and iPhone, turn it on, then tap + in MacPeek and enter your Mac's Tailscale IP (100.x.y.z, port 5910).")
                        .font(.subheadline)
                    Text("MacPeek stays double-encrypted (Tailscale WireGuard + ECDHE-PSK TLS) with zero port forwarding.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Setup Guide")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct PendingConnectionPrompt: Identifiable {
    let id = UUID()
    let displayName: String
    let subtitle: String
    let endpoint: NWEndpoint?
    let host: String?
    let port: UInt16
    let bonjourServiceName: String?
    let existingMac: SavedMac?
    let errorMessage: String?
}
