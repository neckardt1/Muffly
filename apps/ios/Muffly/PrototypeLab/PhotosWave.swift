import SwiftUI

private typealias Ink = PhotosWaveInk
private typealias Frame = PhotosWaveRoll.Frame

extension PhotosWaveRoll.Frame {
    var score: Int {
        switch id { case 2, 5: 5; case 1, 4: 4; case 3, 6: 3; default: 0 }
    }
    var outcomeLabel: String {
        switch outcome {
        case .pending: "Pending"
        case .failed: "Download failed"
        case .downloaded: "Downloaded"
        case .saved: "Saved"
        case .rejected: "Rejected"
        }
    }
}

/// Rollcall · a user-paced contact sheet. All data lives in this mounted prototype.
struct PhotosWave: View {
    private enum Panel {
        case frame(Int), decision, tools
    }

    private enum Order: String, CaseIterable {
        case capture = "Capture order", recent = "Newest first", rating = "Dot’s ratings"
    }

    // A retry or a return to the roll needs to reveal its result, even from a scrolled receipt list.
    private struct Page: Hashable {
        let stage: PhotosWaveRoll.Stage
        let day: Int
        let matched: Bool
        let pending: Frame.Outcome?
    }

    @State private var restarting = false
    @State private var roll = PhotosWaveRoll()
    @State private var order = Order.capture
    @State private var panel: Panel?

    private var edits: [Frame] {
        let frames = roll.frames.filter { $0.work == .edited }
        switch order {
        case .capture: return frames
        case .recent: return frames.reversed()
        case .rating: return frames.sorted { $0.score > $1.score }
        }
    }
    private var alternatives: [Frame] { roll.frames.filter { $0.consideration == .alternative } }
    private var previewsOnly: [Frame] { roll.frames.filter { $0.consideration == .previewOnly } }
    private var pickCount: Int { roll.picks.count }
    private var rejected: [Frame] { roll.frames.filter { $0.outcome == .rejected } }
    private var empty: Bool { roll.frames.isEmpty }

    private var labStep: LabScreen {
        if case .frame = panel { return .photo }
        if empty { return .source }
        return switch roll.stage {
        case .copy, .previews: .importing
        case .raws: .shortlist
        case .edit: .processing
        case .choose: .review
        case .save: roll.outstanding == nil ? .done : .results
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            cameraDock
            if !empty { progress }
            GeometryReader { size in
                ScrollView {
                    if empty {
                        introduction.frame(minHeight: size.size.height)
                    } else {
                        VStack(alignment: .leading, spacing: 16) {
                            heading
                            switch roll.stage {
                            case .copy, .previews, .edit: proofSheet
                            case .raws: requestSheet
                            case .choose: choices
                            case .save: results
                            }
                        }
                        .padding(.horizontal, 20).padding(.vertical, 16)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .id(Page(stage: roll.stage, day: roll.day, matched: roll.matchedAfterLock, pending: roll.outstanding?.outcome))
            }
            actionTray
        }
        .foregroundStyle(Ink.type)
        .background(Ink.base.ignoresSafeArea(edges: .bottom))
        .buttonStyle(.plain)
        .alert("Reset roll and receipts?", isPresented: $restarting) {
            Button("Start over", role: .destructive) {
                roll = PhotosWaveRoll()
                order = .capture
            }
            Button("Cancel", role: .cancel) {}
        }
        // Keep the Lab switcher and voice controls reachable throughout review.
        .opacity(panel == nil ? 1 : 0)
        .allowsHitTesting(panel == nil)
        .accessibilityHidden(panel != nil)
        .overlay {
            if let panel {
                Group {
                    switch panel {
                    case .frame(let id):
                        let frames = roll.stage == .choose ? edits + alternatives + previewsOnly : roll.frames
                        PhotosWaveInspector(roll: $roll, ids: frames.map(\.id), initial: id, dismiss: close)
                    case .decision:
                        PhotosWaveDecision(roll: $roll, dismiss: close)
                    case .tools:
                        PhotosWaveTools(roll: $roll, resetOrder: { order = .capture }, dismiss: close)
                    }
                }
                .background(Ink.base)
                .tint(Ink.focus)
            }
        }
        .labScreen(labStep)
    }

    private func close() { panel = nil }

    // MARK: Camera custody is independent of downstream progress

    private var cameraStatus: String {
        if roll.differentCard { return "Different card" }
        if roll.copyingAllowed { return "Do not unplug" }
        if roll.source != nil { return "Safe to unplug" }
        if !empty && !roll.allVerified { return "Copy paused" }
        return "Camera unplugged"
    }
    private var cameraNote: String {
        if roll.differentCard { return "No match · Safe to unplug" }
        if empty { return "Day \(roll.day) · Camera simulation" }
        if roll.matchedAfterLock { return "Sony · Card A1 matched" }
        if roll.day > 1 && roll.allVerified { return "Day \(roll.day) · 12 RAWs in Muffly" }
        if roll.allVerified { return "12 RAWs verified in Muffly" }
        return "Sony · \(roll.verifiedCount) of 12 verified"
    }

    private var cameraDock: some View {
        let color = roll.differentCard || (!empty && !roll.allVerified) ? Ink.caution : empty ? Ink.type : Ink.safe
        return HStack(spacing: 10) {
            Image(systemName: roll.source == nil ? "camera" : "camera.fill")
                .font(.system(size: 26)).foregroundStyle(color).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(cameraStatus).font(.headline).foregroundStyle(color)
                Text(cameraNote).font(.subheadline).foregroundStyle(Ink.note)
            }.minimumScaleFactor(0.83).accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if !empty && roll.source != nil {
                Button(roll.copyingAllowed ? "Test unplug" : "Unplug") { roll.disconnect() }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).frame(height: 36).background(Ink.well, in: Capsule())
                    .frame(minHeight: 44)
                    .accessibilityHint(roll.copyingAllowed ? "Simulate an interrupted copy" : "Disconnect the simulated camera")
            } else if roll.allVerified {
                Button("Reconnect") { roll.connect() }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12).frame(height: 36).background(Ink.well, in: Capsule())
                    .frame(minHeight: 44)
            }
            Button { panel = .tools } label: {
                Image(systemName: "ellipsis").font(.title3.bold()).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Transfer settings, activity and simulation")
        }
        .padding(.leading, 20).padding(.trailing, 10).padding(.vertical, 9)
    }

