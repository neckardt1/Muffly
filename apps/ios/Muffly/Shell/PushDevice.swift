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

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let kind = response.notification.request.content.userInfo["muffly"] as? String,
              ["habits", "photos"].contains(kind) else { return }
        await MainActor.run { PushDevice.shared.destination = kind }
    }
}

@MainActor @Observable
final class PushDevice {
    static let shared = PushDevice()
    static let configured = Bundle.main.object(forInfoDictionaryKey: "MufflyPushEntitlements") as? String == "Muffly.entitlements"
    private var api: AccountAPI?
    var status: String?
    var destination: String?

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
            if api.active { status = "Registered for habit reminders and finished photo edits." }
        } catch {
            if api.active { status = "Couldn’t save this device. Retry when connected." }
        }
    }

    func stop() {
        api = nil
        status = nil
        destination = nil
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
