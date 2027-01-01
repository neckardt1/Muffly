import SwiftUI

/// Pictures bring the color. These few have one meaning each.
enum PhotosCedarInk {
    static let ground = color(0xF4F2ED, 0x0C0C0D)
    static let panel = color(0xFFFFFF, 0x1C1C1E)
    static let text = color(0x171614, 0xF5F3EF)
    static let dim = color(0x625E57, 0xA8A49D)
    static let lane = Color.primary.opacity(0.075)
    static let zone = Color.primary.opacity(0.045)
    /// At risk or stuck.
    static let risk = color(0x9A5700, 0xFFB02E)
    /// Checked.
    static let good = color(0x12794A, 0x56D68F)
    /// Marked to delete.
    static let gone = color(0xC2321F, 0xFF6B5E)

    private static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
}

extension AnyTransition {
    /// Old words leave before new ones arrive, so the two are never read on top of each other.
    static var photosCedarSwap: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.1)), removal: .opacity.animation(.easeOut(duration: 0.1)))
    }
}

/// Twelve distinct frames cut from the three bundled sample illustrations.
enum PhotosCedarArt {
    /// Where the crop starts, how much of the source it covers, and which band a thin strip shows.
    private struct Shot { let file: String; let x, y, size, band: CGFloat }

    private static let shots = [
        Shot(file: "Sailboat", x: 0, y: 0, size: 1, band: 0.52), Shot(file: "Peaks", x: 0.42, y: 0.5, size: 0.44, band: 0.55),
        Shot(file: "Tuscany", x: 0.42, y: 0.22, size: 0.46, band: 0.5), Shot(file: "Sailboat", x: 0.08, y: 0.3, size: 0.5, band: 0.62),
        Shot(file: "Peaks", x: 0, y: 0, size: 1, band: 0.33), Shot(file: "Tuscany", x: 0, y: 0, size: 1, band: 0.5),
        Shot(file: "Sailboat", x: 0.42, y: 0.1, size: 0.56, band: 0.45), Shot(file: "Peaks", x: 0.2, y: 0.03, size: 0.5, band: 0.35),
        Shot(file: "Tuscany", x: 0, y: 0.42, size: 0.5, band: 0.4), Shot(file: "Sailboat", x: 0.44, y: 0.44, size: 0.56, band: 0.5),
        Shot(file: "Peaks", x: 0, y: 0.48, size: 0.46, band: 0.45), Shot(file: "Tuscany", x: 0.5, y: 0.5, size: 0.5, band: 0.72)
    ]

    static func band(_ id: Int) -> CGFloat { shots[id - 1].band }

    static func load() async -> [UIImage] {
        await Task.detached(priority: .userInitiated) {
            var files: [String: CGImage] = [:]
            return shots.map { shot in
                let source = files[shot.file] ?? Bundle.main.url(forResource: shot.file, withExtension: "jpg")
                    .flatMap { UIImage(contentsOfFile: $0.path)?.preparingForDisplay()?.cgImage }
                guard let source else { return UIImage() }
                files[shot.file] = source
                let width = CGFloat(source.width), height = CGFloat(source.height)
                let crop = CGRect(x: shot.x * width, y: shot.y * height, width: shot.size * width, height: shot.size * height)
                return UIImage(cgImage: source.cropping(to: crop) ?? source)
            }
        }.value
    }
}

/// Where every strip sits. All photos always fit, so nothing is ever scrolled out of sight.
struct PhotosCedarPlan: Equatable {
    enum Side: String { case keep, reject, left }
    struct Slot: Equatable {
        let y, height: CGFloat
        var middle: CGFloat { y + height / 2 }
    }
    struct Heading: Equatable, Identifiable {
        let side: Side
        let y: CGFloat
        let ids: [Int]
        var id: Side { side }
    }

    static let gutter: CGFloat = 24
    static let top: CGFloat = 40
    private static let gap: CGFloat = 4

    /// Where a photo waits before the line: once Muffly holds it, and once Dot has its RAW.
    static func held(in lane: CGFloat) -> CGFloat { (lane * 0.29).rounded() }
    static func seen(in lane: CGFloat) -> CGFloat { (lane * 0.505).rounded() }

    let lane, line: CGFloat
    private(set) var slots: [Int: Slot] = [:]
    private(set) var headings: [Heading] = []
    private(set) var facts: CGFloat?
    private(set) var lineTop = Self.top
    private(set) var lineBottom = Self.top

    private init(width: CGFloat) {
        lane = max(0, width - Self.gutter)
        line = (lane * 0.74).rounded()
    }

