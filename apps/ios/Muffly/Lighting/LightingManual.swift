import SwiftUI

// Switching tabs keeps unsent values separate from the daily room selection.
struct LightingControls {
    var room = ""
    var level: Int?
    var kelvin: Int?
    var minutes = 30
    var details = false

    mutating func select(_ id: String) {
        room = id
        level = nil
        kelvin = nil
    }
}

struct LightingManual: View {
    let store: LightingStore
    let state: LightingState
    @Binding var controls: LightingControls

    private var lights: [LightingState.Light] {
        (state.lights ?? []).filter { controls.room.isEmpty || $0.id == controls.room }
    }
    private var ids: [String] { lights.map(\.id) }
    private var measured: Int? {
        guard let first = lights.first?.brightness, lights.allSatisfy({ $0.current && $0.brightness == first }) else { return nil }
        return first
    }
    private var target: Int { controls.level ?? measured ?? 50 }
    private var adjustable: [LightingState.Light] { lights.filter { $0.temperatureSupported == true } }
    private var replacing: Bool { lights.contains { $0.action?.active == true } }
    private var explanation: String {
        if replacing {
            return lights.contains(where: { !$0.skipped.isEmpty })
                ? "New actions replace the active fade. Stopping it keeps today’s schedule exception."
                : "New actions replace the active fade. Starting a new fade skips today’s matching scheduled start."
        }
        return "A fade starts now and skips today’s matching start on these lights. Tomorrow’s schedule stays the same."
    }
    private var targetName: String { controls.room.isEmpty ? "All lights" : state.name(for: controls.room) }

