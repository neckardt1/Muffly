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
    // An older scheduler still supports the daily editor without manual RPCs.
    private(set) var lights: [Light]? = nil

    struct Recovery: Decodable, Equatable {
        let id, message: String
        let revision: Int
    }
    private(set) var recovery: Recovery? = nil

    struct Light: Decodable, Equatable, Identifiable {
        struct Skip: Decodable, Equatable {
            let phase: LightingDirection
            let date, zone: String
        }
        struct Action: Decodable, Equatable {
            enum Kind: String, Decodable { case set, sunrise, sunset }
            enum Status: String, Decodable { case pending, running, retrying, completed, cancelled, failed }
            enum Source: String, Decodable { case manual, schedule }
            let id, message: String
            let kind: Kind
            let status: Status
            let source: Source
            let progress: Double
            let brightness, kelvin: Int?
            let startedAt, endAt: Int64

            var active: Bool { [.pending, .running, .retrying].contains(status) }
            var fading: Bool { kind != .set && active }
            var problem: Bool { status == .failed || status == .retrying }
        }

        let id: String
        let brightness, kelvin, minKelvin, maxKelvin: Int?
        let temperatureSupported: Bool?
        enum Observation: String, Decodable { case fresh, pending, stale, unavailable }
        let observation: Observation?
        let observationError: String?
        let observedAt, attemptedAt: Int64?
        var current: Bool { observation == .fresh && observedAt != nil && brightness != nil }
        let skipped: [Skip]
        let action: Action?

        var valid: Bool {
            if let action {
                guard (0...1).contains(action.progress), action.endAt > action.startedAt,
                      !action.id.isEmpty else { return false }
            }
            guard let brightness else {
                return observedAt == nil && temperatureSupported == nil && kelvin == nil
            }
            guard (0...100).contains(brightness), observedAt != nil, let temperatureSupported else { return false }
            guard temperatureSupported else { return kelvin == nil }
            guard let minKelvin, let maxKelvin, minKelvin > 0, minKelvin <= maxKelvin else { return false }
            return kelvin.map { (minKelvin...maxKelvin).contains($0) } ?? true
        }
    }

    var validLights: Bool {
        guard let lights else { return true }
        return lights.map(\.id) == rooms.map(\.id) && lights.allSatisfy(\.valid)
    }

    func name(for id: String) -> String { rooms.first { $0.id == id }?.name ?? id }
}

enum LightingDirection: String, Codable, CaseIterable { case sunrise, sunset }

enum LightingCommand {
    case set(brightness: Int, kelvin: Int?)
    case fade(LightingDirection, minutes: Int)
    case cancel
}

enum LightingFailure: String, Error {
    case pairing = "Paste a valid Mini ticket with a reachable address."
    case keychain = "Couldn’t access this iPhone’s lighting key. Unlock your phone and try again."
    case offline = "Couldn’t reach the Mini. Check the network and confirm this iPhone’s ID is approved on the Mini."
    case timeout = "The Mini didn’t respond in time. Reconnect to check the latest settings."
    case invalid = "The Mini rejected the change. Reconnect and check your changes."
    case conflict = "Lighting changed on the Mini. Reload it before editing."
    case locked = "Lighting controls are locked on the Mini. Reconnect to check the schedule."
    case protocolError = "Unexpected response from the Mini. Check that both apps are up to date."
    case unknown = "The Mini couldn’t confirm this write. It may have taken effect. Check your Mini and refresh before making another change."
    case server = "The Mini couldn’t complete the request. Reconnect to check its current state."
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

    private(set) var roomIds: [String]?
    private(set) var brightness, kelvin, durationMin: Int?
    private(set) var phase: LightingDirection?
    var manual: Bool { roomIds != nil }

    init(_ command: LightingCommand, rooms: [String], state: LightingState) throws {
        guard state.controlEnabled, state.recovery == nil else { throw LightingFailure.locked }
        guard let lights = state.lights, state.validLights, !rooms.isEmpty,
              Set(rooms).count == rooms.count, Set(rooms).isSubset(of: lights.map(\.id)) else {
            throw LightingFailure.invalid
        }
        revision = state.revision
        schedule = nil
        roomIds = rooms
        switch command {
        case .set(let value, let color):
            guard (0...100).contains(value) else { throw LightingFailure.invalid }
            op = "setLights"
            brightness = value
            if let color, value > 0 {
                guard (1500...9000).contains(color),
                      lights.contains(where: { rooms.contains($0.id) && $0.temperatureSupported == true }) else {
                    throw LightingFailure.invalid
                }
                kelvin = color
            }
        case .fade(let direction, let minutes):
            guard (1...180).contains(minutes) else { throw LightingFailure.invalid }
            op = "startRamp"
            phase = direction
            durationMin = minutes
        case .cancel:
            op = "cancelRamp"
        }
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
        guard let state = reply.state, reply.error == nil, state.revision >= 0, state.validLights,
              Set(state.rooms.map(\.id)).count == state.rooms.count,
              (0...1).contains(state.status.progress),
              state.schedule.problem(rooms: state.rooms, controlEnabled: true) == nil else {
            throw LightingFailure.protocolError
        }
        if let revision {
            guard state.recovery == nil else { throw LightingFailure.unknown }
            guard state.revision > revision else { throw LightingFailure.conflict }
            if let schedule, schedule != state.schedule { throw LightingFailure.conflict }
            if manual && state.lights == nil { throw LightingFailure.protocolError }
        }
        return state
    }
}
