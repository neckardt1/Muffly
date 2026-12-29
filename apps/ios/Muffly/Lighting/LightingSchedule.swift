import Foundation

struct LightingSchedule: Codable, Equatable {
    struct Fade: Codable, Equatable {
        var enabled: Bool
        var start: String
        var durationMin: Int

        var minutes: Int? {
            guard start.range(of: #"^([01][0-9]|2[0-3]):[0-5][0-9]$"#, options: .regularExpression) != nil,
                  let h = Int(start.prefix(2)), let m = Int(start.suffix(2)) else { return nil }
            return h * 60 + m
        }

        // DatePicker needs an instant. Use a fixed day in UTC to edit the Mini's
        // wall clock without applying the iPhone's offset or daylight transitions.
        var clock: Date {
            get { Date(timeIntervalSinceReferenceDate: Double(minutes ?? 0) * 60) }
            set {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = .gmt
                start = String(format: "%02d:%02d", calendar.component(.hour, from: newValue),
                               calendar.component(.minute, from: newValue))
            }
        }
    }

    let zone: String
    var roomIds: [String]
    var sunrise, sunset: Fade

    var enabled: Bool { sunrise.enabled || sunset.enabled }

    func problem(rooms: [LightingState.Room], controlEnabled: Bool) -> String? {
        guard let rise = sunrise.minutes, let set = sunset.minutes,
              (1...180).contains(sunrise.durationMin), (1...180).contains(sunset.durationMin),
              TimeZone(identifier: zone) != nil else { return "Check the fade times and time zone." }
        guard Set(roomIds).count == roomIds.count, Set(roomIds).isSubset(of: rooms.map(\.id)) else {
            return "Choose lights available on this Mini."
        }
        if enabled && !controlEnabled { return "Controls locked on the Mini. Turn both fades off to save." }
        if enabled && roomIds.isEmpty { return "Choose at least one light for your fades." }
        if sunrise.enabled && sunset.enabled {
            let gap = (set - rise + 1440) % 1440
            if gap < sunrise.durationMin || 1440 - gap < sunset.durationMin {
                return "Sunrise and sunset can’t overlap, even across midnight."
            }
        }
        return nil
    }
}

struct LightingState: Decodable, Equatable {
    struct Room: Decodable, Identifiable, Equatable {
        let id, name: String
    }

    struct Status: Decodable, Equatable {
        enum Phase: String, Decodable { case idle, scheduled, sunrise, sunset, retrying, error }
        let phase: Phase
        let progress: Double
        let message: String
    }

    enum Mode: String, Decodable { case fixture, matter }
    let revision: Int
    let mode: Mode
    let controlEnabled: Bool
    let rooms: [Room]
    let schedule: LightingSchedule
    let status: Status

    struct Recovery: Decodable, Equatable {
        let id, message: String
        let revision: Int
    }
    private(set) var recovery: Recovery? = nil
}

enum LightingFailure: String, Error {
    case pairing = "Paste a valid Mini ticket with a reachable address."
    case keychain = "Couldn’t access this iPhone’s lighting key. Unlock your phone and try again."
    case offline = "Couldn’t reach the Mini. Check the network and confirm this iPhone’s ID is approved on the Mini."
    case timeout = "The Mini didn’t respond in time. Reconnect to check the saved schedule."
    case invalid = "The Mini rejected the schedule. Reconnect and check your changes."
    case conflict = "The schedule changed on the Mini. Reload it before editing."
    case locked = "Lighting controls are locked on the Mini. Reconnect to check the schedule."
    case protocolError = "Unexpected response from the Mini. Check that both apps are up to date."
    case unknown = "The Mini couldn’t confirm this save. It may have taken effect. Check the schedule on your Mini before making another change."
    case server = "The Mini couldn’t complete the request. Reconnect to check its schedule."
}

struct LightingRequest: Encodable {
    static let limit = 65536
    let v = 1
    let id = UUID().uuidString
    let op: String
    let revision: Int?
    let schedule: LightingSchedule?

    init() {
        op = "getState"
        revision = nil
        schedule = nil
    }

    init(revision: Int, schedule: LightingSchedule) {
        op = "setSchedule"
        self.revision = revision
        self.schedule = schedule
    }

    private struct Reply: Decodable {
        struct Failure: Decodable { let code: String }
        let v: Int
        let id: String
        let ok: Bool
        let state: LightingState?
        let error: Failure?
    }

    func response(_ data: Data) throws -> LightingState {
        guard data.count <= Self.limit, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.v == v, reply.id == id else { throw LightingFailure.protocolError }
        guard reply.ok else {
            switch reply.error?.code {
            case "conflict": throw LightingFailure.conflict
            case "invalid": throw LightingFailure.invalid
            case "locked": throw LightingFailure.locked
            case "unknown": throw LightingFailure.unknown
            case "internal": throw LightingFailure.server
            default: throw LightingFailure.protocolError
            }
        }
        guard let state = reply.state, reply.error == nil, state.revision >= 0,
              Set(state.rooms.map(\.id)).count == state.rooms.count,
              (0...1).contains(state.status.progress),
              state.schedule.problem(rooms: state.rooms, controlEnabled: true) == nil else {
            throw LightingFailure.protocolError
        }
        if let revision {
            guard state.recovery == nil else { throw LightingFailure.unknown }
            guard state.revision > revision, state.schedule == schedule else { throw LightingFailure.conflict }
        }
        return state
    }
}
