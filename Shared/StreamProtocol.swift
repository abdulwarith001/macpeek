import CryptoKit
import Foundation
import Network
import Security

enum StreamConstants {
    static let bonjourServiceType = "_macpeek._tcp."
    static let defaultPort: UInt16 = 5910
    static let headerSize = 5
    static let maxPayloadSize = 16 * 1024 * 1024
    static let fileChunkSize = 256 * 1024
    static let maxFileTransferSize: UInt64 = 2 * 1024 * 1024 * 1024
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
    case fileStart = 18
    case fileChunk = 19
    case fileEnd = 20
    case listDir = 21
    case createDir = 22
    case filePullRequest = 23
    case captureScreenshot = 24
    case thumbnailRequest = 25
    case setKeepAwake = 26
    case searchFiles = 27
    case listApps = 28
    case appAction = 29
    case systemStatsRequest = 30
    case terminalOpen = 31
    case terminalInput = 32
    case terminalResize = 33
    case terminalClose = 34
    case launchApp = 35
    case appIconRequest = 36
    case setStreamQuality = 37
    case setHostCursorHidden = 38
    case clipboardHistoryRequest = 39
    case clearClipboardHistory = 40
    case macControlsRequest = 41
    case setMacVolume = 42
    case macMediaKey = 43
    case macSystemAction = 44
    case storageBreakdownRequest = 45
    case moveItemToTrash = 46
    case deleteClipboardItem = 47
    case clipboardImageRequest = 48
    case fileManage = 49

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
    case fileResult = 110
    case dirListing = 111
    case filePullStart = 112
    case filePullChunk = 113
    case filePullEnd = 114
    case thumbnailResult = 115
    case keepAwakeState = 116
    case searchResults = 117
    case appsList = 118
    case appActionResult = 119
    case systemStats = 120
    case terminalOutput = 121
    case terminalClosed = 122
    case appIconResult = 123
    case cursorPosition = 124
    case clipboardHistory = 125
    case macControlsState = 126
    case storageBreakdown = 127
    case trashItemResult = 128
    case clipboardImageResult = 129
    case fileManageResult = 130
}

enum CursorSizeOption: Int, CaseIterable, Identifiable, Sendable {
    case normal = 0
    case large = 1
    case extraLarge = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .normal: return "Normal"
        case .large: return "Large"
        case .extraLarge: return "Extra Large"
        }
    }

    var subtitle: String {
        switch self {
        case .normal: return "Real Mac cursor"
        case .large: return "1.5× crisp pointer on iPhone"
        case .extraLarge: return "2.2× easy-to-spot pointer"
        }
    }

    var scale: Double {
        switch self {
        case .normal: return 1.0
        case .large: return 1.5
        case .extraLarge: return 2.2
        }
    }

    var usesOverlay: Bool {
        self != .normal
    }
}

enum CursorColorOption: Int, CaseIterable, Identifiable, Sendable {
    case classic = 0
    case white = 1
    case yellow = 2
    case cyan = 3
    case violet = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .classic: return "Classic Black"
        case .white: return "High-Contrast White"
        case .yellow: return "Neon Yellow"
        case .cyan: return "Bright Cyan"
        case .violet: return "Electric Violet"
        }
    }
}

enum StreamMouseButton: UInt8, Sendable {
    case left = 0
    case right = 1
    case middle = 2
}

enum StreamQualityMode: UInt8, CaseIterable, Identifiable, Sendable {
    case auto = 0
    case high = 1
    case balanced = 2
    case dataSaver = 3

    var id: UInt8 { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .high: return "High"
        case .balanced: return "Balanced"
        case .dataSaver: return "Data Saver"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return "High on Wi-Fi, Balanced on Tailscale"
        case .high: return "1920px • 60 fps • 12 Mbps"
        case .balanced: return "1280px • 30 fps • 3 Mbps"
        case .dataSaver: return "960px • 24 fps • 1.2 Mbps"
        }
    }

    func resolvedProfile(isRemote: Bool) -> StreamQualityProfile {
        switch self {
        case .auto:
            return isRemote ? .balanced : .high
        case .high:
            return .high
        case .balanced:
            return .balanced
        case .dataSaver:
            return .dataSaver
        }
    }
}

struct StreamQualityProfile: Equatable, Sendable {
    let maxWidth: Int
    let fps: Int
    let bitrate: Int
    let maxKeyframeIntervalSeconds: Double
    let maxInFlightBytes: Int

    static let high = StreamQualityProfile(
        maxWidth: 1920,
        fps: 60,
        bitrate: 12_000_000,
        maxKeyframeIntervalSeconds: 2.0,
        maxInFlightBytes: 512 * 1024
    )

    static let balanced = StreamQualityProfile(
        maxWidth: 1280,
        fps: 30,
        bitrate: 3_000_000,
        maxKeyframeIntervalSeconds: 1.5,
        maxInFlightBytes: 256 * 1024
    )

    static let dataSaver = StreamQualityProfile(
        maxWidth: 960,
        fps: 24,
        bitrate: 1_200_000,
        maxKeyframeIntervalSeconds: 1.5,
        maxInFlightBytes: 160 * 1024
    )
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

