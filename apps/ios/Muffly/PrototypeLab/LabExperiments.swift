import SwiftUI

/// Register complete, compiled trials. Use the decision allowed by muffly_prototype_feedback
/// (photos.pipeline for Photos) and a new revision when the comparison changes.
/// The content owns its sample state and reports the current screen with .labScreen(...).
struct LabExperiment {
    static let catalog: [Self] = [.morningBrief, .photoPipeline]

    struct Variant: Identifiable {
        let id: String
        let title: String
        let detail: String

        init(id: String, title: String, detail: String = "") {
            precondition(id.range(of: #"^[a-z][a-z0-9-]{0,47}$"#, options: .regularExpression) != nil)
            self.id = id
            self.title = title
            self.detail = detail
        }
    }

    let id: String
    let revision: String
    let heading: String
    let question: String
    let task: String
    let variants: [Variant]
    let content: @MainActor (String) -> AnyView

    init<Content: View>(id: String, revision: String, heading: String, question: String, task: String,
                        variants: [Variant], @ViewBuilder content: @escaping @MainActor (String) -> Content) {
        precondition(revision.range(of: #"^[a-z0-9-]{1,64}$"#, options: .regularExpression) != nil)
        precondition(!variants.isEmpty && Set(variants.map(\.id)).count == variants.count)
        self.id = id
        self.revision = revision
        self.heading = heading
        self.question = question
        self.task = task
        self.variants = variants
        self.content = { AnyView(content($0)) }
    }
}

/// Keep a visited variant's local navigation and edits while switching. Inactive
/// panes cannot handle taps, be read by VoiceOver or report voice context.
struct LabStage: View {
    let decision: CameraDecision
    let selected: GalleryVariant
    let voice: LabVoice
    @State private var visited = Set<GalleryVariant>()
    @State private var screens = [GalleryVariant: LabScreen]()

    var body: some View {
        Group {
            if case .experiment = decision {
                // Keep local trial state without leaving the other runs' controls in the accessibility tree.
                TabView(selection: .constant(selected)) {
                    ForEach(decision.variants) { variant in
                        content(variant)
                            .onPreferenceChange(LabScreenKey.self) { screens[variant] = $0 }
                            .tag(variant)
                            .toolbar(.hidden, for: .tabBar)
                    }
                }
                .tabViewStyle(.tabBarOnly)
            } else {
                ZStack {
                    ForEach(decision.variants) { variant in
                        let active = selected == variant
                        if active || visited.contains(variant) {
                            content(variant)
                                .onPreferenceChange(LabScreenKey.self) { screens[variant] = $0 }
                                .opacity(active ? 1 : 0)
                                .allowsHitTesting(active)
                                .accessibilityHidden(!active)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onChange(of: selected, initial: true) {
            visited.insert(selected)
            voice.screen = screens[selected] ?? .gallery
        }
        .onChange(of: screens[selected]) { voice.screen = screens[selected] ?? .gallery }
    }

    @ViewBuilder private func content(_ variant: GalleryVariant) -> some View {
        if case .experiment(let trial) = decision {
            trial.content(variant.id)
        } else {
            switch variant {
            case .lightTable: LightTable()
            case .originalCut, .cut: CutView()
            case .closeLook: CloseLook()
            default: GalleryTrial(variant: variant)
            }
        }
    }
}

struct LabSwitcher: View {
    let decision: CameraDecision
    let selected: GalleryVariant
    let select: (GalleryVariant) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if decision.variants.count <= 5 {
                segments(titles: true)
                segments(titles: false)
            }
            Menu {
                ForEach(decision.variants) { variant in
                    Button {
                        choose(variant)
                    } label: {
                        let name = decision.badge(variant) + " · " + decision.title(variant)
                        if variant == selected { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                    .accessibilityIdentifier("switch-" + variant.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Text(decision.badge(selected)).bold()
                    Text(decision.title(selected)).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
                }.padding(.horizontal, 12).frame(height: 36).background(.primary.opacity(0.1), in: Capsule())
            }.buttonStyle(.plain).accessibilityIdentifier("lab-switcher")
        }
    }

    private func choose(_ variant: GalleryVariant) {
        guard variant != selected else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        select(variant)
    }

    private func segments(titles: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(decision.variants) { variant in
                let active = selected == variant
                Button { choose(variant) } label: {
                    HStack(spacing: 5) {
                        Text(decision.badge(variant)).fontWeight(.bold)
                        if titles {
                            Text(decision.title(variant)).font(.subheadline.weight(.medium))
                        }
                    }
                    .lineLimit(1).fixedSize().padding(.horizontal, titles ? 11 : 5)
                    .frame(minWidth: 44, minHeight: 34)
                    .background(active ? Color(uiColor: .systemGray3) : .clear, in: Capsule())
                    .foregroundStyle(active ? Color.primary : Color.secondary)
                    .frame(height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(decision.badge(variant) + ", " + decision.title(variant))
                .accessibilityIdentifier("switch-" + variant.id)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .fixedSize().padding(.horizontal, 3)
        .background { Capsule().fill(.primary.opacity(0.09)).frame(height: 40) }
    }
}
