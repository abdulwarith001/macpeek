import CoreAudio
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import IOKit
import IOKit.network
import IOKit.pwr_mgt
import Network
import Observation
import QuickLookThumbnailing
import ScreenCaptureKit
import Security
import UniformTypeIdentifiers

struct PairedDeviceRecord: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    let key: Data
    let pairedAt: Date
    let clientID: String?

    init(id: String, name: String, key: Data, pairedAt: Date, clientID: String? = nil) {
        self.id = id
        self.name = name
        self.key = key
        self.pairedAt = pairedAt
        self.clientID = clientID
    }

    var credential: PairedCredential {
        PairedCredential(deviceID: id, key: key)
    }
}

@MainActor
@Observable
final class HostServer {
    private static let keepAwakeDefaultsKey = "com.macpeek.host.keepAwake.v1"
    private static let allowTerminalDefaultsKey = "com.macpeek.host.allowRemoteTerminal.v1"
    private static let savedMuteDefaultsKey = "com.macpeek.host.savedOutputMute.v1"
    private static let maxFailedAttempts = 5

    private(set) var isListening = false
    private(set) var connectedDeviceID: String?
    private(set) var connectedClientName: String?
    private(set) var streamResolution: String?
    private(set) var statusMessage = "Starting…"
    private(set) var lastError: String?
    private(set) var pairingPIN: String = ""
    private(set) var pairingQRURL: String = ""
    private(set) var isPairingEnabled = false
    private(set) var pairingPINExpiresAt: Date = Date()
    private(set) var pairedDevices: [PairedDeviceRecord] = []
    private(set) var failedAuthAttempts: Int = 0
    private(set) var lockoutUntil: Date?
    private(set) var keepMacAwake: Bool = false
    private(set) var allowRemoteTerminal: Bool = true
    private(set) var isTerminalSessionActive: Bool = false

    private(set) var hasScreenRecording = InputInjector.hasScreenRecordingPermission
    private(set) var hasAccessibility = InputInjector.hasAccessibilityPermission

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var listenerGeneration: UInt64 = 0
    @ObservationIgnored private var activeConnection: NWConnection?
    @ObservationIgnored private var activeReceiveTask: Task<Void, Never>?
    @ObservationIgnored private var activeStreamer: ScreenStreamer?
    @ObservationIgnored private var activeBackpressureGate: VideoBackpressureGate?
    @ObservationIgnored private var activeConnectionIsRemote = false
    @ObservationIgnored private var heldDragButton: StreamMouseButton?
    @ObservationIgnored private var sleepAssertionID: IOPMAssertionID = 0
    @ObservationIgnored private var hasSleepAssertion = false
    @ObservationIgnored private var pinRotationTask: Task<Void, Never>?
    @ObservationIgnored private var lockStateTask: Task<Void, Never>?
    @ObservationIgnored private var cursorSyncTask: Task<Void, Never>?
    @ObservationIgnored private var clipboardPollTask: Task<Void, Never>?
    @ObservationIgnored private var lastClientPointerMoveAt: CFAbsoluteTime = 0
    @ObservationIgnored private var isProcessingUnlock = false
    @ObservationIgnored private var mutedOutputDeviceID: AudioDeviceID?
    @ObservationIgnored private var savedOutputMuteState: UInt32?
    @ObservationIgnored private var incomingTransfers: [UInt32: IncomingFileTransfer] = [:]
    @ObservationIgnored private var activeThumbnailCount = 0
    @ObservationIgnored private var activeSearchCount = 0
    @ObservationIgnored private var keepAwakeExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var keepAwakeExpiresAt: Date?
    @ObservationIgnored private var terminalSession: TerminalSession?

    private struct IncomingFileTransfer {
        let transferID: UInt32
        let totalSize: UInt64
        let destinationDir: URL
        let destinationRelativeDir: String
        let sanitizedFileName: String
        let tempURL: URL
        let handle: FileHandle
        var receivedBytes: UInt64 = 0
        var hasher = SHA256()
    }

    private let networkQueue = DispatchQueue(label: "com.macpeek.host.network", qos: .userInteractive)

    init() {
        pairedDevices = PairedDevicesKeychain.load()
        restorePersistedMuteIfNeeded()
        keepMacAwake = UserDefaults.standard.bool(forKey: Self.keepAwakeDefaultsKey)
        if UserDefaults.standard.object(forKey: Self.allowTerminalDefaultsKey) != nil {
            allowRemoteTerminal = UserDefaults.standard.bool(forKey: Self.allowTerminalDefaultsKey)
        } else {
            allowRemoteTerminal = true
        }
        startGlobalClipboardWatcher()
        if keepMacAwake {
            updateSleepAssertion(enabled: true)
        }
        refreshPermissions()
    }

    var isLockedOut: Bool {
        if let lockoutUntil, lockoutUntil > Date() {
            return true
        }
        return false
    }

    func refreshPermissions() {
        hasScreenRecording = InputInjector.hasScreenRecordingPermission
        hasAccessibility = InputInjector.hasAccessibilityPermission
    }

    func setAllowRemoteTerminal(_ enabled: Bool) {
        allowRemoteTerminal = enabled
        UserDefaults.standard.set(enabled, forKey: Self.allowTerminalDefaultsKey)
        if !enabled {
            if let connection = activeConnection, isTerminalSessionActive {
                Self.send(
                    StreamCodec.encodeTerminalClosed(exitCode: -2, message: "Remote Terminal was disabled on your Mac."),
                    on: connection
                )
            }
            stopTerminalSession()
        }
    }

