import SwiftUI

// The link-only screen is private to the caller. Its HTML is never rendered here.
struct PilotSource: Decodable {
    static let screenID = "prototype-camera-brief"

    struct Prompt: Decodable {
        let sentAt: String
        let text: String
    }
    struct State: Decodable {
        let owner: UUID
        let decision: String
        let revision: String
        let prompts: [Prompt]
    }
    let id: String
    let state: State

    static func read(_ data: Data, for owner: UUID) throws -> [Prompt] {
        if data.isEmpty { return [] }
        guard let screen = try JSONDecoder().decode(Self?.self, from: data),
            screen.id == screenID, screen.state.owner == owner,
            screen.state.decision == PilotReply.decision, screen.state.revision == PilotReply.revision
        else { return [] }
        return screen.state.prompts.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    @MainActor static func fetch(_ api: AccountAPI) async throws -> [Prompt] {
        let data = try await api.rpc("muffly_screen", ["p_owner": api.id, "p_id": screenID])
        guard api.active else { throw CancellationError() }
        return try read(data, for: api.owner)
    }
}

struct OriginalPrompts: View {
    let api: AccountAPI?
    @State private var expanded = false
    @State private var results: [PilotSource.Prompt]?
    @State private var failed = false
    @State private var attempt = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded.toggle()
                if !expanded { clear() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right").font(.caption.bold())
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text("Original prompts")
                }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
            }
            .accessibilityIdentifier("original-prompts")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                VStack(alignment: .leading, spacing: 12) {
                    if let api, api.active {
                        if let results {
                            if results.isEmpty {
                                Text("No original prompts are linked to this account.")
                            }
                            ForEach(results.indices, id: \.self) { index in
                                let prompt = results[index]
                                if index > 0 { Divider() }
                                HStack {
                                    Text("Prompt \(index + 1)").bold()
                                    if let date = try? Date(prompt.sentAt, strategy: .iso8601) {
                                        Text(date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(
                                            .secondary)
                                    }
                                }.font(.caption)
                                Text(verbatim: prompt.text).textSelection(.enabled).privacySensitive()
                            }
                        } else if failed {
                            Text("Couldn’t load your original prompts.")
                            Button("Try again") {
                                failed = false
                                attempt += 1
                            }
                        } else {
                            ProgressView("Loading prompts…")
                        }
                    } else {
                        Text("Sign in to see any original prompts linked to your account.")
                    }
                }
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(Color.coastAccent).frame(width: 2) }
                .task(id: attempt) {
                    guard let api, api.active else { return }
                    do {
                        let prompts = try await PilotSource.fetch(api)
                        guard api.active, !Task.isCancelled else { return }
                        results = prompts
                    } catch {
                        if !Task.isCancelled { failed = true }
                    }
                }
            }
        }
        .onChange(of: phase) {
            if phase != .active {
                expanded = false
                clear()
            }
        }
    }

    private func clear() {
        results = nil
        failed = false
    }
}