    /// One strip per photo. An open one takes the room it needs and the rest thin out around it.
    init(order: [Int], open: Int? = nil, slim: Set<Int> = [], hasFacts: Bool = false, size: CGSize) {
        self.init(width: size.width)
        let room = size.height - Self.top - Self.gap * CGFloat(order.count - 1)
        let tall = open == nil ? 0 : min(lane * 2 / 3, room * 0.62)
        let note: CGFloat = open != nil && hasFacts ? 58 : 0
        let weights = order.reduce(0) { $0 + ($1 == open ? 0 : slim.contains($1) ? 1 : 2.1) }
        let unit = max(0, room - tall - note) / max(1, weights)
        var y = Self.top
        for id in order {
            let height = id == open ? tall : min(40, unit * (slim.contains(id) ? 1 : 2.1))
            slots[id] = Slot(y: y, height: height)
            y += height + Self.gap
            if id == open, hasFacts { facts = y + 2; y += note }
        }
        lineBottom = max(Self.top, y - Self.gap)
    }

    /// The lock preview: both sides with their consequences, then whatever this lock leaves alone.
    init(keep: [Int], reject: [Int], left: [Int], size: CGSize) {
        self.init(width: size.width)
        let groups = [(Side.keep, keep, CGFloat(50)), (.reject, reject, 66)] + (left.isEmpty ? [] : [(.left, left, 52)])
        let rows = CGFloat(keep.count + reject.count + left.count), space: CGFloat = 8, gap: CGFloat = 3
        let room = size.height - groups.reduce(0) { $0 + $1.2 } - space * CGFloat(groups.count - 1)
        let height = min(32, max(8, room / max(1, rows) - gap))
        var y: CGFloat = 0
        for (side, ids, title) in groups {
            headings.append(Heading(side: side, y: y, ids: ids))
            y += title
            for id in ids {
                slots[id] = Slot(y: y, height: height)
                y += height + gap
            }
            if side == .reject { lineBottom = y - gap }
            y += space
        }
        lineTop = 39
    }

    var held: CGFloat { Self.held(in: lane) }
    var seen: CGFloat { Self.seen(in: lane) }

    /// How far the lock handle can travel, and whether it has passed a strip on the way.
    var travel: CGFloat { max(1, lineBottom - 24 - lineTop) }
    func isPassed(_ id: Int, at pull: CGFloat) -> Bool {
        guard pull > 0, let slot = slots[id] else { return false }
        return slot.middle <= lineTop + pull * (lineBottom - lineTop) / travel
    }
}

/// One photo as its own progress bar: gray while only the RAW exists, longer once Dot looks closer, in color as far as the edit got.
struct PhotosCedarStrip: View, Equatable {
    let frame: PhotosCedarFrame
    let art: UIImage?
    let height, lane, line: CGFloat
    var isOpen = false
    var showsOriginal = false
    /// The lock has passed this strip. Nil outside the lock preview.
    var isSealed: Bool?
    var swipe: CGFloat = 0

    private var held: CGFloat { PhotosCedarPlan.held(in: lane) }
    private var seen: CGFloat { PhotosCedarPlan.seen(in: lane) }
    private var isRejected: Bool { frame.outcome == .reject || (isSealed == true && frame.pick != .keep) }

    /// Locked to keep but not confirmed by Photos yet. The rest of the lane shows what is still to come.
    private var isCrossing: Bool {
        if isOpen { return false }
        return frame.outcome == .keep ? frame.receipt == nil && frame.save != .failed : isSealed == true && frame.pick == .keep
    }

    /// What was asked for but isn't here yet shows through: a RAW on its way to Dot, an edit, a kept photo on its way to Photos.
    private var promised: CGFloat {
        if isOpen || isRejected { return 0 }
        if isCrossing { return lane }
        if frame.wanted == true, frame.raw < 1 { return seen }
        return frame.edit == .queued || frame.edit == .working ? line - 4 : 0
    }

    /// How far along its lane the photo has come. Nothing gets past the line before the lock.
    var reach: CGFloat {
        if isOpen { return frame.verified ? lane : lane * frame.copied }
        if !frame.verified { return held * frame.copied }
        let looked = held + (seen - held) * frame.raw
        guard frame.edit != .none else { return looked }
        let edited = looked + (line - 4 - seen) * frame.editProgress
        return (frame.outcome ?? frame.pick) == .reject ? line - 22 : edited + (lane - edited) * frame.saved
    }

    private var colored: CGFloat {
        if isOpen { return showsOriginal ? 0 : lane * frame.editProgress }
        return isRejected ? 0 : reach * frame.editProgress
    }