    // MARK: - File Transfer & Home-Scoped Folder Browsing

    struct DirFileEntry: Codable, Equatable, Hashable, Sendable {
        let name: String
        let size: UInt64
    }

    struct DirListingPayload: Codable, Equatable, Sendable {
        let currentPath: String
        let folders: [String]
        let files: [DirFileEntry]?
        let error: String?

        init(currentPath: String, folders: [String], files: [DirFileEntry]? = nil, error: String? = nil) {
            self.currentPath = currentPath
            self.folders = folders
            self.files = files
            self.error = error
        }
    }

    static func encodeFileStart(transferID: UInt32, totalSize: UInt64, dirPath: String, fileName: String) -> Data {
        let dirBytes = Data(dirPath.utf8)
        let nameBytes = Data(fileName.utf8)
        var data = Data(capacity: 14 + dirBytes.count + nameBytes.count)
        appendUInt32BE(transferID, to: &data)
        appendUInt64BE(totalSize, to: &data)
        appendUInt16BE(UInt16(min(Int(UInt16.max), dirBytes.count)), to: &data)
        data.append(dirBytes.prefix(Int(UInt16.max)))
        data.append(nameBytes)
        return encodePacket(type: .fileStart, payload: data)
    }

    static func decodeFileStart(_ payload: Data) -> (transferID: UInt32, totalSize: UInt64, dirPath: String, fileName: String)? {
        guard payload.count >= 14 else { return nil }
        let transferID = readUInt32BE(payload, at: 0)
        let totalSize = readUInt64BE(payload, at: 4)
        let dirLen = Int(readUInt16BE(payload, at: 12))
        guard payload.count >= 14 + dirLen else { return nil }
        let s = payload.startIndex
        let dirPath = String(decoding: payload[(s + 14)..<(s + 14 + dirLen)], as: UTF8.self)
        let fileName = String(decoding: payload[(s + 14 + dirLen)..<payload.endIndex], as: UTF8.self)
        return (transferID, totalSize, dirPath, fileName)
    }

    static func encodeFileChunk(transferID: UInt32, offset: UInt64, chunk: Data) -> Data {
        var data = Data(capacity: 12 + chunk.count)
        appendUInt32BE(transferID, to: &data)
        appendUInt64BE(offset, to: &data)
        data.append(chunk)
        return encodePacket(type: .fileChunk, payload: data)
    }

    static func decodeFileChunk(_ payload: Data) -> (transferID: UInt32, offset: UInt64, chunk: Data)? {
        guard payload.count >= 12 else { return nil }
        let transferID = readUInt32BE(payload, at: 0)
        let offset = readUInt64BE(payload, at: 4)
        let s = payload.startIndex
        let chunk = Data(payload[(s + 12)..<payload.endIndex])
        return (transferID, offset, chunk)
    }

    static func encodeFileEnd(transferID: UInt32, sha256: Data) -> Data {
        var data = Data(capacity: 4 + sha256.count)
        appendUInt32BE(transferID, to: &data)
        data.append(sha256)
        return encodePacket(type: .fileEnd, payload: data)
    }

    static func decodeFileEnd(_ payload: Data) -> (transferID: UInt32, sha256: Data)? {
        guard payload.count == 36 else { return nil }
        let transferID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        return (transferID, Data(payload[(s + 4)..<(s + 36)]))
    }

    static func encodeFileResult(transferID: UInt32, ok: Bool, message: String) -> Data {
        var data = Data(capacity: 5 + message.utf8.count)
        appendUInt32BE(transferID, to: &data)
        data.append(ok ? 1 : 0)
        data.append(Data(message.utf8))
        return encodePacket(type: .fileResult, payload: data)
    }

    static func decodeFileResult(_ payload: Data) -> (transferID: UInt32, ok: Bool, message: String)? {
        guard payload.count >= 5 else { return nil }
        let transferID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let ok = payload[s + 4] != 0
        let message = String(decoding: payload[(s + 5)..<payload.endIndex], as: UTF8.self)
        return (transferID, ok, message)
    }

    static func encodeListDir(requestID: UInt32, relativePath: String, includeFiles: Bool = false) -> Data {
        var data = Data(capacity: 5 + relativePath.utf8.count)
        appendUInt32BE(requestID, to: &data)
        if includeFiles {
            data.append(0x01)
        }
        data.append(Data(relativePath.utf8))
        return encodePacket(type: .listDir, payload: data)
    }

    static func decodeListDir(_ payload: Data) -> (requestID: UInt32, relativePath: String, includeFiles: Bool)? {
        guard payload.count >= 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        if payload.count >= 5 && payload[s + 4] == 0x01 {
            let path = String(decoding: payload[(s + 5)..<payload.endIndex], as: UTF8.self)
            return (requestID, path, true)
        }
        let path = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return (requestID, path, false)
    }

    static func encodeFilePullRequest(transferID: UInt32, relativeFilePath: String) -> Data {
        var data = Data(capacity: 4 + relativeFilePath.utf8.count)
        appendUInt32BE(transferID, to: &data)
        data.append(Data(relativeFilePath.utf8))
        return encodePacket(type: .filePullRequest, payload: data)
    }

