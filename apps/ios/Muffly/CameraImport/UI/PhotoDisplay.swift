import SwiftUI

/// The idle timer belongs to the application. Release only our override, once
/// the last visible owner is done. A pre-existing request survives our visit.
@MainActor
final class ScreenAwakeRequests {
    static let shared = ScreenAwakeRequests(
        read: { UIApplication.shared.isIdleTimerDisabled },
        write: { UIApplication.shared.isIdleTimerDisabled = $0 }
    )

    private let read: () -> Bool
    private let write: (Bool) -> Void
    private var owners = Set<UUID>()
    private var changed = false

    init(read: @escaping () -> Bool, write: @escaping (Bool) -> Void) {
        self.read = read
        self.write = write
    }

    func set(_ owner: UUID, active: Bool) {
        if active {
            guard owners.insert(owner).inserted, owners.count == 1 else { return }
            changed = !read()
            if changed { write(true) }
        } else if owners.remove(owner) != nil && owners.isEmpty && changed {
            changed = false
            write(false)
        }
    }
}

struct PhotoDisplay: ViewModifier {
    static let preference = "photos.keepScreenAwake"
    @AppStorage(Self.preference) private var enabled = true
    @Environment(\.scenePhase) private var phase
    @State private var owner = UUID()
    @State private var mounted = false
    let visible: Bool
    let preparing: Bool
    var requests: ScreenAwakeRequests = .shared

    func body(content: Content) -> some View {
        content
            .onAppear { mounted = true }
            .onChange(of: mounted && visible && enabled && phase == .active && preparing, initial: true) {
                _, active in requests.set(owner, active: active)
            }
            .onDisappear {
                mounted = false
                requests.set(owner, active: false)
            }
    }
}

extension ImportModel {
    // A staged upload can run in URLSession. Polling the server, waiting for
    // the user and simply browsing for USB devices never need a lit screen.
    var preparingLocalPhotos: Bool {
        guard !stopped, !isStopping else { return false }
        if copying && copyError == nil && !copy.safeToUnplug { return true }
        if inboxProgress != nil { return true }
        return processing && error == nil && !progress.canBackground &&
            [.preparing, .transferring, .reading].contains(progress.stage)
    }
}
