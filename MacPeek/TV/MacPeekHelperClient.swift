import Foundation
import Network
import Observation

enum TVHelperState: Equatable {
    case idle
    case connecting
    case needsPIN(String?)
    case authenticated
    case unavailable(String)

    var isAuthenticated: Bool {
        if case .authenticated = self { return true }
        return false
    }
}

@MainActor
@Observable
final class MacPeekHelperClient {
    nonisolated static let defaultPort: UInt16 = 8125
    private static let pinsKey = "com.macpeek.tv.helperPins.v1"

    private(set) var state: TVHelperState = .idle
    private(set) var screenWidth: CGFloat = 1920
    private(set) var screenHeight: CGFloat = 1080
    private(set) var cursorX: CGFloat = 960
    private(set) var cursorY: CGFloat = 540
    private(set) var currentHost: String?

    var normalizedX: CGFloat {
        screenWidth > 1 ? min(max(0, cursorX / (screenWidth - 1)), 1) : 0.5
    }

    var normalizedY: CGFloat {
        screenHeight > 1 ? min(max(0, cursorY / (screenHeight - 1)), 1) : 0.5
    }

    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var receiveBuffer = Data()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var pendingTextContinuation: CheckedContinuation<(ok: Bool, error: String?), Never>?
    @ObservationIgnored private var pendingAppsContinuation: CheckedContinuation<[TVAppInfo], Never>?
    private let queue = DispatchQueue(label: "com.macpeek.tv.helper", qos: .userInteractive)

