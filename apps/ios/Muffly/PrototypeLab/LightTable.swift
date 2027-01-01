import SwiftUI

struct LightTable: View {
    @Environment(\.dismiss) private var dismiss
    @State private var session = LightTableSession()
    @State private var mode: Mode = .browse
    @State private var enlarged = false
    @State private var showingPrevious = false
    @State private var direction = ""
    @FocusState private var typing: Bool

    private enum Mode { case browse, compose, review, finished }
    private var reviewing: Bool { mode == .review || mode == .finished }
    private var prints: [CoastFrame] { reviewing ? session.review : session.ordered }
    private var comparing: Bool { mode == .browse && !session.previous.isEmpty }
    private var round: Int { session.previous.count + 1 }
    private var count: Int { session.current.picks.count }
    private var frame: CoastFrame { session.frames[session.focus] }

    var body: some View {
        GeometryReader { proxy in
            let row = min(84, proxy.size.width * 0.19)
            let controls = mode == .review ? 272 : row * 4 + 128 + (comparing ? 44 : 0)
            let height =
                mode == .compose
                ? min(320, max(124, proxy.size.height - 310))
                : max(240, proxy.size.height - controls)
            VStack(spacing: 0) {
                stage.frame(height: enlarged ? proxy.size.height : height)
                if !enlarged {
                    if mode == .compose {
                        composer
                    } else if mode == .finished {
                        receipt
                    } else {
                        if comparing { differences }
                        if reviewing {
                            reviewStrip
                        } else {
                            indexBar
                            ScrollView {
                                LazyVGrid(
                                    columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 6), spacing: 0
                                ) {
                                    thumbnails(row: row)
                                }.padding(.horizontal, 5)
                            }.scrollBounceBehavior(.basedOnSize)
                        }
                        actions.id(reviewing)
                    }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .tint(.blue)
        .environment(\.colorScheme, .dark)
        .buttonStyle(.plain)
        .labScreen(enlarged ? .photo : mode == .finished ? .done : reviewing ? .review : mode == .compose ? .compose : comparing ? .compare : .gallery)
        .onChange(of: session.focus) { showingPrevious = false }
        .onChange(of: mode) { showingPrevious = false }
    }

    // Moving the loupe and changing a check are deliberately separate actions.
    private var stage: some View {
        ZStack {
            TabView(selection: $session.focus) {
                ForEach(prints) { photo in
                    let look = showingPrevious ? session.previous.last?.look : nil
                    Proof(
                        frame: photo, look: look ?? session.current.look, fit: enlarged || reviewing,
                        alignment: mode == .compose ? .top : .center
                    )
                        .contentShape(Rectangle())
                        .onTapGesture { if mode == .browse || mode == .review { enlarged.toggle() } }
                        .accessibilityLabel(photo.subject)
                        .tag(photo.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // Don't animate a page deletion while changing from the cropped roll to fitted proofs.
            .id(reviewing)
            .accessibilityIdentifier("proofs")
            if !enlarged {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(maxHeight: 118)
                    Spacer(minLength: 0)
                    LinearGradient(colors: [.clear, .black.opacity(0.94)], startPoint: .top, endPoint: .bottom)
                        .frame(maxHeight: 138)
                }.allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                navigation
                Spacer(minLength: 0)
                if mode == .browse || mode == .review { caption }
            }
            .padding(.horizontal, 18)
        }
        .clipped()
    }

    private var navigation: some View {
        ZStack {
            VStack(spacing: 2) {
                Text(reviewing ? "Review" : "Point Reyes").font(.headline)
                Text(reviewing ? "\(count) selected" : "Round \(round) · 24 photos")
                    .font(.footnote).foregroundStyle(.white.opacity(0.9))
            }
            HStack {
                if enlarged || mode != .browse {
                    Button {
                        if enlarged { enlarged = false } else { mode = .browse }
                    } label: {
                        Image(systemName: enlarged ? "xmark" : "chevron.left").font(.headline)
                            .frame(width: 44, height: 44).background(.ultraThinMaterial, in: Circle())
                    }.accessibilityLabel(enlarged ? "Collapse" : "All photos")
                }
                Spacer()
                if comparing, let last = session.previous.last, session.current.look != last.look {
                    Button(showingPrevious ? "After" : "Before") { showingPrevious.toggle() }
                        .font(.subheadline.bold()).padding(.horizontal, 14).frame(height: 44)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            }
        }.frame(height: 48)
    }

    private var caption: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                if showingPrevious {
                    Text("Round \(round - 1) · \(session.previous.last?.look.rawValue ?? "")").font(.footnote.bold())
                } else if comparing, let change = session.change(frame.id) {
                    Text("\(change.rawValue) in round \(round)").font(.footnote.bold())
                }
                Text(frame.subject).font(.title.bold()).lineLimit(1).minimumScaleFactor(0.66)
                Text(
                    "\(frame.time)   ·   \(frame.score)   ·   \(frame.band == .picks ? "Sure pick" : frame.band.rawValue)"
                )
                .font(.subheadline.weight(.medium))
            }.shadow(radius: 4)
            Spacer(minLength: 0)
            let selected = session.current.picks.contains(frame.id)
            Button {
                changeSelection()
            } label: {
                CheckMark(selected: selected).frame(width: 44, height: 44)
            }
            .accessibilityLabel(selected ? "Deselect \(frame.subject)" : "Select \(frame.subject)")
            .accessibilityIdentifier("lightTable.check")
        }.padding(.bottom, 15)
    }

    private var indexBar: some View {
        HStack(spacing: 0) {
            Button {
                session.byTime.toggle()
            } label: {
                Label(session.byTime ? "Time" : "Score", systemImage: "arrow.up.arrow.down")
                    .font(.subheadline.bold()).frame(width: 94, height: 36)
                    .background(.white.opacity(0.14), in: Capsule()).frame(height: 48).contentShape(Rectangle())
            }
            .accessibilityHint(session.byTime ? "Sort by score" : "Sort by time")
            ForEach(CoastBand.allCases, id: \.self) { band in
                Button {
                    session.step(in: session.ordered.filter { $0.band == band })
                } label: {
                    HStack(spacing: 4) {
                        BandSymbol(band: band)
                        Text(band == .picks ? "Sure" : band.rawValue)
                        Image(systemName: "arrow.down").font(.caption2).foregroundStyle(.secondary)
                    }.font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
                }
                .accessibilityLabel("Jump to next \(band == .picks ? "sure pick" : band.rawValue)")
            }
        }.padding(.horizontal, 12).frame(height: 54)
    }

    private func thumbnails(row: CGFloat) -> some View {
        ForEach(prints) { photo in
            let active = session.focus == photo.id
            let selected = session.current.picks.contains(photo.id)
            Button {
                session.focus = photo.id
            } label: {
                VStack(spacing: 0) {
                    Proof(frame: photo, look: session.current.look)
                        .clipShape(RoundedRectangle(cornerRadius: active ? 10 : 3))
                        .overlay(alignment: .topTrailing) {
                            if selected { CheckMark(selected: true).frame(width: 18, height: 18).padding(3) }
                        }
                        .overlay(alignment: .topLeading) {
                            if comparing, let change = session.change(photo.id), change != .edited {
                                Image(systemName: change == .added ? "plus" : "minus")
                                    .font(.caption2.bold()).frame(width: 18, height: 18)
                                    .background(.black.opacity(0.8), in: Circle()).padding(3)
                            }
                        }
                        .padding(active ? 5 : 0)
                    HStack(spacing: 3) {
                        BandSymbol(band: photo.band)
                        Text(photo.score).fontWeight(.semibold)
                        if session.byTime {
                            Text(photo.time.prefix(while: { $0 != " " })).foregroundStyle(.white.opacity(0.72))
                        }
                    }.font(session.byTime ? .caption2 : .caption).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.75).frame(height: 21)
                        .foregroundStyle(photo.band == .picks ? .white : .white.opacity(0.78))
                }.frame(width: reviewing ? 126 : nil, height: row).contentShape(Rectangle())
            }
            .accessibilityLabel("\(photo.subject), \(photo.time), \(photo.score), \(photo.band.rawValue)")
            .accessibilityValue(selected ? "Selected" : "Not selected")
            .accessibilityHint("Preview photo")
            .accessibilityIdentifier("lightTable.\(photo.id)")
        }
    }

    private var differences: some View {
        let changes = session.changes
        let previous = session.previous.last?.picks ?? []
        let added = session.current.picks.subtracting(previous).count
        let removed = previous.subtracting(session.current.picks).count
        let edited = session.current.look != session.previous.last?.look
        return HStack(spacing: 0) {
            Button {
                session.undo()
                showingPrevious = false
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward").font(.subheadline)
                    .frame(width: 80, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Restore previous round")
            VStack(spacing: 1) {
                Text(session.current.direction).font(.subheadline.bold()).lineLimit(1)
                Text(edited ? "24 edited · \(added) added · \(removed) removed" : "\(added) added · \(removed) removed")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
            }.frame(maxWidth: .infinity)
            ForEach([true, false], id: \.self) { backward in
                Button {
                    session.step(in: changes, backward: backward)
                } label: {
                    Image(systemName: backward ? "chevron.left" : "chevron.right")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(changes.isEmpty)
                .accessibilityLabel(backward ? "Previous change" : "Next change")
            }
        }.padding(.horizontal, 8).frame(height: 44).background(.white.opacity(0.09))
    }

    private var reviewStrip: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\((prints.firstIndex(of: frame) ?? 0) + 1) of \(count)").font(.headline)
                Spacer()
                Text("Sample only · Nothing will be saved").font(.footnote).foregroundStyle(.secondary)
            }.padding(.horizontal, 18).frame(height: 54)
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) { thumbnails(row: 144) }
                        .padding(.horizontal, 12)
                }
                .defaultScrollAnchor(.center, for: .alignment)
                .scrollIndicators(.hidden)
                .onChange(of: prints, initial: true) { reader.scrollTo(session.focus, anchor: .center) }
                .onChange(of: session.focus) { withAnimation { reader.scrollTo(session.focus, anchor: .center) } }
            }
        }.frame(height: 198)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                if reviewing {
                    mode = .browse
                } else {
                    direction = ""
                    mode = .compose
                }
            } label: {
                Label(
                    reviewing ? "All photos" : "New round",
                    systemImage: reviewing ? "square.grid.3x3" : "wand.and.stars"
                )
                .frame(maxWidth: .infinity, minHeight: 50).background(.white.opacity(0.14), in: Capsule())
            }
            Button {
                if reviewing {
                    mode = .finished
                } else {
                    if !session.current.picks.contains(frame.id), let first = session.review.first {
                        session.focus = first.id
                    }
                    mode = .review
                }
            } label: {
                HStack {
                    Text(reviewing ? "Finish sample" : "Review \(count)")
                    Image(systemName: reviewing ? "checkmark" : "chevron.forward").font(.subheadline.bold())
                }.frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(.black).background(.white, in: Capsule())
            }.disabled(count == 0).opacity(count == 0 ? 0.45 : 1)
        }.font(.headline).lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 16).frame(height: 74)
    }

    private func changeSelection() {
        if reviewing {
            session.removeFromReview()
            if count == 0 {
                enlarged = false
                mode = .browse
            }
        } else {
            session.toggle(frame.id)
        }
    }

    private var composer: some View {
        let proposal = session.proposal(direction)
        let unchanged = proposal?.look == session.current.look && proposal?.picks == session.current.picks
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("New round").font(.title2.bold())
                HStack {
                    TextField("Pick top 3 or make it more artsy", text: $direction)
                        .focused($typing).submitLabel(.done).onSubmit { typing = false }
                        .autocorrectionDisabled().padding(.leading, 16)
                    Button {
                        if let proposal {
                            typing = false
                            session.apply(proposal)
                            mode = .browse
                        }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.largeTitle).foregroundStyle(.white)
                            .frame(width: 48, height: 48).contentShape(Rectangle())
                    }.accessibilityLabel("Run round").disabled(proposal == nil || unchanged)
                        .opacity(proposal == nil || unchanged ? 0.35 : 1)
                }.background(.white.opacity(0.14), in: Capsule())
                Text(
                    unchanged
                        ? "Already applied. Try another direction."
                        : proposal.map {
                            "\($0.picks.count) selected · \($0.look.rawValue) · Run on all 24"
                        } ?? "Offline sample. Try top 1–24 or a direction below."
                )
                .font(.footnote).foregroundStyle(.secondary)
                ForEach(
                    [
                        "Pick top 3", "Include optional", "Sure picks", "Make it more artsy", "Black & white",
                        "Original color",
                    ], id: \.self
                ) { example in
                    Button {
                        direction = example
                        typing = false
                    } label: {
                        HStack {
                            Text(example)
                            Spacer()
                            Image(systemName: "arrow.up.left").foregroundStyle(.secondary)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                }
            }.padding(20)
        }.scrollDismissesKeyboard(.interactively)
    }

    private var receipt: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "checkmark.circle.fill").font(.largeTitle)
            Text("\(count) reviewed").font(.title.bold())
            Text("Sample complete. Nothing was saved.").foregroundStyle(.secondary)
            Spacer()
            Button { dismiss() } label: {
                Text("Back to Prototype Lab").font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(.black).background(.white, in: Capsule())
            }
        }.padding(20)
    }
}

