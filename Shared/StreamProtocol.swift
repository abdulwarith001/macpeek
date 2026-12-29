import CryptoKit
import Foundation
import Network
import Security

enum StreamConstants {
    static let bonjourServiceType = "_macpeek._tcp."
    static let defaultPort: UInt16 = 5910
    static let headerSize = 5
    static let maxPayloadSize = 16 * 1024 * 1024
    static let deviceKeyLength = 32
    static let pairingPINLifetimeSeconds: TimeInterval = 120
    static let protocolVersion: UInt8 = 1
    static let websiteURL = URL(string: "https://macpeek.enigmare.xyz")!
}

enum StreamMessageType: UInt8, Sendable {
    // Client -> Host
    case auth = 1
    case requestKeyframe = 2
    case pairRequest = 3
    case pointerMove = 10
    case pointerButton = 11
    case pointerClick = 12
    case scrollPixel = 13
    case keyEvent = 14
    case clipboardText = 15
    case unlockMac = 16
    case setAudioEnabled = 17

    // Host -> Client
    case authResult = 100
    case streamInfo = 101
    case videoConfig = 102
    case videoFrame = 103
    case error = 104
    case pairApproved = 105
    case hostWakeInfo = 106
    case lockState = 107
    case unlockResult = 108
    case audioFrame = 109
}

enum StreamMouseButton: UInt8, Sendable {
    case left = 0
    case right = 1
    case middle = 2
}

struct PairedCredential: Codable, Equatable, Sendable {
    let deviceID: String
    let key: Data

    var tlsIdentity: String {
        "dev:\(deviceID)"
    }
}

struct PairingQRPayload: Equatable, Sendable {
    static let version = 1
    static let scheme = "macpeek"
    static let host = "pair"

    let name: String
    let serviceName: String?
    let hosts: [String]
    let port: UInt16
    let token: String

    func toURL() -> URL? {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        var items: [URLQueryItem] = [
            URLQueryItem(name: "v", value: String(Self.version)),
            URLQueryItem(name: "n", value: name),
            URLQueryItem(name: "p", value: String(port)),
            URLQueryItem(name: "t", value: token)
        ]
        if let serviceName, !serviceName.isEmpty {
            items.append(URLQueryItem(name: "s", value: serviceName))
        }
        if !hosts.isEmpty {
            items.append(URLQueryItem(name: "h", value: hosts.joined(separator: ",")))
        }
        components.queryItems = items
        return components.url
    }

    static func parse(from string: String) -> PairingQRPayload? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == scheme,
              components.host?.lowercased() == host,
              let items = components.queryItems else {
            return nil
        }

        var map: [String: String] = [:]
        for item in items {
            if let value = item.value {
                map[item.name] = value
            }
        }

        guard let versionStr = map["v"], Int(versionStr) == version,
              let token = map["t"], token.count >= 16, token.count <= 128,
              let portStr = map["p"], let port = UInt16(portStr), port > 0 else {
            return nil
        }