    func connect(host: String, port: UInt16 = defaultPort) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            state = .unavailable("Invalid TV address.")
            return
        }
        disconnect()
        currentHost = trimmed
        generation += 1
        let activeGen = generation
        state = .connecting

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = true

        let conn = NWConnection(host: NWEndpoint.Host(trimmed), port: nwPort, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] newState in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGen, let conn else { return }
                switch newState {
                case .ready:
                    self.receiveBuffer.removeAll()
                    self.startReceiving(on: conn, generation: activeGen)
                    if let savedPin = Self.loadPin(for: trimmed), !savedPin.isEmpty {
                        self.sendJSON(["cmd": "auth", "pin": savedPin])
                    } else {
                        self.state = .needsPIN(nil)
                    }
                case .waiting(let error):
                    self.state = .unavailable("MacPeekTV helper unreachable: \(error.localizedDescription)")
                case .failed(let error):
                    self.state = .unavailable("MacPeekTV helper error: \(error.localizedDescription)")
                    self.resolvePendingText(ok: false, error: error.localizedDescription)
                case .cancelled:
                    self.resolvePendingText(ok: false, error: "Disconnected from MacPeekTV helper.")
                default:
                    break
                }
            }
        }
        conn.start(queue: queue)
    }

    func disconnect() {
        generation += 1
        let old = connection
        connection = nil
        old?.cancel()
        receiveBuffer.removeAll()
        resolvePendingText(ok: false, error: "Disconnected.")
        resolvePendingApps([])
        state = .idle
    }

    func authenticate(pin: String) {
        let cleaned = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count == 4 else {
            state = .needsPIN("Enter the 4-digit PIN shown on your TV.")
            return
        }
        guard connection != nil else {
            if let host = currentHost {
                Self.savePin(cleaned, for: host)
                connect(host: host)
            }
            return
        }
        if let host = currentHost {
            Self.savePin(cleaned, for: host)
        }
        sendJSON(["cmd": "auth", "pin": cleaned])
    }

    func move(dx: CGFloat, dy: CGFloat) {
        guard state.isAuthenticated else { return }
        cursorX = min(max(0, cursorX + dx), max(0, screenWidth - 1))
        cursorY = min(max(0, cursorY + dy), max(0, screenHeight - 1))
        sendJSON(["cmd": "move", "dx": Double(dx), "dy": Double(dy)])
    }

    func center() {
        guard state.isAuthenticated else { return }
        cursorX = screenWidth / 2
        cursorY = screenHeight / 2
        sendJSON(["cmd": "pos", "x": Double(cursorX), "y": Double(cursorY)])
    }

    func click() {
        guard state.isAuthenticated else { return }
        sendJSON(["cmd": "click"])
    }

    func longClick() {
        guard state.isAuthenticated else { return }
        sendJSON(["cmd": "longClick"])
    }

    func scroll(dx: CGFloat, dy: CGFloat) {
        guard state.isAuthenticated else { return }
        sendJSON(["cmd": "scroll", "dx": Double(dx), "dy": Double(dy)])
    }

    func show() {
        guard state.isAuthenticated else { return }
        sendJSON(["cmd": "show"])
    }

    func hide() {
        guard state.isAuthenticated else { return }
        sendJSON(["cmd": "hide"])
    }

    func sendText(_ value: String, replace: Bool = false) async -> (ok: Bool, error: String?) {
        guard state.isAuthenticated else {
            return (false, "MacPeekTV helper is not connected.")
        }
        return await withCheckedContinuation { cont in
            resolvePendingText(ok: false, error: "Superseded.")
            pendingTextContinuation = cont
            sendJSON(["cmd": "text", "value": value, "mode": replace ? "replace" : "append"])
        }
    }

    func backspace() async -> (ok: Bool, error: String?) {
        guard state.isAuthenticated else {
            return (false, "MacPeekTV helper is not connected.")
        }
        return await withCheckedContinuation { cont in
            resolvePendingText(ok: false, error: "Superseded.")
            pendingTextContinuation = cont
            sendJSON(["cmd": "backspace"])
        }
    }

    func fetchApps() async -> [TVAppInfo] {
        guard state.isAuthenticated else { return [] }
        return await withCheckedContinuation { cont in
            resolvePendingApps([])
            pendingAppsContinuation = cont
            sendJSON(["cmd": "apps"])
        }
    }

    func launchApp(packageName: String) {
        guard state.isAuthenticated else { return }
        sendJSON(["cmd": "launch", "pkg": packageName])
    }

    // MARK: - Networking

    private func sendJSON(_ payload: [String: Any]) {
        guard let conn = connection,
              var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        data.append(0x0A) // newline
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private func startReceiving(on conn: NWConnection, generation activeGen: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self, weak conn] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == activeGen else { return }
                if let data, !data.isEmpty {
                    self.receiveBuffer.append(data)
                    self.drainLines()
                }
                if let error {
                    self.state = .unavailable(error.localizedDescription)
                    self.resolvePendingText(ok: false, error: error.localizedDescription)
                    self.resolvePendingApps([])
                    return
                }
                if isComplete {
                    self.state = .unavailable("MacPeekTV closed the connection.")
                    self.resolvePendingText(ok: false, error: "Connection closed.")
                    self.resolvePendingApps([])
                    return
                }
                if let conn {
                    self.startReceiving(on: conn, generation: activeGen)
                }
            }
        }
    }

    private func drainLines() {
        while let newlineIndex = receiveBuffer.firstIndex(of: 0x0A) {
            let lineData = Data(receiveBuffer[..<newlineIndex])
            receiveBuffer.removeSubrange(...newlineIndex)
            guard !lineData.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            handleReply(obj)
        }
    }

    private func handleReply(_ obj: [String: Any]) {
        let ok = obj["ok"] as? Bool ?? false
        let action = obj["action"] as? String
        let error = obj["error"] as? String

        if action == "text" || action == "backspace" {
            resolvePendingText(ok: ok, error: error)
            return
        }

        if action == "apps" {
            let rawApps = obj["apps"] as? [[String: Any]] ?? []
            let parsed = rawApps.compactMap { dict -> TVAppInfo? in
                guard let pkg = dict["pkg"] as? String, !pkg.isEmpty else { return nil }
                let name = (dict["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let ver = dict["ver"] as? String ?? ""
                let iconB64 = dict["icon"] as? String ?? ""
                let iconData = Data(base64Encoded: iconB64) ?? Data()
                return TVAppInfo(
                    name: (name?.isEmpty == false) ? name! : pkg,
                    packageName: pkg,
                    version: ver,
                    iconData: iconData
                )
            }
            resolvePendingApps(parsed)
            return
        }

        if action == "launch" {
            return
        }

        if ok {
            if let w = obj["width"] as? Double, w > 0 { screenWidth = CGFloat(w) }
            if let h = obj["height"] as? Double, h > 0 { screenHeight = CGFloat(h) }
            if let wi = obj["width"] as? Int, wi > 0 { screenWidth = CGFloat(wi) }
            if let hi = obj["height"] as? Int, hi > 0 { screenHeight = CGFloat(hi) }
            cursorX = screenWidth / 2
            cursorY = screenHeight / 2
            state = .authenticated
            sendJSON(["cmd": "pos", "x": Double(cursorX), "y": Double(cursorY)])
            return
        }

        if let error {
            if error == "Wrong PIN" || error == "PIN required" {
                if let host = currentHost {
                    Self.removePin(for: host)
                }
                state = .needsPIN(error == "Wrong PIN" ? "Wrong PIN — check the 4-digit code on your TV." : nil)
            }
        }
    }

    private func resolvePendingText(ok: Bool, error: String?) {
        guard let cont = pendingTextContinuation else { return }
        pendingTextContinuation = nil
        cont.resume(returning: (ok, error))
    }

    private func resolvePendingApps(_ apps: [TVAppInfo]) {
        guard let cont = pendingAppsContinuation else { return }
        pendingAppsContinuation = nil
        cont.resume(returning: apps)
    }

    private static func loadPin(for host: String) -> String? {
        let dict = UserDefaults.standard.dictionary(forKey: pinsKey) as? [String: String]
        return dict?[host]
    }

    private static func savePin(_ pin: String, for host: String) {
        var dict = UserDefaults.standard.dictionary(forKey: pinsKey) as? [String: String] ?? [:]
        dict[host] = pin
        UserDefaults.standard.set(dict, forKey: pinsKey)
    }

    private static func removePin(for host: String) {
        var dict = UserDefaults.standard.dictionary(forKey: pinsKey) as? [String: String] ?? [:]
        dict.removeValue(forKey: host)
        UserDefaults.standard.set(dict, forKey: pinsKey)
    }
}
