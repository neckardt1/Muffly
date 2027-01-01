import SwiftUI

/// Strata: the whole roll as strips on one board, from the camera to your final decision.
///
/// Top answers "can I unplug?", the board answers "how far is each photo?", the bottom answers "whose turn is it?".
/// Dot asks for many RAWs to compare. That only makes a strip longer. Only the owner's lock lets one cross the line.
/// Those three never move. Everything here is simulated: no account, network, camera or Photos access.
struct PhotosCedar: View {
    @State private var model = PhotosCedarModel()
    @State private var showsDetails = false
    private let boardGap: CGFloat = 12

    private var labStep: LabScreen {
        if model.open != nil { return .photo }
        if model.mode != .board { return .review }
        return switch model.roll.stage {
        case .empty: .source
        case .reading, .copying, .interrupted, .uploading, .offline: .importing
        case .curating, .sending, .waiting, .comparing: .shortlist
        case .editing, .stalled: .processing
        case .choosing, .picked: .review
        case .saving, .unsaved, .cleanup, .clearing: .results
        case .done, .finished: .done
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            CameraStatus(cable: model.cable) { showsDetails = true }
            PhotosCedarBoard(model: model, cableRoom: boardGap + 2).padding(.top, boardGap).zIndex(1)
            PromptPanel(prompt: model.prompt, topic: model.topic, includesSaved: $model.includesSaved, keepsAwake: $model.keepsAwake.animation()) { action in
                if action == .details { showsDetails = true } else { animate { model.perform(action) } }
            }
            .padding(.horizontal, -4).padding(.top, 10)
            EventRow(model: model) { event in animate { model.perform(event) } }.padding(.top, 8)
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 4)
        .opacity(model.roll.isAsleep ? 0 : 1).animation(nil, value: model.roll.isAsleep)
        .background(PhotosCedarInk.ground.ignoresSafeArea())
        .overlay { // Wakes without a fade, which would swallow a quick next tap.
            if model.roll.isAsleep { SleepingScreen(copied: model.roll.verifiedCount) { model.wakeScreen() }.transition(.identity) }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .task { await model.loadArt() }
        .opacity(showsDetails ? 0 : 1)
        .allowsHitTesting(!showsDetails)
        .accessibilityHidden(showsDetails)
        .overlay {
            if showsDetails { PhotosCedarDetails(model: model) { showsDetails = false } }
        }
        .modifier(Haptics(lockedAt: model.roll.lockedAt, isFree: model.cable.lamp == .clear,
                          stuck: model.roll.stalled.count + model.roll.unsaved.count))
        .labScreen(labStep)
    }

    private func animate(_ change: () -> Void) { withAnimation(.smooth(duration: 0.42), change) }
}

/// One tap each for "locked", "safe to unplug" and "something is stuck".
private struct Haptics: ViewModifier {
    let lockedAt: Int?
    let isFree: Bool
    let stuck: Int

    func body(content: Content) -> some View {
        content
            .sensoryFeedback(.success, trigger: lockedAt) { (_: Int?, now: Int?) -> Bool in now != nil }
            .sensoryFeedback(.success, trigger: isFree) { (_: Bool, now: Bool) -> Bool in now }
            .sensoryFeedback(.warning, trigger: stuck) { (before: Int, now: Int) -> Bool in now > before }
    }
}

/// The camera tile is the lamp: lit amber while the card is in use, green once the cable is free.
private struct CameraStatus: View {
    let cable: PhotosCedarCable
    let showDetails: () -> Void

    private var lamp: Color? {
        switch cable.lamp {
        case .busy: Color(red: 1, green: 0.69, blue: 0.18)
        case .clear: Color(red: 0.34, green: 0.84, blue: 0.56)
        case .off, .needed: nil
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: cable.lamp == .needed ? "camera.badge.ellipsis" : "camera.fill")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(lamp == nil ? PhotosCedarInk.text : .black)
                .frame(width: 48, height: 48)
                .background(lamp ?? PhotosCedarInk.panel, in: .rect(cornerRadius: 14))
                .overlay {
                    if cable.lamp == .needed {
                        RoundedRectangle(cornerRadius: 14).strokeBorder(PhotosCedarInk.risk, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                    }
                }
                .shadow(color: (lamp ?? .clear).opacity(0.55), radius: 13)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(cable.title).font(.title2.weight(.semibold)).foregroundStyle(PhotosCedarInk.text)
                    .accessibilityIdentifier("strata.cable")
                Text(cable.text).font(.subheadline).foregroundStyle(PhotosCedarInk.dim)
                    .accessibilityIdentifier("strata.cable.why")
            }
            .lineLimit(1).minimumScaleFactor(0.8).contentTransition(.identity).id(cable.title).transition(.photosCedarSwap)
            Spacer(minLength: 0)
            Button(action: showDetails) {
                Image(systemName: "list.bullet").font(.system(size: 16, weight: .semibold)).foregroundStyle(PhotosCedarInk.text)
                    .frame(width: 44, height: 44).background(PhotosCedarInk.lane, in: .circle)
            }
            .buttonStyle(.plain).accessibilityLabel("Transfers and log").accessibilityIdentifier("strata.details")
        }
        .frame(height: 50)
    }
}

