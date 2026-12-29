import CoreAudio
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.network
import IOKit.pwr_mgt
import Network
import Observation
import Security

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

    private(set) var hasScreenRecording = InputInjector.hasScreenRecordingPermission
    private(set) var hasAccessibility = InputInjector.hasAccessibilityPermission

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var listenerGeneration: UInt64 = 0
    @ObservationIgnored private var activeConnection: NWConnection?
    @ObservationIgnored private var activeReceiveTask: Task<Void, Never>?
    @ObservationIgnored private var activeStreamer: ScreenStreamer?
    @ObservationIgnored private var heldDragButton: StreamMouseButton?
    @ObservationIgnored private var sleepAssertionID: IOPMAssertionID = 0
    @ObservationIgnored private var hasSleepAssertion = false
    @ObservationIgnored private var pinRotationTask: Task<Void, Never>?
    @ObservationIgnored private var lockStateTask: Task<Void, Never>?
    @ObservationIgnored private var isProcessingUnlock = false
    @ObservationIgnored private var mutedOutputDeviceID: AudioDeviceID?
    @ObservationIgnored private var savedOutputMuteState: UInt32?

    private let networkQueue = DispatchQueue(label: "com.macpeek.host.network", qos: .userInteractive)

    init() {
        pairedDevices = PairedDevicesKeychain.load()
        restorePersistedMuteIfNeeded()
        keepMacAwake = UserDefaults.standard.bool(forKey: Self.keepAwakeDefaultsKey)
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

    func setKeepMacAwake(_ enabled: Bool) {
        keepMacAwake = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keepAwakeDefaultsKey)
        updateSleepAssertion(enabled: enabled)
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
                try await Self.waitForReady(connection: connection, queue: clientQueue, timeoutSeconds: 6.0)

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

                let streamer = ScreenStreamer(
                    onConfig: { sps, pps in
                        Self.send(StreamCodec.encodeVideoConfig(sps: sps, pps: pps), on: connection)
                    },
                    onFrame: { isKeyframe, ptsUS, avccData in
                        Self.send(
                            StreamCodec.encodeVideoFrame(isKeyframe: isKeyframe, ptsMicroseconds: ptsUS, avccData: avccData),
                            on: connection
                        )
                    },
                    onAudioFrame: { sampleRate, channels, pcmData in
                        Self.send(
                            StreamCodec.encodeAudioFrame(sampleRate: sampleRate, channels: channels, pcmData: pcmData),
                            on: connection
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

                let dims: (width: Int, height: Int)
                do {
                    dims = try await Self.startCaptureWithTimeout(streamer: streamer, maxWidth: 1920, timeoutSeconds: 10)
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
                let claimed = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    // Re-check atomically in case another phone claimed the slot during capture startup.
                    if let activeID = self.connectedDeviceID,
                       self.activeConnection != nil,
                       activeID != authenticatedDeviceID {
                        return false
                    }
                    self.disconnectActiveClient()
                    self.activeConnection = connection
                    self.activeStreamer = streamer
                    self.connectedDeviceID = authenticatedDeviceID
                    self.connectedClientName = authenticatedDeviceName
                    self.streamResolution = "\(dims.width)×\(dims.height) • 60 fps"
                    self.statusMessage = "Streaming to \(authenticatedDeviceName)"
                    self.lastError = nil
                    return true
                }
                guard claimed else {
                    await streamer.stop()
                    let owner = await self?.activeSessionOwnerName(excluding: authenticatedDeviceID) ?? "another device"
                    Self.send(
                        StreamCodec.encodeError("Your Mac is already connected to \(owner). Disconnect it first."),
                        on: connection
                    )
                    connection.cancel()
                    return
                }

                Self.send(StreamCodec.encodeStreamInfo(width: dims.width, height: dims.height, hostName: hostName), on: connection)
                let initialLocked = InputInjector.isScreenLocked
                Self.send(StreamCodec.encodeLockState(locked: initialLocked), on: connection)
                await self?.startLockStateMonitor(for: connection, initialLocked: initialLocked)

                while !Task.isCancelled {
                    let (msgRaw, body) = try await reader.readPacket()
                    guard let msgType = StreamMessageType(rawValue: msgRaw) else { continue }
                    await self?.handleClientMessage(type: msgType, payload: body, streamer: streamer, connection: connection)
                }
            } catch is CancellationError {
                // Normal disconnect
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
        maxWidth: Int,
        timeoutSeconds: Double
    ) async throws -> (width: Int, height: Int) {
        try await withThrowingTaskGroup(of: (width: Int, height: Int).self) { group in
            group.addTask {
                try await streamer.start(maxWidth: maxWidth)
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
        restoreDefaultMacOutputMuteIfNeeded()
        heldDragButton = nil
        isProcessingUnlock = false
        lockStateTask?.cancel()
        lockStateTask = nil
        activeReceiveTask?.cancel()
        activeReceiveTask = nil
        activeConnection?.cancel()
        activeConnection = nil

        let streamer = activeStreamer
        activeStreamer = nil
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

    private nonisolated static func send(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { _ in })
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
