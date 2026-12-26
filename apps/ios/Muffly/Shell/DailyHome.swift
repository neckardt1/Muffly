import SwiftUI

struct DailyHomeData: Codable {
    struct Action: Codable, Identifiable {
        let id, kind, target, title, status: String
        let context: String?
        let answered, total, version: Int?
    }
    struct TaskRef: Codable, Identifiable {
        let id: UUID
        let title: String
        let deadline_date: String?
        let version: Int
    }
    struct Practice: Codable {
        let status: String
        let round_id: String?
        let answered, total: Int?
    }
    let day, state: String
    let updated_at: String?
    let actions: [Action]
    let urgent_tasks, fallback_tasks: [TaskRef]
    let practice: Practice

    static func pacificDay(at instant: Date = .now) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "America/Los_Angeles")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: instant)
    }
}

struct DailyHomePanel: View {
    let account: PhotoAccount
    let owner: UUID
    let visible: Bool
    let open: (DailyHomeData.Action) -> Void
    let openPractice: (UUID?) -> Void
    let openTask: (UUID) -> Void
    let openTasks: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var plan: DailyHomeData?
    @State private var stale = false
    @State private var failed = false
    @State private var busy = false
    @State private var fetching = false
    @State private var mutationError: String?
    @State private var undo: Undo?
    private struct Undo {
        let id: String, day: String
        let task: Bool
    }
    private var cacheKey: String { "daily.home." + owner.uuidString.lowercased() }
    private var api: AccountAPI { AccountAPI(account: account, owner: owner) }
    private var current: DailyHomeData? {
        guard account.userID == owner, plan?.day == DailyHomeData.pacificDay() else { return nil }
        return plan
    }
    private var disabled: Bool { stale || busy }

