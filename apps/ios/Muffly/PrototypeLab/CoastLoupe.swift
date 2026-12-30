import SwiftUI

extension Color {
    static let coastPaper = Color(
        uiColor: UIColor {
            $0.userInterfaceStyle == .dark
                ? UIColor(red: 0.047, green: 0.051, blue: 0.057, alpha: 1)
                : UIColor(red: 0.996, green: 0.99, blue: 0.975, alpha: 1)
        })
    static let coastAmber = Color(red: 1, green: 0.715, blue: 0.415)
    static let coastAccent = Color(
        uiColor: UIColor {
            $0.userInterfaceStyle == .dark
                ? UIColor(red: 1, green: 0.72, blue: 0.43, alpha: 1)
                : UIColor(red: 0.61, green: 0.26, blue: 0.025, alpha: 1)
        })
}

enum CoastAtlas {
    static let images: [UIImage] = {
        guard let atlas = UIImage(named: "PilotCoast")?.cgImage else { return [] }
        let w = atlas.width / 4
        let h = atlas.height / 6
        return (0..<24).compactMap { i in
            let rect = CGRect(x: i % 4 * w + 2, y: i / 4 * h + 2, width: w - 4, height: h - 4)
            return atlas.cropping(to: rect).map { UIImage(cgImage: $0) }
        }
    }()
}

struct PrintImage: View {
    let id: Int
    var body: some View {
        GeometryReader { proxy in
            if CoastAtlas.images.count == 24 {
                Image(uiImage: CoastAtlas.images[id]).resizable().scaledToFill()
                    .frame(width: proxy.size.width, height: proxy.size.height).clipped()
            }
        }.accessibilityHidden(true)
    }
}
struct CoastPrimary: View {
    let title: String
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(.black).background(Color.coastAmber, in: Capsule())
        }
        .buttonStyle(.plain).opacity(enabled ? 1 : 0.43)
    }
}

struct CoastLoupe: View {
    @Bindable var roll: CoastRoll
    @State var index: Int
    @State private var zoomed = false
    let close: () -> Void
    init(roll: CoastRoll, first: Int, close: @escaping () -> Void) {
        self.roll = roll
        _index = State(initialValue: first)
        self.close = close
    }
    var body: some View {
        let selected = roll.selected.contains(index)
        let frame = roll.frames[index]
        VStack(spacing: 0) {
            HStack {
                Button(action: close) {
                    Image(systemName: "chevron.left").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
                }.accessibilityLabel("Back to review").accessibilityIdentifier("closeImage")
                Spacer()
                VStack(spacing: 3) {
                    Text(frame.number).font(.headline)
                    Text("\(frame.time)  ·  \((roll.sorted.firstIndex(of:frame) ?? 0)+1) of \(roll.frames.count)").font(
                        .footnote.monospacedDigit()
                    ).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    zoomed.toggle()
                } label: {
                    Image(systemName: zoomed ? "minus.magnifyingglass" : "plus.magnifyingglass")
                        .font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel(zoomed ? "Actual size" : "Zoom in").accessibilityIdentifier("zoom")
            }.padding(.horizontal, 10).padding(.top, 6)
            TabView(selection: $index) {
                ForEach(roll.sorted) { photo in
                    ZoomPrint(id: photo.id, zoomed: index == photo.id && zoomed)
                        .tag(photo.id).accessibilityIdentifier("large-\(photo.id)")
                }
            }.tabViewStyle(.page(indexDisplayMode: .never))
                .onChange(of: index) {
                    zoomed = false
                    roll.lastFrame = index
                }
            HStack(spacing: 9) {
                Text(frame.score + "/10").font(.title3.bold().monospacedDigit())
                Text(frame.band == .picks ? "Recommended" : frame.band.rawValue).foregroundStyle(.secondary)
                Spacer()
                Button {
                    roll.toggle(index)
                } label: {
                    Label(selected ? "Selected" : "Select", systemImage: selected ? "checkmark.circle.fill" : "circle")
                        .font(.headline).foregroundStyle(selected ? Color.coastAmber : .white).frame(height: 50)
                }.accessibilityIdentifier("toggleImage")
            }.padding(.horizontal, 20)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 3) {
                        ForEach(roll.sorted) { f in
                            Button {
                                index = f.id
                            } label: {
                                PrintImage(id: f.id).frame(width: 51, height: 58)
                                    .opacity(f.id == index ? 1 : 0.62)
                                    .overlay {
                                        Rectangle().strokeBorder(f.id == index ? Color.white : .clear, lineWidth: 2)
                                    }
                            }.id(f.id).accessibilityIdentifier("thumb-\(f.id)")
                        }
                    }.padding(.horizontal, 10)
                }.scrollIndicators(.hidden).onChange(of: index, initial: true) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }.padding(.vertical, 14)
        }.background(Color.black.ignoresSafeArea()).environment(\.colorScheme, .dark)
            .foregroundStyle(.white).accessibilityAction(.escape, close)
    }
}

private struct ZoomPrint: View {
    let id: Int
    let zoomed: Bool
    @State private var scale: CGFloat = 1
    @State private var start: CGFloat = 1
    @State private var offset = CGSize.zero
    @State private var anchor = CGSize.zero
    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            PrintImage(id: id).frame(width: side, height: side)
                .scaleEffect(scale).offset(offset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle()).clipped()
                .onTapGesture(count: 2) {
                    withAnimation(.snappy(duration: 0.21)) { set(scale == 1 ? 2.2 : 1) }
                }
                .simultaneousGesture(
                    MagnifyGesture().onChanged { value in
                        scale = min(5, max(1, start * value.magnification))
                        offset = clamp(offset, side, geo.size)
                    }.onEnded { _ in
                        start = scale
                        anchor = offset
                    }
                )
                .gesture(
                    DragGesture().onChanged { value in
                        offset = clamp(
                            .init(
                                width: anchor.width + value.translation.width,
                                height: anchor.height + value.translation.height), side, geo.size)
                    }.onEnded { _ in anchor = offset }, including: scale > 1 ? .all : .none
                )
                .onChange(of: zoomed) { withAnimation(.snappy(duration: 0.21)) { set(zoomed ? 2.2 : 1) } }
                .onDisappear { set(1) }
        }
    }
    func set(_ x: CGFloat) {
        scale = x
        start = x
        offset = .zero
        anchor = .zero
    }
    func clamp(_ pos: CGSize, _ side: CGFloat, _ size: CGSize) -> CGSize {
        let x = max(0, (side * scale - size.width) / 2)
        let y = max(0, (side * scale - size.height) / 2)
        return .init(width: min(x, max(-x, pos.width)), height: min(y, max(-y, pos.height)))
    }
}
