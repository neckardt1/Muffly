import SwiftUI

struct PhotoStrip: View {
    let previews: [PickPreview]
    @Binding var index: Int

    var body: some View {
        VStack(spacing: 12) {
            TabView(selection: $index) {
                ForEach(previews.indices, id: \.self) { position in
                    if let image = UIImage(data: previews[position].data) {
                        Image(uiImage: image).resizable().scaledToFit()
                            .accessibilityLabel("Pick \(position + 1) of \(previews.count)")
                            .tag(position)
                    }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .aspectRatio(1.5, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 18))

            if previews.indices.contains(index), let frame = previews[index].selection {
                Text(frame.label).font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            if previews.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(previews.indices, id: \.self) { position in
                            if let image = UIImage(data: previews[position].data) {
                                Button {
                                    withAnimation { index = position }
                                } label: {
                                    Image(uiImage: image).resizable().scaledToFill()
                                        .frame(width: 58, height: 40)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                        .padding(3)
                                        .overlay {
                                            if index == position {
                                                RoundedRectangle(cornerRadius: 9).strokeBorder(.white, lineWidth: 1.5)
                                            }
                                        }
                                        .opacity(index == position ? 1 : 0.55)
                                }
                                .accessibilityLabel("Show pick \(position + 1)")
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .defaultScrollAnchor(.center, for: .alignment)
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}