    static func decodeFilePullRequest(_ payload: Data) -> (transferID: UInt32, relativeFilePath: String)? {
        guard payload.count >= 5 else { return nil }
        let transferID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let path = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return (transferID, path)
    }

    static func encodeCaptureScreenshot(transferID: UInt32) -> Data {
        var data = Data(capacity: 4)
        appendUInt32BE(transferID, to: &data)
        return encodePacket(type: .captureScreenshot, payload: data)
    }

    static func decodeCaptureScreenshot(_ payload: Data) -> UInt32? {
        guard payload.count == 4 else { return nil }
        return readUInt32BE(payload, at: 0)
    }

    static func encodeFilePullStart(transferID: UInt32, totalSize: UInt64, fileName: String) -> Data {
        let nameBytes = Data(fileName.utf8)
        var data = Data(capacity: 12 + nameBytes.count)
        appendUInt32BE(transferID, to: &data)
        appendUInt64BE(totalSize, to: &data)
        data.append(nameBytes)
        return encodePacket(type: .filePullStart, payload: data)
    }

    static func decodeFilePullStart(_ payload: Data) -> (transferID: UInt32, totalSize: UInt64, fileName: String)? {
        guard payload.count >= 12 else { return nil }
        let transferID = readUInt32BE(payload, at: 0)
        let totalSize = readUInt64BE(payload, at: 4)
        let s = payload.startIndex
        let fileName = String(decoding: payload[(s + 12)..<payload.endIndex], as: UTF8.self)
        return (transferID, totalSize, fileName)
    }

    static func encodeFilePullChunk(transferID: UInt32, offset: UInt64, chunk: Data) -> Data {
        var data = Data(capacity: 12 + chunk.count)
        appendUInt32BE(transferID, to: &data)
        appendUInt64BE(offset, to: &data)
        data.append(chunk)
        return encodePacket(type: .filePullChunk, payload: data)
    }

    static func decodeFilePullChunk(_ payload: Data) -> (transferID: UInt32, offset: UInt64, chunk: Data)? {
        guard payload.count >= 12 else { return nil }
        let transferID = readUInt32BE(payload, at: 0)
        let offset = readUInt64BE(payload, at: 4)
        let s = payload.startIndex
        return (transferID, offset, Data(payload[(s + 12)..<payload.endIndex]))
    }

    static func encodeFilePullEnd(transferID: UInt32, sha256: Data) -> Data {
        var data = Data(capacity: 4 + sha256.count)
        appendUInt32BE(transferID, to: &data)
        data.append(sha256)
        return encodePacket(type: .filePullEnd, payload: data)
    }

    static func decodeFilePullEnd(_ payload: Data) -> (transferID: UInt32, sha256: Data)? {
        guard payload.count == 36 else { return nil }
        let transferID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        return (transferID, Data(payload[(s + 4)..<(s + 36)]))
    }

    static func encodeThumbnailRequest(requestID: UInt32, relativeFilePath: String) -> Data {
        var data = Data(capacity: 4 + relativeFilePath.utf8.count)
        appendUInt32BE(requestID, to: &data)
        data.append(Data(relativeFilePath.utf8))
        return encodePacket(type: .thumbnailRequest, payload: data)
    }

    static func decodeThumbnailRequest(_ payload: Data) -> (requestID: UInt32, relativeFilePath: String)? {
        guard payload.count >= 5 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let path = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return (requestID, path)
    }

    static func encodeThumbnailResult(requestID: UInt32, jpegData: Data?) -> Data {
        var data = Data(capacity: 5 + (jpegData?.count ?? 0))
        appendUInt32BE(requestID, to: &data)
        if let jpegData, !jpegData.isEmpty {
            data.append(1)
            data.append(jpegData)
        } else {
            data.append(0)
        }
        return encodePacket(type: .thumbnailResult, payload: data)
    }

    static func decodeThumbnailResult(_ payload: Data) -> (requestID: UInt32, jpegData: Data?)? {
        guard payload.count >= 5 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let ok = payload[s + 4] != 0
        guard ok, payload.count > 5 else { return (requestID, nil) }
        return (requestID, Data(payload[(s + 5)..<payload.endIndex]))
    }

    static func encodeCreateDir(requestID: UInt32, parentPath: String, folderName: String) -> Data {
        let parentBytes = Data(parentPath.utf8)
        let nameBytes = Data(folderName.utf8)
        var data = Data(capacity: 6 + parentBytes.count + nameBytes.count)
        appendUInt32BE(requestID, to: &data)
        appendUInt16BE(UInt16(min(Int(UInt16.max), parentBytes.count)), to: &data)
        data.append(parentBytes.prefix(Int(UInt16.max)))
        data.append(nameBytes)
        return encodePacket(type: .createDir, payload: data)
    }

    static func decodeCreateDir(_ payload: Data) -> (requestID: UInt32, parentPath: String, folderName: String)? {
        guard payload.count >= 6 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let parentLen = Int(readUInt16BE(payload, at: 4))
        guard payload.count >= 6 + parentLen else { return nil }
        let s = payload.startIndex
        let parentPath = String(decoding: payload[(s + 6)..<(s + 6 + parentLen)], as: UTF8.self)
        let folderName = String(decoding: payload[(s + 6 + parentLen)..<payload.endIndex], as: UTF8.self)
        return (requestID, parentPath, folderName)
    }

