import SwiftUI

// The shell outlives the Alarm panel, including trips through Home and Account.
@MainActor
final class WakeSession {
    #if canImport(AlarmKit)
    private var current: WakeClock?

    @available(iOS 26.0, *)
    func clock(for owner: UUID?, make: @MainActor (UUID?) -> WakeClock = { WakeClock(owner: $0) }) -> WakeClock {
        if let current, current.owner == owner { return current }
        let clock = make(owner)
        current = clock
        return clock
    }
    #endif

    func discardIfOwnerChanged(to owner: UUID?) {
        #if canImport(AlarmKit)
        if current?.owner != owner { current = nil }
        #endif
    }
}

#if canImport(AlarmKit)
import AlarmKit
import HomeKit

@available(iOS 26.0, *)
private struct WakeMetadata: AlarmMetadata {}

struct WakeSound: Identifiable, Equatable {
    let id: UUID
    let date: Date
}

// AlarmKit owns the actual device state. The receipt below is only for
// the signed-in account's HomeKit resources (including previous versions).
@MainActor
struct WakeSoundAccess {
    var list: @MainActor () throws -> [WakeSound]
    var authorize: @MainActor () async throws -> Bool
    var schedule: @MainActor (UUID, Date) async throws -> Void
    var cancel: @MainActor (UUID) throws -> Void

    @available(iOS 26.0, *)
    static var system: Self {
        Self(list: {
            try AlarmManager.shared.alarms.compactMap { alarm in
                guard case .fixed(let date) = alarm.schedule else { return nil }
                return WakeSound(id: alarm.id, date: date)
            }.sorted { $0.date < $1.date }
        }, authorize: {
            try await AlarmManager.shared.requestAuthorization() == .authorized
        }, schedule: { id, date in
            let stop = AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.fill")
            let alert = AlarmPresentation.Alert(title: "Wake up", stopButton: stop)
            let attributes = AlarmAttributes(presentation: AlarmPresentation(alert: alert),
                                             metadata: WakeMetadata(), tintColor: .orange)
            _ = try await AlarmManager.shared.schedule(id: id, configuration:
                AlarmManager.AlarmConfiguration<WakeMetadata>.alarm(schedule: .fixed(date), attributes: attributes))
        }, cancel: { id in
            try AlarmManager.shared.cancel(id: id)
        })
    }
}

@MainActor
final class WakeClock: NSObject, ObservableObject, HMHomeManagerDelegate {
    let owner: UUID?
    private let defaults: UserDefaults
    private let key: String?
    private let sound: WakeSoundAccess
    private let makeHomeManager: () -> HMHomeManager?
    private var manager: HMHomeManager?
    private static var changing = false
    private var uneditedTime: Date
    @Published var draft: WakePlan
    @Published private(set) var receipt: WakeReceipt {
        didSet {
            if let key { defaults.set(try? JSONEncoder().encode(receipt), forKey: key) }
        }
    }
    // nil is unknown, never "no alarm". Multiple alarms from old accounts or
    // interrupted replacements are visible and individually selectable.
    @Published private(set) var alarms: [WakeSound]?
    @Published private(set) var selected: UUID?
    @Published private(set) var otherSunrise = false
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var homes: [HMHome] = []
    @Published private(set) var homeMessage: String?

    @available(iOS 26.0, *)
    init(owner: UUID?, defaults: UserDefaults = .standard,
         sound: WakeSoundAccess? = nil,
         makeHomeManager: @escaping () -> HMHomeManager? = { HMHomeManager() }) {
        self.owner = owner
        self.defaults = defaults
        self.sound = sound ?? .system
        self.makeHomeManager = makeHomeManager
        let key = owner.map { "muffly.wake." + $0.uuidString }
        self.key = key
        let old = key.flatMap { Self.read($0, defaults: defaults) } ?? WakeReceipt()
        receipt = old
        var initial = old.plan ?? .nextMorning(after: .now)
        if initial.time <= .now { initial.time = WakePlan.nextMorning(after: .now).time }
        uneditedTime = initial.time
        draft = initial
        super.init()
    }