    var body: some View {
        Section {
            targetPicker
            values
            ForEach(lights) { light in
                if light.observation == .stale || light.observation == .unavailable {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(state.name(for: light.id) + " · " + (light.observationError ?? "No current reading"))
                            .foregroundStyle(.orange)
                        if let time = light.observedAt {
                            Text("Last seen \(Date(timeIntervalSince1970: Double(time)/1000).formatted(date: .abbreviated, time: .shortened)) · \(light.reading)")
                        }
                    }.font(.footnote)
                }
            }
            settings
            fade
        } footer: {
            Text(explanation)
        }
        .onChange(of: state.rooms) {
            if !state.rooms.contains(where: { $0.id == controls.room }) { controls.select("") }
        }
    }

    private var targetPicker: some View {
        HStack {
            Menu {
                Picker("Lights", selection: Binding(get: { controls.room }, set: { controls.select($0) })) {
                    Text("All lights").tag("")
                    ForEach(state.rooms) { Text($0.name).tag($0.id) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: controls.room.isEmpty ? "lightbulb.2.fill" : "lightbulb.fill")
                        .foregroundStyle(.orange)
                    Text(targetName).font(.headline)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .frame(minHeight: 36)
            }
            .accessibilityIdentifier("lights.target")
            Spacer()
            Text(summary).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private var summary: String {
        if store.failure == .unknown || store.failure == .conflict { return "Check state" }
        if store.failure != nil || store.synced == nil { return "Offline" }
        if lights.contains(where: { $0.observation == .stale || $0.observation == .unavailable }) { return "Check readings" }
        if lights.contains(where: { $0.observation == .pending }) { return "Checking…" }
        if lights.contains(where: { !$0.current }) { return "Last known" }
        if let measured { return measured == 0 ? "Off" : "\(measured)% now" }
        let values = lights.compactMap(\.brightness)
        if values.count != lights.count { return "Readings missing" }
        if let low = values.min(), let high = values.max() { return "Mixed · \(low)–\(high)%" }
        return "No readings"
    }

    private var values: some View {
        DisclosureGroup(isExpanded: $controls.details) {
            ForEach(lights) { light in
                HStack {
                    Text(state.name(for: light.id))
                    if light.observation == .pending { ProgressView().controlSize(.small) }
                    Spacer()
                    if let observed = light.observedAt {
                        Text(Date(timeIntervalSince1970: Double(observed) / 1000), style: .time)
                            .foregroundStyle(.secondary)
                    }
                    Text(light.reading).monospacedDigit()
                        .foregroundStyle(light.current ? Color.primary : .secondary)
                }.font(.footnote)
            }
        } label: {
            HStack(spacing: 5) {
                Text("Last readings")
                if let oldest = lights.compactMap(\.observedAt).min() {
                    Text("· \(Date(timeIntervalSince1970: Double(oldest) / 1000), style: .time)")
                        .foregroundStyle(.secondary)
                }
            }.font(.subheadline)
            Spacer()
            if lights.count == 1, lights.first?.current == true, let color = lights.first?.kelvin {
                Text("\(String(color)) K").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private var settings: some View {
        VStack(spacing: 10) {
            HStack {
                Label("Set brightness", systemImage: "sun.max.fill").foregroundStyle(.primary, .orange)
                Spacer()
                Text(target == 0 ? "Off" : "\(target)%").monospacedDigit().bold()
            }
            HStack(spacing: 16) {
                Slider(value: Binding(get: { Double(target) }, set: { controls.level = Int($0.rounded()) }),
                       in: 0...100, step: 1)
                    .tint(.orange)
                    .accessibilityLabel("Brightness")
                    .accessibilityValue("\(target) percent")
                Stepper("Brightness", value: Binding(get: { target }, set: { controls.level = $0 }), in: 0...100)
                    .labelsHidden().accessibilityIdentifier("lights.step")
            }
            HStack {
                if !adjustable.isEmpty && target > 0 {
                    Menu {
                        Picker("Temperature", selection: $controls.kelvin) {
                            Text("Keep color").tag(Int?.none)
                            ForEach(colors, id: \.self) { color in
                                Text("\(String(color)) K").tag(Optional(color))
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "thermometer.medium")
                            Text(controls.kelvin.map { "\(String($0)) K" } ?? "Keep color")
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                        .font(.subheadline)
                        .frame(minHeight: 36)
                    }
                    .accessibilityIdentifier("lights.color")
                } else if target > 0 {
                    Text("Brightness only").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Set now") {
                    store.control(.set(brightness: target, kelvin: controls.kelvin), rooms: ids)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.canControl || lights.isEmpty)
            }
            if controls.kelvin != nil && target > 0 && adjustable.count < lights.count {
                Text("Color applies only to compatible lights.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private var colors: [Int] {
        let lower = max(1500, adjustable.compactMap(\.minKelvin).min() ?? 1500)
        let upper = min(9000, adjustable.compactMap(\.maxKelvin).max() ?? 9000)
        guard lower <= upper else { return [] }
        return Set([lower, upper] + [1800, 2200, 2700, 3000, 3500, 4000, 4500, 5000, 5500, 6000, 6500, 7500]
            .filter { (lower...upper).contains($0) }).sorted()
    }

    private var fade: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Fade over")
                Spacer()
                Menu {
                    Picker("Duration", selection: $controls.minutes) {
                        ForEach([1, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180], id: \.self) {
                            Text("\($0) min").tag($0)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("\(controls.minutes) min").monospacedDigit()
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.frame(minHeight: 36)
                }
                .accessibilityIdentifier("lights.duration")
                Stepper("Fade minutes", value: $controls.minutes, in: 1...180)
                    .labelsHidden().accessibilityIdentifier("lights.minutes")
            }
            HStack {
                ramp(.sunrise, tint: .orange)
                ramp(.sunset, tint: .indigo)
            }
            let fading = lights.filter { $0.action?.fading == true }.map(\.id)
            if !fading.isEmpty {
                Button(fading.count == 1 ? "Stop fade" : "Stop fades") { store.control(.cancel, rooms: fading) }
                    .buttonStyle(.borderless).disabled(!store.canControl)
            }
        }
        .padding(.vertical, 4)
    }

    private func ramp(_ phase: LightingDirection, tint: Color) -> some View {
        Button {
            store.control(.fade(phase, minutes: controls.minutes), rooms: ids)
        } label: {
            Label(phase == .sunrise ? "Sunrise now" : "Sunset now", systemImage: phase.rawValue + ".fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonStyle(.bordered)
        .tint(tint)
        .disabled(!store.canControl || lights.isEmpty)
    }
}

extension LightingState.Light {
    var reading: String {
        guard let brightness else { return "Unknown" }
        guard brightness > 0 else { return "Off" }
        return "\(brightness)%" + (kelvin.map { " · \($0) K" } ?? "")
    }
}
