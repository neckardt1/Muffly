import SwiftUI

private typealias Ink = PhotosWaveInk
private typealias Frame = PhotosWaveRoll.Frame

private struct SheetTitle: View {
    let title: String
    var close = "Done"
    let dismiss: () -> Void

    var body: some View {
        HStack {
            Text(title).font(.system(size: 27, weight: .semibold, design: .serif)).foregroundStyle(Ink.type)
            Spacer()
            Button(close) { dismiss() }.font(.headline).frame(minHeight: 44).foregroundStyle(Ink.focus)
        }.padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 8)
    }
}

struct PhotosWaveTools: View {
    @Binding var roll: PhotosWaveRoll
    let resetOrder: () -> Void
    let dismiss: () -> Void
    @State private var resetting = false

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(title: "Roll settings", dismiss: dismiss)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Previews & requested RAWs").font(.headline)
                    Toggle("Allow cellular", isOn: Binding(get: { roll.cellular }, set: { roll.setNetwork(wifi: roll.wifi, cellular: $0) }))
                    Text(roll.cellular ? "Uses cellular at 12 Mbps when Wi-Fi is unavailable." : "Wi-Fi only. Losing Wi-Fi pauses uploads, never the camera copy.")
                        .font(.subheadline).foregroundStyle(Ink.note).lineLimit(2, reservesSpace: true)
                    Divider()
                    Text("Simulation · Day \(roll.day)").font(.headline)
                    Toggle("Wi-Fi available · \(roll.wifiPace.rawValue) Mbps", isOn: Binding(get: { roll.wifi }, set: { roll.setNetwork(wifi: $0, cellular: roll.cellular) }))
                    Text("Estimates use 0.5 MB per preview and 50 MB per RAW. Keep awake only simulates a lit screen during transfers.")
                        .font(.subheadline).foregroundStyle(Ink.note)
                    Button {
                        roll.nextDay()
                        dismiss()
                    } label: { Label("Restart on the next day", systemImage: "sunrise") }
                    Text("Unplug and reopen with the same roll, draft and receipts. No real connections or file changes.")
                        .font(.subheadline).foregroundStyle(Ink.note)
                    if roll.source == nil && !roll.frames.isEmpty {
                        Button {
                            roll.connect(.init(card: "B2"))
                            dismiss()
                        } label: { Label("Connect a different card", systemImage: "sdcard") }
                    }
                    Button { resetting = true } label: {
                        Label("Reset simulation", systemImage: "arrow.counterclockwise").foregroundStyle(Ink.caution)
                    }
                    Divider()
                    Text("Activity · \(roll.history.count)").font(.headline)
                    if roll.history.isEmpty { Text("No events yet.").foregroundStyle(Ink.note) }
                    ForEach(roll.history.indices.reversed(), id: \.self) { i in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(String(format: "%02d", i + 1)).font(.system(.caption, design: .monospaced)).foregroundStyle(Ink.focus)
                            Text(roll.history[i]).font(.subheadline).foregroundStyle(Ink.note)
                        }
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .foregroundStyle(Ink.type)
        .confirmationDialog("Start a new simulation?", isPresented: $resetting, titleVisibility: .visible) {
            Button("Reset roll and receipts", role: .destructive) {
                roll = PhotosWaveRoll()
                resetOrder()
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct PhotosWaveDecision: View {
    @Binding var roll: PhotosWaveRoll
    let dismiss: () -> Void
    @State private var confirmedAll = false
    private var kept: [Frame] { roll.frames.filter { roll.picks.contains($0.id) } }
    private var rejected: [Frame] { roll.frames.filter { !roll.picks.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(title: "Final selection", close: "Edit picks", dismiss: dismiss)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    group("Keep \(kept.count)", color: Ink.safe, frames: kept,
                          detail: kept.isEmpty ? "No edited copies will be saved." : "Download these edits to Photos. Each RAW stays protected until its save receipt is verified.")
                    Divider()
                    group("Reject \(rejected.count)", color: Ink.caution, frames: rejected,
                          detail: "Flag these RAWs for camera deletion on a matching reconnect, including 4 unedited alternatives and 2 preview-only frames.")
                    if kept.isEmpty { Toggle("I intend to reject all 12 originals", isOn: $confirmedAll).font(.headline) }
                }.padding(20)
            }
            VStack(spacing: 12) {
                Text("Locking is final. RAWs with verified edits also qualify for camera deletion. Muffly holds all 12 RAWs. This simulation deletes nothing.")
                    .font(.subheadline).foregroundStyle(Ink.note).fixedSize(horizontal: false, vertical: true)
                PhotosWaveAction(title: "Lock · Keep \(kept.count), reject \(rejected.count)", symbol: "lock.fill") {
                    roll.lock()
                    dismiss()
                }
                .disabled(kept.isEmpty && !confirmedAll).opacity(kept.isEmpty && !confirmedAll ? 0.4 : 1)
            }.padding(20).background(Ink.panel.ignoresSafeArea(edges: .bottom))
        }.foregroundStyle(Ink.type)
    }

    private func group(_ title: String, color: Color, frames: [Frame], detail: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.title2.bold()).foregroundStyle(color)
            Text(detail).font(.subheadline)
            if !frames.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                    ForEach(frames) { frame in
                        PhotosWavePrint(id: frame.id).aspectRatio(1.45, contentMode: .fit)
                            .overlay(alignment: .bottomLeading) {
                                Text(frame.number).font(.system(.caption, design: .monospaced, weight: .bold)).foregroundStyle(.white)
                                    .padding(4).background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4)).padding(4)
                            }.clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }
}