        let serviceName = map["s"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = map["n"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if let rawName, !rawName.isEmpty {
            resolvedName = rawName
        } else if let serviceName, !serviceName.isEmpty {
            resolvedName = serviceName
        } else {
            resolvedName = "Mac"
        }

        let parsedHosts = (map["h"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return PairingQRPayload(
            name: resolvedName,
            serviceName: (serviceName?.isEmpty == false) ? serviceName : nil,
            hosts: parsedHosts,
            port: port,
            token: token
        )
    }
}

enum StreamAuthMode: Sendable {
    case pairing(pin: String, deviceName: String)
    case device(PairedCredential)
}

enum StreamSessionState: Equatable, Sendable {
    case idle
    case connecting
    case authenticating
    case initializing
    case connected(desktopName: String, width: Int, height: Int)
    case disconnected(reason: String?)
    case failed(message: String, needsPIN: Bool)
}

enum StreamError: LocalizedError, Sendable {
    case connectionClosed
    case connectionFailed(String)
    case invalidPacket(String)

    var errorDescription: String? {
        switch self {
        case .connectionClosed:
            return "Connection to Mac was closed."
        case .connectionFailed(let reason):
            return "Connection failed: \(reason)"
        case .invalidPacket(let reason):
            return "Protocol error: \(reason)"
        }
    }
}

/// X11-compatible key codes shared between iOS client and macOS `InputInjector`.
enum MacKeysym {
    static let backspace: UInt32 = 0xFF08
    static let tab: UInt32 = 0xFF09
    static let returnKey: UInt32 = 0xFF0D
    static let escape: UInt32 = 0xFF1B
    static let delete: UInt32 = 0xFFFF
    static let home: UInt32 = 0xFF50
    static let left: UInt32 = 0xFF51
    static let up: UInt32 = 0xFF52
    static let right: UInt32 = 0xFF53
    static let down: UInt32 = 0xFF54
    static let pageUp: UInt32 = 0xFF55
    static let pageDown: UInt32 = 0xFF56
    static let end: UInt32 = 0xFF57

    static let shiftLeft: UInt32 = 0xFFE1
    static let controlLeft: UInt32 = 0xFFE3
    static let optionLeft: UInt32 = 0xFFE9
    static let commandLeft: UInt32 = 0xFFEB
    static let space: UInt32 = 0x0020

    static func forCharacter(_ ch: Character) -> UInt32? {
        if ch == "\n" || ch == "\r" {
            return returnKey
        }
        if ch == "\t" {
            return tab
        }
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else {
            return nil
        }
        let value = scalar.value
        if (0x20...0x7E).contains(value) || (0xA0...0xFF).contains(value) {
            return value
        }
        if value > 0xFF && value <= 0x10FFFF {
            return 0x0100_0000 | value
        }
        return nil
    }
}

enum StreamCodec {
    static func encodePacket(type: StreamMessageType, payload: Data = Data()) -> Data {
        var packet = Data(capacity: StreamConstants.headerSize + payload.count)
        packet.append(type.rawValue)
        let len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: len) { packet.append(contentsOf: $0) }
        packet.append(payload)
        return packet
    }

    static func encodeDeviceAuth(deviceID: String, deviceName: String? = nil) -> Data {
        if let name = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return encodePacket(type: .auth, payload: Data("\(deviceID)\n\(name)".utf8))
        }
        return encodePacket(type: .auth, payload: Data(deviceID.utf8))
    }

    static func decodeDeviceAuth(_ payload: Data) -> (deviceID: String, deviceName: String?) {
        let raw = String(decoding: payload, as: UTF8.self)
        let parts = raw.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let id = String(parts.first ?? "")
        guard parts.count == 2 else { return (id, nil) }
        let name = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (id, name.isEmpty ? nil : name)
    }

    static func encodePairRequest(pin: String, deviceName: String, clientID: String? = nil) -> Data {
        let pinBytes = Data(pin.utf8)
        let trimmedClientID = clientID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameField: String
        if let trimmedClientID, !trimmedClientID.isEmpty {
            let safeName = deviceName.replacingOccurrences(of: "\n", with: " ")
            nameField = "\(safeName)\n\(trimmedClientID)"
        } else {
            nameField = deviceName
        }
        let nameBytes = Data(nameField.utf8)
        var data = Data(capacity: 1 + pinBytes.count + nameBytes.count)
        data.append(UInt8(min(255, pinBytes.count)))
        data.append(pinBytes.prefix(255))
        data.append(nameBytes)
        return encodePacket(type: .pairRequest, payload: data)
    }

    static func decodePairRequest(_ payload: Data) -> (pin: String, deviceName: String, clientID: String?)? {
        guard payload.count >= 1 else { return nil }
        let s = payload.startIndex
        let pinLen = Int(payload[s])
        guard payload.count >= 1 + pinLen else { return nil }
        let pin = String(decoding: payload[(s + 1)..<(s + 1 + pinLen)], as: UTF8.self)
        let rawMeta = String(decoding: payload[(s + 1 + pinLen)..<payload.endIndex], as: UTF8.self)
        let parts = rawMeta.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let rawName = String(parts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? "iPhone" : rawName
        let clientID: String?
        if parts.count == 2 {
            let trimmedID = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            clientID = trimmedID.isEmpty ? nil : String(trimmedID.prefix(128))
        } else {
            clientID = nil
        }
        return (pin, name, clientID)
    }

    static func encodePairApproved(_ credential: PairedCredential) -> Data {
        let idBytes = Data(credential.deviceID.utf8)
        var data = Data(capacity: 1 + idBytes.count + credential.key.count)
        data.append(UInt8(min(255, idBytes.count)))
        data.append(idBytes.prefix(255))
        data.append(credential.key)
        return encodePacket(type: .pairApproved, payload: data)
    }

    static func decodePairApproved(_ payload: Data) -> PairedCredential? {
        guard payload.count >= 1 else { return nil }
        let s = payload.startIndex
        let idLen = Int(payload[s])
        guard payload.count == 1 + idLen + StreamConstants.deviceKeyLength else { return nil }
        let id = String(decoding: payload[(s + 1)..<(s + 1 + idLen)], as: UTF8.self)
        let key = Data(payload[(s + 1 + idLen)..<payload.endIndex])
        return PairedCredential(deviceID: id, key: key)
    }

    static func encodeAuthResult(ok: Bool, message: String = "") -> Data {
        var data = Data()
        data.append(ok ? 1 : 0)
        data.append(Data(message.utf8))
        return encodePacket(type: .authResult, payload: data)
    }

    static func encodeStreamInfo(
        width: Int,
        height: Int,
        hostName: String,
        protocolVersion: UInt8 = StreamConstants.protocolVersion
    ) -> Data {
        var data = Data()
        data.append(protocolVersion)
        appendUInt16BE(UInt16(clamping: width), to: &data)
        appendUInt16BE(UInt16(clamping: height), to: &data)
        data.append(Data(hostName.utf8))
        return encodePacket(type: .streamInfo, payload: data)
    }

    static func decodeStreamInfo(_ payload: Data) -> (protocolVersion: UInt8, width: Int, height: Int, hostName: String)? {
        guard payload.count >= 5 else { return nil }
        let s = payload.startIndex
        let version = payload[s]
        let width = Int(readUInt16BE(payload, at: 1))
        let height = Int(readUInt16BE(payload, at: 3))
        let hostName = String(decoding: payload[(s + 5)..<payload.endIndex], as: UTF8.self)
        return (version, width, height, hostName)
    }

    static func encodeVideoConfig(sps: Data, pps: Data) -> Data {
        var data = Data(capacity: 4 + sps.count + pps.count)
        appendUInt16BE(UInt16(sps.count), to: &data)
        data.append(sps)
        appendUInt16BE(UInt16(pps.count), to: &data)
        data.append(pps)
        return encodePacket(type: .videoConfig, payload: data)
    }

    static func decodeVideoConfig(_ payload: Data) -> (sps: Data, pps: Data)? {
        guard payload.count >= 4 else { return nil }
        let spsLen = Int(readUInt16BE(payload, at: 0))
        guard payload.count >= 4 + spsLen else { return nil }
        let s = payload.startIndex
        let sps = Data(payload[(s + 2)..<(s + 2 + spsLen)])
        let ppsLen = Int(readUInt16BE(payload, at: 2 + spsLen))
        guard payload.count >= 4 + spsLen + ppsLen else { return nil }
        let ppsStart = s + 4 + spsLen
        let pps = Data(payload[ppsStart..<(ppsStart + ppsLen)])
        return (sps, pps)
    }

    static func encodeVideoFrame(isKeyframe: Bool, ptsMicroseconds: UInt64, avccData: Data) -> Data {
        var data = Data(capacity: 9 + avccData.count)
        data.append(isKeyframe ? 1 : 0)
        let ptsBE = ptsMicroseconds.bigEndian
        withUnsafeBytes(of: ptsBE) { data.append(contentsOf: $0) }
        data.append(avccData)
        return encodePacket(type: .videoFrame, payload: data)
    }

    static func encodePointerMove(xNorm: Float, yNorm: Float) -> Data {
        var data = Data(capacity: 8)
        appendFloat32BE(xNorm, to: &data)
        appendFloat32BE(yNorm, to: &data)
        return encodePacket(type: .pointerMove, payload: data)
    }

    static func encodePointerButton(button: StreamMouseButton, down: Bool, xNorm: Float, yNorm: Float) -> Data {
        var data = Data(capacity: 10)
        data.append(button.rawValue)
        data.append(down ? 1 : 0)
        appendFloat32BE(xNorm, to: &data)
        appendFloat32BE(yNorm, to: &data)
        return encodePacket(type: .pointerButton, payload: data)
    }

    static func encodePointerClick(button: StreamMouseButton, count: UInt8, xNorm: Float, yNorm: Float) -> Data {
        var data = Data(capacity: 10)
        data.append(button.rawValue)
        data.append(count)
        appendFloat32BE(xNorm, to: &data)
        appendFloat32BE(yNorm, to: &data)
        return encodePacket(type: .pointerClick, payload: data)
    }

    static func encodeScrollPixel(dx: Float, dy: Float, xNorm: Float, yNorm: Float) -> Data {
        var data = Data(capacity: 16)
        appendFloat32BE(dx, to: &data)
        appendFloat32BE(dy, to: &data)
        appendFloat32BE(xNorm, to: &data)
        appendFloat32BE(yNorm, to: &data)
        return encodePacket(type: .scrollPixel, payload: data)
    }

    static func encodeKeyEvent(keysym: UInt32, down: Bool) -> Data {
        var data = Data(capacity: 5)
        let ksBE = keysym.bigEndian
        withUnsafeBytes(of: ksBE) { data.append(contentsOf: $0) }
        data.append(down ? 1 : 0)
        return encodePacket(type: .keyEvent, payload: data)
    }

    static func encodeClipboard(text: String, pasteAfter: Bool) -> Data {
        var data = Data()
        data.append(pasteAfter ? 1 : 0)
        data.append(Data(text.utf8))
        return encodePacket(type: .clipboardText, payload: data)
    }

    static func encodeUnlockMac(passwordData: Data) -> Data {
        encodePacket(type: .unlockMac, payload: passwordData)
    }

    static func decodeUnlockMac(_ payload: Data) -> Data? {
        guard !payload.isEmpty, payload.count <= 1024 else { return nil }
        return payload
    }

    static func encodeLockState(locked: Bool) -> Data {
        encodePacket(type: .lockState, payload: Data([locked ? 1 : 0]))
    }

    static func decodeLockState(_ payload: Data) -> Bool? {
        guard payload.count == 1 else { return nil }
        return payload[payload.startIndex] != 0
    }

    static func encodeUnlockResult(ok: Bool, message: String = "") -> Data {
        var data = Data()
        data.append(ok ? 1 : 0)
        data.append(Data(message.utf8))
        return encodePacket(type: .unlockResult, payload: data)
    }

    static func decodeUnlockResult(_ payload: Data) -> (ok: Bool, message: String)? {
        guard payload.count >= 1 else { return nil }
        let ok = payload[payload.startIndex] != 0
        let message = String(decoding: payload.dropFirst(), as: UTF8.self)
        return (ok, message)
    }

    static func encodeSetAudioEnabled(enabled: Bool, muteMacSpeakers: Bool) -> Data {
        encodePacket(
            type: .setAudioEnabled,
            payload: Data([enabled ? 1 : 0, muteMacSpeakers ? 1 : 0])
        )
    }

    static func decodeSetAudioEnabled(_ payload: Data) -> (enabled: Bool, muteMacSpeakers: Bool)? {
        guard payload.count >= 2 else { return nil }
        let s = payload.startIndex
        return (payload[s] != 0, payload[s + 1] != 0)
    }

    /// Codec byte `0` = interleaved 16-bit signed little-endian PCM.
    static func encodeAudioFrame(sampleRate: UInt32, channels: UInt8, pcmData: Data) -> Data {
        var data = Data(capacity: 6 + pcmData.count)
        data.append(0) // codec: Int16 LE PCM
        data.append(channels)
        let srBE = sampleRate.bigEndian
        withUnsafeBytes(of: srBE) { data.append(contentsOf: $0) }
        data.append(pcmData)
        return encodePacket(type: .audioFrame, payload: data)
    }

    static func decodeAudioFrame(_ payload: Data) -> (codec: UInt8, channels: UInt8, sampleRate: UInt32, pcmData: Data)? {
        guard payload.count > 6 else { return nil }
        let s = payload.startIndex
        let codec = payload[s]
        let channels = payload[s + 1]
        let sampleRate = readUInt32BE(payload, at: 2)
        guard codec == 0, channels >= 1, channels <= 2, sampleRate >= 8000, sampleRate <= 192000 else {
            return nil
        }
        let pcm = Data(payload[(s + 6)..<payload.endIndex])
        guard pcm.count % (Int(channels) * 2) == 0 else { return nil }
        return (codec, channels, sampleRate, pcm)
    }

    static func encodeError(_ message: String) -> Data {
        encodePacket(type: .error, payload: Data(message.utf8))
    }

    static func encodeHostWakeInfo(macAddresses: [String]) -> Data {
        let normalized = normalizedUniqueMACAddresses(macAddresses)
        let body: [String: Any] = ["macAddresses": normalized]
        let payload = (try? JSONSerialization.data(withJSONObject: body, options: [])) ?? Data()
        return encodePacket(type: .hostWakeInfo, payload: payload)
    }

    static func decodeHostWakeInfo(_ payload: Data) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let raw = (object["macAddresses"] as? [String]) ?? (object["mac_addresses"] as? [String]) else {
            return []
        }
        return normalizedUniqueMACAddresses(raw)
    }

    /// Parses and validates a 6-byte IEEE MAC address string (e.g. "AA:BB:CC:DD:EE:FF" or "aa-bb-cc-dd-ee-ff").
    /// Rejects empty, malformed, all-zero, and broadcast addresses.
    static func parseMACAddressBytes(_ value: String) -> [UInt8]? {
        let cleaned = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ".", with: "")
        guard cleaned.count == 12 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        var index = cleaned.startIndex
        for _ in 0..<6 {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        if bytes.allSatisfy({ $0 == 0x00 }) || bytes.allSatisfy({ $0 == 0xFF }) {
            return nil
        }
        return bytes
    }

    static func formatMACAddress(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 6,
              !bytes.allSatisfy({ $0 == 0x00 }),
              !bytes.allSatisfy({ $0 == 0xFF }) else {
            return nil
        }
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    static func normalizedUniqueMACAddresses(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in values {
            guard let bytes = parseMACAddressBytes(raw),
                  let formatted = formatMACAddress(bytes),
                  seen.insert(formatted).inserted else {
                continue
            }
            result.append(formatted)
        }
        return result
    }

    // MARK: - Primitive Binary Helpers

    static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        let be = value.bigEndian
        withUnsafeBytes(of: be) { data.append(contentsOf: $0) }
    }

    static func appendFloat32BE(_ value: Float, to data: inout Data) {
        let bits = value.bitPattern.bigEndian
        withUnsafeBytes(of: bits) { data.append(contentsOf: $0) }
    }

    static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        let s = data.startIndex + offset
        return (UInt16(data[s]) << 8) | UInt16(data[s + 1])
    }

