#if canImport(AlarmKit)
import AlarmKit
import HomeKit
import SwiftUI

@available(iOS 26.0, *)
private struct WakeMetadata: AlarmMetadata {}

@available(iOS 26.0, *)
@MainActor
final class WakeClock: NSObject, ObservableObject, HMHomeManagerDelegate {
    private let key: String
    private var manager: HMHomeManager?
    private static var changing = false
    @Published var draft: WakePlan
    @Published private(set) var receipt: WakeReceipt {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(receipt), forKey: key) }
    }
    @Published private(set) var ringingAt: Date?
    @Published private(set) var cleanupFailed = false
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    @Published private(set) var homes: [HMHome] = []
    @Published private(set) var homeMessage: String?

    init(owner: UUID) {
        let storage = "muffly.wake." + owner.uuidString
        key = storage
        let old = Self.read(storage) ?? WakeReceipt()
        receipt = old
        var initial = old.plan ?? .nextMorning(after: .now)
        if initial.time <= .now { initial.time = WakePlan.nextMorning(after: .now).time }
        draft = initial
        super.init()
    }

    private static func read(_ key: String) -> WakeReceipt? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(WakeReceipt.self, from: data)
    }

    func refresh() {
        guard !busy else { return }
        if let saved = Self.read(key) { receipt = saved }
        if draft.sunrise || !receipt.scenes.isEmpty { loadHomes() }
        do {
            ringingAt = nil
            if let alarm = try AlarmManager.shared.alarms.first(where: { $0.id == receipt.alarm }),
               case .fixed(let time) = alarm.schedule {
                ringingAt = time
            }
        } catch {
            message = "Couldn’t check the alarm. Check Alarm access in Settings."
        }
    }

    func loadHomes() {
        guard manager == nil else { return }
        homeMessage = "Finding homes…"
        manager = HMHomeManager()
        manager?.delegate = self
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

    private func schedule(_ date: Date) async throws {
        let stop = AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.fill")
        let alert = AlarmPresentation.Alert(title: "Wake up", stopButton: stop)
        let attributes = AlarmAttributes(presentation: AlarmPresentation(alert: alert),
                                         metadata: WakeMetadata(), tintColor: .orange)
        _ = try await AlarmManager.shared.schedule(id: receipt.alarm, configuration:
            AlarmManager.AlarmConfiguration<WakeMetadata>.alarm(schedule: .fixed(date), attributes: attributes))
    }

    func apply(cancel: Bool) async {
        guard !Self.changing else { message = "Another alarm change is finishing. Try again."; return }
        Self.changing = true
        refresh()
        busy = true
        message = nil
        cleanupFailed = false
        defer {
            Self.changing = false
            busy = false
            refresh()
        }
        let alarms = AlarmManager.shared
        var plan = draft
        plan.time = Calendar.current.dateInterval(of: .minute, for: plan.time)?.start ?? plan.time
        do {
            if !cancel {
                guard try await alarms.requestAuthorization() == .authorized else {
                    throw Problem("Allow Alarms for Muffly in Settings.")
                }
                if let problem = plan.problem(at: .now) { throw Problem(problem) }
                if plan.sunrise {
                    guard selectedHome?.homeHubState == .connected else {
                        throw Problem("Connect a home hub or turn off sunrise.")
                    }
                    guard plan.lights.isSubset(of: Set(bulbs.map(\.uniqueIdentifier))) else {
                        throw Problem("A selected light is missing. Choose your lights again.")
                    }
                }
            }

            // Never layer a new ramp over an old or partially removed one.
            try await removeScenes()
            let old = ringingAt
            if try alarms.alarms.contains(where: { $0.id == receipt.alarm }) {
                try alarms.cancel(id: receipt.alarm)
            }
            if cancel {
                receipt.plan = nil
                message = "Alarm canceled."
                return
            }
            let previous = receipt.plan
            receipt.plan = plan
            do {
                guard plan.time > Date.now else { throw Problem("Choose a future alarm.") }
                try await schedule(plan.time)
            } catch {
                if let old, old > Date.now, (try? await schedule(old)) != nil {
                    receipt.plan = previous
                    throw Problem("Couldn’t save. The previous alarm is back, without lights.")
                }
                throw Problem("Couldn’t set the alarm. Check Alarms in Settings and try again.")
            }
            if plan.sunrise {
                do {
                    try await installScenes(plan)
                    receipt.ready = true
                } catch {
                    try await removeScenes()
                    throw Problem("Alarm set without lights. Check your hub and Home permissions, then retry.")
                }
            }
            message = "Saved on this iPhone."
        } catch {
            cleanupFailed = !receipt.scenes.isEmpty && !receipt.ready
            message = error.localizedDescription
        }
    }

    // Explicit fallback when the home is offline. Preserve every cleanup ID.
    func cancelSoundOnly() {
        guard !Self.changing, cleanupFailed else { return }
        refresh()
        do {
            try AlarmManager.shared.cancel(id: receipt.alarm)
            message = "Alarm canceled. The lights may still turn on. Reconnect Home and remove sunrise."
            refresh()
        } catch { message = error.localizedDescription }
    }

    private func removeScenes() async throws {
        guard !receipt.scenes.isEmpty else { return }
        receipt.ready = false
        guard let home = homes.first(where: { $0.uniqueIdentifier == receipt.plan?.home }),
              home.homeHubState == .connected else {
            throw Problem("Reconnect the original home hub to remove sunrise before changing the alarm.")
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
