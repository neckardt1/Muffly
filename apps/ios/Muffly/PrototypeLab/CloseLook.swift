import SwiftUI

/// A view on the first Cut, never a new selection or re-score.
struct CloseLookFilter: Hashable {
    var chronological = true
    var minimum = 0

    func photos(in frames: [CoastFrame]) -> [CoastFrame] {
        frames.filter { ($0.verdict.scoreTenths ?? 0) >= minimum }.sorted {
            if !chronological, $0.verdict.scoreTenths != $1.verdict.scoreTenths {
                return ($0.verdict.scoreTenths ?? 0) > ($1.verdict.scoreTenths ?? 0)
            }
            return $0.minute < $1.minute
        }
    }

    var label: String { minimum == 0 ? "All scores" : String(format: "%.1f+", Double(minimum) / 10) }
}

struct CloseLook: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model = CutModel()
    @State private var filter = CloseLookFilter()
    @State private var path = [CutRoute]()
    @State private var page = 0
    @State private var onscreen = Set<Int>()
    @Namespace private var zoom

    var body: some View {
        let visible = filter.photos(in: model.frames)
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                controls
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 2), spacing: 2) {
                            ForEach(visible) { frame in tile(frame) }
                        }
                        .scrollTargetLayout()
                    }
                    .onScrollTargetVisibilityChange(idType: Int.self) { onscreen = Set($0) }
                    .id(filter)
                    .onChange(of: filter.minimum) {
                        // Stay at the end when clearing there, otherwise center a surviving photo.
                        let survivors = visible.filter { onscreen.contains($0.id) }
                        if let last = survivors.last {
                            let target = last.id == visible.last?.id ? last : survivors[survivors.count / 2]
                            proxy.scrollTo(target.id, anchor: .center)
                        } else if filter.chronological {
                            let minutes = model.frames.filter { onscreen.contains($0.id) }.map(\.minute).sorted()
                            guard !minutes.isEmpty else { return }
                            let time = minutes[minutes.count / 2]
                            if let nearest = visible.min(by: { abs($0.minute - time) < abs($1.minute - time) }) {
                                proxy.scrollTo(nearest.id, anchor: .center)
                            }
                        }
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(visible.count) of \(model.frames.count) shown")
                                .font(.subheadline.bold()).accessibilityIdentifier("look-count")
                            let hidden = model.selected.subtracting(visible.map(\.id)).count
                            Text(hidden == 0 ? "Sample photos" : "\(hidden) picks hidden by filter")
                                .font(.footnote).foregroundStyle(.secondary)
                        }.monospacedDigit()
                        Spacer()
                        CoastPrimary("Review \(model.selected.count)") { path.append(.review) }
                            .frame(width: 144).disabled(model.selected.isEmpty)
                            .opacity(model.selected.isEmpty ? 0.45 : 1)
                            .accessibilityIdentifier("look-review")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10).background(.bar)
                }
            }
            .navigationTitle("Point Reyes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Back to Lab", systemImage: "chevron.left") { dismiss() }
                        .accessibilityIdentifier("look-close")
                }
            }
            .navigationDestination(for: CutRoute.self) { route in
                switch route {
                case .photo:
                    LookViewer(model: model, frames: visible, page: $page)
                        .navigationTransition(.zoom(sourceID: page, in: zoom))
                case .review:
                    CutReview(model: model) { dismiss() }
                }
            }
        }
        .labScreen(path.last == .review ? .review : !path.isEmpty ? .photo : filter.chronological ? .time : .score)
        .tint(.coastAccent)
        .sensoryFeedback(.selection, trigger: model.selected)
    }

    private var controls: some View {
        HStack {
            Picker("Order", selection: $filter.chronological) {
                Text("Time").tag(true)
                Text("Score").tag(false)
            }.pickerStyle(.segmented).frame(maxWidth: 190)
            Spacer()
            Menu {
                Picker("Minimum score", selection: $filter.minimum) {
                    ForEach([0, 60, 70, 80, 85, 90, 95], id: \.self) { score in
                        Text(CloseLookFilter(minimum: score).label).tag(score)
                    }
                }.pickerStyle(.inline)
            } label: {
                Label(filter.label, systemImage: "line.3.horizontal.decrease").font(.subheadline.bold())
                    .monospacedDigit().padding(.horizontal, 14).frame(height: 34)
                    .background(Color.coastAccent.opacity(0.14), in: Capsule())
                    .frame(minHeight: 44).contentShape(Rectangle())
            }.accessibilityIdentifier("look-minimum")
            if filter.minimum > 0 {
                Button("Clear filter", systemImage: "xmark.circle.fill") { filter.minimum = 0 }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary).frame(width: 40, height: 44)
                    .accessibilityIdentifier("look-clear")
            }
        }.padding(.horizontal, 16).padding(.vertical, 5)
    }

    private func tile(_ frame: CoastFrame) -> some View {
        let chosen = model.selected.contains(frame.id)
        return Button {
            page = frame.id
            path.append(.photo(frame.id))
        } label: {
            Color.clear.aspectRatio(1, contentMode: .fit)
                .overlay { PrintImage(id: frame.id) }
                .overlay(alignment: .bottom) {
                    HStack {
                        Text(frame.score).font(.system(.subheadline, design: .rounded, weight: .bold))
                        Spacer()
                        Text(frame.clock).font(.caption.weight(.medium))
                    }.monospacedDigit().foregroundStyle(.white).padding(9).padding(.top, 16)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.68)], startPoint: .top, endPoint: .bottom))
                }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .matchedTransitionSource(id: frame.id, in: zoom)
        .accessibilityLabel("\(frame.subject), \(frame.clock), score \(frame.score)")
        .accessibilityIdentifier("look-tile-\(frame.id)")
        .overlay(alignment: .topTrailing) {
            Button { model.toggle(frame.id) } label: { ContactCheck(selected: chosen) }
                .buttonStyle(.plain)
                .accessibilityLabel((chosen ? "Deselect " : "Select ") + frame.subject)
                .accessibilityIdentifier("look-check-\(frame.id)")
        }
    }
}