    static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let s = data.startIndex + offset
        return (UInt32(data[s]) << 24)
            | (UInt32(data[s + 1]) << 16)
            | (UInt32(data[s + 2]) << 8)
            | UInt32(data[s + 3])
    }

    static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        let s = data.startIndex + offset
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[s + i])
        }
        return value
    }

    static func readFloat32BE(_ data: Data, at offset: Int) -> Float {
        Float(bitPattern: readUInt32BE(data, at: offset))
    }
}

/// Native TLS 1.2 ECDHE-PSK (ChaCha20-Poly1305, Perfect Forward Secrecy) transport.
/// Supports both one-time pairing (`"pair"` identity derived from the rotating 6-digit PIN)
/// and permanent paired reconnects (`"dev:<id>"` identity backed by a random 256-bit key).
enum StreamTLS {
    static let pairingIdentity = "pair"

    static func makeServerParameters(pairingPIN: String?, pairedDevices: [PairedCredential]) -> NWParameters {
        let (params, secOptions) = baseTLSParameters()

        if let pairingPIN, !pairingPIN.isEmpty {
            addPSK(key: derivePairingPSK(from: pairingPIN), identity: pairingIdentity, to: secOptions)
        }
        for device in pairedDevices {
            addPSK(key: device.key, identity: device.tlsIdentity, to: secOptions)
        }

        return params
    }

