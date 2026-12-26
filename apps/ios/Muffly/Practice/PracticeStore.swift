import Foundation
import Observation

@MainActor @Observable
final class PracticeStore {
    let api: AccountAPI
    private let file: URL
    private(set) var state = PracticeState()
    private(set) var busy = false
    private(set) var sending = false
    private(set) var empty = false
    private var unreadable = false
    var message: String?
    var ready: Bool { !busy && !sending && state.pending.isEmpty && state.feedback.isEmpty && message == nil }

    init(api: AccountAPI) {
        self.api = api
        file = URL.applicationSupportDirectory.appending(path: "Practice/" + api.id + ".json")
        if FileManager.default.fileExists(atPath: file.path) {
            do { state = try JSONDecoder().decode(PracticeState.self, from: Data(contentsOf: file)) }
            catch {
                unreadable = true
                message = "Couldn’t read this device’s answers. Reopen the app to retry."
            }
        }
    }

    // Commit the answer and advance the face in the same atomic write.
    private func save(_ next: PracticeState) throws {
        guard api.active, !unreadable else { throw CancellationError() }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        state = next
    }

    @discardableResult
    func update(_ change: (inout PracticeState) -> Void) -> Bool {
        var next = state
        change(&next)
        do { try save(next); return true }
        catch { message = "Couldn’t save changes. Check device storage and retry."; return false }
    }

    func grade(_ id: String, _ value: String) {
        guard !busy, state.current?.id == id, update({ _ = $0.answer(id, value) }) else { return }
        Task { await sync() }
    }

    func feedback(_ card: String, comment: String?) -> Bool {
        guard update({ $0.feedback.append(.init(id: UUID().uuidString.lowercased(), card: card,
                                               kind: comment == nil ? "humanify" : "comment", note: comment ?? "")) })
        else { return false }
        Task { await sync() }
        return true
    }

    func open(_ selected: String? = nil, new: Bool = false) async {
        guard !unreadable, !busy, !sending else { return }
        if !state.pending.isEmpty || !state.feedback.isEmpty {
            await sync()
            guard ready else { return }
        }
        busy = true
        defer { busy = false }
        empty = false
        message = nil
        do {
            let saved = state.round?.finished == false ? state.round?.id : nil
            var id = selected ?? (new ? nil : saved)
            if id == nil {
                let data = try await api.rpc("recall_start_study_set", [
                    "p_owner": api.id, "p_id": UUID().uuidString.lowercased(), "p_guided": true, "p_size": 15
                ])
                id = try JSONDecoder().decode(String?.self, from: data)
            }
            guard let id else { empty = true; return }
            try await load(id)
        } catch { message = "Couldn’t open the set. Saved cards are available offline." }
    }

    private func load(_ id: String, operation: String = "next", event: String? = nil) async throws {
        var args: [String: Any] = ["p_owner": api.id, "p_id": id, "p_operation": operation]
        if let event { args["p_event"] = event }
        let data = try await api.rpc("recall_learning_round", args)
        let round = try PracticeRound.read(data, id: id)
        // A grade may have landed locally while the server was responding.
        guard state.pending.isEmpty else { return }
        var next = state
        next.round = round
        if next.current?.id != next.revealed { next.revealed = nil }
        try save(next)
    }

    func skipToday() async -> Bool {
        guard !busy else { return false }
        do {
            try await api.rpc("daily_practice_skip", ["p_owner": api.id, "p_day": DailyHomeData.pacificDay()])
            return api.active
        } catch { message = "Couldn’t save the skip. Try when connected."; return false }
    }

    func choose(_ operation: String, event: String? = nil) async {
        guard ready, let id = state.round?.id else { return }
        busy = true
        defer { busy = false }
        do {
            if operation == "release" {
                let data = try await api.rpc("recall_release_study_set", ["p_owner": api.id, "p_id": id])
                guard try JSONDecoder().decode(String.self, from: data) == id else { throw URLError(.badServerResponse) }
                try save(PracticeState())
                empty = true
            } else { try await load(id, operation: operation, event: event) }
        } catch { message = "Couldn’t confirm this change. Refresh to check the set." }
    }

    private func send(_ answer: PracticeAnswer) async throws {
        let data: Data
        if answer.graded {
            data = try await api.request("functions/v1/recall-grade", body: JSONSerialization.data(withJSONObject: answer.fields))
        } else {
            let fields = Dictionary(uniqueKeysWithValues: answer.fields.map { ("p_" + $0.key, $0.value) })
            data = try await api.rpc(answer.item.paired_action ? "recall_check_in" : "recall_record_action", fields)
        }
        guard try answer.verified(data) else { throw URLError(.badServerResponse) }
    }

    func sync() async {
        guard !busy, !sending, !unreadable, api.active else { return }
        sending = true
        defer { sending = false }
        do {
            repeat {
                while let answer = state.pending.first {
                    try await send(answer)
                    var next = state
                    next.pending.removeFirst()
                    try save(next)
                }
                while let feedback = state.feedback.first {
                    let data = try await api.rpc("recall_feedback", ["p_owner": api.id, "p_card": feedback.card,
                        "p_id": feedback.id, "p_kind": feedback.kind, "p_note": feedback.note])
                    guard try JSONDecoder().decode(String.self, from: data) == feedback.id else { throw URLError(.badServerResponse) }
                    var next = state
                    next.feedback.removeFirst()
                    try save(next)
                }
                if let round = state.round, let id = round.id, !round.finished && state.pending.isEmpty {
                    if !round.memory && state.current == nil {
                        try await api.rpc("recall_finish_round", ["p_owner": api.id, "p_round_id": id])
                    }
                    try await load(id)
                }
            } while !state.pending.isEmpty || !state.feedback.isEmpty
            message = nil
        } catch let failure as AccountAPI.HTTPError where [400,403,404,409,422].contains(failure.status) {
            message = "A saved response conflicts with the server. Kept on this iPhone for reconciliation."
        } catch {
            message = "Offline. Saved changes will retry automatically."
        }
    }

    func preview(_ item: PracticeItem) async -> [String: Double]? {
        struct Preview: Decodable { let minutes: [String: Double]; let card_id: String; let revision: Int }
        guard !item.action else { return nil }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["preview": true, "card_id": item.card_id, "revision": item.revision])
            let data = try await api.request("functions/v1/recall-grade", body: body)
            let result = try JSONDecoder().decode(Preview.self, from: data)
            return result.card_id == item.card_id && result.revision == item.revision ? result.minutes : nil
        } catch { return nil }
    }
}
