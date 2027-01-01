import UIKit
import UserNotifications
import Observation

@MainActor
final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        PhotoTransfers.shared.reconcileRawParts()
        PhotoBackground.register()
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == PhotoTransfers.identifier else { completionHandler(); return }
        PhotoBackground.continueBriefly()
        PhotoTransfers.shared.reconnect(completion: completionHandler)
        Task {
            await ImportModel.shared.finishSavedWork()
            PhotoBackground.endGrace()
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await PushDevice.shared.register(token) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushDevice.shared.registrationFailed(error)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler complete: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        let action = PushAction(notification.request)
        Task { @MainActor in
            let show = await PushDevice.shared.shouldPresent(action)
            complete(show ? [.banner] : [])
        }
    }

    // UIKit may finish a launch in this completion. Acknowledge on the main
    // actor without waiting on Keychain, an account refresh or navigation.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler complete: @escaping @Sendable () -> Void) {
        let action = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? PushAction(response.notification.request) : nil
        Task { @MainActor in
            if let action { PushDevice.shared.enqueue(action) }
            complete()
        }
    }
}

// Only copy routing primitives across the notification delegate's queue.
enum PushAction: Equatable, Sendable {
    case dot(String), device(String, String, String?)
    case local(String, String, String?, Bool), review(String), inbox(String), test, unknown

    init(_ request: UNNotificationRequest) {
        let info = request.content.userInfo
        if request.trigger is UNPushNotificationTrigger {
            self = Self.remote(info)
        } else if request.identifier == PushDevice.localTestID {
            self = .test
        } else if let owner = info["dotOwner"] as? String, let notice = info["dotNotice"] as? String {
            self = .local(owner, notice, info["target"] as? String, info["custom"] as? Bool ?? false)
        } else if let owner = info["reviewOwner"] as? String {
            self = .review(owner)
        } else if let owner = info["inboxOwner"] as? String {
            self = .inbox(owner)
        } else { self = .unknown }
    }

    static func remote(_ info: [AnyHashable: Any]) -> Self {
        guard let kind = info["muffly"] as? String else { return .unknown }
        if kind == "dot" {
            guard let notice = info["dotNotice"] as? String else { return .unknown }
            return .dot(notice)
        }
        guard let device = info["device"] as? String else { return .unknown }
        return .device(kind, device, info["owner"] as? String)
    }
}

@MainActor @Observable
final class PushDevice {
    static let shared = PushDevice()
    static let configured = Bundle.main.object(forInfoDictionaryKey: "MufflyPushEntitlements") as? String == "Muffly.entitlements"
    private var api: AccountAPI?
    @ObservationIgnored private var updating: Task<Void, Never>?
    @ObservationIgnored private var tap = 0
    static var production: Bool { configured && !_isDebugAssertConfiguration() }
    nonisolated static let localTestID = "com.neckardt.Muffly.local-test"
    enum Registration: Equatable {
        case idle, requesting, syncing, registered, failed(String)
    }
    private(set) var registration = Registration.idle
    private(set) var test = PushTest()

    struct Destination: Equatable {
        let owner: UUID
        let link: MufflyLink
        var notice: UUID? = nil
    }
    var destination: Destination?

    private(set) var pendingTap: (id: Int, action: PushAction)?

    func cancelPendingTap() {
        tap += 1
        pendingTap = nil
        destination = nil
    }

    func enqueue(_ action: PushAction) {
        // Even a malformed tap supersedes a slower lookup.
        cancelPendingTap()
        pendingTap = (tap, action)
    }

    func resolvePendingTap(_ id: Int) async {
        guard let pendingTap, pendingTap.id == id, UIApplication.shared.isProtectedDataAvailable else { return }
        self.pendingTap = nil
        switch pendingTap.action {
        case .dot(let notice): _ = await remoteNotice(notice, tapped: true)
        case .device(let kind, let device, let owner): openRemote(kind: kind, device: device, owner: owner)
        case .local(let owner, let notice, let target, let custom):
            openNotice(owner: owner, notice: notice, target: target, custom: custom)
        case .review(let owner): openReview(owner: owner)
        case .inbox(let owner): openReview(owner: owner, inbox: true)
        case .test, .unknown: break
        }
    }

