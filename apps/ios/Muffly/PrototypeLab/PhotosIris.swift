import SwiftUI

/// Proof — an interactive contact sheet for the Prototype Lab. Everything is simulated.
struct PhotosIris: View {
    private typealias Roll = PhotosIrisRoll
    private enum Page: Hashable { case batch, options, inventory, inspect(Int), lock }
    private enum Ordering: String, CaseIterable { case frame = "Frame", score = "Highest rated", pending = "Pending first" }

    @State private var roll = Roll()
    @State private var page = Page.batch
    @State private var order = Ordering.frame
    @State private var focus = 1
    @State private var revising = false
    @State private var reset = false
    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }
    private var paper: Color { dark ? Color(white: 0.055) : Color(red: 0.976, green: 0.968, blue: 0.943) }
    private var tile: Color { .primary.opacity(dark ? 0.085 : 0.066) }
    private let gold = Color(red: 1, green: 0.705, blue: 0.36)
    private var ink: Color { dark ? gold : Color(red: 0.53, green: 0.22, blue: 0.025) }
    private var safe: Color {
        dark ? Color(red: 0.43, green: 0.86, blue: 0.74) : Color(red: 0.015, green: 0.4, blue: 0.32)
    }

    private var choosing: Bool { roll.phase == .choose && (!roll.ready || revising) }
    private var blocked: Bool {
        !roll.online && [.upload, .rawUpload, .editing, .stalled, .choose].contains(roll.phase)
    }
    private var orderIDs: [Int] {
        switch order {
        case .frame: Roll.shortlist
        case .score: Roll.shortlist.sorted { rating($0) > rating($1) }
        case .pending: roll.undecided + Roll.shortlist.filter { roll.decisions[$0] != nil }
        }
    }
    private func rating(_ id: Int) -> Int { [91, 86, 96, 81, 88, 82][id - 1] }

    private var labStep: LabScreen {
        if case .inspect = page { return .photo }
        if page == .lock || page == .inventory { return .review }
        return switch roll.phase {
        case .start: .source
        case .scan, .copy, .upload: .importing
        case .rawUpload: .shortlist
        case .editing, .stalled: .processing
        case .choose: .review
        case .locked: roll.missing.isEmpty ? .done : .results
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if page == .batch { track }
            GeometryReader { space in
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        switch page {
                        case .options: options
                        case .lock: lockReview
                        case .inspect(let id): inspector(id)
                        case .inventory:
                            heading("All originals", "01–06 edited · 07–10 alternate RAWs · 11–12 previews only. All 12 are protected.")
                            grid(space.size.height)
                        case .batch:
                            if roll.phase == .start {
                                welcome
                            } else if choosing && !roll.wrongCard {
                                review(space.size.height)
                            } else {
                                heading(headline, message)
                                grid(space.size.height)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .id(page)
            }
            VStack(spacing: 4) { controls }
                .padding(.bottom, 12)
        }
        .padding(.horizontal, 19)
        .background(paper)
        .labScreen(labStep)
        .tint(ink)
        .buttonStyle(.plain)
        .confirmationDialog("Restart this sample and clear its decisions?", isPresented: $reset, titleVisibility: .visible) {
            Button("Reset sample", role: .destructive) {
                page = .batch
                focus = 1
                order = .frame
                revising = false
                roll = Roll()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if page == .batch {
                VStack(alignment: .leading, spacing: 1) {
                    Text("SONY  /  A").foregroundStyle(ink).font(.system(.footnote, design: .monospaced, weight: .bold))
                    Text("Sample • Day \(roll.day)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if roll.connected != nil {
                    Label(roll.wrongCard ? "Card mismatch" : roll.needsCable ? "Keep plugged in" : "Safe to unplug",
                          systemImage: roll.wrongCard ? "exclamationmark.triangle" : roll.needsCable ? "cable.connector" : "checkmark.circle.fill")
                        .foregroundStyle(roll.wrongCard || roll.needsCable ? ink : safe)
                } else {
                    Label("Unplugged", systemImage: "cable.connector.slash").foregroundStyle(.secondary)
                }
                Button { page = .options } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                        .background(tile, in: Circle())
                }.accessibilityLabel("Sample options")
            } else {
                Button { page = .batch } label: {
                    Label("Back", systemImage: "chevron.left").frame(height: 44)
                }.accessibilityLabel("Back to batch")
                Spacer()
                if roll.connected != nil && roll.needsCable {
                    Label("Keep plugged in", systemImage: "cable.connector").foregroundStyle(ink)
                } else {
                    Text("SAMPLE   /   DAY \(roll.day)").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
            }
        }
        .font(.subheadline.weight(.semibold))
        .padding(.vertical, 8)
    }

    private var track: some View {
        let sent = (roll.uploaded.count + roll.rawSent.count) * 12 / (Roll.originals.count + Roll.requests.count)
        let choices = roll.phase == .locked ? 12 : roll.decisions.count * 12 / (Roll.shortlist.count + 1)
        let progress = [roll.verified.count, sent, roll.edited.count * 2, choices,
                        roll.phase == .locked ? (roll.missing.isEmpty ? 12 : 12 * roll.receipts.count / roll.keeps.count) : 0]
        let active = progress.firstIndex(where: { $0 < 12 }) ?? 5
        return HStack(spacing: 5) {
            ForEach(Array(["Copy", "Upload", "Edit", "Choose", "Save"].enumerated()), id: \.offset) { index, name in
                VStack(alignment: .leading, spacing: 6) {
                    GeometryReader { area in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(index == active ? ink.opacity(0.4) : tile)
                            Rectangle().fill(progress[index] == 12 ? safe : ink)
                                .frame(width: area.size.width * CGFloat(progress[index]) / 12)
                        }
                    }.frame(height: 4).clipShape(Capsule())
                    Text(name).font(.caption.weight(.semibold)).foregroundStyle(index == active ? .primary : .secondary)
                }
            }
        }
        .padding(.vertical, 5)
    }

    private func heading(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(.largeTitle, design: .serif, weight: .bold)).minimumScaleFactor(0.8)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var welcome: some View {
        heading("Connect your Sony", "Muffly holds the RAWs while you choose edits. Try a sample import without touching your camera or Photos.")
        ZStack {
            ForEach(0..<3) { i in
                VStack(spacing: 8) {
                    PhotosIrisScene(id: [2, 3, 1][i]).aspectRatio(1.45, contentMode: .fit)
                    HStack {
                        Text("0\([2, 3, 1][i])")
                        Spacer()
                        Text("SONY  /  RAW")
                    }
                    .font(.system(.caption2, design: .monospaced, weight: .semibold))
                    .foregroundStyle(gold)
                }
                .padding(9)
                .background(Color(white: 0.105), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.22), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 7)
                .frame(maxWidth: 260)
                .rotationEffect(.degrees([Double(-11), 9, -2][i]))
                .offset(x: [-39, 35, 0][i], y: [-38, -19, 14][i])
            }
        }
        .padding(.top, 65)
        .padding(.bottom, 35)
        .frame(maxWidth: .infinity)
        Label("12 sample RAWs  ·  No files will be deleted", systemImage: "lock.shield")
            .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
    }

    private var headline: String {
        if roll.wrongCard { return "Card doesn’t match" }
        if roll.needsCable && roll.connected == nil { return "Import paused" }
        if blocked && !choosing { return "Waiting for Wi-Fi" }
        switch roll.phase {
        case .start: return "Connect your Sony"
        case .scan: return "12 RAWs found"
        case .copy: return "Copying originals"
        case .upload: return "Uploading previews"
        case .rawUpload: return "10 RAWs requested"
        case .editing: return "Editing 6 photos"
        case .stalled: return roll.failures.count == 1 ? "1 edit stalled" : "2 edits stalled"
        case .choose: return "\(roll.keeps.count) to keep, \(roll.rejects.count) to reject"
        case .locked:
            if let id = roll.missing.first { return "Edit \(Roll.number(id)) didn’t save" }
            if roll.confirmedCard { return "12 originals matched" }
            if roll.keeps.isEmpty { return "12 rejects recorded" }
            return "\(roll.receipts.count) \(roll.receipts.count == 1 ? "edit" : "edits") saved"
        }
    }

    private var message: String {
        if roll.wrongCard { return "No files cleared. Reconnect Sony A with the same 12 originals to resume." }
        if roll.needsCable && roll.connected == nil {
            return "\(roll.verified.count) verified in Muffly. Reconnect the same card to copy the other \(12 - roll.verified.count)."
        }
        if blocked && !choosing { return "All 12 RAWs are safe. Restore Wi-Fi or allow cellular in sample options." }
        switch roll.phase {
        case .start: return ""
        case .scan: return "Scan complete. The only copies are on your card."
        case .copy: return "\(roll.verified.count) of 12 verified in Muffly. Keep the camera attached until all 12 are checked."
        case .upload: return "All 12 RAWs verified. \(roll.uploaded.count) of 12 previews sent in the background over \(roll.wifi ? "Wi-Fi" : "cellular")."
        case .rawUpload: return "Dot asked for a closer look after 12 previews. \(roll.rawSent.count) of 10 RAWs sent. You choose what to keep."
        case .editing: return "Dot chose 6 of 10 RAWs for edits. 07–10 are alternates, 11–12 previews only. All 12 stay protected."
        case .stalled: return "\(roll.edited.count) of 6 finished. Tap a stalled frame to retry it alone. All 12 RAWs are protected."
        case .choose: return "Check your choices, including 07–12 outside the shortlist. All originals are still protected."
        case .locked:
            if let id = roll.missing.first {
                let detail = roll.confirmedCard ? "11 eligible for cleanup." : "\(roll.receipts.count) of \(roll.keeps.count) saves verified."
                return "\(detail) RAW \(Roll.number(id)) stays protected until its edit is saved."
            }
            if roll.confirmedCard { return "\(roll.receipts.count) saved · \(roll.rejects.count) rejected. All 12 eligible for cleanup. Nothing deleted." }
            return "\(roll.rejects.count) rejected. Match the card again to check cleanup eligibility. Nothing deleted."
        }
    }

    private func grid(_ height: CGFloat) -> some View {
        let thumb = max(54, min(86, (height - 127) / 4 - 31))
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 3), spacing: 7) {
            ForEach(Roll.originals, id: \.self) { id in
                let state = status(id)
                let attention = roll.failures.contains(id) || roll.missing.contains(id)
                Button { page = .inspect(id) } label: {
                    VStack(spacing: 0) {
                        ZStack {
                            if roll.verified.contains(id) {
                                PhotosIrisScene(id: id)
                                    .saturation(state == "Rejected" || state == "Held" ? 0.2 : 1)
                                    .opacity(state == "Rejected" ? 0.63 : 1)
                            } else {
                                Text("RAW").font(.system(.footnote, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            if attention {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.title3).foregroundStyle(.black)
                                    .frame(width: 38, height: 38).background(gold, in: Circle())
                            }
                        }
                        .frame(maxWidth: .infinity).frame(height: thumb)
                        HStack(spacing: 2) {
                            Text(Roll.number(id)).font(.system(.caption, design: .monospaced, weight: .semibold)).foregroundStyle(ink)
                            Spacer(minLength: 1)
                            Text(state).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                                .foregroundStyle(attention ? ink : state == "Saved" || state == "Verified" ? safe : Color.primary)
                        }
                        .padding(.horizontal, 6).frame(height: 24)
                    }
                    .background(tile)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ink, lineWidth: attention ? 2 : 0))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Frame \(Roll.number(id)), \(state)")
                .accessibilityIdentifier("proof-frame-\(id)")
            }
        }
    }

    private func status(_ id: Int) -> String {
        guard roll.verified.contains(id) else { return "On card" }
        switch roll.phase {
        case .upload: return roll.uploaded.contains(id) ? "Sent" : "Queued"
        case .rawUpload:
            if !Roll.requests.contains(id) { return "Preview" }
            return roll.rawSent.contains(id) ? "RAW sent" : "Requested"
        case .editing: return Roll.shortlist.contains(id) ? "Editing" : id <= 10 ? "Alternate" : "Preview"
        case .stalled: return roll.failures.contains(id) ? "Stalled" : roll.edited.contains(id) ? "Ready" : id <= 10 ? "Alternate" : "Preview"
        case .choose:
            if let choice = roll.decisions[id] { return choice == .keep ? "Keep" : "Reject" }
            return Roll.shortlist.contains(id) ? "Pending" : roll.ready ? "Reject" : "Held"
        case .locked:
            if roll.missing.contains(id) { return "Protected" }
            return roll.receipts[id] != nil ? "Saved" : "Rejected"
        default: return "Verified"
        }
    }

    private func review(_ height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            heading("Choose your edits", "\(roll.undecided.count) pending  ·  \(roll.keeps.count) to keep  ·  Nothing locked")
            PhotosIrisScene(id: focus)
                .frame(height: min(283, max(172, height - 246)))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel("Edit \(Roll.number(focus))")
            HStack {
                Text("EDIT \(Roll.number(focus))").font(.system(.subheadline, design: .monospaced, weight: .bold)).foregroundStyle(ink)
                Text("\(rating(focus) / 10).\(rating(focus) % 10)/10").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Picker("Sort edits", selection: $order) {
                        ForEach(Ordering.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Label(order.rawValue, systemImage: "arrow.up.arrow.down").font(.subheadline.weight(.medium)).frame(height: 44)
                }
                .accessibilityLabel("Sort edits")
            }
            HStack(spacing: 7) {
                ForEach(orderIDs, id: \.self) { id in
                    let mark = roll.decisions[id]
                    Button { focus = id } label: {
                        VStack(spacing: 5) {
                            PhotosIrisScene(id: id)
                                .frame(height: 49)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .padding(2)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ink, lineWidth: id == focus ? 2 : 0))
                                .opacity(mark == .reject && id != focus ? 0.58 : 1)
                            HStack(spacing: 3) {
                                if let mark { Image(systemName: mark == .keep ? "checkmark" : "xmark") }
                                Text(Roll.number(id))
                            }
                            .font(.system(.caption, design: .monospaced, weight: .bold))
                            .foregroundStyle(mark == .keep ? safe : id == focus ? ink : .secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Edit \(Roll.number(id)), \(status(id))")
                    .accessibilityIdentifier("proof-edit-\(id)")
                    .accessibilityAddTraits(id == focus ? .isSelected : [])
                }
            }
        }
    }

    private func choose(_ choice: Roll.Decision) {
        let ids = orderIDs
        roll.mark(focus, choice)
        revising = false
        if let current = ids.firstIndex(of: focus) {
            let cycle = ids.dropFirst(current + 1) + ids.prefix(current)
            if let next = cycle.first(where: { roll.decisions[$0] == nil }) { focus = next }
        }
    }

    private func lockFrames(_ frames: [Int]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 6), spacing: 5) {
            ForEach(frames, id: \.self) { id in
                PhotosIrisScene(id: id)
                    .frame(height: 47)
                    .overlay(alignment: .bottomLeading) {
                        Text(Roll.number(id))
                            .font(.system(.caption, design: .monospaced, weight: .bold))
                            .foregroundStyle(.white).padding(3).background(.black.opacity(0.72))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
        }
    }

    @ViewBuilder private var lockReview: some View {
        heading("Lock these choices?", "This is the last chance to change your picks. The sample never deletes files.")
        rule("\(roll.keeps.count) \(roll.keeps.count == 1 ? "edit" : "edits") to save", "arrow.down.to.line", safe)
        if !roll.keeps.isEmpty {
            lockFrames(roll.keeps)
            Text("Each edit downloads to Photos. Its RAW stays protected until the save is verified.")
        }
        Divider()
        rule("\(roll.rejects.count) originals to reject", "xmark.circle", ink)
        lockFrames(roll.rejects)
        Text("Includes 07–10 (alternate RAWs) and 11–12 (previews only). No edits will be saved for these frames.")
        Divider()
        Label("On a matching reconnect, rejected RAWs and RAWs with verified edits can be marked for camera deletion.", systemImage: "camera")
            .font(.subheadline.weight(.medium))
    }

    private func rule(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label(text, systemImage: symbol).font(.headline).foregroundStyle(color)
    }

    @ViewBuilder private func inspector(_ id: Int) -> some View {
        heading("Frame \(Roll.number(id))", "DSC000\(Roll.number(id)).ARW  ·  Sony A  ·  \(status(id))")
        if roll.verified.contains(id) {
            PhotosIrisScene(id: id).aspectRatio(1.5, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 9))
            rule("RAW verified in Muffly", "checkmark.shield.fill", safe)
            if roll.uploaded.contains(id) { rule("Preview received", "checkmark", safe) }
            if roll.rawSent.contains(id) {
                rule(id <= 6 ? "RAW sent to Dot" : "Alternate RAW sent to Dot", "arrow.up.circle", safe)
            } else if roll.phase == .rawUpload && Roll.requests.contains(id) {
                rule("RAW requested for consideration", "clock", ink)
            } else if roll.uploaded.count == 12 {
                rule("Preview only · RAW stayed in Muffly", "lock", safe)
            }
            if roll.phase == .locked {
                if let receipt = roll.receipts[id] {
                    rule("Photos receipt \(receipt)", "checkmark.circle.fill", safe)
                } else if roll.keeps.contains(id) {
                    rule("Save failed · RAW protected", "lock.fill", ink)
                    Text("The edit downloaded. Retry the save without downloading it again.")
                } else {
                    rule("Rejected at lock", "xmark.circle", ink)
                    Text(Roll.shortlist.contains(id) ? "You rejected this edit." : "You confirmed rejection of this unedited original at lock.")
                }
                Divider()
                if roll.eligible(id) {
                    Text("Card and file match. Eligible for camera deletion. No files removed.")
                } else {
                    Text(roll.missing.contains(id) ? "No receipt. Camera deletion is blocked." : "Camera deletion is blocked until the same card and file match again.")
                }
            } else {
                if roll.failures.contains(id) { rule("Edit stalled", "exclamationmark.triangle", ink) }
                if roll.edited.contains(id) { rule("Edit ready", "checkmark", safe) }
                if id > 6 && roll.rawSent.count == 10 { Text("Dot made no edit. Locking will reject this original.") }
                Text("No decision locked. This original is protected.")
            }
        } else {
            rule("Original still on card", "sdcard", ink)
            if roll.connected == nil { Text("Reconnect the same camera to finish copying.") }
        }
    }

    @ViewBuilder private var options: some View {
        heading("Sample options", "Change the simulated connection, reopen the roll or inspect its history.")
        Toggle("Wi-Fi available", isOn: $roll.wifi).frame(minHeight: 44)
        Toggle("Allow cellular uploads", isOn: $roll.cellular).frame(minHeight: 44)
        if roll.wifi {
            Picker("Sample speed", selection: $roll.fastWiFi) {
                Text("Away · 20 Mbps").tag(false)
                Text("Home · 200 Mbps").tag(true)
            }.pickerStyle(.segmented).accessibilityIdentifier("proof-speed")
        }
        Toggle("Keep screen awake during import", isOn: $roll.keepAwake).frame(minHeight: 44)
        Text("Simulated only. Each RAW is 40 MB. Device settings stay unchanged.").font(.footnote).foregroundStyle(.secondary)
        Divider()
        action("Next day · reopen sample", "moon.stars") { nextDay() }
        if roll.phase != .start {
            action(roll.connected == nil ? "Reconnect Sony A" : "Simulate unplug", "cable.connector") {
                if roll.connected == nil { roll.connect() } else { roll.unplug() }
                page = .batch
            }
            action("Try another card", "sdcard") {
                roll.connect(Roll.Card(id: "B"))
                page = .batch
            }
        }
        action("Reset sample", "arrow.counterclockwise") { reset = true }
        Divider()
        Text("Activity").font(.headline)
        if roll.log.isEmpty { Text("No transfers yet.").foregroundStyle(.secondary) }
        ForEach(roll.log.indices.reversed(), id: \.self) { index in
            Text(roll.log[index]).font(.subheadline)
        }
    }

    @ViewBuilder private var controls: some View {
        switch page {
        case .options, .inventory: action("Back to roll", "arrow.left", primary: true) { page = .batch }
        case .inspect(let id):
            if roll.failures.contains(id) {
                action("Retry edit \(Roll.number(id))", "arrow.clockwise", primary: true) {
                    roll.retryEdits([id])
                    page = .batch
                }.disabled(!roll.online)
            } else if roll.missing.contains(id) {
                action("Retry save \(Roll.number(id))", "arrow.clockwise", primary: true) {
                    roll.retrySave(id)
                }
            } else if roll.phase == .choose && Roll.shortlist.contains(id) {
                action("Review edit \(Roll.number(id))", "photo", primary: true) {
                    focus = id
                    revising = true
                    page = .batch
                }
            } else {
                action("Back to roll", "arrow.left", primary: true) { page = .batch }
            }
        case .lock:
            action("Change choices", "arrow.uturn.backward") { page = .batch; revising = true }
            action("Lock \(roll.keeps.count) \(roll.keeps.count == 1 ? "keep" : "keeps") & \(roll.rejects.count) rejects", "lock.fill", primary: true) {
                roll.lock()
                page = .batch
            }
        case .batch:
            if roll.wrongCard || roll.needsCable && roll.connected == nil {
                action(roll.phase == .start ? "Connect sample camera" : "Reconnect Sony A", "cable.connector", primary: true) {
                    roll.connect()
                }
            } else if blocked && !choosing {
                action("Change sample network", "wifi", primary: true) { page = .options }
            } else {
                batchActions
            }
        }
    }

    @ViewBuilder private var batchActions: some View {
        switch roll.phase {
        case .start: EmptyView()
        case .scan, .copy, .upload, .rawUpload, .editing:
            if let seconds = roll.rawSecondsLeft {
                let eta = seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
                action("\(roll.mbps) Mbps · ~\(eta) left · \(roll.keepAwake ? "Awake" : "Auto-lock")", "slider.horizontal.3") { page = .options }
            } else if roll.needsCable {
                HStack {
                    action("Test unplug", "cable.connector.slash") { roll.unplug() }
                    action(roll.keepAwake ? "Awake · On" : "Awake · Off", roll.keepAwake ? "sun.max.fill" : "sun.max") {
                        roll.keepAwake.toggle()
                    }.accessibilityAddTraits(roll.keepAwake ? .isSelected : [])
                }
            } else if roll.connected != nil {
                action("Unplug camera", "cable.connector") { roll.unplug() }
            }
            action(advanceTitle, "forward.end.fill", primary: true) { roll.advance() }
        case .stalled:
            action("Retry all stalled (\(roll.failures.count))", "arrow.clockwise", primary: true) { roll.retryEdits(roll.failures) }
        case .choose where choosing:
            if roll.ready {
                action("Finish changes", "arrow.right") { revising = false }
            } else {
                action("Inspect all 12 originals", "square.grid.3x3") { page = .inventory }
            }
            HStack(spacing: 10) {
                action("Reject", "xmark", secondary: true) { choose(.reject) }
                action("Keep", "checkmark", primary: true) { choose(.keep) }
            }
        case .choose:
            action("Change choices", "pencil") { revising = true }
            action("Review before locking", "arrow.right", primary: true) { page = .lock }
        case .locked:
            if let id = roll.missing.first {
                if roll.day == 1 {
                    action("Try next day", "moon.stars") { nextDay() }
                } else if !roll.confirmedCard {
                    action("Reconnect Sony A", "cable.connector") { roll.connect() }
                }
                action("Retry save \(Roll.number(id))", "arrow.clockwise", primary: true) { roll.retrySave(id) }
            } else if roll.confirmedCard {
                action("Reset sample", "arrow.counterclockwise") { reset = true }
                action("Unplug camera", "cable.connector", primary: true) { roll.unplug() }
            } else if roll.day == 1 {
                action("Check card now", "sdcard") { roll.connect() }
                action("Try next day", "moon.stars", primary: true) { nextDay() }
            } else {
                action("Reconnect Sony A", "cable.connector", primary: true) { roll.connect() }
            }
        }
    }

    private var advanceTitle: String {
        switch roll.phase {
        case .scan: "Copy 12 originals"
        case .copy: "Finish sample copy"
        case .upload: "Finish preview upload"
        case .rawUpload: "Finish RAW upload"
        default: "Show edit results"
        }
    }

    private func nextDay() {
        roll.nextDay()
        page = .batch
    }

    private func action(_ text: String, _ symbol: String, primary: Bool = false, secondary: Bool = false,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(text, systemImage: symbol)
                .font(primary || secondary ? .headline : .subheadline.weight(.medium))
                .foregroundStyle(primary ? .black : Color.primary)
                .frame(maxWidth: .infinity, minHeight: primary || secondary ? 54 : 44, alignment: page == .options && !primary ? .leading : .center)
                .background(primary ? gold : secondary ? tile : .clear, in: RoundedRectangle(cornerRadius: 17))
                .contentShape(Rectangle())
        }
        .accessibilityLabel(text)
    }
}

/// Four different framings of each of the three illustrations in the existing sample bundle.
private struct PhotosIrisScene: View {
    let id: Int
    private static let scenes = ["Sailboat", "Peaks", "Tuscany"].map { UIImage(named: $0 + ".jpg") }
    var body: some View {
        let framing = (id - 1) / 3
        let position: UnitPoint = [.center, .center, .topLeading, .bottomTrailing][framing]
        GeometryReader { area in
            if let sample = Self.scenes[(id - 1) % 3] {
                Image(uiImage: sample)
                    .resizable().scaledToFill()
                    .frame(width: area.size.width, height: area.size.height)
                    .scaleEffect([1, 1.65, 2.1, 1.9][framing], anchor: position)
                    .clipped()
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}
