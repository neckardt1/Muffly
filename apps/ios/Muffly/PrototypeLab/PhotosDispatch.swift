import SwiftUI

/// Dispatch: a custody-first dashboard with one next action and an expandable ledger.
struct PhotosDispatch: View {
    @State private var model = PhotoDispatchModel()
    @State private var screen = Screen.board
    @State private var selectedFrame: Int?
    @State private var settings = false
    @State private var reset = false
    @State private var ledger = false

    private enum Screen { case board, review, lock }
    private var accent: Color { Color(uiColor: UIColor { traits in traits.userInterfaceStyle == .dark ? UIColor(red: 0.50, green: 0.88, blue: 0.82, alpha: 1) : UIColor(red: 0.02, green: 0.40, blue: 0.35, alpha: 1) }) }
    private var panel: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    private var warning: Color { Color(uiColor: UIColor { traits in traits.userInterfaceStyle == .dark ? .systemOrange : .systemBrown }) }
    private var labStep: LabScreen {
        if settings { return .changes }
        if selectedFrame != nil { return .photo }
        if screen == .lock || screen == .review { return .review }
        switch model.step {
        case .idle: return .source
        case .copy, .preview: return .importing
        case .shortlist: return .shortlist
        case .edit: return .processing
        case .choose: return .review
        case .download, .save: return .results
        case .done: return .done
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("DISPATCH").font(.system(.caption, design: .monospaced).weight(.heavy)).tracking(2).foregroundStyle(accent)
                    Text("Camera import").font(.title2.bold())
                }
                Spacer()
                Button { settings.toggle() } label: {
                    Image(systemName: "slider.horizontal.3").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
                }.accessibilityLabel(settings ? "Close simulation settings" : "Simulation settings")
            }.padding(.horizontal, 20).padding(.vertical, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if settings { simulationSettings }
                    else if let id = selectedFrame { inspector(id) }
                    else if screen == .review { review }
                    else if screen == .lock { lockSummary }
                    else { board }
                }.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 18)
                .frame(maxWidth: 560)
            }.scrollBounceBehavior(.basedOnSize)
            .id(settings ? "settings" : labStep == .photo ? "photo" : String(describing: screen) + model.step.rawValue)
            if !settings && selectedFrame == nil { footer }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .tint(accent)
        .alert("Reset this sample batch?", isPresented: $reset) {
            Button("Reset sample", role: .destructive) { model = PhotoDispatchModel(); screen = .board; selectedFrame = nil; ledger = false }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only this fictional batch will be reset.") }
        .labScreen(labStep)
    }

    private var headline: String {
        switch model.step {
        case .idle: return "Connect your camera"
        case .copy: return model.wrongCard ? "Connect the original card" : model.connected ? "Keep your camera plugged in" : "Copy paused. Reconnect."
        case .preview: return "You can unplug now"
        case .shortlist: return "Dot has the previews"
        case .edit: return model.failedEdits.isEmpty ? "Your edits are ready" : "\(model.failedEdits.count) edit\(model.failedEdits.count == 1 ? "" : "s") stalled"
        case .choose: return "Choose your final photos"
        case .download: return "Retrieve your edited picks"
        case .save: return "Save to Photos"
        case .done: return "Your photos are saved"
        }
    }

    private var explanation: String {
        switch model.step {
        case .idle: return "Dispatch keeps a verified copy of each original before the camera is released."
        case .copy: return "\(model.verified) of 12 originals verified on this phone. Nothing has been removed from the card."
        case .preview: return "All 12 originals are verified in Muffly. Preview uploads can proceed independently."
        case .shortlist: return "Dot selected 8 of 12 RAWs for a closer look, including 2 backups. Only those need uploading."
        case .edit: return model.failedEdits.isEmpty ? "Six candidates are ready to compare. The other originals still have a verified copy." : "\(model.edits.count) ready; \(model.failedEdits.count) stalled on the server. Originals remain safe."
        case .choose: return "Keep the edits you want. Every original stays in Muffly until you explicitly lock your selection."
        case .download: return "Your decisions are locked. A download receipt is not yet a Photos save receipt."
        case .save: return "All keeps are downloaded. Confirm the separate Photos save receipts before cleanup becomes eligible."
        case .done: return "Every keep has a Photos receipt. Reconnect the same card to see the recorded decisions; cleanup is never automatic."
        }
    }

    private var board: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("SAMPLE BATCH 01", systemImage: "rectangle.stack").font(.caption.monospaced().weight(.semibold))
                Spacer()
                Text("Simulated • 12 RAWs").font(.caption)
            }.foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Image(systemName: model.step == .copy ? "exclamationmark.circle.fill" : model.step == .done ? "checkmark.seal.fill" : "arrow.right.circle.fill")
                    Text(model.step == .copy || !model.failedEdits.isEmpty ? "NEEDS YOU" : model.step == .idle ? "NEXT STEP" : "CURRENT STEP")
                }.font(.caption.weight(.heavy)).tracking(1).foregroundStyle(model.step == .copy || !model.failedEdits.isEmpty ? warning : accent)
                Text(headline).font(.system(size: 29, weight: .bold, design: .rounded)).fixedSize(horizontal: false, vertical: true)
                Text(explanation).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if model.step == .idle {
                    HStack(spacing: 7) {
                        ForEach(1...3, id: \.self) { id in PhotosWavePrint(id: id).frame(height: 64).clipShape(.rect(cornerRadius: 8)) }
                    }.padding(.top, 6)
                }
                if model.step == .edit && !model.failedEdits.isEmpty {
                    ForEach(model.failedEdits.sorted(), id: \.self) { id in
                        HStack { Text("Frame \(id) · edit failed").font(.subheadline); Spacer(); Button("Retry") { model.retryEdit(id) }.buttonStyle(.bordered) }
                    }
                }
                if [.download, .save].contains(model.step) {
                    ForEach(model.picks.sorted(), id: \.self) { id in deliveryRow(id) }
                }
            }.padding(17).frame(maxWidth: .infinity, alignment: .leading).background(panel, in: .rect(cornerRadius: 20))
            cameraStatus
            if model.step != .idle && model.step != .done {
                Label(model.step == .copy ? "Keep app open for local copy" : model.step == .preview || model.step == .shortlist ? "Background transfer can pause; do not force-quit" : "Camera not needed for the remaining work", systemImage: "iphone")
                    .font(.caption).foregroundStyle(.secondary)
            }
            pipeline
            if model.step == .done { reconnectReceipt }
            DisclosureGroup(isExpanded: $ledger) {
                VStack(spacing: 0) {
                    ForEach(1...model.total, id: \.self) { id in
                        Button { selectedFrame = id } label: {
                            HStack {
                                Text(String(format: "RAW %02d", id)).font(.caption.monospaced())
                                Spacer()
                                Text(frameStatus(id)).font(.caption).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").font(.caption2)
                            }.padding(.vertical, 10).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if id != model.total { Divider() }
                    }
                }.padding(.top, 8)
            } label: { Label("All 12 originals", systemImage: "list.bullet.rectangle").font(.headline) }
            .padding(14).background(panel, in: .rect(cornerRadius: 16))
            Text("All file actions here are fictional. No camera, Photos library or network is used.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var cameraStatus: some View {
        HStack(spacing: 12) {
            Image(systemName: model.connected ? "cable.connector" : "camera").font(.title2).foregroundStyle(model.safeToUnplug ? accent : .secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.wrongCard ? "Different card" : model.safeToUnplug ? "Safe to unplug" : model.connected ? "Keep connected" : "Camera disconnected").font(.headline)
                Text("\(model.verified)/12 RAWs verified · \(model.locked ? "Decisions locked" : model.verified == 12 ? "Retained" : "Card originals intact")").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if model.connected && model.step != .idle {
                Button(model.safeToUnplug ? "Unplug" : "Test unplug") { model.disconnect() }.buttonStyle(.bordered).font(.caption)
                    .accessibilityHint("Simulates unplugging the camera")
            }
        }.padding(12).background(panel, in: .rect(cornerRadius: 15))
    }

    private var pipeline: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("This batch").font(.headline); Spacer(); Text("SAMPLE PROGRESS").font(.caption2.monospaced()).foregroundStyle(.secondary) }
            meter("Copy originals", "iphone.and.arrow.forward", model.verified, model.total)
            meter("Preview uploads", "photo.stack", model.previews, model.total)
            meter("RAW uploads", "arrow.up.circle", model.rawUploads, model.shortlist.count)
            meter("Server edits", "wand.and.stars", model.edits.count, model.contenders.count, error: !model.failedEdits.isEmpty)
            meter("Final decisions", "checkmark.square", model.locked ? model.total : 0, model.total)
            meter("Edit downloads", "arrow.down.circle", model.downloaded, model.picks.count)
            meter("Photos saves", "photo.badge.checkmark", model.saved, model.picks.count)
        }.padding(15).background(panel, in: .rect(cornerRadius: 16))
    }

    private func meter(_ title: String, _ icon: String, _ progress: Int, _ total: Int, error: Bool = false) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).frame(width: 22).foregroundStyle(error ? warning : progress == total && total > 0 ? accent : .secondary)
            Text(title).font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            ProgressView(value: Double(progress), total: Double(max(1, total))).tint(error ? warning : accent).frame(width: 52)
            Text(total == 0 ? "—" : "\(progress)/\(total)").font(.caption.monospacedDigit()).frame(width: 45, alignment: .trailing)
        }.accessibilityElement(children: .ignore).accessibilityLabel("\(title), \(progress) of \(total)\(error ? ", stalled" : "")")
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button("← Batch overview") { screen = .board }
            Text("Final selection").font(.largeTitle.bold())
            Text("6 edited candidates · 2 RAW backups · 4 preview-only frames. No decision is final yet.").font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Text("\(model.picks.count) selected").font(.headline)
                Spacer()
                Button("Use Dot’s 3 picks") { model.selectRecommended() }.font(.subheadline)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                ForEach(model.edits.sorted(), id: \.self) { id in
                    VStack(alignment: .leading, spacing: 8) {
                        Button { selectedFrame = id } label: {
                            PhotosWavePrint(id: id).frame(height: 105).clipShape(.rect(cornerRadius: 10))
                        }.buttonStyle(.plain).accessibilityLabel("Inspect frame \(id)")
                        HStack {
                            Text("RAW \(id)").font(.caption.monospaced())
                            Spacer()
                            Button { model.select(id) } label: {
                                Label(model.picks.contains(id) ? "Keep" : "Pick", systemImage: model.picks.contains(id) ? "checkmark.circle.fill" : "circle").font(.caption.bold()).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                            }.buttonStyle(.bordered).accessibilityIdentifier("dispatch-pick-\(id)")
                        }
                    }.padding(9).background(panel, in: .rect(cornerRadius: 14))
                }
            }
            Text(model.picks.isEmpty ? "Choose at least one keep to review the lock in this sample." : "The remaining \(12 - model.picks.count) frames would be rejected after locking.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var lockSummary: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button("← Change picks") { screen = .review }
            Text("Lock these decisions?").font(.largeTitle.bold())
            Text("You are choosing what to download and what may eventually be removed.").foregroundStyle(.secondary)
            Text("KEEP · \(model.picks.count)").font(.headline).foregroundStyle(accent)
            thumbnailGrid(model.picks)
            Text("REJECT · \(12 - model.picks.count)").font(.headline).foregroundStyle(warning)
            thumbnailGrid(Set(1...12).subtracting(model.picks))
            Label("Originals are retained until outcomes and save receipts are recorded. Reconnect the matching card before reviewing cleanup.", systemImage: "lock.shield").font(.subheadline).padding(12).background(panel, in: .rect(cornerRadius: 12))
        }
    }

    private func thumbnailGrid(_ ids: Set<Int>) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
            ForEach(ids.sorted(), id: \.self) { id in
                PhotosWavePrint(id: id).frame(height: 60).clipShape(.rect(cornerRadius: 7)).overlay(alignment: .bottomLeading) {
                    Text("\(id)").font(.caption2.monospaced()).padding(3).background(.black.opacity(0.7)).foregroundStyle(.white)
                }.accessibilityLabel("Frame \(id)")
            }
        }
    }

    private func frameStatus(_ id: Int) -> String {
        if let delivery = model.deliveries[id] { return delivery.rawValue }
        if model.rejected.contains(id) { return "Rejected · recorded" }
        if model.edits.contains(id) { return "Edit ready" }
        if model.failedEdits.contains(id) { return "Edit stalled" }
        if model.rawUploads > 0 && model.shortlist.contains(id) { return "RAW backup" }
        if model.previews > 0 { return "Preview sent" }
        return id <= model.verified ? "Phone copy verified" : "On card"
    }

    private func inspector(_ id: Int) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Button("← Back") { selectedFrame = nil }
            Text("Frame \(id)").font(.largeTitle.bold())
            PhotosWavePrint(id: id).frame(height: 280).clipShape(.rect(cornerRadius: 16))
            Label(frameStatus(id), systemImage: "doc.text.magnifyingglass").font(.headline)
            Text(id <= model.verified ? "Original verified in Muffly. No deletion has been performed." : "Original copy has not been verified on this phone.").foregroundStyle(.secondary)
            if screen == .review && model.edits.contains(id) {
                Button { model.select(id) } label: { Text(model.picks.contains(id) ? "Remove from keeps" : "Keep this edit").foregroundStyle(Color(uiColor: .systemBackground)) }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func deliveryRow(_ id: Int) -> some View {
        let status = model.deliveries[id] ?? .pending
        let text: String = switch status { case .pending: "Queued"; case .downloadFailed: "Download failed"; case .downloaded: "Downloaded"; case .saveFailed: "Photos save failed"; case .saved: "Saved to Photos" }
        return HStack {
            PhotosWavePrint(id: id).frame(width: 36, height: 36).clipShape(.rect(cornerRadius: 6))
            Text("Frame \(id) · \(text)").font(.caption)
            Spacer()
            if status == .downloadFailed || status == .saveFailed {
                Button("Retry") { model.retryDelivery(id) }.buttonStyle(.bordered).font(.caption)
            }
        }
    }

    private var reconnectReceipt: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Next connection").font(.headline)
            if model.wrongCard {
                Text("Different card. No decisions applied to it.").foregroundStyle(warning)
            } else if model.matchedCard {
                Label("12 known RAWs · skipped duplicates", systemImage: "checkmark.circle.fill").foregroundStyle(accent)
                Text("\(model.eligible.count) rejected originals eligible for cleanup review. No deletion performed.").font(.subheadline)
            } else {
                Text("The exact frame decisions survive the round. Reconnect a sample card to match them.").font(.subheadline).foregroundStyle(.secondary)
                if !model.connected {
                    HStack {
                        Button { model.connect() } label: { Text("Same card").foregroundStyle(Color(uiColor: .systemBackground)) }.buttonStyle(.borderedProminent)
                        Button("Different card") { model.connect(matching: false) }.buttonStyle(.bordered)
                    }
                }
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(panel, in: .rect(cornerRadius: 16))
    }

    private var actionLabel: String? {
        if screen == .lock { return "Lock \(model.picks.count) keeps · \(12 - model.picks.count) rejects" }
        if screen == .review { return "Review lock · \(model.picks.count) keeps" }
        switch model.step {
        case .idle: return "Connect sample camera"
        case .copy: return model.wrongCard ? nil : model.connected ? model.verified == 0 ? "Start copy (sample)" : "Finish verifying copies" : "Reconnect sample camera"
        case .preview: return "Simulate preview uploads"
        case .shortlist: return "Simulate RAW uploads & edits"
        case .edit: return model.failedEdits.isEmpty ? "Open selection" : nil
        case .choose: return "Review six edits"
        case .download: return model.deliveries.values.contains(.pending) ? "Simulate downloads" : nil
        case .save: return model.deliveries.values.contains(.downloaded) ? "Simulate Photos saves" : nil
        case .done: return nil
        }
    }

    private var footer: some View {
        Group {
            if let actionLabel {
                Button {
                    if screen == .lock { model.lock(); screen = .board }
                    else if screen == .review { screen = .lock }
                    else if model.step == .copy && !model.connected { model.connect() }
                    else if model.step == .choose { screen = .review }
                    else { model.advance(); if model.step == .choose { screen = .review } }
                } label: {
                    HStack { Text(actionLabel).font(.headline); Spacer(); Image(systemName: "arrow.right") }
                        .padding(16).frame(maxWidth: .infinity)
                        .foregroundStyle(screen == .review && model.picks.isEmpty ? Color.secondary : Color(uiColor: .systemBackground))
                }.buttonStyle(.borderedProminent)
                    .disabled(screen == .review && model.picks.isEmpty)
                    .accessibilityIdentifier("dispatch-primary")
                    .padding(.horizontal, 20).padding(.vertical, 8)
                    .background(.bar)
            }
        }
    }

    private var simulationSettings: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button("← Return to batch") { settings = false }
            Text("Dispatch settings").font(.largeTitle.bold())
            Text("Sample controls").font(.headline)
            VStack(alignment: .leading, spacing: 15) {
                Toggle("Wi-Fi only", isOn: Binding(get: { model.wifiOnly }, set: { _ in model.toggleWiFi() }))
                Divider()
                Toggle("Keep screen awake during import", isOn: Binding(get: { model.awake }, set: { _ in model.toggleAwake() }))
                Text("Settings affect only this simulation. Background transfers may pause if iOS force-quits the real app.").font(.caption).foregroundStyle(.secondary)
            }.padding(14).background(panel, in: .rect(cornerRadius: 16))
            Text("Sample activity").font(.headline)
            VStack(alignment: .leading, spacing: 10) {
                Text("Verified copies: \(model.verified)/12")
                Text("Server edits: \(model.edits.count)/6")
                Text("Photos receipts: \(model.saved)/\(model.picks.count)")
                Divider()
                Button("Reset sample", role: .destructive) { settings = false; reset = true }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(panel, in: .rect(cornerRadius: 16))
            Text("Use the Lab controls above to compare a different variant or record feedback.").font(.caption).foregroundStyle(.secondary)
        }
    }
}