/// Always the same size in the same place. Filled when it is your turn, bare when it isn't.
private struct PromptPanel: View {
    let prompt: PhotosCedarPrompt
    let topic: String
    @Binding var includesSaved: Bool
    @Binding var keepsAwake: Bool
    let act: (PhotosCedarPrompt.Action) -> Void

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            words.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).id(topic).transition(.photosCedarSwap)
            if prompt.offersAwake {
                Button { keepsAwake.toggle() } label: { // The whole row, not only the switch.
                    Toggle("Keep screen awake", isOn: $keepsAwake).font(.headline).foregroundStyle(PhotosCedarInk.text).tint(PhotosCedarInk.good)
                        .allowsHitTesting(false).padding(.leading, 15).padding(.trailing, 10).frame(height: 48)
                        .background(PhotosCedarInk.lane, in: .rect(cornerRadius: 16)).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityRepresentation { Toggle("Keep screen awake", isOn: $keepsAwake) }
                .accessibilityIdentifier("strata.awake").transition(.photosCedarSwap)
            }
            if prompt.secondary != nil || prompt.primary != nil {
                HStack(spacing: 10) {
                    if let choice = prompt.secondary { button(choice, isMain: false).accessibilityIdentifier("strata.secondary") }
                    if let choice = prompt.primary { button(choice, isMain: true).accessibilityIdentifier("strata.primary") }
                }
                .id([prompt.secondary?.action, prompt.primary?.action]).transition(.photosCedarSwap)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12).frame(height: 168)
        .overlay(alignment: .top) { if let progress = prompt.progress { ProgressBar(value: progress).padding(.horizontal, 16).transition(.photosCedarSwap) } }
        .background(PhotosCedarInk.panel.opacity(prompt.isYours ? 1 : 0), in: .rect(cornerRadius: 26))
        .contentTransition(.identity)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(prompt.label).font(.footnote.weight(.semibold)).monospacedDigit()
                .foregroundStyle(prompt.isYours ? PhotosCedarInk.text : PhotosCedarInk.dim).accessibilityIdentifier("strata.turn")
            Text(prompt.title).font(.title3.weight(.semibold)).foregroundStyle(PhotosCedarInk.text)
                .lineLimit(1).minimumScaleFactor(0.75).padding(.top, 2).accessibilityIdentifier("strata.prompt")
            Text(prompt.text).font(.subheadline).foregroundStyle(PhotosCedarInk.dim).monospacedDigit()
                .lineLimit(prompt.offersSaved ? 1 : 2).minimumScaleFactor(0.85).padding(.top, 2).accessibilityIdentifier("strata.prompt.why")
            if prompt.offersSaved {
                Button { includesSaved.toggle() } label: {
                    Label("Also delete the saved originals", systemImage: includesSaved ? "checkmark.circle.fill" : "circle")
                        .font(.subheadline.weight(.medium)).foregroundStyle(PhotosCedarInk.text).frame(height: 30).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityAddTraits(includesSaved ? .isSelected : []).accessibilityIdentifier("strata.includeSaved")
            }
        }
    }

    private func button(_ choice: PhotosCedarPrompt.Choice, isMain: Bool) -> some View {
        let fill = isMain ? PhotosCedarInk.text : PhotosCedarInk.lane
        return Button { act(choice.action) } label: {
            HStack(spacing: 7) {
                if let icon = choice.icon { Image(systemName: icon).font(.system(size: 15, weight: .bold)) }
                Text(choice.label).lineLimit(1).minimumScaleFactor(0.8)
            }
            .font(.headline)
            .foregroundStyle(choice.action == .delete ? PhotosCedarInk.gone : isMain ? PhotosCedarInk.ground : PhotosCedarInk.text)
            .frame(maxWidth: .infinity).frame(height: 48)
            .background(fill, in: .rect(cornerRadius: 16)).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

private struct ProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { space in
            Capsule().fill(PhotosCedarInk.lane)
            Capsule().fill(PhotosCedarInk.text).frame(width: max(6, space.size.width * min(1, value)))
        }
        .frame(height: 5)
        .accessibilityElement().accessibilityLabel("Progress").accessibilityValue("\(Int(value * 100)) percent")
    }
}

/// The simulated phone with its screen off. A mock: the real screen and its settings are never touched.
private struct SleepingScreen: View {
    let copied: Int
    let wake: () -> Void

