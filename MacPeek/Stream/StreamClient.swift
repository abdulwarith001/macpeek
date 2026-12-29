import CoreMedia
import Foundation
import Network
import Observation

/// Low-latency hardware H.264 stream client connecting to `MacPeek Host` (`_macpeek._tcp.`).
/// Uses a rotating QR code once to exchange a permanent 256-bit device key stored in Keychain.
@MainActor
@Observable
final class StreamClient {
    private(set) var state: StreamSessionState = .idle
    private(set) var desktopSize: CGSize = .zero

    @ObservationIgnored var onPairedCredential: ((PairedCredential) -> Void)?
    @ObservationIgnored var onWakeAddresses: (([String]) -> Void)?
    @ObservationIgnored var onVideoConfig: ((Data, Data) -> Void)?
    @ObservationIgnored var onVideoFrame: ((Bool, UInt64, Data) -> Void)?
    @ObservationIgnored var onAudioFrame: ((UInt32, UInt8, Data) -> Void)?
    @ObservationIgnored var onLockStateChange: ((Bool) -> Void)?
    @ObservationIgnored var onUnlockResult: ((Bool, String) -> Void)?

    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var lastMoveSendTime: CFAbsoluteTime = 0
    @ObservationIgnored private var pendingMove: (x: Float, y: Float)?
    @ObservationIgnored private var moveFlushScheduled = false

    private let networkQueue = DispatchQueue(label: "com.macpeek.stream.network", qos: .userInteractive)

