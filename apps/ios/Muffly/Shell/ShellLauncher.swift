import SwiftUI

extension ShellCatalog.Entry {
    var icon: String { module?.icon ?? "rectangle.on.rectangle.angled" }
    var color: Color { module?.color ?? .indigo }

    fileprivate var launcherArtwork: ImageResource? {
        switch module {
        case .tasks: .launcherTasks
        case .habits: .launcherHabits
        case .photos: .launcherPhotos
        case .books: .launcherAudiobooks
        case .nounly: .launcherNounly
        case .alarm: .launcherAlarm
        case .sites: .launcherSites
        case .lighting: .launcherLighting
        case .account, nil: nil
        }
    }
}

struct AppBadge: View {
    let count: Int
    var body: some View {
        Text(count > 99 ? "99+" : String(count))
            .font(.caption2.bold()).foregroundStyle(.white)
            .padding(.horizontal, 4).frame(minWidth: 18, minHeight: 18)
            .background(.red, in: Capsule()).fixedSize().offset(x: 9, y: -5)
            .accessibilityLabel("\(count) updates")
    }
}

struct ShellLauncher: View {
    let account: PhotoAccount
    private var owner: UUID? { account.userID }
    @State private var showLab = false
    let catalog: ShellCatalog
    let now: Date
    let failed: Bool
    let refresh: () async -> Void
    let select: (MufflyLink) -> Void
    let standard: () -> Void
    let read: (UUID) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                tiles(catalog.primary, includeLab: true)
                if !catalog.more.isEmpty {
                    Text("More").font(.headline).accessibilityAddTraits(.isHeader)
                    tiles(catalog.more)
                }
                if catalog.screen(catalog.home) != nil {
                    Button("Standard Home", systemImage: "house", action: standard)
                }
                if failed {
                    Button("Retry app updates", systemImage: "arrow.clockwise") { Task { await refresh() } }
                }
                ForEach(catalog.due(at: now)) { notice in
                    Divider()
                    HStack {
                        Button {
                            read(notice.id)
                            select(catalog.destination(notice))
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(notice.title).font(.headline)
                                Text(notice.body).font(.subheadline).foregroundStyle(.secondary)
                            }
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Button("Mark as read", systemImage: "checkmark.circle") { read(notice.id) }
                            .labelStyle(.iconOnly).frame(width: 44, height: 44)
                    }
                }
            }
            .padding(.horizontal).padding(.vertical, 32)
        }
        .onAppear { Task { await refresh() } }
        .refreshable { await refresh() }
        .onChange(of: owner) { showLab = false }
        .fullScreenCover(isPresented: $showLab) {
            PrototypeLab(journal: PilotJournal(owner: owner),
                         api: owner.map { AccountAPI(account: account, owner: $0) }).id(owner)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func tiles(_ apps: [ShellCatalog.Entry], includeLab: Bool = false) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 22) {
            ForEach(apps) { app in
                Button {
                    select(app.link)
                } label: {
                    VStack {
                        ZStack {
                            if let artwork = app.launcherArtwork {
                                Image(artwork).resizable().accessibilityHidden(true)
                            } else {
                                app.color
                                Image(systemName: app.icon).font(.title).foregroundStyle(.white)
                            }
                        }
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        .overlay(alignment: .topTrailing) {
                            if app.badge > 0 { AppBadge(count: app.badge) }
                        }
                        Text(app.title).font(.subheadline).foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.plain)
            }
            if includeLab {
                Button { showLab = true } label: {
                    VStack {
                        Image(systemName: "testtube.2")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 56, height: 56)
                            .background(.indigo.gradient, in: RoundedRectangle(cornerRadius: 14))
                        Text("Prototype Lab").font(.subheadline).foregroundStyle(.primary)
                    }
                }.buttonStyle(.plain)
            }
        }
    }
}
