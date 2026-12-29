import SwiftUI

struct PhotoStrip: View {
    let previews: [PickPreview]
    @Binding var index: Int
    @State private var inspecting = false

    var body: some View {
        VStack(spacing: 12) {
            TabView(selection: $index) {
                ForEach(previews.indices, id: \.self) { position in
                    if let image = UIImage(data: previews[position].data) {
                        Button {
                            index = position
                            inspecting = true
                        } label: {
                            Image(uiImage: image).resizable().scaledToFit()
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.caption.bold()).foregroundStyle(.white)
                                        .padding(8).background(.black.opacity(0.55), in: Circle())
                                        .padding(10)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Pick \(position + 1) of \(previews.count), \(previews[position].filename)")
                        .accessibilityHint("View full screen and zoom")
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
        .fullScreenCover(isPresented: $inspecting) {
            if previews.indices.contains(index) {
                let preview = previews[index]
                PhotoViewer(index: index, count: previews.count, source: .preview(preview.data),
                            name: preview.filename, move: move) {
                    Text(preview.filename).font(.subheadline).multilineTextAlignment(.center)
                    if let frame = preview.selection {
                        Text(frame.label).font(.subheadline.weight(.semibold)).monospacedDigit()
                    }
                }
            } else {
                Button("Done") { inspecting = false }
            }
        }
    }

    private func move(_ step: Int) {
        guard previews.indices.contains(index + step) else { return }
        index += step
    }
}
