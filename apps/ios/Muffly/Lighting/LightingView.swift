import SwiftUI

struct LightingView: View {
    let owner: UUID?
    @Environment(\.scenePhase) private var phase
    @State private var store = LightingStore()
    @State private var forgetting = false
    @State private var discarding = false
    @State private var showDetails = false
    @State private var controls = LightingControls()
    @State private var manual = false

    var body: some View {
        NavigationStack {
            Group {
                if store.needsApprovalReview {
                    approvalReview
                } else if store.miniID == nil {
                    LightingSetup(store: store, owner: owner)
                } else {
                    paired
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Lighting")
            .toolbar {
                if store.confirmed != nil && !manual && store.changed && !store.paused {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(store.saving ? "Saving…" : "Save") { store.save() }
                            .disabled(!store.canSave)
                    }
                }
            }
            .alert("Forget this Mini?", isPresented: $forgetting) {
                Button("Forget Mini", role: .destructive) {
                    showDetails = false
                    manual = false
                    controls = LightingControls()
                    store.forget(owner: owner)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The Mini will keep its schedule. This removes the pairing and creates a new iPhone ID. Remove the old ID on the Mini, too.")
            }
            .alert("Reload schedule?", isPresented: $discarding) {
                Button("Reload", role: .destructive) { store.refresh(discard: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This replaces your edits with the latest schedule from the Mini.")
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            store.open(owner: owner)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(store.watchingAction ? 2 : 8)) }
                catch { return }
                if store.failure == nil { store.refresh() }
            }
        }
        .task(id: store.watchingAction) {
            guard store.watchingAction else { return }
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled && phase == .active && store.failure == nil { store.refresh() }
        }
        .onChange(of: phase) { if phase == .background { store.close() } }
        .onDisappear { store.close() }
    }

    private var paired: some View {
        VStack(spacing: 0) {
            if store.confirmed?.lights != nil {
                Picker("Lighting", selection: $manual) {
                    Text("Schedule").tag(false)
                    Text("Manual").tag(true)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.bottom, 4)
            }
            Form {
                connection
                if let state = store.confirmed {
                    if manual && state.lights != nil {
                        LightingManual(store: store, state: state, controls: $controls)
                            .disabled(store.failure != nil || store.synced == nil || !state.controlEnabled || store.paused)
                    } else {
                        let draft = Binding(get: {
                            store.paused ? state.schedule : (store.draft ?? state.schedule)
                        }, set: {
                            if store.confirmed != nil && !store.paused { store.draft = $0 }
                        })
                        editor(state, draft)
                            .disabled(store.paused || store.saving || store.failure != nil || store.synced == nil)
                        pairingDetails
                    }
                } else {
                    pairingDetails
                }
            }
            .id(manual)
            .listSectionSpacing(.compact)
            .contentMargins(.top, 10, for: .scrollContent)
        }
        .onChange(of: store.confirmed?.lights != nil) {
            if store.confirmed?.lights == nil {
                manual = false
                controls = LightingControls()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fingerprint(_ id: String) -> some View {
        let groups = stride(from: 0, to: id.count, by: 8).map { String(id.dropFirst($0).prefix(8)) }
        return Text(groups.joined(separator: " "))
            .font(.system(.footnote, design: .monospaced))
            .foregroundStyle(.secondary)
            .accessibilityLabel(id)
    }

    private var phone: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("iPhone ID", systemImage: "iphone")
            fingerprint(store.phoneID)
                .accessibilityIdentifier("lighting.phoneID")
            Button("Copy iPhone ID", systemImage: "doc.on.doc") {
                UIPasteboard.general.setItems([["public.utf8-plain-text": store.phoneID]],
                                             options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
            }
            .font(.subheadline)
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    private func mini(_ id: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Mini ID", systemImage: "macmini")
            fingerprint(id)
        }
    }

    private var approvalReview: some View {
        Form {
            Section {
                Label("Check approval on your Mini", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(.primary, .orange)
                Text("Your Mini may have authorized this iPhone. No Mini was saved here.")
                Text("Check the approved phones on your Mini. If this ID appears, revoke it before pairing again.")
                phone
            }
            Section {
                if store.failure == .keychain {
                    Text(LightingFailure.keychain.rawValue)
                }
                Button("I’ve checked the Mini") { store.forget(owner: owner) }
            } footer: {
                Text("This creates a new iPhone ID. It won’t remove the old ID from your Mini.")
            }
        }
    }

    private var pairingDetails: some View {
        Section {
            DisclosureGroup("Paired devices", isExpanded: $showDetails) {
                phone
                if let id = store.miniID { mini(id) }
                Toggle("Remote access", isOn: Binding(get: { store.remoteEnabled }, set: {
                    store.setRemoteEnabled($0, owner: owner)
                }))
                .disabled(store.busy)
                Text(LightingPeer.remoteDisclosure)
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Forget Mini", role: .destructive) { forgetting = true }.disabled(store.saving || store.sending)
            }
        } footer: {
            if !store.paused && store.failure != .unknown {
                Text("The Mini runs saved fades daily, even when this iPhone is offline.")
            }
        }
    }

    private var connection: some View {
        Section {
            if let failure = store.failure {
                Label(failure == .conflict ? "Lighting changed" : failure == .unknown ? "Check the Mini" : "Sync failed", systemImage: "exclamationmark.triangle")
                    .font(.headline).foregroundStyle(.orange)
                Text(failure.rawValue).font(.subheadline)
                if store.busy {
                    ProgressView(failure == .conflict ? "Reloading schedule…" : "Reconnecting…")
                } else if failure == .conflict {
                    Button("Reload schedule") { discarding = true }
                } else {
                    Button(failure == .unknown ? "Check latest state" : "Reconnect") { store.refresh() }
                    if !store.remoteEnabled && (failure == .offline || failure == .timeout) {
                        Button("Enable remote access and reconnect") { store.setRemoteEnabled(true, owner: owner) }
                        Text(LightingPeer.remoteDisclosure)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            } else if store.synced == nil {
                ProgressView("Connecting to Mini…")
            }
            if let state = store.confirmed {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Label(state.mode == .fixture ? "Mini · Simulated lights" : "Mac mini", systemImage: "macmini")
                            .font(.headline)
                        if let synced = store.synced {
                            Text("\(store.route ?? "Iroh") · Last sync \(synced, style: .time)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if store.failure == nil && store.synced != nil {
                        if store.busy {
                            ProgressView()
                        } else {
                            Button("Refresh", systemImage: "arrow.clockwise") { store.refresh() }
                                .labelStyle(.iconOnly)
                        }
                    }
                }
                if store.failure != nil || store.synced == nil {
                    Text("Last known state").font(.caption).foregroundStyle(.secondary)
                }
                if !state.controlEnabled && state.recovery == nil {
                    Text("Controls locked on the Mini").foregroundStyle(.orange)
                }
                LightingActivity(state: state, store: store)
                if state.lights == nil && !store.paused && store.failure == nil {
                    Text("Update the Mini to use manual controls.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if !store.watchingAction && !manual && !store.paused && store.failure != .unknown {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.status.message)
                            .foregroundStyle(state.status.phase == .error ? .red : .primary)
                        if let observed = store.lastActivity {
                            Text("\(observed.title) observed \(observed.date, style: .time)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if state.lights == nil && [.sunrise, .sunset].contains(state.status.phase) {
                            ProgressView(value: state.status.progress)
                        }
                    }.font(.subheadline)
                }
            }
        } footer: {
            if !store.paused && store.failure != .unknown {
                if let problem = store.problem {
                    Text(problem).foregroundStyle(.orange)
                } else if store.changed {
                    Text("Unsaved schedule changes").foregroundStyle(.orange)
                }
            }
        }
    }

    @ViewBuilder
    private func editor(_ state: LightingState, _ draft: Binding<LightingSchedule>) -> some View {
        Section("Daily schedule · Lights") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 2), alignment: .leading, spacing: 8) {
                ForEach(state.rooms) { room in
                    let selected = draft.roomIds.wrappedValue.contains(room.id)
                    Button {
                        if selected { draft.roomIds.wrappedValue.removeAll { $0 == room.id } }
                        else { draft.roomIds.wrappedValue.append(room.id) }
                    } label: {
                        Label(room.name, systemImage: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(.primary, selected ? Color.accentColor : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        Section {
            LightingFadeEditor(title: "Sunrise", icon: "sunrise.fill", tint: .orange, fade: draft.sunrise)
            LightingFadeEditor(title: "Sunset", icon: "sunset.fill", tint: .indigo, fade: draft.sunset)
        } header: {
            Text("Daily · \(state.schedule.zone.replacingOccurrences(of: "_", with: " "))")
        } footer: {
            Text("Times mark the start of each fade. Sunrise brightens to daylight. Sunset warms, then turns off. Changes begin at the next start time.")
        }
    }
}

private struct LightingFadeEditor: View {
    let title, icon: String
    let tint: Color
    @Binding var fade: LightingSchedule.Fade
    private enum Field: String, Identifiable {
        case start, duration
        var id: Self { self }
    }
    @State private var editing: Field?

    var body: some View {
        VStack(spacing: 12) {
            Toggle(isOn: $fade.enabled) {
                Label(title, systemImage: icon).font(.headline).foregroundStyle(.primary, tint)
            }
            HStack {
                Text("Start")
                Button { editing = .start } label: {
                    Text(fade.clock, style: .time).environment(\.timeZone, .gmt)
                }
                .accessibilityLabel(title + " start")
                .accessibilityValue(Text(fade.clock, style: .time))
                .environment(\.timeZone, .gmt)
                Spacer()
                Button { editing = .duration } label: {
                    HStack(spacing: 6) {
                        Text("\(fade.durationMin) min")
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }
                }
                .accessibilityLabel(title + " duration")
                .accessibilityValue("\(fade.durationMin) minutes")
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 4)
        .sheet(item: $editing) { field in
            NavigationStack {
                Group {
                    switch field {
                    case .start:
                        DatePicker("Start", selection: $fade.clock, displayedComponents: .hourAndMinute)
                            .labelsHidden()
                            .datePickerStyle(.wheel)
                            .environment(\.timeZone, .gmt)
                    case .duration:
                        Picker("Duration", selection: $fade.durationMin) {
                            ForEach(1...180, id: \.self) { Text("\($0) min").tag($0) }
                        }
                        .pickerStyle(.wheel)
                    }
                }
                .navigationTitle(title + " " + field.rawValue)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { editing = nil }
                    }
                }
            }
            .presentationDetents([.height(320)])
        }
    }
}
