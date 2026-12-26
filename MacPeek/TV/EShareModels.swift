import Foundation
import Network
import Observation

enum EShareConstants {
    static let bonjourServiceType = "_eshareserver._tcp"
    static let controlPort: UInt16 = 8121
    static let heartbeatPort: UInt16 = 57395
    static let touchWidth: CGFloat = 1280
    static let touchHeight: CGFloat = 720
    static let handshakeTimeoutSeconds: Double = 6.0
    static let authCommand = "auth\r\nsdcard 8888 eshare\r\n\r\n"
}

struct SavedTV: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var host: String
    var controlPort: UInt16
    var bonjourServiceName: String?
    var lastConnected: Date?

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        controlPort: UInt16 = EShareConstants.controlPort,
        bonjourServiceName: String? = nil,
        lastConnected: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.controlPort = controlPort
        self.bonjourServiceName = bonjourServiceName
        self.lastConnected = lastConnected
    }
}

@MainActor
@Observable
final class SavedTVStore {
    private static let storageKey = "com.macpeek.savedTVs.v1"

    private(set) var tvs: [SavedTV] = []

    init() {
        load()
    }

    func reload() {
        load()
    }

    func upsert(_ tv: SavedTV) {
        if let index = tvs.firstIndex(where: { $0.id == tv.id }) {
            tvs[index] = tv
        } else if let bonjourName = tv.bonjourServiceName,
                  let index = tvs.firstIndex(where: {
                      $0.bonjourServiceName?.precomposedStringWithCanonicalMapping ==
                      bonjourName.precomposedStringWithCanonicalMapping
                  }) {
            var merged = tv
            merged.id = tvs[index].id
            tvs[index] = merged
        } else if let index = tvs.firstIndex(where: {
            $0.host.caseInsensitiveCompare(tv.host) == .orderedSame && $0.controlPort == tv.controlPort
        }) {
            var merged = tv
            merged.id = tvs[index].id
            tvs[index] = merged
        } else {
            tvs.append(tv)
        }
        sortAndSave()
    }

    func delete(_ tv: SavedTV) {
        tvs.removeAll { $0.id == tv.id }
        save()
    }

    func markConnected(id: UUID, resolvedHost: String?) {
        guard let index = tvs.firstIndex(where: { $0.id == id }) else { return }
        tvs[index].lastConnected = Date()
        if let resolvedHost, !resolvedHost.isEmpty {
            tvs[index].host = resolvedHost
        }
        sortAndSave()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([SavedTV].self, from: data) else {
            tvs = []
            return
        }
        tvs = decoded
    }

    private func sortAndSave() {
        tvs.sort { lhs, rhs in
            switch (lhs.lastConnected, rhs.lastConnected) {
            case let (l?, r?): return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(tvs) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}

struct DiscoveredTV: Identifiable, Hashable {
    let id: String
    let name: String
    let endpoint: NWEndpoint

    var normalizedName: String {
        name.precomposedStringWithCanonicalMapping
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: DiscoveredTV, rhs: DiscoveredTV) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }
}

struct TVServerInfo: Equatable {
    let name: String
    let version: Int?
    let flavor: String?
    let remoteFunction: Bool
    let supportTextInput: Bool
    let webPort: Int?

    static func parse(from jsonData: Data) -> TVServerInfo? {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let name = obj["name"] as? String else {
            return nil
        }
        return TVServerInfo(
            name: name,
            version: obj["version"] as? Int,
            flavor: obj["flavor"] as? String,
            remoteFunction: (obj["remoteFunction"] as? Int ?? 0) != 0,
            supportTextInput: (obj["supportTextInput"] as? Int ?? 0) != 0,
            webPort: obj["webPort"] as? Int
        )
    }
}

struct TVVolumeState: Equatable {
    var current: Int
    var max: Int

    static func parse(from text: String) -> TVVolumeState? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/")
        guard parts.count == 2,
              let cur = Int(parts[0]),
              let maximum = Int(parts[1]),
              maximum > 0 else {
            return nil
        }
        return TVVolumeState(current: min(Swift.max(0, cur), maximum), max: maximum)
    }
}

struct TVAppInfo: Identifiable, Equatable {
    var id: String { packageName }
    let name: String
    let packageName: String
    let version: String
    let iconData: Data
}

enum EShareKeyCode: Int {
    case home = 3
    case back = 4
    case dpadUp = 19
    case dpadDown = 20
    case dpadLeft = 21
    case dpadRight = 22
    case dpadCenter = 23
    case volumeUp = 24
    case volumeDown = 25
    case power = 26
    case tab = 61
    case space = 62
    case enter = 66
    case del = 67
    case menu = 82
    case search = 84
    case playPause = 85
    case rewind = 89
    case fastForward = 90
    case pageUp = 92
    case pageDown = 93
    case escape = 111
    case volumeMute = 164
}

enum EShareKeyMapper {
    /// Maps ASCII characters to standard Android KeyEvent keycodes.
    /// Returns nil for characters that cannot be represented as a single unshifted Android keycode.
    static func keyCode(for character: Character) -> Int? {
        guard let raw = character.asciiValue else {
            return nil
        }
        let ascii = (65...90).contains(raw) ? raw + 32 : raw
        switch ascii {
        case 97...122: // a-z
            return 29 + Int(ascii - 97)
        case 48...57: // 0-9
            return 7 + Int(ascii - 48)
        case 32: // space
            return EShareKeyCode.space.rawValue
        case 10, 13: // enter
            return EShareKeyCode.enter.rawValue
        case 44: // ,
            return 55
        case 46: // .
            return 56
        case 96: // `
            return 68
        case 45: // -
            return 69
        case 61: // =
            return 70
        case 91: // [
            return 71
        case 93: // ]
            return 72
        case 92: // \
            return 73
        case 59: // ;
            return 74
        case 39: // '
            return 75
        case 47: // /
            return 76
        case 64: // @
            return 77
        case 43: // +
            return 81
        case 42: // *
            return 17
        case 35: // #
            return 18
        default:
            return nil
        }
    }
}

struct TVSessionTarget: Identifiable {
    let id = UUID()
    let displayName: String
    let savedTVID: UUID?
    let endpoint: NWEndpoint?
    let host: String?
    let controlPort: UInt16
    let bonjourServiceName: String?
}
