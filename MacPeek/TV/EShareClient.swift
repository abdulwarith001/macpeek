import Foundation
import Network
import Observation

enum TVConnectionState: Equatable {
    case idle
    case connecting
    case connected
    case disconnected(String?)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

private final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func enter() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return false }
        completed = true
        return true
    }
}

@MainActor
@Observable
final class EShareClient {
    private(set) var state: TVConnectionState = .idle
    private(set) var serverInfo: TVServerInfo?
    private(set) var volume: TVVolumeState?
    private(set) var apps: [TVAppInfo] = []
    private(set) var isLoadingApps = false
    private(set) var appsError: String?
    private(set) var resolvedHost: String?

    @ObservationIgnored private var controlConnection: NWConnection?
    @ObservationIgnored private var heartbeatConnection: NWConnection?
    @ObservationIgnored private var resolverConnection: NWConnection?
    @ObservationIgnored private var timeoutWorkItem: DispatchWorkItem?
    @ObservationIgnored private var heartbeatTimer: Task<Void, Never>?
    @ObservationIgnored private var heartbeatSequence = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var lastVolumeSendTime: TimeInterval = 0
    @ObservationIgnored private var lastMouseSendTime: TimeInterval = 0
    @ObservationIgnored private var pendingVolumeWorkItem: DispatchWorkItem?
    @ObservationIgnored private var swipeWorkItems: [DispatchWorkItem] = []
    @ObservationIgnored private var swipeActive = false
    @ObservationIgnored private var swipeGeneration = 0
    @ObservationIgnored private var lastSwipePoint: (x: CGFloat, y: CGFloat)?
    @ObservationIgnored private var pendingSwipes: [(x: CGFloat, y: CGFloat, dx: CGFloat, dy: CGFloat)] = []

    private let queue = DispatchQueue(label: "com.macpeek.tv.eshare", qos: .userInitiated)
    @ObservationIgnored private var receiveBuffer = Data()
    @ObservationIgnored private var pendingQueue: [PendingCommand] = []

    private enum PendingCommand {
        case serverInfo
        case listenedPort
        case volume
        case apps
    }

    func connect(target: TVSessionTarget, onConnected: ((String?) -> Void)? = nil) {
        disconnect()
        generation += 1
        let activeGeneration = generation
        state = .connecting
        appsError = nil

        // Always prefer the live Bonjour endpoint so DHCP IP changes after TV standby never strand us on a stale IP.
        if let endpoint = target.endpoint {
            resolveHost(from: endpoint, generation: activeGeneration) { [weak self] result in
                guard let self, self.generation == activeGeneration else { return }
                switch result {
                case .success(let host):
                    self.resolvedHost = host
                    self.openControlAndHeartbeat(
                        host: host,
                        controlPort: target.controlPort,
                        bonjourEndpoint: endpoint,
                        serviceName: target.bonjourServiceName ?? target.displayName,
                        generation: activeGeneration,
                        onConnected: onConnected
                    )
                case .failure(let error):
                    if let fallbackHost = target.host.map(Self.sanitizeHost), !fallbackHost.isEmpty {
                        self.resolvedHost = fallbackHost
                        self.openControlAndHeartbeat(
                            host: fallbackHost,
                            controlPort: target.controlPort,
                            bonjourEndpoint: endpoint,
                            serviceName: target.bonjourServiceName ?? target.displayName,
                            generation: activeGeneration,
                            onConnected: onConnected
                        )
                    } else {
                        self.state = .failed(error.localizedDescription)
                    }
                }
            }
            return
        }

        guard let rawHost = target.host, !rawHost.isEmpty else {
            state = .failed("No TV address available. Add the TV's IP address manually.")
            return
        }
        let host = Self.sanitizeHost(rawHost)

        resolvedHost = host
        openControlAndHeartbeat(
            host: host,
            controlPort: target.controlPort,
            bonjourEndpoint: nil,
            serviceName: target.bonjourServiceName ?? target.displayName,
            generation: activeGeneration,
            onConnected: onConnected
        )
    }

