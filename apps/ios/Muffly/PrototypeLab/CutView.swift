import SwiftUI

enum CutRoute: Hashable {
    case photo(Int)
    case review
}

struct CutView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model = CutModel()
    @State private var path = [CutRoute]()
    @State private var position = ScrollPosition(edge: .top)
    @State private var visible: Set<Int> = []
    @State private var window = ScrollWindow()
    @State private var flash: Int?
    @State private var viewed = 0
    @State private var ask = ""
    @State private var working: String?
    @State private var problem: String?
    @State private var width: CGFloat = 0
    /// Measured, because Dynamic Type changes it and every jump is offset by it.
    @State private var titleHeight: CGFloat = 0
    @FocusState private var typing: Bool
    @Namespace private var zoom

    private var motion: Animation? { reduceMotion ? nil : .smooth(duration: 0.45) }

    var body: some View {
        NavigationStack(path: $path) {
            gallery
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
                .navigationDestination(for: CutRoute.self) { route in
                    switch route {
                    case .photo(let id):
                        CutViewer(model: model, order: model.order, page: $viewed)
                            .navigationTransition(.zoom(sourceID: viewed, in: zoom))
                            .onAppear { viewed = id }
                    case .review:
                        CutReview(model: model) { dismiss() }
                    }
                }
        }
        .labScreen(path.last == .review ? .review : !path.isEmpty ? .photo : model.sort == .time ? .time : model.sort == .score ? .score : .changes)
        .tint(.coastAccent)
        .sensoryFeedback(.selection, trigger: model.selected)
        .sensoryFeedback(.success, trigger: model.rounds.count)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Back to Lab", systemImage: "chevron.left") { dismiss() }
                .accessibilityIdentifier("cut-close")
        }
        ToolbarItem(placement: .principal) { order }
    }

    // The system segmented control draws the selection as a darker hole inside toolbar glass,
    // which reads as the unselected side. Here the selected segment is plainly raised.
    private var order: some View {
        HStack(spacing: 0) {
            ForEach(model.sorts, id: \.self) { sort in
                let chosen = model.sort == sort
                Button {
                    show(sort)
                } label: {
                    Text(sort.rawValue).font(.subheadline.weight(chosen ? .bold : .medium)).lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(chosen ? Color(uiColor: .systemBackground) : Color.primary)
                        .frame(width: model.sorts.count == 3 ? 82 : 88, height: 36)
                        .background(chosen ? Color.primary : Color.clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(chosen ? .isSelected : [])
                .accessibilityIdentifier("cut-sort-\(sort.rawValue)")
            }
        }
        .padding(.horizontal, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Order")
    }

    private func plan(for width: CGFloat) -> CutPlan {
        CutPlan(sections: model.sections, width: width) { model.band($0) == .picks }
    }

    private var gallery: some View {
        let plan = plan(for: max(width, 1))
        // The strip sits above the scroll view, not over it, so no photo can hide beneath its controls.
        return VStack(spacing: 0) {
            index(plan)
            scroller(plan)
        }
        .background(Color(uiColor: .systemBackground))
    }

    private func scroller(_ plan: CutPlan) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Point Reyes").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Text("\(model.selected.count) of 24 selected · \(summary)")
                        .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .accessibilityIdentifier("cut-summary")
                }
                .padding(.horizontal, 16).padding(.bottom, 6)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { titleHeight = $0 }
                canvas(plan)
            }
            // Without this the scroll view shrinks to the title and the canvas measures too narrow.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($position)
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: CGRect.self) { geometry in
            geometry.visibleRect
        } action: { _, rect in
            window.rect = rect
            markVisible()
        }
        // A new order or round moves frames without scrolling.
        .onChange(of: plan) { markVisible() }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .clipped()
        .safeAreaInset(edge: .bottom, spacing: 0) { dock }
    }

    private func markVisible() {
        // The title sits above the canvas, so frames are offset by its height. A sliver doesn't count.
        let top = window.rect.minY - titleHeight + 24
        // The dock floats over the last stretch of the scroll view.
        let bottom = window.rect.maxY - titleHeight - 72
        let seen = Set(plan(for: max(width, 1)).tiles.filter { $0.value.maxY > top && $0.value.minY < bottom }.keys)
        if seen != visible { visible = seen }
    }

    private func canvas(_ plan: CutPlan) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(plan.headers) { header in
                HStack(alignment: .firstTextBaseline) {
                    Text(header.section.title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text(header.section.detail).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                }
                .lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 16)
                .frame(width: max(width, 1), height: CutPlan.headerHeight)
                .offset(y: header.y)
                .transition(.opacity)
            }
            // Identity is the photo, so changing the order or the round moves each frame to its new place.
            ForEach(0..<24, id: \.self) { id in
                let rect = plan.tiles[id] ?? .zero
                CutTile(model: model, id: id, flashing: flash == id, namespace: zoom) {
                    typing = false
                    viewed = id
                    path.append(.photo(id))
                }
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
            }
        }
        .frame(width: max(width, 1), height: plan.height, alignment: .topLeading)
        .opacity(width > 0 ? 1 : 0)
    }

    private func show(_ sort: CutSort) {
        guard sort != model.sort else { return }
        withAnimation(motion) {
            model.sort = sort
            position.scrollTo(edge: .top)
        }
    }

    private func jump(to y: CGFloat) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) { position.scrollTo(y: max(0, y)) }
    }

    private func jump(photo id: Int, in plan: CutPlan) {
        guard let rect = plan.tiles[id] else { return }
        jump(to: rect.minY + titleHeight - 8)
        flash = id
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.9))
            if flash == id { withAnimation(.easeOut(duration: 0.3)) { flash = nil } }
        }
    }

    private func index(_ plan: CutPlan) -> some View {
        VStack(spacing: 8) {
            if model.rounds.count > 1 { rounds }
            CutIndex(model: model, sections: model.sections, visible: visible) { section in
                guard let header = plan.headers.first(where: { $0.id == section.id }) else { return }
                jump(to: header.y + titleHeight)
            } photo: { id in
                jump(photo: id, in: plan)
            }
        }
        .padding(.top, 6).padding(.bottom, 4)
    }

    private var rounds: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                // Newest first, so the ask that just ran is never off the edge of the row.
                ForEach(model.rounds.indices.reversed(), id: \.self) { index in
                    let chosen = index == model.current
                    Button {
                        withAnimation(motion) { model.show(round: index) }
                    } label: {
                        Text(model.rounds[index].name).font(.subheadline.weight(.semibold)).lineLimit(1)
                            .padding(.horizontal, 12).frame(minHeight: 32)
                            .foregroundStyle(chosen ? Color.black : Color.primary)
                            .background(chosen ? Color.coastAmber : Color.primary.opacity(0.1), in: Capsule())
                            .frame(minHeight: 40).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                    .accessibilityIdentifier("cut-round-\(index)")
                }
            }.padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        // A new round starts the row over at the leading edge, where its chip is.
        .id("\(model.rounds.count) \(model.rounds.last?.name ?? "")")
    }

    /// What this round changed, kept beside the count so it is never scrolled off the chip row.
    private var summary: String {
        guard model.current > 0 else { return "Sample photos" }
        var changes = [String]()
        if !model.added.isEmpty { changes.append("\(model.added.count) added") }
        if !model.removed.isEmpty { changes.append("\(model.removed.count) left out") }
        var parts = [changes.isEmpty ? "Same photos" : changes.joined(separator: ", ")]
        if model.round.look != .original { parts.append(model.round.look.rawValue) }
        return parts.joined(separator: " · ")
    }

    // MARK: - Ask for another cut, or review this one

    private var dock: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let problem {
                Text(problem).font(.subheadline).padding(.horizontal, 14).padding(.vertical, 10)
                    .modifier(CutGlass(shape: RoundedRectangle(cornerRadius: 18)))
                    .accessibilityIdentifier("cut-problem")
            }
            if typing {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(Array(CutDirector.suggestions.enumerated()), id: \.offset) { number, text in
                            Button(text) { submit(text) }
                                .font(.subheadline.weight(.medium)).padding(.horizontal, 14).frame(height: 40)
                                .modifier(CutGlass(shape: Capsule()))
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("cut-chip-\(number)")
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
            }
            HStack(spacing: 10) {
                HStack(spacing: 9) {
                    if working == nil {
                        Image(systemName: "sparkles").foregroundStyle(Color.coastAccent)
                        TextField("", text: $ask)
                            .accessibilityLabel("Ask for a different cut")
                            // The system prompt nearly vanishes on glass in light mode.
                            .overlay(alignment: .leading) {
                                if ask.isEmpty {
                                    Text("Ask for a different cut").foregroundStyle(.secondary).lineLimit(1)
                                        .allowsHitTesting(false).accessibilityHidden(true)
                                }
                            }
                            .focused($typing)
                            .submitLabel(.send)
                            .onSubmit { submit(ask) }
                            .onChange(of: ask) { problem = nil }
                            .accessibilityIdentifier("cut-field")
                    } else {
                        ProgressView()
                        Text("Re-cutting 24 photos…").foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 18).frame(height: 52)
                .modifier(CutGlass(shape: Capsule()))
                .contentShape(Capsule())
                .onTapGesture { typing = true }
                if typing {
                    let empty = ask.trimmingCharacters(in: .whitespaces).isEmpty
                    Button {
                        if empty { typing = false } else { submit(ask) }
                    } label: {
                        Image(systemName: empty ? "keyboard.chevron.compact.down" : "arrow.up")
                            .font(.title3.weight(.semibold)).frame(width: 52, height: 52)
                            .foregroundStyle(empty ? Color.primary : Color.black)
                            .background(empty ? Color.clear : Color.coastAmber, in: Circle())
                            .modifier(CutGlass(shape: Circle()))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(empty ? "Hide keyboard" : "Send request")
                    .accessibilityIdentifier("cut-send")
                } else {
                    Button {
                        path.append(.review)
                    } label: {
                        Text("Review \(model.selected.count)").font(.headline).monospacedDigit()
                            .padding(.horizontal, 22).frame(height: 52)
                            .foregroundStyle(.black).background(Color.coastAmber, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.selected.isEmpty || working != nil)
                    .opacity(model.selected.isEmpty || working != nil ? 0.45 : 1)
                    .accessibilityIdentifier("cut-review")
                }
            }
        }
        .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 8)
    }

    private func submit(_ text: String) {
        let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty, working == nil else { return }
        ask = request
        typing = false
        working = request
        Task { @MainActor in
            // A short beat stands in for the agent; the result is scripted on this device.
            try? await Task.sleep(for: .seconds(0.7))
            var outcome = CutOutcome.unknown
            withAnimation(motion) {
                outcome = model.recut(request)
                if outcome == .applied { position.scrollTo(edge: .top) }
                working = nil
            }
            switch outcome {
            case .applied:
                ask = ""
                problem = nil
            case .unchanged:
                problem = "That matches the cut you’re looking at."
            case .unknown:
                problem = "This sample only knows artsy, people, scenery, dog, top N, black and white, or warmer."
            }
        }
    }
}