private struct Proof: View {
    let frame: CoastFrame
    let look: LightTableSession.Look
    var fit = false
    var alignment: Alignment = .center

    var body: some View {
        GeometryReader { proxy in
            if CoastAtlas.images.indices.contains(frame.id) {
                Image(uiImage: CoastAtlas.images[frame.id]).resizable()
                    .aspectRatio(contentMode: fit ? .fit : .fill)
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: alignment).clipped()
                    .saturation(look == .mono ? 0 : look == .artsy ? 0.45 : 1)
                    .contrast(look == .original ? 1 : 1.24)
                    .colorMultiply(look == .artsy ? Color(red: 0.74, green: 0.91, blue: 1) : .white)
            }
        }
    }
}

private struct BandSymbol: View {
    let band: CoastBand
    var body: some View {
        Image(systemName: band == .picks ? "star.fill" : band == .maybe ? "circle.fill" : "minus")
            .font(.system(size: band == .maybe ? 6 : 10, weight: .bold)).frame(width: 11)
    }
}

private struct CheckMark: View {
    let selected: Bool
    var body: some View {
        Circle().fill(selected ? Color.blue : .black.opacity(0.25))
            .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
            .overlay {
                if selected { Image(systemName: "checkmark").resizable().scaledToFit().scaleEffect(0.52) }
            }.shadow(radius: 2)
    }
}