    func disconnect() {
        generation += 1
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        pendingVolumeWorkItem?.cancel()
        pendingVolumeWorkItem = nil
        cancelActiveSwipe(sendUp: false)
        heartbeatTimer?.cancel()
        heartbeatTimer = nil

        resolverConnection?.cancel()
        resolverConnection = nil
        controlConnection?.cancel()
        controlConnection = nil
        heartbeatConnection?.cancel()
        heartbeatConnection = nil

        receiveBuffer.removeAll()
        pendingQueue.removeAll()
        isLoadingApps = false
        state = .idle
    }

    // MARK: - Commands

    func sendKey(_ code: EShareKeyCode) {
        sendRawKey(code.rawValue)
    }

    func sendRawKey(_ code: Int) {
        sendControl("KEYEVENT\r\n\(code)\r\n\r\n")
    }

    func sendKeyBurst(_ code: EShareKeyCode, count: Int) {
        let clamped = min(max(1, count), 5)
        guard let conn = controlConnection,
              let data = "KEYEVENT\r\n\(code.rawValue)\r\n\r\n".data(using: .utf8) else { return }
        for index in 0..<clamped {
            if index == 0 {
                conn.send(content: data, completion: .contentProcessed { _ in })
            } else {
                let delay = Double(index) * 0.008
                queue.asyncAfter(deadline: .now() + delay) {
                    conn.send(content: data, completion: .contentProcessed { _ in })
                }
            }
        }
    }

    func sendText(_ text: String) -> (sent: Int, skipped: [Character]) {
        guard state.isConnected else {
            return (0, Array(text))
        }
        var sentCount = 0
        var skipped: [Character] = []
        var payloads: [Data] = []
        for ch in text {
            if let code = EShareKeyMapper.keyCode(for: ch),
               let data = "KEYEVENT\r\n\(code)\r\n\r\n".data(using: .utf8) {
                payloads.append(data)
                sentCount += 1
            } else {
                skipped.append(ch)
            }
        }
        guard !payloads.isEmpty, let conn = controlConnection else {
            return (0, skipped)
        }
        for (index, payload) in payloads.enumerated() {
            let delay = Double(index) * 0.025
            queue.asyncAfter(deadline: .now() + delay) {
                conn.send(content: payload, completion: .contentProcessed { _ in })
            }
        }
        return (sentCount, skipped)
    }

    func refreshVolume() {
        enqueueRequest(.volume, command: "MediaControl\r\ngetVolume \r\n\r\n")
    }

