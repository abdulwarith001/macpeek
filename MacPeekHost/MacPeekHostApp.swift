import AppKit
import ServiceManagement
import SwiftUI

@main
struct MacPeekHostApp: App {
    @State private var server = HostServer()

    var body: some Scene {
        MenuBarExtra {
            HostMenuView(server: server)
        } label: {
            Image(systemName: server.connectedClientName != nil ? "iphone.and.arrow.right.inward" : "macbook.and.iphone")
        }
        .menuBarExtraStyle(.window)
    }
}

private struct HostMenuView: View {
    @Bindable var server: HostServer
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginItemNote: String?

    var body: some View {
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

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("One-Time Pairing PIN")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let remaining = max(0, Int(server.pairingPINExpiresAt.timeIntervalSince(context.date)))
                        let mins = remaining / 60
                        let secs = remaining % 60
                        Text(String(format: "rotates %d:%02d", mins, secs))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }

                HStack {
                    Text(formattedPIN)
                        .font(.system(size: 24, weight: .bold, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(server.pairingPIN, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .help("Copy PIN")

                    Button {
                        server.rotatePIN(resetLockout: true)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Generate new PIN")
                }

                Text("Paired devices reconnect automatically using a 256-bit Keychain key.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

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
        .frame(width: 310)
        .onAppear {
            server.refreshPermissions()
            refreshLaunchAtLoginStatus()
            if !server.isListening {
                server.start()
            }
        }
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

    private var formattedPIN: String {
        let pin = server.pairingPIN
        guard pin.count == 6 else { return pin }
        let mid = pin.index(pin.startIndex, offsetBy: 3)
        return "\(pin[..<mid]) \(pin[mid...])"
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
