import SwiftUI

extension LabExperiment {
    static let morningBrief = LabExperiment(
        id: "home.brief", revision: "ten-minutes-v1", heading: "Morning brief",
        question: "Which brief gets you moving?",
        task: "You have 10 minutes before a call. Plan two things in each view, then come back and pick one.",
        variants: [.init(id: "focus", title: "Focus"), .init(id: "lineup", title: "Lineup")]
    ) { id in
        MorningBrief(focus: id == "focus")
    }
}

/// Each Lab tab owns an independent plan. No real task, calendar or account data.
struct BriefPlan {
    enum Item: String, CaseIterable, Identifiable {
        case agenda, herbs, parcel
        var id: String { rawValue }
        var title: String {
            switch self {
            case .agenda: "Send the agenda"
            case .herbs: "Water the herbs"
            case .parcel: "Pack a return"
            }
        }
        var symbol: String {
            switch self {
            case .agenda: "paperplane.fill"
            case .herbs: "leaf.fill"
            case .parcel: "shippingbox.fill"
            }
        }
        var minutes: Int {
            switch self {
            case .agenda: 4
            case .herbs: 3
            case .parcel: 6
            }
        }
    }

    private(set) var picks: [Item] = []
    private(set) var ready = false
    var remaining: Int { 10 - picks.reduce(0) { $0 + $1.minutes } }
    var available: [Item] { Item.allCases.filter { !picks.contains($0) && $0.minutes <= remaining } }
    var complete: Bool { picks.count == 2 }

    mutating func toggle(_ item: Item) {
        guard !ready else { return }
        if let index = picks.firstIndex(of: item) { picks.remove(at: index) }
        else if available.contains(item) { picks.append(item) }
    }
    mutating func confirm() { ready = complete }
    mutating func edit() { ready = false }
    func start(_ item: Item) -> String {
        let elapsed = picks.prefix { $0 != item }.reduce(0) { $0 + $1.minutes }
        return "8:\(50 + elapsed)"
    }
}

private struct MorningBrief: View {
    let focus: Bool
    @State private var plan = BriefPlan()
    @State private var cursor = 0
    @Environment(\.colorScheme) private var scheme
    private var tint: Color { scheme == .dark ? Color(red: 0.72, green: 0.91, blue: 0.82) : Color(red: 0.04, green: 0.35, blue: 0.28) }
    private var panel: Color { Color(uiColor: .secondarySystemGroupedBackground) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("8:50 AM   /   SAMPLE", systemImage: "sunrise.fill")
                        .font(.system(.caption, design: .monospaced).bold()).foregroundStyle(tint)
                    Spacer()
                    Button("Reset") { plan = BriefPlan(); cursor = 0 }
                        .frame(minHeight: 44).accessibilityIdentifier("brief-reset")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(plan.ready ? "Morning planned" : "Before the 9:00 call")
                        .font(.system(.largeTitle, design: .rounded).bold())
                    HStack(spacing: 4) {
                        ForEach(0..<10, id: \.self) { i in
                            Capsule().fill(i < 10 - plan.remaining ? tint : Color.secondary.opacity(0.25)).frame(height: 8)
                        }
                    }.accessibilityHidden(true)
                    Text("\(plan.remaining) min \(plan.ready ? "to spare" : "left") · \(plan.picks.count) of 2 planned")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                if !plan.ready {
                    if focus, !plan.available.isEmpty { suggestion }
                    else if !focus {
                        VStack(spacing: 8) {
                            ForEach(BriefPlan.Item.allCases) { item in
                                let picked = plan.picks.contains(item)
                                Button { change(item) } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: item.symbol).frame(width: 25).foregroundStyle(tint)
                                        Text(item.title).font(.headline)
                                        Spacer(minLength: 0)
                                        Text("\(item.minutes)m").foregroundStyle(.secondary)
                                        Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                            .font(.title2).foregroundStyle(picked ? tint : .secondary)
                                    }.padding(16).background(panel, in: .rect(cornerRadius: 18))
                                }.buttonStyle(.plain).disabled(!picked && !plan.available.contains(item))
                                    .accessibilityAddTraits(picked ? .isSelected : [])
                                    .accessibilityIdentifier("brief-" + item.id)
                            }
                        }
                    }
                }
                if !plan.picks.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(plan.picks) { item in
                            HStack {
                                Text(plan.start(item)).monospacedDigit().foregroundStyle(tint).frame(width: 54, alignment: .leading)
                                Text(item.title)
                                Spacer()
                                if !plan.ready {
                                    Button { change(item) } label: {
                                        Image(systemName: "minus.circle").frame(width: 44, height: 44)
                                    }.accessibilityLabel("Remove " + item.title).accessibilityIdentifier("remove-" + item.id)
                                }
                            }.frame(minHeight: 44)
                        }
                        Divider()
                        HStack {
                            Text("9:00").monospacedDigit().frame(width: 54, alignment: .leading)
                            Label("Team call", systemImage: "phone.fill")
                        }.foregroundStyle(.secondary).frame(minHeight: 44)
                    }.padding(.horizontal, 16).padding(.vertical, 8).background(panel, in: .rect(cornerRadius: 18))
                }
                if plan.ready {
                    Text("Try the other view above, then close the trial to vote. No real tasks changed.").foregroundStyle(.secondary)
                    Button("Edit plan") { plan.edit() }.frame(minHeight: 44).accessibilityIdentifier("brief-edit")
                } else if plan.complete {
                    Button { plan.confirm() } label: {
                        Label("Use this plan", systemImage: "checkmark").font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent).foregroundStyle(Color(uiColor: .systemBackground))
                        .accessibilityIdentifier("brief-confirm")
                }
            }.padding(.horizontal, 20).padding(.bottom, 24).frame(maxWidth: 560)
        }.frame(maxWidth: .infinity).background(Color(uiColor: .systemGroupedBackground)).tint(tint)
            .labScreen(plan.ready ? .done : plan.complete ? .review : .shortlist)
    }

    private var suggestion: some View {
        let options = plan.available
        let item = options[cursor % options.count]
        return VStack(spacing: 14) {
            Image(systemName: item.symbol).font(.largeTitle).foregroundStyle(tint)
                .frame(width: 74, height: 74).background(tint.opacity(0.12), in: Circle())
            Text(item.title).font(.title2.bold())
            Button { change(item) } label: {
                Text("Add · \(item.minutes) min").font(.headline).frame(maxWidth: .infinity, minHeight: 40)
            }.buttonStyle(.borderedProminent).foregroundStyle(Color(uiColor: .systemBackground))
                .accessibilityIdentifier("brief-add")
            Button("Another idea") { cursor = (cursor + 1) % options.count }
                .frame(minHeight: 44).accessibilityIdentifier("brief-next")
        }.padding(20).frame(maxWidth: .infinity).background(panel, in: .rect(cornerRadius: 24))
    }

    private func change(_ item: BriefPlan.Item) { plan.toggle(item); cursor = 0 }
}
