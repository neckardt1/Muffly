import SwiftUI

// Combo's change inspector and Contact's inline version switcher, with
// identical local inputs. No camera, photo library or remote model.
struct GalleryTrial: View {
    let variant: GalleryVariant
    @Environment(\.dismiss) private var dismiss
    @State private var roll = CoastRoll()
    @State private var focus: Int?
    @State private var jump: Int?
    @State private var anchor: Int?
    @State private var saved = false

    var body: some View {
        ZStack {
            Color.coastPaper.ignoresSafeArea()
            VStack(spacing: 0) {
                HStack {
                    Button {
                        if roll.comparing != nil { roll.comparing = nil } else { dismiss() }
                    } label: {
                        Label(roll.comparing == nil ? "Lab" : "Gallery", systemImage: "chevron.left")
                            .frame(minHeight: 44)
                    }.accessibilityIdentifier("back")
                    Spacer()
                    Text("\(variant.rawValue)  ·  Sample only").font(.subheadline.weight(.medium)).foregroundStyle(
                        .secondary)
                }.padding(.horizontal, 18)
                if roll.comparing != nil {
                    ScrollView { compare }
                } else {
                    gallery
                }
            }.accessibilityHidden(focus != nil)
            if let id = focus {
                CoastLoupe(roll: roll, first: id) { focus = nil }
            }
        }.buttonStyle(.plain)
            .labScreen(focus != nil ? .photo : roll.comparing != nil ? .compare : roll.byTime ? .time : .score)
            .sensoryFeedback(.selection, trigger: roll.selected.count)
            .alert("Simulated save", isPresented: $saved) {
                Button("Back to Lab") { dismiss() }
                Button("Keep reviewing", role: .cancel) {}
            } message: {
                Text("\(roll.selected.count) selected. Nothing was added to Photos.")
            }
    }