    func shouldPresent(_ action: PushAction) async -> Bool {
        switch action {
        case .dot(let notice): return await remoteNotice(notice, tapped: false)
        case .test: return true
        case .local(let raw, _, _, _):
            guard !Self.configured, let owner = UUID(uuidString: raw) else { return false }
            return ImportModel.shared.account.userID == owner && DotAlerts.enabled(owner)
        case .review(let raw), .inbox(let raw):
            guard let owner = UUID(uuidString: raw) else { return false }
            return ImportModel.shared.account.userID == owner
        case .device, .unknown: return false
        }
    }

    private let reviewID = "com.neckardt.Muffly.photo-review"

    // The signed-in phone already has the review thumbnails. No APNs
    // registration, provider key or extra permission prompt is required.
    func reviewReady(for owner: UUID, account: PhotoAccount) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus),
              account.userID == owner else { return }
        let content = UNMutableNotificationContent()
        content.title = "Photo picks ready"
        content.body = "Tap to review your suggestions in Muffly."
        content.sound = .default
        content.userInfo = ["reviewOwner": owner.uuidString]
        try? await center.add(UNNotificationRequest(identifier: reviewID, content: content, trigger: nil))
        if account.userID != owner { clearReview() }
    }

    func inboxReady(_ batch: InboxReceipt, for owner: UUID, account: PhotoAccount) async throws {
        let center = UNUserNotificationCenter.current()
        guard account.userID == owner else { throw CancellationError() }
        let content = UNMutableNotificationContent()
        content.title = "Muffly Inbox processed"
        content.body = batch.suggestions > 0 ? "Review your picks in Muffly." : "Check your batch in Muffly."
        content.sound = .default
        content.userInfo = ["inboxOwner": owner.uuidString]
        let id = "com.neckardt.Muffly.inbox." + batch.id.uuidString
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        if account.userID != owner { center.removeDeliveredNotifications(withIdentifiers: [id]) }
    }

    func openReview(owner: String, inbox: Bool = false) {
        let model = ImportModel.shared
        model.account.restoreIfUnlocked()
        guard let signedIn = model.account.userID, UUID(uuidString: owner) == signedIn else { return }
        // Take the user to the destination immediately, even if a fetch has yet
        // to finish. Awaiting background reconciliation before navigating can
        // unexpectedly redirect the user after they have moved to another app.
        destination = .init(owner: signedIn, link: .photos(inbox ? .main : .review))
    }

    func openNotice(owner: String, notice: String, target: String?, custom: Bool) {
        let account = ImportModel.shared.account
        account.restoreIfUnlocked()
        guard !Self.configured, let signedIn = account.userID, UUID(uuidString: owner) == signedIn, DotAlerts.enabled(signedIn),
              let id = UUID(uuidString: notice) else { return }
        destination = .init(owner: signedIn, link: ShellCatalog.Notice.destination(target, custom: custom), notice: id)
    }

    // APNs only supplies an opaque ID. Resolve it against a fresh authenticated
    // directory, even if we have an older copy of this notice on this phone.
    func remoteNotice(_ notice: String, tapped: Bool) async -> Bool {
        guard Self.configured, let id = UUID(uuidString: notice) else { return false }
        let current = tap
        let account = ImportModel.shared.account
        account.restoreIfUnlocked()
        guard let owner = account.userID, DotAlerts.enabled(owner) else { return false }
        let session = AccountAPI(account: account, owner: owner)
        guard let data = try? await session.rpc("muffly_shell", ["p_owner": session.id]),
              session.active, current == tap, DotAlerts.enabled(owner),
              let link = try? ShellCatalog.decode(data).alertDestination(id, at: .now) else { return false }
        test.arrived(id)
        if tapped { destination = .init(owner: owner, link: link, notice: id) }
        return true
    }

    private func openRemote(kind: String, device: String, owner: String?) {
        let account = ImportModel.shared.account
        account.restoreIfUnlocked()
        guard Self.configured, let signedIn = account.userID, registeredOwner == signedIn,
              let id = UUID(uuidString: device), id == installation else { return }
        if let owner, UUID(uuidString: owner) != signedIn { return }
        switch kind {
        case "habits": destination = .init(owner: signedIn, link: .home)
        case "photos": destination = .init(owner: signedIn, link: .photos(.main))
        default: break
        }
    }

    func clearReview() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [reviewID])
        center.removeDeliveredNotifications(withIdentifiers: [reviewID])
    }

    private var installation: UUID? {
        get { UserDefaults.standard.string(forKey: "pushInstallation").flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString.lowercased(), forKey: "pushInstallation") }
    }

    private var registeredOwner: UUID? {
        get { UserDefaults.standard.string(forKey: "pushOwner").flatMap(UUID.init(uuidString:)) }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "pushOwner") }
    }

    // Retire locally before network I/O. Only opaque installation and owner
    // IDs survive sign-out. Another account never retries these requests.
    private var removals = UserDefaults.standard.dictionary(forKey: "pushRemovals") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(removals, forKey: "pushRemovals") }
    }
    private var preferences = Set(UserDefaults.standard.stringArray(forKey: "pushPreferencesPending") ?? []) {
        didSet { UserDefaults.standard.set(Array(preferences), forKey: "pushPreferencesPending") }
    }

    func syncPending(for owner: UUID?) -> Bool {
        guard let id = owner?.uuidString.lowercased() else { return false }
        return preferences.contains(id) || removals.values.contains(id)
    }

    private func retire(_ fallback: UUID?) {
        if let id = installation?.uuidString.lowercased(), removals[id] == nil,
           let owner = registeredOwner ?? api?.owner ?? fallback {
            removals[id] = owner.uuidString.lowercased()
        }
        registeredOwner = nil
    }

    func connect(_ account: PhotoAccount) async {
        guard let owner = account.userID else { return }
        let session = AccountAPI(account: account, owner: owner)
        guard Self.configured else {
            if installation != nil {
                retire(owner)
                UIApplication.shared.unregisterForRemoteNotifications()
            }
            if removals.values.contains(session.id) { await update(.remove, session) }
            return
        }
        if let previous = api?.owner ?? registeredOwner, previous != owner { stop() }
        // Upgrading from local delivery must retire scheduled alerts even offline.
        DotAlerts.cancelLocal(owner)
        if !DotAlerts.enabled(owner) { await DotAlerts.dismissDelivered(for: owner, account: account) }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard session.active else { return }
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            api = session
            registration = .requesting
            UIApplication.shared.registerForRemoteNotifications()
        case .denied: if api != nil || installation != nil { stop(owner: owner) }
        default: break
        }
        if removals.values.contains(session.id) { await update(.remove, session) }
        if preferences.contains(session.id), registeredOwner == owner { await update(.alerts, session) }
    }

    func register(_ token: String) async {
        guard let api, api.active else { return }
        registration = .syncing
        await update(.register(token), api)
    }

    func registrationFailed(_ error: Error) {
        guard api?.active == true else { return }
        registration = .failed("Apple registration failed (iOS \((error as NSError).code)).")
    }

    func testLocal() async throws {
        let content = UNMutableNotificationContent()
        content.title = "Muffly local test"
        content.body = "This alert came from your iPhone."
        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.localTestID, content: content, trigger: nil))
    }

    func canTestPush(for owner: UUID) -> Bool {
        Self.production && registration == .registered && UIApplication.shared.isRegisteredForRemoteNotifications &&
            api?.owner == owner && api?.active == true && registeredOwner == owner && installation != nil &&
            DotAlerts.enabled(owner) && !syncPending(for: owner)
    }

    func testPush(for owner: UUID) async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard canTestPush(for: owner), let api, let installation, test.state != .sending else { return }
        guard settings.authorizationStatus.canNotify else {
            test.state = .failed("Allow notifications in iOS before testing push.")
            return
        }
        test.state = .sending
        do {
            let data = try await api.rpc("muffly_test_alert", ["p_owner": api.id,
                "p_installation": installation.uuidString.lowercased()])
            let id = try JSONDecoder().decode(UUID.self, from: data)
            guard api.active, self.installation == installation else { return }
            test.queued(id)
        } catch {
            guard api.active, self.installation == installation else { return }
            test.state = .failed("Push request unconfirmed \(Self.errorCode(error)). Retry when connected.")
        }
    }

    private static func errorCode(_ error: Error) -> String {
        if let failure = error as? AccountAPI.HTTPError { return "(HTTP \(failure.status))" }
        return "(iOS \((error as NSError).code))"
    }

    func syncAlerts(for owner: UUID) {
        guard Self.configured else { return }
        preferences.insert(owner.uuidString.lowercased())
        guard let api, api.owner == owner else { return }
        Task { await update(.alerts, api) }
    }

    private enum Update { case register(String), alerts, remove }

    // Serialize the device writes so a slow registration can't undo a mute
    // or restore the binding after sign-out. Foreground registration retries.
    private func update(_ change: Update, _ session: AccountAPI) async {
        let previous = updating
        let task = Task {
            await previous?.value
            guard session.active else { return }
            let enabled = DotAlerts.enabled(session.owner)
            do {
                switch change {
                case .register(let token):
                    guard api?.owner == session.owner else { return }
                    if registeredOwner != session.owner || installation == nil {
                        registeredOwner = nil
                        installation = UUID()
                    }
                    guard let id = installation else { return }
                    try await session.rpc("muffly_device", ["p_installation": id.uuidString.lowercased(), "p_token": token,
                        "p_sandbox": _isDebugAssertConfiguration(), "p_dot_alerts": enabled])
                    guard session.active, api?.owner == session.owner, installation == id else { return }
                    registeredOwner = session.owner
                    registration = .registered
                case .alerts:
                    guard api?.owner == session.owner, registeredOwner == session.owner, let installation else { return }
                    try await session.rpc("muffly_alerts", ["p_installation": installation.uuidString.lowercased(), "p_enabled": enabled])
                    guard self.installation == installation else { return }
                case .remove:
                    for (id, owner) in removals where owner == session.id {
                        guard session.active else { return }
                        try await session.rpc("muffly_device", ["p_installation": id])
                        if installation?.uuidString.lowercased() == id { installation = nil }
                        removals.removeValue(forKey: id)
                    }
                    return
                }
                if session.active && api?.owner == session.owner {
                    if enabled == DotAlerts.enabled(session.owner) { preferences.remove(session.id) }
                }
            } catch {
                if case .register = change, session.active, api?.owner == session.owner {
                    registration = .failed("Muffly registration failed \(Self.errorCode(error)).")
                }
            }
        }
        updating = task
        await task.value
    }

    func stop(owner: UUID? = nil) {
        retire(owner)
        api = nil
        installation = nil
        registration = .idle
        test = PushTest()
        cancelPendingTap()
        clearReview()
        UIApplication.shared.unregisterForRemoteNotifications()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func disconnect(_ account: PhotoAccount) async {
        stop(owner: account.userID)
        guard let owner = account.userID else { return }
        await update(.remove, AccountAPI(account: account, owner: owner))
    }
}

// Only a verified APNs presentation or tap counts. The inbox can refresh
// independently, and the push can reach this phone before the RPC returns.
struct PushTest {
    enum State: Equatable { case idle, sending, queued(UUID), received, failed(String) }
    var state = State.idle
    private var latest: UUID?

    mutating func queued(_ notice: UUID) {
        state = latest == notice ? .received : .queued(notice)
    }

    mutating func arrived(_ notice: UUID) {
        latest = notice
        if state == .queued(notice) { state = .received }
    }
}

extension UNAuthorizationStatus {
    var canNotify: Bool { self == .authorized || self == .provisional || self == .ephemeral }

    var permissionLabel: String {
        switch self {
        case .authorized: "Allowed"
        case .denied: "Denied"
        case .provisional: "Quiet delivery"
        case .ephemeral: "Temporary"
        case .notDetermined: "Not requested"
        @unknown default: "Unknown"
        }
    }
}