    func setKeepMacAwake(_ enabled: Bool) {
        keepAwakeExpiryTask?.cancel()
        keepAwakeExpiryTask = nil
        keepAwakeExpiresAt = nil
        keepMacAwake = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keepAwakeDefaultsKey)
        updateSleepAssertion(enabled: enabled)
        if let connection = activeConnection {
            Self.send(StreamCodec.encodeKeepAwakeState(active: enabled, expiresAtUnix: 0), on: connection)
        }
    }

    func beginPairingSession(resetLockout: Bool = true) {
        isPairingEnabled = true
        rotatePIN(resetLockout: resetLockout)
    }

    func endPairingSession() {
        guard isPairingEnabled || !pairingPIN.isEmpty else { return }
        pinRotationTask?.cancel()
        pinRotationTask = nil
        isPairingEnabled = false
        pairingPIN = ""
        pairingQRURL = ""
        pairingPINExpiresAt = .distantPast
        if isListening {
            restartListenerKeepingActiveSession()
        }
    }

    func rotatePIN(resetLockout: Bool = false) {
        guard isPairingEnabled else { return }
        pairingPIN = StreamTLS.generatePairingToken()
        pairingPINExpiresAt = Date().addingTimeInterval(StreamConstants.pairingPINLifetimeSeconds)
        pairingQRURL = Self.buildPairingQRURL(token: pairingPIN)
        if resetLockout {
            failedAuthAttempts = 0
            lockoutUntil = nil
        }
        // Keep any active session alive while updating the listener's accepted PSK list.
        if isListening {
            restartListenerKeepingActiveSession()
        }
        scheduleNextPINRotation()
    }

    func revokeDevice(_ device: PairedDeviceRecord) {
        pairedDevices.removeAll(where: { $0.id == device.id })
        PairedDevicesKeychain.save(pairedDevices)

        if connectedDeviceID == device.id {
            disconnectActiveClient()
        }
        if isListening {
            restartListenerKeepingActiveSession()
        }
    }

    func start() {
        stopListenerOnly()
        refreshPermissions()
        restartListenerKeepingActiveSession()
        if isPairingEnabled {
            scheduleNextPINRotation()
        }
    }

    func stop() {
        pinRotationTask?.cancel()
        pinRotationTask = nil
        disconnectActiveClient()
        stopListenerOnly()
        updateSleepAssertion(enabled: false)
    }

    private func scheduleNextPINRotation() {
        pinRotationTask?.cancel()
        pinRotationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(StreamConstants.pairingPINLifetimeSeconds))
            guard let self, !Task.isCancelled else { return }
            self.rotatePIN()
        }
    }

    private func restartListenerKeepingActiveSession() {
        listenerGeneration &+= 1
        let targetGeneration = listenerGeneration
        let oldListener = listener
        listener = nil
        isListening = false

        let launchReplacement: @MainActor () -> Void = { [weak self] in
            guard let self, self.listenerGeneration == targetGeneration else { return }
            self.startNewListener(generation: targetGeneration)
        }

        if let oldListener {
            let once = ListenerCancelGate(launchReplacement)
            oldListener.stateUpdateHandler = { state in
                if case .cancelled = state {
                    once.fire()
                }
            }
            oldListener.cancel()
            // Safety fallback in case the old listener takes slightly longer to tear down.
            networkQueue.asyncAfter(deadline: .now() + 0.4) {
                once.fire()
            }
        } else {
            launchReplacement()
        }
    }

    private func startNewListener(generation: UInt64) {
        do {
            let credentials = pairedDevices.map(\.credential)
            let params = StreamTLS.makeServerParameters(
                pairingPIN: isPairingEnabled ? pairingPIN : nil,
                pairedDevices: credentials
            )
            let port = NWEndpoint.Port(rawValue: StreamConstants.defaultPort) ?? .any
            let nwListener = try NWListener(using: params, on: port)
            let hostName = Host.current().localizedName ?? "Mac"
            nwListener.service = NWListener.Service(name: hostName, type: StreamConstants.bonjourServiceType)

            nwListener.stateUpdateHandler = { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self, self.listenerGeneration == generation else { return }
                    switch newState {
                    case .ready:
                        self.isListening = true
                        self.lastError = nil
                        if self.connectedClientName == nil && !self.isLockedOut {
                            self.statusMessage = "Waiting for iPhone on Wi-Fi…"
                        }
                    case .failed(let error):
                        self.isListening = false
                        self.lastError = error.localizedDescription
                        self.statusMessage = "Listener failed"
                    case .cancelled:
                        self.isListening = false
                        if self.connectedClientName == nil {
                            self.statusMessage = "Stopped"
                        }
                    default:
                        break
                    }
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in
                    guard let self, self.listenerGeneration == generation else {
                        connection.cancel()
                        return
                    }
                    self.handleIncomingConnection(connection)
                }
            }

            self.listener = nwListener
            nwListener.start(queue: networkQueue)
        } catch {
            lastError = error.localizedDescription
            statusMessage = "Unable to start server"
        }
    }

    private func stopListenerOnly() {
        listenerGeneration &+= 1
        listener?.cancel()
        listener = nil
        isListening = false
    }

    /// Validates TLS-PSK + lockout + pairing PIN / 256-bit device key *before* replacing any active session.
    private func handleIncomingConnection(_ connection: NWConnection) {
        if let lockoutUntil, lockoutUntil > Date() {
            let remaining = max(1, Int(lockoutUntil.timeIntervalSinceNow.rounded(.up)))
            statusMessage = "Locked out (\(remaining)s) after failed attempts"
            connection.cancel()
            return
        }

        let pairingActive = isPairingEnabled
        let currentPIN = pairingPIN
        let currentPINExpiry = pairingPINExpiresAt
        let currentDevices = pairedDevices
        let hostName = Host.current().localizedName ?? "Mac"
        let clientQueue = DispatchQueue(label: "com.macpeek.host.client", qos: .userInteractive)

        Task.detached(priority: .userInitiated) { [weak self] in
            let reader = FramedPacketReader(connection: connection)
            connection.start(queue: clientQueue)

            do {
                try await Self.waitForReady(connection: connection, queue: clientQueue, timeoutSeconds: 12.0)

                let (typeByte, payload) = try await reader.readPacket()
                let authenticatedDeviceID: String
                let authenticatedDeviceName: String

                if typeByte == StreamMessageType.pairRequest.rawValue {
                    guard pairingActive,
                          !currentPIN.isEmpty,
                          let request = StreamCodec.decodePairRequest(payload),
                          Date() <= currentPINExpiry,
                          Self.constantTimeEquals(request.pin, currentPIN) else {
                        Self.send(
                            StreamCodec.encodeAuthResult(ok: false, message: "Invalid or expired QR code. Scan the current code in MacPeek Host."),
                            on: connection
                        )
                        connection.cancel()
                        await self?.recordAuthFailure(context: "Invalid pairing QR code")
                        return
                    }

                    // Mint a unique 256-bit random Device Key for all future reconnects.
                    let newRecord = PairedDeviceRecord(
                        id: UUID().uuidString,
                        name: request.deviceName,
                        key: StreamTLS.generateDeviceKey(),
                        pairedAt: Date(),
                        clientID: request.clientID
                    )
                    await self?.registerPairedDevice(newRecord)
                    Self.send(StreamCodec.encodePairApproved(newRecord.credential), on: connection)
                    // Client immediately reconnects using its new 256-bit key.
                    return
                } else if typeByte == StreamMessageType.auth.rawValue {
                    let parsedAuth = StreamCodec.decodeDeviceAuth(payload)
                    let deviceID = parsedAuth.deviceID
                    guard let matched = currentDevices.first(where: { Self.constantTimeEquals($0.id, deviceID) }) else {
                        Self.send(
                            StreamCodec.encodeAuthResult(ok: false, message: "Device is no longer paired. Scan the current QR code in MacPeek Host."),
                            on: connection
                        )
                        connection.cancel()
                        await self?.recordAuthFailure(context: "Unrecognized device key")
                        return
                    }
                    await self?.recordAuthSuccess()

                    // Hard block a second device while another phone holds the active session.
                    if let activeOtherName = await self?.activeSessionOwnerName(excluding: matched.id) {
                        Self.send(
                            StreamCodec.encodeError("Your Mac is already connected to \(activeOtherName). Disconnect it first."),
                            on: connection
                        )
                        connection.cancel()
                        return
                    }

                    let resolvedName: String
                    if let updatedName = parsedAuth.deviceName,
                       matched.name == "iPhone" || matched.name == "iPad",
                       updatedName != matched.name {
                        await self?.updateDeviceName(id: matched.id, name: updatedName)
                        resolvedName = updatedName
                    } else {
                        resolvedName = matched.name
                    }

                    Self.send(StreamCodec.encodeAuthResult(ok: true), on: connection)
                    authenticatedDeviceID = matched.id
                    authenticatedDeviceName = resolvedName
                } else {
                    Self.send(StreamCodec.encodeAuthResult(ok: false, message: "Expected pairing or auth packet."), on: connection)
                    connection.cancel()
                    return
                }

                // Always share Wake-on-LAN MAC addresses immediately after auth, even if display wake or capture fails.
                let wakeMACs = Self.collectWakeMACAddresses()
                if !wakeMACs.isEmpty {
                    Self.send(StreamCodec.encodeHostWakeInfo(macAddresses: wakeMACs), on: connection)
                }

                // Wake the Mac's display if it is asleep (e.g. Dark Wake / display sleep) before starting capture.
                let displayWakeAssertion = await Self.wakeDisplayIfAsleep()
                defer {
                    if displayWakeAssertion != 0 {
                        IOPMAssertionRelease(displayWakeAssertion)
                    }
                }

                guard InputInjector.hasScreenRecordingPermission else {
                    let msg = "Grant Screen Recording permission to MacPeekHost in System Settings → Privacy & Security."
                    Self.send(StreamCodec.encodeError(msg), on: connection)
                    await MainActor.run { [weak self] in
                        self?.refreshPermissions()
                        self?.lastError = msg
                        self?.statusMessage = "Needs Screen Recording permission"
                    }
                    connection.cancel()
                    return
                }

                var isConnectionDead = false
                let deadLock = NSLock()
                let markDead: @Sendable () -> Void = {
                    deadLock.lock()
                    isConnectionDead = true
                    deadLock.unlock()
                }
                let checkDead: @Sendable () -> Bool = {
                    deadLock.lock()
                    defer { deadLock.unlock() }
                    return isConnectionDead
                }
                let triggerDisconnect: @Sendable () -> Void = { [weak self] in
                    markDead()
                    Task { @MainActor [weak self] in
                        guard let self, self.activeConnection === connection else { return }
                        self.disconnectActiveClient()
                    }
                }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .failed, .cancelled:
                        triggerDisconnect()
                    default:
                        break
                    }
                }

                let isRemote = Self.isRemoteConnection(connection)
                let initialProfile = StreamQualityMode.auto.resolvedProfile(isRemote: isRemote)
                let backpressureGate = VideoBackpressureGate(maxInFlightBytes: initialProfile.maxInFlightBytes)
                final class StreamerBox: @unchecked Sendable {
                    weak var value: ScreenStreamer?
                }
                let streamerBox = StreamerBox()

                let streamer = ScreenStreamer(
                    onConfig: { sps, pps in
                        Self.send(StreamCodec.encodeVideoConfig(sps: sps, pps: pps), on: connection, onFailure: triggerDisconnect)
                    },
                    onFrame: { isKeyframe, ptsUS, avccData in
                        let packet = StreamCodec.encodeVideoFrame(isKeyframe: isKeyframe, ptsMicroseconds: ptsUS, avccData: avccData)
                        let size = packet.count
                        guard backpressureGate.shouldSend(isKeyframe: isKeyframe, byteCount: size) else { return }
                        Self.send(
                            packet,
                            on: connection,
                            onComplete: { failed in
                                let shouldRequestKeyframe = backpressureGate.didCompleteSend(byteCount: size)
                                if failed {
                                    triggerDisconnect()
                                } else if shouldRequestKeyframe {
                                    streamerBox.value?.requestKeyframe()
                                }
                            }
                        )
                    },
                    onAudioFrame: { sampleRate, channels, pcmData in
                        Self.send(
                            StreamCodec.encodeAudioFrame(sampleRate: sampleRate, channels: channels, pcmData: pcmData),
                            on: connection,
                            onFailure: triggerDisconnect
                        )
                    },
                    onError: { [weak self] errMsg in
                        Self.send(StreamCodec.encodeError(errMsg), on: connection)
                        Task { @MainActor [weak self] in
                            guard let self, self.activeConnection === connection else { return }
                            self.lastError = errMsg
                            self.disconnectActiveClient()
                        }
                    }
                )
                streamerBox.value = streamer

                let dims: (width: Int, height: Int)
                do {
                    dims = try await Self.startCaptureWithTimeout(streamer: streamer, profile: initialProfile, timeoutSeconds: 10)
                } catch {
                    let msg = "Could not start screen capture: \(error.localizedDescription)"
                    Self.send(StreamCodec.encodeError(msg), on: connection)
                    await MainActor.run { [weak self] in
                        self?.lastError = msg
                        self?.statusMessage = "Capture failed after wake"
                    }
                    connection.cancel()
                    return
                }
                if checkDead() {
                    await streamer.stop()
                    return
                }
                let claimed = await MainActor.run { [weak self] () -> Bool in
                    guard let self, !checkDead() else { return false }
                    // Re-check atomically in case another phone claimed the slot during capture startup.
                    if let activeID = self.connectedDeviceID,
                       self.activeConnection != nil,
                       activeID != authenticatedDeviceID {
                        return false
                    }
                    self.disconnectActiveClient()
                    self.activeConnection = connection
                    self.activeStreamer = streamer
                    self.activeBackpressureGate = backpressureGate
                    self.activeConnectionIsRemote = isRemote
                    self.connectedDeviceID = authenticatedDeviceID
                    self.connectedClientName = authenticatedDeviceName
                    self.streamResolution = "\(dims.width)×\(dims.height) • \(initialProfile.fps) fps"
                    self.statusMessage = isRemote
                        ? "Streaming to \(authenticatedDeviceName) (Remote)"
                        : "Streaming to \(authenticatedDeviceName)"
                    self.lastError = nil
                    return true
                }
                guard claimed else {
                    await streamer.stop()
                    if !checkDead() {
                        let owner = await self?.activeSessionOwnerName(excluding: authenticatedDeviceID) ?? "another device"
                        Self.send(
                            StreamCodec.encodeError("Your Mac is already connected to \(owner). Disconnect it first."),
                            on: connection
                        )
                        connection.cancel()
                    }
                    return
                }

                Self.send(StreamCodec.encodeStreamInfo(width: dims.width, height: dims.height, hostName: hostName), on: connection)
                let initialLocked = InputInjector.isScreenLocked
                Self.send(StreamCodec.encodeLockState(locked: initialLocked), on: connection)
                if let self {
                    let awakeState = await self.currentKeepAwakeState()
                    Self.send(
                        StreamCodec.encodeKeepAwakeState(active: awakeState.active, expiresAtUnix: awakeState.expiresAtUnix),
                        on: connection
                    )
                }
                await self?.startLockStateMonitor(for: connection, initialLocked: initialLocked)

                while !Task.isCancelled {
                    let (msgRaw, body) = try await reader.readPacket()
                    guard let msgType = StreamMessageType(rawValue: msgRaw) else { continue }
                    await self?.handleClientMessage(type: msgType, payload: body, streamer: streamer, connection: connection)
                }
                await MainActor.run { [weak self] in
                    guard let self, self.activeConnection === connection else { return }
                    self.disconnectActiveClient()
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    guard let self, self.activeConnection === connection else { return }
                    self.disconnectActiveClient()
                }
            } catch let error as NWError {
                if case .tls = error {
                    await self?.recordAuthFailure(context: "Rejected invalid PIN or revoked key")
                }
                await MainActor.run { [weak self] in
                    guard let self, self.activeConnection === connection else { return }
                    self.disconnectActiveClient()
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.activeConnection === connection else { return }
                    self.disconnectActiveClient()
                }
            }
        }
    }

    private func activeSessionOwnerName(excluding deviceID: String) -> String? {
        guard activeConnection != nil, let activeID = connectedDeviceID, activeID != deviceID else {
            return nil
        }
        return connectedClientName ?? "another device"
    }

    private func updateDeviceName(id: String, name: String) {
        guard let idx = pairedDevices.firstIndex(where: { $0.id == id }) else { return }
        let old = pairedDevices[idx]
        guard old.name != name else { return }
        pairedDevices[idx] = PairedDeviceRecord(
            id: old.id,
            name: name,
            key: old.key,
            pairedAt: old.pairedAt,
            clientID: old.clientID
        )
        PairedDevicesKeychain.save(pairedDevices)
    }

    private func registerPairedDevice(_ record: PairedDeviceRecord) {
        if let incomingClientID = record.clientID, !incomingClientID.isEmpty {
            let replacedIDs = Set(pairedDevices.filter { $0.clientID == incomingClientID }.map(\.id))
            pairedDevices.removeAll(where: { replacedIDs.contains($0.id) })
            if let activeID = connectedDeviceID, replacedIDs.contains(activeID) {
                disconnectActiveClient()
            }
        }
        pairedDevices.append(record)
        PairedDevicesKeychain.save(pairedDevices)
        failedAuthAttempts = 0
        lockoutUntil = nil
        // Disable pairing and hide the QR code immediately after pairing completes.
        endPairingSession()
    }

    private func recordAuthFailure(context: String) {
        failedAuthAttempts += 1
        if failedAuthAttempts >= Self.maxFailedAttempts {
            let over = failedAuthAttempts - Self.maxFailedAttempts
            let duration: TimeInterval = min(300, 30 * pow(2.0, Double(over)))
            lockoutUntil = Date().addingTimeInterval(duration)
            statusMessage = "Locked out for \(Int(duration))s (\(failedAuthAttempts) failed attempts)"
            lastError = "Blocked repeated failed attempts from Wi-Fi."
        } else {
            let left = Self.maxFailedAttempts - failedAuthAttempts
            statusMessage = "\(context) (\(left) tries before lockout)"
        }
    }

    private func recordAuthSuccess() {
        failedAuthAttempts = 0
        lockoutUntil = nil
    }

    /// Declares local user activity to wake the display when macOS accepts a connection during sleep / Dark Wake.
    /// Does not bypass the macOS lock screen password.
    nonisolated private static func wakeDisplayIfAsleep() async -> IOPMAssertionID {
        let mainDisplay = CGMainDisplayID()
        guard CGDisplayIsAsleep(mainDisplay) != 0 else {
            return 0
        }

        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionDeclareUserActivity(
            "MacPeek remote connection" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )

        // Wait briefly for WindowServer to bring the display back online before starting ScreenCaptureKit.
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(250))
            if CGDisplayIsAsleep(mainDisplay) == 0 {
                // Give WindowServer one extra beat to publish the active display surface.
                try? await Task.sleep(for: .milliseconds(250))
                break
            }
        }
        return status == kIOReturnSuccess ? assertionID : 0
    }

    nonisolated private static func startCaptureWithTimeout(
        streamer: ScreenStreamer,
        profile: StreamQualityProfile,
        timeoutSeconds: Double
    ) async throws -> (width: Int, height: Int) {
        try await withThrowingTaskGroup(of: (width: Int, height: Int).self) { group in
            group.addTask {
                try await streamer.start(profile: profile)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeoutSeconds))
                throw NSError(
                    domain: "MacPeekHost.ScreenStreamer",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for the Mac display to wake."]
                )
            }
            guard let result = try await group.next() else {
                throw CancellationError()
            }
            group.cancelAll()
            return result
        }
    }

    /// Collects active `en*` link-layer MAC addresses (including permanent hardware MACs from IOKit
    /// so Wake-on-LAN still has the right target when macOS Private Wi-Fi Address is enabled).
    nonisolated private static func collectWakeMACAddresses() -> [String] {
        var candidates: [String] = []

        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer {
            defer { freeifaddrs(ifaddrPointer) }
            var current: UnsafeMutablePointer<ifaddrs>? = first
            while let ptr = current {
                let addr = ptr.pointee
                defer { current = addr.ifa_next }

                guard let namePtr = addr.ifa_name,
                      let sockAddr = addr.ifa_addr,
                      sockAddr.pointee.sa_family == UInt8(AF_LINK) else {
                    continue
                }
                let name = String(cString: namePtr)
                guard name.hasPrefix("en") else { continue }

                let sdl = sockAddr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
                let length = Int(sdl.sdl_alen)
                guard length == 6,
                      let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) else {
                    continue
                }

                let startOffset = dataOffset + Int(sdl.sdl_nlen)
                let endOffset = startOffset + length
                guard endOffset <= Int(sdl.sdl_len) else { continue }

                let rawPtr = UnsafeRawPointer(sockAddr).assumingMemoryBound(to: UInt8.self)
                let bytes = Array(UnsafeBufferPointer(start: rawPtr.advanced(by: startOffset), count: length))
                if let formatted = StreamCodec.formatMACAddress(bytes) {
                    candidates.append(formatted)
                }
            }
        }

        // Also include permanent hardware MAC addresses from IOKit (e.g. Wi-Fi when Private Address is on).
        var iterator: io_iterator_t = 0
        if let matching = IOServiceMatching(kIOEthernetInterfaceClass),
           IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            var service = IOIteratorNext(iterator)
            while service != 0 {
                defer {
                    IOObjectRelease(service)
                    service = IOIteratorNext(iterator)
                }
                var parent: io_object_t = 0
                guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS else {
                    continue
                }
                defer { IOObjectRelease(parent) }
                if let macData = IORegistryEntryCreateCFProperty(
                    parent,
                    kIOMACAddress as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue() as? Data, macData.count == 6,
                   let formatted = StreamCodec.formatMACAddress(Array(macData)) {
                    candidates.append(formatted)
                }
            }
        }

        return StreamCodec.normalizedUniqueMACAddresses(candidates)
    }

    private func handleClientMessage(type: StreamMessageType, payload: Data, streamer: ScreenStreamer, connection: NWConnection) {
        // Ignore late packets from a connection that has already been replaced.
        guard activeConnection === connection else { return }

        switch type {
        case .requestKeyframe:
            streamer.requestKeyframe()

        case .pointerMove:
            guard payload.count == 8 else { return }
            let x = StreamCodec.readFloat32BE(payload, at: 0)
            let y = StreamCodec.readFloat32BE(payload, at: 4)
            lastClientPointerMoveAt = CFAbsoluteTimeGetCurrent()
            InputInjector.moveMouse(xNorm: x, yNorm: y, draggingButton: heldDragButton)

        case .pointerButton:
            guard payload.count == 10,
                  let button = StreamMouseButton(rawValue: payload[payload.startIndex]) else { return }
            let down = payload[payload.startIndex + 1] != 0
            let x = StreamCodec.readFloat32BE(payload, at: 2)
            let y = StreamCodec.readFloat32BE(payload, at: 6)
            heldDragButton = down ? button : nil
            InputInjector.mouseButton(button: button, down: down, xNorm: x, yNorm: y)

        case .pointerClick:
            guard payload.count == 10,
                  let button = StreamMouseButton(rawValue: payload[payload.startIndex]) else { return }
            let count = Int(payload[payload.startIndex + 1])
            let x = StreamCodec.readFloat32BE(payload, at: 2)
            let y = StreamCodec.readFloat32BE(payload, at: 6)
            InputInjector.click(button: button, count: count, xNorm: x, yNorm: y)

        case .scrollPixel:
            guard payload.count == 16 else { return }
            let dx = StreamCodec.readFloat32BE(payload, at: 0)
            let dy = StreamCodec.readFloat32BE(payload, at: 4)
            let x = StreamCodec.readFloat32BE(payload, at: 8)
            let y = StreamCodec.readFloat32BE(payload, at: 12)
            InputInjector.scrollPixel(dx: dx, dy: dy, xNorm: x, yNorm: y)

        case .keyEvent:
            guard payload.count == 5 else { return }
            let keysym = StreamCodec.readUInt32BE(payload, at: 0)
            let down = payload[payload.startIndex + 4] != 0
            InputInjector.keyEvent(keysym: keysym, down: down)

        case .clipboardText:
            guard payload.count >= 1 else { return }
            let pasteAfter = payload[payload.startIndex] != 0
            let text = String(decoding: payload.dropFirst(), as: UTF8.self)
            InputInjector.pasteClipboard(text, pasteAfter: pasteAfter)

        case .unlockMac:
            handleUnlockRequest(payload: payload, on: connection)

        case .setAudioEnabled:
            guard let cfg = StreamCodec.decodeSetAudioEnabled(payload) else { return }
            streamer.setAudioEnabled(cfg.enabled)
            if cfg.enabled && cfg.muteMacSpeakers {
                muteDefaultMacOutputIfNeeded()
            } else {
                restoreDefaultMacOutputMuteIfNeeded()
            }

        case .listDir:
            handleListDir(payload: payload, on: connection)

        case .createDir:
            handleCreateDir(payload: payload, on: connection)

        case .fileStart:
            handleFileStart(payload: payload, on: connection)

        case .fileChunk:
            handleFileChunk(payload: payload, on: connection)

        case .fileEnd:
            handleFileEnd(payload: payload, on: connection)

        case .filePullRequest:
            handleFilePullRequest(payload: payload, on: connection)

        case .captureScreenshot:
            handleCaptureScreenshot(payload: payload, on: connection)

        case .thumbnailRequest:
            handleThumbnailRequest(payload: payload, on: connection)

        case .setKeepAwake:
            handleSetKeepAwake(payload: payload, on: connection)

        case .setStreamQuality:
            handleSetStreamQuality(payload: payload, streamer: streamer, on: connection)

        case .setHostCursorHidden:
            handleSetHostCursorHidden(payload: payload, streamer: streamer, on: connection)

        case .clipboardHistoryRequest:
            guard let requestID = StreamCodec.decodeClipboardHistoryRequest(payload) else { return }
            let snapshot = SystemTools.pollAndSnapshotClipboard()
            Self.send(StreamCodec.encodeClipboardHistory(requestID: requestID, history: snapshot), on: connection)

        case .clearClipboardHistory:
            SystemTools.clearClipboardHistory()

        case .deleteClipboardItem:
            if let id = StreamCodec.decodeDeleteClipboardItem(payload) {
                SystemTools.deleteClipboardItem(id: id)
            }

        case .clipboardImageRequest:
            if let req = StreamCodec.decodeClipboardImageRequest(payload) {
                Task.detached(priority: .userInitiated) {
                    let data = SystemTools.clipboardImageData(id: req.id)
                    Self.send(StreamCodec.encodeClipboardImageResult(requestID: req.requestID, jpegData: data), on: connection)
                }
            }

        case .macControlsRequest:
            guard let requestID = StreamCodec.decodeMacControlsRequest(payload) else { return }
            let state = SystemTools.getMacControlsState()
            Self.send(StreamCodec.encodeMacControlsState(requestID: requestID, state: state), on: connection)

        case .setMacVolume:
            guard let req = StreamCodec.decodeSetMacVolume(payload) else { return }
            _ = SystemTools.setMacControls(volume: req.volume, isMuted: req.isMuted)

        case .macMediaKey:
            guard let key = StreamCodec.decodeMacMediaKey(payload) else { return }
            SystemTools.sendMediaKey(key)

        case .macSystemAction:
            guard let action = StreamCodec.decodeMacSystemAction(payload) else { return }
            SystemTools.performSystemAction(action)

        case .storageBreakdownRequest:
            handleStorageBreakdownRequest(payload: payload, on: connection)

        case .moveItemToTrash:
            handleMoveItemToTrash(payload: payload, on: connection)

        case .fileManage:
            handleFileManage(payload: payload, on: connection)

        case .searchFiles:
            handleSearchFiles(payload: payload, on: connection)

        case .listApps:
            handleListApps(payload: payload, on: connection)

        case .appAction:
            handleAppAction(payload: payload, on: connection)

        case .systemStatsRequest:
            handleSystemStatsRequest(payload: payload, on: connection)

        case .terminalOpen:
            handleTerminalOpen(payload: payload, on: connection)

        case .terminalInput:
            terminalSession?.writeInput(payload)

        case .terminalResize:
            if let size = StreamCodec.decodeTerminalSize(payload) {
                terminalSession?.resize(cols: size.cols, rows: size.rows)
            }

        case .terminalClose:
            stopTerminalSession()

        case .launchApp:
            handleLaunchApp(payload: payload, on: connection)

        case .appIconRequest:
            handleAppIconRequest(payload: payload, on: connection)

        default:
            break
        }
    }

    private func startLockStateMonitor(for connection: NWConnection, initialLocked: Bool) {
        lockStateTask?.cancel()
        lockStateTask = Task { @MainActor [weak self] in
            var lastLocked = initialLocked
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(800))
                guard let self, !Task.isCancelled, self.activeConnection === connection else { break }
                let locked = InputInjector.isScreenLocked
                if locked != lastLocked {
                    lastLocked = locked
                    Self.send(StreamCodec.encodeLockState(locked: locked), on: connection)
                }
            }
        }
    }

    private func handleUnlockRequest(payload: Data, on connection: NWConnection) {
        guard !isProcessingUnlock else { return }
        guard let decoded = StreamCodec.decodeUnlockMac(payload) else {
            Self.send(StreamCodec.encodeUnlockResult(ok: false, message: "Invalid unlock request."), on: connection)
            return
        }
        guard InputInjector.isScreenLocked else {
            Self.send(StreamCodec.encodeLockState(locked: false), on: connection)
            Self.send(StreamCodec.encodeUnlockResult(ok: false, message: "Mac is already unlocked."), on: connection)
            return
        }

        isProcessingUnlock = true
        var secret = decoded
        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                if !secret.isEmpty {
                    secret.resetBytes(in: 0..<secret.count)
                }
                Task { @MainActor [weak self] in
                    self?.isProcessingUnlock = false
                }
            }

            InputInjector.typeUnlockPassword(secret)

            // Confirm whether macOS actually exited the lock screen.
            for _ in 0..<17 {
                try? await Task.sleep(for: .milliseconds(150))
                if !InputInjector.isScreenLocked {
                    Self.send(StreamCodec.encodeLockState(locked: false), on: connection)
                    Self.send(StreamCodec.encodeUnlockResult(ok: true, message: "Mac unlocked."), on: connection)
                    return
                }
            }

            Self.send(StreamCodec.encodeLockState(locked: true), on: connection)
            Self.send(
                StreamCodec.encodeUnlockResult(ok: false, message: "Password wasn't accepted. Check it in Edit Mac."),
                on: connection
            )
        }
    }

    private func disconnectActiveClient() {
        stopTerminalSession()
        restoreDefaultMacOutputMuteIfNeeded()
        cleanupAllIncomingTransfers()
        heldDragButton = nil
        isProcessingUnlock = false
        lockStateTask?.cancel()
        lockStateTask = nil
        cursorSyncTask?.cancel()
        cursorSyncTask = nil
        activeReceiveTask?.cancel()
        activeReceiveTask = nil
        activeConnection?.cancel()
        activeConnection = nil

        let streamer = activeStreamer
        activeStreamer = nil
        activeBackpressureGate = nil
        activeConnectionIsRemote = false
        if let streamer {
            Task {
                await streamer.stop()
            }
        }

        connectedDeviceID = nil
        connectedClientName = nil
        streamResolution = nil
        if isListening && !isLockedOut {
            statusMessage = "Waiting for iPhone on Wi-Fi…"
        }
    }

    private func muteDefaultMacOutputIfNeeded() {
        guard mutedOutputDeviceID == nil,
              let deviceID = Self.defaultOutputDeviceID(),
              let currentMute = Self.getMuteState(deviceID: deviceID) else {
            return
        }
        mutedOutputDeviceID = deviceID
        savedOutputMuteState = currentMute
        UserDefaults.standard.set(
            ["deviceID": Int(deviceID), "originalMute": Int(currentMute)],
            forKey: Self.savedMuteDefaultsKey
        )
        if currentMute == 0 {
            _ = Self.setMuteState(deviceID: deviceID, muted: 1)
        }
    }

    private func restoreDefaultMacOutputMuteIfNeeded() {
        guard let deviceID = mutedOutputDeviceID,
              let originalMute = savedOutputMuteState else {
            UserDefaults.standard.removeObject(forKey: Self.savedMuteDefaultsKey)
            return
        }
        _ = Self.setMuteState(deviceID: deviceID, muted: originalMute)
        mutedOutputDeviceID = nil
        savedOutputMuteState = nil
        UserDefaults.standard.removeObject(forKey: Self.savedMuteDefaultsKey)
    }

    /// Recovers the Mac's original mute state on launch if a previous run crashed or was killed
    /// while MacPeek was actively muting speakers.
    private func restorePersistedMuteIfNeeded() {
        guard let saved = UserDefaults.standard.dictionary(forKey: Self.savedMuteDefaultsKey),
              let rawDeviceID = saved["deviceID"] as? Int,
              let rawMute = saved["originalMute"] as? Int else {
            return
        }
        _ = Self.setMuteState(deviceID: AudioDeviceID(rawDeviceID), muted: UInt32(rawMute))
        UserDefaults.standard.removeObject(forKey: Self.savedMuteDefaultsKey)
    }

    // MARK: - Home-Scoped Folder Browsing & Chunked File Receiver

    private func handleListDir(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeListDir(payload) else { return }
        guard let resolved = Self.resolveHomeSubdirectory(relativePath: req.relativePath) else {
            let listing = StreamCodec.DirListingPayload(
                currentPath: "",
                folders: [],
                error: "Folder is unavailable or outside your Home folder."
            )
            Self.send(StreamCodec.encodeDirListing(requestID: req.requestID, listing: listing), on: connection)
            return
        }
        let folders = Self.listVisibleSubfolders(in: resolved.url)
        let files = req.includeFiles ? Self.listVisibleFiles(in: resolved.url) : nil
        let listing = StreamCodec.DirListingPayload(
            currentPath: resolved.normalizedRelative,
            folders: folders,
            files: files,
            error: nil
        )
        Self.send(StreamCodec.encodeDirListing(requestID: req.requestID, listing: listing), on: connection)
    }

    private func handleCreateDir(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeCreateDir(payload) else { return }
        guard let parent = Self.resolveHomeSubdirectory(relativePath: req.parentPath) else {
            let listing = StreamCodec.DirListingPayload(
                currentPath: "",
                folders: [],
                error: "Parent folder is unavailable or outside your Home folder."
            )
            Self.send(StreamCodec.encodeDirListing(requestID: req.requestID, listing: listing), on: connection)
            return
        }
        guard let folderName = StreamCodec.sanitizeFolderName(req.folderName) else {
            let listing = StreamCodec.DirListingPayload(
                currentPath: parent.normalizedRelative,
                folders: Self.listVisibleSubfolders(in: parent.url),
                error: "Enter a valid folder name (no slashes or leading dots)."
            )
            Self.send(StreamCodec.encodeDirListing(requestID: req.requestID, listing: listing), on: connection)
            return
        }
        if parent.normalizedRelative.isEmpty &&
            (folderName.lowercased() == "library" || folderName.lowercased() == "applications") {
            let listing = StreamCodec.DirListingPayload(
                currentPath: parent.normalizedRelative,
                folders: Self.listVisibleSubfolders(in: parent.url),
                error: "That folder name is reserved."
            )
            Self.send(StreamCodec.encodeDirListing(requestID: req.requestID, listing: listing), on: connection)
            return
        }

        let targetURL = parent.url.appendingPathComponent(folderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: false)
            let newRelative = parent.normalizedRelative.isEmpty
                ? folderName
                : "\(parent.normalizedRelative)/\(folderName)"
            let listing = StreamCodec.DirListingPayload(
                currentPath: newRelative,
                folders: Self.listVisibleSubfolders(in: targetURL),
                error: nil
            )
            Self.send(StreamCodec.encodeDirListing(requestID: req.requestID, listing: listing), on: connection)
        } catch {
            let listing = StreamCodec.DirListingPayload(
                currentPath: parent.normalizedRelative,
                folders: Self.listVisibleSubfolders(in: parent.url),
                error: error.localizedDescription
            )
            Self.send(StreamCodec.encodeDirListing(requestID: req.requestID, listing: listing), on: connection)
        }
    }

    private func handleFileStart(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeFileStart(payload) else { return }
        if req.totalSize > StreamConstants.maxFileTransferSize {
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "File exceeds the 2 GB transfer limit."),
                on: connection
            )
            return
        }
        guard let resolvedDir = Self.resolveHomeSubdirectory(relativePath: req.dirPath) else {
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "Destination folder is unavailable or outside your Home folder."),
                on: connection
            )
            return
        }

        // Clean up any stale transfer reusing the same ID.
        cleanupIncomingTransfer(id: req.transferID)

        guard incomingTransfers.count < 2 else {
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "Too many active transfers. Please wait and try again."),
                on: connection
            )
            return
        }

        let safeName = StreamCodec.sanitizeFileName(req.fileName)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(".macpeek-upload-\(req.transferID)-\(UUID().uuidString).part")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: tempURL) else {
            try? FileManager.default.removeItem(at: tempURL)
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "Could not create temporary file on Mac."),
                on: connection
            )
            return
        }

        incomingTransfers[req.transferID] = IncomingFileTransfer(
            transferID: req.transferID,
            totalSize: req.totalSize,
            destinationDir: resolvedDir.url,
            destinationRelativeDir: resolvedDir.normalizedRelative,
            sanitizedFileName: safeName,
            tempURL: tempURL,
            handle: handle
        )
    }

    private func handleFileChunk(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeFileChunk(payload),
              var transfer = incomingTransfers[req.transferID] else {
            return
        }
        guard req.offset == transfer.receivedBytes else {
            cleanupIncomingTransfer(id: req.transferID)
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "File transfer chunk arrived out of order."),
                on: connection
            )
            return
        }
        let nextSize = transfer.receivedBytes &+ UInt64(req.chunk.count)
        guard nextSize >= transfer.receivedBytes, nextSize <= transfer.totalSize else {
            cleanupIncomingTransfer(id: req.transferID)
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "File exceeded declared size."),
                on: connection
            )
            return
        }
        do {
            try transfer.handle.write(contentsOf: req.chunk)
            transfer.hasher.update(data: req.chunk)
            transfer.receivedBytes = nextSize
            incomingTransfers[req.transferID] = transfer
        } catch {
            cleanupIncomingTransfer(id: req.transferID)
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "Disk write error: \(error.localizedDescription)"),
                on: connection
            )
        }
    }

    private func handleFileEnd(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeFileEnd(payload),
              let transfer = incomingTransfers.removeValue(forKey: req.transferID) else {
            return
        }
        try? transfer.handle.close()

        guard transfer.receivedBytes == transfer.totalSize else {
            try? FileManager.default.removeItem(at: transfer.tempURL)
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "Incomplete file received."),
                on: connection
            )
            return
        }

        let computed = Data(transfer.hasher.finalize())
        guard computed == req.sha256 else {
            try? FileManager.default.removeItem(at: transfer.tempURL)
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "File checksum mismatch. Please retry."),
                on: connection
            )
            return
        }

        let destinationURL = Self.uniqueDestinationURL(in: transfer.destinationDir, fileName: transfer.sanitizedFileName)
        do {
            do {
                try FileManager.default.moveItem(at: transfer.tempURL, to: destinationURL)
            } catch {
                try FileManager.default.copyItem(at: transfer.tempURL, to: destinationURL)
                try? FileManager.default.removeItem(at: transfer.tempURL)
            }
            Self.applyQuarantineAttribute(to: destinationURL)
            let savedName = destinationURL.lastPathComponent
            let savedRelative = transfer.destinationRelativeDir.isEmpty
                ? savedName
                : "\(transfer.destinationRelativeDir)/\(savedName)"
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: true, message: savedRelative),
                on: connection
            )
        } catch {
            try? FileManager.default.removeItem(at: transfer.tempURL)
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "Could not save file: \(error.localizedDescription)"),
                on: connection
            )
        }
    }

    private func cleanupIncomingTransfer(id: UInt32) {
        guard let transfer = incomingTransfers.removeValue(forKey: id) else { return }
        try? transfer.handle.close()
        try? FileManager.default.removeItem(at: transfer.tempURL)
    }

    private func cleanupAllIncomingTransfers() {
        let transfers = incomingTransfers
        incomingTransfers.removeAll()
        for transfer in transfers.values {
            try? transfer.handle.close()
            try? FileManager.default.removeItem(at: transfer.tempURL)
        }
    }

    /// Resolves a Home-relative path strictly inside `~`, rejecting symlinks or `..` escaping Home.
    nonisolated private static func resolveHomeSubdirectory(relativePath: String) -> (url: URL, normalizedRelative: String)? {
        guard let normalized = StreamCodec.normalizeRelativePath(relativePath) else {
            return nil
        }
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
            .resolvingSymlinksInPath()
            .standardizedFileURL
        var candidate = homeURL
        if !normalized.isEmpty {
            for component in normalized.split(separator: "/") {
                candidate.appendPathComponent(String(component), isDirectory: true)
            }
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        let homePath = homeURL.path
        guard resolved.path == homePath || resolved.path.hasPrefix(homePath + "/") else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }
        return (resolved, normalized)
    }

    nonisolated private static func applyQuarantineAttribute(to url: URL) {
        let timestamp = String(Int(Date().timeIntervalSince1970), radix: 16)
        let value = "0081;\(timestamp);MacPeek;"
        let bytes = Array(value.utf8)
        url.path.withCString { pathPtr in
            bytes.withUnsafeBufferPointer { buf in
                _ = setxattr(pathPtr, "com.apple.quarantine", buf.baseAddress, buf.count, 0, 0)
            }
        }
    }

    nonisolated private static func listVisibleSubfolders(in directoryURL: URL) -> [String] {
        let fm = FileManager.default
        let homeURL = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
        let homePath = homeURL.path
        let isHomeRoot = directoryURL.resolvingSymlinksInPath().standardizedFileURL.path == homePath
        guard let items = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var folders: [String] = []
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix(".") { continue }
            if isHomeRoot && (name.lowercased() == "library" || name.lowercased() == "applications") {
                continue
            }
            guard let values = try? item.resourceValues(forKeys: [.isDirectoryKey]),
                  values.isDirectory == true else {
                continue
            }
            let resolvedPath = item.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedPath == homePath || resolvedPath.hasPrefix(homePath + "/") else {
                continue
            }
            folders.append(name)
        }
        folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return folders
    }

    nonisolated private static func listVisibleFiles(in directoryURL: URL) -> [StreamCodec.DirFileEntry] {
        let fm = FileManager.default
        let homeURL = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
        let homePath = homeURL.path
        guard let items = try? fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var files: [StreamCodec.DirFileEntry] = []
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix(".") { continue }
            guard let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else {
                continue
            }
            let resolvedPath = item.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedPath.hasPrefix(homePath + "/") else {
                continue
            }
            let size = UInt64(max(0, values.fileSize ?? 0))
            files.append(StreamCodec.DirFileEntry(name: name, size: size))
        }
        files.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return files
    }

    nonisolated private static func resolveHomeFile(relativePath: String) -> (url: URL, fileName: String)? {
        guard let normalized = StreamCodec.normalizeRelativePath(relativePath),
              !normalized.isEmpty else {
            return nil
        }
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
            .resolvingSymlinksInPath()
            .standardizedFileURL
        var candidate = homeURL
        for component in normalized.split(separator: "/") {
            candidate.appendPathComponent(String(component))
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(homeURL.path + "/") else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir),
              !isDir.boolValue else {
            return nil
        }
        return (resolved, candidate.lastPathComponent)
    }

    private func handleFilePullRequest(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeFilePullRequest(payload) else { return }
        guard let resolved = Self.resolveHomeFile(relativePath: req.relativeFilePath) else {
            Self.send(
                StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "File is unavailable or outside your Home folder."),
                on: connection
            )
            return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: resolved.url.path)
                let totalSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                guard totalSize <= StreamConstants.maxFileTransferSize else {
                    Self.send(
                        StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: "File exceeds the 2 GB transfer limit."),
                        on: connection
                    )
                    return
                }
                let handle = try FileHandle(forReadingFrom: resolved.url)
                defer { try? handle.close() }

                try await Self.sendAsync(
                    StreamCodec.encodeFilePullStart(transferID: req.transferID, totalSize: totalSize, fileName: resolved.fileName),
                    on: connection
                )

                var hasher = SHA256()
                var offset: UInt64 = 0
                while true {
                    let isActive = await MainActor.run { [weak self] in
                        self?.activeConnection === connection
                    }
                    guard isActive else { return }
                    let chunk = try handle.read(upToCount: StreamConstants.fileChunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    hasher.update(data: chunk)
                    try await Self.sendAsync(
                        StreamCodec.encodeFilePullChunk(transferID: req.transferID, offset: offset, chunk: chunk),
                        on: connection
                    )
                    offset += UInt64(chunk.count)
                }

                let digest = Data(hasher.finalize())
                try await Self.sendAsync(
                    StreamCodec.encodeFilePullEnd(transferID: req.transferID, sha256: digest),
                    on: connection
                )
            } catch {
                Self.send(
                    StreamCodec.encodeFileResult(transferID: req.transferID, ok: false, message: error.localizedDescription),
                    on: connection
                )
            }
        }
    }

    private func handleCaptureScreenshot(payload: Data, on connection: NWConnection) {
        guard let transferID = StreamCodec.decodeCaptureScreenshot(payload) else { return }
        guard InputInjector.hasScreenRecordingPermission else {
            Self.send(
                StreamCodec.encodeFileResult(transferID: transferID, ok: false, message: "Grant Screen Recording permission to MacPeekHost first."),
                on: connection
            )
            return
        }
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let displayWake = await Self.wakeDisplayIfAsleep()
                defer {
                    if displayWake != 0 {
                        IOPMAssertionRelease(displayWake)
                    }
                }
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let mainID = CGMainDisplayID()
                guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
                    Self.send(
                        StreamCodec.encodeFileResult(transferID: transferID, ok: false, message: "No active Mac display found."),
                        on: connection
                    )
                    return
                }
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let config = SCStreamConfiguration()
                config.width = display.width
                config.height = display.height
                config.showsCursor = true

                let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                let mutableData = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
                    Self.send(
                        StreamCodec.encodeFileResult(transferID: transferID, ok: false, message: "Could not encode screenshot."),
                        on: connection
                    )
                    return
                }
                CGImageDestinationAddImage(dest, cgImage, nil)
                guard CGImageDestinationFinalize(dest) else {
                    Self.send(
                        StreamCodec.encodeFileResult(transferID: transferID, ok: false, message: "Could not finalize screenshot PNG."),
                        on: connection
                    )
                    return
                }

                let pngData = mutableData as Data
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
                let fileName = "Screenshot_\(formatter.string(from: Date())).png"
                let totalSize = UInt64(pngData.count)

                try await Self.sendAsync(
                    StreamCodec.encodeFilePullStart(transferID: transferID, totalSize: totalSize, fileName: fileName),
                    on: connection
                )

                var hasher = SHA256()
                var offset = 0
                while offset < pngData.count {
                    let isActive = await MainActor.run { [weak self] in
                        self?.activeConnection === connection
                    }
                    guard isActive else { return }
                    let end = min(offset + StreamConstants.fileChunkSize, pngData.count)
                    let chunk = Data(pngData[offset..<end])
                    hasher.update(data: chunk)
                    try await Self.sendAsync(
                        StreamCodec.encodeFilePullChunk(transferID: transferID, offset: UInt64(offset), chunk: chunk),
                        on: connection
                    )
                    offset = end
                }

                let digest = Data(hasher.finalize())
                try await Self.sendAsync(
                    StreamCodec.encodeFilePullEnd(transferID: transferID, sha256: digest),
                    on: connection
                )
            } catch {
                Self.send(
                    StreamCodec.encodeFileResult(transferID: transferID, ok: false, message: "Screenshot failed: \(error.localizedDescription)"),
                    on: connection
                )
            }
        }
    }

    private func handleThumbnailRequest(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeThumbnailRequest(payload) else { return }
        guard activeThumbnailCount < 3,
              let resolved = Self.resolveHomeFile(relativePath: req.relativeFilePath) else {
            Self.send(StreamCodec.encodeThumbnailResult(requestID: req.requestID, jpegData: nil), on: connection)
            return
        }
        activeThumbnailCount += 1
        Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.activeThumbnailCount = max(0, self.activeThumbnailCount - 1)
                }
            }
            let jpeg = await Self.generateThumbnailJPEG(for: resolved.url)
            guard self?.activeConnection === connection else { return }
            Self.send(StreamCodec.encodeThumbnailResult(requestID: req.requestID, jpegData: jpeg), on: connection)
        }
    }

    // MARK: - Productivity Tools Handlers

    private func currentKeepAwakeState() -> (active: Bool, expiresAtUnix: UInt64) {
        let expires = keepAwakeExpiresAt.map { UInt64(max(0, $0.timeIntervalSince1970)) } ?? 0
        return (keepMacAwake, expires)
    }

    private func handleSetKeepAwake(payload: Data, on connection: NWConnection) {
        guard let minutes = StreamCodec.decodeSetKeepAwake(payload) else { return }
        keepAwakeExpiryTask?.cancel()
        keepAwakeExpiryTask = nil

        if minutes == 0 {
            keepAwakeExpiresAt = nil
            keepMacAwake = false
            UserDefaults.standard.set(false, forKey: Self.keepAwakeDefaultsKey)
            updateSleepAssertion(enabled: false)
            Self.send(StreamCodec.encodeKeepAwakeState(active: false, expiresAtUnix: 0), on: connection)
            return
        }

        keepMacAwake = true
        UserDefaults.standard.set(true, forKey: Self.keepAwakeDefaultsKey)
        updateSleepAssertion(enabled: true)

        if minutes == UInt16.max {
            keepAwakeExpiresAt = nil
            Self.send(StreamCodec.encodeKeepAwakeState(active: true, expiresAtUnix: 0), on: connection)
        } else {
            let expires = Date().addingTimeInterval(TimeInterval(minutes) * 60)
            keepAwakeExpiresAt = expires
            let expiresUnix = UInt64(max(0, expires.timeIntervalSince1970))
            Self.send(StreamCodec.encodeKeepAwakeState(active: true, expiresAtUnix: expiresUnix), on: connection)
            keepAwakeExpiryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Double(minutes) * 60))
                guard let self, !Task.isCancelled else { return }
                self.setKeepMacAwake(false)
            }
        }
    }

    private func handleSearchFiles(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeSearchFiles(payload) else { return }
        guard activeSearchCount < 2 else {
            let busy = StreamCodec.SearchResultsPayload(query: req.query, files: [], folders: [], error: "Search busy — please try again.")
            Self.send(StreamCodec.encodeSearchResults(requestID: req.requestID, result: busy), on: connection)
            return
        }
        activeSearchCount += 1
        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    if let self {
                        self.activeSearchCount = max(0, self.activeSearchCount - 1)
                    }
                }
            }
            let result = SystemTools.searchHomeFiles(query: req.query)
            await MainActor.run { [weak self] in
                guard self?.activeConnection === connection else { return }
                Self.send(StreamCodec.encodeSearchResults(requestID: req.requestID, result: result), on: connection)
            }
        }
    }

    private func handleListApps(payload: Data, on connection: NWConnection) {
        guard let requestID = StreamCodec.decodeListApps(payload) else { return }
        let apps = SystemTools.listAllApps()
        Self.send(StreamCodec.encodeAppsList(requestID: requestID, apps: apps), on: connection)
    }

    private func handleLaunchApp(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeLaunchApp(payload) else { return }
        Task { @MainActor [weak self] in
            let res = await SystemTools.launchApp(bundleID: req.bundleID)
            guard self?.activeConnection === connection else { return }
            Self.send(
                StreamCodec.encodeAppActionResult(requestID: req.requestID, ok: res.ok, message: res.message),
                on: connection
            )
        }
    }

    private func handleAppIconRequest(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeAppIconRequest(payload) else { return }
        let png = SystemTools.renderAppIconPNG(bundleID: req.bundleID)
        Self.send(StreamCodec.encodeAppIconResult(requestID: req.requestID, pngData: png), on: connection)
    }

    private func handleAppAction(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeAppAction(payload) else { return }
        let res = SystemTools.performAppAction(action: req.action, pid: req.pid)
        Self.send(
            StreamCodec.encodeAppActionResult(requestID: req.requestID, ok: res.ok, message: res.message),
            on: connection
        )
    }

    private func startGlobalClipboardWatcher() {
        clipboardPollTask?.cancel()
        clipboardPollTask = Task { @MainActor in
            while !Task.isCancelled {
                _ = SystemTools.pollAndSnapshotClipboard()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func handleSystemStatsRequest(payload: Data, on connection: NWConnection) {
        guard let requestID = StreamCodec.decodeSystemStatsRequest(payload) else { return }
        let stats = SystemTools.collectSystemStats()
        Self.send(StreamCodec.encodeSystemStats(requestID: requestID, stats: stats), on: connection)
    }

    private func handleStorageBreakdownRequest(payload: Data, on connection: NWConnection) {
        guard let requestID = StreamCodec.decodeStorageBreakdownRequest(payload) else { return }
        Task.detached(priority: .utility) {
            let breakdown = await SystemTools.scanStorageBreakdown()
            Self.send(StreamCodec.encodeStorageBreakdown(requestID: requestID, payload: breakdown), on: connection)
        }
    }

    private func handleMoveItemToTrash(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeMoveItemToTrash(payload) else { return }
        Task.detached(priority: .userInitiated) {
            let result = SystemTools.moveItemToTrash(rawPath: req.path)
            Self.send(
                StreamCodec.encodeTrashItemResult(requestID: req.requestID, ok: result.ok, message: result.message),
                on: connection
            )
        }
    }

    private func handleFileManage(payload: Data, on connection: NWConnection) {
        guard let req = StreamCodec.decodeFileManage(payload) else { return }
        Task.detached(priority: .userInitiated) {
            let result = Self.performFileManage(req)
            Self.send(
                StreamCodec.encodeFileManageResult(requestID: req.requestID, ok: result.ok, message: result.message),
                on: connection
            )
        }
    }

    nonisolated private static func performFileManage(_ req: StreamCodec.FileManageRequestPayload) -> (ok: Bool, message: String) {
        guard let normalized = StreamCodec.normalizeRelativePath(req.relativePath), !normalized.isEmpty else {
            return (false, "Invalid path.")
        }
        let parts = normalized.split(separator: "/").map(String.init)
        guard let first = parts.first,
              !first.hasPrefix("."),
              first.lowercased() != "library",
              first.lowercased() != "applications",
              !parts.contains(where: { $0.hasPrefix(".") || $0 == ".." }) else {
            return (false, "This folder or item is protected.")
        }

        let fm = FileManager.default
        let homeURL = fm.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL
        var candidate = homeURL
        for part in parts {
            candidate.appendPathComponent(part)
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(homeURL.path + "/") else {
            return (false, "Only items inside your Home folder can be managed.")
        }
        guard fm.fileExists(atPath: resolved.path) else {
            return (false, "Item no longer exists.")
        }

        let parentURL = resolved.deletingLastPathComponent()

        switch req.action {
        case .trash:
            do {
                try fm.trashItem(at: resolved, resultingItemURL: nil)
                return (true, "Moved \"\(resolved.lastPathComponent)\" to Trash.")
            } catch {
                return (false, "Couldn't move to Trash: \(error.localizedDescription)")
            }

        case .rename:
            guard let rawName = req.newName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawName.isEmpty,
                  rawName.count <= 200,
                  !rawName.hasPrefix("."),
                  !rawName.contains("/"),
                  !rawName.contains("\\"),
                  !rawName.contains("\0"),
                  rawName != ".",
                  rawName != ".." else {
                return (false, "Enter a valid name without slashes or leading dots.")
            }
            let targetURL = parentURL.appendingPathComponent(rawName)
            guard targetURL.path != resolved.path else {
                return (true, "Name unchanged.")
            }
            guard !fm.fileExists(atPath: targetURL.path) else {
                return (false, "\"\(rawName)\" already exists here.")
            }
            do {
                try fm.moveItem(at: resolved, to: targetURL)
                return (true, "Renamed to \"\(rawName)\".")
            } catch {
                return (false, "Couldn't rename: \(error.localizedDescription)")
            }

        case .duplicate:
            let originalName = resolved.lastPathComponent
            let ext = resolved.pathExtension
            let stem = ext.isEmpty ? originalName : (originalName as NSString).deletingPathExtension
            var attempt = 1
            var copyURL: URL
            repeat {
                let suffix = attempt == 1 ? " copy" : " copy \(attempt)"
                let copyName = ext.isEmpty ? "\(stem)\(suffix)" : "\(stem)\(suffix).\(ext)"
                copyURL = parentURL.appendingPathComponent(copyName)
                attempt += 1
            } while fm.fileExists(atPath: copyURL.path) && attempt < 100

            guard !fm.fileExists(atPath: copyURL.path) else {
                return (false, "Too many copies already exist here.")
            }
            do {
                try fm.copyItem(at: resolved, to: copyURL)
                return (true, "Created \"\(copyURL.lastPathComponent)\".")
            } catch {
                return (false, "Couldn't duplicate: \(error.localizedDescription)")
            }
        }
    }

    private func handleTerminalOpen(payload: Data, on connection: NWConnection) {
        guard let size = StreamCodec.decodeTerminalSize(payload) else { return }
        guard allowRemoteTerminal else {
            Self.send(
                StreamCodec.encodeTerminalClosed(exitCode: -2, message: "Remote Terminal is disabled on your Mac."),
                on: connection
            )
            return
        }
        stopTerminalSession()

        let session = TerminalSession(
            onOutput: { [weak self, weak connection] data in
                guard let connection else { return }
                Task { @MainActor [weak self] in
                    guard self?.activeConnection === connection else { return }
                    Self.send(StreamCodec.encodeTerminalOutput(data), on: connection)
                }
            },
            onClosed: { [weak self, weak connection] exitCode, message in
                guard let connection else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.activeConnection === connection {
                        Self.send(StreamCodec.encodeTerminalClosed(exitCode: exitCode, message: message), on: connection)
                    }
                    self.terminalSession = nil
                    self.isTerminalSessionActive = false
                }
            }
        )

        do {
            try session.start(cols: size.cols, rows: size.rows)
            terminalSession = session
            isTerminalSessionActive = true
        } catch {
            isTerminalSessionActive = false
            Self.send(
                StreamCodec.encodeTerminalClosed(exitCode: -1, message: "Could not start shell: \(error.localizedDescription)"),
                on: connection
            )
        }
    }

    private func stopTerminalSession() {
        let session = terminalSession
        terminalSession = nil
        isTerminalSessionActive = false
        session?.stop()
    }

    nonisolated private static func generateThumbnailJPEG(for fileURL: URL) async -> Data? {
        let request = QLThumbnailGenerator.Request(
            fileAt: fileURL,
            size: CGSize(width: 80, height: 80),
            scale: 2.0,
            representationTypes: .thumbnail
        )
        let cgImage: CGImage? = await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, _ in
                continuation.resume(returning: rep?.cgImage)
            }
        }
        guard let cgImage else { return nil }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.7]
        CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
    }

    private nonisolated static func sendAsync(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            })
        }
    }

    nonisolated private static func uniqueDestinationURL(in directory: URL, fileName: String) -> URL {
        let fm = FileManager.default
        let direct = directory.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: direct.path) {
            return direct
        }
        let ns = fileName as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        for index in 2...999 {
            let candidateName = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appendingPathComponent("\(UUID().uuidString)-\(fileName)")
    }

    nonisolated private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return (status == noErr && deviceID != 0) ? deviceID : nil
    }

    nonisolated private static func getMuteState(deviceID: AudioDeviceID) -> UInt32? {
        var muted: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted)
        return status == noErr ? muted : nil
    }

    nonisolated private static func setMuteState(deviceID: AudioDeviceID, muted: UInt32) -> Bool {
        var value = muted
        let size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &value) == noErr
    }

    private func updateSleepAssertion(enabled: Bool) {
        if enabled {
            guard !hasSleepAssertion else { return }
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "MacPeek Host keeping Mac awake for remote access" as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                sleepAssertionID = id
                hasSleepAssertion = true
            }
        } else if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasSleepAssertion = false
        }
    }

    private nonisolated static func send(
        _ data: Data,
        on connection: NWConnection,
        onFailure: (@Sendable () -> Void)? = nil
    ) {
        connection.send(content: data, completion: .contentProcessed { error in
            if error != nil {
                onFailure?()
            }
        })
    }

    private nonisolated static func send(
        _ data: Data,
        on connection: NWConnection,
        onComplete: @escaping @Sendable (Bool) -> Void
    ) {
        connection.send(content: data, completion: .contentProcessed { error in
            onComplete(error != nil)
        })
    }

    private func handleSetStreamQuality(payload: Data, streamer: ScreenStreamer, on connection: NWConnection) {
        guard activeConnection === connection,
              let mode = StreamCodec.decodeSetStreamQuality(payload) else { return }
        let profile = mode.resolvedProfile(isRemote: activeConnectionIsRemote)
        activeBackpressureGate?.setMaxInFlightBytes(profile.maxInFlightBytes)
        let hostName = Host.current().localizedName ?? "Mac"
        Task { [weak self] in
            do {
                let dims = try await streamer.applyQuality(profile)
                await MainActor.run { [weak self] in
                    guard let self, self.activeConnection === connection else { return }
                    self.streamResolution = "\(dims.width)×\(dims.height) • \(profile.fps) fps"
                    Self.send(StreamCodec.encodeStreamInfo(width: dims.width, height: dims.height, hostName: hostName), on: connection)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.activeConnection === connection else { return }
                    self.lastError = "Unable to switch quality: \(error.localizedDescription)"
                }
            }
        }
    }

    private func handleSetHostCursorHidden(payload: Data, streamer: ScreenStreamer, on connection: NWConnection) {
        guard activeConnection === connection,
              let hidden = StreamCodec.decodeSetHostCursorHidden(payload) else { return }
        Task {
            await streamer.setShowsCursor(!hidden)
        }
        cursorSyncTask?.cancel()
        cursorSyncTask = nil
        guard hidden else { return }

        // Push lightweight normalized cursor position updates while the Mac cursor is hidden
        // so physical mouse movement on the Mac stays aligned with the iPhone overlay.
        cursorSyncTask = Task { @MainActor [weak self] in
            var lastSent: (x: Float, y: Float)?
            while !Task.isCancelled {
                guard let self, self.activeConnection === connection else { break }
                if CFAbsoluteTimeGetCurrent() - self.lastClientPointerMoveAt >= 0.25,
                   let pos = InputInjector.currentNormalizedCursorPosition {
                    let changed: Bool
                    if let prev = lastSent {
                        changed = abs(prev.x - pos.xNorm) > 0.001 || abs(prev.y - pos.yNorm) > 0.001
                    } else {
                        changed = true
                    }
                    if changed {
                        lastSent = (pos.xNorm, pos.yNorm)
                        Self.send(
                            StreamCodec.encodeCursorPosition(xNorm: pos.xNorm, yNorm: pos.yNorm),
                            on: connection
                        )
                    }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    nonisolated private static func isRemoteConnection(_ connection: NWConnection) -> Bool {
        let endpoint = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard case .hostPort(let host, _) = endpoint else { return false }
        var raw: String
        switch host {
        case .ipv4(let addr):
            raw = "\(addr)"
        case .ipv6(let addr):
            raw = "\(addr)"
        case .name(let name, _):
            raw = name
        @unknown default:
            return false
        }
        if let pct = raw.firstIndex(of: "%") {
            raw = String(raw[..<pct])
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("::ffff:") {
            raw = String(lower.dropFirst(7))
        } else {
            raw = lower
        }
        if raw == "::1" || raw.hasPrefix("fe80:") {
            return false
        }
        if raw.hasPrefix("fd7a:115c:a1e0:") || raw.hasSuffix(".ts.net") {
            return true
        }
        let octets = raw.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4 else { return false }
        let a = octets[0], b = octets[1]
        if a == 100 && (64...127).contains(b) {
            return true
        }
        let isLAN = a == 10
            || a == 127
            || (a == 192 && b == 168)
            || (a == 172 && (16...31).contains(b))
            || (a == 169 && b == 254)
        return !isLAN
    }

    private nonisolated static func waitForReady(
        connection: NWConnection,
        queue: DispatchQueue,
        timeoutSeconds: TimeInterval
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            final class Gate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                private let continuation: CheckedContinuation<Void, Error>
                private var timeoutWork: DispatchWorkItem?
                init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
                func setTimeoutWork(_ work: DispatchWorkItem) {
                    lock.lock()
                    if done {
                        lock.unlock()
                        work.cancel()
                        return
                    }
                    timeoutWork = work
                    lock.unlock()
                }
                @discardableResult
                func resume(_ result: Result<Void, Error>) -> Bool {
                    lock.lock()
                    guard !done else { lock.unlock(); return false }
                    done = true
                    let work = timeoutWork
                    timeoutWork = nil
                    lock.unlock()
                    work?.cancel()
                    continuation.resume(with: result)
                    return true
                }
            }
            let gate = Gate(continuation)
            let timeoutWork = DispatchWorkItem {
                if gate.resume(.failure(CancellationError())) {
                    connection.cancel()
                }
            }
            gate.setTimeoutWork(timeoutWork)
            queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.resume(.success(()))
                case .waiting(let err):
                    if case .tls = err {
                        if gate.resume(.failure(err)) {
                            connection.cancel()
                        }
                    }
                case .failed(let err):
                    gate.resume(.failure(err))
                case .cancelled:
                    gate.resume(.failure(CancellationError()))
                default:
                    break
                }
            }
        }
    }

    private nonisolated static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let lhs = Array(a.utf8)
        let rhs = Array(b.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[i] ^ rhs[i]
        }
        return diff == 0
    }

    private nonisolated static func buildPairingQRURL(token: String) -> String {
        let hostName = Host.current().localizedName ?? "Mac"
        let hosts = collectLocalIPv4Addresses()
        let payload = PairingQRPayload(
            name: hostName,
            serviceName: hostName,
            hosts: hosts,
            port: StreamConstants.defaultPort,
            token: token
        )
        return payload.toURL()?.absoluteString ?? ""
    }

    /// Collects active non-loopback IPv4 addresses (LAN `en*` first, then Tailscale `100.x` on `utun*`).
    private nonisolated static func collectLocalIPv4Addresses() -> [String] {
        var lanAddresses: [String] = []
        var tailscaleAddresses: [String] = []

        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let first = ifaddrPointer else {
            return []
        }
        defer { freeifaddrs(ifaddrPointer) }

        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = current {
            let addr = ptr.pointee
            defer { current = addr.ifa_next }

            guard let namePtr = addr.ifa_name,
                  let sockAddr = addr.ifa_addr,
                  sockAddr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = String(cString: namePtr)
            let isUp = (addr.ifa_flags & UInt32(IFF_UP)) != 0
            let isLoopback = (addr.ifa_flags & UInt32(IFF_LOOPBACK)) != 0
            guard isUp, !isLoopback else { continue }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                sockAddr,
                socklen_t(sockAddr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ip = String(cString: hostBuffer)
            if ip.hasPrefix("169.254.") { continue } // Skip link-local fallback addresses

            if name.hasPrefix("en"), !lanAddresses.contains(ip) {
                lanAddresses.append(ip)
            } else if name.hasPrefix("utun"), ip.hasPrefix("100."), !tailscaleAddresses.contains(ip) {
                tailscaleAddresses.append(ip)
            }
        }

        return Array((lanAddresses + tailscaleAddresses).prefix(2))
    }
}

