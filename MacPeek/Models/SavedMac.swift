import Foundation
import Observation

struct SavedMac: Identifiable, Codable, Equatable, Hashable {
    var id: UUID
    var name: String
    var host: String
    var port: UInt16
    var bonjourServiceName: String?
    var lastConnected: Date?
    var macAddresses: [String]?

    init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: UInt16 = StreamConstants.defaultPort,
        bonjourServiceName: String? = nil,
        lastConnected: Date? = nil,
        macAddresses: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.bonjourServiceName = bonjourServiceName
        self.lastConnected = lastConnected
        self.macAddresses = macAddresses
    }

    var normalizedWakeAddresses: [String] {
        StreamCodec.normalizedUniqueMACAddresses(macAddresses ?? [])
    }
}

@MainActor
@Observable
final class SavedMacStore {
    private static let storageKey = "com.macpeek.savedMacs.v2"

    private(set) var macs: [SavedMac] = []

    init() {
        load()
    }

    func upsert(_ mac: SavedMac) {
        if let index = macs.firstIndex(where: { $0.id == mac.id }) {
            macs[index] = mac
        } else {
            macs.append(mac)
        }
        sortAndSave()
    }

    func markConnected(id: UUID) {
        guard let index = macs.firstIndex(where: { $0.id == id }) else { return }
        macs[index].lastConnected = Date()
        sortAndSave()
    }

    func updateWakeAddresses(id: UUID, addresses: [String]) {
        let normalized = StreamCodec.normalizedUniqueMACAddresses(addresses)
        guard !normalized.isEmpty,
              let index = macs.firstIndex(where: { $0.id == id }) else { return }
        if macs[index].normalizedWakeAddresses != normalized {
            macs[index].macAddresses = normalized
            save()
        }
    }

    func delete(_ mac: SavedMac) {
        macs.removeAll(where: { $0.id == mac.id })
        try? KeychainStore.deleteCredential(for: mac.id)
        try? KeychainStore.deleteMacPassword(for: mac.id)
        save()
    }

    private func sortAndSave() {
        macs.sort { lhs, rhs in
            let lDate = lhs.lastConnected ?? .distantPast
            let rDate = rhs.lastConnected ?? .distantPast
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([SavedMac].self, from: data) else {
            macs = []
            return
        }
        macs = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(macs) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
}
