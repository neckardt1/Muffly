import SwiftUI
import UIKit

struct SuggestionReview: View {
    let model: ImportModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var inspecting: PhotoSuggestion?

    var body: some View {
        NavigationStack {
            List {
                Text(model.input == .sample ? "Sample edits stay in Muffly." :
                       "Tap to inspect. Keep adds a copy to Photos. Dismiss removes only Muffly’s copy.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let error = model.reviewError { Text(error).foregroundStyle(.orange) }
                Section(model.suggestions.contains(where: \.highlighted) ? "Dot’s picks first" : "Highest scores first") {
                    ForEach(model.suggestions) { item in
                        VStack(alignment: .leading, spacing: 10) {
                            Button { inspecting = item } label: {
                                HStack(spacing: 14) {
                                    if let image = UIImage(contentsOfFile: item.preview.path) {
                                        Image(uiImage: image).resizable().scaledToFill()
                                            .frame(width: 112, height: 84).clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                    } else { Image(systemName: "photo.badge.exclamationmark") }
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.rating).font(.subheadline.bold())
                                        if item.highlighted { Label("Dot’s pick", systemImage: "star.fill").font(.caption) }
                                        if let winner = item.savedWinner {
                                            Label(winner.rankScore > item.frame.rankScore ? "Higher score saved" : "Saved winner available",
                                                  systemImage: "checkmark.circle")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        Text(item.shot.original.name).font(.caption).foregroundStyle(.secondary)
                                        if let date = item.shot.date {
                                            Text(date, format: .dateTime.month().day().hour().minute())
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption)
                                }.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("View full screen and zoom")
                            PickActions(model: model, item: item) {
                                if model.suggestions.isEmpty || $0 { dismiss() }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Suggestions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await model.refreshFocus()
                do { try await Task.sleep(for: .seconds(20)) } catch { break }
            }
        }
        .fullScreenCover(item: $inspecting, onDismiss: {
            if model.suggestions.isEmpty { dismiss() }
        }) { item in
            PickInspector(model: model, selection: item.id)
        }
    }
}

private struct PickActions: View {
    let model: ImportModel
    let item: PhotoSuggestion
    let completed: (Bool) -> Void

    var body: some View {
        if item.edit == nil {
            Text(item.onPhone ? "Preview only · Keep uploads the RAW for editing" : "Preview only · Reconnect the card to edit")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text(item.originalCopy ? "Supplied still · Unchanged copy" :
                     item.edit?.pathExtension == "heic" ? "Edited HEIC" : "Edited JPEG")
                .font(.caption).foregroundStyle(.secondary)
        }
        if item.pending?.state == .writing {
            Text(item.pending?.manualHold == true ?
                 "Checked manually. The edit is retained without a Photos receipt. Only retry if missing." :
                 "Muffly closed during a save. Check Photos before retrying to avoid a duplicate.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Already in Photos") { Task {
                    await model.verifyInterruptedKeep(item)
                    if !model.suggestions.contains(where: { $0.id == item.id }) { completed(false) }
                } }.disabled(item.pending?.manualHold == true)
                Spacer()
                Button("Retry Keep") { Task { await model.retryInterruptedKeep(item) } }
            }
            .buttonStyle(.bordered)
            .disabled(!model.canDecide)
        } else {
            HStack {
                Button("Dismiss") { decide(false) }.buttonStyle(.bordered).tint(.primary)
                    .disabled(item.pending?.choice == .keep)
                Spacer()
                Button(item.edit == nil ? "Keep & edit" : (item.pending == nil ? "Keep" : "Retry Keep")) { decide(true) }
                    .buttonStyle(.borderedProminent).foregroundStyle(.black)
                    .disabled(item.edit == nil && model.isRunning)
            }
            .controlSize(.large)
            .disabled(!model.canDecide)
        }
    }

    private func decide(_ keep: Bool) {
        Task {
            await model.decide(item, keep: keep)
            if !model.suggestions.contains(where: { $0.id == item.id }) { completed(keep && item.edit == nil) }
        }
    }
}

private struct PickInspector: View {
    let model: ImportModel
    @State var selection: UUID
    @State private var peeking = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let items = model.suggestions
        Group {
            if let index = items.firstIndex(where: { $0.id == selection }) {
                let item = items[index]
                let comparison = peeking ? item.savedWinner : nil
                let imageURL = comparison?.preview ?? item.inspectorURL
                PhotoViewer(index: index, count: items.count, source: .file(imageURL),
                            name: comparison == nil ? item.shot.original.name : "Already saved winner",
                            controlsDisabled: model.deciding, pagingEnabled: comparison == nil, move: move) {
                    if comparison == nil {
                        Text(item.shot.original.name + " · " + item.rating).font(.subheadline)
                    } else if let comparison {
                        Label("Saved to Photos · \(comparison.rankScore / 10).\(comparison.rankScore % 10)/10",
                              systemImage: "checkmark.circle").font(.subheadline)
                    }
                    if item.savedWinner != nil {
                        Button(comparison == nil ? "Peek saved winner" : "Back to suggestion") { peeking.toggle() }
                            .buttonStyle(.bordered).tint(.white)
                    }
                    if let error = model.reviewError { Text(error).foregroundStyle(.orange) }
                    if comparison == nil {
                        PickActions(model: model, item: item) { editing in
                            if !editing, let next = item.nextAfterDecision(in: model.suggestions) {
                                selection = next.id
                            } else { dismiss() }
                        }
                    }
                }
            } else {
                Button("Done") { dismiss() }
            }
        }
        .onChange(of: selection) { _, _ in peeking = false }
    }

    private func move(_ step: Int) {
        guard !model.deciding, let next = PhotoSuggestion.neighbor(selection, step, in: model.suggestions) else { return }
        selection = next.id
    }
}

struct PhotoViewer<Footer: View>: View {
    let index: Int
    let count: Int
    let source: ZoomPhoto.Source
    let name: String
    var controlsDisabled = false
    var pagingEnabled = true
    let move: (Int) -> Void
    @ViewBuilder let footer: () -> Footer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button { move(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 44) }
                    .disabled(index == 0).accessibilityLabel("Previous photo")
                Text("\(index + 1) / \(count)").monospacedDigit()
                Button { move(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 44) }
                    .disabled(index + 1 == count).accessibilityLabel("Next photo")
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(.horizontal).tint(.white).disabled(controlsDisabled)
            ZoomPhoto(source: source) { direction in
                guard !controlsDisabled else { return }
                if direction == .down { dismiss() }
                else if pagingEnabled { move(direction == .left ? 1 : -1) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(source).accessibilityLabel(name)
            .accessibilityHint("Pinch or double tap to zoom. Swipe down when zoomed out to close.")
            VStack(spacing: 8) { footer() }
                .padding(.horizontal).padding(.bottom, 8)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

struct ZoomPhoto: UIViewRepresentable {
    enum Source: Hashable {
        case file(URL), preview(Data)
    }

    let source: Source
    let swipe: (UISwipeGestureRecognizer.Direction) -> Void

    func makeUIView(context: Context) -> Canvas {
        let view = Canvas()
        switch source {
        case .file(let url): view.configure(UIImage(contentsOfFile: url.path))
        case .preview(let data): view.configure(UIImage(data: data))
        }
        return view
    }

    func updateUIView(_ view: Canvas, context: Context) { view.swipe = swipe }

    final class Canvas: UIScrollView, UIScrollViewDelegate {
        let photo = UIImageView()
        var swipe: ((UISwipeGestureRecognizer.Direction) -> Void)?
        private var lastSize = CGSize.zero

        func configure(_ image: UIImage?) {
            contentInsetAdjustmentBehavior = .never
            showsVerticalScrollIndicator = false
            showsHorizontalScrollIndicator = false
            delegate = self
            guard let image else {
                let label = UILabel()
                label.text = "Photo unavailable"
                label.textAlignment = .center
                label.textColor = .white
                label.frame = bounds
                label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(label)
                return
            }
            photo.image = image
            photo.frame = CGRect(origin: .zero, size: image.size)
            addSubview(photo)
            let tap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom))
            tap.numberOfTapsRequired = 2
            addGestureRecognizer(tap)
            for direction in [UISwipeGestureRecognizer.Direction.left, .right, .down] {
                let gesture = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe))
                gesture.direction = direction
                addGestureRecognizer(gesture)
                panGestureRecognizer.require(toFail: gesture)
            }
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let image = photo.image, bounds.width > 0, bounds.height > 0 else { return }
            if lastSize != bounds.size {
                lastSize = bounds.size
                let fit = min(bounds.width / image.size.width, bounds.height / image.size.height)
                maximumZoomScale = max(1, fit * 6)
                minimumZoomScale = fit
                zoomScale = fit
                contentSize = photo.frame.size
            }
            photo.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                   y: max(bounds.height, contentSize.height) / 2)
        }

        private var canSwipe: Bool { !isZooming && !isZoomBouncing && zoomScale <= minimumZoomScale }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            if gesture is UISwipeGestureRecognizer { return canSwipe }
            return super.gestureRecognizerShouldBegin(gesture)
        }

        @objc private func handleSwipe(_ gesture: UISwipeGestureRecognizer) {
            guard canSwipe else { return }
            swipe?(gesture.direction)
        }

        @objc private func toggleZoom(_ tap: UITapGestureRecognizer) {
            if zoomScale > minimumZoomScale {
                setZoomScale(minimumZoomScale, animated: true)
            } else {
                let point = tap.location(in: photo)
                let width = bounds.width / (minimumZoomScale * 3)
                let height = bounds.height / (minimumZoomScale * 3)
                zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height), animated: true)
            }
        }
    }
}