    static func makeClientParameters(authMode: StreamAuthMode) -> NWParameters {
        let (params, secOptions) = baseTLSParameters()

        switch authMode {
        case .pairing(let pin, _):
            addPSK(key: derivePairingPSK(from: pin), identity: pairingIdentity, to: secOptions)
        case .device(let credential):
            addPSK(key: credential.key, identity: credential.tlsIdentity, to: secOptions)
        }

        return params
    }

    static func derivePairingPSK(from pin: String) -> Data {
        let input = Data("macpeek.tls.pair.v2:\(pin)".utf8)
        let digest = SHA256.hash(data: input)
        return Data(digest)
    }

    /// Generates a 128-bit URL-safe pairing token encoded in `macpeek://pair?...` QR codes.
    static func generatePairingToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func generateDeviceKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: StreamConstants.deviceKeyLength)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        return Data(bytes)
    }

    private static func baseTLSParameters() -> (NWParameters, sec_protocol_options_t) {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true

        let tlsOptions = NWProtocolTLS.Options()
        let secOptions = tlsOptions.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(secOptions, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(
            secOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!
        )

        let parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        parameters.includePeerToPeer = true
        parameters.allowLocalEndpointReuse = true
        return (parameters, secOptions)
    }

    private static func addPSK(key: Data, identity: String, to secOptions: sec_protocol_options_t) {
        let keyDispatch = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let idDispatch = Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(
            secOptions,
            keyDispatch as __DispatchData,
            idDispatch as __DispatchData
        )
    }
}