struct PhotosWaveInspector: View {
    @Binding var roll: PhotosWaveRoll
    let ids: [Int]
    @State private var current: Int
    let dismiss: () -> Void

    init(roll: Binding<PhotosWaveRoll>, ids: [Int], initial: Int, dismiss: @escaping () -> Void) {
        self.dismiss = dismiss
        _roll = roll
        self.ids = ids
        _current = State(initialValue: initial)
    }

    private func state(_ frame: Frame) -> String {
        switch frame.work {
        case .onCard: "Only on camera"
        case .verified: "Verified in Muffly"
        case .previewSent: "Preview uploaded"
        case .stalled: "Edit stalled · Timed out"
        case .edited: "Edited · Dot rated \(frame.score) of 5 stars"
        case .noEdit: "No final edit"
        }
    }

    private func evidence(_ frame: Frame) -> String {
        let status = frame.rawSent ? "RAW sent" : "RAW queued"
        switch frame.consideration {
        case .awaitingDot: return "Awaiting previews"
        case .firstPass: return "First request · \(status)"
        case .alternative: return "Closer look · \(status)"
        case .previewOnly: return "Preview only · No RAW requested"
        }
    }

    private func outcome(_ frame: Frame) -> String {
        switch frame.outcome {
        case .pending:
            if roll.stage != .choose { return "Undecided · No camera deletion" }
            return roll.picks.contains(frame.id) ? "Draft · Keep edit" : "Not selected · Awaiting your lock"
        case .rejected: return "Rejected · No edit saved"
        case .failed: return "Keep · Download failed, no receipt"
        case .downloaded: return "Keep · Downloaded, no receipt yet"
        case .saved(let code): return "Saved to Photos · Receipt \(code)"
        }
    }

    private func camera(_ frame: Frame) -> String {
        guard frame.eligibleOnMatch else { return "Protected · Cannot delete" }
        if roll.differentCard { return "No match · Cannot delete" }
        if roll.cameraPlan.contains(frame.id) { return "Matched · Eligible for deletion" }
        return "Eligible only on matching reconnect"
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetTitle(title: "Frame \(String(format: "%02d", current))", dismiss: dismiss)
            ScrollView {
                VStack(spacing: 0) {
                    TabView(selection: $current) {
                        ForEach(ids, id: \.self) { id in PhotosWavePrint(id: id).tag(id) }
                    }.tabViewStyle(.page(indexDisplayMode: .never)).aspectRatio(1.5, contentMode: .fit)
                    if let frame = roll.frames.first(where: { $0.id == current }), let index = ids.firstIndex(of: current) {
                        HStack {
                            arrow("chevron.left", direction: -1, index: index)
                            Spacer()
                            Text("\(index + 1) of \(ids.count)").font(.system(.callout, design: .monospaced))
                            Spacer()
                            arrow("chevron.right", direction: 1, index: index)
                        }.padding(.horizontal, 12)
                        VStack(alignment: .leading, spacing: 18) {
                            Text("DSC000\(frame.number).ARW").font(.title3.bold())
                            row("RAW", frame.verified ? "Verified in Muffly · Card A1" : "On card A1 · Not yet copied")
                            row("Dot", evidence(frame))
                            row("Work", state(frame))
                            row("Decision", outcome(frame))
                            row("Camera", camera(frame))
                        }.padding(20)
                        if frame.work == .stalled {
                            PhotosWaveAction(title: "Retry edit \(frame.number)", symbol: "arrow.clockwise") {
                                roll.retryEdits([frame.id])
                                dismiss()
                            }.padding(20)
                        } else if roll.stage == .choose && frame.work == .edited {
                            let picked = roll.picks.contains(frame.id)
                            PhotosWaveAction(title: picked ? "Remove from keeps" : "Keep edit \(frame.number)", symbol: picked ? "minus" : "checkmark") {
                                roll.toggle(frame.id)
                            }.padding(20)
                        }
                    }
                }
            }
        }.foregroundStyle(Ink.type)
    }

    private func arrow(_ icon: String, direction: Int, index: Int) -> some View {
        let enabled = ids.indices.contains(index + direction)
        return Button {
            if enabled { withAnimation { current = ids[index + direction] } }
        } label: {
            Image(systemName: icon).font(.headline).frame(width: 44, height: 44).contentShape(Rectangle())
        }.disabled(!enabled).opacity(enabled ? 1 : 0.25).accessibilityLabel(direction == 1 ? "Next frame" : "Previous frame")
    }

    private func row(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key).foregroundStyle(Ink.note).frame(width: 76, alignment: .leading)
            Text(value).fontWeight(.medium)
        }.font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
    }
}