    private var fade: Double {
        if isOpen { return 0 }
        if isRejected { return 0.5 }
        return frame.outcome == nil && frame.pick == .reject ? 0.38 : 0
    }

    private var isStuck: Bool { frame.edit == .stalled || frame.save == .failed }

    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(PhotosCedarInk.lane).opacity(isOpen && frame.verified ? 0 : 1)
            if !frame.verified { number.foregroundStyle(PhotosCedarInk.dim) }
            picture.grayscale(isCrossing ? 0 : 0.9).frame(width: max(promised, reach), alignment: .leading).clipShape(.rect(cornerRadius: 6))
                .opacity(promised > reach ? 0.38 : 0)
            ZStack(alignment: .leading) {
                picture.grayscale(0.9).contrast(0.78).brightness(0.05)
                picture.frame(width: colored, alignment: .leading).clipped()
                if isStuck, !isOpen {
                    Rectangle().fill(PhotosCedarInk.risk).frame(width: 4)
                        .offset(x: (frame.edit == .stalled ? colored : reach) - 4)
                }
                PhotosCedarInk.ground.opacity(fade) // Not see-through: the stops behind it would show.
            }
            .frame(width: reach, alignment: .leading)
            .overlay { // Shows where a pale picture ends on a pale lane.
                RoundedRectangle(cornerRadius: isOpen ? 10 : 6).strokeBorder(.black.opacity(0.2), lineWidth: 1)
            }
            .overlay(alignment: .leading) { number.foregroundStyle(.white).shadow(color: .black.opacity(0.75), radius: 2.5, y: 0.5) }
            .clipShape(.rect(cornerRadius: isOpen ? 10 : 6)) // Cuts the white number at the strip's edge. The gray one shows beyond it.
            .offset(x: swipe)
        }
        .frame(width: lane, height: height)
    }

    private var picture: some View {
        let full = lane * 2 / 3
        let top = min(max(PhotosCedarArt.band(frame.id) * full - height / 2, 0), max(0, full - height))
        return Group {
            if let art { Image(uiImage: art).resizable() } else { Rectangle().fill(.gray) }
        }
        .frame(width: lane, height: full)
        .offset(y: -top)
        .frame(width: lane, height: height, alignment: .top)
        .clipped()
    }

    private var number: some View {
        Text(height < 17 ? "" : frame.label)
            .font(.system(size: height < 24 ? 13 : 16, weight: .heavy).width(.condensed)).monospacedDigit().fixedSize()
            .padding(.leading, 9).padding(.top, isOpen ? 9 : 0)
            .frame(maxHeight: .infinity, alignment: isOpen ? .top : .center)
    }
}

/// The original's side of the story: what is on the camera and what may happen to it.
private struct CameraMark: View {
    let frame: PhotosCedarFrame
    let isSealed: Bool

    var body: some View {
        ZStack { Group { glyph }.transition(.opacity.animation(.easeOut(duration: 0.15))) }
            .frame(width: 19, height: 19)
            .background(PhotosCedarInk.ground, in: .circle) // Not a sibling: a leaving mark would drop behind it.
    }

    @ViewBuilder private var glyph: some View {
        switch frame.fate {
        case _ where !frame.verified: Circle().strokeBorder(PhotosCedarInk.risk, lineWidth: 2.4).frame(width: 12, height: 12)
        case .held where isSealed && frame.pick != .keep, .marked: symbol("xmark", 12, PhotosCedarInk.gone)
        case .held: Circle().fill(PhotosCedarInk.dim).frame(width: 9, height: 9)
        case .protected: symbol("shield.fill", 14, PhotosCedarInk.risk)
        case .released: symbol("checkmark", 12, PhotosCedarInk.good)
        case .spared: symbol("shield.fill", 14, PhotosCedarInk.dim)
        case .removed: Circle().strokeBorder(PhotosCedarInk.dim.opacity(0.5), lineWidth: 1.4).frame(width: 9, height: 9)
        }
    }

    private func symbol(_ name: String, _ size: CGFloat, _ color: Color) -> some View {
        Image(systemName: name).font(.system(size: size, weight: .heavy)).foregroundStyle(color)
    }
}

/// The whole roll on one board. Left marks are the camera, strips are Muffly, right of the line is Photos.
struct PhotosCedarBoard: View {
    @Bindable var model: PhotosCedarModel
    /// Space between the camera tile above and this board, so the cable can reach it.
    let cableRoom: CGFloat
    @State private var pull: CGFloat = 0
    @State private var nudge: CGFloat = 0
    @State private var swipe: CGFloat = 0
    /// Turns false by itself when a drag ends, even if a call or another touch cut it short.
    @GestureState private var isHolding = false
    @Environment(\.accessibilityReduceMotion) private var isCalm

