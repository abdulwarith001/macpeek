import Network
import SwiftUI
import UIKit

struct ConnectPromptSheet: View {
    let title: String
    let subtitle: String
    let endpoint: NWEndpoint?
    let host: String?
    let port: UInt16
    let initialErrorMessage: String?
    let onPaired: (_ credential: PairedCredential, _ rememberDevice: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pin = ""
    @State private var rememberDevice = true
    @State private var isVerifying = false
    @State private var errorMessage: String?
    @FocusState private var isPINFocused: Bool

    init(
        title: String,
        subtitle: String,
        endpoint: NWEndpoint?,
        host: String?,
        port: UInt16,
        errorMessage: String?,
        onPaired: @escaping (PairedCredential, Bool) -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.endpoint = endpoint
        self.host = host
        self.port = port
        self.initialErrorMessage = errorMessage
        self.onPaired = onPaired
        _errorMessage = State(initialValue: errorMessage)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.headline)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    TextField("6-digit Pairing PIN", text: $pin)
                        .keyboardType(.numberPad)
                        .autocorrectionDisabled()
                        .focused($isPINFocused)
                        .disabled(isVerifying)
                        .submitLabel(.go)
                        .onSubmit {
                            attemptPairing()
                        }

                    Toggle("Remember this Mac (256-bit key)", isOn: $rememberDevice)
                        .disabled(isVerifying)
                } footer: {
                    Text("Click the MacPeek Host icon in your Mac's menu bar for the one-time 6-digit PIN. After pairing, your iPhone reconnects automatically without a PIN.")
                }

                if isVerifying {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Verifying PIN with Mac…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Pair with Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isVerifying)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Pair") {
                        attemptPairing()
                    }
                    .fontWeight(.semibold)
                    .disabled(isVerifying || pin.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)
                }
            }
            .onAppear {
                isPINFocused = true
            }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(isVerifying)
    }

    private func attemptPairing() {
        let cleanPIN = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanPIN.count >= 6, !isVerifying else { return }

        errorMessage = nil
        isVerifying = true
        let deviceName = UIDevice.current.name

        Task {
            do {
                let credential = try await StreamClient.pair(
                    endpoint: endpoint,
                    host: host,
                    port: port,
                    pin: cleanPIN,
                    deviceName: deviceName
                )
                isVerifying = false
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                onPaired(credential, rememberDevice)
            } catch {
                isVerifying = false
                pin = ""
                errorMessage = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                isPINFocused = true
            }
        }
    }
}

struct ManualMacEditorSheet: View {
    enum Mode {
        case add
        case edit(SavedMac)
    }

    let mode: Mode
    let onSave: (SavedMac) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""
    @State private var portString = String(StreamConstants.defaultPort)
    @State private var validationError: String?

    init(mode: Mode, onSave: @escaping (SavedMac) -> Void) {
        self.mode = mode
        self.onSave = onSave
        if case .edit(let mac) = mode {
            _name = State(initialValue: mac.name)
            _host = State(initialValue: mac.host)
            _portString = State(initialValue: String(mac.port))
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    TextField("Display Name (e.g. MacBook Pro)", text: $name)
                    TextField("Hostname or IP (e.g. MyMac.local)", text: $host)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    TextField("Port (default \(StreamConstants.defaultPort))", text: $portString)
                        .keyboardType(.numberPad)
                }

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private var title: String {
        switch mode {
        case .add: return "Add Mac"
        case .edit: return "Edit Mac"
        }
    }

    private func save() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            validationError = "Enter a hostname or local IP address."
            return
        }
        guard let port = UInt16(portString.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            validationError = "Enter a valid TCP port between 1 and 65535."
            return
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? trimmedHost : trimmedName

        switch mode {
        case .add:
            onSave(SavedMac(
                name: resolvedName,
                host: trimmedHost,
                port: port
            ))
        case .edit(var existing):
            existing.name = resolvedName
            existing.host = trimmedHost
            existing.port = port
            onSave(existing)
        }
    }
}