/// Maps Apple `utsname` hardware identifiers (e.g. `iPhone13,3`) to readable model names
/// without requiring the restricted `user-assigned-device-name` entitlement.
enum DeviceModelName {
    static var current: String {
        let identifier = hardwareIdentifier()
        return friendlyName(for: identifier)
    }

    static func hardwareIdentifier() -> String {
        #if targetEnvironment(simulator)
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !sim.isEmpty {
            return sim
        }
        #endif
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) {
                String(cString: $0)
            }
        }
    }

    static func friendlyName(for identifier: String) -> String {
        if let mapped = modelMap[identifier] {
            return mapped
        }
        if identifier.hasPrefix("iPhone") { return "iPhone" }
        if identifier.hasPrefix("iPad") { return "iPad" }
        return identifier.isEmpty ? "iPhone" : identifier
    }

    private static let modelMap: [String: String] = [
        // iPhone 11 series & SE 2
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd gen)",
        // iPhone 12 series
        "iPhone13,1": "iPhone 12 mini",
        "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max",
        // iPhone 13 series & SE 3
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd gen)",
        // iPhone 14 series
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        // iPhone 15 series
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        // iPhone 16 series & 16e
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        // iPhone 17 series
        "iPhone18,1": "iPhone 17 Pro",
        "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17",
        "iPhone18,4": "iPhone Air"
    ]
}
