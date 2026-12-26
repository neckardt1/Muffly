import UIKit
import UserNotifications
import Observation

@MainActor
final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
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
        PushDevice.shared.status = "Registration unavailable. Retry on this iPhone."
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        if notification.request.trigger is UNPushNotificationTrigger {
            guard info["muffly"] as? String == "dot", let notice = info["dotNotice"] as? String,
                  await PushDevice.shared.remoteNotice(notice, tapped: false) else { return [] }
            return [.banner]
        }
        let dot = info["dotOwner"] as? String
        guard let raw = (info["reviewOwner"] as? String) ?? dot, let owner = UUID(uuidString: raw) else { return [] }
        return await MainActor.run {
            guard ImportModel.shared.account.userID == owner,
                  dot == nil || (!PushDevice.configured && DotAlerts.enabled(owner)) else { return [] }
            return [.banner]
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let request = response.notification.request
        let info = request.content.userInfo as? [String: Any] ?? [:]
        await PushDevice.shared.openTap(info.compactMapValues { $0 as? String },
                                        remote: request.trigger is UNPushNotificationTrigger,
                                        custom: info["custom"] as? Bool ?? false)
    }
}

@MainActor @Observable
final class PushDevice {
    static let shared = PushDevice()
    static let configured = Bundle.main.object(forInfoDictionaryKey: "MufflyPushEntitlements") as? String == "Muffly.entitlements"
    private var api: AccountAPI?
    @ObservationIgnored private var updating: Task<Void, Never>?
    @ObservationIgnored private var tap = 0
    var status: String?
    struct Destination: Equatable {
        let owner: UUID
        let link: MufflyLink
        var notice: UUID? = nil
    }
    var destination: Destination?

    func cancelPendingTap() {
        tap += 1
        destination = nil
    }

    func openTap(_ info: [String: String], remote: Bool, custom: Bool) async {
        // Even an expired or malformed tap supersedes a slower lookup.
        cancelPendingTap()
        if remote {
            guard let kind = info["muffly"] else { return }
            if kind == "dot", let notice = info["dotNotice"] {
                _ = await remoteNotice(notice, tapped: true)
            } else if let device = info["device"] {
                openRemote(kind: kind, device: device, owner: info["owner"])
            }
        } else if let owner = info["dotOwner"], let notice = info["dotNotice"] {
            openNotice(owner: owner, notice: notice, target: info["target"], custom: custom)
        } else if let owner = info["reviewOwner"] {
            openReview(owner: owner)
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

    func openReview(owner: String) {
        let model = ImportModel.shared
        model.account.restoreIfUnlocked()
        guard let signedIn = model.account.userID, UUID(uuidString: owner) == signedIn else { return }
        // Take the user to the destination immediately, even if a fetch has yet
        // to finish. Awaiting background reconciliation before navigating can
        // unexpectedly redirect the user after they have moved to another app.
        destination = .init(owner: signedIn, link: .photos(.review))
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
            status = "Registering this iPhone…"
            UIApplication.shared.registerForRemoteNotifications()
        case .denied: if api != nil || installation != nil { stop(owner: owner) }
        default: break
        }
        if removals.values.contains(session.id) { await update(.remove, session) }
        if preferences.contains(session.id), registeredOwner == owner { await update(.alerts, session) }
    }

    func register(_ token: String) async {
        guard let api, api.active else { return }
        await update(.register(token), api)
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
                    status = "Device registered. Remote delivery has not been verified."
                }
            } catch {
                if session.active && api?.owner == session.owner { status = "Couldn’t update this device. Retry when connected." }
            }
        }
        updating = task
        await task.value
    }

    func stop(owner: UUID? = nil) {
        retire(owner)
        api = nil
        installation = nil
        status = nil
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
