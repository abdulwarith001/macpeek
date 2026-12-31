import CoreMedia
import CryptoKit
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
    private(set) var keepAwakeActive = false
    private(set) var keepAwakeExpiresAt: Date?

    @ObservationIgnored var onPairedCredential: ((PairedCredential) -> Void)?
    @ObservationIgnored var onWakeAddresses: (([String]) -> Void)?
    @ObservationIgnored var onVideoConfig: ((Data, Data) -> Void)?
    @ObservationIgnored var onVideoFrame: ((Bool, UInt64, Data) -> Void)?
    @ObservationIgnored var onAudioFrame: ((UInt32, UInt8, Data) -> Void)?
    @ObservationIgnored var onRemoteCursorPosition: ((Float, Float) -> Void)?
    @ObservationIgnored var onLockStateChange: ((Bool) -> Void)?
    @ObservationIgnored var onUnlockResult: ((Bool, String) -> Void)?
    @ObservationIgnored var onTerminalOutput: ((Data) -> Void)?
    @ObservationIgnored var onTerminalClosed: ((Int32, String) -> Void)?

    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var lastMoveSendTime: CFAbsoluteTime = 0
    @ObservationIgnored private var pendingMove: (x: Float, y: Float)?
    @ObservationIgnored private var moveFlushScheduled = false
    @ObservationIgnored private var nextRequestID: UInt32 = 1
    @ObservationIgnored private var pendingDirRequests: [UInt32: CheckedContinuation<StreamCodec.DirListingPayload, Error>] = [:]
    @ObservationIgnored private var pendingThumbRequests: [UInt32: CheckedContinuation<Data?, Never>] = [:]
    @ObservationIgnored private var pendingAppIconRequests: [UInt32: CheckedContinuation<Data?, Never>] = [:]
    @ObservationIgnored private var pendingSearchRequests: [UInt32: CheckedContinuation<StreamCodec.SearchResultsPayload, Error>] = [:]
    @ObservationIgnored private var pendingAppsRequests: [UInt32: CheckedContinuation<[StreamCodec.MacAppInfo], Error>] = [:]
    @ObservationIgnored private var pendingAppActionResults: [UInt32: CheckedContinuation<(ok: Bool, message: String), Error>] = [:]
    @ObservationIgnored private var pendingSystemStatsRequests: [UInt32: CheckedContinuation<StreamCodec.SystemStatsPayload, Error>] = [:]
    @ObservationIgnored private var pendingClipboardRequests: [UInt32: CheckedContinuation<StreamCodec.ClipboardHistoryPayload, Error>] = [:]
    @ObservationIgnored private var pendingClipboardImageRequests: [UInt32: CheckedContinuation<Data?, Never>] = [:]
    @ObservationIgnored private var pendingControlsRequests: [UInt32: CheckedContinuation<StreamCodec.MacControlsState, Error>] = [:]
    @ObservationIgnored private var pendingStorageRequests: [UInt32: CheckedContinuation<StreamCodec.StorageBreakdownPayload, Error>] = [:]
    @ObservationIgnored private var pendingTrashResults: [UInt32: CheckedContinuation<(ok: Bool, message: String), Error>] = [:]
    @ObservationIgnored private var pendingFileManageResults: [UInt32: CheckedContinuation<(ok: Bool, message: String), Error>] = [:]
    @ObservationIgnored private var pendingFileResults: [UInt32: CheckedContinuation<(ok: Bool, message: String), Error>] = [:]
    @ObservationIgnored private var earlyFileResults: [UInt32: (ok: Bool, message: String)] = [:]
    @ObservationIgnored private var activeTransferIDs: Set<UInt32> = []
    @ObservationIgnored private var activePulls: [UInt32: ActivePullTransfer] = [:]

    private struct ActivePullTransfer {
        let transferID: UInt32
        let fileName: String
        let totalSize: UInt64
        let tempURL: URL
        let handle: FileHandle
        var receivedBytes: UInt64 = 0
        var hasher = SHA256()
        let onProgress: @MainActor (String, Double) -> Void
        let continuation: CheckedContinuation<(url: URL, fileName: String), Error>
    }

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
                try await Self.waitForReady(connection: conn, queue: queue, timeoutSeconds: 12.0)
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

                    case .cursorPosition:
                        if let pos = StreamCodec.decodeCursorPosition(payload) {
                            await MainActor.run { [weak self] in
                                self?.onRemoteCursorPosition?(pos.xNorm, pos.yNorm)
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

                    case .dirListing:
                        if let (requestID, listing) = StreamCodec.decodeDirListing(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingDirRequests.removeValue(forKey: requestID)?.resume(returning: listing)
                            }
                        }

                    case .fileResult:
                        if let (transferID, ok, message) = StreamCodec.decodeFileResult(payload) {
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                if let continuation = self.pendingFileResults.removeValue(forKey: transferID) {
                                    continuation.resume(returning: (ok, message))
                                } else if let pull = self.activePulls.removeValue(forKey: transferID) {
                                    try? pull.handle.close()
                                    try? FileManager.default.removeItem(at: pull.tempURL)
                                    pull.continuation.resume(throwing: StreamError.invalidPacket(message.isEmpty ? "Download failed." : message))
                                } else if self.activeTransferIDs.contains(transferID) {
                                    self.earlyFileResults[transferID] = (ok, message)
                                }
                            }
                        }

                    case .filePullStart:
                        if let start = StreamCodec.decodeFilePullStart(payload) {
                            await MainActor.run { [weak self] in
                                self?.handleFilePullStart(transferID: start.transferID, totalSize: start.totalSize, fileName: start.fileName)
                            }
                        }

                    case .filePullChunk:
                        if let chunk = StreamCodec.decodeFilePullChunk(payload) {
                            await MainActor.run { [weak self] in
                                self?.handleFilePullChunk(transferID: chunk.transferID, offset: chunk.offset, chunk: chunk.chunk)
                            }
                        }

                    case .filePullEnd:
                        if let end = StreamCodec.decodeFilePullEnd(payload) {
                            await MainActor.run { [weak self] in
                                self?.handleFilePullEnd(transferID: end.transferID, expectedSHA256: end.sha256)
                            }
                        }

                    case .thumbnailResult:
                        if let thumb = StreamCodec.decodeThumbnailResult(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingThumbRequests.removeValue(forKey: thumb.requestID)?.resume(returning: thumb.jpegData)
                            }
                        }

                    case .keepAwakeState:
                        if let state = StreamCodec.decodeKeepAwakeState(payload) {
                            await MainActor.run { [weak self] in
                                self?.keepAwakeActive = state.active
                                self?.keepAwakeExpiresAt = state.expiresAtUnix > 0
                                    ? Date(timeIntervalSince1970: TimeInterval(state.expiresAtUnix))
                                    : nil
                            }
                        }

                    case .searchResults:
                        if let (requestID, result) = StreamCodec.decodeSearchResults(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingSearchRequests.removeValue(forKey: requestID)?.resume(returning: result)
                            }
                        }

                    case .appsList:
                        if let (requestID, apps) = StreamCodec.decodeAppsList(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingAppsRequests.removeValue(forKey: requestID)?.resume(returning: apps)
                            }
                        }

                    case .appActionResult:
                        if let (requestID, ok, message) = StreamCodec.decodeAppActionResult(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingAppActionResults.removeValue(forKey: requestID)?.resume(returning: (ok, message))
                            }
                        }

                    case .systemStats:
                        if let (requestID, stats) = StreamCodec.decodeSystemStats(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingSystemStatsRequests.removeValue(forKey: requestID)?.resume(returning: stats)
                            }
                        }

                    case .clipboardHistory:
                        if let (requestID, history) = StreamCodec.decodeClipboardHistory(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingClipboardRequests.removeValue(forKey: requestID)?.resume(returning: history)
                            }
                        }

                    case .clipboardImageResult:
                        if let result = StreamCodec.decodeClipboardImageResult(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingClipboardImageRequests.removeValue(forKey: result.requestID)?.resume(returning: result.jpegData)
                            }
                        }

                    case .macControlsState:
                        if let (requestID, state) = StreamCodec.decodeMacControlsState(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingControlsRequests.removeValue(forKey: requestID)?.resume(returning: state)
                            }
                        }

                    case .storageBreakdown:
                        if let (requestID, breakdown) = StreamCodec.decodeStorageBreakdown(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingStorageRequests.removeValue(forKey: requestID)?.resume(returning: breakdown)
                            }
                        }

                    case .trashItemResult:
                        if let result = StreamCodec.decodeTrashItemResult(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingTrashResults.removeValue(forKey: result.requestID)?.resume(
                                    returning: (result.ok, result.message)
                                )
                            }
                        }

                    case .fileManageResult:
                        if let result = StreamCodec.decodeFileManageResult(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingFileManageResults.removeValue(forKey: result.requestID)?.resume(
                                    returning: (result.ok, result.message)
                                )
                            }
                        }

                    case .terminalOutput:
                        await MainActor.run { [weak self] in
                            self?.onTerminalOutput?(payload)
                        }

                    case .terminalClosed:
                        if let closed = StreamCodec.decodeTerminalClosed(payload) {
                            await MainActor.run { [weak self] in
                                self?.onTerminalClosed?(closed.exitCode, closed.message)
                            }
                        }

                    case .appIconResult:
                        if let icon = StreamCodec.decodeAppIconResult(payload) {
                            await MainActor.run { [weak self] in
                                self?.pendingAppIconRequests.removeValue(forKey: icon.requestID)?.resume(returning: icon.pngData)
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
                            || msg.localizedCaseInsensitiveContains("bad_record_mac")
                            || msg.localizedCaseInsensitiveContains("unknown_psk_identity")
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
            try await waitForReady(connection: conn, queue: queue, timeoutSeconds: 12.0)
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
        failPendingTransfers(with: StreamError.connectionClosed)
        if !silent {
            state = .disconnected(reason: nil)
        }
    }

    private func failPendingTransfers(with error: Error) {
        let dirPending = pendingDirRequests
        pendingDirRequests.removeAll()
        for continuation in dirPending.values {
            continuation.resume(throwing: error)
        }
        let filePending = pendingFileResults
        pendingFileResults.removeAll()
        earlyFileResults.removeAll()
        activeTransferIDs.removeAll()
        for continuation in filePending.values {
            continuation.resume(throwing: error)
        }
        let pulls = activePulls
        activePulls.removeAll()
        for pull in pulls.values {
            try? pull.handle.close()
            try? FileManager.default.removeItem(at: pull.tempURL)
            pull.continuation.resume(throwing: error)
        }
        let earlyPullWaiters = pendingPullWaiters
        pendingPullWaiters.removeAll()
        for waiter in earlyPullWaiters.values {
            waiter.continuation.resume(throwing: error)
        }
        let thumbs = pendingThumbRequests
        pendingThumbRequests.removeAll()
        for continuation in thumbs.values {
            continuation.resume(returning: nil)
        }
        let appIcons = pendingAppIconRequests
        pendingAppIconRequests.removeAll()
        for continuation in appIcons.values {
            continuation.resume(returning: nil)
        }
        let searches = pendingSearchRequests
        pendingSearchRequests.removeAll()
        for continuation in searches.values {
            continuation.resume(throwing: error)
        }
        let appsPending = pendingAppsRequests
        pendingAppsRequests.removeAll()
        for continuation in appsPending.values {
            continuation.resume(throwing: error)
        }
        let appActions = pendingAppActionResults
        pendingAppActionResults.removeAll()
        for continuation in appActions.values {
            continuation.resume(throwing: error)
        }
        let statsPending = pendingSystemStatsRequests
        pendingSystemStatsRequests.removeAll()
        for continuation in statsPending.values {
            continuation.resume(throwing: error)
        }
        let clipPending = pendingClipboardRequests
        pendingClipboardRequests.removeAll()
        for continuation in clipPending.values {
            continuation.resume(throwing: error)
        }
        let clipImgPending = pendingClipboardImageRequests
        pendingClipboardImageRequests.removeAll()
        for continuation in clipImgPending.values {
            continuation.resume(returning: nil)
        }
        let controlsPending = pendingControlsRequests
        pendingControlsRequests.removeAll()
        for continuation in controlsPending.values {
            continuation.resume(throwing: error)
        }
        let storagePending = pendingStorageRequests
        pendingStorageRequests.removeAll()
        for continuation in storagePending.values {
            continuation.resume(throwing: error)
        }
        let trashPending = pendingTrashResults
        pendingTrashResults.removeAll()
        for continuation in trashPending.values {
            continuation.resume(throwing: error)
        }
        let managePending = pendingFileManageResults
        pendingFileManageResults.removeAll()
        for continuation in managePending.values {
            continuation.resume(throwing: error)
        }
        onTerminalClosed?(-1, "Disconnected from Mac.")
    }

    /// Cancels in-flight file uploads or downloads without closing the Mac stream.
    func cancelActiveTransfers() {
        let pulls = activePulls
        activePulls.removeAll()
        for pull in pulls.values {
            try? pull.handle.close()
            try? FileManager.default.removeItem(at: pull.tempURL)
            pull.continuation.resume(throwing: CancellationError())
        }
        let waiters = pendingPullWaiters
        pendingPullWaiters.removeAll()
        for waiter in waiters.values {
            waiter.continuation.resume(throwing: CancellationError())
        }
        let filePending = pendingFileResults
        pendingFileResults.removeAll()
        earlyFileResults.removeAll()
        activeTransferIDs.removeAll()
        for continuation in filePending.values {
            continuation.resume(throwing: CancellationError())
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

    func sendStreamQuality(_ mode: StreamQualityMode) {
        guard let connection else { return }
        Self.send(StreamCodec.encodeSetStreamQuality(mode), on: connection)
    }

    func sendHostCursorHidden(_ hidden: Bool) {
        guard let connection else { return }
        Self.send(StreamCodec.encodeSetHostCursorHidden(hidden), on: connection)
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
        failPendingTransfers(with: StreamError.connectionClosed)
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

    private nonisolated static func sendAsync(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: StreamError.connectionFailed(error.localizedDescription))
                } else {
                    continuation.resume(returning: ())
                }
            })
        }
    }

    func listDirectory(relativePath: String, includeFiles: Bool = false) async throws -> StreamCodec.DirListingPayload {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingDirRequests[requestID] = continuation
            Self.send(StreamCodec.encodeListDir(requestID: requestID, relativePath: relativePath, includeFiles: includeFiles), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                self?.pendingDirRequests.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out waiting for MacPeek Host. Make sure it's updated on your Mac.")
                )
            }
        }
    }

    func createDirectory(parentPath: String, name: String) async throws -> StreamCodec.DirListingPayload {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingDirRequests[requestID] = continuation
            Self.send(StreamCodec.encodeCreateDir(requestID: requestID, parentPath: parentPath, folderName: name), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                self?.pendingDirRequests.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out waiting for MacPeek Host. Make sure it's updated on your Mac.")
                )
            }
        }
    }

    /// Streams a file from disk in 256 KB chunks with backpressure and SHA-256 verification.
    /// Returns the saved Home-relative path reported by MacPeek Host (e.g. `"Downloads/photo.jpg"`).
    func sendFile(
        url: URL,
        directoryRelativePath: String,
        fileName: String,
        onProgress: @MainActor @escaping (Double) -> Void
    ) async throws -> String {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let totalSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard totalSize <= StreamConstants.maxFileTransferSize else {
            throw StreamError.invalidPacket("File exceeds the 2 GB transfer limit.")
        }

        let transferID = nextRequestID
        nextRequestID &+= 1
        activeTransferIDs.insert(transferID)
        defer {
            activeTransferIDs.remove(transferID)
            earlyFileResults.removeValue(forKey: transferID)
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let safeName = StreamCodec.sanitizeFileName(fileName)
        let startPacket = StreamCodec.encodeFileStart(
            transferID: transferID,
            totalSize: totalSize,
            dirPath: directoryRelativePath,
            fileName: safeName
        )
        try await Self.sendAsync(startPacket, on: conn)

        var hasher = SHA256()
        var offset: UInt64 = 0
        while true {
            try Task.checkCancellation()
            if let early = earlyFileResults.removeValue(forKey: transferID) {
                guard early.ok else {
                    throw StreamError.invalidPacket(early.message.isEmpty ? "Mac rejected the file transfer." : early.message)
                }
                return early.message
            }
            let chunk = try handle.read(upToCount: StreamConstants.fileChunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            let chunkPacket = StreamCodec.encodeFileChunk(transferID: transferID, offset: offset, chunk: chunk)
            try await Self.sendAsync(chunkPacket, on: conn)
            offset += UInt64(chunk.count)
            if totalSize > 0 {
                onProgress(min(1.0, Double(offset) / Double(totalSize)))
            }
        }
        onProgress(1.0)

        if let early = earlyFileResults.removeValue(forKey: transferID) {
            guard early.ok else {
                throw StreamError.invalidPacket(early.message.isEmpty ? "Mac rejected the file transfer." : early.message)
            }
            return early.message
        }

        let digest = Data(hasher.finalize())
        let endPacket = StreamCodec.encodeFileEnd(transferID: transferID, sha256: digest)
        let result: (ok: Bool, message: String) = try await withCheckedThrowingContinuation { continuation in
            pendingFileResults[transferID] = continuation
            Self.send(endPacket, on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.pendingFileResults.removeValue(forKey: transferID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out waiting for MacPeek Host to save the file.")
                )
            }
        }
        guard result.ok else {
            throw StreamError.invalidPacket(result.message.isEmpty ? "Mac rejected the file transfer." : result.message)
        }
        return result.message
    }

    @ObservationIgnored private var pendingPullWaiters: [UInt32: (
        onProgress: @MainActor (String, Double) -> Void,
        continuation: CheckedContinuation<(url: URL, fileName: String), Error>
    )] = [:]

    func setKeepAwake(durationMinutes: UInt16) {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeSetKeepAwake(durationMinutes: durationMinutes), on: conn)
    }

    func searchFiles(query: String) async throws -> StreamCodec.SearchResultsPayload {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingSearchRequests[requestID] = continuation
            Self.send(StreamCodec.encodeSearchFiles(requestID: requestID, query: query), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                self?.pendingSearchRequests.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("File search timed out.")
                )
            }
        }
    }

    func listApps() async throws -> [StreamCodec.MacAppInfo] {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingAppsRequests[requestID] = continuation
            Self.send(StreamCodec.encodeListApps(requestID: requestID), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.pendingAppsRequests.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out loading running apps.")
                )
            }
        }
    }

    func performAppAction(_ action: StreamCodec.AppActionKind, pid: Int32) async throws -> (ok: Bool, message: String) {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingAppActionResults[requestID] = continuation
            Self.send(StreamCodec.encodeAppAction(requestID: requestID, action: action, pid: pid), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.pendingAppActionResults.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("App action timed out.")
                )
            }
        }
    }

    func launchApp(bundleID: String) async throws -> (ok: Bool, message: String) {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingAppActionResults[requestID] = continuation
            Self.send(StreamCodec.encodeLaunchApp(requestID: requestID, bundleID: bundleID), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6))
                self?.pendingAppActionResults.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Launching app timed out.")
                )
            }
        }
    }

    func fetchSystemStats() async throws -> StreamCodec.SystemStatsPayload {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingSystemStatsRequests[requestID] = continuation
            Self.send(StreamCodec.encodeSystemStatsRequest(requestID: requestID), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.pendingSystemStatsRequests.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out reading system stats.")
                )
            }
        }
    }

    func fetchClipboardHistory() async throws -> StreamCodec.ClipboardHistoryPayload {
        guard let conn = connection, case .connected = state else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingClipboardRequests[requestID] = continuation
            Self.send(StreamCodec.encodeClipboardHistoryRequest(requestID: requestID), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.pendingClipboardRequests.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out reading Mac clipboard.")
                )
            }
        }
    }

    func clearMacClipboardHistory() {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeClearClipboardHistory(), on: conn)
    }

    func deleteMacClipboardItem(id: String) {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeDeleteClipboardItem(id: id), on: conn)
    }

    func fetchClipboardImage(id: String) async -> Data? {
        guard let conn = connection, case .connected = state else { return nil }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return await withCheckedContinuation { continuation in
            pendingClipboardImageRequests[requestID] = continuation
            Self.send(StreamCodec.encodeClipboardImageRequest(requestID: requestID, id: id), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                self?.pendingClipboardImageRequests.removeValue(forKey: requestID)?.resume(returning: nil)
            }
        }
    }

    func fetchMacControlsState() async throws -> StreamCodec.MacControlsState {
        guard let conn = connection, case .connected = state else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingControlsRequests[requestID] = continuation
            Self.send(StreamCodec.encodeMacControlsRequest(requestID: requestID), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.pendingControlsRequests.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out reading Mac controls.")
                )
            }
        }
    }

    func setMacVolume(volume: Float, isMuted: Bool) {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeSetMacVolume(volume: volume, isMuted: isMuted), on: conn)
    }

    func sendMacMediaKey(_ key: StreamCodec.MacMediaKey) {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeMacMediaKey(key), on: conn)
    }

    func sendMacSystemAction(_ action: StreamCodec.MacSystemAction, completion: (() -> Void)? = nil) {
        guard let conn = connection else {
            completion?()
            return
        }
        let packet = StreamCodec.encodeMacSystemAction(action)
        guard let completion else {
            Self.send(packet, on: conn)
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
            Task { @MainActor in
                completion()
            }
        }

        conn.send(content: packet, completion: .contentProcessed { _ in
            finish.fire()
        })
        networkQueue.asyncAfter(deadline: .now() + 0.5) {
            finish.fire()
        }
    }

    func fetchStorageBreakdown() async throws -> StreamCodec.StorageBreakdownPayload {
        guard let conn = connection, case .connected = state else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingStorageRequests[requestID] = continuation
            Self.send(StreamCodec.encodeStorageBreakdownRequest(requestID: requestID), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(30))
                self?.pendingStorageRequests.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out scanning Mac storage.")
                )
            }
        }
    }

    func moveItemToTrash(path: String) async throws -> (ok: Bool, message: String) {
        guard let conn = connection, case .connected = state else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingTrashResults[requestID] = continuation
            Self.send(StreamCodec.encodeMoveItemToTrash(requestID: requestID, path: path), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                self?.pendingTrashResults.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out moving item to Trash.")
                )
            }
        }
    }

    func manageMacFile(
        action: StreamCodec.FileManageAction,
        relativePath: String,
        newName: String? = nil
    ) async throws -> (ok: Bool, message: String) {
        guard let conn = connection, case .connected = state else {
            throw StreamError.connectionClosed
        }
        let requestID = nextRequestID
        nextRequestID &+= 1
        let req = StreamCodec.FileManageRequestPayload(
            requestID: requestID,
            action: action,
            relativePath: relativePath,
            newName: newName
        )
        return try await withCheckedThrowingContinuation { continuation in
            pendingFileManageResults[requestID] = continuation
            Self.send(StreamCodec.encodeFileManage(req), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                self?.pendingFileManageResults.removeValue(forKey: requestID)?.resume(
                    throwing: StreamError.connectionFailed("Timed out updating item on Mac.")
                )
            }
        }
    }

    func openTerminal(cols: UInt16 = 60, rows: UInt16 = 24) {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeTerminalOpen(cols: cols, rows: rows), on: conn)
    }

    func sendTerminalInput(_ data: Data) {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeTerminalInput(data), on: conn)
    }

    func resizeTerminal(cols: UInt16, rows: UInt16) {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeTerminalResize(cols: cols, rows: rows), on: conn)
    }

    func closeTerminal() {
        guard let conn = connection else { return }
        Self.send(StreamCodec.encodeTerminalClose(), on: conn)
    }

    func fetchAppIcon(bundleID: String) async -> Data? {
        guard let conn = connection, !bundleID.isEmpty else { return nil }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return await withCheckedContinuation { continuation in
            pendingAppIconRequests[requestID] = continuation
            Self.send(StreamCodec.encodeAppIconRequest(requestID: requestID, bundleID: bundleID), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.pendingAppIconRequests.removeValue(forKey: requestID)?.resume(returning: nil)
            }
        }
    }

    func fetchThumbnail(relativeFilePath: String) async -> Data? {
        guard let conn = connection else { return nil }
        let requestID = nextRequestID
        nextRequestID &+= 1
        return await withCheckedContinuation { continuation in
            pendingThumbRequests[requestID] = continuation
            Self.send(StreamCodec.encodeThumbnailRequest(requestID: requestID, relativeFilePath: relativeFilePath), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.pendingThumbRequests.removeValue(forKey: requestID)?.resume(returning: nil)
            }
        }
    }

    func pullFile(
        relativeFilePath: String,
        onProgress: @MainActor @escaping (String, Double) -> Void
    ) async throws -> (url: URL, fileName: String) {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let transferID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            activeTransferIDs.insert(transferID)
            pendingPullWaiters[transferID] = (onProgress, continuation)
            Self.send(StreamCodec.encodeFilePullRequest(transferID: transferID, relativeFilePath: relativeFilePath), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                if let waiter = self?.pendingPullWaiters.removeValue(forKey: transferID) {
                    self?.activeTransferIDs.remove(transferID)
                    waiter.continuation.resume(throwing: StreamError.connectionFailed("Timed out waiting for MacPeek Host."))
                }
            }
        }
    }

    func captureScreenshot(
        onProgress: @MainActor @escaping (String, Double) -> Void
    ) async throws -> (url: URL, fileName: String) {
        guard let conn = connection else {
            throw StreamError.connectionClosed
        }
        let transferID = nextRequestID
        nextRequestID &+= 1
        return try await withCheckedThrowingContinuation { continuation in
            activeTransferIDs.insert(transferID)
            pendingPullWaiters[transferID] = (onProgress, continuation)
            Self.send(StreamCodec.encodeCaptureScreenshot(transferID: transferID), on: conn)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                if let waiter = self?.pendingPullWaiters.removeValue(forKey: transferID) {
                    self?.activeTransferIDs.remove(transferID)
                    waiter.continuation.resume(throwing: StreamError.connectionFailed("Timed out waiting for Mac screenshot."))
                }
            }
        }
    }

    private func handleFilePullStart(transferID: UInt32, totalSize: UInt64, fileName: String) {
        guard let waiter = pendingPullWaiters.removeValue(forKey: transferID) else { return }
        activeTransferIDs.remove(transferID)
        guard totalSize <= StreamConstants.maxFileTransferSize else {
            waiter.continuation.resume(throwing: StreamError.invalidPacket("File exceeds the 2 GB transfer limit."))
            return
        }
        let safeName = StreamCodec.sanitizeFileName(fileName)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("macpeek-pull-\(transferID)-\(safeName)")
        try? FileManager.default.removeItem(at: tempURL)
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: tempURL) else {
            try? FileManager.default.removeItem(at: tempURL)
            waiter.continuation.resume(throwing: StreamError.invalidPacket("Could not create temporary file on iPhone."))
            return
        }
        waiter.onProgress(safeName, 0)
        activePulls[transferID] = ActivePullTransfer(
            transferID: transferID,
            fileName: safeName,
            totalSize: totalSize,
            tempURL: tempURL,
            handle: handle,
            onProgress: waiter.onProgress,
            continuation: waiter.continuation
        )
    }

    private func handleFilePullChunk(transferID: UInt32, offset: UInt64, chunk: Data) {
        guard var pull = activePulls[transferID] else { return }
        guard offset == pull.receivedBytes,
              pull.receivedBytes &+ UInt64(chunk.count) >= pull.receivedBytes,
              pull.receivedBytes &+ UInt64(chunk.count) <= pull.totalSize else {
            activePulls.removeValue(forKey: transferID)
            try? pull.handle.close()
            try? FileManager.default.removeItem(at: pull.tempURL)
            pull.continuation.resume(throwing: StreamError.invalidPacket("Download stream was out of order."))
            return
        }
        do {
            try pull.handle.write(contentsOf: chunk)
            pull.hasher.update(data: chunk)
            pull.receivedBytes += UInt64(chunk.count)
            activePulls[transferID] = pull
            if pull.totalSize > 0 {
                pull.onProgress(pull.fileName, min(1.0, Double(pull.receivedBytes) / Double(pull.totalSize)))
            }
        } catch {
            activePulls.removeValue(forKey: transferID)
            try? pull.handle.close()
            try? FileManager.default.removeItem(at: pull.tempURL)
            pull.continuation.resume(throwing: error)
        }
    }

    private func handleFilePullEnd(transferID: UInt32, expectedSHA256: Data) {
        guard let pull = activePulls.removeValue(forKey: transferID) else { return }
        try? pull.handle.close()
        guard pull.receivedBytes == pull.totalSize else {
            try? FileManager.default.removeItem(at: pull.tempURL)
            pull.continuation.resume(throwing: StreamError.invalidPacket("Incomplete file received."))
            return
        }
        let computed = Data(pull.hasher.finalize())
        guard computed == expectedSHA256 else {
            try? FileManager.default.removeItem(at: pull.tempURL)
            pull.continuation.resume(throwing: StreamError.invalidPacket("File checksum mismatch. Please retry."))
            return
        }
        pull.onProgress(pull.fileName, 1.0)
        pull.continuation.resume(returning: (pull.tempURL, pull.fileName))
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
