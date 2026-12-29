import SwiftUI

struct LightingActivity: View {
    let state: LightingState
    let store: LightingStore

    private var lights: [LightingState.Light] { state.lights ?? [] }

    var body: some View {
        if let recovery = state.recovery {
            VStack(alignment: .leading, spacing: 6) {
                Label("Check the Mini", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(recovery.message)
                Text("The write may have taken effect. Sending is disabled.").foregroundStyle(.secondary)
            }.font(.subheadline)
        } else if !store.sending, let request = store.uncertain {
            VStack(alignment: .leading, spacing: 8) {
                Label("Receipt missing", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Text(intent(request)).font(.subheadline.weight(.medium))
                Text("Your Mini may have received this command. Check the readings before trying again.")
                    .font(.subheadline)
                if store.synced != nil && store.failure == nil {
                    HStack {
                        Button("Retry same command") { store.retry() }
                            .disabled(request.revision != state.revision || !state.controlEnabled)
                        Spacer()
                        Button("Dismiss") { store.dismissUncertain() }
                    }.buttonStyle(.borderless).disabled(store.busy)
                }
            }
        }
        if state.recovery == nil && store.synced != nil && store.failure == nil && store.uncertain == nil { progress }
    }

    @ViewBuilder private var progress: some View {
        let pending = lights.filter { $0.action?.kind == .set && $0.action?.status == .pending }
        if !pending.isEmpty {
            Text("Requested · " + pending.map { state.name(for: $0.id) }.joined(separator: ", "))
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(lights) { light in
            if let action = light.action, action.fading || action.problem {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(state.name(for: light.id)).bold()
                        Spacer()
                        Text(description(action))
                            .foregroundStyle(action.problem ? Color.orange : .secondary)
                    }
                    if action.fading {
                        ProgressView(value: action.progress).tint(action.kind == .sunrise ? .orange : .indigo)
                    }
                    if action.problem { Text(action.message).foregroundStyle(.orange).font(.caption) }
                }.font(.subheadline)
            }
        }
        let accepted = lights.filter { $0.action?.status == .completed && $0.action?.kind == .set }
        if !accepted.isEmpty {
            Text("Set request accepted · " + accepted.map { state.name(for: $0.id) }.joined(separator: ", "))
                .font(.footnote).foregroundStyle(.secondary)
        }
        ForEach(LightingDirection.allCases, id: \.self) { direction in
            let names = lights.filter { light in
                light.skipped.contains { $0.phase == direction }
            }.map { state.name(for: $0.id) }
            if !names.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Daily \(direction.rawValue) skipped today", systemImage: "calendar.badge.clock")
                        .font(.subheadline.weight(.medium))
                    Text("\(names.joined(separator: ", ")) · Regular schedule tomorrow")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func intent(_ request: LightingRequest) -> String {
        let names = request.roomIds?.map { state.name(for: $0) }.joined(separator: ", ") ?? ""
        if let value = request.brightness {
            let color = request.kelvin.map { " · \($0) K" } ?? ""
            return "\(value)%\(color) · \(names)"
        }
        if let phase = request.phase, let minutes = request.durationMin {
            return "\(phase.rawValue.capitalized) · \(minutes) min · \(names)"
        }
        return "Stop fade · " + names
    }

    private func description(_ action: LightingState.Light.Action) -> String {
        switch action.status {
        case .pending: "Requested"
        case .running: "\(action.kind.rawValue.capitalized) · \(Int(action.progress * 100))%"
        case .retrying: "Retrying"
        case .failed: "Incomplete"
        case .completed: "Accepted"
        case .cancelled: "Stopped"
        }
    }
}