    func connect(host: String, port: UInt16, authMode: StreamAuthMode) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            state = .failed(message: "Invalid port: \(port)", needsPIN: false)
            return
        }
        connect(endpoint: .hostPort(host: NWEndpoint.Host(host), port: nwPort), authMode: authMode)
    }

    func connect(endpoint: NWEndpoint, authMode: StreamAuthMode) {
        disconnect(silent: true)
        state = .connecting

        let parameters = StreamTLS.makeClientParameters(authMode: authMode)
        let conn = NWConnection(to: endpoint, using: parameters)
        self.connection = conn

        let queue = networkQueue
        receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
            let reader = ClientPacketReader(connection: conn)
            var didCompleteAuth = false
            do {
                try await Self.waitForReady(connection: conn, queue: queue, timeoutSeconds: 6.0)
                await MainActor.run { [weak self] in
                    self?.state = .authenticating
                }

                switch authMode {
                case .pairing(let pin, let deviceName):
                    Self.send(
                        StreamCodec.encodePairRequest(
                            pin: pin,
                            deviceName: deviceName,
                            clientID: KeychainStore.persistentClientID()
                        ),
                        on: conn
                    )
                case .device(let credential):
                    Self.send(StreamCodec.encodeDeviceAuth(deviceID: credential.deviceID, deviceName: DeviceModelName.current), on: conn)
                }

                while !Task.isCancelled {
                    let (typeRaw, payload) = try await reader.readPacket()
                    guard let msgType = StreamMessageType(rawValue: typeRaw) else { continue }

                    switch msgType {
                    case .pairApproved:
                        guard let credential = StreamCodec.decodePairApproved(payload) else {
                            await MainActor.run { [weak self] in
                                self?.state = .failed(message: "Received malformed device key from Mac.", needsPIN: true)
                            }
                            conn.cancel()
                            return
                        }
                        didCompleteAuth = true
                        await MainActor.run { [weak self] in
                            self?.onPairedCredential?(credential)
                            self?.state = .initializing
                        }

                    case .authResult:
                        guard payload.count >= 1 else { continue }
                        let ok = payload[payload.startIndex] != 0
                        if !ok {
                            let reason = String(decoding: payload.dropFirst(), as: UTF8.self)
                            await MainActor.run { [weak self] in
                                self?.state = .failed(
                                    message: reason.isEmpty ? "Authentication failed. Scan the current QR code in MacPeek Host." : reason,
                                    needsPIN: true
                                )
                            }
                            conn.cancel()
                            return
                        }
                        didCompleteAuth = true
                        await MainActor.run { [weak self] in
                            self?.state = .initializing
                        }

                    case .streamInfo:
                        guard let info = StreamCodec.decodeStreamInfo(payload) else { continue }
                        guard info.protocolVersion == StreamConstants.protocolVersion else {
                            await MainActor.run { [weak self] in
                                self?.state = .failed(
                                    message: "MacPeek Host on your Mac uses protocol v\(info.protocolVersion), while this app expects v\(StreamConstants.protocolVersion). Please update both apps from macpeek.enigmare.xyz.",
                                    needsPIN: false
                                )
                            }
                            conn.cancel()
                            return
                        }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.desktopSize = CGSize(width: info.width, height: info.height)
                            self.state = .connected(desktopName: info.hostName, width: info.width, height: info.height)
                        }

                    case .hostWakeInfo:
                        let macAddresses = StreamCodec.decodeHostWakeInfo(payload)
                        if !macAddresses.isEmpty {
                            await MainActor.run { [weak self] in
                                self?.onWakeAddresses?(macAddresses)
                            }
                        }

                    case .videoConfig:
                        if let (sps, pps) = StreamCodec.decodeVideoConfig(payload) {
                            await MainActor.run { [weak self] in
                                self?.onVideoConfig?(sps, pps)
                            }
                        }

                    case .videoFrame:
                        guard payload.count > 9 else { continue }
                        let s = payload.startIndex
                        let isKeyframe = payload[s] != 0
                        let ptsUS = StreamCodec.readUInt64BE(payload, at: 1)
                        let avcc = Data(payload[(s + 9)..<payload.endIndex])
                        await MainActor.run { [weak self] in
                            self?.onVideoFrame?(isKeyframe, ptsUS, avcc)
                        }

                    case .audioFrame:
                        if let audio = StreamCodec.decodeAudioFrame(payload) {
                            await MainActor.run { [weak self] in
                                self?.onAudioFrame?(audio.sampleRate, audio.channels, audio.pcmData)
                            }
                        }

                    case .error:
                        let msg = String(decoding: payload, as: UTF8.self)
                        await MainActor.run { [weak self] in
                            self?.state = .failed(message: msg, needsPIN: false)
                        }
                        conn.cancel()
                        return

                    case .lockState:
                        if let locked = StreamCodec.decodeLockState(payload) {
                            await MainActor.run { [weak self] in
                                self?.onLockStateChange?(locked)
                            }
                        }

                    case .unlockResult:
                        if let (ok, message) = StreamCodec.decodeUnlockResult(payload) {
                            await MainActor.run { [weak self] in
                                self?.onUnlockResult?(ok, message)
                            }
                        }

                    default:
                        break
                    }
                }
            } catch is CancellationError {
                // Normal disconnect
            } catch let error as StreamError {
                let completedAuth = didCompleteAuth
                await MainActor.run { [weak self] in
                    guard let self, self.connection === conn else { return }
                    let msg = error.localizedDescription
                    let isAuthOrTLSFailure = !completedAuth && (
                        msg.localizedCaseInsensitiveContains("tls")
                            || msg.localizedCaseInsensitiveContains("handshake")
                            || msg.localizedCaseInsensitiveContains("decrypt")
                            || msg.localizedCaseInsensitiveContains("alert")
                            || msg.localizedCaseInsensitiveContains("closed")
                            || msg.localizedCaseInsensitiveContains("reset")
                            || msg.localizedCaseInsensitiveContains("timed out")
                    )
                    if isAuthOrTLSFailure {
                        let promptMessage: String
                        switch authMode {
                        case .pairing:
                            promptMessage = "Invalid or expired QR code. Scan the current code in your Mac's menu bar."
                        case .device:
                            promptMessage = "This iPhone was unpaired or revoked from your Mac. Scan the QR code in MacPeek Host to pair again."
                        }
                        self.state = .failed(message: promptMessage, needsPIN: true)
                    } else {
                        self.state = .failed(message: msg, needsPIN: false)
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.connection === conn else { return }
                    self.state = .failed(message: error.localizedDescription, needsPIN: false)
                }
            }
        }
    }

    /// Performs one-time QR token pairing and returns the minted 256-bit `PairedCredential`.
    /// Fails fast (6s timeout) on invalid/expired token, lockout, or unreachable Mac so the UI
    /// never transitions into landscape before auth succeeds.
    static func pair(
        endpoint: NWEndpoint?,
        host: String?,
        port: UInt16,
        pin: String,
        deviceName: String
    ) async throws -> PairedCredential {
        let resolvedEndpoint: NWEndpoint
        if let endpoint {
            resolvedEndpoint = endpoint
        } else if let host, let nwPort = NWEndpoint.Port(rawValue: port) {
            resolvedEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        } else {
            throw StreamError.connectionFailed("Invalid Mac address or port.")
        }

        let authMode = StreamAuthMode.pairing(pin: pin, deviceName: deviceName)
        let conn = NWConnection(to: resolvedEndpoint, using: StreamTLS.makeClientParameters(authMode: authMode))
        let queue = DispatchQueue(label: "com.macpeek.stream.pair", qos: .userInitiated)
        let reader = ClientPacketReader(connection: conn)
        defer { conn.cancel() }

        do {
            try await waitForReady(connection: conn, queue: queue, timeoutSeconds: 6.0)
            send(
                StreamCodec.encodePairRequest(
                    pin: pin,
                    deviceName: deviceName,
                    clientID: KeychainStore.persistentClientID()
                ),
                on: conn
            )

            while true {
                let (typeRaw, payload) = try await reader.readPacket()
                guard let msgType = StreamMessageType(rawValue: typeRaw) else { continue }
                switch msgType {
                case .pairApproved:
                    guard let credential = StreamCodec.decodePairApproved(payload) else {
                        throw StreamError.invalidPacket("Received malformed device key from Mac.")
                    }
                    return credential
                case .authResult:
                    let reason = String(decoding: payload.dropFirst(), as: UTF8.self)
                    throw StreamError.connectionFailed(reason.isEmpty ? "Invalid or expired QR code." : reason)
                case .error:
                    throw StreamError.connectionFailed(String(decoding: payload, as: UTF8.self))
                default:
                    continue
                }
            }
        } catch let error as StreamError {
            let msg = error.localizedDescription
            if msg.localizedCaseInsensitiveContains("tls")
                || msg.localizedCaseInsensitiveContains("handshake")
                || msg.localizedCaseInsensitiveContains("decrypt")
                || msg.localizedCaseInsensitiveContains("alert")
                || msg.localizedCaseInsensitiveContains("closed")
                || msg.localizedCaseInsensitiveContains("reset")
                || msg.localizedCaseInsensitiveContains("timed out") {
                throw StreamError.connectionFailed("Invalid or expired QR code. Scan the current code in your Mac's menu bar.")
            }
            throw error
        }
    }

    func disconnect(silent: Bool = false) {
        receiveTask?.cancel()
        receiveTask = nil
        connection?.cancel()
        connection = nil
        pendingMove = nil
        moveFlushScheduled = false
        if !silent {
            state = .disconnected(reason: nil)
        }
    }

    func requestKeyframe() {
        guard let connection else { return }
        Self.send(StreamCodec.encodePacket(type: .requestKeyframe), on: connection)
    }

    private func normalized(_ x: Int, _ y: Int) -> (Float, Float) {
        let w = max(1, Float(desktopSize.width))
        let h = max(1, Float(desktopSize.height))
        return (
            max(0, min(1, Float(x) / w)),
            max(0, min(1, Float(y) / h))
        )
    }

    func sendPointerMove(x: Int, y: Int) {
        guard let connection else { return }
        let (nx, ny) = normalized(x, y)
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastMoveSendTime >= 0.008 {
            lastMoveSendTime = now
            pendingMove = nil
            Self.send(StreamCodec.encodePointerMove(xNorm: nx, yNorm: ny), on: connection)
        } else {
            pendingMove = (nx, ny)
            if !moveFlushScheduled {
                moveFlushScheduled = true
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(8))
                    guard let self, let conn = self.connection else { return }
                    self.moveFlushScheduled = false
                    if let move = self.pendingMove {
                        self.pendingMove = nil
                        self.lastMoveSendTime = CFAbsoluteTimeGetCurrent()
                        Self.send(StreamCodec.encodePointerMove(xNorm: move.x, yNorm: move.y), on: conn)
                    }
                }
            }
        }
    }

    func sendPointerButton(x: Int, y: Int, button: StreamMouseButton, down: Bool) {
        guard let connection else { return }
        pendingMove = nil
        let (nx, ny) = normalized(x, y)
        Self.send(StreamCodec.encodePointerButton(button: button, down: down, xNorm: nx, yNorm: ny), on: connection)
    }

    func sendClick(x: Int, y: Int, button: StreamMouseButton = .left, count: Int = 1) {
        guard let connection else { return }
        pendingMove = nil
        let (nx, ny) = normalized(x, y)
        Self.send(StreamCodec.encodePointerClick(button: button, count: UInt8(clamping: count), xNorm: nx, yNorm: ny), on: connection)
    }

    func sendPixelScroll(x: Int, y: Int, dx: CGFloat, dy: CGFloat) {
        guard let connection else { return }
        let (nx, ny) = normalized(x, y)
        Self.send(StreamCodec.encodeScrollPixel(dx: Float(dx), dy: Float(dy), xNorm: nx, yNorm: ny), on: connection)
    }

    func sendKey(keysym: UInt32, down: Bool) {
        guard let connection else { return }
        Self.send(StreamCodec.encodeKeyEvent(keysym: keysym, down: down), on: connection)
    }

    func tapKey(keysym: UInt32, modifiers: [UInt32] = []) {
        for mod in modifiers {
            sendKey(keysym: mod, down: true)
        }
        sendKey(keysym: keysym, down: true)
        sendKey(keysym: keysym, down: false)
        for mod in modifiers.reversed() {
            sendKey(keysym: mod, down: false)
        }
    }

    func sendText(_ text: String, modifiers: [UInt32] = []) {
        for ch in text {
            guard let keysym = MacKeysym.forCharacter(ch) else { continue }
            tapKey(keysym: keysym, modifiers: modifiers)
        }
    }

    func sendClipboardText(_ text: String, pasteAfter: Bool) throws {
        guard let connection else {
            throw StreamError.connectionClosed
        }
        Self.send(StreamCodec.encodeClipboard(text: text, pasteAfter: pasteAfter), on: connection)
    }

    func sendUnlockPassword(_ passwordData: Data) throws {
        guard let connection else {
            throw StreamError.connectionClosed
        }
        Self.send(StreamCodec.encodeUnlockMac(passwordData: passwordData), on: connection)
    }

    func sendSetAudioEnabled(enabled: Bool, muteMacSpeakers: Bool) {
        guard let connection else { return }
        Self.send(
            StreamCodec.encodeSetAudioEnabled(enabled: enabled, muteMacSpeakers: muteMacSpeakers),
            on: connection
        )
    }

    /// Sends `setAudioEnabled(false)` and waits for it to flush (up to 350ms) before cancelling
    /// the socket so the Mac unmutes immediately when MacPeek leaves the foreground or disconnects.
    func disconnectAfterDisablingAudio(silent: Bool = true, completion: (@MainActor () -> Void)? = nil) {
        receiveTask?.cancel()
        receiveTask = nil
        let conn = connection
        connection = nil
        pendingMove = nil
        moveFlushScheduled = false
        if !silent {
            state = .disconnected(reason: nil)
        }
        guard let conn else {
            completion?()
            return
        }

        final class OnceGate: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            private let action: () -> Void
            init(_ action: @escaping () -> Void) { self.action = action }
            func fire() {
                lock.lock()
                guard !fired else {
                    lock.unlock()
                    return
                }
                fired = true
                lock.unlock()
                action()
            }
        }

        let finish = OnceGate {
            conn.cancel()
            Task { @MainActor in
                completion?()
            }
        }

        let packet = StreamCodec.encodeSetAudioEnabled(enabled: false, muteMacSpeakers: false)
        conn.send(content: packet, completion: .contentProcessed { _ in
            finish.fire()
        })
        networkQueue.asyncAfter(deadline: .now() + 0.35) {
            finish.fire()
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
                if gate.resume(.failure(StreamError.connectionFailed("Connection timed out."))) {
                    connection.cancel()
                }
            }
            gate.setTimeoutWork(timeoutWork)
            queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.resume(.success(()))
                case .waiting(let error):
                    if case .tls = error {
                        if gate.resume(.failure(StreamError.connectionFailed("TLS handshake failed: \(error.localizedDescription)"))) {
                            connection.cancel()
                        }
                    }
                case .failed(let error):
                    if case .tls = error {
                        gate.resume(.failure(StreamError.connectionFailed("TLS handshake failed: \(error.localizedDescription)")))
                    } else {
                        gate.resume(.failure(StreamError.connectionFailed(error.localizedDescription)))
                    }
                case .cancelled:
                    gate.resume(.failure(CancellationError()))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }
}

private final class ClientPacketReader: @unchecked Sendable {
    private let connection: NWConnection
    private var buffer = Data()
    private var cursor = 0

    init(connection: NWConnection) {
        self.connection = connection
        self.buffer.reserveCapacity(524_288)
    }

    func readPacket() async throws -> (UInt8, Data) {
        let header = try await readExact(StreamConstants.headerSize)
        let typeByte = header[header.startIndex]
        let length = Int(StreamCodec.readUInt32BE(header, at: 1))
        guard length >= 0, length <= StreamConstants.maxPayloadSize else {
            throw StreamError.invalidPacket("Invalid stream packet length: \(length)")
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
            } else if cursor > 131_072 && cursor > buffer.count / 2 {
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
            connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: StreamError.connectionFailed(error.localizedDescription))
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(throwing: StreamError.connectionClosed)
                } else {
                    continuation.resume(throwing: StreamError.connectionClosed)
                }
            }
        }
    }
}
