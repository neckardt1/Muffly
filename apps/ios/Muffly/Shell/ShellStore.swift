import Foundation
import Observation
import UserNotifications

// A fresh directory on foreground, Home, Apps, or an explicit deep link.
// Keep the last good view through transient failures, only for this session.
@MainActor @Observable
final class ShellStore {
    private var owner: UUID?
    private var directory = ShellCatalog.fallback
    private var request = 0
    private var loaded = false
    @ObservationIgnored private var scheduling: Task<Void, Never>?
    private(set) var loading = false
    private(set) var failed = false
    private(set) var alertsEnabled = true
    var now = Date.now

    func catalog(for id: UUID?) -> ShellCatalog {
        id != nil && id == owner ? directory : .fallback
    }

    func ready(for id: UUID?) -> Bool {
        id == nil || (owner == id && (loaded || failed))
    }

    func reset() {
        request += 1
        scheduling?.cancel()
        if let owner { DotAlerts.clear(owner) }
        owner = nil
        loaded = false
        directory = .fallback
        loading = false
        failed = false
    }

    func refresh(_ account: PhotoAccount) async {
        guard let id = account.userID else { return }
        if owner != id {
            reset()
            owner = id
            alertsEnabled = DotAlerts.enabled(id)
        }
        request += 1
        let current = request
        loading = true
        defer { if request == current { loading = false } }
        let api = AccountAPI(account: account, owner: id)
        do {
            let data = try await api.rpc("muffly_shell", ["p_owner": api.id])
            guard current == request, api.active, !Task.isCancelled else { return }
            directory = try ShellCatalog.decode(data)
            loaded = true
            failed = false
            now = .now
            // Reconcile local notifications in order. Repeated foreground
            // events must not both deliver the same newly due notice.
            let previous = scheduling
            scheduling = Task { [directory] in
                await previous?.value
                guard self.request == current, api.active else { return }
                await DotAlerts.sync(directory, owner: id) { !Task.isCancelled && self.owner == id && api.active }
            }
        } catch {
            guard current == request, api.active, !Task.isCancelled else { return }
            failed = true
            if let error = error as? AccountAPI.HTTPError, [401, 403].contains(error.status) {
                reset()
                owner = id
                failed = true
            }
        }
    }

    func read(_ notice: UUID, account: PhotoAccount, owner: UUID) async {
        let api = AccountAPI(account: account, owner: owner)
        guard api.active else { return }
        do {
            try await api.rpc("muffly_read", ["p_owner": api.id, "p_id": notice.uuidString.lowercased()])
            guard api.active else { return }
            if self.owner == owner {
                directory.notifications.removeAll { $0.id == notice }
                DotAlerts.remove([notice.uuidString], owner)
            }
            await refresh(account)
        } catch {
            if self.owner == owner && api.active { failed = true }
        }
    }

    func allowAlerts(_ enabled: Bool, account: PhotoAccount) {
        guard let owner = account.userID else { return }
        DotAlerts.allow(enabled, for: owner)
        alertsEnabled = enabled
        PushDevice.shared.syncAlerts(for: owner)
        if !enabled { Task { await DotAlerts.dismissDelivered(for: owner, account: account) } }
        Task { await refresh(account) }
    }
}

@MainActor
enum DotAlerts {
    static func enabled(_ owner: UUID) -> Bool {
        !UserDefaults.standard.bool(forKey: "dot.mute." + owner.uuidString)
    }

    static func allow(_ enabled: Bool, for owner: UUID) {
        UserDefaults.standard.set(!enabled, forKey: "dot.mute." + owner.uuidString)
        if !enabled { clear(owner) }
    }

    static func remove(_ ids: Set<String>, _ owner: UUID) {
        let names = ids.map { "dot." + owner.uuidString + "." + $0 }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: names)
        center.removeDeliveredNotifications(withIdentifiers: names)
    }

    static func cancelLocal(_ owner: UUID) {
        let ids = UserDefaults.standard.stringArray(forKey: "dot.issued." + owner.uuidString) ?? []
        remove(Set(ids), owner)
    }

    static func clear(_ owner: UUID) {
        cancelLocal(owner)
        UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
    }

    // APNs delivery identifiers are assigned by iOS. Muting must clear
    // existing Dot banners even if the directory can't refresh.
    static func dismissDelivered(for owner: UUID, account: PhotoAccount) async {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        guard account.userID == owner, !enabled(owner) else { return }
        center.removeDeliveredNotifications(withIdentifiers: delivered.compactMap {
            let info = $0.request.content.userInfo
            return info["muffly"] as? String == "dot" || info["dotOwner"] as? String == owner.uuidString
                ? $0.request.identifier : nil
        })
    }

    static func sync(_ catalog: ShellCatalog, owner: UUID, current: () -> Bool) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        let pending = await center.pendingNotificationRequests()
        if PushDevice.configured {
            let delivered = await center.deliveredNotifications()
            guard current() else { return }
            center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter { $0.hasPrefix("dot.") })
            center.removeDeliveredNotifications(withIdentifiers: delivered.compactMap {
                let info = $0.request.content.userInfo
                guard info["muffly"] as? String == "dot",
                      let raw = info["dotNotice"] as? String, let id = UUID(uuidString: raw) else { return nil }
                return enabled(owner) && catalog.alertDestination(id, at: .now) != nil ? nil : $0.request.identifier
            })
        }
        guard current() else { return }
        guard enabled(owner), [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else {
            clear(owner)
            return
        }
        let now = Date.now
        center.setBadgeCount(catalog.badge(at: now)) { _ in }
        guard !PushDevice.configured else { return }
        let key = "dot.issued." + owner.uuidString
        var issued = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        let active = Set(catalog.notifications.filter(\.alert).map { $0.id.uuidString })
        remove(issued.subtracting(active), owner)
        issued.formIntersection(active)
        let alerts = catalog.alerts(at: now, issued: issued)
        let prefix = "dot." + owner.uuidString + "."
        let future = Set(alerts.filter { $0.at > now }.map { prefix + $0.id.uuidString })
        center.removePendingNotificationRequests(withIdentifiers: pending.map(\.identifier).filter {
            $0.hasPrefix(prefix) && !future.contains($0)
        })
        for item in alerts {
            guard current(), enabled(owner) else { break }
            let content = UNMutableNotificationContent()
            content.title = item.title
            content.body = item.body
            content.sound = .default
            content.userInfo = ["dotOwner": owner.uuidString, "dotNotice": item.id.uuidString,
                                "target": item.target ?? "", "custom": catalog.screen(item.target) != nil]
            content.badge = NSNumber(value: catalog.badge(at: max(now, item.at)))
            let identifier = prefix + item.id.uuidString
            let trigger = item.at > now ? UNTimeIntervalNotificationTrigger(timeInterval: max(1, item.at.timeIntervalSinceNow), repeats: false) : nil
            do {
                try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger))
                issued.insert(item.id.uuidString)
                UserDefaults.standard.set(Array(issued), forKey: key)
                if !current() || !enabled(owner) {
                    remove([item.id.uuidString], owner)
                    return
                }
            } catch { continue }
        }
        UserDefaults.standard.set(Array(issued), forKey: key)
    }
}