    var body: some View {
        Group {
            Section("Today") {
                if stale && current != nil {
                    Label("Last known plan · offline", systemImage: "wifi.exclamationmark")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if failed {
                    Button("Retry today’s plan", systemImage: "arrow.clockwise") { Task { await refresh() } }
                }
                if let mutationError { Text(mutationError).font(.caption).foregroundStyle(.secondary) }
                if let plan = current {
                    let ready = plan.actions.filter { $0.status == "ready" }
                    switch plan.state {
                    case "quiet":
                        Text("A quiet day.").foregroundStyle(.secondary)
                    case "prepared":
                        if ready.isEmpty { Text("No picks left for today.").foregroundStyle(.secondary) }
                        ForEach(ready) { action in actionRow(action) }
                    default:
                        Text("No plan prepared yet.").foregroundStyle(.secondary)
                        let urgent = Set(plan.urgent_tasks.map(\.id))
                        ForEach(Array(plan.fallback_tasks.filter { !urgent.contains($0.id) }.prefix(3))) { task in taskRow(task) }
                        if ["start", "resume"].contains(plan.practice.status) {
                            HStack {
                                Button {
                                    openPractice(plan.practice.round_id.flatMap { UUID(uuidString: $0) })
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(plan.practice.status == "resume" ? "Resume practice" : "Habit practice")
                                        if let total = plan.practice.total {
                                            Text("\(plan.practice.answered ?? 0) / \(total) studied")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }.buttonStyle(.borderless)
                                Spacer()
                                Button("Skip today") { Task { await skip(plan.day) } }
                                    .buttonStyle(.borderless).font(.subheadline).disabled(disabled)
                            }
                        }
                    }
                    if let undo, undo.day == plan.day {
                        Button("Undo last change", systemImage: "arrow.uturn.backward") {
                            Task { await undoLast(undo) }
                        }.disabled(disabled)
                    }
                } else if !failed {
                    ProgressView("Loading today…")
                }
            }
            if let plan = current {
                let selected = Set(plan.actions.filter { $0.status == "ready" && $0.kind == "task" }.map(\.target))
                let deadlines = plan.urgent_tasks.filter { !selected.contains($0.id.uuidString.lowercased()) }
                if !deadlines.isEmpty {
                    Section("Deadlines") { ForEach(deadlines) { taskRow($0) } }
                }
            }
            Section {
                Button("All tasks", systemImage: "checklist", action: openTasks)
            }
        }
        .task(id: visible) {
            guard visible else { return }
            if plan == nil, let data = UserDefaults.standard.data(forKey: cacheKey),
               let cached = try? JSONDecoder().decode(DailyHomeData.self, from: data),
               cached.day == DailyHomeData.pacificDay() {
                plan = cached
                stale = true
            }
            while !Task.isCancelled {
                if phase == .active { await refresh() }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onChange(of: phase) { if visible && phase == .active { Task { await refresh() } } }
    }

    private func taskRow(_ task: DailyHomeData.TaskRef) -> some View {
        HStack(spacing: 10) {
            Button {
                Task { await complete(task.id.uuidString.lowercased(), version: task.version) }
            } label: { Image(systemName: "circle").font(.title2).frame(width: 34, height: 44) }
                .buttonStyle(.borderless).disabled(disabled).accessibilityLabel("Complete " + task.title)
            Button { openTask(task.id) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(task.title).foregroundStyle(.primary)
                    if let due = task.deadline_date { Text("Due " + due).font(.caption).foregroundStyle(.secondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.borderless)
        }
    }

    private func actionRow(_ action: DailyHomeData.Action) -> some View {
        HStack(spacing: 10) {
            if action.kind == "task", let version = action.version {
                Button { Task { await complete(action.target, version: version) } } label: {
                    Image(systemName: "circle").font(.title2).frame(width: 34, height: 44)
                }.buttonStyle(.borderless).disabled(disabled).accessibilityLabel("Complete " + action.title)
            }
            Button { open(action) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(action.title).foregroundStyle(.primary)
                    if let context = action.context, !context.isEmpty {
                        Text(context).font(.caption).foregroundStyle(.secondary)
                    }
                    if action.kind == "practice", let total = action.total {
                        Text("\(action.answered ?? 0) / \(total) studied").font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.borderless)
            Menu {
                if action.kind == "practice", let day = current?.day {
                    Button("Skip practice today") { Task { await skip(day) } }
                }
                Button("Later") { Task { await feedback(action, value: "later") } }
                Button("Not useful") { Task { await feedback(action, value: "not_useful") } }
                if action.kind == "site" || action.kind == "book" {
                    Button("Done") { Task { await feedback(action, value: "done") } }
                }
            } label: { Image(systemName: "ellipsis").frame(width: 34, height: 44) }
                .buttonStyle(.borderless).disabled(disabled)
                .accessibilityLabel("Options for " + action.title)
        }
    }

    @MainActor private func refresh() async {
        guard !fetching, api.active else { return }
        fetching = true
        defer { fetching = false }
        do {
            let data = try await api.rpc("daily_home", ["p_owner":api.id])
            let result = try JSONDecoder().decode(DailyHomeData.self, from: data)
            guard api.active, !Task.isCancelled else { return }
            plan = result
            stale = false
            failed = false
            UserDefaults.standard.set(data, forKey: cacheKey)
        } catch let error as AccountAPI.HTTPError where [401,403].contains(error.status) {
            guard api.active else { return }
            plan = nil
            failed = true
            UserDefaults.standard.removeObject(forKey: cacheKey)
        } catch {
            guard api.active, !Task.isCancelled else { return }
            stale = plan != nil
            failed = true
        }
    }

    @MainActor private func complete(_ id: String, version: Int) async {
        guard !disabled, let day = current?.day else { return }
        busy = true
        mutationError = nil
        do {
            let result = try await api.rpc("tasks_change", ["p_actor":api.id,"p_task":id,"p_version":version,"p_action":"completed"])
            if let receipt = try JSONDecoder().decode(String?.self, from: result), api.active {
                undo = Undo(id:receipt,day:day,task:true)
            }
        } catch { mutationError = "Couldn’t confirm this change. Refresh to check it." }
        busy = false
        await refresh()
    }
    @MainActor private func feedback(_ action: DailyHomeData.Action, value: String) async {
        guard !disabled, let day = current?.day else { return }
        busy = true
        mutationError = nil
        do {
            try await api.rpc("daily_action_feedback", ["p_owner":api.id,"p_day":day,"p_id":action.id,"p_feedback":value])
            if api.active { undo = Undo(id:action.id,day:day,task:false) }
        } catch { mutationError = "Couldn’t confirm this change. Refresh to check it." }
        busy = false
        await refresh()
    }
    @MainActor private func skip(_ day: String) async {
        guard !disabled else { return }
        busy = true
        mutationError = nil
        do { try await api.rpc("daily_practice_skip", ["p_owner":api.id,"p_day":day]) }
        catch { mutationError = "Couldn’t confirm this change. Refresh to check it." }
        busy = false
        await refresh()
    }
    @MainActor private func undoLast(_ undo: Undo) async {
        guard !disabled, undo.day == current?.day else { return }
        busy = true
        mutationError = nil
        do {
            if undo.task { try await api.rpc("tasks_undo", ["p_actor":api.id,"p_event":undo.id]) }
            else { try await api.rpc("daily_action_feedback", ["p_owner":api.id,"p_day":undo.day,"p_id":undo.id,"p_feedback":"reset"]) }
            if api.active { self.undo = nil }
        } catch { mutationError = "Couldn’t confirm this change. Refresh to check it." }
        busy = false
        await refresh()
    }
}
