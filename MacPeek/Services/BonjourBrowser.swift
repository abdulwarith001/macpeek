import Foundation
import Network
import Observation

struct DiscoveredMac: Identifiable, Hashable {
    let id: String
    let name: String
    let endpoint: NWEndpoint

    var normalizedName: String {
        name.precomposedStringWithCanonicalMapping
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: DiscoveredMac, rhs: DiscoveredMac) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }
}

enum BonjourDiscoveryState: Equatable {
    case idle
    case searching
    case ready
    case failed(String)
}

@MainActor
@Observable
final class BonjourBrowser {
    private(set) var discovered: [DiscoveredMac] = []
    private(set) var state: BonjourDiscoveryState = .idle
    private(set) var isRefreshing = false

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var refreshFinishTask: Task<Void, Never>?
    private let queue = DispatchQueue(label: "com.macpeek.bonjour", qos: .utility)

    func start(userInitiated: Bool = false) {
        let oldBrowser = browser
        browser = nil
        oldBrowser?.cancel()

        state = .searching
        if userInitiated {
            isRefreshing = true
            refreshFinishTask?.cancel()
            refreshFinishTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(650))
                self?.isRefreshing = false
            }
        }

        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjour(type: StreamConstants.bonjourServiceType, domain: "local.")
        let nwBrowser = NWBrowser(for: descriptor, using: parameters)
        self.browser = nwBrowser

        nwBrowser.stateUpdateHandler = { [weak self, weak nwBrowser] newState in
            Task { @MainActor [weak self] in
                guard let self, let nwBrowser, self.browser === nwBrowser else { return }
                switch newState {
                case .ready:
                    self.state = .ready
                case .waiting(let error):
                    self.state = .failed(self.describe(error))
                    self.isRefreshing = false
                case .failed(let error):
                    self.state = .failed(self.describe(error))
                    self.isRefreshing = false
                case .cancelled:
                    self.state = .idle
                    self.isRefreshing = false
                default:
                    break
                }
            }
        }

        nwBrowser.browseResultsChangedHandler = { [weak self, weak nwBrowser] results, _ in
            let parsed = results.compactMap { result -> DiscoveredMac? in
                guard case .service(let name, let type, let domain, _) = result.endpoint else {
                    return nil
                }
                let id = "\(name).\(type)\(domain)"
                return DiscoveredMac(id: id, name: name, endpoint: result.endpoint)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

            Task { @MainActor [weak self] in
                guard let self, let nwBrowser, self.browser === nwBrowser else { return }
                self.discovered = parsed
            }
        }

        nwBrowser.start(queue: queue)
    }

    func stop() {
        refreshFinishTask?.cancel()
        refreshFinishTask = nil
        let oldBrowser = browser
        browser = nil
        oldBrowser?.cancel()
        state = .idle
        isRefreshing = false
    }

    func matches(serviceName: String?, savedName: String) -> DiscoveredMac? {
        if let serviceName {
            let target = serviceName.precomposedStringWithCanonicalMapping
            if let match = discovered.first(where: { $0.normalizedName == target }) {
                return match
            }
        }
        let fallback = savedName.precomposedStringWithCanonicalMapping
        return discovered.first(where: { $0.normalizedName == fallback })
    }

    private func describe(_ error: NWError) -> String {
        switch error {
        case .dns(let code):
            if code == -65570 {
                return "Local Network permission denied. Enable it in iOS Settings → MacPeek."
            }
            return "Local discovery error (DNS \(code))."
        default:
            return error.localizedDescription
        }
    }
}