    func setVolume(_ value: Int, force: Bool = false) {
        let maxVol = volume?.max ?? 30
        let clamped = min(max(0, value), maxVol)
        volume = TVVolumeState(current: clamped, max: maxVol)

        let now = ProcessInfo.processInfo.systemUptime
        let minInterval: TimeInterval = 0.045
        if force || now - lastVolumeSendTime >= minInterval {
            pendingVolumeWorkItem?.cancel()
            pendingVolumeWorkItem = nil
            lastVolumeSendTime = now
            sendControl("MediaControl\r\nsetVolume \(clamped)\r\n\r\n")
        } else {
            pendingVolumeWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lastVolumeSendTime = ProcessInfo.processInfo.systemUptime
                self.sendControl("MediaControl\r\nsetVolume \(clamped)\r\n\r\n")
            }
            pendingVolumeWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + minInterval, execute: item)
        }
    }

    func stepVolume(by delta: Int) {
        if let volume {
            setVolume(volume.current + delta, force: true)
        } else {
            sendKey(delta >= 0 ? .volumeUp : .volumeDown)
        }
    }

    func sendTouch(action: Int, normalizedX: CGFloat, normalizedY: CGFloat) {
        let clampedX = min(max(0, normalizedX), 1) * EShareConstants.touchWidth
        let clampedY = min(max(0, normalizedY), 1) * EShareConstants.touchHeight
        let command = String(format: "MIRRORTOUCHEVENT\r\n%d\r\n{%.2f,%.2f}", action, clampedX, clampedY)
        sendControl(command)
    }

    func sendMousePosition(x: CGFloat, y: CGFloat, force: Bool = false) {
        let clampedX = min(max(0, x), EShareConstants.touchWidth)
        let clampedY = min(max(0, y), EShareConstants.touchHeight)
        let now = ProcessInfo.processInfo.systemUptime
        if !force && now - lastMouseSendTime < 0.045 {
            return
        }
        lastMouseSendTime = now
        let command = String(format: "GYROSCOPEEVENT\r\n%.6f\r\n%.6f\r\n-1\r\n\r\n", clampedX, clampedY)
        sendControl(command)
    }

    func sendMouseClick(x: CGFloat, y: CGFloat) {
        let clampedX = min(max(0, x), EShareConstants.touchWidth)
        let clampedY = min(max(0, y), EShareConstants.touchHeight)
        let down = String(format: "MIRRORTOUCHEVENT\r\n0\r\n{%.6f,%.6f}", clampedX, clampedY)
        let up = String(format: "MIRRORTOUCHEVENT\r\n1\r\n{%.6f,%.6f}", clampedX, clampedY)
        sendControl(down)
        guard let conn = controlConnection, let upData = up.data(using: .utf8) else { return }
        queue.asyncAfter(deadline: .now() + 0.035) {
            conn.send(content: upData, completion: .contentProcessed { _ in })
        }
    }

    private func cancelActiveSwipe(sendUp: Bool) {
        swipeGeneration += 1
        pendingSwipes.removeAll()
        for item in swipeWorkItems {
            item.cancel()
        }
        swipeWorkItems.removeAll()
        if sendUp && swipeActive, let pt = lastSwipePoint, let conn = controlConnection,
           let upData = String(format: "MIRRORTOUCHEVENT\r\n1\r\n{%.6f,%.6f}", pt.x, pt.y).data(using: .utf8) {
            conn.send(content: upData, completion: .contentProcessed { _ in })
        }
        swipeActive = false
        lastSwipePoint = nil
    }

    func sendSwipe(x: CGFloat, y: CGFloat, dx: CGFloat, dy: CGFloat) {
        guard controlConnection != nil else { return }
        if swipeActive {
            // Queue rapid taps back-to-back instead of cancelling below touchSlop.
            if pendingSwipes.count < 4 {
                pendingSwipes.append((x, y, dx, dy))
            }
            return
        }
        startSwipe(x: x, y: y, dx: dx, dy: dy, fast: false)
    }

    private func startSwipe(x: CGFloat, y: CGFloat, dx: CGFloat, dy: CGFloat, fast: Bool) {
        guard let conn = controlConnection else {
            swipeActive = false
            pendingSwipes.removeAll()
            return
        }
        let activeSwipeGen = swipeGeneration

        var startX = min(max(40, x), EShareConstants.touchWidth - 40)
        var startY = min(max(60, y), EShareConstants.touchHeight - 60)
        if dy < 0 && startY < abs(dy) + 40 {
            startY = min(EShareConstants.touchHeight - 80, max(startY, EShareConstants.touchHeight * 0.65))
        } else if dy > 0 && startY > EShareConstants.touchHeight - dy - 40 {
            startY = max(80, min(startY, EShareConstants.touchHeight * 0.35))
        }
        startX = min(max(40, startX), EShareConstants.touchWidth - 40)
        let endX = min(max(20, startX + dx), EShareConstants.touchWidth - 20)
        let endY = min(max(20, startY + dy), EShareConstants.touchHeight - 20)

        let steps = fast ? 8 : 14
        let stepInterval = fast ? 0.016 : 0.025
        let settleBeforeUp = fast ? 0.025 : 0.055

        swipeActive = true
        lastSwipePoint = (startX, startY)

        if let downData = String(format: "MIRRORTOUCHEVENT\r\n0\r\n{%.6f,%.6f}", startX, startY).data(using: .utf8) {
            conn.send(content: downData, completion: .contentProcessed { _ in })
        }

        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let mx = startX + (endX - startX) * t
            let my = startY + (endY - startY) * t
            if let moveData = String(format: "MIRRORTOUCHEVENT\r\n2\r\n{%.6f,%.6f}", mx, my).data(using: .utf8) {
                let delay = Double(i) * stepInterval
                let item = DispatchWorkItem { [weak self, weak conn] in
                    guard let self, let conn, self.swipeGeneration == activeSwipeGen else { return }
                    self.lastSwipePoint = (mx, my)
                    conn.send(content: moveData, completion: .contentProcessed { _ in })
                }
                swipeWorkItems.append(item)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }

        if let upData = String(format: "MIRRORTOUCHEVENT\r\n1\r\n{%.6f,%.6f}", endX, endY).data(using: .utf8) {
            // Brief settle pause kills Android's VelocityTracker fling so each tap scrolls cleanly.
            let delay = Double(steps) * stepInterval + settleBeforeUp
            let upItem = DispatchWorkItem { [weak self, weak conn] in
                guard let self, let conn, self.swipeGeneration == activeSwipeGen else { return }
                conn.send(content: upData, completion: .contentProcessed { _ in })
                self.swipeActive = false
                self.lastSwipePoint = nil
                self.swipeWorkItems.removeAll()
                if !self.pendingSwipes.isEmpty {
                    let next = self.pendingSwipes.removeFirst()
                    let isFast = !self.pendingSwipes.isEmpty || fast
                    let nextItem = DispatchWorkItem { [weak self] in
                        guard let self, self.swipeGeneration == activeSwipeGen, !self.swipeActive else { return }
                        self.startSwipe(x: next.x, y: next.y, dx: next.dx, dy: next.dy, fast: isFast)
                    }
                    self.swipeWorkItems.append(nextItem)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.015, execute: nextItem)
                }
            }
            swipeWorkItems.append(upItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: upItem)
        }
    }

    func sendSwitchMode(_ mode: Int) {
        sendControl("SWICHEVENT\r\n\(mode)\r\n\r\n")
    }

    func requestApps(force: Bool = false) {
        guard state.isConnected else {
            appsError = "Not connected to TV."
            return
        }
        if isLoadingApps { return }
        if !force && !apps.isEmpty { return }
        isLoadingApps = true
        appsError = nil
        enqueueRequest(.apps, command: "GETAPPINFOSEVNET\r\n1\r\n\r\n")
    }

    func launchApp(packageName: String) {
        sendControl("STARTAPPEVNET\r\n\(packageName)\r\n\r\n")
    }

    // MARK: - Private Networking

    private func resolveHost(
        from endpoint: NWEndpoint,
        generation activeGeneration: Int,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let conn = NWConnection(to: endpoint, using: parameters)
        resolverConnection = conn

        let gate = OneShotGate()
        let timeout = DispatchWorkItem { [weak conn] in
            guard gate.enter() else { return }
            conn?.cancel()
            DispatchQueue.main.async {
                completion(.failure(NSError(
                    domain: "MacPeekTV",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Timed out finding the TV on Wi-Fi."]
                )))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + EShareConstants.handshakeTimeoutSeconds, execute: timeout)

        conn.stateUpdateHandler = { [weak self, weak conn] newState in
            switch newState {
            case .ready:
                guard gate.enter() else { return }
                timeout.cancel()
                let host = Self.extractHost(from: conn?.currentPath?.remoteEndpoint)
                conn?.cancel()
                DispatchQueue.main.async {
                    guard let self, self.generation == activeGeneration else { return }
                    self.resolverConnection = nil
                    if let host {
                        completion(.success(host))
                    } else {
                        completion(.failure(NSError(
                            domain: "MacPeekTV",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "Could not resolve the TV's IP address."]
                        )))
                    }
                }
            case .waiting(let error):
                // Only fail immediately on permanent Local Network denial; wait out transient ENETDOWN / settling states.
                guard Self.isPermissionDenied(error) else { return }
                guard gate.enter() else { return }
                timeout.cancel()
                conn?.cancel()
                DispatchQueue.main.async {
                    guard let self, self.generation == activeGeneration else { return }
                    self.resolverConnection = nil
                    completion(.failure(error))
                }
            case .failed(let error):
                guard gate.enter() else { return }
                timeout.cancel()
                conn?.cancel()
                DispatchQueue.main.async {
                    guard let self, self.generation == activeGeneration else { return }
                    self.resolverConnection = nil
                    completion(.failure(error))
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func openControlAndHeartbeat(
        host: String,
        controlPort: UInt16,
        bonjourEndpoint: NWEndpoint?,
        serviceName: String,
        generation activeGeneration: Int,
        onConnected: ((String?) -> Void)?
    ) {
        guard let port = NWEndpoint.Port(rawValue: controlPort) else {
            state = .failed("Invalid TV port: \(controlPort)")
            return
        }

        let cleanHost = Self.sanitizeHost(host)
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let conn = NWConnection(host: NWEndpoint.Host(cleanHost), port: port, using: parameters)
        controlConnection = conn

        let gate = OneShotGate()
        let timeout = DispatchWorkItem { [weak self, weak conn] in
            guard gate.enter() else { return }
            conn?.cancel()
            DispatchQueue.main.async {
                guard let self, self.generation == activeGeneration else { return }
                self.controlConnection = nil
                self.state = .failed("Couldn't reach TV at \(cleanHost):\(controlPort). Make sure the TV is awake and on the same Wi-Fi.")
            }
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + EShareConstants.handshakeTimeoutSeconds, execute: timeout)

        conn.stateUpdateHandler = { [weak self, weak conn] newState in
            DispatchQueue.main.async {
                guard let self, self.generation == activeGeneration else { return }
                switch newState {
                case .ready:
                    guard gate.enter() else { return }
                    self.timeoutWorkItem?.cancel()
                    self.timeoutWorkItem = nil
                    let actualHost = Self.extractHost(from: conn?.currentPath?.remoteEndpoint) ?? cleanHost
                    self.resolvedHost = actualHost
                    self.state = .connected
                    self.receiveBuffer.removeAll()
                    self.pendingQueue.removeAll()
                    self.startReceiving(on: conn, generation: activeGeneration)
                    self.sendControl(EShareConstants.authCommand)
                    self.enqueueRequest(.serverInfo, command: "getServerInfo\r\n1\r\n\r\n")
                    self.enqueueRequest(.listenedPort, command: "getListenedPort\r\n1\r\n\r\n")
                    self.enqueueRequest(.volume, command: "MediaControl\r\ngetVolume \r\n\r\n")
                    self.startHeartbeat(host: actualHost, bonjourEndpoint: bonjourEndpoint, serviceName: serviceName, generation: activeGeneration)
                    onConnected?(actualHost)
                case .waiting(let error):
                    // Wait out transient ENETDOWN (50) while Wi-Fi/path settles; fail only on permission denial.
                    guard Self.isPermissionDenied(error) else { return }
                    guard gate.enter() else { return }
                    self.timeoutWorkItem?.cancel()
                    self.timeoutWorkItem = nil
                    conn?.cancel()
                    self.controlConnection = nil
                    self.state = .failed(self.describe(error))
                case .failed(let error):
                    self.timeoutWorkItem?.cancel()
                    self.timeoutWorkItem = nil
                    if gate.enter() {
                        self.state = .failed(self.describe(error))
                    } else if self.state.isConnected {
                        self.state = .disconnected(self.describe(error))
                    }
                    self.controlConnection = nil
                    self.heartbeatTimer?.cancel()
                    self.heartbeatConnection?.cancel()
                    self.heartbeatConnection = nil
                case .cancelled:
                    if self.state.isConnected {
                        self.state = .disconnected(nil)
                    }
                default:
                    break
                }
            }
        }
        conn.start(queue: queue)
    }

    private func startHeartbeat(
        host: String,
        bonjourEndpoint: NWEndpoint?,
        serviceName: String,
        generation activeGeneration: Int
    ) {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let endpoint: NWEndpoint
        if let bonjourEndpoint {
            endpoint = bonjourEndpoint
        } else if let port = NWEndpoint.Port(rawValue: EShareConstants.heartbeatPort) {
            endpoint = .hostPort(host: NWEndpoint.Host(host), port: port)
        } else {
            return
        }

        let conn = NWConnection(to: endpoint, using: parameters)
        heartbeatConnection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] newState in
            DispatchQueue.main.async {
                guard let self, self.generation == activeGeneration, let conn else { return }
                guard case .ready = newState else { return }
                let report: [String: Any] = [
                    "reportClientInfo": serviceName,
                    "clientName": "MacPeek iPhone",
                    "clientType": 2,
                    "isTouchable": 0,
                    "versionName": "1.0.0",
                    "versionCode": 1
                ]
                if let json = try? JSONSerialization.data(withJSONObject: report),
                   var line = String(data: json, encoding: .utf8) {
                    line += "\n"
                    conn.send(content: line.data(using: .utf8), completion: .contentProcessed { _ in })
                }
                Self.drainHeartbeat(conn)
                self.heartbeatSequence = 0
                self.heartbeatTimer?.cancel()
                self.heartbeatTimer = Task { @MainActor [weak self, weak conn] in
                    while !Task.isCancelled {
                        guard let self, self.generation == activeGeneration, let conn else { break }
                        let seq = self.heartbeatSequence
                        self.heartbeatSequence += 1
                        let hb = "{ \"heartbeat\" : \(seq)}\n"
                        conn.send(content: hb.data(using: .utf8), completion: .contentProcessed { _ in })
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
            }
        }
        conn.start(queue: queue)
    }

    nonisolated private static func drainHeartbeat(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak conn] _, _, isComplete, error in
            guard !isComplete, error == nil, let conn else { return }
            Self.drainHeartbeat(conn)
        }
    }

    private func sendControl(_ command: String) {
        guard let conn = controlConnection, let data = command.data(using: .utf8) else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private func enqueueRequest(_ type: PendingCommand, command: String) {
        guard let conn = controlConnection, let data = command.data(using: .utf8) else { return }
        pendingQueue.append(type)
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if type == .apps {
                        self.isLoadingApps = false
                        self.appsError = error.localizedDescription
                    }
                }
            }
        })
    }

    private func startReceiving(on conn: NWConnection?, generation activeGeneration: Int) {
        guard let conn else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak conn] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGeneration else { return }
                if let data, !data.isEmpty {
                    self.receiveBuffer.append(data)
                    self.processReceiveBuffer()
                }
                if let error {
                    if self.state.isConnected {
                        self.state = .disconnected(self.describe(error))
                    }
                    self.isLoadingApps = false
                    return
                }
                if isComplete {
                    if self.state.isConnected {
                        self.state = .disconnected("TV closed the connection.")
                    }
                    self.isLoadingApps = false
                    return
                }
                self.startReceiving(on: conn, generation: activeGeneration)
            }
        }
    }

    private func processReceiveBuffer() {
        while let next = pendingQueue.first, !receiveBuffer.isEmpty {
            switch next {
            case .apps:
                guard receiveBuffer.count >= 4 else { return }
                let totalLen = Int(readUInt32LE(from: receiveBuffer, at: 0))
                guard totalLen >= 4 && totalLen <= 20 * 1024 * 1024 else {
                    pendingQueue.removeFirst()
                    receiveBuffer.removeAll()
                    isLoadingApps = false
                    appsError = "Unexpected app list response from TV."
                    return
                }
                guard receiveBuffer.count >= totalLen else { return }
                let payload = Data(receiveBuffer.prefix(totalLen))
                receiveBuffer.removeFirst(totalLen)
                pendingQueue.removeFirst()
                isLoadingApps = false
                do {
                    apps = try Self.parseAppsPayload(payload)
                    appsError = nil
                } catch {
                    appsError = error.localizedDescription
                }

            case .serverInfo, .listenedPort:
                guard let endIndex = findCompleteJSONObjectEnd(in: receiveBuffer) else { return }
                let jsonData = Data(receiveBuffer.prefix(endIndex))
                receiveBuffer.removeFirst(endIndex)
                pendingQueue.removeFirst()
                if next == .serverInfo, let info = TVServerInfo.parse(from: jsonData) {
                    serverInfo = info
                }

            case .volume:
                // Response format is ASCII e.g. "17/30" (no trailing newline required).
                while let first = receiveBuffer.first, first == 0x0A || first == 0x0D || first == 0x20 {
                    receiveBuffer.removeFirst()
                }
                guard !receiveBuffer.isEmpty else { return }
                guard let text = String(data: receiveBuffer, encoding: .utf8) else {
                    pendingQueue.removeFirst()
                    receiveBuffer.removeAll()
                    return
                }
                if let range = text.range(of: #"^\d+/\d+"#, options: .regularExpression) {
                    let matched = String(text[range])
                    if let parsed = TVVolumeState.parse(from: matched) {
                        volume = parsed
                    }
                    let consumed = matched.utf8.count
                    receiveBuffer.removeFirst(min(consumed, receiveBuffer.count))
                    while let first = receiveBuffer.first, first == 0x0A || first == 0x0D || first == 0x20 {
                        receiveBuffer.removeFirst()
                    }
                    pendingQueue.removeFirst()
                } else if receiveBuffer.count > 32 {
                    pendingQueue.removeFirst()
                    receiveBuffer.removeAll()
                } else {
                    return
                }
            }
        }
    }

    private func findCompleteJSONObjectEnd(in data: Data) -> Int? {
        var started = false
        var depth = 0
        var inString = false
        var escaped = false
        for (idx, byte) in data.enumerated() {
            if !started {
                if byte == UInt8(ascii: "{") {
                    started = true
                    depth = 1
                }
                continue
            }
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
            } else {
                if byte == UInt8(ascii: "\"") {
                    inString = true
                } else if byte == UInt8(ascii: "{") {
                    depth += 1
                } else if byte == UInt8(ascii: "}") {
                    depth -= 1
                    if depth == 0 {
                        return idx + 1
                    }
                }
            }
        }
        return nil
    }

    static func parseAppsPayload(_ data: Data) throws -> [TVAppInfo] {
        guard data.count >= 4 else {
            throw NSError(domain: "MacPeekTV", code: -10, userInfo: [NSLocalizedDescriptionKey: "Empty app list from TV."])
        }
        let bytes = [UInt8](data)
        let declared = Int(readUInt32LE(from: bytes, at: 0))
        let limit = min(bytes.count, declared)
        var offset = 4
        var result: [TVAppInfo] = []

        func readBlock() throws -> Data {
            guard offset + 4 <= limit else {
                throw NSError(domain: "MacPeekTV", code: -11, userInfo: [NSLocalizedDescriptionKey: "Truncated app list entry."])
            }
            let length = Int(readUInt32LE(from: bytes, at: offset))
            offset += 4
            guard length >= 0, offset + length <= limit else {
                throw NSError(domain: "MacPeekTV", code: -12, userInfo: [NSLocalizedDescriptionKey: "Invalid app list field length."])
            }
            let slice = Data(bytes[offset..<(offset + length)])
            offset += length
            return slice
        }

        while offset < limit {
            let nameData = try readBlock()
            let pkgData = try readBlock()
            let verData = try readBlock()
            _ = try readBlock() // extra metadata bytes
            let iconData = try readBlock()

            let name = String(data: nameData, encoding: .utf8) ?? ""
            let pkg = String(data: pkgData, encoding: .utf8) ?? ""
            let ver = String(data: verData, encoding: .utf8) ?? ""
            if !pkg.isEmpty {
                result.append(TVAppInfo(name: name.isEmpty ? pkg : name, packageName: pkg, version: ver, iconData: iconData))
            }
        }
        return result
    }

    private func readUInt32LE(from data: Data, at offset: Int) -> UInt32 {
        let start = data.index(data.startIndex, offsetBy: offset)
        let b0 = UInt32(data[start])
        let b1 = UInt32(data[data.index(after: start)])
        let b2 = UInt32(data[data.index(start, offsetBy: 2)])
        let b3 = UInt32(data[data.index(start, offsetBy: 3)])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    private static func readUInt32LE(from bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    nonisolated private static func sanitizeHost(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pct = trimmed.firstIndex(of: "%") else { return trimmed }
        let base = String(trimmed[..<pct])
        // Preserve interface scope for IPv6 link-local (fe80::...%en0), strip it from IPv4 (192.168.18.5%en0).
        if base.lowercased().hasPrefix("fe80:") {
            return trimmed
        }
        return base
    }

    nonisolated private static func isPermissionDenied(_ error: NWError) -> Bool {
        if case .dns(let code) = error {
            return code == -65570
        }
        return false
    }

    nonisolated private static func extractHost(from endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let addr):
            return sanitizeHost("\(addr)")
        case .ipv6(let addr):
            return sanitizeHost("\(addr)")
        case .name(let hostname, _):
            return hostname
        @unknown default:
            return nil
        }
    }

    private func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            if code == .ECONNREFUSED {
                return "TV refused the connection. Make sure EShare is active on the TV."
            }
            return "Network error (\(code.rawValue)): \(error.localizedDescription)"
        case .dns(let code):
            if code == -65570 {
                return "Local Network permission denied. Enable it in iOS Settings → MacPeek."
            }
            return "Discovery error (DNS \(code))."
        default:
            return error.localizedDescription
        }
    }
}