    var gallery: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Point Reyes").font(.title.bold())
                    Text("24 photos  ·  \(roll.selected.count) selected  ·  Round \(roll.round+1)")
                        .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Button {
                    roll.byTime.toggle()
                    anchor = roll.sorted.first?.id
                } label: {
                    Label(roll.byTime ? "Time" : "Score", systemImage: "arrow.up.arrow.down")
                        .font(.subheadline.weight(.semibold)).padding(.horizontal, 12).frame(height: 40)
                        .background(.primary.opacity(0.08), in: Capsule())
                }.accessibilityIdentifier("sort")
            }.padding(.horizontal, 18)
            if variant == .grid && roll.passes.count > 1 { versions }
            HStack(spacing: 0) {
                ForEach(CoastBand.allCases, id: \.self) { band in
                    Button {
                        jump = roll.sorted.first { $0.band == band }?.id
                        anchor = jump
                    } label: {
                        HStack(spacing: 4) {
                            Text(band.rawValue)
                            Text("\(roll.frames.filter { $0.band == band }.count)").foregroundStyle(.secondary)
                            Image(systemName: "arrow.down").font(.caption2)
                        }.font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 48)
                    }
                }
            }
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) {
                    ForEach(roll.sorted) { frame in
                        Group {
                            if variant == .grid { cell(frame) } else { tile(frame) }
                        }.id(frame.id)
                    }
                }.scrollTargetLayout()
            }.scrollPosition(id: $anchor, anchor: .top)
                .onChange(of: focus) {
                    if focus == nil { anchor = roll.lastFrame }
                }
                .task(id: jump) {
                    guard jump != nil else { return }
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { jump = nil }
                }
            HStack(spacing: 14) {
                if variant == .compare || roll.passes.count == 1 {
                    Button(roll.passes.count == 1 ? "Pick top 3" : "Compare rounds") {
                        roll.topThree(compare: variant == .compare)
                    }.font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                        .accessibilityIdentifier("topThree")
                }
                CoastPrimary("Try saving \(roll.selected.count)") { saved = true }
                    .disabled(roll.selected.isEmpty).accessibilityIdentifier("save")
            }.padding(.horizontal, 16).padding(.vertical, 10)
        }
    }
    @ViewBuilder var versions: some View {
        HStack(spacing: 18) {
            ForEach([0, 1], id: \.self) { r in
                Button {
                    roll.round = r
                } label: {
                    Text("Round \(r+1)").font(.subheadline.weight(.semibold))
                        .foregroundStyle(roll.round == r ? Color.coastAccent : Color.secondary)
                        .frame(minHeight: 40)
                        .overlay(alignment: .bottom) {
                            if roll.round == r { Rectangle().fill(Color.coastAccent).frame(height: 2) }
                        }
                }.accessibilityIdentifier("round-\(r)")
            }

            Spacer()
            Text("\(roll.selected.count) selected").font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 20)
    }
    func tile(_ item: CoastFrame) -> some View {
        let chosen = roll.selected.contains(item.id)
        return Rectangle().fill(.clear).aspectRatio(1, contentMode: .fit)
            .overlay {
                Button {
                    roll.lastFrame = item.id
                    focus = item.id
                } label: {
                    PrintImage(id: item.id)
                        .overlay(alignment: .bottomLeading) {
                            if roll.byTime {
                                Text(item.time).font(.caption.bold().monospacedDigit())
                                    .foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 3)
                                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6)).padding(6)
                            }
                        }
                        .opacity(item.band == .low && !chosen ? 0.51 : 1)
                        .overlay(alignment: .top) {
                            LinearGradient(colors: [.black.opacity(0.46), .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: 54)
                        }
                        .overlay(alignment: .topLeading) {
                            HStack(spacing: 3) {
                                if item.band == .picks { Image(systemName: "star.fill").font(.system(size: 9)) }
                                Text(item.score).font(.subheadline.bold().monospacedDigit())
                            }
                            .shadow(color: .black.opacity(0.5), radius: 2).foregroundStyle(.white)
                            .padding(.leading, 10).padding(.top, 10)
                        }.contentShape(Rectangle())
                }.accessibilityLabel("\(item.subject), \(item.time), score \(item.score)")
                    .accessibilityIdentifier("frame-\(item.id)")
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    roll.toggle(item.id)
                } label: {
                    ZStack {
                        Circle().fill(chosen ? Color.coastAmber : Color.black.opacity(0.21))
                        if chosen {
                            Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(
                                .black)
                        } else {
                            Circle().strokeBorder(.white, lineWidth: 1.55)
                        }
                    }.frame(width: 24, height: 24).shadow(color: .black.opacity(0.3), radius: 2)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel((chosen ? "Deselect " : "Select ") + item.subject)
                    .accessibilityIdentifier("pick-\(item.id)")
            }
    }
    func cell(_ frame: CoastFrame) -> some View {
        let selected = roll.selected.contains(frame.id)
        return Color.clear.aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { g in
                    Button {
                        roll.lastFrame = frame.id
                        focus = frame.id
                    } label: {
                        PrintImage(id: frame.id)
                            .frame(width: g.size.width, height: g.size.height).clipped()
                            .opacity(frame.band == .low && !selected ? 0.56 : 1)
                            .overlay(alignment: .bottomLeading) {
                                LinearGradient(
                                    colors: [.clear, .black.opacity(0.62)], startPoint: .top, endPoint: .bottom
                                )
                                .frame(height: 48).overlay(alignment: .bottomLeading) {
                                    Text("\(frame.score)").font(.system(size: 15, weight: .bold, design: .rounded))
                                        .monospacedDigit().foregroundStyle(.white).padding(10)
                                }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if roll.byTime {
                                    Text(frame.time).font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.white).padding(10)
                                }
                            }
                            .overlay { if selected { Rectangle().strokeBorder(Color.coastAmber, lineWidth: 2.5) } }
                            .overlay { if jump == frame.id { Rectangle().strokeBorder(.white, lineWidth: 4) } }
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("frame-\(frame.id)")
                        .accessibilityLabel(
                            "\(frame.subject), \(frame.time), score \(frame.score), \(frame.band.rawValue)")
                }
            }
            .overlay(alignment: .topTrailing) {
                Button {
                    roll.toggle(frame.id)
                } label: {
                    ContactCheck(selected: selected)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("pick-\(frame.id)")
                .accessibilityLabel(selected ? "Deselect \(frame.subject)" : "Select \(frame.subject)")
            }
    }
    @ViewBuilder var compare: some View {
        let i = roll.comparing ?? 0
        let old = roll.passes[0]
        let fresh = roll.selected
        let diff = old.symmetricDifference(fresh)
        let ids = diff.sorted()
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Text("Compare rounds").font(.title.bold()).tracking(-0.75)
                Text(diff.isEmpty ? "Both rounds have the same picks" : "Pick the top 3").font(.headline).lineLimit(2)
                Text("\(old.count) → \(fresh.count) selected  ·  \(diff.count) changes")
                    .foregroundStyle(.secondary).font(.subheadline)
            }.padding(.horizontal, 20).padding(.vertical, 17)
            VStack(alignment: .leading, spacing: 10) {
                Text(fresh.isEmpty ? "No picks in round 2" : "Round 2 picks").font(.headline).padding(.leading, 20)
                ScrollView(.horizontal) {
                    HStack(spacing: 2) {
                        ForEach(fresh.sorted(), id: \.self) { id in
                            PrintImage(id: id).frame(height: 144)
                                .containerRelativeFrame(.horizontal, count: min(3, max(1, fresh.count)), spacing: 2)
                        }
                    }
                }.scrollIndicators(.hidden)
                if !diff.isEmpty {
                    Text(fresh.contains(i) ? "Added to the selection" : "Left out this time")
                        .font(.headline).padding(.leading, 20).padding(.top, 13)
                    HStack(spacing: 13) {
                        PrintImage(id: i).frame(width: 75, height: 75).clipShape(RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 5) {
                            Text(roll.frames[i].subject).font(.headline)
                            Text("Score \(roll.frames[i].score)  ·  \(roll.frames[i].time)").foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal, 20)
                }
            }
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(ids, id: \.self) { id in
                        Button {
                            roll.comparing = id
                        } label: {
                            PrintImage(id: id).frame(width: 65, height: 65)
                                .overlay {
                                    Rectangle().strokeBorder(i == id ? Color.coastAccent : .clear, lineWidth: 3)
                                }
                        }.accessibilityIdentifier("difference-\(id)")
                    }
                }.padding(.horizontal, 14)
            }.scrollIndicators(.hidden).padding(.vertical, 21)
            Spacer()
            VStack(spacing: 7) {
                CoastPrimary("Use round \(roll.round+1)") { roll.comparing = nil }.accessibilityIdentifier("useNew")
                Button("Keep round 1") {
                    roll.round = 0
                    roll.comparing = nil
                }.frame(maxWidth: .infinity, minHeight: 45).accessibilityIdentifier("keepOld")
            }.padding(.horizontal, 20).padding(.bottom, 8)
        }
    }

}

struct ContactCheck: View {
    let selected: Bool
    var body: some View {
        ZStack {
            Circle().fill(selected ? Color.coastAmber : .black.opacity(0.22))
            if selected {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .heavy)).foregroundStyle(Color.black)
            } else {
                Circle().strokeBorder(.white.opacity(0.92), lineWidth: 1.65)
            }
        }.frame(width: 24, height: 24).shadow(color: .black.opacity(0.22), radius: 2, y: 1)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}