    private var roll: PhotosCedarRoll { model.roll }
    private var isLocking: Bool { model.mode == .locking }
    private let gutter = PhotosCedarPlan.gutter

    var body: some View {
        GeometryReader { space in
            let plan = plan(space.size)
            ZStack(alignment: .topLeading) {
                if !roll.frames.isEmpty { zone(plan).transition(.opacity.animation(.easeOut(duration: 0.1))) }
                cable(plan)
                if !isLocking { heads(plan).transition(.photosCedarSwap) }
                if roll.frames.isEmpty { primer(plan).transition(.photosCedarSwap) }
                ForEach(model.order, id: \.self) { id in
                    if let frame = roll[id], let slot = plan.slots[id] { row(frame, slot, plan) }
                }
                ForEach(unedited(plan), id: \.self) { uneditedLabel($0, plan) }
                ForEach(plan.headings) { heading($0, plan) }
                if let y = plan.facts, let frame = model.open.flatMap({ roll[$0] }) {
                    facts(frame, plan).background { PhotosCedarInk.ground.padding(.top, -8) }.offset(x: gutter, y: y).zIndex(1.6)
                }
                if !roll.frames.isEmpty {
                    line(plan).transition(.opacity.animation(.easeOut(duration: 0.1)))
                    knob(plan)
                }
            }
            .frame(width: space.size.width, height: space.size.height, alignment: .topLeading)
            .coordinateSpace(.named("strata"))
        }
        .sensoryFeedback(.impact(weight: .light), trigger: model.sealed) { (before: Int, now: Int) -> Bool in now > before }
        .sensoryFeedback(.selection, trigger: model.open)
        .onChange(of: isHolding) { if !isHolding { settle() } }
    }

    private func plan(_ size: CGSize) -> PhotosCedarPlan {
        if isLocking {
            let sides = model.sides
            return PhotosCedarPlan(keep: sides.keep, reject: sides.reject, left: sides.left, size: size)
        }
        let deciding = model.mode == .deciding
        let slim = deciding ? Set(roll.frames.map(\.id)).subtracting(roll.candidates.map(\.id)) : []
        return PhotosCedarPlan(order: model.order, open: model.open, slim: slim, hasFacts: !deciding, size: size)
    }

    // MARK: Rows