    static func encodeDirListing(requestID: UInt32, listing: DirListingPayload) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        let encoded = (try? JSONEncoder().encode(listing)) ?? Data("{\"currentPath\":\"\",\"folders\":[]}".utf8)
        data.append(encoded)
        return encodePacket(type: .dirListing, payload: data)
    }

    static func decodeDirListing(_ payload: Data) -> (requestID: UInt32, listing: DirListingPayload)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        guard let listing = try? JSONDecoder().decode(DirListingPayload.self, from: Data(payload[(s + 4)..<payload.endIndex])) else {
            return nil
        }
        return (requestID, listing)
    }

    /// Strips paths, control characters, and leading dots to prevent traversal and hidden file overwrites.
    static func sanitizeFileName(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\0", with: "")
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
        let lastPart = cleaned
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var stripped = lastPart
        while stripped.hasPrefix(".") {
            stripped.removeFirst()
        }
        stripped = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.isEmpty || stripped == "." || stripped == ".." {
            return "file"
        }
        if stripped.utf8.count <= 200 {
            return stripped
        }
        let ns = stripped as NSString
        let ext = ns.pathExtension
        let extSuffix = ext.isEmpty ? "" : ".\(ext.prefix(20))"
        let baseBudget = max(1, 200 - extSuffix.utf8.count)
        let base = ns.deletingPathExtension
        var out = ""
        for ch in base {
            let candidate = out + String(ch)
            if candidate.utf8.count > baseBudget { break }
            out = candidate
        }
        return (out.isEmpty ? "file" : out) + extSuffix
    }

    /// Validates a single folder name to be created inside the user's Mac Home folder.
    static func sanitizeFolderName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.hasPrefix("."),
              trimmed.utf8.count <= 120,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(":"),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "\0" }) else {
            return nil
        }
        return trimmed
    }

    /// Validates a Home-relative folder path ("" means `~`), rejecting absolute paths, `..`,
    /// hidden dot-folders (`.ssh`, `.config`, etc.), top-level `Library`/`Applications`, backslashes, and control chars.
    static func normalizeRelativePath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." || trimmed == "~" {
            return ""
        }
        if trimmed.hasPrefix("/")
            || trimmed.contains("\\")
            || trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "\0" }) {
            return nil
        }
        var stripped = trimmed
        if stripped.hasPrefix("~/") {
            stripped.removeFirst(2)
        }
        let parts = stripped.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for part in parts {
            if part == "." || part == ".." || part.hasPrefix(".") {
                return nil
            }
        }
        if let first = parts.first?.lowercased(),
           first == "library" || first == "applications" {
            return nil
        }
        return parts.joined(separator: "/")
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

    // MARK: - Productivity Tools (Keep Awake, Search, Apps, System Monitor, Terminal)

    enum AppActionKind: UInt8, Sendable {
        case activate = 0
        case quit = 1
        case forceQuit = 2
    }

    struct KeepAwakeStatePayload: Codable, Equatable, Sendable {
        let active: Bool
        /// Unix timestamp in seconds when awake assertion auto-expires; `0` means indefinite or inactive.
        let expiresAtUnix: UInt64
    }

    struct SearchResultFile: Codable, Equatable, Sendable, Identifiable {
        let name: String
        let relativePath: String
        let size: UInt64
        let modifiedUnix: UInt64

        var id: String { relativePath }
    }

    struct SearchResultFolder: Codable, Equatable, Sendable, Identifiable {
        let name: String
        let relativePath: String

        var id: String { relativePath }
    }

    struct SearchResultsPayload: Codable, Equatable, Sendable {
        let query: String
        let files: [SearchResultFile]
        let folders: [SearchResultFolder]?
        let error: String?

        init(query: String, files: [SearchResultFile], folders: [SearchResultFolder]? = nil, error: String? = nil) {
            self.query = query
            self.files = files
            self.folders = folders
            self.error = error
        }
    }

    struct MacAppInfo: Codable, Equatable, Sendable, Identifiable {
        let pid: Int32
        let name: String
        let bundleID: String
        let isActive: Bool
        let isRunning: Bool

        var id: String {
            bundleID.isEmpty ? "app:\(pid):\(name)" : bundleID
        }

        init(pid: Int32, name: String, bundleID: String, isActive: Bool, isRunning: Bool = true) {
            self.pid = pid
            self.name = name
            self.bundleID = bundleID
            self.isActive = isActive
            self.isRunning = isRunning
        }
    }

    struct MacProcessInfo: Codable, Equatable, Sendable, Identifiable {
        let pid: Int32
        let name: String
        let memoryBytes: UInt64
        let cpuPercent: Float
        let isGUI: Bool
        let helperCount: Int

        var id: String {
            isGUI ? "gui:\(name)" : "proc:\(pid)"
        }

        init(pid: Int32, name: String, memoryBytes: UInt64, cpuPercent: Float, isGUI: Bool, helperCount: Int = 0) {
            self.pid = pid
            self.name = name
            self.memoryBytes = memoryBytes
            self.cpuPercent = cpuPercent
            self.isGUI = isGUI
            self.helperCount = helperCount
        }
    }

    struct SystemStatsPayload: Codable, Equatable, Sendable {
        let cpuPercent: Float
        let memoryUsedBytes: UInt64
        let memoryTotalBytes: UInt64
        let diskFreeBytes: UInt64
        let diskTotalBytes: UInt64
        let batteryPercent: Int?
        let isCharging: Bool
        let isPluggedIn: Bool
        let topProcesses: [MacProcessInfo]
    }

    static func sanitizeSearchQuery(_ raw: String) -> String? {
        let cleaned = raw
            .replacingOccurrences(of: "\0", with: "")
            .unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count >= 2, cleaned.utf8.count <= 120 else {
            return nil
        }
        return cleaned
    }

    static func encodeSetKeepAwake(durationMinutes: UInt16) -> Data {
        var data = Data()
        appendUInt16BE(durationMinutes, to: &data)
        return encodePacket(type: .setKeepAwake, payload: data)
    }

    static func decodeSetKeepAwake(_ payload: Data) -> UInt16? {
        guard payload.count == 2 else { return nil }
        return readUInt16BE(payload, at: 0)
    }

    static func encodeSetStreamQuality(_ mode: StreamQualityMode) -> Data {
        encodePacket(type: .setStreamQuality, payload: Data([mode.rawValue]))
    }

    static func decodeSetStreamQuality(_ payload: Data) -> StreamQualityMode? {
        guard payload.count == 1 else { return nil }
        return StreamQualityMode(rawValue: payload[payload.startIndex])
    }

    static func encodeSetHostCursorHidden(_ hidden: Bool) -> Data {
        encodePacket(type: .setHostCursorHidden, payload: Data([hidden ? 1 : 0]))
    }

    static func decodeSetHostCursorHidden(_ payload: Data) -> Bool? {
        guard payload.count == 1 else { return nil }
        return payload[payload.startIndex] != 0
    }

    static func encodeCursorPosition(xNorm: Float, yNorm: Float) -> Data {
        var data = Data(capacity: 8)
        appendFloat32BE(xNorm, to: &data)
        appendFloat32BE(yNorm, to: &data)
        return encodePacket(type: .cursorPosition, payload: data)
    }

    static func decodeCursorPosition(_ payload: Data) -> (xNorm: Float, yNorm: Float)? {
        guard payload.count == 8 else { return nil }
        return (readFloat32BE(payload, at: 0), readFloat32BE(payload, at: 4))
    }

    static func encodeKeepAwakeState(active: Bool, expiresAtUnix: UInt64) -> Data {
        var data = Data([active ? 1 : 0])
        appendUInt64BE(expiresAtUnix, to: &data)
        return encodePacket(type: .keepAwakeState, payload: data)
    }

    static func decodeKeepAwakeState(_ payload: Data) -> KeepAwakeStatePayload? {
        guard payload.count == 9 else { return nil }
        let active = payload[payload.startIndex] != 0
        let expires = readUInt64BE(payload, at: 1)
        return KeepAwakeStatePayload(active: active, expiresAtUnix: expires)
    }

    static func encodeSearchFiles(requestID: UInt32, query: String) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(Data(query.prefix(120).utf8))
        return encodePacket(type: .searchFiles, payload: data)
    }

    static func decodeSearchFiles(_ payload: Data) -> (requestID: UInt32, query: String)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let query = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return (requestID, query)
    }

    static func encodeSearchResults(requestID: UInt32, result: SearchResultsPayload) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        let encoded = (try? JSONEncoder().encode(result)) ?? Data("{\"query\":\"\",\"files\":[]}".utf8)
        data.append(encoded)
        return encodePacket(type: .searchResults, payload: data)
    }

    static func decodeSearchResults(_ payload: Data) -> (requestID: UInt32, result: SearchResultsPayload)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        guard let result = try? JSONDecoder().decode(SearchResultsPayload.self, from: Data(payload[(s + 4)..<payload.endIndex])) else {
            return nil
        }
        return (requestID, result)
    }

    static func encodeListApps(requestID: UInt32) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        return encodePacket(type: .listApps, payload: data)
    }

    static func decodeListApps(_ payload: Data) -> UInt32? {
        guard payload.count == 4 else { return nil }
        return readUInt32BE(payload, at: 0)
    }

    static func encodeAppsList(requestID: UInt32, apps: [MacAppInfo]) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        let encoded = (try? JSONEncoder().encode(apps)) ?? Data("[]".utf8)
        data.append(encoded)
        return encodePacket(type: .appsList, payload: data)
    }

    static func decodeAppsList(_ payload: Data) -> (requestID: UInt32, apps: [MacAppInfo])? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        guard let apps = try? JSONDecoder().decode([MacAppInfo].self, from: Data(payload[(s + 4)..<payload.endIndex])) else {
            return nil
        }
        return (requestID, apps)
    }

    static func encodeAppAction(requestID: UInt32, action: AppActionKind, pid: Int32) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(action.rawValue)
        appendUInt32BE(UInt32(bitPattern: pid), to: &data)
        return encodePacket(type: .appAction, payload: data)
    }

    static func decodeAppAction(_ payload: Data) -> (requestID: UInt32, action: AppActionKind, pid: Int32)? {
        guard payload.count == 9,
              let action = AppActionKind(rawValue: payload[payload.startIndex + 4]) else {
            return nil
        }
        let requestID = readUInt32BE(payload, at: 0)
        let pid = Int32(bitPattern: readUInt32BE(payload, at: 5))
        return (requestID, action, pid)
    }

    static func encodeLaunchApp(requestID: UInt32, bundleID: String) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(Data(bundleID.prefix(256).utf8))
        return encodePacket(type: .launchApp, payload: data)
    }

    static func decodeLaunchApp(_ payload: Data) -> (requestID: UInt32, bundleID: String)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let bundleID = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return (requestID, bundleID)
    }

    static func encodeAppIconRequest(requestID: UInt32, bundleID: String) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(Data(bundleID.prefix(256).utf8))
        return encodePacket(type: .appIconRequest, payload: data)
    }

    static func decodeAppIconRequest(_ payload: Data) -> (requestID: UInt32, bundleID: String)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let bundleID = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return (requestID, bundleID)
    }

    static func encodeAppIconResult(requestID: UInt32, pngData: Data?) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        if let pngData, !pngData.isEmpty, pngData.count <= 256 * 1024 {
            data.append(pngData)
        }
        return encodePacket(type: .appIconResult, payload: data)
    }

    static func decodeAppIconResult(_ payload: Data) -> (requestID: UInt32, pngData: Data?)? {
        guard payload.count >= 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let bytes = payload.count > 4 ? Data(payload[(s + 4)..<payload.endIndex]) : nil
        return (requestID, bytes)
    }

    static func encodeAppActionResult(requestID: UInt32, ok: Bool, message: String) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(ok ? 1 : 0)
        data.append(Data(message.utf8))
        return encodePacket(type: .appActionResult, payload: data)
    }

    static func decodeAppActionResult(_ payload: Data) -> (requestID: UInt32, ok: Bool, message: String)? {
        guard payload.count >= 5 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let ok = payload[payload.startIndex + 4] != 0
        let s = payload.startIndex
        let msg = String(decoding: payload[(s + 5)..<payload.endIndex], as: UTF8.self)
        return (requestID, ok, msg)
    }

    static func encodeSystemStatsRequest(requestID: UInt32) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        return encodePacket(type: .systemStatsRequest, payload: data)
    }

    static func decodeSystemStatsRequest(_ payload: Data) -> UInt32? {
        guard payload.count == 4 else { return nil }
        return readUInt32BE(payload, at: 0)
    }

    static func encodeSystemStats(requestID: UInt32, stats: SystemStatsPayload) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        if let encoded = try? JSONEncoder().encode(stats) {
            data.append(encoded)
        }
        return encodePacket(type: .systemStats, payload: data)
    }

    static func decodeSystemStats(_ payload: Data) -> (requestID: UInt32, stats: SystemStatsPayload)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        guard let stats = try? JSONDecoder().decode(SystemStatsPayload.self, from: Data(payload[(s + 4)..<payload.endIndex])) else {
            return nil
        }
        return (requestID, stats)
    }

    // MARK: - Clipboard History, Mac Controls & Storage Breakdown

    enum ClipboardItemKind: String, Codable, Sendable {
        case text
        case link
        case image
    }

    struct ClipboardHistoryItem: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let kind: ClipboardItemKind
        let text: String?
        let imageWidth: Int?
        let imageHeight: Int?
        let timestampUnix: UInt64
    }

    struct ClipboardHistoryPayload: Codable, Equatable, Sendable {
        let items: [ClipboardHistoryItem]
    }

    enum MacMediaKey: UInt8, CaseIterable, Sendable {
        case previous = 0
        case playPause = 1
        case next = 2
    }

    enum MacSystemAction: UInt8, Sendable {
        case sleepDisplay = 0
        case lockScreen = 1
    }

    struct MacControlsState: Codable, Equatable, Sendable {
        let volume: Float
        let isMuted: Bool
        let supportsVolume: Bool
    }

    struct StorageEntry: Codable, Equatable, Identifiable, Sendable {
        let path: String
        let name: String
        let sizeBytes: UInt64
        let isDirectory: Bool
        let canTrash: Bool
        let isPartial: Bool?
        let note: String?

        var id: String { path }
    }

    struct StorageBreakdownPayload: Codable, Equatable, Sendable {
        let totalDiskBytes: UInt64
        let freeDiskBytes: UInt64
        let entries: [StorageEntry]
    }

    static func encodeClipboardHistoryRequest(requestID: UInt32) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        return encodePacket(type: .clipboardHistoryRequest, payload: data)
    }

    static func decodeClipboardHistoryRequest(_ payload: Data) -> UInt32? {
        guard payload.count == 4 else { return nil }
        return readUInt32BE(payload, at: 0)
    }

    static func encodeClearClipboardHistory() -> Data {
        encodePacket(type: .clearClipboardHistory, payload: Data())
    }

    static func encodeDeleteClipboardItem(id: String) -> Data {
        encodePacket(type: .deleteClipboardItem, payload: Data(id.utf8))
    }

    static func decodeDeleteClipboardItem(_ payload: Data) -> String? {
        guard !payload.isEmpty, payload.count <= 128 else { return nil }
        return String(decoding: payload, as: UTF8.self)
    }

    static func encodeClipboardImageRequest(requestID: UInt32, id: String) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(Data(id.utf8))
        return encodePacket(type: .clipboardImageRequest, payload: data)
    }

    static func decodeClipboardImageRequest(_ payload: Data) -> (requestID: UInt32, id: String)? {
        guard payload.count > 4, payload.count <= 132 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let id = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return id.isEmpty ? nil : (requestID, id)
    }

    static func encodeClipboardImageResult(requestID: UInt32, jpegData: Data?) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        if let jpegData, !jpegData.isEmpty, jpegData.count <= 2 * 1024 * 1024 {
            data.append(jpegData)
        }
        return encodePacket(type: .clipboardImageResult, payload: data)
    }

    static func decodeClipboardImageResult(_ payload: Data) -> (requestID: UInt32, jpegData: Data?)? {
        guard payload.count >= 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let bytes = payload.count > 4 ? Data(payload[(s + 4)..<payload.endIndex]) : nil
        return (requestID, bytes)
    }

    static func encodeClipboardHistory(requestID: UInt32, history: ClipboardHistoryPayload) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        if let encoded = try? JSONEncoder().encode(history) {
            data.append(encoded)
        }
        return encodePacket(type: .clipboardHistory, payload: data)
    }

    static func decodeClipboardHistory(_ payload: Data) -> (requestID: UInt32, history: ClipboardHistoryPayload)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        guard let history = try? JSONDecoder().decode(ClipboardHistoryPayload.self, from: Data(payload[(s + 4)..<payload.endIndex])) else {
            return nil
        }
        return (requestID, history)
    }

    static func encodeMacControlsRequest(requestID: UInt32) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        return encodePacket(type: .macControlsRequest, payload: data)
    }

    static func decodeMacControlsRequest(_ payload: Data) -> UInt32? {
        guard payload.count == 4 else { return nil }
        return readUInt32BE(payload, at: 0)
    }

    static func encodeSetMacVolume(volume: Float, isMuted: Bool) -> Data {
        var data = Data(capacity: 5)
        appendFloat32BE(max(0, min(1, volume)), to: &data)
        data.append(isMuted ? 1 : 0)
        return encodePacket(type: .setMacVolume, payload: data)
    }

    static func decodeSetMacVolume(_ payload: Data) -> (volume: Float, isMuted: Bool)? {
        guard payload.count == 5 else { return nil }
        let volume = max(0, min(1, readFloat32BE(payload, at: 0)))
        let isMuted = payload[payload.startIndex + 4] != 0
        return (volume, isMuted)
    }

    static func encodeMacMediaKey(_ key: MacMediaKey) -> Data {
        encodePacket(type: .macMediaKey, payload: Data([key.rawValue]))
    }

    static func decodeMacMediaKey(_ payload: Data) -> MacMediaKey? {
        guard payload.count == 1 else { return nil }
        return MacMediaKey(rawValue: payload[payload.startIndex])
    }

    static func encodeMacSystemAction(_ action: MacSystemAction) -> Data {
        encodePacket(type: .macSystemAction, payload: Data([action.rawValue]))
    }

    static func decodeMacSystemAction(_ payload: Data) -> MacSystemAction? {
        guard payload.count == 1 else { return nil }
        return MacSystemAction(rawValue: payload[payload.startIndex])
    }

    static func encodeMacControlsState(requestID: UInt32, state: MacControlsState) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        if let encoded = try? JSONEncoder().encode(state) {
            data.append(encoded)
        }
        return encodePacket(type: .macControlsState, payload: data)
    }

    static func decodeMacControlsState(_ payload: Data) -> (requestID: UInt32, state: MacControlsState)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        guard let state = try? JSONDecoder().decode(MacControlsState.self, from: Data(payload[(s + 4)..<payload.endIndex])) else {
            return nil
        }
        return (requestID, state)
    }

    static func encodeStorageBreakdownRequest(requestID: UInt32) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        return encodePacket(type: .storageBreakdownRequest, payload: data)
    }

    static func decodeStorageBreakdownRequest(_ payload: Data) -> UInt32? {
        guard payload.count == 4 else { return nil }
        return readUInt32BE(payload, at: 0)
    }

    static func encodeStorageBreakdown(requestID: UInt32, payload: StorageBreakdownPayload) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        if let encoded = try? JSONEncoder().encode(payload) {
            data.append(encoded)
        }
        return encodePacket(type: .storageBreakdown, payload: data)
    }

    static func decodeStorageBreakdown(_ payload: Data) -> (requestID: UInt32, breakdown: StorageBreakdownPayload)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        guard let breakdown = try? JSONDecoder().decode(StorageBreakdownPayload.self, from: Data(payload[(s + 4)..<payload.endIndex])) else {
            return nil
        }
        return (requestID, breakdown)
    }

    static func encodeMoveItemToTrash(requestID: UInt32, path: String) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(Data(path.utf8))
        return encodePacket(type: .moveItemToTrash, payload: data)
    }

    static func decodeMoveItemToTrash(_ payload: Data) -> (requestID: UInt32, path: String)? {
        guard payload.count > 4 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let s = payload.startIndex
        let path = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return path.isEmpty ? nil : (requestID, path)
    }

    static func encodeTrashItemResult(requestID: UInt32, ok: Bool, message: String) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(ok ? 1 : 0)
        data.append(Data(message.utf8))
        return encodePacket(type: .trashItemResult, payload: data)
    }

    static func decodeTrashItemResult(_ payload: Data) -> (requestID: UInt32, ok: Bool, message: String)? {
        guard payload.count >= 5 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let ok = payload[payload.startIndex + 4] != 0
        let s = payload.startIndex
        let msg = String(decoding: payload[(s + 5)..<payload.endIndex], as: UTF8.self)
        return (requestID, ok, msg)
    }

    // MARK: - File Browser Actions (Rename, Duplicate, Move to Trash)

    enum FileManageAction: String, Codable, Sendable {
        case rename
        case duplicate
        case trash
    }

    struct FileManageRequestPayload: Codable, Sendable {
        let requestID: UInt32
        let action: FileManageAction
        let relativePath: String
        let newName: String?
    }

    static func encodeFileManage(_ req: FileManageRequestPayload) -> Data {
        let encoded = (try? JSONEncoder().encode(req)) ?? Data()
        return encodePacket(type: .fileManage, payload: encoded)
    }

    static func decodeFileManage(_ payload: Data) -> FileManageRequestPayload? {
        guard !payload.isEmpty, payload.count <= 8192 else { return nil }
        return try? JSONDecoder().decode(FileManageRequestPayload.self, from: payload)
    }

    static func encodeFileManageResult(requestID: UInt32, ok: Bool, message: String) -> Data {
        var data = Data()
        appendUInt32BE(requestID, to: &data)
        data.append(ok ? 1 : 0)
        data.append(Data(message.utf8))
        return encodePacket(type: .fileManageResult, payload: data)
    }

    static func decodeFileManageResult(_ payload: Data) -> (requestID: UInt32, ok: Bool, message: String)? {
        guard payload.count >= 5 else { return nil }
        let requestID = readUInt32BE(payload, at: 0)
        let ok = payload[payload.startIndex + 4] != 0
        let s = payload.startIndex
        let msg = String(decoding: payload[(s + 5)..<payload.endIndex], as: UTF8.self)
        return (requestID, ok, msg)
    }

    static func encodeTerminalOpen(cols: UInt16, rows: UInt16) -> Data {
        var data = Data()
        appendUInt16BE(cols, to: &data)
        appendUInt16BE(rows, to: &data)
        return encodePacket(type: .terminalOpen, payload: data)
    }

    static func decodeTerminalSize(_ payload: Data) -> (cols: UInt16, rows: UInt16)? {
        guard payload.count == 4 else { return nil }
        let cols = min(max(readUInt16BE(payload, at: 0), 20), 400)
        let rows = min(max(readUInt16BE(payload, at: 2), 5), 200)
        return (cols, rows)
    }

    static func encodeTerminalResize(cols: UInt16, rows: UInt16) -> Data {
        var data = Data()
        appendUInt16BE(cols, to: &data)
        appendUInt16BE(rows, to: &data)
        return encodePacket(type: .terminalResize, payload: data)
    }

    static func encodeTerminalInput(_ bytes: Data) -> Data {
        encodePacket(type: .terminalInput, payload: Data(bytes.prefix(16 * 1024)))
    }

    static func encodeTerminalOutput(_ bytes: Data) -> Data {
        encodePacket(type: .terminalOutput, payload: bytes)
    }

    static func encodeTerminalClose() -> Data {
        encodePacket(type: .terminalClose, payload: Data())
    }

    static func encodeTerminalClosed(exitCode: Int32, message: String) -> Data {
        var data = Data()
        appendUInt32BE(UInt32(bitPattern: exitCode), to: &data)
        data.append(Data(message.utf8))
        return encodePacket(type: .terminalClosed, payload: data)
    }

    static func decodeTerminalClosed(_ payload: Data) -> (exitCode: Int32, message: String)? {
        guard payload.count >= 4 else { return nil }
        let code = Int32(bitPattern: readUInt32BE(payload, at: 0))
        let s = payload.startIndex
        let msg = String(decoding: payload[(s + 4)..<payload.endIndex], as: UTF8.self)
        return (code, msg)
    }

    // MARK: - Primitive Binary Helpers

    static func appendUInt16BE(_ value: UInt16, to data: inout Data) {
        let be = value.bigEndian
        withUnsafeBytes(of: be) { data.append(contentsOf: $0) }
    }

    static func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        let be = value.bigEndian
        withUnsafeBytes(of: be) { data.append(contentsOf: $0) }
    }

    static func appendUInt64BE(_ value: UInt64, to data: inout Data) {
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
        tcpOptions.keepaliveIdle = 4
        tcpOptions.keepaliveInterval = 2
        tcpOptions.keepaliveCount = 3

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