private struct LookViewer: View {
    let model: CutModel
    let frames: [CoastFrame]
    @Binding var page: Int
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let frame = model.frames[page]
        let chosen = model.selected.contains(page)
        VStack(spacing: 0) {
            TabView(selection: $page) {
                ForEach(frames) { photo in
                    LookPhoto(frame: photo, active: page == photo.id).tag(photo.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .onChange(of: page) { expanded = false }
            VStack(alignment: .leading, spacing: 16) {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy) { expanded.toggle() }
                } label: {
                    HStack(spacing: 14) {
                        Text(frame.score).font(.system(size: 36, weight: .bold, design: .rounded))
                            .monospacedDigit().foregroundStyle(Color.coastAmber)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(frame.reason).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.8)
                            Text("\(frame.clock) · \((frames.firstIndex(of: frame) ?? 0) + 1) of \(frames.count) · Why this score?")
                                .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down").rotationEffect(.degrees(expanded ? 180 : 0))
                            .font(.subheadline.bold()).foregroundStyle(Color.coastAmber)
                    }.frame(minHeight: 48).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("look-reason")
                if expanded {
                    Text(frame.scoreNote).font(.callout).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("look-note")
                }
                Button { model.toggle(page) } label: {
                    Label(chosen ? "In your cut" : "Add to your cut", systemImage: chosen ? "checkmark.circle.fill" : "circle")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 52)
                        .foregroundStyle(chosen ? Color.black : Color.white)
                        .background(chosen ? Color.coastAmber : Color.white.opacity(0.15), in: Capsule())
                }.buttonStyle(.plain).accessibilityIdentifier("look-toggle")
            }.padding(.horizontal, 20).padding(.bottom, 10)
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(frame.subject)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .environment(\.colorScheme, .dark)
    }
}

private struct LookPhoto: UIViewRepresentable {
    let frame: CoastFrame
    let active: Bool