    @ViewBuilder
    private func row(_ frame: PhotosCedarFrame, _ slot: PhotosCedarPlan.Slot, _ plan: PhotosCedarPlan) -> some View {
        let isOpen = model.open == frame.id, isSettling = isLocking && roll.lockable.contains { $0.id == frame.id }
        let isSealed = isSettling && (model.sides.keep + model.sides.reject).prefix(model.sealed).contains(frame.id)
        let canSwipe = isOpen && model.mode == .deciding && frame.edit == .ready && frame.outcome == nil
        PhotosCedarStrip(frame: frame, art: model.art.isEmpty ? nil : model.art[frame.id - 1], height: slot.height,
                         lane: plan.lane, line: plan.line, isOpen: isOpen, showsOriginal: model.showsOriginal,
                         isSealed: isSettling ? isSealed : nil, swipe: canSwipe ? swipe : 0)
            .equatable()
            .overlay { if canSwipe { verdict } }
            .contentShape(.rect)
            .onTapGesture { animate { model.tap(frame.id) } }
            .gesture(DragGesture(minimumDistance: 14).updating($isHolding) { _, held, _ in held = true }.onChanged { value in
                swipe = value.translation.width * 0.7
            }.onEnded { value in
                let width = value.translation.width
                settle { if abs(width) >= 90 { model.perform(.pick(width > 0 ? .keep : .reject)) } }
            }, isEnabled: canSwipe)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(frame.label) \(frame.name)")
            .accessibilityValue(model.summary(frame))
            .accessibilityAddTraits(isOpen ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier("strata.photo.\(frame.label)")
            .overlay(alignment: .topTrailing) { if isOpen, frame.edit == .ready { compare.transition(.photosCedarSwap) } }
            .geometryGroup() // The number and button ride on their photo instead of racing it.
            .offset(x: gutter, y: slot.y)
            .zIndex(isOpen ? 2 : 0).transition(.photosCedarSwap)
        if slot.height >= 17 {
            CameraMark(frame: frame, isSealed: isSealed).offset(y: slot.middle - 9.5).accessibilityHidden(true)
            if !isOpen { status(frame, slot, plan) }
        }
    }

    /// Only unusual or settled photos carry words. The strip says the rest.
    @ViewBuilder
    private func status(_ frame: PhotosCedarFrame, _ slot: PhotosCedarPlan.Slot, _ plan: PhotosCedarPlan) -> some View {
        let ends = gutter + plan.line + 11, isSmall = slot.height < 24
        // These hop from photo to photo. Fading would leave them too faint to read.
        let isHopping = !frame.verified && roll.verifiedCount > 0 || roll.underDot == frame.id || frame.raw > 0 && frame.raw < 1
        let font = Font.system(size: isSmall ? 12 : 13, weight: .medium)
        Group {
            if (frame.edit == .stalled || frame.save == .failed), !isLocking {
                let isEdit = frame.edit == .stalled
                Button("Retry") { animate { model.perform(isEdit ? .retryEdits([frame.id]) : .retrySaves([frame.id])) } }
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(PhotosCedarInk.ground)
                    .padding(.horizontal, 13).frame(height: min(28, slot.height - 4))
                    .background(PhotosCedarInk.text, in: .capsule)
                    .contentShape(.rect.inset(by: -7)).buttonStyle(.plain)
                    .accessibilityLabel("Retry \(frame.label)").accessibilityIdentifier("strata.retry.\(frame.label)")
                    .frame(width: gutter + plan.lane - 7, alignment: .trailing)
            } else if !frame.verified, frame.copied > 0 {
                Text("Copying").offset(x: gutter + max(28, plan.held * frame.copied) + 9) // Clear of the number when a strip has just begun.
            } else if frame.raw > 0, frame.raw < 1 {
                Text(roll.canSendRaws ? "Sending" : "Paused").offset(x: gutter + plan.seen + 11)
            } else if roll.underDot == frame.id {
                Text("Looking").offset(x: gutter + (frame.wanted == true ? plan.seen : plan.held) + 11)
            } else if frame.edit == .working {
                Text("Editing").offset(x: ends)
            } else if frame.edit == .queued, frame.raw < 1, !roll.canSendRaws {
                Text("Waiting").offset(x: ends)
            } else if frame.receipt != nil || frame.save == .running && frame.saved > 0 { // Reads on top of the picture.
                HStack(spacing: 6) {
                    if frame.receipt != nil { Image(systemName: "checkmark") }
                    Text(frame.receipt != nil ? "Saved" : "Saving")
                }
                .foregroundStyle(.white).shadow(color: .black.opacity(0.85), radius: 2.5).offset(x: ends)
            } else if frame.outcome == .reject {
                Text("Rejected").offset(x: ends)
            } else if !isLocking, frame.edit == .ready, let pick = frame.pick {
                Text(pick == .keep ? "Keep" : "Reject").foregroundStyle(pick == .keep ? PhotosCedarInk.text : PhotosCedarInk.dim).offset(x: ends)
            }
        }
        .transition(isHopping ? .identity : .photosCedarSwap)
        .font(font).foregroundStyle(PhotosCedarInk.dim).lineLimit(1).fixedSize().contentTransition(.identity)
        .frame(height: slot.height).offset(y: slot.y).zIndex(1.5)
        .accessibilityHidden(!(frame.edit == .stalled || frame.save == .failed))
    }

    private var compare: some View {
        Button(model.showsOriginal ? "Show edit" : "Show original") {
            withAnimation(.easeInOut(duration: 0.2)) { model.showsOriginal.toggle() }
        }
        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
        .padding(.horizontal, 13).frame(height: 34).background(.black.opacity(0.58), in: .capsule)
        .contentShape(.rect.inset(by: -6)).buttonStyle(.plain).padding(9)
        .accessibilityIdentifier("strata.compare")
    }

    private var verdict: some View {
        Text(swipe > 0 ? "Keep" : "Reject")
            .font(.system(size: 26, weight: .bold)).foregroundStyle(.white)
            .padding(.horizontal, 20).padding(.vertical, 10).background(.black.opacity(0.62), in: .capsule)
            .opacity(min(1, abs(swipe) / 63)).allowsHitTesting(false).accessibilityHidden(true).transition(.photosCedarSwap)
    }

    // MARK: Line, lock and cable

    private func zone(_ plan: PhotosCedarPlan) -> some View {
        let height = max(0, plan.lineBottom - plan.lineTop + 4)
        return ZStack(alignment: .topLeading) {
            UnevenRoundedRectangle(bottomTrailingRadius: 8, topTrailingRadius: 8).fill(PhotosCedarInk.zone)
                .frame(width: plan.lane - plan.line, height: height).offset(x: plan.line)
            ForEach([plan.held, plan.seen], id: \.self) { stop in
                Rectangle().fill(PhotosCedarInk.text.opacity(0.14)).frame(width: 1, height: height).offset(x: stop)
            }
        }
        .offset(x: gutter, y: plan.lineTop - 2)
        .opacity(isLocking ? 0 : 1)
    }

    private func line(_ plan: PhotosCedarPlan) -> some View {
        let isSet = roll.lockedAt != nil
        return Capsule().fill(PhotosCedarInk.text)
            .frame(width: isLocking ? 3 : 2, height: max(0, plan.lineBottom - plan.lineTop + 4))
            .opacity(isLocking ? 1 : isSet ? 0.85 : 0.4)
            .offset(x: gutter + plan.line - 1, y: plan.lineTop - 2)
            .zIndex(1).allowsHitTesting(false).accessibilityHidden(true)
    }

    /// A small lock at the head of the line. When everything is picked it grows into the handle you drag.
    private func knob(_ plan: PhotosCedarPlan) -> some View {
        let isShut = isLocking ? model.isLockDown : roll.isSettled
        let width: CGFloat = isLocking ? 60 : 20, height: CGFloat = isLocking ? 78 : 20
        return ZStack {
            Capsule().fill(PhotosCedarInk.text).shadow(color: .black.opacity(0.45), radius: 12, y: 5).opacity(isLocking ? 1 : 0)
            Image(systemName: isShut ? "lock.fill" : "lock.open.fill").font(.system(size: 23, weight: .semibold))
                .contentTransition(.symbolEffect(.replace)).fixedSize().scaleEffect(isLocking ? 1 : 0.52).offset(y: isLocking ? -7 : 0)
            Image(systemName: "chevron.compact.down").font(.system(size: 22, weight: .bold)).fixedSize()
                .offset(y: 20).opacity(isLocking && !isShut ? 0.55 : 0)
        }
        .foregroundStyle(isLocking ? PhotosCedarInk.ground : isShut ? PhotosCedarInk.text : PhotosCedarInk.dim)
        .frame(width: width, height: height)
        .contentShape(.capsule)
        .offset(x: gutter + plan.line - width / 2, y: isLocking ? plan.lineTop - height / 2 + pull + nudge : -1)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("strata")).updating($isHolding) { _, held, _ in
            held = true
        }.onChanged { value in
            pull = min(max(value.translation.height, 0), plan.travel)
        }.onEnded { value in
            let isDown = value.translation.height >= plan.travel - 3
            settle { if isDown { model.lock() } }
        }, isEnabled: isLocking)
        .onChange(of: pull) { _, pull in
            let passed = roll.lockable.count { plan.isPassed($0.id, at: pull) }, isDown = isLocking && pull >= plan.travel - 3
            nudge = 0
            if model.sealed != passed { withAnimation(.snappy(duration: 0.3)) { model.sealed = passed } }
            if model.isLockDown != isDown { withAnimation(.snappy) { model.isLockDown = isDown } }
        }
        .zIndex(3)
        .accessibilityElement()
        .accessibilityLabel(isLocking ? "Lock \(PhotosCedarRoll.count(roll.lockable.count))" : isShut ? "Locked" : "Not locked")
        .accessibilityHint(isLocking ? "Drag down the line to settle every photo." : "")
        .accessibilityAddTraits(isLocking ? .isButton : [])
        .accessibilityAction { if isLocking { animate { model.lock() } } }
        .accessibilityIdentifier("strata.lock")
        .task(id: isLocking) {
            guard isLocking, !isCalm else { return }
            for _ in 0..<2 {
                try? await Task.sleep(for: .milliseconds(700))
                guard !Task.isCancelled, pull == 0 else { return }
                withAnimation(.easeOut(duration: 0.22)) { nudge = 16 }
                try? await Task.sleep(for: .milliseconds(230))
                withAnimation(.bouncy(duration: 0.45)) { nudge = 0 }
            }
        }
    }

    @ViewBuilder
    private func cable(_ plan: PhotosCedarPlan) -> some View {
        let lamp = model.cable.lamp, x = 9.5, top = -cableRoom
        let last = model.order.compactMap { plan.slots[$0]?.middle }.max() ?? plan.lineTop
        // The cable reaches the photos only if their originals are at the other end of it.
        let end = roll.link == .idle && roll.onCard == 0 ? top + 15 : roll.frames.isEmpty ? plan.lineTop + 20 : last
        switch lamp {
        case .off: EmptyView()
        case .needed:
            Path { $0.move(to: CGPoint(x: x, y: top)); $0.addLine(to: CGPoint(x: x, y: top + 15)) }
                .stroke(PhotosCedarInk.risk, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        case .busy, .clear:
            TimelineView(.animation(paused: lamp == .clear || isCalm)) { time in
                Path { $0.move(to: CGPoint(x: x, y: top)); $0.addLine(to: CGPoint(x: x, y: end)) }
                    .stroke(lamp == .clear ? PhotosCedarInk.good : PhotosCedarInk.risk,
                            style: StrokeStyle(lineWidth: 2.4, lineCap: .round, dash: lamp == .clear ? [] : [6, 7],
                                               dashPhase: -time.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 26))
            }
            .accessibilityHidden(true)
        }
    }

    // MARK: Words on the board

    /// Who has what, left to right, with each count over the stop it describes: many held, fewer looked at, few edited, fewer kept.
    private func heads(_ plan: PhotosCedarPlan) -> some View {
        let frames = roll.frames, sent = frames.count { $0.preview >= 1 }, raws = frames.count { $0.raw >= 1 }
        let wanted = roll.wanted.count, edits = roll.shortlist.count, ready = frames.count { $0.edit == .ready }
        return ZStack(alignment: .topLeading) {
            head("Muffly", frames.isEmpty ? " " : roll.isVerified ? "\(frames.count) held" : "\(roll.verifiedCount) of \(frames.count)")
            head("Dot", frames.isEmpty ? " " : !roll.isCurated ? "\(sent) \(sent == 1 ? "preview" : "previews")" : raws < wanted && edits == 0 ? "\(raws) of \(wanted) RAWs" : "\(raws) RAWs")
                .offset(x: plan.held)
            if edits > 0 { head(" ", ready < edits ? "\(ready) of \(edits) edits" : "\(edits) edits").offset(x: plan.seen).transition(.photosCedarSwap) }
            head("Photos", frames.isEmpty ? " " : "\(frames.count { $0.receipt != nil }) saved").offset(x: plan.line + 13)
            if !frames.isEmpty { sorter.frame(width: plan.lane + 7, alignment: .trailing).offset(y: -4) }
        }
        .offset(x: gutter)
    }

    private func head(_ name: String, _ count: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).fontWeight(.semibold).foregroundStyle(PhotosCedarInk.text)
            Text(count).foregroundStyle(PhotosCedarInk.dim)
        }
        .font(.system(size: 13)).monospacedDigit().lineLimit(1).fixedSize().contentTransition(.identity)
        .accessibilityElement(children: .combine)
    }

    private var sorter: some View {
        let isPlain = model.sort == .shot
        return Menu {
            Picker("Sort", selection: $model.sort.animation(.smooth(duration: 0.45))) {
                ForEach(model.sorts) { Text($0.rawValue).tag($0) }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down").font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isPlain ? PhotosCedarInk.dim : PhotosCedarInk.ground)
                .frame(width: 30, height: 30).background(isPlain ? .clear : PhotosCedarInk.text, in: .circle)
                .frame(width: 40, height: 40, alignment: .trailing).contentShape(.rect)
        }
        .accessibilityLabel("Sort").accessibilityValue(model.sort.rawValue).accessibilityIdentifier("strata.sort")
    }

    /// True when Dot looked closer without editing, false when it saw only the preview, nil when there is nothing to explain.
    private func wasCompared(_ id: Int) -> Bool? {
        guard let frame = roll[id], frame.outcome == nil, frame.edit == .none, id != model.open else { return nil }
        return frame.wanted == true && !roll.hasCompared ? nil : frame.wanted
    }

    /// Neighbors without an edit share one label, so they can't be rejected unnoticed.
    private func unedited(_ plan: PhotosCedarPlan) -> [[Int]] {
        let rows = plan.slots.keys.sorted { (plan.slots[$0]?.y ?? 0) < (plan.slots[$1]?.y ?? 0) }
        return rows.reduce(into: [[Int]]()) { runs, id in
            guard let kind = wasCompared(id) else { runs.append([]); return }
            if let last = runs.last?.last, wasCompared(last) == kind { runs[runs.count - 1].append(id) } else { runs.append([id]) }
        }.filter { !$0.isEmpty }
    }

    @ViewBuilder
    private func uneditedLabel(_ ids: [Int], _ plan: PhotosCedarPlan) -> some View {
        if let first = ids.first.flatMap({ plan.slots[$0] }), let last = ids.last.flatMap({ plan.slots[$0] }) {
            let isAlternative = ids.first.flatMap(wasCompared) == true, height = last.y + last.height - first.y
            let start = (isAlternative ? plan.seen : plan.held) + 11
            Text(isAlternative ? height > 36 ? "Possible\nalternatives" : "Alternative"
                 : height > 44 && !isLocking ? "Preview only.\nStill held, not rejected." : "Preview only")
                .font(.system(size: 13)).foregroundStyle(PhotosCedarInk.dim).lineSpacing(1).fixedSize()
                .frame(width: plan.line - start - 4, height: max(18, height), alignment: .leading)
                .offset(x: gutter + start, y: first.y).allowsHitTesting(false).transition(.photosCedarSwap).accessibilityHidden(true)
        }
    }

    private func heading(_ heading: PhotosCedarPlan.Heading, _ plan: PhotosCedarPlan) -> some View {
        let count = heading.ids.count, title: String, text: String
        switch heading.side {
        case .keep:
            title = "Keep \(count)"
            text = count == 0 ? "Nothing downloads to Photos." : "Edited \(count == 1 ? "copy downloads" : "copies download") to Photos."
        case .reject:
            title = "Reject \(count)"
            let bare = heading.ids.count { roll[$0]?.edit == PhotosCedarFrame.Edit.none }
            text = count == 0 ? "No originals are marked." : "Flagged for optional camera cleanup."
                + (bare == 0 ? "" : bare == count ? " None had an edit." : " \(bare) never had an edit.")
        case .left:
            title = "Not in this lock: \(count)"
            let open = roll.leftOut
            text = open.isEmpty ? "Already settled." : open.count == count ? "Still undecided, so protected."
                : "\(PhotosCedarRoll.list(open)) still undecided, so protected. The rest are settled."
        }
        return VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: heading.side == .left ? 17 : 21, weight: .bold))
                .foregroundStyle(heading.side == .reject && count > 0 ? PhotosCedarInk.gone : PhotosCedarInk.text)
            Text(text).font(.system(size: 14)).foregroundStyle(PhotosCedarInk.dim).fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: heading.side == .left ? plan.lane : plan.line - 38, alignment: .leading)
        .accessibilityElement(children: .combine).accessibilityIdentifier("strata.side.\(heading.side.rawValue)")
        .offset(x: gutter, y: heading.y).transition(.photosCedarSwap)
    }

    /// The four places an opened photo can be, in the same left-to-right order as the board.
    private func facts(_ frame: PhotosCedarFrame, _ plan: PhotosCedarPlan) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(model.places(frame)) { place in
                VStack(alignment: .leading, spacing: 1) {
                    Text(place.name).font(.system(size: 13)).foregroundStyle(PhotosCedarInk.dim)
                    Text(place.text).font(.system(size: 14, weight: .semibold)).foregroundStyle(place.tone).lineLimit(2).minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine).accessibilityIdentifier("strata.place.\(place.name)")
            }
        }
        .frame(width: plan.lane, height: 54, alignment: .topLeading).transition(.photosCedarSwap)
    }

    /// The key to the board, shown while it is empty.
    private func primer(_ plan: PhotosCedarPlan) -> some View {
        let steps = [("Copied", plan.held), ("Dot looked closer", plan.seen), ("Edited", plan.line - 4), ("You kept it", plan.lane)]
        return VStack(alignment: .leading, spacing: 4) {
            ForEach(steps, id: \.0) { name, length in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6).fill(PhotosCedarInk.lane)
                    RoundedRectangle(cornerRadius: 6).fill(PhotosCedarInk.lane).frame(width: length)
                    Text(name).font(.system(size: 14, weight: .medium)).foregroundStyle(PhotosCedarInk.text).padding(.leading, 11)
                }
                .frame(height: 36)
            }
            Text("Every photo gets a strip").font(.system(size: 21, weight: .semibold)).foregroundStyle(PhotosCedarInk.text).padding(.top, 14)
            Text("It grows as the photo moves along. Only your lock lets it cross the line.")
                .font(.system(size: 16)).foregroundStyle(PhotosCedarInk.dim).lineSpacing(3)
        }
        .overlay(alignment: .topLeading) {
            Capsule().fill(PhotosCedarInk.text.opacity(0.4)).frame(width: 2, height: 160).offset(x: plan.line - 1, y: -2)
        }
        .frame(width: plan.lane, alignment: .leading).offset(x: gutter, y: plan.lineTop)
    }

    private func animate(_ change: () -> Void) { withAnimation(.smooth(duration: 0.42), change) }

    /// Ends a drag. Waits one turn, so whatever was held and the rest of the board start moving together.
    private func settle(_ change: @escaping () -> Void = {}) {
        Task {
            guard pull != 0 || swipe != 0 else { return }
            animate {
                change()
                pull = 0
                swipe = 0
            }
        }
    }
}