private final class ListenerCancelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private let action: @MainActor () -> Void

    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    func fire() {
        lock.lock()
        guard !fired else { lock.unlock(); return }
        fired = true
        lock.unlock()
        Task { @MainActor in
            action()
        }
    }
}

private enum PairedDevicesKeychain {
    private static let service = "com.macpeek.host.pairedDevices"
    private static let account = "devices.v1"

    static func save(_ devices: [PairedDeviceRecord]) {
        guard let data = try? JSONEncoder().encode(devices) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    static func load() -> [PairedDeviceRecord] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let decoded = try? JSONDecoder().decode([PairedDeviceRecord].self, from: data) else {
            return []
        }
        return decoded
    }
}

private final class VideoBackpressureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlightFrames = 0
    private var inFlightBytes = 0
    private var maxInFlightBytes: Int
    private var needsKeyframe = false
    private let maxInFlightFrames = 2
    private let maxKeyframeStallBytes = 2 * 1024 * 1024

    init(maxInFlightBytes: Int) {
        self.maxInFlightBytes = maxInFlightBytes
    }

    func setMaxInFlightBytes(_ bytes: Int) {
        lock.lock()
        maxInFlightBytes = max(64 * 1024, bytes)
        lock.unlock()
    }

    func shouldSend(isKeyframe: Bool, byteCount: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isKeyframe {
            guard inFlightBytes < maxKeyframeStallBytes else {
                needsKeyframe = true
                return false
            }
            inFlightFrames += 1
            inFlightBytes += byteCount
            needsKeyframe = false
            return true
        }
        if inFlightFrames >= maxInFlightFrames || inFlightBytes >= maxInFlightBytes {
            needsKeyframe = true
            return false
        }
        inFlightFrames += 1
        inFlightBytes += byteCount
        return true
    }

    func didCompleteSend(byteCount: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        inFlightFrames = max(0, inFlightFrames - 1)
        inFlightBytes = max(0, inFlightBytes - byteCount)
        if inFlightFrames == 0 && needsKeyframe {
            needsKeyframe = false
            return true
        }
        return false
    }
}

