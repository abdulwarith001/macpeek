import AppKit
import CoreImage.CIFilterBuiltins
import Darwin
import ServiceManagement
import SwiftUI

@MainActor
final class MacPeekHostAppDelegate: NSObject, NSApplicationDelegate {
    let server = HostServer()
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.server.stop()
                    NSApplication.shared.terminate(nil)
                }
            }
            source.resume()
            signalSources.append(source)
        }
        // Start listening immediately on launch / update / login instead of waiting for popover open.
        if !server.isListening {
            server.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        server.stop()
    }
}

@main
struct MacPeekHostApp: App {
    @NSApplicationDelegateAdaptor(MacPeekHostAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            HostMenuView(server: appDelegate.server)
        } label: {
            Image(systemName: appDelegate.server.connectedClientName != nil ? "iphone.and.arrow.right.inward" : "macbook.and.iphone")
        }
        .menuBarExtraStyle(.window)
    }
}

private struct HostMenuView: View {
    @Bindable var server: HostServer
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginItemNote: String?

    var body: some View {
        Group {
            if server.isPairingEnabled {
                pairDeviceView
            } else {
                homeView
            }
        }
        .frame(width: 310)
        .onAppear {
            server.refreshPermissions()
            refreshLaunchAtLoginStatus()
            if !server.isListening {
                server.start()
            }
        }
        .onDisappear {
            if server.isPairingEnabled {
                server.endPairingSession()
            }
        }
    }

    private var pairDeviceView: some View {
        VStack(spacing: 0) {
            PopoverSubHeader(title: "Pair Device") {
                withAnimation(.snappy(duration: 0.16)) {
                    server.endPairingSession()
                }
            }
            Divider().opacity(0.6)

            VStack(spacing: 14) {
                PairingQRCodeView(payload: server.pairingQRURL)

                VStack(spacing: 4) {
                    Text("Scan from MacPeek on your iPhone.")
                        .font(.subheadline.weight(.medium))
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = max(0, Int(server.pairingPINExpiresAt.timeIntervalSince(context.date)))
                        let mins = remaining / 60
                        let secs = remaining % 60
                        Text(String(format: "Refreshes in %d:%02d", mins, secs))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    server.rotatePIN(resetLockout: true)
                } label: {
                    Label("New QR", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(.primary.opacity(0.06), in: Capsule())
                        .overlay(Capsule().stroke(.primary.opacity(0.09), lineWidth: 0.75))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
        }
    }

    private var homeView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 9, height: 9)
                VStack(alignment: .leading, spacing: 2) {
                    Text("MacPeek Host")
                        .font(.headline)
                    Text(server.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let res = server.streamResolution {
                    Text(res)
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.green.opacity(0.18), in: Capsule())
                }
            }

            Divider()

            Button {
                withAnimation(.snappy(duration: 0.16)) {
                    server.beginPairingSession(resetLockout: true)
                }
            } label: {
                Label("Pair New Device", systemImage: "qrcode")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.regular)

            if !server.pairedDevices.isEmpty {
                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Paired Devices")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    ForEach(server.pairedDevices) { device in
                        HStack(spacing: 8) {
                            Image(systemName: server.connectedDeviceID == device.id ? "iphone.radiowaves.left.and.right" : "iphone")
                                .foregroundStyle(server.connectedDeviceID == device.id ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(device.name)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text(device.pairedAt, style: .date)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Button("Revoke", role: .destructive) {
                                server.revokeDevice(device)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Permissions")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                permissionRow(
                    title: "Screen Recording",
                    granted: server.hasScreenRecording,
                    action: {
                        InputInjector.promptScreenRecordingPermission()
                        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    }
                )

                permissionRow(
                    title: "Accessibility (Mouse & Keys)",
                    granted: server.hasAccessibility,
                    action: {
                        InputInjector.promptAccessibilityPermission()
                        openSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    }
                )
            }

            if let error = server.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Keep Mac Awake", isOn: Binding(
                    get: { server.keepMacAwake },
                    set: { enabled in server.setKeepMacAwake(enabled) }
                ))
                .font(.subheadline)

                Text("Prevents idle sleep while waiting for your iPhone (lid open on charger).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Allow Remote Terminal", isOn: Binding(
                    get: { server.allowRemoteTerminal },
                    set: { enabled in server.setAllowRemoteTerminal(enabled) }
                ))
                .font(.subheadline)

                if server.isTerminalSessionActive {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(.orange)
                            .frame(width: 7, height: 7)
                        Text("Terminal session active")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                }

                Toggle("Launch at Login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { enabled in setLaunchAtLogin(enabled) }
                ))
                .font(.subheadline)

                if let loginItemNote {
                    Text(loginItemNote)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            HStack {
                Button("Refresh Status") {
                    server.refreshPermissions()
                    refreshLaunchAtLoginStatus()
                    if !server.isListening {
                        server.start()
                    }
                }
                Spacer()
                Button("Quit") {
                    server.stop()
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(16)
    }

    private func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = (status == .enabled)
        if status == .requiresApproval {
            loginItemNote = "Approve MacPeek Host in System Settings → General → Login Items."
        } else {
            loginItemNote = nil
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLoginStatus()
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            loginItemNote = "Could not update Launch at Login: \(error.localizedDescription)"
        }
    }

    private var statusColor: Color {
        if server.isLockedOut { return .red }
        if server.connectedClientName != nil { return .green }
        if server.isListening { return .blue }
        return .orange
    }

    private func permissionRow(title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(title)
                .font(.subheadline)
            Spacer()
            if !granted {
                Button("Enable", action: action)
                    .controlSize(.small)
            }
        }
    }

    private func openSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct PopoverSubHeader: View {
    let title: String
    let onBack: () -> Void

    var body: some View {
        HStack {
            Button(action: onBack) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                    Text("Back")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)

            Spacer()

            Text(title)
                .font(.subheadline.weight(.semibold))

            Spacer()

            Color.clear
                .frame(width: 48, height: 1)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }
}

private struct PairingQRCodeView: View {
    let payload: String
    private static let context = CIContext()

    var body: some View {
        Group {
            if let image = Self.makeQRCodeImage(from: payload) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 176, height: 176)
            } else {
                Text("Unable to generate QR code")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 176, height: 176)
            }
        }
        .padding(10)
        .background(.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.black.opacity(0.08), lineWidth: 1)
        )
        .accessibilityLabel("MacPeek pairing QR code")
    }

    private static func makeQRCodeImage(from string: String) -> NSImage? {
        guard !string.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}