/// The last scroll position, kept out of view state so scrolling alone doesn't redraw the photos.
private final class ScrollWindow {
    var rect = CGRect.zero
}

/// Liquid Glass where the system has it; material on earlier releases.
struct CutGlass<S: Shape>: ViewModifier {
    let shape: S
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            // Tinted toward the page color so text stays readable over a bright photo.
            content.glassEffect(
                .regular.tint(Color(uiColor: .systemBackground).opacity(0.55)).interactive(), in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

extension View {
    /// The round's edit, previewed on device. Press and hold in the viewer shows the original.
    @ViewBuilder func cutLook(_ look: CutLook) -> some View {
        switch look {
        case .original: self
        case .film: saturation(0.62).contrast(1.14).colorMultiply(Color(red: 1, green: 0.95, blue: 0.87))
        case .mono: grayscale(1).contrast(1.12)
        case .warm: saturation(1.12).colorMultiply(Color(red: 1, green: 0.91, blue: 0.79))
        }
    }
}

private struct CutTile: View {
    let model: CutModel
    let id: Int
    let flashing: Bool
    let namespace: Namespace.ID
    let open: () -> Void

    var body: some View {
        let frame = model.frames[id]
        let chosen = model.selected.contains(id)
        let band = model.band(id)
        Button(action: open) {
            PrintImage(id: id)
                .cutLook(model.round.look)
                // Unlikely frames recede; choosing one brings it fully back.
                .opacity(band == .low && !chosen && model.sort != .changes ? 0.45 : 1)
                .overlay(alignment: .bottom) {
                    HStack {
                        Text(model.score(id)).font(.system(.footnote, design: .rounded, weight: .bold))
                        Spacer(minLength: 2)
                        if model.sort == .time { Text(frame.clock).font(.caption2.weight(.semibold)) }
                    }
                    .monospacedDigit().foregroundStyle(.white).lineLimit(1)
                    .shadow(color: .black.opacity(0.9), radius: 3)
                    .padding(.horizontal, 7).padding(.bottom, 5)
                }
                .overlay { if flashing { Rectangle().strokeBorder(.white, lineWidth: 3) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .matchedTransitionSource(id: id, in: namespace)
        .accessibilityLabel("\(frame.subject), \(frame.clock), score \(model.score(id)), \(band.rawValue)")
        .accessibilityIdentifier("cut-tile-\(id)")
        .overlay(alignment: .topTrailing) {
            Button {
                model.toggle(id)
            } label: {
                ContactCheck(selected: chosen)
            }
            .buttonStyle(.plain)
            .accessibilityLabel((chosen ? "Deselect " : "Select ") + frame.subject)
            .accessibilityIdentifier("cut-check-\(id)")
        }
    }
}

/// One bar per photo in the order shown: height is score, amber is selected. Tap or drag to jump.
private struct CutIndex: View {
    let model: CutModel
    let sections: [CutSection]
    let visible: Set<Int>
    let section: (CutSection) -> Void
    let photo: (Int) -> Void
    @State private var scrubbed: Int?

    private let spacing: CGFloat = 12
    private let minimum: CGFloat = 40

    /// Proportional to photo count, but never too narrow to read or tap.
    private func widths(_ total: CGFloat) -> [CGFloat] {
        let room = max(0, total - spacing * CGFloat(sections.count - 1))
        var narrow = Set<String>()
        var unit: CGFloat = 0
        while true {
            let count = sections.filter { !narrow.contains($0.id) }.reduce(0) { $0 + $1.ids.count }
            unit = count == 0 ? 0 : (room - minimum * CGFloat(narrow.count)) / CGFloat(count)
            let more = sections.filter { !narrow.contains($0.id) && unit * CGFloat($0.ids.count) < minimum }
            if more.isEmpty { break }
            narrow.formUnion(more.map(\.id))
        }
        return sections.map { narrow.contains($0.id) ? minimum : unit * CGFloat($0.ids.count) }
    }

    var body: some View {
        GeometryReader { geometry in
            let widths = widths(geometry.size.width)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .bottom, spacing: spacing) {
                    ForEach(Array(sections.enumerated()), id: \.element.id) { number, group in
                        HStack(alignment: .bottom, spacing: 2) {
                            ForEach(group.ids, id: \.self) { id in
                                let score = CGFloat(model.round.tenths[id] ?? 0) / 10
                                VStack(spacing: 3) {
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(model.selected.contains(id)
                                            ? Color.coastAmber : Color.primary.opacity(0.3))
                                        .frame(height: max(4, (score - 3) * 4))
                                    // Marks what is on screen without changing the color that means selected.
                                    Rectangle().fill(visible.contains(id) ? Color.primary : Color.clear)
                                        .frame(height: 2)
                                }
                                .frame(maxWidth: 18)
                            }
                        }
                        .frame(width: widths[number], alignment: .leading)
                    }
                }
                .frame(height: 34, alignment: .bottom)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let id = nearest(value.location.x, widths)
                            if let id, id != scrubbed {
                                scrubbed = id
                                photo(id)
                            }
                        }
                        .onEnded { _ in scrubbed = nil }
                )
                .accessibilityHidden(true)
                HStack(spacing: spacing) {
                    ForEach(Array(sections.enumerated()), id: \.element.id) { number, group in
                        Button {
                            section(group)
                        } label: {
                            Text(group.short).font(.caption.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(
                                    group.ids.contains(where: visible.contains) ? Color.primary : Color.secondary)
                                .lineLimit(1).minimumScaleFactor(0.7)
                                .frame(width: widths[number], height: 28, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Jump to \(group.title)")
                        .accessibilityIdentifier("cut-jump-\(group.short)")
                    }
                }
            }
        }
        .frame(height: 62)
        .padding(.horizontal, 16)
        .sensoryFeedback(.selection, trigger: scrubbed)
    }

    private func nearest(_ x: CGFloat, _ widths: [CGFloat]) -> Int? {
        var start: CGFloat = 0
        for (number, group) in sections.enumerated() {
            let width = widths[number]
            if x <= start + width + spacing / 2 || number == sections.count - 1 {
                let bar = min((width + 2) / CGFloat(group.ids.count), 20)
                let index = Int((x - start) / max(bar, 1))
                return group.ids[min(group.ids.count - 1, max(0, index))]
            }
            start += width + spacing
        }
        return nil
    }
}