private final class FramedPacketReader: @unchecked Sendable {
    private let connection: NWConnection
    private var buffer = Data()
    private var cursor = 0

    init(connection: NWConnection) {
        self.connection = connection
    }

    func readPacket() async throws -> (UInt8, Data) {
        let header = try await readExact(StreamConstants.headerSize)
        let typeByte = header[header.startIndex]
        let length = Int(StreamCodec.readUInt32BE(header, at: 1))
        guard length >= 0, length <= StreamConstants.maxPayloadSize else {
            throw NSError(
                domain: "MacPeekHost.FramedPacketReader",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Invalid packet length: \(length)"]
            )
        }
        let payload = length > 0 ? try await readExact(length) : Data()
        return (typeByte, payload)
    }

    private func readExact(_ count: Int) async throws -> Data {
        while buffer.count - cursor < count {
            let chunk = try await receiveChunk()
            if cursor >= buffer.count {
                buffer.removeAll(keepingCapacity: true)
                cursor = 0
            } else if cursor > 65_536 && cursor > buffer.count / 2 {
                buffer.removeFirst(cursor)
                cursor = 0
            }
            buffer.append(chunk)
        }
        let start = buffer.startIndex + cursor
        let slice = Data(buffer[start..<(start + count)])
        cursor += count
        if cursor >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            cursor = 0
        }
        return slice
    }

    private func receiveChunk() async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        }
    }
}
