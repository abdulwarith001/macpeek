import AVFoundation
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
    let resolveEndpoint: ((PairingQRPayload) -> NWEndpoint?)?
    let onPaired: (
        _ payload: PairingQRPayload,
        _ endpoint: NWEndpoint?,
        _ resolvedHost: String?,
        _ credential: PairedCredential,
        _ rememberDevice: Bool
    ) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var rememberDevice = true
    @State private var isVerifying = false
    @State private var errorMessage: String?
    @State private var cameraState: CameraPermissionState = .checking
    @State private var scannerGeneration = 0
    @State private var lastRejectedCodeAt: Date = .distantPast

    private enum CameraPermissionState: Equatable {
        case checking
        case authorized
        case denied
        case unavailable
    }

    init(
        title: String,
        subtitle: String,
        endpoint: NWEndpoint?,
        host: String?,
        port: UInt16,
        errorMessage: String?,
        resolveEndpoint: ((PairingQRPayload) -> NWEndpoint?)? = nil,
        onPaired: @escaping (PairingQRPayload, NWEndpoint?, String?, PairedCredential, Bool) -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.endpoint = endpoint
        self.host = host
        self.port = port
        self.initialErrorMessage = errorMessage
        self.resolveEndpoint = resolveEndpoint
        self.onPaired = onPaired
        _errorMessage = State(initialValue: errorMessage)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                VStack(spacing: 4) {
                    Text(title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 4)

                scannerContainer
                    .frame(maxWidth: .infinity)
                    .frame(height: 290)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(.white.opacity(0.16), lineWidth: 1)
                    )

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Toggle("Remember this Mac", isOn: $rememberDevice)
                    .font(.subheadline)
                    .disabled(isVerifying)
                    .padding(.horizontal, 4)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
            .navigationTitle("Scan QR to Pair")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isVerifying)
                }
            }
            .onAppear {
                checkCameraPermission()
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(isVerifying)
    }

    @ViewBuilder
    private var scannerContainer: some View {
        switch cameraState {
        case .checking:
            ZStack {
                Color.black.opacity(0.88)
                ProgressView()
                    .tint(.white)
            }

        case .authorized:
            ZStack {
                QRCodeScannerView(isPaused: isVerifying, generation: scannerGeneration) { scanned in
                    handleScannedString(scanned)
                }

                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(.white.opacity(isVerifying ? 0.35 : 0.85), lineWidth: 2.5)
                    .frame(width: 210, height: 210)
                    .allowsHitTesting(false)

                if isVerifying {
                    Color.black.opacity(0.55)
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text("Pairing with Mac…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                    }
                }
            }

        case .denied:
            VStack(spacing: 12) {
                Image(systemName: "camera.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Camera Access Required")
                    .font(.headline)
                Text("Enable Camera access in Settings so MacPeek can scan the QR code shown by MacPeek Host.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.secondarySystemBackground))

        case .unavailable:
            VStack(spacing: 10) {
                Image(systemName: "qrcode.viewfinder")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Camera Unavailable")
                    .font(.headline)
                Text("This device doesn't have an available camera to scan the pairing QR code.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.secondarySystemBackground))
        }
    }

    private func checkCameraPermission() {
        guard AVCaptureDevice.default(for: .video) != nil else {
            cameraState = .unavailable
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraState = .authorized
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    self.cameraState = granted ? .authorized : .denied
                }
            }
        case .denied, .restricted:
            cameraState = .denied
        @unknown default:
            cameraState = .unavailable
        }
    }

    private func handleScannedString(_ rawValue: String) {
        guard !isVerifying else { return }
        guard let payload = PairingQRPayload.parse(from: rawValue) else {
            let now = Date()
            if now.timeIntervalSince(lastRejectedCodeAt) > 2.0 {
                lastRejectedCodeAt = now
                errorMessage = "That isn't a valid MacPeek pairing QR code."
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
            return
        }

        attemptPairing(with: payload)
    }

    private func attemptPairing(with payload: PairingQRPayload) {
        guard !isVerifying else { return }
        errorMessage = nil
        isVerifying = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)

        let matchedEndpoint = resolveEndpoint?(payload) ?? endpoint
        let targetHost: String?
        if matchedEndpoint != nil {
            targetHost = nil
        } else if let explicitHost = host, !explicitHost.isEmpty {
            targetHost = explicitHost
        } else {
            targetHost = payload.hosts.first
        }

        let deviceName = DeviceModelName.current
        Task {
            do {
                let credential = try await StreamClient.pair(
                    endpoint: matchedEndpoint,
                    host: targetHost,
                    port: payload.port,
                    pin: payload.token,
                    deviceName: deviceName
                )
                isVerifying = false
                onPaired(payload, matchedEndpoint, targetHost, credential, rememberDevice)
            } catch {
                isVerifying = false
                errorMessage = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
                scannerGeneration += 1
            }
        }
    }
}

private struct QRCodeScannerView: UIViewControllerRepresentable {
    let isPaused: Bool
    let generation: Int
    let onCodeScanned: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        controller.onCodeScanned = onCodeScanned
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        uiViewController.onCodeScanned = onCodeScanned
        uiViewController.setPaused(isPaused, generation: generation)
    }
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeScanned: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.macpeek.qr.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isConfigured = false
    private var isPaused = false
    private var lastGeneration = 0
    private var didDeliverInCurrentGeneration = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        sessionQueue.async { [weak self] in
            self?.configureAndStartSession()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured, !self.session.isRunning, !self.isPaused else { return }
            self.session.startRunning()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    func setPaused(_ paused: Bool, generation: Int) {
        if generation != lastGeneration {
            lastGeneration = generation
            didDeliverInCurrentGeneration = false
        }
        isPaused = paused
        sessionQueue.async { [weak self] in
            guard let self, self.isConfigured else { return }
            if paused && self.session.isRunning {
                self.session.stopRunning()
            } else if !paused && !self.session.isRunning && self.viewIfLoaded?.window != nil {
                self.session.startRunning()
            }
        }
    }

    private func configureAndStartSession() {
        guard !isConfigured else { return }
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            return
        }

        session.beginConfiguration()
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        if session.canAddOutput(output) {
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            if output.availableMetadataObjectTypes.contains(.qr) {
                output.metadataObjectTypes = [.qr]
            }
        }
        session.commitConfiguration()
        isConfigured = true

        if !isPaused {
            session.startRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !isPaused, !didDeliverInCurrentGeneration else { return }
        guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue else {
            return
        }
        if PairingQRPayload.parse(from: value) != nil {
            didDeliverInCurrentGeneration = true
        }
        onCodeScanned?(value)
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
    @State private var hasSavedPassword = false
    @State private var macPasswordInput = ""
    @State private var passwordStatusMessage: String?
    @State private var passwordErrorMessage: String?

    init(mode: Mode, onSave: @escaping (SavedMac) -> Void) {
        self.mode = mode
        self.onSave = onSave
        if case .edit(let mac) = mode {
            _name = State(initialValue: mac.name)
            _host = State(initialValue: mac.host)
            _portString = State(initialValue: String(mac.port))
            _hasSavedPassword = State(initialValue: KeychainStore.hasMacPassword(for: mac.id))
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

                if case .edit(let mac) = mode {
                    Section {
                        if hasSavedPassword {
                            Label("Saved with Face ID", systemImage: "faceid")
                                .font(.subheadline)
                                .foregroundStyle(.green)
                        }

                        SecureField(
                            hasSavedPassword ? "New Mac login password" : "Mac login password",
                            text: $macPasswordInput
                        )
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                        Button {
                            savePassword(for: mac.id)
                        } label: {
                            Label(
                                hasSavedPassword ? "Update Password" : "Save with Face ID",
                                systemImage: "faceid"
                            )
                        }
                        .disabled(macPasswordInput.isEmpty)

                        if hasSavedPassword {
                            Button("Remove Saved Password", role: .destructive) {
                                removePassword(for: mac.id)
                            }
                        }

                        if let passwordStatusMessage {
                            Text(passwordStatusMessage)
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                        if let passwordErrorMessage {
                            Text(passwordErrorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    } header: {
                        Text("Face ID Unlock")
                    } footer: {
                        Text("Stored only on this iPhone, locked to your current Face ID. Never synced to iCloud.")
                    }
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

    private func savePassword(for macID: UUID) {
        passwordStatusMessage = nil
        passwordErrorMessage = nil
        do {
            try KeychainStore.saveMacPassword(macPasswordInput, for: macID)
            macPasswordInput = ""
            hasSavedPassword = true
            passwordStatusMessage = "Saved."
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            passwordErrorMessage = error.localizedDescription
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }

    private func removePassword(for macID: UUID) {
        passwordStatusMessage = nil
        passwordErrorMessage = nil
        do {
            try KeychainStore.deleteMacPassword(for: macID)
            macPasswordInput = ""
            hasSavedPassword = false
            passwordStatusMessage = "Removed."
        } catch {
            passwordErrorMessage = error.localizedDescription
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