    func makeUIView(context: Context) -> PhotoScroll {
        let scroll = PhotoScroll()
        scroll.accessibilityIdentifier = "look-photo-\(frame.id)"
        scroll.accessibilityLabel = frame.subject
        scroll.isAccessibilityElement = true
        scroll.accessibilityTraits = .image
        scroll.delegate = scroll
        scroll.maximumZoomScale = 4
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        if CoastAtlas.images.indices.contains(frame.id) {
            scroll.photo.image = CoastAtlas.images[frame.id]
        }
        scroll.addSubview(scroll.photo)
        let tap = UITapGestureRecognizer(target: scroll, action: #selector(PhotoScroll.doubleTap(_:)))
        tap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(tap)
        return scroll
    }

    func updateUIView(_ scroll: PhotoScroll, context: Context) {
        if !active && scroll.zoomScale > 1 { scroll.setZoomScale(1, animated: false) }
    }

    final class PhotoScroll: UIScrollView, UIScrollViewDelegate {
        let photo = UIImageView()
        private var lastSize = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != lastSize, bounds.width > 0, bounds.height > 0 else { return }
            lastSize = bounds.size
            let side = min(bounds.width, bounds.height)
            photo.bounds.size = CGSize(width: side, height: side)
            photo.contentMode = .scaleAspectFit
            contentSize = photo.frame.size
            centerPhoto()
        }

        private func centerPhoto() {
            photo.center = CGPoint(x: max(bounds.width, photo.frame.width) / 2,
                                   y: max(bounds.height, photo.frame.height) / 2)
            accessibilityValue = String(format: "%.1f×", zoomScale)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }
        func scrollViewDidZoom(_ scrollView: UIScrollView) { centerPhoto() }

        @objc func doubleTap(_ gesture: UITapGestureRecognizer) {
            if zoomScale > 1 {
                setZoomScale(1, animated: true)
            } else {
                let point = gesture.location(in: photo)
                let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
                zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                width: size.width, height: size.height), animated: true)
            }
        }
    }
}

// Editorial notes belong to this fixed sample, never to a live score or a scripted re-cut.
extension CoastFrame {
    var scoreNote: String {
        [
            "The sun outlines her hair against the cliffs, and the soft water keeps your eye on her face. A minute earlier she was turned away. The laugh makes this the stronger portrait.",
            "The pale mist separates the near rock from the distant peaks. You can follow each layer into the distance before the fog closes in a minute later.",
            "The dog’s eyes and ears are clear above the spray. The lifted paws give this shot more energy than the shake a minute earlier.",
            "The curve of the crest leads into the dark green pocket of water. The white spray still has texture, just before the wave breaks into foam.",
            "All three faces turn toward the conversation. The mugs and fire frame the exchange without pulling attention away from the smiles.",
            "The bowed head and the angle of the guitar lead your eye toward the hands. The wider view gives the playing a sense of place that the close crop misses.",
            "The people are small but distinct against the lighter sky. Without them it would be hard to tell how high the cliff is.",
            "The warm scarf stands out from the muted coast. The wind catches individual strands of hair that blur together in the next frame.",
            "Light catches the roof and doors, separating the van from the dark trees. The earlier shadowy view loses much of that outline.",
            "The diagonal shafts of light break up the vertical trunks. Dark gaps between them keep the rays distinct even at thumbnail size.",
            "The figures read as three separate gestures against the sea. The reflections repeat their shapes, though the faces are too distant to read.",
            "The white tower stands clear of the headland. The restrained sky leaves space around it, though the light is less dramatic than in the sea stacks.",
            "The wind gives the hair a strong silhouette. This scores well on its own, but the next portrait adds the expression. Keeping both would repeat the same scene.",
            "Mist softens the outlines until the near and far rocks nearly merge. The preceding view has more depth, though this one works as a quieter alternative.",
            "The flying droplets show the movement, but the eyes are harder to read than in the next shot. Keep this for energy rather than facial detail.",
            "The bubbles form a pleasing pattern across the surface. There’s no single point to settle on, so it works better beside the breaking wave than in its place.",
            "Light catches the rims of both mugs. The wider frame with friends conveys more of the gathering if you only have room for one.",
            "The strings make strong parallel lines, but the crop cuts into the gesture. The wider guitar portrait gives the hands more context.",
            "The road pulls your eye through the landscape. With no subject at the bend, it reads as a transition between stronger moments.",
            "The color carries across the frame, but the edges of the face soften in motion. The still portrait just before this keeps the same color with more detail.",
            "The dark windows merge with the trees. A minute later the light catches the van and brings back its shape.",
            "The soft circles of light create atmosphere, but none of the trunks holds focus. The next frame gives the same light a clearer structure.",
            "The low crop removes the upper bodies and the boot blurs into the ground. The wider view a minute later makes the action much easier to follow.",
            "Fog leaves little contrast between the tower and sky. The next frame gives the lighthouse a clearer outline against the coast.",
        ][id]
    }
}