    var body: some View {
        Button(action: wake) {
            VStack(spacing: 4) {
                Text("Screen asleep").font(.title3.weight(.semibold))
                Text("Simulated. Copying paused at \(copied) of \(PhotosCedarRoll.size), nothing is lost.").font(.subheadline).opacity(0.65)
                Text("Tap to wake").font(.headline).padding(.top, 22)
            }
            .foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black.ignoresSafeArea()).contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityIdentifier("strata.asleep")
    }
}

/// Stand-ins for the camera, the cable, the network and the calendar. Dashed because they aren't part of the app.
private struct EventRow: View {
    let model: PhotosCedarModel
    let act: (PhotosCedarEvent) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text("Simulate").foregroundStyle(PhotosCedarInk.dim)
            ForEach(model.events) { event in
                let isNeeded = event == .plugIn && !model.roll.isVerified
                Button { act(event) } label: {
                    pill(event == .plugIn && !model.roll.frames.isEmpty && !model.roll.isVerified ? "Plug back in" : event.rawValue, isNeeded: isNeeded)
                }
                .buttonStyle(.plain).accessibilityIdentifier("strata.event.\(event)").transition(.photosCedarSwap)
            }
            Spacer(minLength: 0)
            Menu {
                ForEach(model.moreEvents) { event in
                    Button(event.rawValue, role: event == .reset ? .destructive : nil) { act(event) }
                }
            } label: { pill("•••", isNeeded: false) }
                .accessibilityLabel("More to simulate").accessibilityIdentifier("strata.event.more")
        }
        .font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8).frame(height: 40)
    }

    private func pill(_ text: String, isNeeded: Bool) -> some View {
        Text(text).foregroundStyle(isNeeded ? PhotosCedarInk.ground : PhotosCedarInk.text)
            .padding(.horizontal, 13).frame(height: 34)
            .background(PhotosCedarInk.text.opacity(isNeeded ? 1 : 0), in: .capsule)
            .overlay { Capsule().strokeBorder(PhotosCedarInk.dim, style: StrokeStyle(lineWidth: 1.2, dash: [4, 3])).opacity(isNeeded ? 0 : 1) }
            .contentShape(.rect)
    }
}

/// Settings and history that matter only now and then.
private struct PhotosCedarDetails: View {
    let model: PhotosCedarModel
    @State private var showsAll = false
    let dismiss: () -> Void

    private var network: String {
        switch model.roll.network {
        case .vacation: "Vacation Wi-Fi, 20 Mbps"
        case .home: "Home, 500 Mbps"
        case .cellular: model.roll.allowsCellular ? "Cellular, 12 Mbps" : "No Wi-Fi"
        }
    }

    private var sent: String {
        let frames = model.roll.frames, previews = frames.count { $0.preview >= 1 }, wanted = model.roll.wanted.count
        return "\(previews) \(previews == 1 ? "preview" : "previews")" + (wanted == 0 ? "" : ", \(frames.count { $0.raw >= 1 }) of \(wanted) RAWs")
    }

    private var left: String {
        let roll = model.roll, size = roll.megabytesLeft
        if size < 0.05 { return "Nothing" }
        return "\(Int(size.rounded(.up))) MB, " + (!roll.canTransfer ? "waiting for Wi-Fi" : roll.stage == .waiting ? "waiting for home"
                                                 : PhotosCedarRoll.duration(roll.secondsLeft(on: roll.network)))
    }

    var body: some View {
        let roll = model.roll
        NavigationStack {
            List {
                Section {
                    LabeledContent("Network", value: network)
                    LabeledContent("Sent to Dot", value: sent)
                    LabeledContent("Left to send", value: left)
                    Toggle("Use cellular", isOn: Binding(get: { roll.allowsCellular }, set: { model.setCellular($0) }))
                        .accessibilityIdentifier("strata.cellular")
                    Toggle("Hold RAWs for home Wi-Fi", isOn: Binding(get: { roll.waitsForHome }, set: { model.perform(.waitForHome($0)) }))
                        .accessibilityIdentifier("strata.hold")
                } header: { Text("Transfers") } footer: {
                    Text("Previews are small and go first. RAWs go only when Dot asks. Copying from the camera never uses a network. Simulated time runs 10 times faster than real time.")
                }
                Section {
                    Picker("Detail", selection: $showsAll) {
                        Text("Key moments").tag(false)
                        Text("Every photo").tag(true)
                    }
                    .pickerStyle(.segmented).listRowSeparator(.hidden)
                    if roll.notes.isEmpty { Text("Nothing has happened yet.").foregroundStyle(.secondary) }
                    ForEach(roll.notes.reversed().filter { showsAll || $0.isKey }) { note in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text("\(PhotosCedarRoll.weekday(note.day).prefix(3)) \(PhotosCedarRoll.time(note.second))")
                                .font(.footnote).monospacedDigit().foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
                            Text(note.text).font(.subheadline)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: { Text("Log") }
            }
            .navigationTitle("Transfers and log").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.tint(PhotosCedarInk.text) }
        }
        .tint(PhotosCedarInk.good)
    }
}