    private static func read(_ key: String, defaults: UserDefaults) -> WakeReceipt? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(WakeReceipt.self, from: data)
    }

    var sunriseArmed: Bool {
        receipt.ready && !receipt.scenes.isEmpty &&
        alarms?.contains(where: { $0.id == receipt.alarm && $0.date == receipt.plan?.time }) == true
    }

    private func reloadReceipt() {
        if let key, let saved = Self.read(key, defaults: defaults) { receipt = saved }
    }

    func refresh() {
        guard !busy else { return }
        reloadReceipt()
        otherSunrise = defaults.dictionaryRepresentation().keys.contains(where: { candidate in
            candidate.hasPrefix("muffly.wake.") && candidate != key &&
            Self.read(candidate, defaults: defaults)?.scenes.isEmpty == false
        })
        do {
            let current = try sound.list()
            alarms = current
            if let selected, current.contains(where: { $0.id == selected }) {
                // Preserve the user's unfinished date/light edits during refresh.
            } else if current.count == 1, let alarm = current.first, draft.time == uneditedTime {
                select(alarm)
            } else {
                // A newly visible alarm must not silently replace an unfinished edit.
                selected = nil
            }
        } catch {
            alarms = nil
        }
        if owner != nil && (draft.sunrise || !receipt.scenes.isEmpty) { loadHomes() }
    }

    func select(_ alarm: WakeSound) {
        selected = alarm.id
        draft.time = alarm.date > .now ? alarm.date : WakePlan.nextMorning(after: .now).time
        uneditedTime = draft.time
        // A different alarm must not inherit an active ramp by accident.
        if !receipt.scenes.isEmpty && receipt.alarm != alarm.id { draft.sunrise = false }
    }

    func loadHomes() {
        guard owner != nil, manager == nil else { return }
        homeMessage = "Finding homes…"
        manager = makeHomeManager()
        manager?.delegate = self
        if manager == nil { homeMessage = "Home unavailable." }
    }

    nonisolated func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
        Task { @MainActor in self.updateHomes() }
    }

    nonisolated func homeManager(_ manager: HMHomeManager, didUpdate status: HMHomeManagerAuthorizationStatus) {
        Task { @MainActor in self.updateHomes() }
    }

    private func updateHomes() {
        guard let manager else { return }
        if !manager.authorizationStatus.contains(.authorized) {
            homes = []
            homeMessage = "Allow Home access for Muffly in Settings."
            return
        }
        homes = manager.homes
        homeMessage = homes.isEmpty ? "No Apple Home found." : nil
        if draft.home == nil { draft.home = homes.first?.uniqueIdentifier }
    }

    var selectedHome: HMHome? { homes.first { $0.uniqueIdentifier == draft.home } }

    var bulbs: [HMService] {
        guard let home = selectedHome else { return [] }
        return home.accessories.flatMap(\.services).filter {
            $0.serviceType == HMServiceTypeLightbulb &&
            $0.writable(HMCharacteristicTypePowerState) != nil &&
            $0.writable(HMCharacteristicTypeBrightness) != nil
        }.sorted { $0.name < $1.name }
    }

    private struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    // The sound is the primary action. Schedule its replacement before
    // canceling the old alarm; a failed save cannot silently disarm the phone.
    func apply() async {
        guard !Self.changing else { message = "Another alarm change is finishing. Try again."; return }
        Self.changing = true
        reloadReceipt()
        let intended = selected
        var plan = draft
        plan.time = Calendar.current.dateInterval(of: .minute, for: plan.time)?.start ?? plan.time
        busy = true
        message = nil
        defer {
            Self.changing = false
            busy = false
            refresh()
        }
        do {
            guard plan.time > .now else { throw Problem("Choose a future alarm.") }
            guard try await sound.authorize() else { throw Problem("Allow Alarms for Muffly in Settings.") }
            let current = try sound.list()
            guard current.isEmpty && intended == nil ||
                    intended.map({ id in current.contains(where: { $0.id == id }) }) == true else {
                throw Problem("The device’s alarms changed. Choose the alarm to update and try again.")
            }
            // Updating just the lights does not need to replace an unchanged sound.
            let existing = current.first(where: { $0.id == intended && $0.date == plan.time })
            let next = existing?.id ?? UUID()
            if existing == nil {
                // Keep the previous alarm in place if scheduling fails.
                try await sound.schedule(next, plan.time)
            }
            selected = next
            uneditedTime = plan.time
            draft.time = plan.time
            if let intended, intended != next {
                do { try sound.cancel(intended) }
                catch {
                    // The old alarm might already have fired while we were updating.
                    if (try? sound.list().contains(where: { $0.id == intended })) != false {
                        message = "New alarm set. The previous alarm may still be armed; check the list. Lights unchanged."
                        return
                    }
                }
            }
            let result = await changeSunrise(plan, newAlarm: next, replacing: intended, previouslyArmed: current)
            message = result ?? "Alarm set on this iPhone."
        } catch {
            message = "Alarm not changed. " + error.localizedDescription
        }
    }

    // Do not modify another account's HomeKit state. If our own previous
    // ramp cannot be removed, retain every cleanup ID and report partial
    // success without rolling back the already-scheduled sound.
    private func changeSunrise(_ plan: WakePlan, newAlarm: UUID, replacing old: UUID?,
                               previouslyArmed: [WakeSound]) async -> String? {
        guard owner != nil else { return nil }
        let existing = !receipt.scenes.isEmpty
        let replacingRamp = receipt.alarm == old
        if existing && !replacingRamp && previouslyArmed.contains(where: { $0.id == receipt.alarm }) {
            return plan.sunrise ? "Alarm set, but sunrise belongs to a different alarm. Remove that sunrise first." : nil
        }
        if existing {
            // Explicitly requesting a sunrise may replace an orphaned ramp.
            // A sound-only change of a different alarm must leave it intact.
            guard replacingRamp || plan.sunrise else { return nil }
            do { try await removeScenes() }
            catch { return "Alarm set. Previous sunrise could not be removed; those lights may still run." }
        }
        receipt.alarm = newAlarm
        receipt.plan = plan
        receipt.ready = false
        guard plan.sunrise else { return nil }
        if let problem = plan.problem(at: .now) { return "Alarm set without sunrise. " + problem }
        guard selectedHome?.homeHubState == .connected else {
            return "Alarm set without sunrise. Reconnect your home hub and retry."
        }
        guard plan.lights.isSubset(of: Set(bulbs.map(\.uniqueIdentifier))) else {
            return "Alarm set without sunrise. Choose the available lights and retry."
        }
        do {
            try await installScenes(plan)
            receipt.ready = true
            return "Alarm and sunrise set."
        } catch {
            do { try await removeScenes() }
            catch { return "Alarm set. Sunrise could not finish; some lights may still run. Remove the remaining sunrise." }
            return "Alarm set without sunrise. Check your home and retry."
        }
    }

    func cancel(_ id: UUID) async {
        guard !Self.changing else { message = "Another alarm change is finishing. Try again."; return }
        Self.changing = true
        reloadReceipt()
        busy = true
        message = nil
        defer {
            Self.changing = false
            busy = false
            refresh()
        }
        do {
            if try sound.list().contains(where: { $0.id == id }) { try sound.cancel(id) }
        } catch {
            message = "Couldn’t cancel the alarm. Check its status and retry."
            return
        }
        message = "Alarm canceled."
        // Cancellation of a same-account linked ramp is best-effort. The
        // physical alarm must stay canceled even when Home is now offline.
        if owner != nil && receipt.alarm == id && !receipt.scenes.isEmpty {
            do { try await removeScenes() }
            catch { message = "Alarm canceled. Sunrise lights may still run; reconnect Home and remove sunrise." }
        }
    }

    func clearSunrise() async {
        guard owner != nil, !Self.changing else { return }
        Self.changing = true
        reloadReceipt()
        busy = true
        message = nil
        defer {
            Self.changing = false
            busy = false
            refresh()
        }
        do {
            try await removeScenes()
            receipt.plan?.sunrise = false
            draft.sunrise = false
            message = "Sunrise removed. The sound alarm is unchanged."
        } catch { message = error.localizedDescription }
    }

    private func removeScenes() async throws {
        guard !receipt.scenes.isEmpty else { return }
        receipt.ready = false
        guard let home = homes.first(where: { $0.uniqueIdentifier == receipt.plan?.home }),
              home.homeHubState == .connected else {
            throw Problem("Reconnect the original home hub to remove the remaining sunrise.")
        }
        while let scene = receipt.scenes.last {
            if let timer = home.triggers.first(where: {
                scene.matches(scene.trigger, candidate: $0.uniqueIdentifier, named: $0.name)
            }) {
                if timer.isEnabled { try await timer.enable(false) }
                try await home.removeTrigger(timer)
            }
            if let group = home.actionSets.first(where: {
                scene.matches(scene.actionSet, candidate: $0.uniqueIdentifier, named: $0.name)
            }) {
                try await home.removeActionSet(group)
            }
            receipt.scenes.removeLast()
        }
    }

    private func installScenes(_ plan: WakePlan) async throws {
        guard let home = selectedHome, home.uniqueIdentifier == plan.home else { throw Problem("Home unavailable.") }
        let selected = bulbs.filter { plan.lights.contains($0.uniqueIdentifier) }
        guard selected.count == plan.lights.count else { throw Problem("Light unavailable.") }
        let batch = UUID().uuidString.prefix(10)
        for step in plan.steps {
            let name = "Muffly \(batch) \(step.brightness)"
            let index = receipt.scenes.count
            receipt.scenes.append(.init(name: name))
            let group = try await home.addActionSet(named: name)
            receipt.scenes[index].actionSet = group.uniqueIdentifier
            for bulb in selected {
                guard let power = bulb.writable(HMCharacteristicTypePowerState),
                      let level = bulb.writable(HMCharacteristicTypeBrightness) else {
                    throw Problem("Light unavailable.")
                }
                try await group.addAction(HMCharacteristicWriteAction(characteristic: power, targetValue: NSNumber(value: true)))
                try await group.addAction(HMCharacteristicWriteAction(characteristic: level, targetValue: NSNumber(value: step.brightness)))
                if let color = bulb.writable(HMCharacteristicTypeColorTemperature) {
                    let warmth = min(color.metadata?.maximumValue?.intValue ?? 500,
                                     max(color.metadata?.minimumValue?.intValue ?? 140, step.warmth))
                    try await group.addAction(HMCharacteristicWriteAction(characteristic: color, targetValue: NSNumber(value: warmth)))
                }
            }
            guard step.date > Date.now else { throw Problem("Sunrise already started.") }
            let timer = HMTimerTrigger(name: name, fireDate: step.date, recurrence: nil)
            try await home.addTrigger(timer)
            receipt.scenes[index].trigger = timer.uniqueIdentifier
            try await timer.addActionSet(group)
            try await timer.enable(true)
        }
    }
}

private extension HMService {
    func writable(_ type: String) -> HMCharacteristic? {
        characteristics.first { $0.characteristicType == type && $0.properties.contains(HMCharacteristicPropertyWritable) }
    }
}
#endif
