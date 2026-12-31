import SwiftUI

extension CoastFrame {
    /// The one-line judgment behind a first-round score.
    var reason: String {
        [
            "Sharp, open laugh, warm rim light", "Clean layers of fog and rock", "Peak action, eyes on you",
            "Caught at the curl", "Everyone mid-laugh", "Quiet, well-framed moment", "Small figures give it scale",
            "Calm face, strong color", "Good light on the van", "Rays through the trees", "Three poses, clear story",
            "Classic view, soft sky", "Almost the same as the sunrise portrait", "Flatter than the other sea stacks",
            "Fun, a little soft", "Nice texture, no clear subject", "A detail more than a moment",
            "Cropped tight on the hands", "Pretty road, nobody in it", "Motion blur",
            "Very dark", "Out of focus", "Blurred, only feet", "Flat light, subject tiny",
        ][id]
    }
}

struct CutViewer: View {
    let model: CutModel
    let order: [Int]
    @Binding var page: Int
    @State private var touching = false
    @State private var holding = false

    private var peeking: Bool { holding && model.round.look != .original }

    var body: some View {
        TabView(selection: $page) {
            ForEach(order, id: \.self) { id in
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { PrintImage(id: id).cutLook(peeking ? .original : model.round.look) }
                    .clipped()
                    .overlay(alignment: .top) {
                        if peeking {
                            Text("Original").font(.footnote.bold()).padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.black.opacity(0.65), in: Capsule()).foregroundStyle(.white).padding(10)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    // This press never completes, so it reports touch and release without taking the pager's swipe.
                    .onLongPressGesture(minimumDuration: 3600, maximumDistance: 30) {} onPressingChanged: {
                        touching = $0
                    }
                    .tag(id)
                    .accessibilityElement()
                    .accessibilityLabel(model.frames[id].subject)
                    .accessibilityIdentifier("cut-large-\(id)")
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .task(id: touching) {
            holding = false
            guard touching else { return }
            try? await Task.sleep(for: .seconds(0.25))
            if !Task.isCancelled { holding = true }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { details }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(model.frames[page].subject)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .environment(\.colorScheme, .dark)
    }

    private var details: some View {
        let frame = model.frames[page]
        let chosen = model.selected.contains(page)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(model.score(page)).font(.system(size: 40, weight: .bold, design: .rounded)).monospacedDigit()
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(model.band(page).rawValue) · \(frame.clock) · \((order.firstIndex(of: page) ?? 0) + 1) of \(order.count)")
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                    // Re-cuts are scripted, so only the first proposal claims a per-photo judgment.
                    Text(model.current == 0 ? frame.reason : "Scored for \(model.round.name)")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
                }
                Spacer(minLength: 0)
            }
            if model.round.look != .original {
                Text("\(model.round.look.rawValue) preview · Touch and hold for the original")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                model.toggle(page)
            } label: {
                Label(chosen ? "In your cut" : "Add to your cut", systemImage: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 52)
                    .foregroundStyle(chosen ? Color.black : Color.white)
                    .background(chosen ? Color.coastAmber : Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("cut-viewer-toggle")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20).padding(.bottom, 10)
    }
}

struct CutReview: View {
    let model: CutModel
    let done: () -> Void
    // Captured on arrival so unchecking a frame dims it in place instead of reshuffling the page.
    @State private var frames: [Int] = []
    @State private var saved: Int?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.selected.count == 1 ? "1 photo" : "\(model.selected.count) photos").font(.largeTitle.bold()).monospacedDigit()
                        .accessibilityIdentifier("cut-count")
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }.padding(.horizontal, 16)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                    ForEach(frames, id: \.self) { id in
                        let chosen = model.selected.contains(id)
                        Color.clear.aspectRatio(1, contentMode: .fit)
                            .overlay { PrintImage(id: id).cutLook(model.round.look).opacity(chosen ? 1 : 0.35) }
                            .clipped()
                            .overlay(alignment: .topTrailing) {
                                Button {
                                    model.toggle(id)
                                } label: {
                                    ContactCheck(selected: chosen)
                                }
                                .buttonStyle(.plain)
                                .disabled(saved != nil)
                                .accessibilityLabel((chosen ? "Deselect " : "Select ") + model.frames[id].subject)
                                .accessibilityIdentifier("cut-check-\(id)")
                            }
                    }
                }
            }
            .padding(.bottom, 8)
        }
        .navigationTitle("Your cut")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { action }
        .onAppear {
            if frames.isEmpty { frames = model.selected.sorted { model.frames[$0].minute < model.frames[$1].minute } }
        }
        .sensoryFeedback(.success, trigger: saved) { _, new in new != nil }
    }

    private var subtitle: String {
        var parts = ["In the order you took them"]
        if model.round.look != .original { parts.append(model.round.look.rawValue) }
        return parts.joined(separator: " · ")
    }

    private var action: some View {
        VStack(spacing: 8) {
            if let saved {
                Label("\(saved) saved in this sample", systemImage: "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(.green).accessibilityIdentifier("cut-saved")
                HStack(spacing: 10) {
                    Button {
                        self.saved = nil
                    } label: {
                        Text("Undo").font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                            .background(Color.primary.opacity(0.12), in: Capsule())
                    }.buttonStyle(.plain).accessibilityIdentifier("cut-undo")
                    CoastPrimary("Done", action: done).accessibilityIdentifier("cut-done")
                }
            } else {
                CoastPrimary("Simulate saving \(model.selected.count)") { saved = model.selected.count }
                    .disabled(model.selected.isEmpty)
                    .accessibilityIdentifier("cut-save")
            }
            Text("Sample only. Nothing is added to your library.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 6)
        .background(.bar)
    }
}
