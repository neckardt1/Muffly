import Foundation

struct WakePlan: Codable, Equatable {
    var time: Date
    var sunrise = false
    var home: UUID?
    var lights: Set<UUID> = []
    var dim = 20
    var medium = 10

    struct Step: Equatable {
        let date: Date
        let brightness: Int
        let warmth: Int // HomeKit color temperature in mireds
    }

    var steps: [Step] {
        guard sunrise else { return [] }
        return [
            Step(date: time.addingTimeInterval(-60 * Double(dim)), brightness: 10, warmth: 400),
            Step(date: time.addingTimeInterval(-60 * Double(medium)), brightness: 50, warmth: 330),
            Step(date: time, brightness: 100, warmth: 250)
        ]
    }

    func problem(at now: Date) -> String? {
        guard time > now else { return "Choose a future alarm." }
        guard sunrise else { return nil }
        guard home != nil, !lights.isEmpty else { return "Select at least one light." }
        guard dim > medium, medium > 0 else { return "Start dimming before the middle step." }
        guard steps[0].date > now else { return "Choose a later alarm or a shorter sunrise." }
        return nil
    }

    static func nextMorning(after now: Date, calendar: Calendar = .current) -> WakePlan {
        let next = calendar.nextDate(after: now, matching: DateComponents(hour: 8, minute: 0, second: 0),
                                     matchingPolicy: .nextTime) ?? now.addingTimeInterval(86400)
        return WakePlan(time: next)
    }
}

// One sunrise receipt per account; its alarm ID links to the device sound.
// Preserve the receipt even after the alarm fires, until HomeKit cleanup.
struct WakeReceipt: Codable {
    var alarm = UUID()
    var plan: WakePlan?
    var scenes: [Scene] = []
    var ready = false

    struct Scene: Codable {
        let name: String
        var actionSet: UUID?
        var trigger: UUID?

        // A unique name covers a process exit between creation and recording the ID.
        func matches(_ id: UUID?, candidate: UUID, named: String) -> Bool {
            if let id { return id == candidate }
            return name == named
        }
    }
}
