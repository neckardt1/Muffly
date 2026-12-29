import SwiftUI

struct WakePanel: View {
    let owner: UUID?
    let session: WakeSession

    var body: some View {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            WakeControls(clock: session.clock(for: owner))
        } else {
            Text("Muffly alarms require iOS 26. Use Clock on this iPhone.")
        }
        #else
        Text("This build doesn’t support AlarmKit. Use Clock on this iPhone.")
        #endif
    }
}

struct WakeHomeRow: View {
    let action: () -> Void

    var body: some View {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            WakeStatusRow(action: action)
        } else {
            content(nil)
        }
        #else
        content(nil)
        #endif
    }

    fileprivate func content(_ detail: String?) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "alarm.fill").foregroundStyle(.orange).frame(width: 24).accessibilityHidden(true)
                Text("Alarm").foregroundStyle(.primary)
                Spacer()
                if let detail { Text(detail).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#if canImport(AlarmKit)
import AlarmKit
import HomeKit

@available(iOS 26.0, *)
private struct WakeStatusRow: View {
    @Environment(\.scenePhase) private var phase
    @State private var detail: String? = nil
    let action: () -> Void

    var body: some View {
        WakeHomeRow(action: action).content(detail)
            .onChange(of: phase, initial: true) { if phase == .active { refresh() } }
            .task {
                for await _ in AlarmManager.shared.alarmUpdates {
                    if Task.isCancelled { break }
                    refresh()
                }
            }
    }

    private func refresh() {
        guard let alarms = try? WakeSoundAccess.system.list() else { detail = "Not checked"; return }
        if alarms.count > 1 {
            detail = "\(alarms.count) armed"
        } else if let alarm = alarms.first {
            detail = alarm.date.formatted(date: Calendar.current.isDateInToday(alarm.date) ? .omitted : .abbreviated,
                                          time: .shortened)
        } else {
            detail = "None"
        }
    }
}

@available(iOS 26.0, *)
private struct WakeControls: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject var clock: WakeClock

    var body: some View {
        Group {
            Section("On this iPhone") {
                if let alarms = clock.alarms {
                    if alarms.isEmpty {
                        Text("No scheduled Muffly alarm")
                    } else {
                        ForEach(alarms) { alarm in
                            HStack {
                                Button {
                                    clock.select(alarm)
                                } label: {
                                    Label(alarm.date.formatted(date: .abbreviated, time: .shortened),
                                          systemImage: clock.selected == alarm.id ? "checkmark.circle.fill" : "alarm.fill")
                                }
                                .buttonStyle(.borderless)
                                .accessibilityAddTraits(clock.selected == alarm.id ? .isSelected : [])
                                Spacer()
                                Button("Cancel", role: .destructive) {
                                    Task { await clock.cancel(alarm.id) }
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Cancel alarm at " + alarm.date.formatted())
                            }
                        }
                        if alarms.count > 1 || clock.selected == nil {
                            Text("Select an alarm to change its time. Cancel stops that alarm only.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Label("Alarm status unavailable", systemImage: "exclamationmark.circle")
                    Text("Check Alarm access in Settings. Setting an alarm will request access if needed.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if clock.otherSunrise {
                    Text("Another Muffly account has saved sunrise automations. Changing this iPhone’s alarm won’t change those lights. Sign into that account to manage them.")
                        .foregroundStyle(.orange)
                }
            }
            .onChange(of: phase, initial: true) { if phase == .active { clock.refresh() } }
            .task {
                for await _ in AlarmManager.shared.alarmUpdates {
                    if Task.isCancelled { break }
                    clock.refresh()
                }
            }
            if !clock.receipt.scenes.isEmpty {
                Section("Sunrise for this account") {
                    if clock.sunriseArmed, let saved = clock.receipt.plan {
                        timeline(saved)
                    } else {
                        Text("Sunrise may no longer match the alarm. Remaining lights may still run.")
                            .foregroundStyle(.orange)
                    }
                    Button("Remove sunrise only", role: .destructive) {
                        Task { await clock.clearSunrise() }
                    }
                }
            }
            Section {
                wakeTimePicker
                if clock.owner != nil {
                    Toggle("Sunrise lights", isOn: $clock.draft.sunrise)
                        .onChange(of: clock.draft.sunrise) {
                            if clock.draft.sunrise { clock.loadHomes() }
                        }
                }
            } header: {
                Text("One-time alarm")
            } footer: {
                if clock.owner == nil { Text("Sign in for sunrise lights. The alarm works on this iPhone without an account.") }
            }
            if clock.draft.sunrise { lights }
            Section {
                if let message = clock.message { Text(message).font(.callout) }
                if clock.busy {
                    ProgressView("Updating…")
                } else {
                    alarmAction
                }
            } footer: {
                if clock.draft.sunrise {
                    Text("If Home is unavailable, you can still set the alarm on this iPhone and retry sunrise later.")
                }
            }
        }
        .disabled(clock.busy)
    }

    private var wakeTimePicker: some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: 8) {
                DatePicker("Wake up", selection: $clock.draft.time, displayedComponents: [.date, .hourAndMinute])
                // Keep the controls below the picker in place when the date is corrected.
                HStack {
                    let minutes = clock.draft.minutesUntilWake(at: context.date)
                    if minutes > 0 {
                        adjustment(earlier: true).disabled(minutes <= 15)
                        VStack(spacing: 2) {
                            Text(clock.draft.time, format: .dateTime.weekday(.wide))
                            let interval = Duration.seconds(minutes * 60)
                            Text("In \(interval, format: .units(allowed: [.days, .hours, .minutes], width: .abbreviated))")
                                .monospacedDigit().foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        adjustment(earlier: false)
                    } else {
                        Text("Choose a future time").foregroundStyle(.red)
                        if let tomorrow = clock.draft.timeTomorrow(after: context.date) {
                            Spacer()
                            let onHour = Calendar.current.component(.minute, from: tomorrow) == 0
                            let format: Date.FormatStyle = onHour ? .dateTime.hour() : .dateTime.hour().minute()
                            Button("Tomorrow at \(tomorrow, format: format)") {
                                clock.draft.time = tomorrow
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .font(.subheadline)
                .frame(minHeight: 44)
            }
        }
    }

    private func adjustment(earlier: Bool) -> some View {
        Button {
            clock.draft.time.addTimeInterval(earlier ? -15 * 60 : 15 * 60)
        } label: {
            Text(earlier ? "−15 min" : "+15 min")
                .frame(minWidth: 72, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(earlier ? "15 minutes earlier" : "15 minutes later")
    }

    private var alarmAction: some View {
        TimelineView(.everyMinute) { context in
            let future = clock.draft.hasFutureMinute(at: context.date)
            VStack(alignment: .leading, spacing: 8) {
                if future, clock.draft.sunrise, let problem = clock.draft.problem(at: context.date) {
                    Text(problem + " The sound alarm can still be set.").foregroundStyle(.secondary)
                }
                Button {
                    Task { await clock.apply() }
                } label: {
                    Text(clock.selected == nil ? "Set alarm" : "Update alarm")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!future || (clock.alarms?.isEmpty == false && clock.selected == nil))
            }
        }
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

extension WakePlan {
    func hasFutureMinute(at now: Date, calendar: Calendar = .current) -> Bool {
        minutesUntilWake(at: now, calendar: calendar) > 0
    }

    func minutesUntilWake(at now: Date, calendar: Calendar = .current) -> Int {
        // Match WakeClock.apply's minute precision and count elapsed time across DST.
        let start = calendar.dateInterval(of: .minute, for: now)?.start ?? now
        let end = calendar.dateInterval(of: .minute, for: time)?.start ?? time
        return Int(end.timeIntervalSince(start) / 60)
    }

    func timeTomorrow(after now: Date, calendar: Calendar = .current) -> Date? {
        guard let tomorrow = calendar.dateInterval(of: .day, for: now)?.end else { return nil }
        return calendar.date(bySettingHour: calendar.component(.hour, from: time),
                             minute: calendar.component(.minute, from: time), second: 0, of: tomorrow)
    }
}
