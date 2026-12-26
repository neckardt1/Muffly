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
        guard let owner = (info["reviewOwner"] ?? info["dotOwner"]) as? String else { return [] }
        return await MainActor.run { ImportModel.shared.account.userID?.uuidString == owner ? [.banner] : [] }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        if let owner = info["dotOwner"] as? String, let notice = info["dotNotice"] as? String {
            let target = info["target"] as? String
            let custom = info["custom"] as? Bool ?? false
            await PushDevice.shared.openNotice(owner: owner, notice: notice, target: target, custom: custom)
        } else if let owner = info["reviewOwner"] as? String {
            await PushDevice.shared.openReview(owner: owner)
        } else if let kind = info["muffly"] as? String, ["habits", "photos"].contains(kind) {
            let owner = info["owner"] as? String
            await PushDevice.shared.openRemote(kind: kind, owner: owner)
        }
    }
}

@MainActor @Observable
final class PushDevice {
    static let shared = PushDevice()
    static let configured = Bundle.main.object(forInfoDictionaryKey: "MufflyPushEntitlements") as? String == "Muffly.entitlements"
    private var api: AccountAPI?
    var status: String?
    struct Destination: Equatable {
        let owner: UUID
        let link: MufflyLink
        var notice: UUID? = nil
    }
    var destination: Destination?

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
        guard let signedIn = account.userID, UUID(uuidString: owner) == signedIn,
              let id = UUID(uuidString: notice) else { return }
        destination = .init(owner: signedIn, link: ShellCatalog.Notice.destination(target, custom: custom), notice: id)
    }

    func openRemote(kind: String, owner: String?) {
        let account = ImportModel.shared.account
        account.restoreIfUnlocked()
        guard let signedIn = account.userID else { return }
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

    private var installation: String {
        let key = "pushInstallation"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    func connect(_ account: PhotoAccount) async {
        guard Self.configured, let owner = account.userID else { return }
        let session = AccountAPI(account: account, owner: owner)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard session.active else { return }
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            api = session
            status = "Registering this iPhone…"
            UIApplication.shared.registerForRemoteNotifications()
        case .denied: if api != nil || UserDefaults.standard.string(forKey: "pushInstallation") != nil { await disconnect(account) }
        default: break
        }
    }

    func register(_ token: String) async {
        guard let api, api.active else { return }
        do {
            try await api.rpc("muffly_device", ["p_installation": installation, "p_token": token,
                                                "p_sandbox": _isDebugAssertConfiguration()])
            if api.active { status = "Device registered. Remote delivery has not been verified." }
        } catch {
            if api.active { status = "Couldn’t save this device. Retry when connected." }
        }
    }

    func stop() {
        api = nil
        status = nil
        destination = nil
        clearReview()
        UIApplication.shared.unregisterForRemoteNotifications()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func disconnect(_ account: PhotoAccount) async {
        stop()
        guard UserDefaults.standard.string(forKey: "pushInstallation") != nil else { return }
        guard let owner = account.userID else { return }
        let session = AccountAPI(account: account, owner: owner)
        if (try? await session.rpc("muffly_device", ["p_installation": installation])) != nil {
            UserDefaults.standard.removeObject(forKey: "pushInstallation")
        }
    }
}
