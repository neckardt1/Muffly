import SwiftUI
import UniformTypeIdentifiers

struct RecentActivity: View {
    let events: [ImportActivity.Event]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            HStack {
                Text("Activity").font(.headline)
                Spacer()
                Text("View all").font(.subheadline)
                Image(systemName: "chevron.right").font(.caption)
            }
            if events.isEmpty { EmptyActivity() }
            ForEach(events.suffix(3).reversed()) { event in
                ActivityRow(event: event).lineLimit(2)
            }
        }
        .contentShape(Rectangle())
    }
}

struct ActivityView: View {
    let model: ImportModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var report: String {
        var lines = ["Muffly · " + model.title, "Elapsed " + model.activity.elapsed(at: Date())]
        if !model.progress.sourceName.isEmpty {
            lines.append(model.progress.sourceName + " · " + model.progress.counts)
        }
        if let name = model.cameraFolder.name, let last = model.cameraFolder.lastChecked {
            let time = last.formatted(date: .omitted, time: .standard)
            lines.append("\(name) · \(model.cameraFolder.availability.label) · Last check \(time)")
        }
        lines.append(model.activity.report)
        return lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        UIPasteboard.general.setItems([[UTType.plainText.identifier: report]], options: [.localOnly: true])
                        copied = true
                    } label: {
                        Label(copied ? "Report copied" : "Copy activity report", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                } footer: {
                    Text("Includes file names and errors from this session. No images are copied.")
                }
                Section("Latest events") {
                    if model.activity.events.isEmpty { EmptyActivity() }
                    ForEach(model.activity.events.reversed()) { event in
                        ActivityRow(event: event).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Import activity")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

private struct EmptyActivity: View {
    var body: some View {
        Text("No imports yet").font(.subheadline).foregroundStyle(.secondary)
    }
}

private struct ActivityRow: View {
    let event: ImportActivity.Event
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(event.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute().second())
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            Text(event.message)
                .font(.subheadline).multilineTextAlignment(.leading)
                .foregroundStyle(event.issue ? Color.orange : Color.primary.opacity(0.88))
        }
        .accessibilityElement(children: .combine)
    }
}