    private var progress: some View {
        HStack(spacing: 5) {
            ForEach(PhotosWaveRoll.Stage.allCases, id: \.self) { step in
                let active = roll.stage == step
                let passed = roll.stage.rawValue > step.rawValue
                let complete = step == .save && roll.locked && roll.outstanding == nil
                VStack(alignment: .leading, spacing: 5) {
                    Capsule().fill(complete ? Ink.safe : active ? Ink.focus : passed ? Ink.note : Ink.well).frame(height: 3)
                    Text(complete ? "DONE ✓" : ["COPY", "PREVIEWS", "RAWS", "EDIT", "CHOOSE", "SAVE"][step.rawValue])
                        .font(.system(size: 11, weight: .semibold, design: .monospaced)).lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(complete ? Ink.safe : active ? Ink.focus : Ink.note.opacity(passed ? 1 : 0.75))
                        .accessibilityValue(complete || passed ? "Complete" : active ? "Current" : "Upcoming")
                }
            }
        }.padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 5)
    }

    private var introduction: some View {
        VStack(spacing: 18) {
            PhotosWaveCamera().frame(maxWidth: 360).padding(.bottom, 14)
            Text("Bring in a roll").font(.system(size: 38, weight: .semibold, design: .serif))
            Text("Muffly holds every RAW on this phone. You’ll know when to unplug, then choose which edits to save.")
                .font(.body).lineSpacing(3).foregroundStyle(Ink.note).multilineTextAlignment(.center).frame(maxWidth: 330)
        }
        .padding(24).frame(maxWidth: .infinity)
    }

    // MARK: One instruction per checkpoint

    private var title: String {
        switch roll.stage {
        case .copy:
            if !roll.copyingAllowed { return "Reconnect Sony" }
            return roll.verifiedCount == 0 ? "12 RAWs found" : "Copying originals"
        case .previews: return roll.canUpload ? "Sending previews" : "Waiting for Wi-Fi"
        case .raws: return roll.canUpload ? "Dot wants \(roll.requested.count) RAWs" : "RAW uploads paused"
        case .edit: return roll.stalled.count == 1 ? "One edit stalled" : "Two edits stalled"
        case .choose: return "Pick your edits"
        case .save:
            if let frame = roll.outstanding { return frame.outcome == .failed ? "Download interrupted" : "Check the save" }
            if roll.differentCard { return "Card not matched" }
            if roll.matchedAfterLock { return "Card matched" }
            if roll.completedCheckDay != nil { return "Roll complete" }
            if pickCount == 0 { return "All 12 rejected" }
            return pickCount == 1 ? "One edit saved" : "\(pickCount) edits saved"
        }
    }

    private var explanation: String {
        switch roll.stage {
        case .copy:
            if !roll.copyingAllowed { return "Card A1 needed. Only \(12 - roll.verifiedCount) RAWs left to copy." }
            return roll.verifiedCount == 0 ? "Scan complete. All 12 originals are still on card A1." : "Muffly checks each RAW before moving on."
        case .previews:
            guard roll.canUpload else { return "Uploads paused. Restore Wi-Fi or allow cellular. All 12 originals are safe on this phone." }
            return "Small previews go to Dot over \(roll.wifi ? "Wi-Fi" : "cellular") in the background. Dot can ask for RAWs to see more."
        case .raws:
            guard roll.canUpload else { return "Restore Wi-Fi or allow cellular to resume Dot’s request. The first \(roll.rawSentCount) RAWs won’t be sent again." }
            return "After 12 previews, Dot added 4 alternatives for a closer look. No keeps or rejects yet."
        case .edit: return "Dot chose 6 of 10 RAWs to edit. Retry only the stalled edits. All 12 originals stay protected."
        case .choose: return "Dot edited 6 of 10 requested RAWs. Tap circles to keep. Locking flags the rest for camera deletion."
        case .save:
            if let frame = roll.outstanding {
                return frame.outcome == .failed ? "\(frame.number) has no save receipt. Its RAW stays protected, even if you reconnect." : "\(frame.number) downloaded. Its RAW stays protected until Photos verifies the edited copy."
            }
            if roll.differentCard { return "No cleanup on this card. Your decisions apply only to the original 12 RAWs on Sony card A1." }
            if roll.matchedAfterLock { return "All 12 originals match the locked roll. Nothing has been deleted from the camera or Muffly." }
            if let day = roll.completedCheckDay { return "Day \(day) check complete. All 12 RAWs remain on card A1 and in Muffly. Nothing was deleted." }
            return "Muffly still holds all 12 RAWs. Reconnect the same card to check camera deletion eligibility."
        }
    }

    private var metric: String {
        switch roll.stage {
        case .copy: "\(roll.verifiedCount) / 12"
        case .previews: "\(roll.previewCount) / 12"
        case .raws: "\(roll.rawSentCount) / \(roll.requested.count)"
        case .edit: "\(edits.count) / 6"
        case .choose: ""
        case .save: "\(roll.savedCount) / \(pickCount)"
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.system(size: 33, weight: .semibold, design: .serif)).tracking(-0.8)
                    .minimumScaleFactor(0.8).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if roll.stage == .choose {
                    Menu {
                        Picker("Sort edits", selection: $order) {
                            ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Label(order == .capture ? "Sort" : order == .rating ? "Rating" : "Newest", systemImage: "arrow.up.arrow.down")
                            .font(.subheadline.bold()).frame(minHeight: 44)
                    }.foregroundStyle(Ink.focus).accessibilityValue(order.rawValue)
                } else if !roll.locked || pickCount > 0 {
                    Text(metric).font(.system(.callout, design: .monospaced, weight: .bold)).foregroundStyle(Ink.focus)
                        .accessibilityLabel(roll.locked ? "Edits saved: \(metric)" : metric)
                }
            }
            Text(explanation).font(.subheadline).foregroundStyle(Ink.note).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Contact sheet

    private var requestSheet: some View {
        let first = roll.frames.filter { $0.consideration == .firstPass }
        return VStack(alignment: .leading, spacing: 18) {
            requestGroup("Initial request · 6", frames: first, across: 3)
            requestGroup("+ 4 alternatives", frames: alternatives, across: 4)
            HStack(spacing: 6) {
                ForEach(previewsOnly) { frame in printButton(frame, ratio: 1.12).frame(width: 66) }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Preview only").font(.subheadline.bold())
                    Text("All 12 protected until you lock").font(.footnote).foregroundStyle(Ink.note)
                }.padding(.leading, 8)
            }
        }
    }

    private func requestGroup(_ title: String, frames: [Frame], across: Int) -> some View {
        let sent = frames.filter(\.rawSent).count
        return VStack(spacing: 8) {
            HStack {
                Text(title).font(.subheadline.bold()).foregroundStyle(across == 4 ? Ink.focus : Ink.type)
                Spacer()
                Text("\(sent) sent · \(frames.count - sent) queued").font(.footnote).foregroundStyle(Ink.note)
            }
            LazyVGrid(columns: columns(across), spacing: 6) {
                ForEach(frames) { frame in
                    printButton(frame, ratio: across == 3 ? 1.58 : 1.22)
                        .overlay(alignment: .topTrailing) {
                            if frame.rawSent {
                                Text("RAW sent").font(.caption2.bold()).foregroundStyle(Color(red: 0.57, green: 0.95, blue: 0.75))
                                    .padding(.horizontal, 6).padding(.vertical, 4).background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4))
                                    .padding(6).allowsHitTesting(false)
                            }
                        }
                        .accessibilityValue(frame.rawSent ? "RAW sent" : "RAW queued")
                }
            }
        }
    }

    private var proofSheet: some View {
        LazyVGrid(columns: columns(3), spacing: 6) {
            ForEach(roll.frames) { frame in
                printButton(frame, ratio: 1.24)
                    .overlay(alignment: .bottomLeading) { status(frame) }
                    .overlay { if frame.work == .stalled { outline(Ink.caution) } }
            }
        }
    }

    @ViewBuilder private func status(_ frame: Frame) -> some View {
        if frame.work == .stalled {
            Button { roll.retryEdits([frame.id]) } label: {
                Label("Retry \(frame.number)", systemImage: "arrow.clockwise").font(.footnote.bold())
                    .frame(maxWidth: .infinity, minHeight: 44).foregroundStyle(Ink.black).background(Color(red: 1, green: 0.64, blue: 0.45))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
        } else {
            Group {
                switch frame.work {
                case .onCard: Text("On card")
                case .verified: Label(roll.stage == .copy ? "Verified" : "Queued", systemImage: roll.stage == .copy ? "checkmark" : "clock")
                case .previewSent: Label("Sent", systemImage: "checkmark")
                case .edited: Label("Edited", systemImage: "checkmark")
                case .noEdit: Text(frame.rawRequested ? "Alternative" : "Preview only")
                case .stalled: EmptyView()
                }
            }
            .font(.caption.bold()).foregroundStyle([.edited, .previewSent].contains(frame.work) || (roll.stage == .copy && frame.verified) ? Color(red: 0.57, green: 0.95, blue: 0.75) : .white)
            .padding(.horizontal, 7).padding(.vertical, 4).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 5))
            .padding(6).allowsHitTesting(false)
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(columns: columns(2), spacing: 8) {
                ForEach(edits) { frame in
                    let selected = roll.picks.contains(frame.id)
                    printButton(frame, ratio: 1.76)
                        .overlay { if selected { outline(Ink.yellow) } }
                        .overlay(alignment: .topTrailing) {
                            Button { roll.toggle(frame.id) } label: {
                                ZStack {
                                    Circle().fill(selected ? Ink.yellow : .black.opacity(0.48))
                                    if selected { Image(systemName: "checkmark").font(.headline.bold()).foregroundStyle(Ink.black) }
                                    else { Circle().strokeBorder(.white, lineWidth: 2) }
                                }.frame(width: 30, height: 30).frame(width: 48, height: 48).contentShape(Rectangle())
                            }
                            .accessibilityLabel(selected ? "Unselect \(frame.number)" : "Keep \(frame.number)")
                        }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("4 RAW alternatives")
                    Spacer()
                    Text("2 preview only")
                }.font(.subheadline.weight(.semibold)).foregroundStyle(Ink.note)
                HStack(spacing: 5) {
                    ForEach(alternatives) { printButton($0, ratio: 1.2) }
                    Divider().frame(height: 44).padding(.horizontal, 4)
                    ForEach(previewsOnly) { printButton($0, ratio: 1.2) }
                }
            }
        }
    }

    private func printButton(_ frame: Frame, ratio: CGFloat) -> some View {
        Button { panel = .frame(frame.id) } label: {
            PhotosWavePrint(id: frame.id).aspectRatio(ratio, contentMode: .fit)
                .saturation(frame.work == .onCard ? 0.42 : 1)
                .overlay { if frame.work == .onCard { Color.black.opacity(0.33) } }
                .overlay(alignment: .topLeading) {
                    Text(order == .rating && roll.stage == .choose && frame.work == .edited ? "\(frame.number) · \(frame.score)★" : frame.number)
                        .font(.system(.caption, design: .monospaced, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 3).background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4)).padding(6)
                }
                .clipShape(RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
        }
        .accessibilityLabel("Inspect frame \(frame.number)")
    }

    private func columns(_ count: Int) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: count == 2 ? 8 : 6), count: count)
    }
    private func thumbnails(_ frames: [Frame], count: Int) -> some View {
        LazyVGrid(columns: columns(count), spacing: 6) {
            ForEach(frames) { printButton($0, ratio: 1.25) }
        }
    }
    private func outline(_ color: Color) -> some View {
        RoundedRectangle(cornerRadius: 7).strokeBorder(color, lineWidth: 3).allowsHitTesting(false)
    }

    // MARK: Locked roll

    private var results: some View {
        VStack(alignment: .leading, spacing: 14) {
            if roll.matchedAfterLock {
                Label(roll.cameraPlan.count == 12 ? "12 camera RAWs eligible for deletion" : "Camera check · \(roll.cameraPlan.count) eligible for deletion · 1 protected", systemImage: "sdcard")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Ink.focus)
            }
            ForEach(roll.frames.reversed().filter { roll.picks.contains($0.id) }) { frame in
                Button { panel = .frame(frame.id) } label: {
                    HStack(spacing: 14) {
                        PhotosWavePrint(id: frame.id).frame(width: 124, height: 83).clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(frame.number)  \(frame.outcomeLabel)").font(.headline).foregroundStyle(frame.needsSave ? Ink.caution : Ink.safe)
                            Text(frame.receipt.map { "Receipt · \($0)" } ?? "No save receipt").font(.subheadline)
                            Text(frame.needsSave ? "RAW protected" : "Edit saved to Photos").font(.footnote).foregroundStyle(Ink.note)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(Ink.note)
                    }.contentShape(Rectangle())
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("\(rejected.count) rejected").font(.title3.bold())
                Text(roll.matchedAfterLock ? "Eligible for deletion on card A1. Still in Muffly." : "Marked for possible camera deletion on a matching reconnect.")
                    .font(.subheadline).foregroundStyle(Ink.note)
            }
            thumbnails(rejected, count: rejected.count == 6 || rejected.count > 10 ? 6 : 5)
        }
    }

    // MARK: Pinned next action

    private var summary: String {
        if empty { return "No real files will be changed" }
        switch roll.stage {
        case .copy: return "\(12 - roll.verifiedCount) left to copy"
        case .previews: return "\(12 - roll.previewCount) previews queued"
        case .raws: return "\(roll.requested.count - roll.rawSentCount) RAWs queued"
        case .edit: return "\(edits.count) ready · \(roll.stalled.count) stalled · 6 no edit"
        case .choose: return "\(pickCount) picked · \(12 - pickCount) unselected"
        case .save:
            let pending = pickCount - roll.savedCount
            return pending > 0 ? "\(roll.savedCount) saved · \(pending) held · \(rejected.count) rejected" : "\(roll.savedCount) saved  /  \(rejected.count) rejected"
        }
    }
    private var primary: PhotosWaveAction {
        switch roll.stage {
        case .copy:
            if roll.differentCard { return PhotosWaveAction(title: "Unplug different card") { roll.disconnect() } }
            if roll.source == nil { return PhotosWaveAction(title: empty ? "Connect Sony" : "Reconnect Sony") { roll.connect() } }
            return PhotosWaveAction(title: roll.verifiedCount == 0 ? "Copy 12 originals" : "Finish copying") { roll.advanceCopy() }
        case .previews, .raws:
            if !roll.canUpload { return PhotosWaveAction(title: "Upload settings") { panel = .tools } }
            if roll.stage == .previews { return PhotosWaveAction(title: "Finish previews") { roll.finishPreviews() } }
            return PhotosWaveAction(title: "Finish RAW uploads") { roll.finishRAWs() }
        case .edit:
            let label = roll.stalled.count == 1 ? "Retry edit \(roll.stalled[0].number)" : "Retry both edits"
            return PhotosWaveAction(title: label, symbol: "arrow.clockwise") { roll.retryEdits(Set(roll.stalled.map(\.id))) }
        case .choose: return PhotosWaveAction(title: "Review all 12") { panel = .decision }
        case .save:
            if let frame = roll.outstanding {
                if frame.outcome == .failed {
                    return PhotosWaveAction(title: "Retry download \(frame.number)", symbol: "arrow.clockwise") { roll.retrySave(frame.id) }
                }
                return PhotosWaveAction(title: "Verify save \(frame.number)", symbol: "checkmark.seal") { roll.verifySave(frame.id) }
            }
            if roll.differentCard { return PhotosWaveAction(title: "Unplug different card") { roll.disconnect() } }
            if roll.matchedAfterLock { return PhotosWaveAction(title: "Finish check & unplug", symbol: "checkmark") { roll.disconnect() } }
            if roll.completedCheckDay != nil {
                return PhotosWaveAction(title: "Replay simulation", symbol: "arrow.counterclockwise") { restarting = true }
            }
            if roll.day == 1 || roll.source != nil { return PhotosWaveAction(title: "Simulate next day", symbol: "sunrise") { roll.nextDay() } }
            return PhotosWaveAction(title: "Reconnect Sony") { roll.connect() }
        }
    }

    private func paceMenu(seconds: Int) -> some View {
        let eta = seconds < 60 ? "\(seconds)s" : "\(seconds / 60)m \(seconds % 60)s"
        let link = roll.wifi ? (roll.wifiPace == .travel ? "Travel Wi-Fi" : "Home LAN") : "Cellular"
        return Menu {
            if roll.wifi {
                Picker("Simulated Wi-Fi", selection: $roll.wifiPace) {
                    ForEach(PhotosWaveRoll.Pace.allCases, id: \.self) { pace in
                        Text("\(pace == .travel ? "Travel Wi-Fi" : "Home LAN") · \(pace.rawValue) Mbps").tag(pace)
                    }
                }
            }
            Button("Upload settings") { panel = .tools }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(link) · \(roll.megabitsLeft / 8) MB remaining").font(.caption.weight(.medium))
                    .foregroundStyle(roll.wifi ? Ink.note : Ink.caution)
                HStack(spacing: 5) {
                    Text("\(roll.mbps) Mbps · ~\(eta) left").monospacedDigit()
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }.font(.subheadline.weight(.semibold)).foregroundStyle(Ink.focus)
            }.frame(minHeight: 44)
        }.accessibilityHint("Change simulated upload speed")
    }

    private var actionTray: some View {
        VStack(spacing: roll.transferring ? 4 : 12) {
            HStack {
                if let seconds = roll.secondsLeft { paceMenu(seconds: seconds) }
                else { Text(summary).font(.subheadline.weight(.semibold)).monospacedDigit() }
                Spacer(minLength: 4)
                if roll.transferring {
                    Toggle("Keep awake", isOn: $roll.keepAwake)
                        .font(.subheadline.weight(.medium)).tint(Ink.focus).fixedSize().frame(minHeight: 44)
                        .accessibilityHint("Simulate keeping the screen awake during transfers only")
                } else if roll.locked || roll.stage == .choose {
                    Label("DAY \(roll.day) · \(roll.locked ? "LOCKED" : "DRAFT")", systemImage: roll.locked ? "lock.fill" : "lock.open")
                        .font(.system(.caption, design: .monospaced, weight: .semibold)).foregroundStyle(Ink.note)
                } else {
                    Text("SIM · DAY \(roll.day)").font(.system(.caption, design: .monospaced, weight: .semibold)).foregroundStyle(Ink.note)
                }
            }
            primary
        }
        .padding(.horizontal, 20).padding(.top, roll.transferring ? 4 : 14).padding(.bottom, 14)
        .background(Ink.panel.ignoresSafeArea(edges: .bottom))
    }
}

struct PhotosWaveAction: View {
    let title: String
    var symbol = "arrow.right"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) { Text(title); Image(systemName: symbol) }
                .font(.headline).foregroundStyle(Ink.black).frame(maxWidth: .infinity, minHeight: 54)
                .background(Ink.yellow, in: RoundedRectangle(cornerRadius: 16)).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
