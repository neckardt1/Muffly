import SwiftUI
import Testing
@testable import Muffly

@MainActor
struct PhotoDisplayTests {
    @Test func overlappingRequestsPreserveAnotherScreenAndIgnoreLateRelease() {
        let a = UUID(), b = UUID()
        var idle = false
        var changes: [Bool] = []
        let requests = ScreenAwakeRequests(read: { idle }, write: { idle = $0; changes.append($0) })
        requests.set(a, active: true)
        requests.set(a, active: true)
        requests.set(b, active: true)
        requests.set(a, active: false)
        requests.set(a, active: false)
        #expect(idle && changes == [true])
        requests.set(b, active: false)
        #expect(!idle && changes == [true, false])
        idle = true
        requests.set(a, active: true)
        requests.set(a, active: false)
        #expect(idle && changes.count == 2)
    }

    @Test func visibleLocalWorkFollowsScenePreferenceAndUnmount() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defer { defaults.removeObject(forKey: PhotoDisplay.preference) }
        var awake = false
        let requests = ScreenAwakeRequests(read: { awake }, write: { awake = $0 })
        func page(visible: Bool = true, preparing: Bool = true, phase: ScenePhase = .active) -> some View {
            Color.clear.modifier(PhotoDisplay(visible: visible, preparing: preparing, requests: requests))
                .defaultAppStorage(defaults)
                .environment(\.scenePhase, phase)
        }
        let controller = UIHostingController(rootView: page(preparing: false))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        func check(_ expected: Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await Task.sleep(for: .milliseconds(80))
            for _ in 0..<100 where awake != expected { try await Task.sleep(for: .milliseconds(10)) }
            #expect(awake == expected, sourceLocation: sourceLocation)
        }
        try await check(false)
        controller.rootView = page()
        try await check(true)
        controller.rootView = page(phase: .inactive)
        try await check(false)
        controller.rootView = page(phase: .background)
        try await check(false)
        controller.rootView = page()
        try await check(true)
        controller.rootView = page(visible: false)
        try await check(false)
        controller.rootView = page(visible: false, preparing: false)
        controller.rootView = page(visible: false)
        try await check(false)
        controller.rootView = page()
        try await check(true)
        defaults.set(false, forKey: PhotoDisplay.preference)
        try await check(false)
        defaults.set(true, forKey: PhotoDisplay.preference)
        try await check(true)
        controller.rootView = page(preparing: false)
        try await check(false)
        controller.rootView = page()
        try await check(true)
        window.rootViewController = nil
        try await check(false)
    }
}
