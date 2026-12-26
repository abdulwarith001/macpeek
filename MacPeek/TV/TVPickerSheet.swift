import Network
import SwiftUI

struct TVPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var savedStore = SavedTVStore()
    @State private var discovery = TVDiscovery()

    @State private var activeTarget: TVSessionTarget?
    @State private var showingAddManual = false
    @State private var editingTV: SavedTV?

    private var unpairedDiscovered: [DiscoveredTV] {
        discovery.discovered.filter { item in
            matchedSavedTV(for: item) == nil
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !savedStore.tvs.isEmpty {
                    Section("Saved TVs") {
                        ForEach(savedStore.tvs) { tv in
                            Button {
                                connect(to: tv)
                            } label: {
                                savedTVRow(tv)
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    savedStore.delete(tv)
                                } label: {
                                    Label("Remove", systemImage: "trash")
                                }
                                Button {
                                    editingTV = tv
                                } label: {
                                    Label("Edit", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                        }
                    }
                }

                Section {
                    if case .failed(let message) = discovery.state {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(message, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                            Button("Retry Scan") {
                                discovery.start(userInitiated: true)
                            }
                            .font(.footnote.weight(.medium))
                        }
                        .padding(.vertical, 4)
                    } else if unpairedDiscovered.isEmpty {
                        HStack(spacing: 10) {
                            if discovery.state == .searching {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Looking for EShare TVs on Wi-Fi…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            } else {
                                Image(systemName: "tv")
                                    .foregroundStyle(.secondary)
                                Text(savedStore.tvs.isEmpty
                                     ? "No TVs found yet. Make sure your TV is on the same Wi-Fi, or add it by IP."
                                     : "No other nearby TVs found.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        ForEach(unpairedDiscovered) { tv in
                            Button {
                                connect(to: tv)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "tv.fill")
                                        .font(.title3)
                                        .foregroundStyle(.blue)
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(tv.name)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text("Available on local Wi-Fi · Tap to control")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    HStack {
                        Text("Nearby TVs")
                        Spacer()
                        if discovery.state == .searching {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                } footer: {
                    Text("Controls EShare-compatible TVs directly over Wi-Fi — no screen mirroring and no extra TV app required.")
                }

                Section {
                    Button {
                        showingAddManual = true
                    } label: {
                        Label("Add TV by IP Address", systemImage: "plus.circle")
                    }
                }
            }
            .navigationTitle("TV Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        discovery.start(userInitiated: true)
                    } label: {
                        if discovery.isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(discovery.isRefreshing)
                    .accessibilityLabel("Rescan Wi-Fi for TVs")
                }
            }
            .onAppear {
                discovery.start()
            }
            .onDisappear {
                discovery.stop()
            }
            .sheet(isPresented: $showingAddManual) {
                ManualTVEditorSheet(mode: .add) { tv in
                    savedStore.upsert(tv)
                    showingAddManual = false
                    connect(to: tv)
                }
            }
            .sheet(item: $editingTV) { tv in
                ManualTVEditorSheet(mode: .edit(tv)) { updated in
                    savedStore.upsert(updated)
                    editingTV = nil
                }
            }
            .fullScreenCover(item: $activeTarget) { target in
                TVRemoteView(target: target, savedStore: savedStore)
            }
        }
    }

    private func savedTVRow(_ tv: SavedTV) -> some View {
        let onlineMatch = discovery.matches(serviceName: tv.bonjourServiceName, savedName: tv.name)
        return HStack(spacing: 12) {
            Image(systemName: onlineMatch != nil ? "tv.fill" : "tv")
                .font(.title3)
                .foregroundStyle(onlineMatch != nil ? .green : .secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(tv.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                HStack(spacing: 6) {
                    Text(onlineMatch != nil ? "Online" : tv.host)
                        .foregroundStyle(onlineMatch != nil ? Color.green : Color.secondary)
                    if let last = tv.lastConnected {
                        Text("· \(last, style: .relative)")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }
            Spacer()
            Text("Open")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.blue)
        }
        .padding(.vertical, 2)
    }

    private func matchedSavedTV(for discovered: DiscoveredTV) -> SavedTV? {
        savedStore.tvs.first { saved in
            if let bonjour = saved.bonjourServiceName {
                return bonjour.precomposedStringWithCanonicalMapping == discovered.normalizedName
            }
            return saved.name.precomposedStringWithCanonicalMapping == discovered.normalizedName
        }
    }

    private func connect(to discovered: DiscoveredTV) {
        let existing = matchedSavedTV(for: discovered)
        activeTarget = TVSessionTarget(
            displayName: existing?.name ?? discovered.name,
            savedTVID: existing?.id,
            endpoint: discovered.endpoint,
            host: existing?.host,
            controlPort: existing?.controlPort ?? EShareConstants.controlPort,
            bonjourServiceName: discovered.name
        )
    }

    private func connect(to saved: SavedTV) {
        let onlineMatch = discovery.matches(serviceName: saved.bonjourServiceName, savedName: saved.name)
        activeTarget = TVSessionTarget(
            displayName: saved.name,
            savedTVID: saved.id,
            endpoint: onlineMatch?.endpoint,
            host: saved.host.isEmpty ? nil : saved.host,
            controlPort: saved.controlPort,
            bonjourServiceName: saved.bonjourServiceName ?? onlineMatch?.name
        )
    }
}

private struct ManualTVEditorSheet: View {
    enum Mode {
        case add
        case edit(SavedTV)
    }

    let mode: Mode
    let onSave: (SavedTV) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""
    @State private var portText = String(EShareConstants.controlPort)

    private var canSave: Bool {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, let port = UInt16(portText), port > 0 else { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("TV Details") {
                    TextField("Name (e.g. Living Room TV)", text: $name)
                    TextField("IP Address (e.g. 192.168.1.50)", text: $host)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Control Port", text: $portText)
                        .keyboardType(.numberPad)
                }
                Section {
                    Text("EShare control port defaults to 8121.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(isEditing ? "Edit TV" : "Add TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let port = UInt16(portText) ?? EShareConstants.controlPort
                        switch mode {
                        case .add:
                            onSave(SavedTV(
                                name: trimmedName.isEmpty ? trimmedHost : trimmedName,
                                host: trimmedHost,
                                controlPort: port
                            ))
                        case .edit(var existing):
                            existing.name = trimmedName.isEmpty ? trimmedHost : trimmedName
                            existing.host = trimmedHost
                            existing.controlPort = port
                            onSave(existing)
                        }
                    }
                    .disabled(!canSave)
                }
            }
            .onAppear {
                if case .edit(let tv) = mode {
                    name = tv.name
                    host = tv.host
                    portText = String(tv.controlPort)
                }
            }
        }
    }

    private var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }
}
