import SwiftUI

struct WakePanel: View {
    let owner: UUID

    var body: some View {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            WakeControls(owner: owner)
        } else {
            Text("Muffly alarms require iOS 26. Use Clock on this iPhone.")
        }
        #else
        Text("This build doesn’t support AlarmKit. Use Clock on this iPhone.")
        #endif
    }
}

#if canImport(AlarmKit)
import AlarmKit
import HomeKit

@available(iOS 26.0, *)
private struct WakeControls: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var clock: WakeClock

    init(owner: UUID) {
        _clock = StateObject(wrappedValue: WakeClock(owner: owner))
    }

    private var cancelLabel: String {
        if clock.receipt.scenes.isEmpty { return "Cancel alarm" }
        return clock.ringingAt == nil ? "Remove sunrise" : "Cancel alarm and sunrise"
    }

    var body: some View {
        Group {
            Section("On this iPhone") {
                if let date = clock.ringingAt {
                    Label(date.formatted(date: .abbreviated, time: .shortened), systemImage: "alarm.fill")
                        .font(.title3.bold())
                } else {
                    Text("No scheduled alarm")
                }
                if !clock.receipt.scenes.isEmpty {
                    if clock.receipt.ready, clock.ringingAt != nil, let saved = clock.receipt.plan {
                        timeline(saved)
                    } else {
                        Text("Sunrise needs cleanup. Cancel here or check Muffly automations in Home.")
                            .foregroundStyle(.orange)
                    }
                }
                if clock.cleanupFailed && clock.ringingAt != nil {
                    Button("Cancel alarm only · Lights may still run", role: .destructive) { clock.cancelSoundOnly() }
                }
                if clock.ringingAt != nil || !clock.receipt.scenes.isEmpty {
                    Button(cancelLabel, role: .destructive) {
                        Task { await clock.apply(cancel: true) }
                    }
                }
            }
            .onChange(of: phase, initial: true) { if phase == .active { clock.refresh() } }
            .task {
                for await _ in AlarmManager.shared.alarmUpdates {
                    if Task.isCancelled { break }
                    clock.refresh()
                }
            }
            Section("One-time alarm") {
                DatePicker("Wake up", selection: $clock.draft.time, displayedComponents: [.date, .hourAndMinute])
                Toggle("Sunrise lights", isOn: $clock.draft.sunrise)
                    .onChange(of: clock.draft.sunrise) {
                        if clock.draft.sunrise { clock.loadHomes() }
                    }
            }
            if clock.draft.sunrise { lights }
            Section {
                if let message = clock.message { Text(message).font(.callout) }
                let problem = clock.draft.problem(at: .now)
                if let problem { Text(problem).foregroundStyle(.secondary) }
                if clock.busy {
                    ProgressView("Updating…")
                } else {
                    Button(clock.ringingAt == nil ? "Set alarm" : "Update alarm") {
                        Task { await clock.apply(cancel: false) }
                    }
                    .disabled(problem != nil)
                }
            } footer: {
                Text("Uses the selected date and local time. Edit or cancel in Muffly to keep lights in sync.")
            }
        }
        .disabled(clock.busy)
    }

    @ViewBuilder private var lights: some View {
        Section {
            if let message = clock.homeMessage { Text(message) }
            if !clock.homes.isEmpty {
                Picker("Home", selection: Binding(get: { clock.draft.home }, set: { id in
                    clock.draft.home = id
                    clock.draft.lights.removeAll()
                })) {
                    ForEach(clock.homes, id: \.uniqueIdentifier) { home in
                        Text(home.name).tag(Optional(home.uniqueIdentifier))
                    }
                }
                if clock.selectedHome?.homeHubState != .connected { Text("Connect a home hub to schedule lights.") }
                if clock.bulbs.isEmpty { Text("No dimmable lights found.") }
                ForEach(clock.bulbs, id: \.uniqueIdentifier) { bulb in
                    let id = bulb.uniqueIdentifier
                    Toggle(isOn: Binding(get: { clock.draft.lights.contains(id) }, set: { enabled in
                        if enabled { clock.draft.lights.insert(id) } else { clock.draft.lights.remove(id) }
                    })) {
                        Text([bulb.accessory?.room?.name, bulb.name].compactMap { $0 }.joined(separator: " · "))
                    }
                }
                if !clock.draft.lights.isSubset(of: Set(clock.bulbs.map(\.uniqueIdentifier))) {
                    Button("Clear missing lights") {
                        let available = clock.bulbs.map(\.uniqueIdentifier)
                        clock.draft.lights.formIntersection(available)
                    }
                }
            }
        } header: {
            Text("Lights")
        } footer: {
            Text("Adds three one-time automations and scenes to the shared Home. Warm white where supported.")
        }
        Section("Before wake-up") {
            Stepper("Dim · \(clock.draft.dim) min", value: $clock.draft.dim, in: 2...120)
            Stepper("Medium · \(clock.draft.medium) min", value: $clock.draft.medium, in: 1...119)
            timeline(clock.draft)
        }
    }

    private func timeline(_ plan: WakePlan) -> some View {
        HStack {
            ForEach(plan.steps, id: \.brightness) { step in
                VStack {
                    Text(step.date, style: .time).monospacedDigit()
                    Text("\(step.brightness)%").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
            }
        }.font(.subheadline)
    }
}
#endif
